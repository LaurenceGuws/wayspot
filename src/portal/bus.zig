//! Screenshot backend transport. Only the genuine portal frontend may grant requests.
const std = @import("std");
const dbus = @import("dbus_c");
const Consent = @import("request.zig");
const Request = Consent.Request;
const Ticket = @import("request.zig").Ticket;
const Target = @import("request.zig").Target;

/// Only the implementation bus name; the public frontend stays installed.
pub const name = "org.freedesktop.impl.portal.desktop.wayspot";
const frontend_name = "org.freedesktop.portal.Desktop";
const desktop_path = "/org/freedesktop/portal/desktop";
const request_base = desktop_path ++ "/request/";
/// The exact implementation interface queried by the frontend.
pub const screenshot_interface = "org.freedesktop.impl.portal.Screenshot";
const request_interface = "org.freedesktop.impl.portal.Request";
const properties_interface = "org.freedesktop.DBus.Properties";
const owner_rule = "type='signal',sender='org.freedesktop.DBus',path='/org/freedesktop/DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ frontend_name ++ "'";
const screenshot_xml =
    "<node><interface name='" ++ screenshot_interface ++ "'>" ++
    "<method name='Screenshot'><arg type='o' direction='in'/><arg type='s' direction='in'/>" ++
    "<arg type='s' direction='in'/><arg type='a{sv}' direction='in'/>" ++
    "<arg type='u' direction='out'/><arg type='a{sv}' direction='out'/></method>" ++
    "<property name='version' type='u' access='read'/>" ++
    "<property name='AvailableTargets' type='u' access='read'/></interface></node>";
const request_xml = "<node><interface name='" ++ request_interface ++ "'><method name='Close'/></interface></node>";

/// The private bus connection and its one borrowed screenshot call.
pub const Service = struct {
    connection: *dbus.DBusConnection,
    owner_bytes: [255:0]u8 = @splat(0),
    request: Request = .{},
    area_enabled: bool = false,
    pending: ?*dbus.DBusMessage = null,
    pending_path: ?[:0]const u8 = null,

    /// Register the backend without queuing behind another resident.
    pub fn open(area_enabled: bool) !Service {
        const connection = dbus.dbus_bus_get_private(dbus.DBUS_BUS_SESSION, null) orelse return error.SessionBusUnavailable;
        errdefer disconnect(connection);
        dbus.dbus_connection_set_exit_on_disconnect(connection, 0);
        dbus.dbus_connection_set_max_message_size(connection, 64 * 1024);
        dbus.dbus_connection_set_max_message_unix_fds(connection, 0);
        var self: Service = .{ .connection = connection, .area_enabled = area_enabled };
        const match = try self.daemonCall("AddMatch", owner_rule) orelse return error.PortalBusMatch;
        dbus.dbus_message_unref(match);
        try self.findOwner();
        const acquired = dbus.dbus_bus_request_name(connection, name, dbus.DBUS_NAME_FLAG_DO_NOT_QUEUE, null);
        if (acquired != dbus.DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER) return error.PortalNameUnavailable;
        return self;
    }

    /// Withdraw the pending interaction and release the backend name.
    pub fn close(self: *Service) void {
        self.forget();
        disconnect(self.connection);
    }

    /// Borrow the descriptor for the resident poll set.
    pub fn fd(self: *const Service) !std.posix.fd_t {
        var value: c_int = -1;
        if (dbus.dbus_connection_get_unix_fd(self.connection, &value) == 0 or value < 0)
            return error.PortalBusSocketUnavailable;
        return value;
    }

    /// Include output readiness only while libdbus has queued bytes.
    pub fn interest(self: *const Service) !std.posix.pollfd {
        return .{ .fd = try self.fd(), .events = std.posix.POLL.IN |
            (if (dbus.dbus_connection_has_messages_to_send(self.connection) != 0) @as(i16, std.posix.POLL.OUT) else 0), .revents = 0 };
    }

    /// Drain a bounded turn. True asks the resident for another immediate turn.
    pub fn advance(self: *Service, now: u64, available: bool) !bool {
        if (dbus.dbus_connection_read_write(self.connection, 0) == 0) return error.PortalBusDisconnected;
        for (0..16) |_| {
            const message = dbus.dbus_connection_pop_message(self.connection) orelse return false;
            defer dbus.dbus_message_unref(message);
            try self.receive(message, now, available);
        }
        return true;
    }

    /// Admit only the exact, unexpired ticket minted by the transport.
    pub fn approve(self: *Service, ticket: Ticket, now: u64) bool {
        return self.request.approve(ticket, now);
    }

    /// Only the internal capture worker may supply a generated URI.
    pub fn success(self: *Service, ticket: Ticket, now: u64, uri: [:0]const u8) !bool {
        if (!std.mem.startsWith(u8, uri, "file:///")) return error.InvalidScreenshotUri;
        if (!self.request.complete(ticket, now)) return false;
        defer self.forget();
        try self.response(self.pending orelse return error.PortalRequestMissing, 0, uri);
        return true;
    }

    /// Return a cancellation or failure exactly once for the selected ticket.
    pub fn deny(self: *Service, ticket: Ticket, failed: bool) !bool {
        if (!self.request.cancel(ticket)) return false;
        defer self.forget();
        try self.response(self.pending orelse return error.PortalRequestMissing, if (failed) 2 else 1, null);
        return true;
    }

    fn receive(self: *Service, message: *dbus.DBusMessage, now: u64, available: bool) !void {
        if (dbus.dbus_message_is_signal(message, dbus.DBUS_INTERFACE_DBUS, "NameOwnerChanged") != 0 and
            dbus.dbus_message_has_sender(message, dbus.DBUS_SERVICE_DBUS) != 0 and
            dbus.dbus_message_has_path(message, dbus.DBUS_PATH_DBUS) != 0)
        {
            if (dbus.dbus_message_has_signature(message, "sss") == 0) return;
            var iter: dbus.DBusMessageIter = undefined;
            if (dbus.dbus_message_iter_init(message, &iter) == 0) return;
            if (!std.mem.eql(u8, string(&iter), frontend_name)) return;
            if (dbus.dbus_message_iter_next(&iter) == 0 or dbus.dbus_message_iter_next(&iter) == 0) return;
            self.setOwner(string(&iter));
            return;
        }
        if (dbus.dbus_message_get_type(message) != dbus.DBUS_MESSAGE_TYPE_METHOD_CALL) return;
        const path = dbus.dbus_message_get_path(message) orelse return;
        const actual = std.mem.span(path);
        const on_desktop = std.mem.eql(u8, actual, desktop_path);
        const on_request = if (self.pending_path) |pending| std.mem.eql(u8, actual, pending) else false;

        if (method(message, "org.freedesktop.DBus.Introspectable", "Introspect") and (on_desktop or on_request)) {
            if (dbus.dbus_message_has_signature(message, "") == 0) return self.fail(message, dbus.DBUS_ERROR_INVALID_ARGS);
            const reply = try newReply(message);
            defer dbus.dbus_message_unref(reply);
            var iter = appendTo(reply);
            try appendString(&iter, dbus.DBUS_TYPE_STRING, if (on_desktop) screenshot_xml else request_xml);
            return self.send(reply);
        }
        if (on_desktop and (method(message, properties_interface, "Get") or method(message, properties_interface, "GetAll")))
            return self.properties(message);

        if (self.owner_bytes[0] == 0 or dbus.dbus_message_has_sender(message, &self.owner_bytes) == 0)
            return self.fail(message, dbus.DBUS_ERROR_ACCESS_DENIED);
        if (on_request and method(message, request_interface, "Close")) {
            if (dbus.dbus_message_has_signature(message, "") == 0) return self.fail(message, dbus.DBUS_ERROR_INVALID_ARGS);
            const reply = try newReply(message);
            defer dbus.dbus_message_unref(reply);
            try self.send(reply);
            if (self.request.view()) |pending| {
                // The frontend suppresses the canceled request's public Response.
                defer self.forget();
                try self.response(self.pending orelse return error.PortalRequestMissing, 2, null);
                if (!self.request.cancel(pending.ticket)) return error.PortalRequestMissing;
            }
            return;
        }
        if (!on_desktop) return self.fail(message, dbus.DBUS_ERROR_UNKNOWN_OBJECT);
        if (method(message, screenshot_interface, "PickColor"))
            return self.fail(message, dbus.DBUS_ERROR_NOT_SUPPORTED);
        if (!method(message, screenshot_interface, "Screenshot"))
            return self.fail(message, dbus.DBUS_ERROR_UNKNOWN_METHOD);
        const args = decode(message) catch return self.fail(message, dbus.DBUS_ERROR_INVALID_ARGS);
        if (args.target == .area and !self.area_enabled) return self.fail(message, dbus.DBUS_ERROR_INVALID_ARGS);
        if (!available or self.request.view() != null)
            return self.response(message, 2, null);
        const ticket = self.request.begin(args.app, args.target orelse .choose, now) catch
            return self.response(message, 2, null);
        std.debug.assert(ticket != 0);
        self.request.current.?.area_enabled = self.area_enabled;
        self.pending = dbus.dbus_message_ref(message);
        self.pending_path = args.path;
    }

    fn findOwner(self: *Service) !void {
        const reply = try self.daemonCall("GetNameOwner", frontend_name) orelse return;
        var iter: dbus.DBusMessageIter = undefined;
        defer dbus.dbus_message_unref(reply);
        if (dbus.dbus_message_has_signature(reply, "s") == 0 or dbus.dbus_message_iter_init(reply, &iter) == 0)
            return error.PortalOwnerUnavailable;
        self.setOwner(string(&iter));
    }

    fn daemonCall(self: *Service, member: [:0]const u8, arg: [:0]const u8) !?*dbus.DBusMessage {
        const call = dbus.dbus_message_new_method_call(dbus.DBUS_SERVICE_DBUS, dbus.DBUS_PATH_DBUS, dbus.DBUS_INTERFACE_DBUS, member) orelse return error.OutOfMemory;
        defer dbus.dbus_message_unref(call);
        var iter = appendTo(call);
        try appendString(&iter, dbus.DBUS_TYPE_STRING, arg);
        return dbus.dbus_connection_send_with_reply_and_block(self.connection, call, 500, null);
    }

    fn setOwner(self: *Service, owner: [:0]const u8) void {
        if (std.mem.eql(u8, std.mem.sliceTo(&self.owner_bytes, 0), owner)) return;
        self.forget();
        self.owner_bytes[0] = 0;
        if (owner.len == 0 or owner[0] != ':' or owner.len > self.owner_bytes.len) return;
        @memcpy(self.owner_bytes[0..owner.len], owner);
        self.owner_bytes[owner.len] = 0;
    }

    fn forget(self: *Service) void {
        if (self.pending) |message| dbus.dbus_message_unref(message);
        self.pending = null;
        self.pending_path = null;
        if (self.request.view()) |pending| {
            const retired = self.request.cancel(pending.ticket);
            std.debug.assert(retired);
        }
    }

    fn availableTargets(self: *const Service) u32 {
        return Consent.available_targets | if (self.area_enabled) @backingInt(Consent.Target.area) else 0;
    }

    fn properties(self: *Service, message: *dbus.DBusMessage) !void {
        const all = method(message, properties_interface, "GetAll");
        const signature: [:0]const u8 = if (all) "s" else "ss";
        if (dbus.dbus_message_has_signature(message, signature) == 0) return self.fail(message, dbus.DBUS_ERROR_INVALID_ARGS);
        var args: dbus.DBusMessageIter = undefined;
        if (dbus.dbus_message_iter_init(message, &args) == 0) return error.InvalidPortalMessage;
        if (!std.mem.eql(u8, string(&args), screenshot_interface))
            return self.fail(message, dbus.DBUS_ERROR_UNKNOWN_INTERFACE);
        const reply = try newReply(message);
        defer dbus.dbus_message_unref(reply);
        var iter = appendTo(reply);
        if (all) {
            var entries = try openContainer(&iter, dbus.DBUS_TYPE_ARRAY, "{sv}");
            try property(&entries, "version", 3);
            try property(&entries, "AvailableTargets", self.availableTargets());
            try closeContainer(&iter, &entries);
        } else {
            if (dbus.dbus_message_iter_next(&args) == 0) return error.InvalidPortalMessage;
            const key = string(&args);
            const value: u32 = if (std.mem.eql(u8, key, "version")) 3 else if (std.mem.eql(u8, key, "AvailableTargets"))
                self.availableTargets()
            else
                return self.fail(message, dbus.DBUS_ERROR_UNKNOWN_PROPERTY);
            try variantU32(&iter, value);
        }
        return self.send(reply);
    }

    fn response(self: *Service, request: *dbus.DBusMessage, code: u32, uri: ?[:0]const u8) !void {
        const reply = try newReply(request);
        defer dbus.dbus_message_unref(reply);
        var iter = appendTo(reply);
        try appendU32(&iter, code);
        var entries = try openContainer(&iter, dbus.DBUS_TYPE_ARRAY, "{sv}");
        if (uri) |value| {
            var entry = try openContainer(&entries, dbus.DBUS_TYPE_DICT_ENTRY, null);
            try appendString(&entry, dbus.DBUS_TYPE_STRING, "uri");
            var variant = try openContainer(&entry, dbus.DBUS_TYPE_VARIANT, "s");
            try appendString(&variant, dbus.DBUS_TYPE_STRING, value);
            try closeContainer(&entry, &variant);
            try closeContainer(&entries, &entry);
        }
        try closeContainer(&iter, &entries);
        return self.send(reply);
    }

    fn fail(self: *Service, request: *dbus.DBusMessage, kind: [:0]const u8) !void {
        const reply = dbus.dbus_message_new_error(request, kind, "Wayspot screenshot portal refused the request") orelse return error.OutOfMemory;
        defer dbus.dbus_message_unref(reply);
        return self.send(reply);
    }

    fn send(self: *Service, reply: *dbus.DBusMessage) !void {
        if (dbus.dbus_connection_send(self.connection, reply, null) == 0) return error.OutOfMemory;
        if (dbus.dbus_connection_read_write(self.connection, 0) == 0) return error.PortalBusDisconnected;
    }
};

const Args = struct { path: [:0]const u8, app: [:0]const u8, target: ?Target = null };
fn decode(message: *dbus.DBusMessage) !Args {
    if (dbus.dbus_message_has_signature(message, "ossa{sv}") == 0 or dbus.dbus_message_get_no_reply(message) != 0)
        return error.InvalidPortalMessage;
    var iter: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_init(message, &iter) == 0) return error.InvalidPortalMessage;
    const path = string(&iter);
    if (!std.mem.startsWith(u8, path, request_base) or path.len > 255) return error.InvalidPortalMessage;
    if (dbus.dbus_message_iter_next(&iter) == 0) return error.InvalidPortalMessage;
    var args: Args = .{ .path = path, .app = string(&iter) };
    if (dbus.dbus_message_iter_next(&iter) == 0 or dbus.dbus_message_iter_next(&iter) == 0) return error.InvalidPortalMessage;
    var fields: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_recurse(&iter, &fields);
    while (dbus.dbus_message_iter_get_arg_type(&fields) == dbus.DBUS_TYPE_DICT_ENTRY) {
        var field: dbus.DBusMessageIter = undefined;
        dbus.dbus_message_iter_recurse(&fields, &field);
        if (std.mem.eql(u8, string(&field), "target")) {
            if (args.target != null or dbus.dbus_message_iter_next(&field) == 0) return error.InvalidPortalMessage;
            var value: dbus.DBusMessageIter = undefined;
            dbus.dbus_message_iter_recurse(&field, &value);
            if (dbus.dbus_message_iter_get_arg_type(&value) != dbus.DBUS_TYPE_UINT32) return error.InvalidPortalMessage;
            var number: u32 = undefined;
            dbus.dbus_message_iter_get_basic(&value, &number);
            args.target = Consent.explicitTarget(number) orelse return error.InvalidPortalMessage;
        }
        if (dbus.dbus_message_iter_next(&fields) == 0) break;
    }
    return args;
}

fn disconnect(connection: *dbus.DBusConnection) void {
    dbus.dbus_connection_close(connection);
    dbus.dbus_connection_unref(connection);
}

fn method(message: *dbus.DBusMessage, interface: [:0]const u8, member: [:0]const u8) bool {
    return dbus.dbus_message_is_method_call(message, interface, member) != 0;
}

fn string(iter: *dbus.DBusMessageIter) [:0]const u8 {
    var pointer: [*:0]const u8 = undefined;
    // zig-audit: acknowledge ptr_cast
    // reason: For a checked string or object path the C API writes one borrowed pointer.
    dbus.dbus_message_iter_get_basic(iter, @ptrCast(&pointer));
    return std.mem.span(pointer);
}

fn newReply(message: *dbus.DBusMessage) !*dbus.DBusMessage {
    return dbus.dbus_message_new_method_return(message) orelse error.OutOfMemory;
}

fn appendTo(reply: *dbus.DBusMessage) dbus.DBusMessageIter {
    var iter: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(reply, &iter);
    return iter;
}

fn appendU32(iter: *dbus.DBusMessageIter, value: u32) !void {
    if (dbus.dbus_message_iter_append_basic(iter, dbus.DBUS_TYPE_UINT32, &value) == 0)
        return error.OutOfMemory;
}

fn appendString(iter: *dbus.DBusMessageIter, kind: c_int, value: [:0]const u8) !void {
    const pointer = value.ptr;
    // zig-audit: acknowledge ptr_cast
    // reason: libdbus copies a string from a pointer to its NUL-terminated pointer.
    if (dbus.dbus_message_iter_append_basic(iter, kind, @ptrCast(&pointer)) == 0) return error.OutOfMemory;
}

fn openContainer(iter: *dbus.DBusMessageIter, kind: c_int, signature: ?[:0]const u8) !dbus.DBusMessageIter {
    var inner: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_open_container(iter, kind, if (signature) |value| value.ptr else null, &inner) == 0)
        return error.OutOfMemory;
    return inner;
}

fn closeContainer(parent: *dbus.DBusMessageIter, inner: *dbus.DBusMessageIter) !void {
    if (dbus.dbus_message_iter_close_container(parent, inner) == 0) return error.OutOfMemory;
}

fn variantU32(parent: *dbus.DBusMessageIter, value: u32) !void {
    var variant = try openContainer(parent, dbus.DBUS_TYPE_VARIANT, "u");
    try appendU32(&variant, value);
    try closeContainer(parent, &variant);
}

fn property(parent: *dbus.DBusMessageIter, key: [:0]const u8, number: u32) !void {
    var entry = try openContainer(parent, dbus.DBUS_TYPE_DICT_ENTRY, null);
    try appendString(&entry, dbus.DBUS_TYPE_STRING, key);
    try variantU32(&entry, number);
    try closeContainer(parent, &entry);
}

test "portal methods compile without production bus activation" {
    std.testing.refAllDecls(Service);
}

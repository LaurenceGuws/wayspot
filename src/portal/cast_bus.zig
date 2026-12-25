//! ScreenCast backend wire owner. The public portal remains the only D-Bus
//! authority and continues to manufacture the permission-scoped remote FD.
const std = @import("std");
const dbus = @import("dbus_c");
const codec = @import("dbus_codec.zig");
const cast = @import("cast_session.zig");

const frontend = "org.freedesktop.portal.Desktop";
const backend = "org.freedesktop.impl.portal.desktop.wayspot";
/// Production resident implementation name, distinct from the private witness.
pub const resident_backend = "org.freedesktop.impl.portal.desktop.wayspot.screencast";
const desktop = "/org/freedesktop/portal/desktop";
/// The exact ScreenCast implementation interface.
pub const iface = "org.freedesktop.impl.portal.ScreenCast";
const request_iface = "org.freedesktop.impl.portal.Request";
const session_iface = "org.freedesktop.impl.portal.Session";
const properties_iface = "org.freedesktop.DBus.Properties";
const watch = "type='signal',sender='org.freedesktop.DBus',path='/org/freedesktop/DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='" ++ frontend ++ "'";
const screen_xml = "<node><interface name='" ++ iface ++ "'>" ++
    "<method name='CreateSession'><arg type='o' direction='in'/><arg type='o' direction='in'/><arg type='s' direction='in'/><arg type='a{sv}' direction='in'/><arg type='u' direction='out'/><arg type='a{sv}' direction='out'/></method>" ++
    "<method name='SelectSources'><arg type='o' direction='in'/><arg type='o' direction='in'/><arg type='s' direction='in'/><arg type='a{sv}' direction='in'/><arg type='u' direction='out'/><arg type='a{sv}' direction='out'/></method>" ++
    "<method name='Start'><arg type='o' direction='in'/><arg type='o' direction='in'/><arg type='s' direction='in'/><arg type='s' direction='in'/><arg type='a{sv}' direction='in'/><arg type='u' direction='out'/><arg type='a{sv}' direction='out'/></method>" ++
    "<property name='version' type='u' access='read'/><property name='AvailableSourceTypes' type='u' access='read'/><property name='AvailableCursorModes' type='u' access='read'/></interface></node>";
const close_xml = "<node><interface name='" ++ request_iface ++ "'><method name='Close'/></interface></node>";
const session_xml = "<node><interface name='" ++ session_iface ++ "'><method name='Close'/><signal name='Closed'/></interface></node>";
const properties = [_]struct { key: [:0]const u8, value: u32 }{
    .{ .key = "version", .value = 6 },
    .{ .key = "AvailableSourceTypes", .value = cast.monitor },
    .{ .key = "AvailableCursorModes", .value = 3 },
};

const Offered = struct {
    message: *dbus.DBusMessage,
    path: [:0]const u8,
    app: [:0]const u8,
    expires: u64,
    selection: ?Options = null,
};

/// Bounded transport state; the scene and PipeWire workers are caller-owned.
pub const Service = struct {
    connection: *dbus.DBusConnection,
    owner: [255:0]u8 = @splat(0),
    // App pickers may open candidate sessions for different source types at
    // once. Only Start consumes the single capture/consent slot.
    offers: [8]?Offered = @splat(null),
    active: ?Offered = null,
    pending: ?*dbus.DBusMessage = null,
    pending_path: ?[:0]const u8 = null,
    session: cast.Session = .{},
    retire: ?u64 = null,
    metadata_available: bool = false,

    /// Acquire the backend without queueing behind an existing owner.
    pub fn open() !Service {
        return openNamed(backend);
    }

    /// Independent route for the resident to coexist with its Screenshot owner.
    pub fn openNamed(name: [:0]const u8) !Service {
        const connection = dbus.dbus_bus_get_private(dbus.DBUS_BUS_SESSION, null) orelse return error.SessionBusUnavailable;
        errdefer disconnect(connection);
        dbus.dbus_connection_set_exit_on_disconnect(connection, 0);
        dbus.dbus_connection_set_max_message_size(connection, 64 * 1024);
        dbus.dbus_connection_set_max_message_unix_fds(connection, 0);
        var service: Service = .{ .connection = connection };
        const subscribed = try codec.daemonStringCall(connection, "AddMatch", watch);
        defer dbus.dbus_message_unref(subscribed);
        if (dbus.dbus_message_get_type(subscribed) != dbus.DBUS_MESSAGE_TYPE_METHOD_RETURN) return error.PortalOwnerWatch;
        if (codec.daemonStringCall(connection, "GetNameOwner", frontend)) |found| {
            defer dbus.dbus_message_unref(found);
            if (dbus.dbus_message_has_signature(found, "s") != 0 and dbus.dbus_message_get_type(found) == dbus.DBUS_MESSAGE_TYPE_METHOD_RETURN) {
                var iter = try cursor(found);
                service.setOwner(codec.string(&iter));
            }
        } else |_| {}
        if (dbus.dbus_bus_request_name(connection, name, dbus.DBUS_NAME_FLAG_DO_NOT_QUEUE, null) != dbus.DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER)
            return error.PortalNameUnavailable;
        return service;
    }

    /// Retire the wire side without manufacturing late success.
    pub fn close(self: *Service) void {
        self.reset();
        disconnect(self.connection);
    }

    /// Borrow the real session-bus socket.
    pub fn fd(self: *const Service) !i32 {
        var value: c_int = -1;
        if (dbus.dbus_connection_get_unix_fd(self.connection, &value) == 0 or value < 0) return error.PortalBusSocketUnavailable;
        return value;
    }

    /// Include output interest only while the connection has a queued reply.
    pub fn outputPending(self: *const Service) bool {
        return dbus.dbus_connection_has_messages_to_send(self.connection) != 0;
    }

    /// Advertise metadata only for an actually available cursor capture
    /// capability. The public portal's property proxy sees capability changes.
    pub fn setMetadataAvailable(self: *Service, available: bool) !void {
        if (self.metadata_available == available) return;
        self.metadata_available = available;
        const signal = dbus.dbus_message_new_signal(desktop, properties_iface, "PropertiesChanged") orelse return error.OutOfMemory;
        defer dbus.dbus_message_unref(signal);
        var args = writer(signal);
        try codec.appendString(&args, iface);
        var changed = try codec.open(&args, dbus.DBUS_TYPE_ARRAY, "{sv}");
        try appendPropertyU32(&changed, "AvailableCursorModes", self.cursorModes());
        try codec.end(&args, &changed);
        var invalidated = try codec.open(&args, dbus.DBUS_TYPE_ARRAY, "s");
        try codec.end(&args, &invalidated);
        try self.send(signal);
    }

    fn cursorModes(self: *const Service) u32 {
        return 3 | if (self.metadata_available) @as(u32, 4) else 0;
    }

    fn property(self: *const Service, key: []const u8, value: u32) u32 {
        return if (std.mem.eql(u8, key, "AvailableCursorModes")) self.cursorModes() else value;
    }

    /// Read and dispatch a bounded turn; the reactor prioritizes queued Close.
    pub fn advance(self: *Service, now: u64) !bool {
        if (dbus.dbus_connection_read_write(self.connection, 0) == 0) return error.PortalBusDisconnected;
        for (&self.offers) |*slot| if (slot.*) |offer| {
            if (now >= offer.expires) dropOffer(slot);
        };
        for (0..16) |_| {
            const message = dbus.dbus_connection_pop_message(self.connection) orelse return false;
            defer dbus.dbus_message_unref(message);
            try self.receive(message, now);
        }
        return true;
    }

    /// Complete Start only after the caller obtained the exact scoped stream.
    pub fn complete(self: *Service, ticket: u64, output: cast.Output, stream: cast.Stream, now: u64) !bool {
        const pending = self.pending orelse return false;
        if (!self.session.publish(ticket, output, stream, now)) return false;
        defer self.dropPending();
        try self.response(pending, 0, stream);
        return true;
    }

    /// Cancel or fail the active operation and retire the session, not the bus.
    pub fn stop(self: *Service, code: u32) !void {
        const borrowed_path = if (self.active) |active| active.path else null;
        defer self.abandon();
        if (self.pending) |pending| try self.response(pending, code, null);
        if (borrowed_path) |path| if (self.owner[0] != 0) {
            const signal = dbus.dbus_message_new_signal(path, session_iface, "Closed") orelse return error.OutOfMemory;
            defer dbus.dbus_message_unref(signal);
            if (dbus.dbus_message_set_destination(signal, &self.owner) == 0) return error.OutOfMemory;
            try self.send(signal);
        };
    }

    fn dropPending(self: *Service) void {
        if (self.pending) |pending| dbus.dbus_message_unref(pending);
        self.pending = null;
        self.pending_path = null;
    }

    fn abandon(self: *Service) void {
        self.dropPending();
        dropOffer(&self.active);
        if (self.session.close()) |ticket| self.retire = ticket;
    }

    fn reset(self: *Service) void {
        self.abandon();
        for (&self.offers) |*slot| dropOffer(slot);
    }

    fn offerAt(self: *Service, path: []const u8) ?*?Offered {
        for (&self.offers) |*slot| if (slot.*) |value| {
            if (std.mem.eql(u8, path, value.path)) return slot;
        };
        return null;
    }

    fn setOwner(self: *Service, name: [:0]const u8) void {
        if (std.mem.eql(u8, std.mem.sliceTo(&self.owner, 0), name)) return;
        self.reset();
        self.owner[0] = 0;
        if (name.len == 0 or name[0] != ':' or name.len > self.owner.len) return;
        @memcpy(self.owner[0..name.len], name);
        self.owner[name.len] = 0;
    }

    fn receive(self: *Service, m: *dbus.DBusMessage, now: u64) !void {
        if (dbus.dbus_message_is_signal(m, dbus.DBUS_INTERFACE_DBUS, "NameOwnerChanged") != 0 and
            dbus.dbus_message_has_sender(m, dbus.DBUS_SERVICE_DBUS) != 0 and
            dbus.dbus_message_has_path(m, dbus.DBUS_PATH_DBUS) != 0 and has(m, "sss"))
        {
            var iter = try cursor(m);
            if (!std.mem.eql(u8, codec.string(&iter), frontend)) return;
            try next(&iter);
            try next(&iter);
            self.setOwner(codec.string(&iter));
            return;
        }
        if (dbus.dbus_message_get_type(m) != dbus.DBUS_MESSAGE_TYPE_METHOD_CALL or dbus.dbus_message_get_no_reply(m) != 0) return;
        const raw_path = dbus.dbus_message_get_path(m) orelse return;
        const path = std.mem.span(raw_path);
        const at_desktop = std.mem.eql(u8, path, desktop);
        const at_request = if (self.pending_path) |active| std.mem.eql(u8, path, active) else false;
        const at_active = if (self.active) |active| std.mem.eql(u8, path, active.path) else false;
        const offered = self.offerAt(path);
        const at_session = at_active or offered != null;

        if (method(m, "org.freedesktop.DBus.Introspectable", "Introspect") and (at_desktop or at_request or at_session) and has(m, "")) {
            const reply = try newReply(m);
            defer dbus.dbus_message_unref(reply);
            var out = writer(reply);
            try codec.appendString(&out, if (at_desktop) screen_xml else if (at_request) close_xml else session_xml);
            return self.send(reply);
        }
        if (at_desktop and (method(m, properties_iface, "Get") or method(m, properties_iface, "GetAll")))
            return self.getProperties(m);
        if (self.owner[0] == 0 or dbus.dbus_message_has_sender(m, &self.owner) == 0)
            return self.fail(m, dbus.DBUS_ERROR_ACCESS_DENIED);
        if ((at_request and method(m, request_iface, "Close")) or (at_session and method(m, session_iface, "Close"))) {
            if (!has(m, "")) return self.fail(m, dbus.DBUS_ERROR_INVALID_ARGS);
            const reply = try newReply(m);
            defer dbus.dbus_message_unref(reply);
            // Sending queues the reply. The caller handles retire before
            // the next dispatch/flush turn, so no new frame is offered.
            try self.send(reply);
            if (offered) |slot| {
                dropOffer(slot);
            } else {
                if (self.pending) |pending| try self.response(pending, 2, null);
                self.abandon();
            }
            return;
        }
        if (!at_desktop) return self.fail(m, dbus.DBUS_ERROR_UNKNOWN_OBJECT);
        const op: enum { create, select, start } = if (method(m, iface, "CreateSession")) .create else if (method(m, iface, "SelectSources")) .select else if (method(m, iface, "Start")) .start else return self.fail(m, dbus.DBUS_ERROR_UNKNOWN_METHOD);
        if (!has(m, if (op == .start) "oossa{sv}" else "oosa{sv}")) return self.fail(m, dbus.DBUS_ERROR_INVALID_ARGS);
        var iter = try cursor(m);
        const request_path = codec.string(&iter);
        try next(&iter);
        const session_path = codec.string(&iter);
        try next(&iter);
        const app = codec.string(&iter);
        if (!validPath(request_path, desktop ++ "/request/") or !validPath(session_path, desktop ++ "/session/") or
            app.len > 160 or !std.unicode.utf8ValidateSlice(app) or std.mem.indexOfAny(u8, app, "\r\n") != null)
            return self.fail(m, dbus.DBUS_ERROR_INVALID_ARGS);
        if (op == .create) {
            if (self.offerAt(session_path) != null) return self.response(m, 2, null);
            if (self.active) |active| if (std.mem.eql(u8, active.path, session_path)) return self.response(m, 2, null);
            for (&self.offers) |*slot| {
                if (slot.* != null) continue;
                slot.* = .{ .message = dbus.dbus_message_ref(m) orelse return error.OutOfMemory, .path = session_path, .app = app, .expires = now +| 60_000 };
                return self.response(m, 0, null);
            }
            return self.response(m, 2, null);
        }
        const slot = self.offerAt(session_path) orelse return self.response(m, 2, null);
        const offered_session = &slot.*.?;
        if (!std.mem.eql(u8, app, offered_session.app)) return self.response(m, 2, null);
        if (op == .select) {
            try next(&iter);
            var fields: dbus.DBusMessageIter = undefined;
            dbus.dbus_message_iter_recurse(&iter, &fields);
            const choices = options(&fields) catch return self.fail(m, dbus.DBUS_ERROR_INVALID_ARGS);
            if (offered_session.selection != null or choices.types & cast.monitor == 0 or
                cast.cursorMode(choices.cursor_mode, self.metadata_available) == null) return self.response(m, 2, null);
            offered_session.selection = choices;
            offered_session.expires = now +| 60_000;
            return self.response(m, 0, null);
        }
        const selection = offered_session.selection orelse return self.response(m, 2, null);
        if (cast.cursorMode(selection.cursor_mode, self.metadata_available) == null or self.pending != null or !self.session.create()) return self.response(m, 2, null);
        errdefer self.abandon();
        try self.session.configure(selection.types, selection.cursor_mode, self.metadata_available);
        const ticket = try self.session.begin(app, now);
        std.debug.assert(ticket != 0);
        self.active = offered_session.*;
        slot.* = null;
        self.pending = dbus.dbus_message_ref(m);
        self.pending_path = request_path;
    }

    fn getProperties(self: *Service, m: *dbus.DBusMessage) !void {
        const all = method(m, properties_iface, "GetAll");
        if (!has(m, if (all) "s" else "ss")) return self.fail(m, dbus.DBUS_ERROR_INVALID_ARGS);
        var args = try cursor(m);
        if (!std.mem.eql(u8, codec.string(&args), iface)) return self.fail(m, dbus.DBUS_ERROR_UNKNOWN_INTERFACE);
        const reply = try newReply(m);
        defer dbus.dbus_message_unref(reply);
        var out = writer(reply);
        if (all) {
            var dict = try codec.open(&out, dbus.DBUS_TYPE_ARRAY, "{sv}");
            for (properties) |p| try appendPropertyU32(&dict, p.key, self.property(p.key, p.value));
            try codec.end(&out, &dict);
        } else {
            try next(&args);
            const key = codec.string(&args);
            for (properties) |p| {
                if (!std.mem.eql(u8, key, p.key)) continue;
                var variant = try codec.open(&out, dbus.DBUS_TYPE_VARIANT, "u");
                try append(&variant, dbus.DBUS_TYPE_UINT32, u32, self.property(p.key, p.value));
                try codec.end(&out, &variant);
                break;
            } else return self.fail(m, dbus.DBUS_ERROR_UNKNOWN_PROPERTY);
        }
        try self.send(reply);
    }

    fn response(self: *Service, m: *dbus.DBusMessage, code: u32, stream: ?cast.Stream) !void {
        const reply = try newReply(m);
        defer dbus.dbus_message_unref(reply);
        var out = writer(reply);
        try append(&out, dbus.DBUS_TYPE_UINT32, u32, code);
        var dict = try codec.open(&out, dbus.DBUS_TYPE_ARRAY, "{sv}");
        if (stream) |s| {
            var entry = try codec.open(&dict, dbus.DBUS_TYPE_DICT_ENTRY, null);
            try codec.appendString(&entry, "streams");
            var variant = try codec.open(&entry, dbus.DBUS_TYPE_VARIANT, "a(ua{sv})");
            var array = try codec.open(&variant, dbus.DBUS_TYPE_ARRAY, "(ua{sv})");
            var tuple = try codec.open(&array, dbus.DBUS_TYPE_STRUCT, null);
            try append(&tuple, dbus.DBUS_TYPE_UINT32, u32, s.node);
            var props = try codec.open(&tuple, dbus.DBUS_TYPE_ARRAY, "{sv}");
            try appendPropertyU32(&props, "source_type", cast.monitor);
            var serial_entry = try codec.open(&props, dbus.DBUS_TYPE_DICT_ENTRY, null);
            try codec.appendString(&serial_entry, "pipewire-serial");
            var serial = try codec.open(&serial_entry, dbus.DBUS_TYPE_VARIANT, "t");
            try append(&serial, dbus.DBUS_TYPE_UINT64, u64, s.serial);
            try codec.end(&serial_entry, &serial);
            try codec.end(&props, &serial_entry);
            try codec.end(&tuple, &props);
            try codec.end(&array, &tuple);
            try codec.end(&variant, &array);
            try codec.end(&entry, &variant);
            try codec.end(&dict, &entry);
        }
        try codec.end(&out, &dict);
        try self.send(reply);
    }

    fn fail(self: *Service, m: *dbus.DBusMessage, kind: [:0]const u8) !void {
        const reply = dbus.dbus_message_new_error(m, kind, "Wayspot ScreenCast refused the request") orelse return error.OutOfMemory;
        defer dbus.dbus_message_unref(reply);
        try self.send(reply);
    }

    fn send(self: *Service, m: *dbus.DBusMessage) !void {
        if (dbus.dbus_connection_send(self.connection, m, null) == 0) return error.OutOfMemory;
    }
};

fn dropOffer(slot: *?Offered) void {
    if (slot.*) |offered| dbus.dbus_message_unref(offered.message);
    slot.* = null;
}

const Options = struct { types: u32 = cast.monitor, cursor_mode: u32 = 1 };
fn options(entries: *dbus.DBusMessageIter) !Options {
    var result: Options = .{};
    var seen = [_]bool{ false, false };
    for (0..32) |_| {
        if (dbus.dbus_message_iter_get_arg_type(entries) == dbus.DBUS_TYPE_INVALID) return result;
        var entry: dbus.DBusMessageIter = undefined;
        dbus.dbus_message_iter_recurse(entries, &entry);
        const key = codec.string(&entry);
        const index: ?usize = if (std.mem.eql(u8, key, "types")) 0 else if (std.mem.eql(u8, key, "cursor_mode")) 1 else null;
        if (index) |i| {
            if (seen[i]) return error.DuplicateScreenCastOption;
            seen[i] = true;
            try next(&entry);
            var value: dbus.DBusMessageIter = undefined;
            dbus.dbus_message_iter_recurse(&entry, &value);
            if (dbus.dbus_message_iter_get_arg_type(&value) != dbus.DBUS_TYPE_UINT32) return error.InvalidScreenCastOption;
            var number: u32 = undefined;
            dbus.dbus_message_iter_get_basic(&value, &number);
            if (i == 0) result.types = number else result.cursor_mode = number;
        }
        if (dbus.dbus_message_iter_next(entries) == 0) return result;
    }
    return error.ScreenCastOptionLimit;
}

fn validPath(path: []const u8, prefix: []const u8) bool {
    return path.len > prefix.len and path.len <= 255 and std.mem.startsWith(u8, path, prefix);
}

fn has(m: *dbus.DBusMessage, signature: [:0]const u8) bool {
    return dbus.dbus_message_has_signature(m, signature) != 0;
}
fn method(m: *dbus.DBusMessage, interface: [:0]const u8, member: [:0]const u8) bool {
    return dbus.dbus_message_is_method_call(m, interface, member) != 0;
}
fn cursor(m: *dbus.DBusMessage) !dbus.DBusMessageIter {
    var iter: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_init(m, &iter) == 0) return error.InvalidScreenCastMessage;
    return iter;
}
fn next(iter: *dbus.DBusMessageIter) !void {
    if (dbus.dbus_message_iter_next(iter) == 0) return error.InvalidScreenCastMessage;
}
fn writer(m: *dbus.DBusMessage) dbus.DBusMessageIter {
    var iter: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(m, &iter);
    return iter;
}
fn newReply(m: *dbus.DBusMessage) !*dbus.DBusMessage {
    return dbus.dbus_message_new_method_return(m) orelse error.OutOfMemory;
}
fn append(iter: *dbus.DBusMessageIter, kind: c_int, comptime T: type, value: T) !void {
    // zig-audit: acknowledge ptr_cast
    // reason: The libdbus ABI copies the fixed-width scalar of the supplied, exact tag.
    if (dbus.dbus_message_iter_append_basic(iter, kind, @ptrCast(&value)) == 0) return error.OutOfMemory;
}
fn appendPropertyU32(dict: *dbus.DBusMessageIter, name: [:0]const u8, value: u32) !void {
    var entry = try codec.open(dict, dbus.DBUS_TYPE_DICT_ENTRY, null);
    try codec.appendString(&entry, name);
    var variant = try codec.open(&entry, dbus.DBUS_TYPE_VARIANT, "u");
    try append(&variant, dbus.DBUS_TYPE_UINT32, u32, value);
    try codec.end(&entry, &variant);
    try codec.end(dict, &entry);
}
fn disconnect(connection: *dbus.DBusConnection) void {
    dbus.dbus_connection_close(connection);
    dbus.dbus_connection_unref(connection);
}

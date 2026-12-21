//! Bounded AT-SPI proof adapter for painted Clipboard launchers.
//! This build target is private qualification, not a desktop or agent bus.
const std = @import("std");
const dbus = @import("dbus_c");
const wire = @import("../portal/dbus_codec.zig");
const Layers = @import("../shell/layers.zig");
const eq = std.mem.eql;

const registry = "org.a11y.atspi.Registry";
const root = "/org/a11y/atspi/accessible/root";
const nothing = "/org/a11y/atspi/null";
const accessible = "org.a11y.atspi.Accessible";
const application = "org.a11y.atspi.Application";
const action = "org.a11y.atspi.Action";
const properties = "org.freedesktop.DBus.Properties";
const cache_iface = "org.a11y.atspi.Cache";
const cache_path = "/org/a11y/atspi/cache";
const cache_item = "((so)(so)(so)iiassusau)";

const Occurrence = struct { launcher: Layers.AccessibleLauncher, serial: u64 };

/// Own just the test session's accessibility connection and published occurrences.
pub const Service = struct {
    connection: *dbus.DBusConnection,
    registry_owner: [64:0]u8 = @splat(0),
    current: [Layers.accessibility_slots]?Occurrence = @splat(null),
    serial: u64 = 0,
    embed_reply: u32 = 0,
    app_id: i32 = 0,

    /// Discover the standard accessibility bus in the opt-in private fixture.
    pub fn open() !Service {
        const session = dbus.dbus_bus_get_private(dbus.DBUS_BUS_SESSION, null) orelse return error.SessionBusUnavailable;
        defer disconnect(session);
        const message = dbus.dbus_message_new_method_call("org.a11y.Bus", "/org/a11y/bus", "org.a11y.Bus", "GetAddress") orelse return error.OutOfMemory;
        defer dbus.dbus_message_unref(message);
        const answer = dbus.dbus_connection_send_with_reply_and_block(session, message, 2000, null) orelse return error.AccessibilityBusUnavailable;
        defer dbus.dbus_message_unref(answer);
        if (!signature(answer, "s")) return error.AccessibilityBusUnavailable;
        var address = try cursor(answer);
        const connection = dbus.dbus_connection_open_private(wire.string(&address).ptr, null) orelse return error.AccessibilityBusUnavailable;
        errdefer disconnect(connection);
        dbus.dbus_connection_set_exit_on_disconnect(connection, 0);
        dbus.dbus_connection_set_max_message_size(connection, 16 * 1024);
        dbus.dbus_connection_set_max_message_unix_fds(connection, 0);
        if (dbus.dbus_bus_register(connection, null) == 0) return error.AccessibilityBusUnavailable;
        const owner_reply = try wire.daemonStringCall(connection, "GetNameOwner", registry);
        defer dbus.dbus_message_unref(owner_reply);
        if (!signature(owner_reply, "s")) return error.AccessibilityRegistryUnavailable;
        var owner_iter = try cursor(owner_reply);
        const owner = wire.string(&owner_iter);
        var result: Service = .{ .connection = connection };
        if (owner.len == 0 or owner.len >= result.registry_owner.len or owner[0] != ':') return error.AccessibilityRegistryUnavailable;
        @memcpy(result.registry_owner[0..owner.len], owner);
        const embed = dbus.dbus_message_new_method_call(result.registry_owner[0..owner.len :0].ptr, root, "org.a11y.atspi.Socket", "Embed") orelse return error.OutOfMemory;
        defer dbus.dbus_message_unref(embed);
        var args = writer(embed);
        try reference(&args, result.unique(), root);
        if (dbus.dbus_connection_send(connection, embed, &result.embed_reply) == 0) return error.OutOfMemory;
        return result;
    }

    /// The registry withdraws the application when its connection closes.
    pub fn close(self: *Service) void {
        disconnect(self.connection);
    }

    /// Poll read and pending write readiness without a timer or worker.
    pub fn interest(self: *const Service) !std.posix.pollfd {
        var fd: c_int = -1;
        if (dbus.dbus_connection_get_unix_fd(self.connection, &fd) == 0 or fd < 0) return error.AccessibilityBusUnavailable;
        return .{ .fd = fd, .events = std.posix.POLL.IN |
            (if (dbus.dbus_connection_has_messages_to_send(self.connection) != 0) @as(i16, std.posix.POLL.OUT) else 0), .revents = 0 };
    }

    /// Dispatch a bounded batch. Replaced paint never keeps an old object path.
    pub fn advance(self: *Service, layer: ?*Layers, now: u64) !bool {
        if (dbus.dbus_connection_read_write(self.connection, 0) == 0) return error.AccessibilityBusDisconnected;
        try self.project(layer);
        for (0..16) |_| {
            const message = dbus.dbus_connection_pop_message(self.connection) orelse return false;
            defer dbus.dbus_message_unref(message);
            if (self.embed_reply != 0 and dbus.dbus_message_get_reply_serial(message) == self.embed_reply) {
                if (dbus.dbus_message_get_type(message) != dbus.DBUS_MESSAGE_TYPE_METHOD_RETURN or !signature(message, "(so)"))
                    return error.AccessibilityRegistryUnavailable;
                self.embed_reply = 0;
            }
            if (dbus.dbus_message_get_type(message) == dbus.DBUS_MESSAGE_TYPE_METHOD_CALL)
                try self.dispatch(message, layer, now);
        }
        return true;
    }

    /// Reconcile exact painted occurrences without moving surviving object paths.
    pub fn project(self: *Service, layer: ?*Layers) !void {
        for (&self.current, 0..) |*slot, index| {
            const next = if (layer) |panel| panel.accessibleClipboardAt(index) else null;
            var buffer: [80]u8 = undefined;
            if (slot.*) |*prior| {
                if (next) |launcher| {
                    if (prior.launcher.sameOccurrence(launcher)) {
                        prior.launcher = launcher;
                        continue;
                    }
                }
                const gone = dbus.dbus_message_new_signal(cache_path, cache_iface, "RemoveAccessible") orelse return error.OutOfMemory;
                defer dbus.dbus_message_unref(gone);
                var out = writer(gone);
                try reference(&out, self.unique(), try childPath(&buffer, prior.serial));
                try self.send(gone);
                slot.* = null;
            }
            if (next) |launcher| {
                self.serial = try std.math.add(u64, self.serial, 1);
                slot.* = .{ .launcher = launcher, .serial = self.serial };
                const added = dbus.dbus_message_new_signal(cache_path, cache_iface, "AddAccessible") orelse return error.OutOfMemory;
                defer dbus.dbus_message_unref(added);
                var out = writer(added);
                try self.cacheItem(&out, index);
                try self.send(added);
            }
        }
    }

    fn childPath(buffer: []u8, serial: u64) ![:0]const u8 {
        return std.fmt.bufPrintSentinel(buffer, "/org/a11y/atspi/accessible/clipboard_{d}", .{serial}, 0);
    }

    fn childCount(self: *const Service) i32 {
        var count: i32 = 0;
        for (self.current) |slot| count += @intFromBool(slot != null);
        return count;
    }

    fn childIndex(self: *const Service, slot: usize) i32 {
        var count: i32 = 0;
        for (self.current[0..slot]) |entry| count += @intFromBool(entry != null);
        return count;
    }

    fn registryName(self: *const Service) [:0]const u8 {
        return std.mem.sliceTo(&self.registry_owner, 0);
    }

    fn objectName(self: *const Service, slot: ?usize) [:0]const u8 {
        return if (slot) |i| self.current[i].?.launcher.hit.semantic.?.name.text() else "Wayspot";
    }

    fn cacheItem(self: *const Service, out: *dbus.DBusMessageIter, slot: ?usize) !void {
        const app = slot == null;
        var buffer: [80]u8 = undefined;
        const path = if (slot) |i| try childPath(&buffer, self.current[i].?.serial) else root;
        var item = try wire.open(out, dbus.DBUS_TYPE_STRUCT, null);
        try reference(&item, self.unique(), if (app) root else path);
        try reference(&item, self.unique(), root);
        try reference(&item, if (app) self.registryName() else self.unique(), root);
        try append(&item, dbus.DBUS_TYPE_INT32, if (slot) |i| self.childIndex(i) else @as(i32, -1));
        try append(&item, dbus.DBUS_TYPE_INT32, if (app) self.childCount() else @as(i32, 0));
        try interfaceList(&item, app);
        try wire.appendString(&item, self.objectName(slot));
        try append(&item, dbus.DBUS_TYPE_UINT32, role(app));
        try wire.appendString(&item, "");
        try stateList(&item, app);
        try wire.end(out, &item);
    }

    fn unique(self: *const Service) [:0]const u8 {
        return std.mem.span(dbus.dbus_bus_get_unique_name(self.connection));
    }

    fn dispatch(self: *Service, message: *dbus.DBusMessage, layer: ?*Layers, now: u64) !void {
        var path_buf: [80]u8 = undefined;
        const at = std.mem.span(dbus.dbus_message_get_path(message) orelse return);
        const app = eq(u8, at, root);
        const cache = eq(u8, at, cache_path);
        const slot: ?usize = if (app or cache) null else for (self.current, 0..) |entry, i| {
            const occurrence = entry orelse continue;
            if (eq(u8, at, try childPath(&path_buf, occurrence.serial))) break i;
        } else return self.reject(message, dbus.DBUS_ERROR_UNKNOWN_OBJECT);
        const reply = dbus.dbus_message_new_method_return(message) orelse return error.OutOfMemory;
        defer dbus.dbus_message_unref(reply);
        var out = writer(reply);
        if (cache) {
            if (!method(message, cache_iface, "GetItems") or !signature(message, "")) return self.reject(message, dbus.DBUS_ERROR_UNKNOWN_METHOD);
            var items = try wire.open(&out, dbus.DBUS_TYPE_ARRAY, cache_item);
            try self.cacheItem(&items, null);
            for (self.current, 0..) |entry, i| if (entry != null) try self.cacheItem(&items, i);
            try wire.end(&out, &items);
        } else if (method(message, properties, "Get") and signature(message, "ss")) {
            var args = try cursor(message);
            const iface = wire.string(&args);
            if (dbus.dbus_message_iter_next(&args) == 0) return error.AccessibilityArguments;
            const label = wire.string(&args);
            if (!try self.property(&out, slot, iface, label)) return self.reject(message, dbus.DBUS_ERROR_UNKNOWN_PROPERTY);
        } else if (app and method(message, properties, "Set") and signature(message, "ssv")) {
            const sender = dbus.dbus_message_get_sender(message) orelse return self.reject(message, dbus.DBUS_ERROR_ACCESS_DENIED);
            if (!eq(u8, std.mem.span(sender), self.registryName()))
                return self.reject(message, dbus.DBUS_ERROR_ACCESS_DENIED);
            var args = try cursor(message);
            if (!eq(u8, wire.string(&args), application) or dbus.dbus_message_iter_next(&args) == 0 or
                !eq(u8, wire.string(&args), "Id") or dbus.dbus_message_iter_next(&args) == 0)
                return self.reject(message, dbus.DBUS_ERROR_INVALID_ARGS);
            var value: dbus.DBusMessageIter = undefined;
            dbus.dbus_message_iter_recurse(&args, &value);
            if (dbus.dbus_message_iter_get_arg_type(&value) != dbus.DBUS_TYPE_INT32)
                return self.reject(message, dbus.DBUS_ERROR_INVALID_ARGS);
            self.app_id = readIndex(&value);
        } else if (method(message, accessible, "GetChildAtIndex") and signature(message, "i")) {
            var args = try cursor(message);
            const requested = readIndex(&args);
            const child = if (app and requested >= 0) for (self.current, 0..) |entry, i| {
                const occurrence = entry orelse continue;
                if (self.childIndex(i) == requested) break occurrence;
            } else null else null;
            if (child) |occurrence| {
                try reference(&out, self.unique(), try childPath(&path_buf, occurrence.serial));
            } else try reference(&out, "", nothing);
        } else if (method(message, accessible, "GetChildren") and signature(message, "")) {
            var children = try wire.open(&out, dbus.DBUS_TYPE_ARRAY, "(so)");
            if (app) for (self.current) |entry| {
                if (entry) |occurrence| try reference(&children, self.unique(), try childPath(&path_buf, occurrence.serial));
            };
            try wire.end(&out, &children);
        } else if (method(message, accessible, "GetIndexInParent") and signature(message, "")) {
            try append(&out, dbus.DBUS_TYPE_INT32, if (slot) |i| self.childIndex(i) else @as(i32, -1));
        } else if (method(message, accessible, "GetRole") and signature(message, "")) {
            try append(&out, dbus.DBUS_TYPE_UINT32, role(app));
        } else if ((method(message, accessible, "GetRoleName") or method(message, accessible, "GetLocalizedRoleName")) and signature(message, "")) {
            try wire.appendString(&out, if (app) "application" else "push button");
        } else if (method(message, accessible, "GetApplication") and signature(message, "")) {
            try reference(&out, self.unique(), root);
        } else if (method(message, accessible, "GetInterfaces") and signature(message, "")) {
            try interfaceList(&out, app);
        } else if (method(message, accessible, "GetState") and signature(message, "")) {
            try stateList(&out, app);
        } else if (!app and method(message, action, "GetActions") and signature(message, "")) {
            var actions = try wire.open(&out, dbus.DBUS_TYPE_ARRAY, "(sss)");
            var item = try wire.open(&actions, dbus.DBUS_TYPE_STRUCT, null);
            try wire.appendString(&item, "activate");
            try wire.appendString(&item, "Toggle Clipboard");
            try wire.appendString(&item, "");
            try wire.end(&actions, &item);
            try wire.end(&out, &actions);
        } else if (!app and signature(message, "i") and
            (method(message, action, "GetName") or method(message, action, "GetLocalizedName") or
                method(message, action, "GetDescription") or method(message, action, "GetKeyBinding")))
        {
            var args = try cursor(message);
            if (readIndex(&args) != 0) return self.reject(message, dbus.DBUS_ERROR_INVALID_ARGS);
            try wire.appendString(&out, if (method(message, action, "GetDescription")) "Toggle Clipboard" else if (method(message, action, "GetKeyBinding")) "" else "activate");
        } else if (!app and method(message, action, "DoAction") and signature(message, "i")) {
            var args = try cursor(message);
            const accepted = accepted: {
                if (readIndex(&args) != 0 or self.embed_reply != 0) break :accepted false;
                const panel = layer orelse break :accepted false;
                const i = slot orelse break :accepted false;
                break :accepted panel.activateAccessibleClipboard(i, self.current[i].?.launcher, now) catch false;
            };
            try append(&out, dbus.DBUS_TYPE_BOOLEAN, @as(u32, @intFromBool(accepted)));
        } else return self.reject(message, dbus.DBUS_ERROR_UNKNOWN_METHOD);
        try self.send(reply);
    }

    fn property(self: *const Service, out: *dbus.DBusMessageIter, slot: ?usize, iface: []const u8, label: []const u8) !bool {
        const app = slot == null;
        if (eq(u8, iface, accessible)) {
            if (eq(u8, label, "Name")) {
                try textVariant(out, self.objectName(slot));
            } else if (eq(u8, label, "ChildCount")) {
                try intVariant(out, if (app) self.childCount() else 0);
            } else if (eq(u8, label, "Parent")) {
                var inner = try wire.open(out, dbus.DBUS_TYPE_VARIANT, "(so)");
                try reference(&inner, if (app) self.registryName() else self.unique(), root);
                try wire.end(out, &inner);
            } else if (eq(u8, label, "Description")) {
                try textVariant(out, "");
            } else return false;
        } else if (!app and eq(u8, iface, action) and eq(u8, label, "NActions")) {
            try intVariant(out, 1);
        } else if (app and eq(u8, iface, application)) {
            if (eq(u8, label, "Id")) try intVariant(out, self.app_id) else if (eq(u8, label, "ToolkitName")) try textVariant(out, "Wattle") else if (eq(u8, label, "AtspiVersion")) try textVariant(out, "2.1") else return false;
        } else return false;
        return true;
    }

    fn reject(self: *Service, message: *dbus.DBusMessage, name: [*:0]const u8) !void {
        const reply = dbus.dbus_message_new_error(message, name, "Unsupported accessibility proof request") orelse return error.OutOfMemory;
        defer dbus.dbus_message_unref(reply);
        try self.send(reply);
    }

    fn send(self: *Service, message: *dbus.DBusMessage) !void {
        if (dbus.dbus_connection_send(self.connection, message, null) == 0) return error.OutOfMemory;
    }
};

fn role(app: bool) u32 {
    return if (app) 75 else 43; // ATSPI_ROLE_APPLICATION / BUTTON.
}

fn interfaceList(out: *dbus.DBusMessageIter, app: bool) !void {
    var interfaces = try wire.open(out, dbus.DBUS_TYPE_ARRAY, "s");
    try wire.appendString(&interfaces, accessible);
    try wire.appendString(&interfaces, if (app) application else action);
    try wire.end(out, &interfaces);
}

fn stateList(out: *dbus.DBusMessageIter, app: bool) !void {
    var states = try wire.open(out, dbus.DBUS_TYPE_ARRAY, "u");
    // ATSPI_STATE_ENABLED | SENSITIVE | SHOWING | VISIBLE.
    try append(&states, dbus.DBUS_TYPE_UINT32, @as(u32, if (app) 0 else (1 << 8) | (1 << 24) | (1 << 25) | (1 << 30)));
    try append(&states, dbus.DBUS_TYPE_UINT32, @as(u32, 0));
    try wire.end(out, &states);
}

fn disconnect(connection: *dbus.DBusConnection) void {
    dbus.dbus_connection_close(connection);
    dbus.dbus_connection_unref(connection);
}

fn method(message: *dbus.DBusMessage, iface: [:0]const u8, member: [:0]const u8) bool {
    return dbus.dbus_message_is_method_call(message, iface.ptr, member.ptr) != 0;
}

fn signature(message: *dbus.DBusMessage, value: [:0]const u8) bool {
    return dbus.dbus_message_has_signature(message, value.ptr) != 0;
}

fn cursor(message: *dbus.DBusMessage) !dbus.DBusMessageIter {
    var args: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_init(message, &args) == 0) return error.AccessibilityArguments;
    return args;
}

fn writer(message: *dbus.DBusMessage) dbus.DBusMessageIter {
    var args: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(message, &args);
    return args;
}

fn readIndex(args: *dbus.DBusMessageIter) i32 {
    var value: i32 = undefined;
    // zig-audit: acknowledge ptr_cast
    // reason: Callers check the libdbus i32 signature before reading.
    dbus.dbus_message_iter_get_basic(args, @ptrCast(&value));
    return value;
}

// zig-audit: acknowledge anytype
// reason: A common libdbus basic-value boundary covers the exact signed, unsigned and path types.
fn append(args: *dbus.DBusMessageIter, kind: c_int, value: anytype) !void {
    // zig-audit: acknowledge ptr_cast
    // reason: Each caller supplies the concrete libdbus basic type it declares.
    if (dbus.dbus_message_iter_append_basic(args, kind, @ptrCast(&value)) == 0) return error.OutOfMemory;
}

fn reference(args: *dbus.DBusMessageIter, name: [:0]const u8, path: [:0]const u8) !void {
    var inner = try wire.open(args, dbus.DBUS_TYPE_STRUCT, null);
    try wire.appendString(&inner, name);
    try append(&inner, dbus.DBUS_TYPE_OBJECT_PATH, path.ptr);
    try wire.end(args, &inner);
}

fn textVariant(out: *dbus.DBusMessageIter, text: [:0]const u8) !void {
    var inner = try wire.open(out, dbus.DBUS_TYPE_VARIANT, "s");
    try wire.appendString(&inner, text);
    try wire.end(out, &inner);
}

fn intVariant(out: *dbus.DBusMessageIter, value: i32) !void {
    var inner = try wire.open(out, dbus.DBUS_TYPE_VARIANT, "i");
    try append(&inner, dbus.DBUS_TYPE_INT32, value);
    try wire.end(out, &inner);
}

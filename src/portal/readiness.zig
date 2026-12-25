//! One-shot readiness for the installed user portal frontend. This never
//! requests consent, starts capture, owns a bus name, or launches the resident.
const std = @import("std");
const dbus = @import("dbus_c");
const codec = @import("dbus_codec.zig");
const screenshot = @import("bus.zig");
const cast = @import("cast_bus.zig");
const desktop = "/org/freedesktop/portal/desktop";
const properties = "org.freedesktop.DBus.Properties";
const owner_rule = "type='signal',sender='org.freedesktop.DBus',path='/org/freedesktop/DBus',interface='org.freedesktop.DBus',member='NameOwnerChanged',arg0='";
const backend_names = [_][:0]const u8{ screenshot.name, cast.resident_backend };
const Owner = [255:0]u8;
const timeout_ms = 4000;

/// Readiness is distinct from an unrelated desktop bypass.
pub const Outcome = enum { ready, bypass };

/// Only the explicitly published Snowman Wayland tuple participates. The
/// local runtime/bus pair must agree; a foreign desktop is not a failure.
pub fn run(init: std.process.Init) !Outcome {
    const env = init.environ_map;
    if (!std.mem.eql(u8, env.get("XDG_CURRENT_DESKTOP") orelse "", "Snowman")) return .bypass;
    const display = env.get("WAYLAND_DISPLAY") orelse return error.InvalidPortalEnvironment;
    if (!std.mem.eql(u8, env.get("XDG_SESSION_TYPE") orelse "", "wayland") or !validDisplay(display)) return error.InvalidPortalEnvironment;
    const runtime = env.get("XDG_RUNTIME_DIR") orelse return error.InvalidPortalEnvironment;
    var root_storage: [64]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_storage, "/run/user/{d}", .{std.os.linux.getuid()});
    if (!validRuntime(root, runtime)) return error.InvalidPortalEnvironment;
    var bus_storage: [256]u8 = undefined;
    const address = try std.fmt.bufPrint(&bus_storage, "unix:path={s}/bus", .{runtime});
    if (!std.mem.eql(u8, env.get("DBUS_SESSION_BUS_ADDRESS") orelse "", address)) return error.InvalidPortalEnvironment;
    const end = now(init.io) + timeout_ms;
    const connection = dbus.dbus_bus_get_private(dbus.DBUS_BUS_SESSION, null) orelse return error.PortalBusUnavailable;
    defer {
        dbus.dbus_connection_close(connection);
        dbus.dbus_connection_unref(connection);
    }
    dbus.dbus_connection_set_exit_on_disconnect(connection, 0);
    dbus.dbus_connection_set_max_message_size(connection, 64 * 1024);
    dbus.dbus_connection_set_max_message_unix_fds(connection, 0);
    try wait(init.io, connection, end, std.os.linux.getuid());
    return .ready;
}

fn validDisplay(display: []const u8) bool {
    if (!std.mem.startsWith(u8, display, "wayland-") or display.len <= "wayland-".len) return false;
    for (display["wayland-".len..]) |c| if (c < '0' or c > '9') return false;
    return true;
}

fn validRuntime(root: []const u8, runtime: []const u8) bool {
    if (std.mem.eql(u8, root, runtime)) return true;
    if (!std.mem.startsWith(u8, runtime, root) or runtime.len <= root.len or runtime[root.len] != '/') return false;
    var components = std.mem.splitScalar(u8, runtime[root.len + 1 ..], '/');
    while (components.next()) |component| {
        if (component.len == 0 or std.mem.eql(u8, component, ".") or std.mem.eql(u8, component, "..")) return false;
    }
    return true;
}

fn now(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).toMilliseconds());
}

fn remaining(io: std.Io, end: u64) !c_int {
    const ms = end -| now(io);
    if (ms == 0) return error.PortalReadinessTimedOut;
    return @intCast(@min(ms, timeout_ms));
}

fn call(io: std.Io, connection: *dbus.DBusConnection, end: u64, destination: [:0]const u8, path: [:0]const u8, interface: [:0]const u8, member: [:0]const u8, argument: [:0]const u8) !*dbus.DBusMessage {
    const message = dbus.dbus_message_new_method_call(destination, path, interface, member) orelse return error.OutOfMemory;
    defer dbus.dbus_message_unref(message);
    dbus.dbus_message_set_auto_start(message, 0);
    var args: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(message, &args);
    try codec.appendString(&args, argument);
    // The translated DBusError is opaque; retain the real pending reply,
    // including the daemon's typed absent-owner and timeout errors.
    var pending: ?*dbus.DBusPendingCall = null;
    if (dbus.dbus_connection_send_with_reply(connection, message, &pending, try remaining(io, end)) == 0) return error.PortalReadinessCallFailed;
    const request = pending orelse return error.PortalBusDisconnected;
    defer dbus.dbus_pending_call_unref(request);
    dbus.dbus_pending_call_block(request);
    const reply = dbus.dbus_pending_call_steal_reply(request) orelse return error.PortalReadinessCallFailed;
    errdefer dbus.dbus_message_unref(reply);
    if (dbus.dbus_message_get_type(reply) == dbus.DBUS_MESSAGE_TYPE_ERROR) {
        const error_name = dbus.dbus_message_get_error_name(reply) orelse return error.PortalReadinessCallFailed;
        if (std.mem.eql(u8, std.mem.span(error_name), dbus.DBUS_ERROR_NAME_HAS_NO_OWNER)) return error.PortalOwnerAbsent;
        if (std.mem.eql(u8, std.mem.span(error_name), dbus.DBUS_ERROR_NO_REPLY)) return error.PortalReadinessTimedOut;
        return error.PortalReadinessCallFailed;
    }
    if (dbus.dbus_message_get_type(reply) != dbus.DBUS_MESSAGE_TYPE_METHOD_RETURN or dbus.dbus_message_has_sender(reply, destination) == 0) return error.InvalidPortalReadinessReply;
    return reply;
}

fn daemon(io: std.Io, connection: *dbus.DBusConnection, end: u64, member: [:0]const u8, arg: [:0]const u8) !*dbus.DBusMessage {
    return call(io, connection, end, dbus.DBUS_SERVICE_DBUS, dbus.DBUS_PATH_DBUS, dbus.DBUS_INTERFACE_DBUS, member, arg);
}

fn owner(io: std.Io, connection: *dbus.DBusConnection, end: u64, name: [:0]const u8) !?Owner {
    const reply = daemon(io, connection, end, "GetNameOwner", name) catch |err| switch (err) {
        error.PortalOwnerAbsent => return null,
        else => return err,
    };
    defer dbus.dbus_message_unref(reply);
    if (dbus.dbus_message_has_signature(reply, "s") == 0) return error.InvalidPortalReadinessReply;
    var iter: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_init(reply, &iter) == 0) return error.InvalidPortalReadinessReply;
    const value = codec.string(&iter);
    if (value.len == 0 or value[0] != ':' or value.len > 255) return error.InvalidPortalReadinessReply;
    var result: Owner = @splat(0);
    @memcpy(result[0..value.len], value);
    return result;
}

fn snapshot(io: std.Io, connection: *dbus.DBusConnection, end: u64) !?[2]Owner {
    const first = try owner(io, connection, end, backend_names[0]) orelse return null;
    const second = try owner(io, connection, end, backend_names[1]) orelse return null;
    return .{ first, second };
}

fn uint(iter: *dbus.DBusMessageIter) !u32 {
    if (dbus.dbus_message_iter_get_arg_type(iter) != dbus.DBUS_TYPE_UINT32) return error.InvalidPortalReadinessReply;
    var value: u32 = undefined;
    // zig-audit: acknowledge ptr_cast
    // reason: The checked libdbus uint32 ABI writes exactly one u32.
    dbus.dbus_message_iter_get_basic(iter, @ptrCast(&value));
    return value;
}

fn identity(io: std.Io, connection: *dbus.DBusConnection, end: u64, name: [:0]const u8, member: [:0]const u8) !u32 {
    const reply = try daemon(io, connection, end, member, name);
    defer dbus.dbus_message_unref(reply);
    if (dbus.dbus_message_has_signature(reply, "u") == 0) return error.InvalidPortalReadinessReply;
    var iter: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_init(reply, &iter) == 0) return error.InvalidPortalReadinessReply;
    return uint(&iter);
}

fn checkProperties(io: std.Io, connection: *dbus.DBusConnection, end: u64, name: [:0]const u8, comptime iface: [:0]const u8, comptime keys: []const []const u8, minima: [keys.len]u32) !void {
    const reply = try call(io, connection, end, name, desktop, properties, "GetAll", iface);
    defer dbus.dbus_message_unref(reply);
    if (dbus.dbus_message_has_signature(reply, "a{sv}") == 0) return error.InvalidPortalReadinessReply;
    var values: [keys.len]?u32 = @splat(null);
    var iter: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_init(reply, &iter) == 0) return error.InvalidPortalReadinessReply;
    var fields: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_recurse(&iter, &fields);
    while (dbus.dbus_message_iter_get_arg_type(&fields) == dbus.DBUS_TYPE_DICT_ENTRY) {
        var entry: dbus.DBusMessageIter = undefined;
        dbus.dbus_message_iter_recurse(&fields, &entry);
        const key = codec.string(&entry);
        for (keys, 0..) |expected, i| {
            if (!std.mem.eql(u8, key, expected)) continue;
            if (values[i] != null or dbus.dbus_message_iter_next(&entry) == 0) return error.InvalidPortalReadinessReply;
            var value: dbus.DBusMessageIter = undefined;
            dbus.dbus_message_iter_recurse(&entry, &value);
            values[i] = try uint(&value);
            break;
        }
        // zig-audit: acknowledge discard
        // reason: The next loop condition observes the iterator at its end.
        _ = dbus.dbus_message_iter_next(&fields);
    }
    for (values, minima, 0..) |maybe, minimum, i| {
        const value = maybe orelse return error.PortalCapabilityMissing;
        if (if (i == 0) value < minimum else value & minimum != minimum) return error.PortalCapabilityMissing;
    }
}

fn changed(io: std.Io, connection: *dbus.DBusConnection, end: u64) !bool {
    while (dbus.dbus_connection_pop_message(connection)) |message| {
        defer dbus.dbus_message_unref(message);
        // zig-audit: acknowledge discard
        // reason: The absolute deadline also bounds unrelated queued traffic.
        _ = try remaining(io, end);
        if (dbus.dbus_message_is_signal(message, dbus.DBUS_INTERFACE_DBUS, "NameOwnerChanged") == 0 or
            dbus.dbus_message_has_sender(message, dbus.DBUS_SERVICE_DBUS) == 0 or dbus.dbus_message_has_path(message, dbus.DBUS_PATH_DBUS) == 0 or
            dbus.dbus_message_has_signature(message, "sss") == 0) continue;
        var iter: dbus.DBusMessageIter = undefined;
        if (dbus.dbus_message_iter_init(message, &iter) == 0) continue;
        const name = codec.string(&iter);
        for (backend_names) |expected| if (std.mem.eql(u8, name, expected)) return true;
    }
    return false;
}

/// Subscribe before snapshot. Wait only for real bus traffic; the absolute
/// deadline bounds both ownership and property queries, including stalled peers.
fn wait(io: std.Io, connection: *dbus.DBusConnection, end: u64, uid: u32) !void {
    inline for (backend_names) |name| {
        const reply = try daemon(io, connection, end, "AddMatch", owner_rule ++ name ++ "'");
        dbus.dbus_message_unref(reply);
    }
    while (true) {
        if (try snapshot(io, connection, end)) |owners| {
            const first = std.mem.sliceTo(&owners[0], 0);
            const second = std.mem.sliceTo(&owners[1], 0);
            const pid = try identity(io, connection, end, first, "GetConnectionUnixProcessID");
            if (pid == 0 or pid != try identity(io, connection, end, second, "GetConnectionUnixProcessID") or
                uid != try identity(io, connection, end, first, "GetConnectionUnixUser") or uid != try identity(io, connection, end, second, "GetConnectionUnixUser")) return error.PortalOwnersDiffer;
            try checkProperties(io, connection, end, first, screenshot.screenshot_interface, &.{ "version", "AvailableTargets" }, .{ 3, 3 });
            try checkProperties(io, connection, end, second, cast.iface, &.{ "version", "AvailableSourceTypes", "AvailableCursorModes" }, .{ 6, 1, 3 });
            const current = try snapshot(io, connection, end) orelse return error.PortalOwnerReplaced;
            if (!std.meta.eql(owners, current)) return error.PortalOwnerReplaced;
            // zig-audit: acknowledge discard
            // reason: Never return readiness after the absolute deadline.
            _ = try remaining(io, end);
            return;
        }
        while (!try changed(io, connection, end)) {
            if (dbus.dbus_connection_read_write(connection, try remaining(io, end)) == 0) return error.PortalBusDisconnected;
        }
    }
}

test "readiness admits only ordinary display names" {
    try std.testing.expect(validDisplay("wayland-0"));
    try std.testing.expect(validDisplay("wayland-37"));
    try std.testing.expect(!validDisplay("wayland-"));
    try std.testing.expect(!validDisplay("../wayland-0"));
    try std.testing.expect(!validDisplay("wayland-0/other"));
    try std.testing.expect(validRuntime("/run/user/1000", "/run/user/1000"));
    try std.testing.expect(validRuntime("/run/user/1000", "/run/user/1000/private/run"));
    try std.testing.expect(!validRuntime("/run/user/1000", "/run/user/1000/../1001"));
    try std.testing.expect(!validRuntime("/run/user/1000", "/run/user/10001"));
}

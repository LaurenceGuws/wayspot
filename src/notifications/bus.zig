//! Owns the private notification bus connection, bounded decoding and replies.

const std = @import("std");
const builtin = @import("builtin");
const dbus = @import("dbus_c");
const admission = @import("history.zig");
const Request = admission.Request;
const SoundHints = @import("sound.zig").Hints;
const IconHints = struct { desktop_entry: ?[]const u8 = null, image_path: ?[]const u8 = null };

/// Wire values for NotificationClosed.
pub const CloseReason = enum(u32) {
    expired = 1,
    dismissed = 2,
    requested = 3,
};

/// Failures with a defined D-Bus error reply.
pub const ReplyError = enum {
    unknown_method,
    invalid_signature,
    invalid_utf8,
    field_too_long,
    too_many_actions,
    too_many_hints,
    id_exhausted,
    out_of_memory,
};

/// Decoded arguments borrow storage from the current message.
pub const Method = union(enum) {
    get_capabilities,
    notify: Request,
    close: u32,
    get_server_information,
};

/// Result of one nonblocking intake attempt.
pub const Event = union(enum) {
    method: Method,
    reject: ReplyError,
    idle,
    ignored,
    bus_lost,
    name_lost,
};

const dbus_name = "org.freedesktop.Notifications";
const dbus_path = "/org/freedesktop/Notifications";
const dbus_interface = "org.freedesktop.Notifications";
const message_capacity = 64 * 1024;
const send_turn_capacity = 8;
const send_wait_milliseconds = 25;

/// One private connection and at most one borrowed request at a time.
pub const Dbus = struct {
    connection: ?*dbus.DBusConnection = null,
    message: ?*dbus.DBusMessage = null,

    /// Borrows the bus poll descriptor, or -1 while disconnected.
    pub fn fd(self: *const Dbus) !std.posix.fd_t {
        const connection = self.connection orelse return -1;
        var value: c_int = -1;
        if (dbus.dbus_connection_get_unix_fd(connection, &value) == 0 or value < 0) return error.BusSocketUnavailable;
        return value;
    }

    /// Open a private session connection with bounded messages.
    pub fn open(self: *Dbus) !void {
        std.debug.assert(self.connection == null);
        std.debug.assert(self.message == null);

        const connection = dbus.dbus_bus_get_private(dbus.DBUS_BUS_SESSION, null) orelse {
            return error.SessionBusUnavailable;
        };
        self.connection = connection;
        dbus.dbus_connection_set_exit_on_disconnect(connection, 0);
        dbus.dbus_connection_set_max_message_size(connection, message_capacity);
        dbus.dbus_connection_set_max_message_unix_fds(connection, 0);
        std.debug.assert(dbus.dbus_connection_get_max_message_size(connection) == message_capacity);
        std.debug.assert(dbus.dbus_connection_get_max_message_unix_fds(connection) == 0);
    }

    /// Claim the notification name without queueing behind another daemon.
    pub fn own(self: *Dbus) !void {
        const connection = self.connection orelse return error.ConnectionMissing;
        const result = dbus.dbus_bus_request_name(
            connection,
            dbus_name,
            dbus.DBUS_NAME_FLAG_DO_NOT_QUEUE,
            null,
        );
        if (result != dbus.DBUS_REQUEST_NAME_REPLY_PRIMARY_OWNER and
            result != dbus.DBUS_REQUEST_NAME_REPLY_ALREADY_OWNER)
        {
            return error.NameOwned;
        }
    }

    /// Receive one event. Release its message before advancing again.
    pub fn next(self: *Dbus) !Event {
        std.debug.assert(self.connection != null);
        std.debug.assert(self.message == null);

        const connection = self.connection.?;
        if (dbus.dbus_connection_read_write(connection, 0) == 0) return .bus_lost;
        const message = dbus.dbus_connection_pop_message(connection) orelse return .idle;
        self.message = message;

        return classifyMessage(message);
    }

    fn classifyMessage(message: *dbus.DBusMessage) Event {
        if (dbus.dbus_message_is_signal(message, dbus.DBUS_INTERFACE_DBUS, "NameLost") != 0) {
            // Directed signals need not satisfy a match rule. Only the bus
            // daemon's own ownership notification can revoke our bus name.
            if (dbus.dbus_message_has_sender(message, dbus.DBUS_SERVICE_DBUS) == 0 or
                dbus.dbus_message_has_path(message, dbus.DBUS_PATH_DBUS) == 0) return .ignored;
            const lost = readOneString(message) orelse return .ignored;
            return if (std.mem.eql(u8, lost, dbus_name)) .name_lost else .ignored;
        }
        if (dbus.dbus_message_get_type(message) != dbus.DBUS_MESSAGE_TYPE_METHOD_CALL)
            return .ignored;
        if (dbus.dbus_message_has_path(message, dbus_path) == 0 or
            dbus.dbus_message_has_interface(message, dbus_interface) == 0)
        {
            return .{ .reject = .unknown_method };
        }

        const member_pointer = dbus.dbus_message_get_member(message) orelse {
            return .{ .reject = .unknown_method };
        };
        const member = std.mem.span(member_pointer);
        if (std.mem.eql(u8, member, "GetCapabilities")) {
            return noArguments(message, .get_capabilities);
        }
        if (std.mem.eql(u8, member, "Notify")) return parseNotify(message);
        if (std.mem.eql(u8, member, "CloseNotification")) return parseClose(message);
        if (std.mem.eql(u8, member, "GetServerInformation")) {
            return noArguments(message, .get_server_information);
        }
        return .{ .reject = .unknown_method };
    }

    /// Report the supported capabilities for the current call.
    pub fn replyCapabilities(self: *Dbus) !void {
        const request = self.message orelse return error.MessageMissing;
        if (dbus.dbus_message_get_no_reply(request) != 0) return;
        const reply = dbus.dbus_message_new_method_return(request) orelse {
            return error.OutOfMemory;
        };
        defer dbus.dbus_message_unref(reply);
        var root: dbus.DBusMessageIter = undefined;
        dbus.dbus_message_iter_init_append(reply, &root);
        try appendCapabilities(&root);
        try self.send(reply);
    }

    /// Return the accepted notification id.
    pub fn replyNotify(self: *Dbus, id: u32) !void {
        const request = self.message orelse return error.MessageMissing;
        if (dbus.dbus_message_get_no_reply(request) != 0) return;
        std.debug.assert(id != 0);
        const reply = dbus.dbus_message_new_method_return(request) orelse {
            return error.OutOfMemory;
        };
        defer dbus.dbus_message_unref(reply);
        var iter: dbus.DBusMessageIter = undefined;
        dbus.dbus_message_iter_init_append(reply, &iter);
        var value: dbus.dbus_uint32_t = id;
        if (dbus.dbus_message_iter_append_basic(&iter, dbus.DBUS_TYPE_UINT32, &value) == 0) {
            return error.OutOfMemory;
        }
        try self.send(reply);
    }

    /// Broadcast the reason a live notification ended.
    pub fn signalClosed(self: *Dbus, id: u32, reason: CloseReason) !void {
        std.debug.assert(id != 0);
        const signal = dbus.dbus_message_new_signal(dbus_path, dbus_interface, "NotificationClosed") orelse {
            return error.OutOfMemory;
        };
        defer dbus.dbus_message_unref(signal);
        var iter: dbus.DBusMessageIter = undefined;
        dbus.dbus_message_iter_init_append(signal, &iter);
        var notification_id: dbus.dbus_uint32_t = id;
        var close_reason: dbus.dbus_uint32_t = @backingInt(reason);
        if (dbus.dbus_message_iter_append_basic(&iter, dbus.DBUS_TYPE_UINT32, &notification_id) == 0 or
            dbus.dbus_message_iter_append_basic(&iter, dbus.DBUS_TYPE_UINT32, &close_reason) == 0)
        {
            return error.OutOfMemory;
        }
        try self.send(signal);
    }

    /// Complete a close request even when the id was already retired.
    pub fn replyClose(self: *Dbus) !void {
        const request = self.message orelse return error.MessageMissing;
        if (dbus.dbus_message_get_no_reply(request) != 0) return;
        const reply = dbus.dbus_message_new_method_return(request) orelse {
            return error.OutOfMemory;
        };
        defer dbus.dbus_message_unref(reply);
        try self.send(reply);
    }

    /// Return the daemon identity and supported protocol version.
    pub fn replyServerInformation(self: *Dbus) !void {
        const request = self.message orelse return error.MessageMissing;
        if (dbus.dbus_message_get_no_reply(request) != 0) return;
        const reply = dbus.dbus_message_new_method_return(request) orelse {
            return error.OutOfMemory;
        };
        defer dbus.dbus_message_unref(reply);
        var iter: dbus.DBusMessageIter = undefined;
        dbus.dbus_message_iter_init_append(reply, &iter);
        const values = [_][*:0]const u8{ "wayspot", "wayspot", "0.1.0", "1.3" };
        for (values) |value| try appendString(&iter, value);
        try self.send(reply);
    }

    /// Reject the current call with a protocol error.
    pub fn replyError(self: *Dbus, err: ReplyError) !void {
        const request = self.message orelse return error.MessageMissing;
        if (dbus.dbus_message_get_no_reply(request) != 0) return;
        const error_name: [*:0]const u8, const message: [*:0]const u8 = switch (err) {
            .unknown_method => .{ "org.freedesktop.DBus.Error.UnknownMethod", "Unknown method" },
            .invalid_signature => .{ "org.freedesktop.DBus.Error.InvalidArgs", "Invalid arguments" },
            .out_of_memory => .{ "org.freedesktop.DBus.Error.NoMemory", "Out of memory" },
            else => .{ "org.freedesktop.DBus.Error.LimitsExceeded", "Notification exceeds Wayspot bounds" },
        };
        const reply = dbus.dbus_message_new_error(
            request,
            error_name,
            message,
        ) orelse return error.OutOfMemory;
        defer dbus.dbus_message_unref(reply);
        try self.send(reply);
    }

    /// Release the current request and retire the connection.
    pub fn close(self: *Dbus) void {
        self.releaseMessage();
        if (self.connection) |connection| {
            dbus.dbus_connection_close(connection);
            dbus.dbus_connection_unref(connection);
            self.connection = null;
        }
    }

    fn send(self: *Dbus, message: *dbus.DBusMessage) !void {
        const connection = self.connection orelse return error.ConnectionMissing;
        if (dbus.dbus_connection_send(connection, message, null) == 0) return error.OutOfMemory;
        for (0..send_turn_capacity) |_| {
            if (dbus.dbus_connection_has_messages_to_send(connection) == 0) return;
            if (dbus.dbus_connection_read_write(connection, send_wait_milliseconds) == 0) return error.BusLost;
        }
        if (dbus.dbus_connection_has_messages_to_send(connection) != 0)
            return error.SendTimedOut;
    }

    /// Invalidate all borrowed fields of the current call.
    pub fn releaseMessage(self: *Dbus) void {
        if (self.message) |message| {
            dbus.dbus_message_unref(message);
            self.message = null;
        }
    }
};

// Construction helpers end before the message is queued or locked.
fn openContainer(
    iter: *dbus.DBusMessageIter,
    kind: c_int,
    signature: ?[*:0]const u8,
) !dbus.DBusMessageIter {
    var child: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_open_container(iter, kind, signature, &child) == 0)
        return error.OutOfMemory;
    return child;
}

fn closeContainer(iter: *dbus.DBusMessageIter, child: *dbus.DBusMessageIter) !void {
    if (dbus.dbus_message_iter_close_container(iter, child) == 0) return error.OutOfMemory;
}

fn appendString(iter: *dbus.DBusMessageIter, value: [*:0]const u8) !void {
    // zig-audit: acknowledge ptr_cast
    // reason: libdbus copies a C string from the address of its pointer value.
    if (dbus.dbus_message_iter_append_basic(iter, dbus.DBUS_TYPE_STRING, @ptrCast(&value)) == 0)
        return error.OutOfMemory;
}

fn appendCapabilities(root: *dbus.DBusMessageIter) !void {
    var array = try openContainer(root, dbus.DBUS_TYPE_ARRAY, "s");
    errdefer dbus.dbus_message_iter_abandon_container_if_open(root, &array);
    try appendString(&array, "body");
    try appendString(&array, "sound");
    try closeContainer(root, &array);
}

fn noArguments(message: *dbus.DBusMessage, method: Method) Event {
    if (dbus.dbus_message_has_signature(message, "") == 0) return .{ .reject = .invalid_signature };
    return .{ .method = method };
}

fn parseClose(message: *dbus.DBusMessage) Event {
    if (dbus.dbus_message_has_signature(message, "u") == 0) return .{ .reject = .invalid_signature };
    var iter: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_init(message, &iter) == 0) return .{ .reject = .invalid_signature };
    const id = readU32(&iter) orelse return .{ .reject = .invalid_signature };
    return .{ .method = .{ .close = id } };
}

fn parseNotify(message: *dbus.DBusMessage) Event {
    const invalid: Event = .{ .reject = .invalid_signature };
    if (dbus.dbus_message_has_signature(message, "susssasa{sv}i") == 0) return invalid;
    var iter: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_init(message, &iter) == 0) return invalid;
    const app_name = readString(&iter) orelse return invalid;
    if (!advanceArg(&iter)) return invalid;
    const replaces_id = readU32(&iter) orelse return invalid;
    if (!advanceArg(&iter)) return invalid;
    const app_icon = readString(&iter) orelse return invalid;
    if (!advanceArg(&iter)) return invalid;
    const summary = readString(&iter) orelse return invalid;
    if (!advanceArg(&iter)) return invalid;
    const body = readString(&iter) orelse return invalid;
    if (!advanceArg(&iter)) return invalid;
    if (countActions(&iter)) |err| return .{ .reject = err };
    if (!advanceArg(&iter)) return invalid;
    var sound: SoundHints = .{};
    var icons: IconHints = .{};
    if (readHints(&iter, &sound, &icons)) |err| return .{ .reject = err };
    if (!advanceArg(&iter)) return invalid;
    const expire_timeout = readI32(&iter) orelse return invalid;
    if (dbus.dbus_message_iter_has_next(&iter) != 0) return invalid;
    return .{ .method = .{ .notify = .{
        .replaces_id = replaces_id,
        .app_name = app_name,
        .app_icon = app_icon,
        .desktop_entry = icons.desktop_entry orelse "",
        .image_path = icons.image_path orelse "",
        .summary = summary,
        .body = body,
        .expire_timeout = expire_timeout,
        .sound = sound,
    } } };
}

fn readOneString(message: *dbus.DBusMessage) ?[]const u8 {
    if (dbus.dbus_message_has_signature(message, "s") == 0) return null;
    var iter: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_init(message, &iter) == 0) return null;
    return readString(&iter);
}

// Scalar reads borrow the current argument. The caller owns advancement.
fn readString(iter: *dbus.DBusMessageIter) ?[]const u8 {
    if (dbus.dbus_message_iter_get_arg_type(iter) != dbus.DBUS_TYPE_STRING) return null;
    var pointer: [*c]const u8 = null;
    // zig-audit: acknowledge ptr_cast
    // reason: The checked string argument returns a borrowed C string pointer.
    dbus.dbus_message_iter_get_basic(iter, @ptrCast(&pointer));
    return if (pointer == null) null else std.mem.span(pointer);
}

fn readU32(iter: *dbus.DBusMessageIter) ?u32 {
    if (dbus.dbus_message_iter_get_arg_type(iter) != dbus.DBUS_TYPE_UINT32) return null;
    var value: dbus.dbus_uint32_t = 0;
    dbus.dbus_message_iter_get_basic(iter, &value);
    return value;
}

fn readI32(iter: *dbus.DBusMessageIter) ?i32 {
    if (dbus.dbus_message_iter_get_arg_type(iter) != dbus.DBUS_TYPE_INT32) return null;
    var value: dbus.dbus_int32_t = 0;
    dbus.dbus_message_iter_get_basic(iter, &value);
    return value;
}

fn advanceArg(iter: *dbus.DBusMessageIter) bool {
    return dbus.dbus_message_iter_next(iter) != 0;
}

fn countActions(iter: *dbus.DBusMessageIter) ?ReplyError {
    if (dbus.dbus_message_iter_get_arg_type(iter) != dbus.DBUS_TYPE_ARRAY or
        dbus.dbus_message_iter_get_element_type(iter) != dbus.DBUS_TYPE_STRING)
        return .invalid_signature;
    var actions: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_recurse(iter, &actions);
    var count: usize = 0;
    for (0..64) |_| {
        if (dbus.dbus_message_iter_get_arg_type(&actions) == dbus.DBUS_TYPE_INVALID)
            break;
        const action = readString(&actions) orelse return .invalid_signature;
        if (action.len > 256) return .too_many_actions;
        count += 1;
        if (!advanceArg(&actions)) break;
    }
    if (dbus.dbus_message_iter_get_arg_type(&actions) != dbus.DBUS_TYPE_INVALID)
        return .too_many_actions;
    return if (count % 2 != 0) .invalid_signature else null;
}

fn readHints(iter: *dbus.DBusMessageIter, sound: *SoundHints, icons: *IconHints) ?ReplyError {
    var suppress_seen = false;
    if (dbus.dbus_message_iter_get_arg_type(iter) != dbus.DBUS_TYPE_ARRAY or
        dbus.dbus_message_iter_get_element_type(iter) != dbus.DBUS_TYPE_DICT_ENTRY)
        return .invalid_signature;
    var hints: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_recurse(iter, &hints);
    for (0..64) |_| {
        const kind = dbus.dbus_message_iter_get_arg_type(&hints);
        if (kind == dbus.DBUS_TYPE_INVALID) return null;
        if (kind != dbus.DBUS_TYPE_DICT_ENTRY) return .invalid_signature;
        var entry: dbus.DBusMessageIter = undefined;
        dbus.dbus_message_iter_recurse(&hints, &entry);
        const key = readString(&entry) orelse return .invalid_signature;
        if (key.len > 256) return .too_many_hints;
        if (!advanceArg(&entry) or
            dbus.dbus_message_iter_get_arg_type(&entry) != dbus.DBUS_TYPE_VARIANT or
            dbus.dbus_message_iter_has_next(&entry) != 0) return .invalid_signature;
        // Unknown optional hints remain ignorable. Supported audio hints
        // must be typed exactly and occur only once.
        var variant: dbus.DBusMessageIter = undefined;
        dbus.dbus_message_iter_recurse(&entry, &variant);
        if (std.mem.eql(u8, key, "suppress-sound")) {
            if (suppress_seen or dbus.dbus_message_iter_get_arg_type(&variant) != dbus.DBUS_TYPE_BOOLEAN)
                return .invalid_signature;
            suppress_seen = true;
            var value: dbus.dbus_bool_t = 0;
            dbus.dbus_message_iter_get_basic(&variant, &value);
            sound.suppress = value != 0;
        } else if (std.mem.eql(u8, key, "desktop-entry")) {
            if (icons.desktop_entry == null) {
                if (readString(&variant)) |id| {
                    if (id.len <= admission.desktop_entry_capacity) icons.desktop_entry = id;
                }
            }
        } else if (std.mem.eql(u8, key, "image-path")) {
            if (icons.image_path == null) {
                if (readString(&variant)) |name| {
                    if (@import("../icons.zig").validName(name)) icons.image_path = name;
                }
            }
        } else if (std.mem.eql(u8, key, "sound-name")) {
            if (sound.name != null) return .invalid_signature;
            sound.name = readString(&variant) orelse return .invalid_signature;
        } else if (std.mem.eql(u8, key, "sound-file")) {
            if (sound.file != null) return .invalid_signature;
            sound.file = readString(&variant) orelse return .invalid_signature;
        }
        if (!advanceArg(&hints)) return null;
    }
    return if (dbus.dbus_message_iter_get_arg_type(&hints) == dbus.DBUS_TYPE_INVALID)
        null
    else
        .too_many_hints;
}

test "action arrays require bounded key label pairs" {
    try std.testing.expectEqual(null, try actionError(&.{ "open", "Open" }));
    try std.testing.expectEqual(ReplyError.invalid_signature, try actionError(&.{"open"}));

    var actions: [65][]const u8 = @splat("x");
    try std.testing.expectEqual(ReplyError.too_many_actions, try actionError(&actions));
    var long: [257]u8 = @splat('x');
    try std.testing.expectEqual(ReplyError.too_many_actions, try actionError(&.{&long}));
}

test "hint dictionaries bound count and key bytes" {
    try std.testing.expectEqual(null, try hintError(&.{"urgency"}));

    var keys: [65][]const u8 = @splat("x");
    try std.testing.expectEqual(ReplyError.too_many_hints, try hintError(&keys));
    var long: [257]u8 = @splat('x');
    try std.testing.expectEqual(ReplyError.too_many_hints, try hintError(&.{&long}));
}

test "generated action and hint bounds match iterators" {
    if (builtin.fuzz) {
        try std.testing.fuzz({}, fuzzCollections, .{});
        return;
    }
    var empty = std.testing.Smith{ .in = "" };
    try fuzzCollections({}, &empty);
}

fn fuzzCollections(_: void, smith: *std.testing.Smith) !void {
    var bytes: [257]u8 = @splat('x');
    var values: [65][]const u8 = undefined;
    const count = smith.value(u8) % (values.len + 1);
    const length = smith.value(u16) % (bytes.len + 1);
    for (values[0..count]) |*value| value.* = bytes[0..length];

    const actions = try actionError(values[0..count]);
    if (count > 64 or (count != 0 and length > 256)) {
        try std.testing.expectEqual(ReplyError.too_many_actions, actions);
    } else if (count % 2 != 0) {
        try std.testing.expectEqual(ReplyError.invalid_signature, actions);
    } else {
        try std.testing.expectEqual(null, actions);
    }

    const hints = try hintError(values[0..count]);
    if (count > 64 or (count != 0 and length > 256)) {
        try std.testing.expectEqual(ReplyError.too_many_hints, hints);
    } else {
        try std.testing.expectEqual(null, hints);
    }
}

fn actionError(actions: []const []const u8) !?ReplyError {
    const message = dbus.dbus_message_new_signal(dbus_path, dbus_interface, "Test") orelse
        return error.OutOfMemory;
    defer dbus.dbus_message_unref(message);
    var root: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(message, &root);
    try appendActionsTest(&root, actions);
    var read: dbus.DBusMessageIter = undefined;
    try std.testing.expect(dbus.dbus_message_iter_init(message, &read) != 0);
    return countActions(&read);
}

fn appendActionsTest(root: *dbus.DBusMessageIter, actions: []const []const u8) !void {
    var array = try openContainer(root, dbus.DBUS_TYPE_ARRAY, "s");
    errdefer dbus.dbus_message_iter_abandon_container_if_open(root, &array);
    for (actions) |action| {
        const terminated = try std.testing.allocator.dupeSentinel(u8, action, 0);
        defer std.testing.allocator.free(terminated);
        try appendString(&array, terminated.ptr);
    }
    try closeContainer(root, &array);
}

fn hintError(keys: []const []const u8) !?ReplyError {
    const message = dbus.dbus_message_new_signal(dbus_path, dbus_interface, "Test") orelse
        return error.OutOfMemory;
    defer dbus.dbus_message_unref(message);
    var root: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(message, &root);
    try appendHintsTest(&root, keys);
    var read: dbus.DBusMessageIter = undefined;
    try std.testing.expect(dbus.dbus_message_iter_init(message, &read) != 0);
    var sound: SoundHints = .{};
    var icons: IconHints = .{};
    return readHints(&read, &sound, &icons);
}

fn appendHintsTest(root: *dbus.DBusMessageIter, keys: []const []const u8) !void {
    var array = try openContainer(root, dbus.DBUS_TYPE_ARRAY, "{sv}");
    errdefer dbus.dbus_message_iter_abandon_container_if_open(root, &array);
    for (keys) |key| try appendHint(&array, key);
    try closeContainer(root, &array);
}

fn appendHint(array: *dbus.DBusMessageIter, key: []const u8) !void {
    const terminated = try std.testing.allocator.dupeSentinel(u8, key, 0);
    defer std.testing.allocator.free(terminated);
    var entry = try openContainer(array, dbus.DBUS_TYPE_DICT_ENTRY, null);
    errdefer dbus.dbus_message_iter_abandon_container_if_open(array, &entry);
    try appendString(&entry, terminated.ptr);
    {
        var variant = try openContainer(&entry, dbus.DBUS_TYPE_VARIANT, "s");
        errdefer dbus.dbus_message_iter_abandon_container_if_open(&entry, &variant);
        try appendString(&variant, terminated.ptr);
        try closeContainer(&entry, &variant);
    }
    try closeContainer(array, &entry);
}

fn nameLostTest(
    sender: [*:0]const u8,
    path: [*:0]const u8,
    name: [*:0]const u8,
) !*dbus.DBusMessage {
    const message = dbus.dbus_message_new_signal(
        path,
        dbus.DBUS_INTERFACE_DBUS,
        "NameLost",
    ) orelse return error.OutOfMemory;
    errdefer dbus.dbus_message_unref(message);
    if (dbus.dbus_message_set_sender(message, sender) == 0) return error.OutOfMemory;
    var iter: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(message, &iter);
    try appendString(&iter, name);
    return message;
}

test "only the bus daemon can report loss of the exact notification name" {
    const cases = [_]struct {
        sender: [*:0]const u8,
        path: [*:0]const u8,
        name: [*:0]const u8,
        expected: std.meta.Tag(Event),
    }{
        .{ .sender = ":1.4", .path = dbus.DBUS_PATH_DBUS, .name = dbus_name, .expected = .ignored },
        .{
            .sender = dbus.DBUS_SERVICE_DBUS,
            .path = "/Other",
            .name = dbus_name,
            .expected = .ignored,
        },
        .{
            .sender = dbus.DBUS_SERVICE_DBUS,
            .path = dbus.DBUS_PATH_DBUS,
            .name = "org.example.Other",
            .expected = .ignored,
        },
        .{
            .sender = dbus.DBUS_SERVICE_DBUS,
            .path = dbus.DBUS_PATH_DBUS,
            .name = dbus_name,
            .expected = .name_lost,
        },
    };
    for (cases) |case| {
        const message = try nameLostTest(case.sender, case.path, case.name);
        defer dbus.dbus_message_unref(message);
        try std.testing.expectEqual(case.expected, std.meta.activeTag(Dbus.classifyMessage(message)));
    }
}

test "no reply expected keeps request ownership until the intake turn retires it" {
    const message = dbus.dbus_message_new_method_call(
        dbus_name,
        dbus_path,
        dbus_interface,
        "Notify",
    ) orelse return error.OutOfMemory;
    var bus: Dbus = .{ .message = message };
    defer bus.close();
    dbus.dbus_message_set_no_reply(message, 1);
    // With no connection, any attempted transport would fail. All five
    // reply constructors must honor the flag without consuming the request.
    try bus.replyCapabilities();
    try bus.replyServerInformation();
    try bus.replyNotify(1);
    try bus.replyClose();
    try bus.replyError(.invalid_signature);
    try std.testing.expectEqual(message, bus.message.?);
    bus.releaseMessage();
    try std.testing.expect(bus.message == null);
}

test "typed collection decoders accept exact limits and reject wrong element shapes" {
    var long: [256]u8 = @splat('x');
    var values: [64][]const u8 = @splat(&long);
    try std.testing.expectEqual(null, try actionError(&values));
    try std.testing.expectEqual(null, try hintError(&values));
    try std.testing.expectEqual(null, try actionError(&.{}));
    try std.testing.expectEqual(null, try hintError(&.{}));

    const message = dbus.dbus_message_new_signal(dbus_path, dbus_interface, "Test") orelse
        return error.OutOfMemory;
    defer dbus.dbus_message_unref(message);
    var root: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(message, &root);
    {
        var array = try openContainer(&root, dbus.DBUS_TYPE_ARRAY, "u");
        errdefer dbus.dbus_message_iter_abandon_container_if_open(&root, &array);
        try closeContainer(&root, &array);
    }
    var iter: dbus.DBusMessageIter = undefined;
    try std.testing.expect(dbus.dbus_message_iter_init(message, &iter) != 0);
    try std.testing.expectEqual(ReplyError.invalid_signature, countActions(&iter));
    var sound: SoundHints = .{};
    var icons: IconHints = .{};
    try std.testing.expectEqual(ReplyError.invalid_signature, readHints(&iter, &sound, &icons));
    try std.testing.expectEqual(@as(?[]const u8, null), readString(&iter));
    try std.testing.expectEqual(@as(?u32, null), readU32(&iter));
    try std.testing.expectEqual(@as(?i32, null), readI32(&iter));
}

test "sound hints use exact variant types and reject duplicate audio keys" {
    try std.testing.expectEqual(ReplyError.invalid_signature, try hintError(&.{"suppress-sound"}));
    try std.testing.expectEqual(ReplyError.invalid_signature, try hintError(&.{ "sound-name", "sound-name" }));
    try std.testing.expectEqual(null, try hintError(&.{ "sound-name", "sound-file", "unknown" }));

    const message = dbus.dbus_message_new_signal(dbus_path, dbus_interface, "Test") orelse return error.OutOfMemory;
    defer dbus.dbus_message_unref(message);
    var root: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(message, &root);
    var array = try openContainer(&root, dbus.DBUS_TYPE_ARRAY, "{sv}");
    errdefer dbus.dbus_message_iter_abandon_container_if_open(&root, &array);
    try appendHint(&array, "sound-name");
    {
        var entry = try openContainer(&array, dbus.DBUS_TYPE_DICT_ENTRY, null);
        errdefer dbus.dbus_message_iter_abandon_container_if_open(&array, &entry);
        try appendString(&entry, "suppress-sound");
        var variant = try openContainer(&entry, dbus.DBUS_TYPE_VARIANT, "b");
        errdefer dbus.dbus_message_iter_abandon_container_if_open(&entry, &variant);
        var yes: dbus.dbus_bool_t = 1;
        if (dbus.dbus_message_iter_append_basic(&variant, dbus.DBUS_TYPE_BOOLEAN, &yes) == 0)
            return error.OutOfMemory;
        try closeContainer(&entry, &variant);
        try closeContainer(&array, &entry);
    }
    try closeContainer(&root, &array);
    var read: dbus.DBusMessageIter = undefined;
    try std.testing.expect(dbus.dbus_message_iter_init(message, &read) != 0);
    var sound: SoundHints = .{};
    var icons: IconHints = .{};
    try std.testing.expectEqual(null, readHints(&read, &sound, &icons));
    try std.testing.expectEqualStrings("sound-name", sound.name.?);
    try std.testing.expect(sound.suppress and sound.choose() == .silent);
}

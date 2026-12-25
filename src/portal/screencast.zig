//! Foreground client of the public ScreenCast portal. Only the approved remote
//! and its single selected monitor are passed to the recording owner.
const std = @import("std");
const dbus = @import("dbus_c");
const codec = @import("dbus_codec.zig");
const Stop = @import("../stop.zig");
const Recording = @import("../recording.zig");
const posix = std.posix;

const frontend = "org.freedesktop.portal.Desktop";
const desktop = "/org/freedesktop/portal/desktop";
const screencast = "org.freedesktop.portal.ScreenCast";
const request_iface = "org.freedesktop.portal.Request";
const session_iface = "org.freedesktop.portal.Session";

const Client = struct {
    bus: *dbus.DBusConnection,
    owner: [:0]const u8,
    io: std.Io,
    control: Control,

    fn send(self: Client, call: *dbus.DBusMessage, timeout: c_int) !*dbus.DBusMessage {
        const reply = dbus.dbus_connection_send_with_reply_and_block(self.bus, call, timeout, null) orelse
            return error.ScreenCastPortalUnavailable;
        errdefer dbus.dbus_message_unref(reply);
        if (dbus.dbus_message_has_sender(reply, self.owner) == 0) return error.InvalidScreenCastReply;
        return reply;
    }

    fn close(self: Client, path: [:0]const u8, iface: [:0]const u8) !void {
        const call = dbus.dbus_message_new_method_call(self.owner, path, iface, "Close") orelse return error.OutOfMemory;
        defer dbus.dbus_message_unref(call);
        const reply = try self.send(call, 1000);
        defer dbus.dbus_message_unref(reply);
        if (dbus.dbus_message_has_signature(reply, "") == 0) return error.InvalidScreenCastReply;
    }

    fn request(self: Client, call: *dbus.DBusMessage, request_path: [:0]const u8) !?*dbus.DBusMessage {
        const reply = try self.send(call, 3000);
        defer dbus.dbus_message_unref(reply);
        var args = try arguments(reply, "o");
        if (!std.mem.eql(u8, codec.string(&args), request_path)) return error.InvalidScreenCastReply;
        var pending = true;
        defer if (pending) self.close(request_path, request_iface) catch |err|
            std.log.debug("close pending ScreenCast request: {t}", .{err});
        const began = std.Io.Clock.awake.now(self.io);
        while (began.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds() < 60_000) {
            var stopped = [_]posix.pollfd{.{ .fd = self.control.fd, .events = posix.POLL.IN, .revents = 0 }};
            if (try posix.poll(&stopped, 0) != 0) {
                // zig-audit: acknowledge discard
                // reason: Either termination intent closes a pending portal request.
                _ = try self.control.consume(self.io);
                return null;
            }
            if (dbus.dbus_connection_read_write(self.bus, 50) == 0) return error.ScreenCastPortalUnavailable;
            for (0..32) |_| {
                const event = dbus.dbus_connection_pop_message(self.bus) orelse break;
                defer dbus.dbus_message_unref(event);
                if (dbus.dbus_message_has_sender(event, self.owner) == 0 or
                    dbus.dbus_message_has_path(event, request_path) == 0 or
                    dbus.dbus_message_is_signal(event, request_iface, "Response") == 0) continue;
                pending = false;
                args = try arguments(event, "ua{sv}");
                const result = number(u32, &args);
                if (result == 1) return null;
                if (result != 0) return error.ScreenCastRequestFailed;
                return dbus.dbus_message_ref(event) orelse return error.OutOfMemory;
            }
        }
        return error.ScreenCastRequestTimedOut;
    }

    fn sessionAlive(self: Client, path: [:0]const u8) !void {
        if (dbus.dbus_connection_read_write(self.bus, 0) == 0) return error.ScreenCastPortalUnavailable;
        for (0..32) |_| {
            const msg = dbus.dbus_connection_pop_message(self.bus) orelse return;
            defer dbus.dbus_message_unref(msg);
            if (dbus.dbus_message_has_sender(msg, self.owner) != 0 and dbus.dbus_message_has_path(msg, path) != 0 and
                dbus.dbus_message_is_signal(msg, session_iface, "Closed") != 0) return error.ScreenCastSessionClosed;
        }
    }
};

/// ScreenCast cursor modes. Recording explicitly requests hidden or embedded.
pub const CursorMode = enum(u32) { hidden = 1, embedded = 2, metadata = 4 };

const Method = enum {
    CreateSession,
    SelectSources,
    Start,
    OpenPipeWireRemote,

    fn call(self: Method, owner: [:0]const u8, session: [:0]const u8, token: [:0]const u8, session_token: [:0]const u8, cursor: ?CursorMode) !*dbus.DBusMessage {
        const msg = dbus.dbus_message_new_method_call(owner, desktop, screencast, @tagName(self)) orelse return error.OutOfMemory;
        errdefer dbus.dbus_message_unref(msg);
        var args: dbus.DBusMessageIter = undefined;
        dbus.dbus_message_iter_init_append(msg, &args);
        if (self != .CreateSession) {
            const ptr = session.ptr;
            // zig-audit: acknowledge ptr_cast
            // reason: libdbus copies the validated NUL-terminated object path by reference.
            if (dbus.dbus_message_iter_append_basic(&args, dbus.DBUS_TYPE_OBJECT_PATH, @ptrCast(&ptr)) == 0)
                return error.OutOfMemory;
        }
        if (self == .Start) try codec.appendString(&args, "");
        var opts = try codec.open(&args, dbus.DBUS_TYPE_ARRAY, "{sv}");
        if (self != .OpenPipeWireRemote) try option(&opts, "handle_token", .{ .string = token });
        if (self == .CreateSession) try option(&opts, "session_handle_token", .{ .string = session_token });
        if (self == .SelectSources) {
            try option(&opts, "types", .{ .unsigned = 1 }); // Monitor only.
            try option(&opts, "cursor_mode", .{ .unsigned = @backingInt(cursor orelse return error.CursorModeMissing) });
        }
        try codec.end(&args, &opts);
        return msg;
    }
};

const Option = union(enum) { string: [:0]const u8, unsigned: u32 };

fn option(opts: *dbus.DBusMessageIter, key: [:0]const u8, value: Option) !void {
    var entry = try codec.open(opts, dbus.DBUS_TYPE_DICT_ENTRY, null);
    try codec.appendString(&entry, key);
    var variant = try codec.open(&entry, dbus.DBUS_TYPE_VARIANT, switch (value) {
        .string => "s",
        .unsigned => "u",
    });
    switch (value) {
        .string => |v| try codec.appendString(&variant, v),
        .unsigned => |v| if (dbus.dbus_message_iter_append_basic(&variant, dbus.DBUS_TYPE_UINT32, &v) == 0)
            return error.OutOfMemory,
    }
    try codec.end(&entry, &variant);
    try codec.end(opts, &entry);
}

fn arguments(msg: *dbus.DBusMessage, signature: [:0]const u8) !dbus.DBusMessageIter {
    var args: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_has_signature(msg, signature) == 0 or dbus.dbus_message_iter_init(msg, &args) == 0)
        return error.InvalidScreenCastReply;
    return args;
}

fn child(iter: *dbus.DBusMessageIter) dbus.DBusMessageIter {
    var inner: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_recurse(iter, &inner);
    return inner;
}

fn number(comptime T: type, iter: *dbus.DBusMessageIter) T {
    var result: T = undefined;
    dbus.dbus_message_iter_get_basic(iter, &result);
    return result;
}

fn lookup(dict: *dbus.DBusMessageIter, key: []const u8) ?dbus.DBusMessageIter {
    var fields = child(dict);
    while (dbus.dbus_message_iter_get_arg_type(&fields) == dbus.DBUS_TYPE_DICT_ENTRY) {
        var entry = child(&fields);
        if (std.mem.eql(u8, codec.string(&entry), key)) {
            if (dbus.dbus_message_iter_next(&entry) == 0) return null;
            return child(&entry);
        }
        if (dbus.dbus_message_iter_next(&fields) == 0) break;
    }
    return null;
}

fn responseField(event: *dbus.DBusMessage, key: []const u8) !dbus.DBusMessageIter {
    var args = try arguments(event, "ua{sv}");
    if (dbus.dbus_message_iter_next(&args) == 0) return error.InvalidScreenCastReply;
    return lookup(&args, key) orelse error.InvalidScreenCastReply;
}

fn target(event: *dbus.DBusMessage) !@FieldType(Recording.Stream, "target") {
    var streams = try responseField(event, "streams");
    // The variant is not statically typed by the surrounding a{sv}.
    const signature = dbus.dbus_message_iter_get_signature(&streams) orelse return error.OutOfMemory;
    defer dbus.dbus_free(signature);
    if (!std.mem.eql(u8, std.mem.span(signature), "a(ua{sv})")) return error.InvalidScreenCastReply;
    var items = child(&streams);
    if (dbus.dbus_message_iter_get_arg_type(&items) != dbus.DBUS_TYPE_STRUCT or
        dbus.dbus_message_iter_has_next(&items) != 0) return error.InvalidScreenCastReply;
    var stream = child(&items);
    const node = number(u32, &stream);
    if (dbus.dbus_message_iter_next(&stream) == 0) return error.InvalidScreenCastReply;
    if (lookup(&stream, "source_type")) |v| {
        var source = v;
        if (dbus.dbus_message_iter_get_arg_type(&source) != dbus.DBUS_TYPE_UINT32 or number(u32, &source) != 1)
            return error.InvalidScreenCastReply;
    }
    if (lookup(&stream, "pipewire-serial")) |v| {
        var serial = v;
        if (dbus.dbus_message_iter_get_arg_type(&serial) != dbus.DBUS_TYPE_UINT64) return error.InvalidScreenCastReply;
        return .{ .serial = number(u64, &serial) };
    }
    return .{ .node = node };
}

fn openRemote(client: Client, session: [:0]const u8) !posix.fd_t {
    const call = try Method.OpenPipeWireRemote.call(client.owner, session, "", "", null);
    defer dbus.dbus_message_unref(call);
    const reply = try client.send(call, 3000);
    defer dbus.dbus_message_unref(reply);
    var args = try arguments(reply, "h");
    // libdbus duplicates a UNIX_FD extracted via get_basic. The caller owns it.
    const fd = number(posix.fd_t, &args);
    if (fd < 0) return error.RecordingDescriptor;
    return fd;
}

/// The synchronous portal worker reports phase, not shell or terminal state.
pub const Phase = enum(u8) { choosing, recording, saving };
/// The single terminal intent delivered by a resident job's eventfd.
pub const Termination = enum(u64) { save = 1, discard = 2 };

/// Termination source and optional resident phase notification.
pub const Control = struct {
    fd: posix.fd_t,
    phase: ?*std.atomic.Value(Phase) = null,

    fn consume(self: Control, io: std.Io) !Termination {
        if (self.phase == null) {
            try Stop.consume(io, self.fd);
            return .save;
        }
        var value: u64 = undefined;
        const bytes = std.mem.asBytes(&value);
        const file: std.Io.File = .{ .handle = self.fd, .flags = .{ .nonblocking = true } };
        if (try file.readStreaming(io, &.{bytes}) != bytes.len) return error.RecordingDescriptor;
        return switch (value) {
            @backingInt(Termination.save) => .save,
            @backingInt(Termination.discard) => .discard,
            else => error.RecordingDescriptor,
        };
    }

    fn publish(self: Control, io: std.Io, state: Phase) !void {
        if (self.phase) |phase| {
            phase.store(state, .release);
        } else if (state == .recording) {
            try std.Io.File.stderr().writeStreamingAll(io, "Recording. Press Ctrl+C to stop.\n");
        }
    }
};

/// Foreground record/stop entry point. Print only the finalized path.
pub fn record(init: std.process.Init, output_path: []const u8, cursor: CursorMode) !void {
    const stop = try Stop.open();
    defer stop.close();
    if (try run(init, output_path, cursor, .{ .fd = stop.fd })) {
        const out = std.Io.File.stdout();
        try out.writeStreamingAll(init.io, output_path);
        try out.writeStreamingAll(init.io, "\n");
    }
}

/// Record from exactly one portal-approved source; return false on cancellation.
pub fn run(init: std.process.Init, output_path: []const u8, cursor: CursorMode, control: Control) !bool {
    if (!std.fs.path.isAbsolute(output_path) or !Recording.validName(std.fs.path.basename(output_path)))
        return error.RecordingDestinationInvalid;
    const directory = std.fs.path.dirname(output_path) orelse return error.RecordingDestinationInvalid;
    const bus = dbus.dbus_bus_get_private(dbus.DBUS_BUS_SESSION, null) orelse return error.SessionBusUnavailable;
    defer dbus.dbus_connection_unref(bus);
    defer dbus.dbus_connection_close(bus);
    dbus.dbus_connection_set_exit_on_disconnect(bus, 0);
    dbus.dbus_connection_set_max_message_size(bus, 64 * 1024);
    dbus.dbus_connection_set_max_message_unix_fds(bus, 1);
    const ping = dbus.dbus_message_new_method_call(frontend, desktop, dbus.DBUS_INTERFACE_PEER, "Ping") orelse return error.OutOfMemory;
    defer dbus.dbus_message_unref(ping);
    const pong = dbus.dbus_connection_send_with_reply_and_block(bus, ping, 3000, null) orelse return error.ScreenCastPortalUnavailable;
    defer dbus.dbus_message_unref(pong);
    const sender = dbus.dbus_message_get_sender(pong) orelse return error.InvalidScreenCastReply;
    const owner = std.mem.span(sender);
    if (owner.len < 2 or owner[0] != ':') return error.InvalidScreenCastReply;
    var match_buf: [256]u8 = undefined;
    inline for (.{ .{ request_iface, "Response" }, .{ session_iface, "Closed" } }) |signal| {
        const rule = try std.fmt.bufPrintSentinel(&match_buf, "type='signal',sender='{s}',interface='{s}',member='{s}'", .{ owner, signal[0], signal[1] }, 0);
        dbus.dbus_message_unref(try codec.daemonStringCall(bus, "AddMatch", rule));
    }

    const own = std.mem.span(dbus.dbus_bus_get_unique_name(bus) orelse return error.SessionBusUnavailable);
    if (own.len < 2 or own[0] != ':' or own.len > 64) return error.InvalidScreenCastReply;
    var peer_buf: [64]u8 = undefined;
    const peer = peer_buf[0 .. own.len - 1];
    for (own[1..], peer) |ch, *out| out.* = if (ch == '.') '_' else ch;
    var nonce: [16]u8 = undefined;
    init.io.random(&nonce);
    const hex = std.fmt.bytesToHex(nonce, .lower);
    var session_token_buf: [48]u8 = undefined;
    const session_token = try std.fmt.bufPrintSentinel(&session_token_buf, "wayspot_{s}", .{&hex}, 0);
    var session_buf: [192]u8 = undefined;
    const session = try std.fmt.bufPrintSentinel(&session_buf, desktop ++ "/session/{s}/{s}", .{ peer, session_token }, 0);
    const client: Client = .{ .bus = bus, .owner = owner, .io = init.io, .control = control };
    var created = false;
    defer if (created) client.close(session, session_iface) catch |err|
        std.log.debug("close ScreenCast session: {t}", .{err});

    const stream_target = for ([_]Method{ .CreateSession, .SelectSources, .Start }) |method| {
        var token_buf: [64]u8 = undefined;
        const token = try std.fmt.bufPrintSentinel(&token_buf, "{s}_{s}", .{ session_token, @tagName(method) }, 0);
        var request_buf: [192]u8 = undefined;
        const request_path = try std.fmt.bufPrintSentinel(&request_buf, desktop ++ "/request/{s}/{s}", .{ peer, token }, 0);
        const call = try method.call(owner, session, token, session_token, if (method == .SelectSources) cursor else null);
        defer dbus.dbus_message_unref(call);
        const response = try client.request(call, request_path) orelse return false;
        defer dbus.dbus_message_unref(response);
        if (method == .CreateSession) {
            var field = try responseField(response, "session_handle");
            const kind = dbus.dbus_message_iter_get_arg_type(&field);
            if ((kind != dbus.DBUS_TYPE_STRING and kind != dbus.DBUS_TYPE_OBJECT_PATH) or
                !std.mem.eql(u8, codec.string(&field), session)) return error.InvalidScreenCastReply;
            created = true;
        }
        if (method == .Start) break try target(response);
    } else return error.InvalidScreenCastReply;

    var worker = block: {
        const fd = try openRemote(client, session);
        const remote: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
        defer remote.close(init.io);
        break :block try Recording.start(init.io, init.gpa, .{ .fd = fd, .target = stream_target }, directory, std.fs.path.basename(output_path));
    };
    defer worker.deinit();
    var bus_fd: c_int = -1;
    if (dbus.dbus_connection_get_unix_fd(bus, &bus_fd) == 0 or bus_fd < 0) return error.SessionBusUnavailable;
    var watches = [_]posix.pollfd{
        .{ .fd = control.fd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = bus_fd, .events = posix.POLL.IN, .revents = 0 },
        .{ .fd = worker.sourceFd() orelse return error.RecordingDescriptor, .events = posix.POLL.IN, .revents = 0 },
    };
    const began = std.Io.Clock.awake.now(init.io);
    while (true) {
        // zig-audit: acknowledge discard
        // reason: Both timeout and source readiness advance the recording clock.
        _ = try posix.poll(&watches, 20);
        const now = std.Io.Clock.awake.now(init.io);
        try client.sessionAlive(session);
        const interrupted = watches[0].revents != 0;
        if (interrupted or worker.atLimit(now)) {
            // A painted Cancel is discard even if the first frame has since arrived.
            // Deferred retirement tears down both children, staging and the exact session.
            if (interrupted and try control.consume(init.io) == .discard) return false;
            if (worker.started != null) try control.publish(init.io, .saving);
            try worker.beginStop(now);
            try client.close(session, session_iface);
            created = false;
            if (worker.started == null) return false;
            const result = try worker.finish();
            std.debug.assert(result.frames > 0);
            return true;
        }
        if (watches[2].revents != 0) {
            const first = worker.started == null;
            if (try worker.advance() and first) try control.publish(init.io, .recording);
        }
        if (worker.started == null and began.durationTo(now).toMilliseconds() >= 5000) return error.RecordingFirstFrameTimedOut;
        try worker.sample(std.Io.Clock.awake.now(init.io));
    }
}

//! Explicit foreground clipboard history trial. No publication, primary selection,
//! UI connection, or access to any seat other than Snowman's seat0.
const std = @import("std");
const linux = std.os.linux;
const Connection = @import("wayland-client").Connection;
const wl = @import("wayland-protocols").wl;
const ext = @import("wayland-protocols").ext;
const Stop = @import("../stop.zig");
const History = @import("history.zig");
const Self = @This();

const Offer = struct {
    object: ext.DataControlOfferV1,
    mime: ?[:0]const u8 = null,
    marked: bool = false,

    fn advertise(self: *Offer, name: []const u8) void {
        const kind = std.mem.trim(u8, name[0 .. std.mem.indexOfScalar(u8, name, ';') orelse name.len], " \t");
        for ([_][]const u8{ "x-kde-passwordManagerHint", "application/x-kde-passwordManagerHint", "application/x-keepassxc", "application/x-clipboard-sensitive" }) |marker| {
            if (std.ascii.eqlIgnoreCase(kind, marker)) self.marked = true;
        }
        for ([_][:0]const u8{ "image/png", "text/plain;charset=utf-8", "text/plain;charset=UTF-8", "text/plain", "UTF8_STRING" }) |mime| {
            if (std.mem.eql(u8, name, mime)) self.mime = mime;
            if (self.mime != null and std.mem.eql(u8, self.mime.?, mime)) break;
        }
    }
};

io: std.Io,
history: *History,
manager: ?ext.DataControlManagerV1 = null,
manager_global: ?u32 = null,
seats: [16]?struct { global: u32, object: wl.Seat } = @splat(null),
selected: ?wl.Seat = null,
pending: ?Offer = null,
transfer: ?struct {
    reader: std.Io.File,
    mime: [:0]const u8,
    deadline: i64,
    started: bool = false,
} = null,
initial_selection: bool = true,
storage_failures: u64 = 0,
discovered: bool = false,

fn onRegistry(self: *Self, conn: *Connection, registry: wl.Registry, event: wl.Registry.Event) !void {
    switch (event) {
        .global => |g| {
            if (std.mem.eql(u8, g.interface, "ext_data_control_manager_v1")) {
                if (self.manager != null) return error.DuplicateClipboardManager;
                self.manager = try registry.bind(&conn.session, g.name, ext.DataControlManagerV1, 1);
                self.manager_global = g.name;
            } else if (std.mem.eql(u8, g.interface, "wl_seat") and g.version >= 5) {
                for (&self.seats) |*slot| {
                    if (slot.* != null) continue;
                    const seat = try registry.bind(&conn.session, g.name, wl.Seat, 5);
                    slot.* = .{ .global = g.name, .object = seat };
                    try conn.setListener(seat, self, onSeat);
                    return;
                }
                return error.ClipboardSeatLimit;
            }
        },
        .global_remove => |g| {
            if (self.manager_global == g.name) return error.ClipboardManagerRemoved;
            for (&self.seats) |*slot| {
                const seat = slot.* orelse continue;
                if (seat.global != g.name) continue;
                if (self.selected != null and self.selected.?.id == seat.object.id) return error.ClipboardSeatRemoved;
                try conn.clearListener(seat.object);
                try seat.object.release(&conn.session);
                slot.* = null;
                break;
            }
        },
    }
}

fn onSeat(self: *Self, _: *Connection, seat: wl.Seat, event: wl.Seat.Event) !void {
    if (event != .name or !std.mem.eql(u8, event.name.name, "seat0")) return;
    if (self.selected != null and self.selected.?.id != seat.id) return error.AmbiguousClipboardSeat;
    self.selected = seat;
}

fn onSync(self: *Self, conn: *Connection, _: wl.Callback, _: wl.Callback.Event) !void {
    const manager = self.manager orelse return error.ClipboardControlUnavailable;
    if (!self.discovered) {
        self.discovered = true;
        const sync = try (wl.Display{ .id = .display }).sync(&conn.session);
        return conn.setListener(sync, self, onSync);
    }
    const device = try manager.getDataDevice(&conn.session, self.selected orelse return error.ClipboardSeatMissing);
    try conn.setListener(device, self, onDevice);
}

fn onMime(self: *Self, _: *Connection, offer: ext.DataControlOfferV1, event: ext.DataControlOfferV1.Event) !void {
    if (self.pending == null or self.pending.?.object.id != offer.id) return error.ClipboardOfferOrder;
    self.pending.?.advertise(event.offer.mime_type);
}

fn onDevice(self: *Self, conn: *Connection, _: ext.DataControlDeviceV1, event: ext.DataControlDeviceV1.Event) !void {
    const initial = self.initial_selection;
    const object = switch (event) {
        .finished => return error.ClipboardDeviceFinished,
        .data_offer => |data| {
            if (self.pending != null) return error.ClipboardOfferOrder;
            self.pending = .{ .object = data.id };
            return conn.setListener(data.id, self, onMime);
        },
        .selection => |s| blk: {
            // The first event reports state at bind, even if empty. A restart
            // must never capture a stale, expired or deliberately removed copy.
            self.initial_selection = false;
            try self.abort();
            break :blk s.id orelse return;
        },
        .primary_selection => |s| s.id orelse return,
    };
    const offer = self.pending orelse return error.ClipboardOfferOrder;
    self.pending = null;
    if (object.id != offer.object.id) return error.ClipboardOfferOrder;
    try conn.clearListener(object);
    if (event == .selection and !initial and !offer.marked and offer.mime != null) {
        const mime = offer.mime.?;
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.ClipboardPipe;
        const writer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
        defer writer.close(self.io);
        self.transfer = .{
            .reader = .{ .handle = fds[0], .flags = .{ .nonblocking = true } },
            .mime = mime,
            .deadline = std.Io.Clock.awake.now(self.io).toMilliseconds() + 30_000,
        };
        const flags: linux.O = .{ .NONBLOCK = true };
        if (linux.errno(linux.fcntl(fds[0], linux.F.SETFL, @as(u32, @bitCast(flags)))) != .SUCCESS)
            return error.ClipboardPipe;
        try object.receive(&conn.session, mime, fds[1]);
        try conn.flush();
    }
    try object.destroy(&conn.session);
}

fn abort(self: *Self) !void {
    const transfer = self.transfer orelse return;
    transfer.reader.close(self.io);
    self.transfer = null;
    try self.history.cancel();
}

fn receive(self: *Self) !void {
    const transfer = if (self.transfer) |*active| active else return;
    var buffer: [64 * 1024]u8 = undefined;
    const n = linux.read(transfer.reader.handle, &buffer, buffer.len);
    switch (linux.errno(n)) {
        .AGAIN, .INTR => return,
        .SUCCESS => {},
        else => return error.ClipboardReadFailed,
    }
    if (n == 0) {
        if (transfer.started) try self.history.finish(std.Io.Clock.real.now(self.io).toSeconds());
    } else {
        defer std.crypto.secureZero(u8, buffer[0..n]);
        // An empty or silent offer never holds a SQLite writer reservation.
        if (!transfer.started) {
            try self.history.begin(transfer.mime, std.Io.Clock.real.now(self.io).toSeconds());
            transfer.started = true;
        }
        if (try self.history.append(buffer[0..n])) return;
    }
    transfer.reader.close(self.io);
    self.transfer = null;
}

fn storageFailure(self: *Self, reason: []const u8) void {
    // Do not emit payloads, MIME strings, database details or a log per copy.
    if (self.storage_failures == 0) std.log.warn("clipboard history operation skipped ({s}), further failures suppressed", .{reason});
    self.storage_failures +|= 1;
}

fn nextPrune(self: *Self, now: i64) i64 {
    const seconds = self.history.expiryDelay(std.Io.Clock.real.now(self.io).toSeconds()) catch |err| {
        self.storageFailure(@errorName(err));
        return now + 60_000;
    };
    return now + seconds * 1000;
}

fn readReady(self: *Self) !void {
    self.receive() catch |err| {
        // A failed COMMIT may leave an open transaction. Never admit another
        // copy until either SQLite rolled it back or our ROLLBACK succeeded.
        try self.abort();
        if (err != error.ClipboardReadFailed) self.storageFailure(@errorName(err));
    };
}

/// Explicit opt-in. The caller must supply an existing owner-only directory.
pub fn run(init: std.process.Init, directory: []const u8, options: []const u8) !void {
    const limits = try std.json.parseFromSlice(History.Limits, init.gpa, options, .{});
    defer limits.deinit();
    if (!std.fs.path.isAbsolute(directory)) return error.PrivateClipboardDirectoryRequired;
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const dir: std.Io.File = .{
        .handle = try std.posix.openat(linux.AT.FDCWD, directory, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0),
        .flags = .{ .nonblocking = false },
    };
    defer dir.close(init.io);
    var stat: linux.Statx = undefined;
    if (linux.errno(linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .UID = true, .MODE = true }, &stat)) != .SUCCESS or
        !stat.mask.TYPE or !stat.mask.UID or !stat.mask.MODE or stat.uid != linux.geteuid() or
        stat.mode & linux.S.IFMT != linux.S.IFDIR or stat.mode & 0o077 != 0) return error.PrivateClipboardDirectoryRequired;
    if (!try dir.tryLock(init.io, .exclusive)) return error.ClipboardHistoryAlreadyOwned;
    defer dir.unlock(init.io);
    const path = try std.mem.printSentinel(&path_buffer, "{s}/clipboard.sqlite3", .{directory}, 0);
    const stop = try Stop.open();
    defer stop.close();
    var conn = try Connection.connect(init.gpa, init.io, init.environ_map);
    defer conn.deinit();
    const timeout: linux.timeval = .{ .sec = 2, .usec = 0 };
    if (linux.errno(linux.setsockopt(conn.fd, linux.SOL.SOCKET, linux.SO.SNDTIMEO, std.mem.asBytes(&timeout), @sizeOf(linux.timeval))) != .SUCCESS) return error.NativeSendTimeoutSetup;
    var history = try History.open(path, limits.value, std.Io.Clock.real.now(init.io).toSeconds());
    defer history.deinit();
    var self: Self = .{ .io = init.io, .history = &history };
    defer if (self.transfer) |transfer| transfer.reader.close(init.io);
    const display: wl.Display = .{ .id = .display };
    const registry = try display.getRegistry(&conn.session);
    try conn.setListener(registry, &self, onRegistry);
    try conn.setListener(try display.sync(&conn.session), &self, onSync);
    var prune_at = self.nextPrune(std.Io.Clock.awake.now(init.io).toMilliseconds());
    while (true) {
        try conn.flush();
        const now = std.Io.Clock.awake.now(init.io).toMilliseconds();
        if (self.transfer) |t| {
            if (now >= t.deadline) try self.abort();
        }
        if (self.transfer == null and now >= prune_at) {
            history.prune(std.Io.Clock.real.now(init.io).toSeconds()) catch |err| {
                self.storageFailure(@errorName(err));
                prune_at = now + 60_000;
                continue;
            };
            prune_at = self.nextPrune(now);
        }
        var fds = [_]std.posix.pollfd{
            .{ .fd = stop.fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = conn.fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = if (self.transfer) |t| t.reader.handle else -1, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const wake = if (self.transfer) |t| t.deadline else prune_at;
        if (try std.posix.poll(&fds, @intCast(wake - now)) == 0) continue;
        if (fds[0].revents != 0) return Stop.consume(init.io, stop.fd);
        if (fds[1].revents != 0) {
            try conn.read();
            // zig-audit: acknowledge discard
            // reason: Listeners handle all effects. Never apply old pipe readiness to a replacement fd.
            _ = try conn.dispatchPending();
            continue;
        }
        if (fds[2].revents != 0) {
            try self.readReady();
            if (self.transfer == null and now < prune_at) prune_at = @min(prune_at, self.nextPrune(now));
        }
    }
}

test "sensitive hint wins in either order and preferred format is stable" {
    var offer: Offer = .{ .object = .{ .id = @fromBackingInt(@intCast(8)) } };
    offer.advertise("text/plain");
    offer.advertise("image/png");
    offer.advertise("text/plain;charset=utf-8");
    try std.testing.expectEqualStrings("image/png", offer.mime.?);
    try std.testing.expect(!offer.marked);
    offer.advertise("x-kde-passwordManagerHint");
    try std.testing.expect(offer.marked);
    var marked: Offer = .{ .object = offer.object };
    marked.advertise("X-KDE-passwordManagerHint ; charset=utf-8");
    marked.advertise("text/plain");
    try std.testing.expect(marked.marked);
}

test "clipboard initial, marked and primary offers only send destroy, clear aborts ordinary read" {
    const testing = std.testing;
    var h = try History.open(":memory:", .{}, 0);
    defer h.deinit();
    var self: Self = .{ .io = testing.io, .history = &h };
    defer if (self.transfer) |t| t.reader.close(testing.io);
    var fds: [2]i32 = undefined;
    try testing.expectEqual(@as(usize, 0), linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    const peer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    defer peer.close(testing.io);
    var conn = Connection.fromFd(testing.allocator, testing.io, fds[0]) catch |err| {
        const file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = false } };
        file.close(testing.io);
        return err;
    };
    defer conn.deinit();
    const device: ext.DataControlDeviceV1 = .{ .id = try conn.session.newId(&ext.DataControlDeviceV1.interface, 1) };
    const Kind = enum { startup, sensitive, primary, ordinary };
    for ([_]Kind{ .startup, .sensitive, .primary, .ordinary }) |kind| {
        const object: ext.DataControlOfferV1 = .{ .id = try conn.session.newId(&ext.DataControlOfferV1.interface, 1) };
        try self.onDevice(&conn, device, .{ .data_offer = .{ .id = object } });
        try self.onMime(&conn, object, .{ .offer = .{ .mime_type = "text/plain" } });
        if (kind == .sensitive) try self.onMime(&conn, object, .{ .offer = .{ .mime_type = "x-kde-passwordManagerHint" } });
        try self.onDevice(&conn, device, if (kind == .primary) .{ .primary_selection = .{ .id = object } } else .{ .selection = .{ .id = object } });
        try testing.expect(self.pending == null);
        try testing.expectEqual(kind == .ordinary, self.transfer != null);
        if (kind == .ordinary) break;
        try conn.flush();
        var buf: [64]u8 = undefined;
        const n = linux.recvfrom(peer.handle, &buf, buf.len, linux.MSG.DONTWAIT, null, null);
        try testing.expectEqual(@as(usize, 8), n);
        const header = @import("wayland-wire").wire.Header.decode(buf[0..8]);
        try testing.expectEqual(object.id, header.object);
        try testing.expectEqual(1, header.opcode);
    }
    try self.onDevice(&conn, device, .{ .selection = .{ .id = null } });
    try testing.expect(self.transfer == null);
    try testing.expect(!self.initial_selection);
}

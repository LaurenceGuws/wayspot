//! Opt-in resident or foreground clipboard history. Explicit restore only. No primary selection,
//! UI connection, or access to any seat other than Snowman's seat0.
const std = @import("std");
const linux = std.os.linux;
const Connection = @import("wayland-client").Connection;
const wl = @import("wayland-protocols").wl;
const ext = @import("wayland-protocols").ext;
const Stop = @import("../stop.zig");
const History = @import("history.zig");
const Control = @import("../control.zig");
const Restore = @import("restore.zig");
const Self = @This();

/// Resident configuration is independent of the standalone picker environment.
pub const Config = struct {
    directory: []const u8,
    limits: History.Limits = .{},

    /// Path and policy errors in the startup JSON are configuration failures.
    pub fn validate(config: Config) !void {
        if (!std.fs.path.isAbsolute(config.directory) or std.mem.indexOfScalar(u8, config.directory, 0) != null or
            config.directory.len + "/clipboard.sqlite3".len >= std.fs.max_path_bytes) return error.PrivateClipboardDirectoryRequired;
        try config.limits.validate();
    }
};

/// The UI reads only this state. The watcher owns its connection, SQLite
/// transactions, restore sources and all transfers until it exits.
pub const Resident = struct {
    const State = enum(u8) { disabled, starting, ready, degraded, failed };
    state: std.atomic.Value(State) = .init(.disabled),
    thread: ?std.Thread = null,
    stop: [2]i32 = .{ -1, -1 },

    /// Start after the main thread blocks process signals. The parsed config
    /// and environment remain immutable and alive until deinit joins the thread.
    pub fn start(self: *Resident, init: std.process.Init, config: Config) !void {
        std.debug.assert(self.thread == null);
        if (linux.errno(linux.pipe2(&self.stop, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.ClipboardPipe;
        errdefer {
            Restore.closeFd(self.stop[0]);
            Restore.closeFd(self.stop[1]);
        }
        self.state.store(.starting, .release);
        self.thread = try std.Thread.spawn(.{}, worker, .{ self, init, config });
    }

    fn worker(self: *Resident, init: std.process.Init, config: Config) void {
        serve(init, config, self.stop[0], self) catch |err| {
            self.state.store(.failed, .release);
            std.log.err("resident clipboard stopped ({s})", .{@errorName(err)});
        };
    }

    /// Only the first regular selection event establishes capture readiness.
    pub fn status(self: *const Resident) []const u8 {
        return @tagName(self.state.load(.acquire));
    }

    /// Closing the only writer wakes the watcher's blocking poll, including
    /// during an empty transfer. The resident alone consumes process signals.
    pub fn deinit(self: *Resident) void {
        const thread = self.thread orelse return;
        Restore.closeFd(self.stop[1]);
        thread.join();
        Restore.closeFd(self.stop[0]);
        self.* = .{};
    }
};

const Offer = struct {
    object: ext.DataControlOfferV1,
    mime: ?[:0]const u8 = null,
    marked: bool = false,
    own: bool = false,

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
resident: ?*Resident = null,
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
selection_at: u64 = 0,
device: ?ext.DataControlDeviceV1 = null,
control: Control = .{},
staging: ?Restore = null,
active: ?Restore = null,
fence: ?wl.Callback = null,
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
    self.device = device;
    try conn.setListener(device, self, onDevice);
}

fn onMime(self: *Self, _: *Connection, offer: ext.DataControlOfferV1, event: ext.DataControlOfferV1.Event) !void {
    if (self.pending == null or self.pending.?.object.id != offer.id) return error.ClipboardOfferOrder;
    const mime = event.offer.mime_type;
    if ((self.staging != null and std.mem.eql(u8, mime, &self.staging.?.marker)) or
        (self.active != null and std.mem.eql(u8, mime, &self.active.?.marker))) self.pending.?.own = true;
    self.pending.?.advertise(mime);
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
            if (initial) {
                if (self.resident) |resident| resident.state.store(if (self.storage_failures == 0) .ready else .degraded, .release);
            }
            self.selection_at = self.tick();
            // Any newer selection, including a clear, supersedes unfinished staging.
            if (self.staging != null and self.staging.?.source == null) self.discardStage();
            if (self.staging != null and self.pending != null and self.pending.?.own) self.staging.?.observed = true;
            try self.abort();
            break :blk s.id orelse return;
        },
        .primary_selection => |s| s.id orelse return,
    };
    const offer = self.pending orelse return error.ClipboardOfferOrder;
    self.pending = null;
    if (object.id != offer.object.id) return error.ClipboardOfferOrder;
    try conn.clearListener(object);
    if (event == .selection and !initial and !offer.own and !offer.marked and offer.mime != null) {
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
    if (!self.initial_selection) {
        if (self.resident) |resident| resident.state.store(.degraded, .release);
    }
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

fn tick(self: *const Self) u64 {
    return @intCast(std.Io.Clock.awake.now(self.io).toMilliseconds());
}

fn discardStage(self: *Self) void {
    if (self.staging) |*stage| {
        std.debug.assert(stage.source == null);
        stage.deinit();
        self.staging = null;
    }
    self.fence = null;
    self.control.reject(error.RestoreRefused);
}

fn onSource(self: *Self, conn: *Connection, source: ext.DataControlSourceV1, event: ext.DataControlSourceV1.Event) !void {
    const slot = if (self.active != null and self.active.?.source.?.id == source.id) &self.active else &self.staging;
    const payload = if (slot.*) |*held| held else {
        if (event == .send) Restore.closeFd(event.send.fd);
        return error.UnexpectedSource;
    };
    std.debug.assert(payload.source.?.id == source.id);
    switch (event) {
        .send => |request| payload.send(request.fd, request.mime_type, self.tick()),
        .cancelled => {
            try conn.clearListener(source);
            try source.destroy(&conn.session);
            payload.deinit();
            slot.* = null;
            if (slot == &self.staging) self.discardStage();
        },
    }
}

fn syncRestore(self: *Self, conn: *Connection) !void {
    const callback = try (wl.Display{ .id = .display }).sync(&conn.session);
    self.fence = callback;
    try conn.setListener(callback, self, onRestoreSync);
}

// The first round trip drains earlier selection changes before set_selection.
// The second bounds denial (including lock) and requires the exact echo.
fn onRestoreSync(self: *Self, conn: *Connection, callback: wl.Callback, _: wl.Callback.Event) !void {
    if (self.fence == null or self.fence.?.id != callback.id) return;
    self.fence = null;
    const stage = &self.staging.?;
    if (stage.source) |source| {
        if (!stage.observed or self.active != null) {
            try conn.clearListener(source);
            try source.destroy(&conn.session);
            stage.source = null;
            return self.discardStage();
        }
        self.active = stage.*;
        self.staging = null;
        self.control.reply("ok\n");
        return;
    }
    stage.validate(self.history.db) catch return self.discardStage();
    if (!self.control.pending or self.tick() >= stage.deadline) return self.discardStage();
    var client = [_]std.posix.pollfd{.{ .fd = self.control.client, .events = std.posix.POLL.IN, .revents = 0 }};
    if (try std.posix.poll(&client, 0) != 0) return self.discardStage();
    const source = try self.manager.?.createDataSource(&conn.session);
    stage.source = source;
    try conn.setListener(source, self, onSource);
    try stage.advertise(&conn.session);
    try self.device.?.setSelection(&conn.session, source);
    try self.syncRestore(conn);
}

fn command(self: *Self, directory: i32) !void {
    var request: [32]u8 = undefined;
    const now = self.tick();
    if (try self.control.advancePacket(now, &request)) |packet| {
        if (self.initial_selection or self.transfer != null or self.staging != null) return self.control.reject(error.ClipboardBusy);
        self.staging = Restore.open(self.history, directory, packet, now, self.selection_at) catch |err| {
            if (err == error.ClipboardChanged) return self.control.reject(error.ClipboardChanged);
            return self.control.reject(error.RestoreRefused);
        };
    }
    if (!self.control.pending and self.staging != null and self.staging.?.source == null) self.discardStage();
}

/// Explicit opt-in. The caller must supply an existing owner-only directory.
pub fn run(init: std.process.Init, directory: []const u8, options: []const u8) !void {
    const limits = try std.json.parseFromSlice(History.Limits, init.gpa, options, .{});
    defer limits.deinit();
    const config: Config = .{ .directory = directory, .limits = limits.value };
    try config.validate();
    const stop = try Stop.open();
    defer stop.close();
    try serve(init, config, stop.fd, null);
    try Stop.consume(init.io, stop.fd);
}

fn serve(init: std.process.Init, config: Config, stop_fd: i32, resident: ?*Resident) !void {
    const directory = config.directory;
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
    var conn = try Connection.connect(std.heap.c_allocator, init.io, init.environ_map);
    defer conn.deinit();
    const timeout: linux.timeval = .{ .sec = 2, .usec = 0 };
    if (linux.errno(linux.setsockopt(conn.fd, linux.SOL.SOCKET, linux.SO.SNDTIMEO, std.mem.asBytes(&timeout), @sizeOf(linux.timeval))) != .SUCCESS) return error.WaylandSendTimeoutSetup;
    var history = try History.open(path, config.limits, std.Io.Clock.real.now(init.io).toSeconds());
    defer history.deinit();
    var self: Self = .{ .io = init.io, .history = &history, .resident = resident };
    self.control = try Control.open(&(try Restore.endpoint(init, directory)));
    defer self.control.deinit();
    defer if (self.staging) |*stage| stage.deinit();
    defer if (self.active) |*payload| payload.deinit();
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
        if (self.transfer == null and self.staging == null and now >= prune_at) {
            history.prune(std.Io.Clock.real.now(init.io).toSeconds()) catch |err| {
                self.storageFailure(@errorName(err));
                prune_at = now + 60_000;
                continue;
            };
            prune_at = self.nextPrune(now);
        }
        const at: u64 = @intCast(now);
        var wake: u64 = @intCast(if (self.transfer) |t| t.deadline else @max(now, prune_at));
        if (self.control.deadline) |deadline| wake = @min(wake, deadline);
        if (self.staging) |*stage| {
            if (stage.source == null and (!self.control.pending or at >= stage.deadline)) {
                self.discardStage();
                continue;
            }
            wake = if (stage.chunks != null) at else self.control.deadline orelse at + 30_000;
        }
        var fds: [5 + Restore.capacity]std.posix.pollfd = @splat(.{ .fd = -1, .events = std.posix.POLL.IN, .revents = 0 });
        fds[0].fd = stop_fd;
        fds[1].fd = conn.fd;
        fds[2].fd = if (self.transfer) |t| t.reader.handle else -1;
        fds[3].fd = self.control.listener;
        fds[4].fd = self.control.client;
        if (self.active) |*payload| payload.prepare(fds[5..], &wake, at);
        // zig-audit: acknowledge discard
        // reason: A timeout can advance staging too. Each owner checks its own revents and deadline.
        _ = try std.posix.poll(&fds, @intCast(wake -| at));
        if (fds[0].revents != 0) return;
        if (fds[1].revents != 0) {
            try conn.read();
            // zig-audit: acknowledge discard
            // reason: Listeners handle all effects. Never apply old pipe readiness to a replacement fd.
            _ = try conn.dispatchPending();
            continue;
        }
        if (self.active) |*payload| payload.pump(fds[5..]);
        if (fds[3].revents != 0 or fds[4].revents != 0 or (self.control.deadline != null and self.tick() >= self.control.deadline.?)) {
            try self.command(dir.handle);
        }
        if (self.staging) |*stage| {
            if (stage.chunks != null) {
                const complete = stage.step() catch {
                    self.discardStage();
                    continue;
                };
                if (complete) try self.syncRestore(&conn);
            }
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
    for ([_][]const u8{
        "X-KDE-passwordManagerHint ; charset=utf-8",
        "application/x-kde-passwordManagerHint",
        "application/x-keepassxc",
        "application/x-clipboard-sensitive",
    }) |marker| {
        var marked: Offer = .{ .object = offer.object };
        marked.advertise(marker);
        marked.advertise("text/plain");
        marked.advertise("image/png");
        try std.testing.expect(marked.marked);
    }
}

test "initial, marked and primary offers only send destroy, clear and marked replacement abort reads" {
    const testing = std.testing;
    var h = try History.open(":memory:", .{}, 0);
    defer h.deinit();
    var owner: Resident = .{};
    try testing.expectEqualStrings("disabled", owner.status());
    owner.state.store(.starting, .release);
    var self: Self = .{ .io = testing.io, .history = &h, .resident = &owner };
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
        try testing.expectEqualStrings("ready", owner.status());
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
    // A marked replacement must also abort an ordinary transfer that
    // already spilled a full chunk and has a partial chunk in memory.
    const sql = @import("sqlite");
    for ([_]bool{ false, true }) |sensitive| {
        const object: ext.DataControlOfferV1 = .{ .id = try conn.session.newId(&ext.DataControlOfferV1.interface, 1) };
        try self.onDevice(&conn, device, .{ .data_offer = .{ .id = object } });
        try self.onMime(&conn, object, .{ .offer = .{ .mime_type = "image/png" } });
        if (sensitive) try self.onMime(&conn, object, .{ .offer = .{ .mime_type = "application/x-clipboard-sensitive" } });
        try self.onDevice(&conn, device, .{ .selection = .{ .id = object } });
        if (!sensitive) {
            try h.begin(self.transfer.?.mime, 1);
            self.transfer.?.started = true;
            const partial: [65537]u8 = @splat(42);
            try testing.expect(try h.append(&partial));
            try testing.expectEqual(1, h.used);
        }
    }
    try testing.expect(self.transfer == null);
    try testing.expectEqual(0, h.used);
    try testing.expectEqual(0, h.chunk[0]);
    try testing.expect(sql.sqlite3_get_autocommit(h.db) != 0);
    const rows = try History.prepare(h.db, "SELECT id FROM copies UNION ALL SELECT copy FROM chunks");
    defer History.finalize(rows);
    try testing.expectEqual(sql.SQLITE_DONE, sql.sqlite3_step(rows));
}

test "denied restore without compositor echo retires the source and never retries" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var h = try History.open(":memory:", .{}, 0);
    defer h.deinit();
    try History.exec(h.db,
        \\INSERT INTO copies(id,created,mime,bytes,token) VALUES(1,unixepoch(),'image/png',3,zeroblob(16));
        \\INSERT INTO chunks VALUES(1,0,x'616263');
    );
    var fds: [2]i32 = undefined;
    try t.expectEqual(0, linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &fds));
    defer Restore.closeFd(fds[1]);
    var conn = Connection.fromFd(t.allocator, t.io, fds[0]) catch |err| {
        Restore.closeFd(fds[0]);
        return err;
    };
    defer conn.deinit();
    var self: Self = .{ .io = t.io, .history = &h };
    const key: History.Key = .{ .id = 1, .pinned = false, .token = @splat(0) };
    const request = Restore.packet(key, 10);
    self.staging = try Restore.open(&h, dir.dir.handle, &request, 10, 0);
    defer if (self.staging) |*stage| stage.deinit();
    try t.expect(!try self.staging.?.step());
    try t.expect(try self.staging.?.step());
    const file = self.staging.?.file;
    const source: ext.DataControlSourceV1 = .{ .id = try conn.session.newId(&ext.DataControlSourceV1.interface, 1) };
    self.staging.?.source = source;
    try conn.setListener(source, &self, onSource);
    const callback: wl.Callback = .{ .id = try conn.session.newId(&wl.Callback.interface, 1) };
    self.fence = callback;
    try self.onRestoreSync(&conn, callback, .{ .done = .{ .callback_data = 0 } });
    try t.expect(self.active == null and self.staging == null and self.fence == null);
    try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(file, linux.F.GETFD, 0)));
    try conn.flush();
    var buf: [64]u8 = undefined;
    try t.expectEqual(8, linux.recvfrom(fds[1], &buf, buf.len, linux.MSG.DONTWAIT, null, null));
    const header = @import("wayland-wire").wire.Header.decode(buf[0..8]);
    try t.expectEqual(source.id, header.object);
    try t.expectEqual(1, header.opcode);
}

//! Opt-in resident or foreground clipboard history. Explicit restore only. No primary selection,
//! UI connection, or access to any seat other than Snowman's seat0.
const std = @import("std");
const linux = std.os.linux;
const Clipboard = @import("wattle_data_control");
const Stop = @import("../stop.zig");
const History = @import("history.zig");
const Control = @import("../control.zig");
const Restore = @import("restore.zig");
const Draft = @import("draft.zig");
const Edit = @import("edit.zig");
const List = @import("list.zig");
const Preview = @import("preview.zig");
const ImagePreview = @import("image_preview.zig");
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
    images: ImagePreview.Slot = .{},

    /// Start after the main thread blocks process signals. The parsed config
    /// and environment remain immutable and alive until deinit joins the thread.
    pub fn start(self: *Resident, init: std.process.Init, config: Config) !void {
        std.debug.assert(self.thread == null);
        if (linux.errno(linux.pipe2(&self.stop, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.ClipboardPipe;
        errdefer {
            Restore.closeFd(self.stop[0]);
            Restore.closeFd(self.stop[1]);
        }
        self.images.io = init.io;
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
        if (self.images.replace(null)) |pixels| pixels.deinit();
        Restore.closeFd(self.stop[0]);
        self.* = .{};
    }
};

const Offer = struct {
    object: Clipboard.Offer,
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
pending: ?Offer = null,
transfer: ?struct {
    reader: std.Io.File,
    mime: [:0]const u8,
    deadline: i64,
    started: bool = false,
} = null,
initial_selection: bool = true,
selection_at: u64 = 0,
control: Control = .{},
staging: ?Restore = null,
active: ?Restore = null,
fence: ?Clipboard.Fence = null,
storage_failures: u64 = 0,
fn onMime(self: *Self, offer: Clipboard.Offer, mime: []const u8) !void {
    if (self.pending == null or !self.pending.?.object.eql(offer)) return error.ClipboardOfferOrder;
    if ((self.staging != null and std.mem.eql(u8, mime, &self.staging.?.marker)) or
        (self.active != null and std.mem.eql(u8, mime, &self.active.?.marker))) self.pending.?.own = true;
    self.pending.?.advertise(mime);
}

fn onDevice(self: *Self, conn: *Clipboard, event: Clipboard.Event) !void {
    const initial = self.initial_selection;
    const object = switch (event) {
        .offer => |object| {
            if (self.pending != null) return error.ClipboardOfferOrder;
            self.pending = .{ .object = object };
            return;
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
            break :blk s orelse return;
        },
        .primary => |s| s orelse return,
        else => return error.ClipboardUnexpectedEvent,
    };
    const offer = self.pending orelse return error.ClipboardOfferOrder;
    self.pending = null;
    if (!object.eql(offer.object)) return error.ClipboardOfferOrder;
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
        try conn.receive(object, mime, fds[1]);
    }
    try conn.discard(object);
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

fn sourceSlot(self: *Self, source: Clipboard.Source) ?*?Restore {
    if (self.active) |*payload| {
        if (payload.source) |id| if (id.eql(source)) return &self.active;
    }
    if (self.staging) |*payload| {
        if (payload.source) |id| if (id.eql(source)) return &self.staging;
    }
    return null;
}

fn syncRestore(self: *Self, conn: *Clipboard) !void {
    self.fence = try conn.fence();
}

// The first round trip drains earlier selection changes before set_selection.
// The second bounds denial (including lock) and requires the exact echo.
fn onRestoreSync(self: *Self, conn: *Clipboard, callback: Clipboard.Fence) !void {
    const fence = self.fence orelse return;
    if (!fence.eql(callback)) return;
    self.fence = null;
    const stage = &self.staging.?;
    if (stage.source) |source| {
        if (!stage.observed or self.active != null) {
            try conn.retire(source);
            stage.source = null;
            return self.discardStage();
        }
        // The compositor confirmed the copy. Failure to record recency must
        // not turn an already successful clipboard write into a refused one.
        self.history.markUsed(stage.key, std.Io.Clock.real.now(self.io).toSeconds()) catch |err|
            self.storageFailure(@errorName(err));
        self.active = stage.*;
        self.staging = null;
        self.control.reply("ok\n");
        return;
    }
    stage.validate(self.history.db) catch return self.discardStage();
    if (!self.control.pending or self.tick() >= stage.deadline) return self.discardStage();
    var client = [_]std.posix.pollfd{.{ .fd = self.control.client, .events = std.posix.POLL.IN, .revents = 0 }};
    if (try std.posix.poll(&client, 0) != 0) return self.discardStage();
    const source = try conn.createSource();
    stage.source = source;
    try stage.advertise(conn);
    try conn.publish(source);
    try self.syncRestore(conn);
}

fn dispatch(self: *Self, conn: *Clipboard) !bool {
    for (0..128) |_| {
        const event = (try conn.next()) orelse return false;
        switch (event) {
            .progress => {},
            .offer, .selection, .primary => try self.onDevice(conn, event),
            .mime => |value| try self.onMime(value.offer, value.name),
            .fenced => |value| try self.onRestoreSync(conn, value),
            .send => |value| {
                const slot = self.sourceSlot(value.source) orelse {
                    Restore.closeFd(value.fd);
                    return error.UnexpectedSource;
                };
                slot.*.?.send(value.fd, value.mime, self.tick());
            },
            .cancelled => |value| {
                const slot = self.sourceSlot(value) orelse return error.UnexpectedSource;
                try conn.retire(value);
                slot.*.?.deinit();
                slot.* = null;
                if (slot == &self.staging) self.discardStage();
            },
        }
    }
    return true;
}

fn command(self: *Self, directory: i32) !void {
    var request: [Draft.request_capacity]u8 = undefined;
    const now = self.tick();
    if (try self.control.advancePacket(now, &request)) |packet| {
        if (self.initial_selection or self.transfer != null or self.staging != null) return self.control.reject(error.ClipboardBusy);
        if (std.mem.eql(u8, packet, List.request)) {
            var buffer: [List.receipt_capacity]u8 = undefined;
            const receipt = List.list(self.history, std.Io.Clock.real.now(self.io).toSeconds(), &buffer) catch |err| return self.control.reject(err);
            return self.control.reply(receipt);
        }
        if (std.mem.startsWith(u8, packet, List.search_tag)) {
            defer std.crypto.secureZero(u8, &request);
            const query = List.Query.parse(packet[List.search_tag.len..]) catch |err| return self.control.reject(err);
            var buffer: [List.receipt_capacity]u8 = undefined;
            const receipt = List.search(self.history, std.Io.Clock.real.now(self.io).toSeconds(), query, &buffer) catch |err| return self.control.reject(err);
            return self.control.reply(receipt);
        }
        if (std.mem.startsWith(u8, packet, List.window_tag)) {
            defer std.crypto.secureZero(u8, &request);
            const body = packet[List.window_tag.len..];
            if (body.len < List.offset_bytes) return self.control.reject(error.ClipboardMetadataInvalid);
            const offset = std.mem.readInt(u32, body[0..List.offset_bytes], .little);
            const query = List.Query.parse(body[List.offset_bytes..]) catch |err| return self.control.reject(err);
            var buffer: [List.receipt_capacity]u8 = undefined;
            const receipt = List.window(self.history, std.Io.Clock.real.now(self.io).toSeconds(), query, offset, &buffer) catch |err| return self.control.reject(err);
            return self.control.reply(receipt);
        }
        if (Edit.kindOf(packet[0])) |kind| {
            var buffer: [List.receipt_capacity]u8 = undefined;
            const receipt = Edit.apply(self.history, kind, packet, std.Io.Clock.real.now(self.io).toSeconds(), &buffer) catch |err| return self.control.reject(err);
            return self.control.reply(receipt);
        }
        if (packet[0] == Draft.read_tag or packet[0] == Draft.save_tag) {
            var buffer: [Draft.receipt_capacity]u8 = undefined;
            defer std.crypto.secureZero(u8, &buffer);
            defer std.crypto.secureZero(u8, &request);
            const wall = std.Io.Clock.real.now(self.io).toSeconds();
            const receipt = (if (packet[0] == Draft.read_tag) Draft.read(self.history, packet, wall, &buffer) else Draft.save(self.history, packet, wall, &buffer)) catch |err| return self.control.reject(err);
            return self.control.reply(receipt);
        }
        if (packet[0] == ImagePreview.operation) {
            const resident = self.resident orelse return self.control.reject(error.ClipboardPreviewUnavailable);
            if (packet.len != @sizeOf(ImagePreview.Request)) return self.control.reject(error.ClipboardPreviewUnavailable);
            const wanted = packet[0..@sizeOf(ImagePreview.Request)].*;
            if (!resident.images.accepts(wanted)) return self.control.reject(error.ClipboardPreviewUnavailable);
            const raster = ImagePreview.read(self.history, wanted, std.Io.Clock.real.now(self.io).toSeconds()) catch |err| return self.control.reject(err);
            if (!resident.images.publish(wanted, raster)) {
                raster.deinit();
                return self.control.reject(error.ClipboardPreviewUnavailable);
            }
            return self.control.reply(&.{ImagePreview.operation});
        }
        if (packet[0] == Preview.operation) {
            var buffer: [Preview.receipt_capacity]u8 = undefined;
            const receipt = Preview.read(self.history, packet, std.Io.Clock.real.now(self.io).toSeconds(), &buffer) catch |err| return self.control.reject(err);
            return self.control.reply(receipt);
        }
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
    var conn: Clipboard = undefined;
    try conn.open(init.gpa, init.environ_map, "seat0");
    defer conn.deinit();
    var history = try History.open(path, config.limits, std.Io.Clock.real.now(init.io).toSeconds());
    defer history.deinit();
    var self: Self = .{ .io = init.io, .history = &history, .resident = resident };
    self.control = try Control.open(&(try Restore.endpoint(init, directory)));
    defer self.control.deinit();
    defer if (self.staging) |*stage| stage.deinit();
    defer if (self.active) |*payload| payload.deinit();
    defer if (self.transfer) |transfer| transfer.reader.close(init.io);
    var prune_at = self.nextPrune(std.Io.Clock.awake.now(init.io).toMilliseconds());
    var send_deadline: ?i64 = null;
    while (true) {
        const more = try self.dispatch(&conn);
        const sent = try conn.flush();
        const now = std.Io.Clock.awake.now(init.io).toMilliseconds();
        if (conn.wantsWrite()) {
            if (sent != 0 or send_deadline == null) send_deadline = now + 2_000;
            if (now >= send_deadline.?) return error.WaylandSendTimeout;
        } else send_deadline = null;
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
        if (send_deadline) |deadline| wake = @min(wake, @as(u64, @intCast(deadline)));
        if (more) wake = at;
        var fds: [5 + Restore.capacity]std.posix.pollfd = @splat(.{ .fd = -1, .events = std.posix.POLL.IN, .revents = 0 });
        fds[0].fd = stop_fd;
        fds[1].fd = try conn.fd();
        if (conn.wantsWrite()) fds[1].events |= linux.POLL.OUT;
        fds[2].fd = if (self.transfer) |t| t.reader.handle else -1;
        fds[3].fd = self.control.listener;
        fds[4].fd = self.control.client;
        if (self.active) |*payload| payload.prepare(fds[5..], &wake, at);
        // zig-audit: acknowledge discard
        // reason: A timeout can advance staging too. Each owner checks its own revents and deadline.
        _ = try std.posix.poll(&fds, @intCast(wake -| at));
        if (fds[0].revents != 0) return;
        if (fds[1].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR | linux.POLL.NVAL) != 0) {
            try conn.read();
            continue; // Never apply old pipe readiness to a replacement fd.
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
    var offer: Offer = .{ .object = .{ .raw = .{ .id = 8, .incarnation = 1 } } };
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
    var conn: Clipboard = undefined;
    try Clipboard.Test.adopt(&conn, fds[0]);
    defer conn.deinit();
    const Kind = enum { startup, sensitive, primary, ordinary };
    for ([_]Kind{ .startup, .sensitive, .primary, .ordinary }) |kind| {
        const object = try Clipboard.Test.offer(&conn);
        try self.onDevice(&conn, .{ .offer = object });
        try self.onMime(object, "text/plain");
        if (kind == .sensitive) try self.onMime(object, "x-kde-passwordManagerHint");
        try self.onDevice(&conn, if (kind == .primary) .{ .primary = object } else .{ .selection = object });
        try testing.expectEqualStrings("ready", owner.status());
        try testing.expect(self.pending == null);
        try testing.expectEqual(kind == .ordinary, self.transfer != null);
        if (kind == .ordinary) break;
        try testing.expectEqual(@as(usize, 8), try conn.flush());
        try Clipboard.Test.expectDestroy(peer.handle, object.raw.id);
    }
    try self.onDevice(&conn, .{ .selection = null });
    try testing.expect(self.transfer == null);
    try testing.expect(!self.initial_selection);
    // A marked replacement must also abort an ordinary transfer that
    // already spilled a full chunk and has a partial chunk in memory.
    const sql = @import("sqlite");
    for ([_]bool{ false, true }) |sensitive| {
        const object = try Clipboard.Test.offer(&conn);
        try self.onDevice(&conn, .{ .offer = object });
        try self.onMime(object, "image/png");
        if (sensitive) try self.onMime(object, "application/x-clipboard-sensitive");
        try self.onDevice(&conn, .{ .selection = object });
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
    var conn: Clipboard = undefined;
    try Clipboard.Test.adopt(&conn, fds[0]);
    defer conn.deinit();
    var self: Self = .{ .io = t.io, .history = &h };
    const key: History.Key = .{ .id = 1, .pinned = false, .token = @splat(0) };
    const request = Restore.packet(key, 10);
    self.staging = try Restore.open(&h, dir.dir.handle, &request, 10, 0);
    defer if (self.staging) |*stage| stage.deinit();
    try t.expect(!try self.staging.?.step());
    try t.expect(try self.staging.?.step());
    const file = self.staging.?.file;
    const source = try Clipboard.Test.source(&conn);
    self.staging.?.source = source;
    const callback = try Clipboard.Test.fence(&conn);
    self.fence = callback;
    try self.onRestoreSync(&conn, callback);
    try t.expect(self.active == null and self.staging == null and self.fence == null);
    try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(file, linux.F.GETFD, 0)));
    try t.expectEqual(@as(usize, 8), try conn.flush());
    try Clipboard.Test.expectDestroy(fds[1], source.raw.id);
}

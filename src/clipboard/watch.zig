//! Opt-in resident or foreground clipboard history. Explicit restore only. No primary selection,
//! UI connection, or access to any seat other than Snowman's seat0.
const std = @import("std");
const linux = std.os.linux;
const wayland = @import("wattle_wayland_client");
const Connection = wayland.Connection;
const clipboard = wayland.clipboard;
const wire = wayland.wire;
const Handle = wayland.objects.Handle;
const display = wayland.objects.Table.display;
const registry_type: wayland.objects.Interface = .{ .name = "wl_registry", .events = &.{ .{}, .{ .payload_size = 4 } } };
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
    object: Handle,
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
manager: ?Handle = null,
manager_global: ?u32 = null,
seats: [16]?struct { global: u32, object: Handle } = @splat(null),
selected: ?Handle = null,
pending: ?Offer = null,
transfer: ?struct {
    reader: std.Io.File,
    mime: [:0]const u8,
    deadline: i64,
    started: bool = false,
} = null,
initial_selection: bool = true,
selection_at: u64 = 0,
device: ?Handle = null,
control: Control = .{},
staging: ?Restore = null,
active: ?Restore = null,
fence: ?Handle = null,
storage_failures: u64 = 0,
discovered: bool = false,
registry: ?Handle = null,
discovery_fence: ?Handle = null,
reap_fence: ?Handle = null,
reap_needed: bool = false,

fn same(left: Handle, right: Handle) bool {
    return left.id == right.id and left.incarnation == right.incarnation;
}

fn matches(optional: ?Handle, object: Handle) bool {
    return if (optional) |handle| same(handle, object) else false;
}

fn connect(init: std.process.Init, storage: []u8) !Connection {
    // The watcher cannot consume the UI's inherited Wayland descriptor.
    if (init.environ_map.get("WAYLAND_SOCKET") != null) return error.ClipboardNeedsDedicatedConnection;
    const name = init.environ_map.get("WAYLAND_DISPLAY") orelse return error.WaylandDisplayMissing;
    if (name.len == 0) return error.WaylandDisplayMissing;
    const path = if (std.fs.path.isAbsolute(name)) name else blk: {
        if (std.mem.indexOfScalar(u8, name, '/') != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, ".."))
            return error.InvalidWaylandPath;
        const runtime = init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.RuntimeDirectoryMissing;
        break :blk try std.fmt.bufPrint(storage, "{s}/{s}", .{ runtime, name });
    };
    return Connection.connect(init.io, path);
}

fn requestWords(conn: *Connection, object: Handle, opcode: u16, words: []const u32) !void {
    var bytes: [64]u8 = undefined;
    var encoded = try wire.Builder.init(&bytes, try conn.objects.requestId(object), opcode);
    for (words) |word| try encoded.word(word);
    try conn.queue(encoded.finish(), &.{});
}

fn sync(conn: *Connection) !Handle {
    const callback = try conn.objects.createSync();
    try requestWords(conn, display, 0, &.{callback.id});
    return callback;
}

fn bind(conn: *Connection, registry: Handle, name: u32, interface: *const wayland.objects.Interface, version: u32) !Handle {
    var bytes: [96]u8 = undefined;
    const object = try conn.objects.create(interface, version);
    var encoded = try wire.Builder.init(&bytes, try conn.objects.requestId(registry), 0);
    try encoded.word(name);
    try encoded.string(interface.name);
    try encoded.word(version);
    try encoded.word(object.id);
    try conn.queue(encoded.finish(), &.{});
    return object;
}

fn onRegistry(self: *Self, conn: *Connection, message: @FieldType(wayland.objects.Event, "message")) !void {
    var body: wire.Reader = .{ .bytes = message.payload };
    const name = try body.word();
    if (message.opcode == 0) {
        const interface = (try body.string()) orelse return error.InvalidRegistryGlobal;
        const version = try body.word();
        if (!body.exhausted() or version == 0) return error.InvalidRegistryGlobal;
        if (std.mem.eql(u8, interface, clipboard.manager.name)) {
            if (self.manager != null) return error.DuplicateClipboardManager;
            self.manager = try bind(conn, message.object, name, &clipboard.manager, 1);
            self.manager_global = name;
        } else if (std.mem.eql(u8, interface, clipboard.seat.name) and version >= 5) {
            for (&self.seats) |*slot| {
                if (slot.* != null) continue;
                slot.* = .{ .global = name, .object = try bind(conn, message.object, name, &clipboard.seat, 5) };
                return;
            }
            return error.ClipboardSeatLimit;
        }
    } else {
        if (!body.exhausted()) return error.InvalidRegistryGlobal;
        if (self.manager_global == name) return error.ClipboardManagerRemoved;
        for (&self.seats) |*slot| {
            const seat = slot.* orelse continue;
            if (seat.global != name) continue;
            if (matches(self.selected, seat.object)) return error.ClipboardSeatRemoved;
            try requestWords(conn, seat.object, 3, &.{}); // wl_seat.release
            try conn.objects.retire(seat.object);
            slot.* = null;
            break;
        }
    }
}

fn onDiscoverySync(self: *Self, conn: *Connection) !void {
    const manager = self.manager orelse return error.ClipboardControlUnavailable;
    if (!self.discovered) {
        self.discovered = true;
        self.discovery_fence = try sync(conn);
        return;
    }
    self.discovery_fence = null;
    var bytes: [64]u8 = undefined;
    const created = try clipboard.getDevice(&conn.objects, manager, self.selected orelse return error.ClipboardSeatMissing, &bytes);
    try created.request.enqueue(conn);
    self.device = created.handle;
}

fn onMime(self: *Self, offer: Handle, mime: []const u8) !void {
    if (self.pending == null or !same(self.pending.?.object, offer)) return error.ClipboardOfferOrder;
    if ((self.staging != null and std.mem.eql(u8, mime, &self.staging.?.marker)) or
        (self.active != null and std.mem.eql(u8, mime, &self.active.?.marker))) self.pending.?.own = true;
    self.pending.?.advertise(mime);
}

fn destroy(conn: *Connection, handle: Handle) !void {
    var bytes: [wire.header_size]u8 = undefined;
    try (try clipboard.destroy(&conn.objects, handle, &bytes)).enqueue(conn);
}

fn onDevice(self: *Self, conn: *Connection, event: clipboard.Event) !void {
    const initial = self.initial_selection;
    const object = switch (event) {
        .finished => return error.ClipboardDeviceFinished,
        .new_offer => |object| {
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
        .primary_selection => |s| s orelse return,
        else => return error.ClipboardUnexpectedEvent,
    };
    const offer = self.pending orelse return error.ClipboardOfferOrder;
    self.pending = null;
    if (!same(object, offer.object)) return error.ClipboardOfferOrder;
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
        var bytes: [96]u8 = undefined;
        try (try clipboard.receive(&conn.objects, object, mime, fds[1], &bytes)).enqueue(conn);
    }
    try destroy(conn, object);
    self.reap_needed = true;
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

fn onSource(self: *Self, conn: *Connection, source: Handle, event: clipboard.Event, descriptor: ?i32) !void {
    const slot = if (self.active != null and matches(self.active.?.source, source)) &self.active else &self.staging;
    if (slot.* == null or !matches(slot.*.?.source, source)) {
        if (descriptor) |fd| Restore.closeFd(fd);
        return error.UnexpectedSource;
    }
    const payload = &slot.*.?;
    switch (event) {
        .send => |mime| payload.send(descriptor orelse return error.ClipboardUnexpectedDescriptor, mime, self.tick()),
        .cancelled => {
            try destroy(conn, source);
            payload.deinit();
            slot.* = null;
            if (slot == &self.staging) self.discardStage();
        },
        else => {
            if (descriptor) |fd| Restore.closeFd(fd);
            return error.ClipboardUnexpectedEvent;
        },
    }
}

fn syncRestore(self: *Self, conn: *Connection) !void {
    self.fence = try sync(conn);
}

// The first round trip drains earlier selection changes before set_selection.
// The second bounds denial (including lock) and requires the exact echo.
fn onRestoreSync(self: *Self, conn: *Connection, callback: Handle) !void {
    if (!matches(self.fence, callback)) return;
    self.fence = null;
    const stage = &self.staging.?;
    if (stage.source) |source| {
        if (!stage.observed or self.active != null) {
            try destroy(conn, source);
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
    var bytes: [64]u8 = undefined;
    const created = try clipboard.createSource(&conn.objects, self.manager.?, &bytes);
    try created.request.enqueue(conn);
    stage.source = created.handle;
    try stage.advertise(conn);
    try (try clipboard.setSelection(&conn.objects, self.device.?, .clipboard, created.handle, &bytes)).enqueue(conn);
    try self.syncRestore(conn);
}

fn dispatch(self: *Self, conn: *Connection) !bool {
    for (0..128) |_| {
        var rights: [1]i32 = undefined;
        const packet = (try conn.next(&rights)) orelse return false;
        var fd: ?i32 = if (packet.descriptor_count == 1) rights[0] else null;
        defer if (fd) |descriptor| Restore.closeFd(descriptor);
        switch (packet.value) {
            .discarded, .deleted => {},
            .orphan => |child| {
                if (child.interface != &clipboard.offer) return error.ClipboardUnexpectedEvent;
                try destroy(conn, child.object);
                self.reap_needed = true;
            },
            .message => |message| {
                if (message.interface == &registry_type) {
                    if (!matches(self.registry, message.object)) return error.ClipboardUnexpectedEvent;
                    try self.onRegistry(conn, message);
                } else if (message.interface == &clipboard.seat) {
                    if (try clipboard.seatName(message)) |name| {
                        if (!std.mem.eql(u8, name, "seat0")) continue;
                        if (self.selected != null and !matches(self.selected, message.object)) return error.AmbiguousClipboardSeat;
                        self.selected = message.object;
                    }
                } else if (matches(self.discovery_fence, message.object)) {
                    try self.onDiscoverySync(conn);
                } else if (matches(self.reap_fence, message.object)) {
                    self.reap_fence = null;
                } else if (matches(self.fence, message.object)) {
                    try self.onRestoreSync(conn, message.object);
                } else if (message.interface == &clipboard.device) {
                    if (!matches(self.device, message.object)) return error.ClipboardUnexpectedEvent;
                    try self.onDevice(conn, try clipboard.decode(&conn.objects, message));
                } else if (message.interface == &clipboard.offer) {
                    const event = try clipboard.decode(&conn.objects, message);
                    if (event != .mime) return error.ClipboardUnexpectedEvent;
                    try self.onMime(message.object, event.mime);
                } else if (message.interface == &clipboard.source) {
                    const event = try clipboard.decode(&conn.objects, message);
                    const transfer_fd = fd;
                    fd = null;
                    try self.onSource(conn, message.object, event, transfer_fd);
                } else if (!std.mem.eql(u8, message.interface.name, "wl_callback")) {
                    return error.ClipboardUnexpectedEvent;
                }
            },
        }
    }
    return true;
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
    var socket_path: [std.fs.max_path_bytes]u8 = undefined;
    var conn = try connect(init, &socket_path);
    defer conn.deinit();
    var history = try History.open(path, config.limits, std.Io.Clock.real.now(init.io).toSeconds());
    defer history.deinit();
    var self: Self = .{ .io = init.io, .history = &history, .resident = resident };
    self.control = try Control.open(&(try Restore.endpoint(init, directory)));
    defer self.control.deinit();
    defer if (self.staging) |*stage| stage.deinit();
    defer if (self.active) |*payload| payload.deinit();
    defer if (self.transfer) |transfer| transfer.reader.close(init.io);
    const registry = try conn.objects.create(&registry_type, 1);
    self.registry = registry;
    try requestWords(&conn, display, 1, &.{registry.id});
    self.discovery_fence = try sync(&conn);
    var prune_at = self.nextPrune(std.Io.Clock.awake.now(init.io).toMilliseconds());
    var send_deadline: ?i64 = null;
    while (true) {
        const more = try self.dispatch(&conn);
        if (self.reap_needed and self.reap_fence == null) {
            self.reap_fence = try sync(&conn);
            self.reap_needed = false;
        }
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
        fds[1].fd = conn.fd();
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
            if (try conn.read() == .closed) return error.ClipboardDisconnected;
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
    var offer: Offer = .{ .object = .{ .id = 8, .incarnation = 1 } };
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
    var conn = Connection.adopt(fds[0]);
    defer conn.deinit();
    const Kind = enum { startup, sensitive, primary, ordinary };
    for ([_]Kind{ .startup, .sensitive, .primary, .ordinary }) |kind| {
        const object = try conn.objects.create(&clipboard.offer, 1);
        try self.onDevice(&conn, .{ .new_offer = object });
        try self.onMime(object, "text/plain");
        if (kind == .sensitive) try self.onMime(object, "x-kde-passwordManagerHint");
        try self.onDevice(&conn, if (kind == .primary) .{ .primary_selection = object } else .{ .selection = object });
        try testing.expectEqualStrings("ready", owner.status());
        try testing.expect(self.pending == null);
        try testing.expectEqual(kind == .ordinary, self.transfer != null);
        if (kind == .ordinary) break;
        try testing.expectEqual(@as(usize, 8), try conn.flush());
        var buf: [64]u8 = undefined;
        const n = linux.recvfrom(peer.handle, &buf, buf.len, linux.MSG.DONTWAIT, null, null);
        try testing.expectEqual(@as(usize, 8), n);
        var received: []const u8 = buf[0..8];
        const header = (try wire.Message.take(&received)).?;
        try testing.expectEqual(object.id, header.object);
        try testing.expectEqual(1, header.opcode);
    }
    try self.onDevice(&conn, .{ .selection = null });
    try testing.expect(self.transfer == null);
    try testing.expect(!self.initial_selection);
    // A marked replacement must also abort an ordinary transfer that
    // already spilled a full chunk and has a partial chunk in memory.
    const sql = @import("sqlite");
    for ([_]bool{ false, true }) |sensitive| {
        const object = try conn.objects.create(&clipboard.offer, 1);
        try self.onDevice(&conn, .{ .new_offer = object });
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
    var conn = Connection.adopt(fds[0]);
    defer conn.deinit();
    var self: Self = .{ .io = t.io, .history = &h };
    const key: History.Key = .{ .id = 1, .pinned = false, .token = @splat(0) };
    const request = Restore.packet(key, 10);
    self.staging = try Restore.open(&h, dir.dir.handle, &request, 10, 0);
    defer if (self.staging) |*stage| stage.deinit();
    try t.expect(!try self.staging.?.step());
    try t.expect(try self.staging.?.step());
    const file = self.staging.?.file;
    const source = try conn.objects.create(&clipboard.source, 1);
    self.staging.?.source = source;
    const callback = try conn.objects.createSync();
    self.fence = callback;
    try self.onRestoreSync(&conn, callback);
    try t.expect(self.active == null and self.staging == null and self.fence == null);
    try t.expectEqual(linux.E.BADF, linux.errno(linux.fcntl(file, linux.F.GETFD, 0)));
    try t.expectEqual(@as(usize, 8), try conn.flush());
    var buf: [64]u8 = undefined;
    try t.expectEqual(8, linux.recvfrom(fds[1], &buf, buf.len, linux.MSG.DONTWAIT, null, null));
    var received: []const u8 = buf[0..8];
    const header = (try wire.Message.take(&received)).?;
    try t.expectEqual(source.id, header.object);
    try t.expectEqual(1, header.opcode);
}

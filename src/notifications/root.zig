//! Drives notification intake, newest-only presentation and exact generation expiry.

const std = @import("std");
const builtin = @import("builtin");
const ShellSurfaces = @import("../shell/surfaces.zig");
const Stop = @import("../stop.zig");
const Composition = @import("composition.zig").Plan;
const Banner = @import("banner.zig").Banner;
const protocol = @import("bus.zig");
const Dbus = protocol.Dbus;
const CloseReason = protocol.CloseReason;
const Event = protocol.Event;
const Method = protocol.Method;
const ReplyError = protocol.ReplyError;
const admission = @import("history.zig");
const Key = admission.Key;
const Owner = admission.Owner;
const Request = admission.Request;
const Presentation = admission.Presentation;
const Audio = @import("sound.zig").Player;

const intake_batch_max = 64;
const reconnect_wait_milliseconds: i64 = 250;

const Closed = struct { key: Key, reason: CloseReason };
const Desired = union(enum) {
    hidden: Key,
    shown: Presentation,

    fn deinit(desired: *Desired, allocator: std.mem.Allocator) void {
        switch (desired.*) {
            .shown => |*presentation| presentation.deinit(allocator),
            .hidden => {},
        }
        desired.* = undefined;
    }
};

// At most one presentation is retained across a bounded D-Bus intake turn.
// No synchronization: intake, persistence and presentation have one owner.
const Pending = struct {
    allocator: std.mem.Allocator,
    desired: ?Desired = null,

    fn clear(self: *Pending) void {
        if (self.desired) |*value| value.deinit(self.allocator);
        self.desired = null;
    }

    fn publish(self: *Pending, value: Presentation) void {
        self.clear();
        self.desired = .{ .shown = value };
    }

    fn hide(self: *Pending, key: Key) void {
        self.clear();
        self.desired = .{ .hidden = key };
    }

    fn take(self: *Pending) ?Desired {
        const value = self.desired;
        self.desired = null;
        return value;
    }
};

const UiState = struct {
    key: ?Key = null,
    deadline: u64 = 0,
    reported: bool = false,

    fn show(state: *UiState, key: Key, now: u64, timeout_ms: u32) void {
        std.debug.assert(key.id != 0 and key.generation != 0);
        std.debug.assert(timeout_ms > 0 and timeout_ms <= admission.timeout_max_ms);
        state.* = .{ .key = key, .deadline = now +| timeout_ms };
    }

    fn hide(state: *UiState, key: Key) bool {
        const current = state.key orelse return false;
        if (key.generation < current.generation) return false;
        if (key.generation == current.generation and key.id != current.id) return false;
        state.* = .{};
        return true;
    }

    fn close(state: *UiState, reason: CloseReason) ?Closed {
        if (state.reported) return null;
        const key = state.key orelse return null;
        state.reported = true;
        return .{ .key = key, .reason = reason };
    }
};

/// A banner can be absent while its accepted notification is still alive.
/// Rendering failure must not stop D-Bus service or extend the expiry deadline.
const Ui = struct {
    banner: Banner = .{},
    composition: ?Composition = null,
    state: UiState = .{},
    visible: ?Presentation = null,

    fn clear(self: *Ui, surfaces: *ShellSurfaces, allocator: std.mem.Allocator) void {
        self.banner.deinit(surfaces);
        if (self.visible) |*value| value.deinit(allocator);
        self.state = .{};
        self.visible = null;
    }

    fn apply(self: *Ui, surfaces: *ShellSurfaces, allocator: std.mem.Allocator, io: std.Io, desired: Desired) !void {
        switch (desired) {
            .hidden => |key| {
                if (self.state.hide(key)) self.clear(surfaces, allocator);
            },
            .shown => |value| {
                if (self.visible) |*prior| prior.deinit(allocator);
                self.visible = value;
                // Establish an expiry before attempting display initialization.
                self.state.show(
                    .{ .id = value.id, .generation = value.generation },
                    nowMilliseconds(io),
                    value.timeout_ms,
                );
                const surface = surfaces.surface(.notification) orelse blk: {
                    try surfaces.acquireTransient(.notification, allocator, io);
                    errdefer surfaces.releaseTransient(.notification);
                    break :blk try surfaces.createTransient(.notification, Banner.extent);
                };
                try self.banner.draw(surface, allocator, &self.visible.?, if (self.composition) |*plan| plan else null);
            },
        }
    }

    fn bannerTurn(self: *Ui, surfaces: *ShellSurfaces, allocator: std.mem.Allocator) !?Closed {
        const item = if (self.visible) |*value| value else return null;
        const surface = surfaces.surface(.notification) orelse return null;
        if (try self.banner.turn(surface, allocator, item, if (self.composition) |*plan| plan else null)) return self.state.close(.dismissed);
        return null;
    }

    fn expired(self: *Ui, now: u64) ?Closed {
        if (self.visible == null or now < self.state.deadline) return null;
        return self.state.close(.expired);
    }
};

fn nowMilliseconds(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).toMilliseconds());
}

test "a stale hide cannot change the deadline or close a replacement" {
    const first: Key = .{ .id = 1, .generation = 1 };
    const replacement: Key = .{ .id = 1, .generation = 2 };
    const next: Key = .{ .id = 2, .generation = 3 };
    var state: UiState = .{};
    try std.testing.expect(!state.hide(first));
    state.show(first, 0, 100);
    state.show(replacement, 10, 100);
    try std.testing.expect(!state.hide(first));
    try std.testing.expect(!state.hide(.{ .id = 2, .generation = 2 }));
    try std.testing.expectEqual(replacement, state.key.?);
    try std.testing.expectEqual(@as(u64, 110), state.deadline);
    state.show(next, 20, 200);
    try std.testing.expectEqual(@as(u64, 220), state.deadline);
    try std.testing.expectEqual(Closed{ .key = next, .reason = .expired }, state.close(.expired).?);
    try std.testing.expect(state.close(.dismissed) == null);
}

test "dismissal reports once and a later generation can retire the banner" {
    const first: Key = .{ .id = 1, .generation = 1 };
    const replacement: Key = .{ .id = 1, .generation = 2 };
    var state: UiState = .{};
    state.show(first, 0, 100);
    try std.testing.expectEqual(Closed{ .key = first, .reason = .dismissed }, state.close(.dismissed).?);
    try std.testing.expect(state.close(.dismissed) == null);
    state.show(replacement, std.math.maxInt(u64) - 1, 100);
    try std.testing.expectEqual(std.math.maxInt(u64), state.deadline);
    try std.testing.expect(!state.reported);
    try std.testing.expect(state.hide(.{ .id = 2, .generation = 3 }));
    try std.testing.expectEqual(UiState{}, state);
}

test "pending presentation retains only the latest owned value" {
    var pending: Pending = .{ .allocator = std.testing.allocator };
    defer pending.clear();
    const one_key: Key = .{ .id = 1, .generation = 1 };
    const two_key: Key = .{ .id = 2, .generation = 2 };
    const one = admission.testRequest(0, "one");
    const two = admission.testRequest(0, "two");
    pending.publish(try Presentation.init(std.testing.allocator, one_key, one));
    pending.hide(one_key);
    pending.publish(try Presentation.init(std.testing.allocator, two_key, two));
    var shown = pending.take().?;
    defer shown.deinit(std.testing.allocator);
    try std.testing.expectEqual(two_key, Key{ .id = shown.shown.id, .generation = shown.shown.generation });
    try std.testing.expect(pending.take() == null);
    pending.publish(try Presentation.init(std.testing.allocator, one_key, one));
    pending.hide(one_key);
    try std.testing.expectEqual(one_key, pending.take().?.hidden);
    try std.testing.expect(pending.take() == null);
}

test "generated intake histories preserve one active and one desired value" {
    if (builtin.fuzz) try std.testing.fuzz({}, fuzzIntake, .{});
    var empty = std.testing.Smith{ .in = "" };
    try fuzzIntake({}, &empty);
}

fn fuzzIntake(_: void, smith: *std.testing.Smith) !void {
    var owner = admission.testOwner(std.testing.allocator);
    defer owner.history.deinit(std.testing.allocator);
    var pending: Pending = .{ .allocator = std.testing.allocator };
    defer pending.clear();
    var text: [128]u8 = undefined;
    for (0..256) |_| {
        if (smith.eosWeightedSimple(1, 7)) break;
        switch (smith.valueRangeLessThan(u8, 0, 3)) {
            0 => {
                const active_id = if (owner.history.active) |active| active.notification_id else 0;
                const replaces_id = if (smith.value(bool)) active_id else smith.value(u32);
                const accepted = owner.acceptAt(
                    admission.testRequest(replaces_id, text[0..smith.slice(&text)]),
                    @as(i64, smith.value(u32)),
                ) catch continue;
                pending.publish(accepted.presentation);
            },
            1 => {
                if (owner.history.active) |active| {
                    const key: Key = .{ .id = active.notification_id, .generation = active.generation };
                    try std.testing.expect(owner.close(key));
                    pending.hide(key);
                }
            },
            2 => if (pending.take()) |value| {
                var owned = value;
                owned.deinit(std.testing.allocator);
            },
            else => return error.InvalidFuzzChoice,
        }
        owner.history.assertValid();
        if (pending.desired) |desired| switch (desired) {
            .shown => |shown| try std.testing.expectEqual(
                Key{ .id = shown.id, .generation = shown.generation },
                owner.activeKey(shown.id).?,
            ),
            .hidden => try std.testing.expect(owner.history.active == null),
        };
    }
}

test "only external connection failures retry" {
    for ([_]error{ BusLost, NameLost, SessionBusUnavailable }{
        error.BusLost, error.NameLost, error.SessionBusUnavailable,
    }) |err| {
        try std.testing.expectEqual(@as(?i64, reconnect_wait_milliseconds), reconnectWait(err));
    }
    try std.testing.expect(reconnectWait(error.NameOwned) == null);
    try std.testing.expect(reconnectWait(error.HistoryWriteFailed) == null);
}

/// One notification service, advanced by the caller's event loop. Keep the
/// owner at a stable address after first showing a banner (Wayland callbacks).
pub const Service = struct {
    owner: Owner,
    surfaces: *ShellSurfaces,
    dbus_owner: Dbus = .{},
    owns_history: bool = false,
    retry_at: u64 = 0,
    pending: Pending,
    ui: Ui = .{},
    audio: Audio = .{},

    /// Creates the history directory owner, without claiming the bus or writer lease.
    pub fn init(allocator: std.mem.Allocator, io: std.Io, state_home: ?[]const u8, home: ?[]const u8, surfaces: *ShellSurfaces, composition: ?Composition) !Service {
        return .{
            .ui = .{ .composition = composition },
            .owner = try Owner.init(allocator, io, state_home, home),
            .surfaces = surfaces,
            .pending = .{ .allocator = allocator },
        };
    }

    /// Retires graphical, pending, bus and history resources; caller flushes first.
    pub fn deinit(self: *Service) void {
        self.audio.stop(self.owner.io);
        self.ui.clear(self.surfaces, self.owner.allocator);
        self.pending.clear();
        self.dbus_owner.close();
        self.owner.deinit();
    }

    fn connect(self: *Service) !void {
        std.debug.assert(!self.owns_history);
        try self.dbus_owner.open();
        errdefer self.dbus_owner.close();
        try self.dbus_owner.own();
        try self.owner.acquireHistory();
        self.owns_history = true;
    }

    fn disconnect(self: *Service) !void {
        self.audio.stop(self.owner.io);
        self.dbus_owner.close();
        // Keep the writer lease through final durability even if the bus name
        // has disappeared. A successor cannot overwrite this transaction.
        defer if (self.owns_history) {
            self.owner.releaseHistory();
            self.owns_history = false;
        };
        if (self.owner.history.active) |active| {
            const retired = self.owner.close(.{
                .id = active.notification_id,
                .generation = active.generation,
            });
            std.debug.assert(retired);
        }
        self.pending.clear();
        self.ui.clear(self.surfaces, self.owner.allocator);
        try self.flush();
    }

    /// Borrows the bus poll descriptor, or -1 while disconnected.
    pub fn fd(self: *const Service) !std.posix.fd_t {
        return self.dbus_owner.fd();
    }

    /// Flushes only while the history writer lease is held.
    pub fn flush(self: *Service) !void {
        // A duplicate owner or disconnected service may not publish history.
        if (self.owns_history) try self.owner.flush();
    }

    /// Advance connection recovery and intake without waiting for traffic.
    pub fn tick(self: *Service, now: u64) !bool {
        if (self.dbus_owner.connection == null) {
            if (now < self.retry_at) return false;
            self.connect() catch |err| {
                const delay = reconnectWait(err) orelse return err;
                self.retry_at = now +| @as(u64, @intCast(delay));
                return false;
            };
        }
        return self.advance() catch |err| {
            const delay = reconnectWait(err) orelse return err;
            try self.disconnect();
            self.retry_at = now +| @as(u64, @intCast(delay));
            return false;
        };
    }

    /// Next monotonic connection retry or active notification expiry deadline.
    pub fn wake(self: *const Service) ?u64 {
        if (self.dbus_owner.connection == null) return self.retry_at;
        return if (self.ui.visible != null) self.ui.state.deadline else null;
    }

    /// Reports a presented banner on a live Wayland surface.
    pub fn visible(self: *const Service) bool {
        return self.ui.banner.visibleNow(self.surfaces.surface(.notification));
    }

    fn advance(self: *Service) !bool {
        const more = try intake(&self.dbus_owner, self);
        try self.flush();
        if (self.pending.take()) |desired| {
            // Only the newest admitted notification from this intake
            // turn plays. Never replay on repaint or history browsing.
            self.ui.apply(self.surfaces, self.owner.allocator, self.owner.io, desired) catch |err| self.bannerFailed(@errorName(err));
            switch (desired) {
                .shown => |item| self.audio.play(self.owner.io, item.sound) catch |err| {
                    std.log.warn("notification sound unavailable: {s}", .{@errorName(err)});
                },
                .hidden => if (self.ui.visible == null) self.audio.stop(self.owner.io),
            }
        }
        return more;
    }

    /// Expiry takes precedence over input. Sending NotificationClosed can
    /// also read D-Bus messages, so ask the caller to check intake before sleeping.
    pub fn bannerTurn(self: *Service, now: u64) !bool {
        if (Banner.closed(self.surfaces.surface(.notification))) self.bannerFailed("LayerClosed");
        const closed = self.ui.expired(now) orelse self.ui.bannerTurn(self.surfaces, self.owner.allocator) catch |err| {
            self.bannerFailed(@errorName(err));
            return false;
        };
        const value = closed orelse return false;
        self.complete(value) catch |err| {
            try self.recoverTurn(err);
            return false;
        };
        return true;
    }

    // zig-audit: acknowledge anyerror
    // reason: Preserve errors from the bus, Wayland display and history without reclassification.
    fn recoverTurn(self: *Service, err: anyerror) !void {
        const delay = reconnectWait(err) orelse return err;
        try self.disconnect();
        self.retry_at = nowMilliseconds(self.owner.io) +| @as(u64, @intCast(delay));
    }

    /// Retires only graphical resources; the logical expiry remains in force.
    pub fn displayLost(self: *Service) void {
        self.bannerFailed("WaylandDisplayLost");
    }

    fn bannerFailed(self: *Service, reason: []const u8) void {
        std.log.err("notification banner failed: {s}", .{reason});
        self.ui.banner.deinit(self.surfaces);
    }

    fn complete(self: *Service, closed: Closed) !void {
        if (!self.owner.close(closed.key)) return;
        self.audio.stop(self.owner.io);
        self.ui.clear(self.surfaces, self.owner.allocator);
        try self.dbus_owner.signalClosed(closed.key.id, closed.reason);
        try self.flush();
    }

    fn close(self: *Service, id: u32) !void {
        if (self.owner.activeKey(id)) |key| {
            const retired = self.owner.close(key);
            std.debug.assert(retired);
            self.pending.hide(key);
            try self.dbus_owner.signalClosed(id, .requested);
        }
        try self.dbus_owner.replyClose();
    }

    fn dispatch(self: *Service, method: Method) !void {
        switch (method) {
            .get_capabilities => try self.dbus_owner.replyCapabilities(),
            .notify => |request| try notify(&self.owner, &self.pending, &self.dbus_owner, request),
            .close => |id| try self.close(id),
            .get_server_information => try self.dbus_owner.replyServerInformation(),
        }
    }
};

// zig-audit: acknowledge anytype
// reason: Exercise the actual reply and ownership transfer with a fallible bus in tests.
fn notify(owner: *Owner, pending: *Pending, bus: anytype, request: Request) !void {
    var accepted = owner.accept(request) catch |err| {
        try bus.replyError(switch (err) {
            error.OutOfMemory => .out_of_memory,
            error.InvalidUtf8 => .invalid_utf8,
            error.FieldTooLong, error.LineTooLong => .field_too_long,
            error.IdExhausted, error.GenerationExhausted, error.HistoryIdExhausted => .id_exhausted,
            else => return err,
        });
        return;
    };
    std.debug.assert(owner.durability.dirty);
    {
        errdefer accepted.presentation.deinit(owner.allocator);
        try bus.replyNotify(accepted.presentation.id);
    }
    // From here even a failed signal leaves the newest presentation owned by pending.
    pending.publish(accepted.presentation);
    if (accepted.displaced) |key| try bus.signalClosed(key.id, .expired);
}

test "Notify replies before publication and signals displacement only after transfer" {
    const Bus = struct {
        owner: *const Owner,
        pending: *const Pending,
        failure: enum { none, reply, signal },
        replies: u32 = 0,
        signals: u32 = 0,

        fn replyError(_: *@This(), _: ReplyError) !void {
            return error.UnexpectedRejection;
        }

        fn replyNotify(self: *@This(), id: u32) !void {
            try std.testing.expect(self.owner.durability.dirty);
            self.replies += 1;
            try std.testing.expectEqual(self.replies, id);
            if (id == 1) {
                try std.testing.expect(self.pending.desired == null);
                return;
            }
            try std.testing.expectEqualStrings("first", self.pending.desired.?.shown.summary);
            if (self.failure == .reply) return error.BusLost;
        }

        fn signalClosed(self: *@This(), id: u32, reason: CloseReason) !void {
            try std.testing.expectEqual(@as(u32, 2), self.replies);
            try std.testing.expectEqual(@as(u32, 1), id);
            try std.testing.expectEqual(CloseReason.expired, reason);
            try std.testing.expectEqualStrings("second", self.pending.desired.?.shown.summary);
            self.signals += 1;
            if (self.failure == .signal) return error.BusLost;
        }
    };
    inline for (.{ .none, .reply, .signal }) |failure| {
        const allocator = std.testing.allocator;
        var owner = admission.testOwner(allocator);
        defer owner.history.deinit(allocator);
        var pending: Pending = .{ .allocator = allocator };
        defer pending.clear();
        var bus: Bus = .{ .owner = &owner, .pending = &pending, .failure = failure };
        try notify(&owner, &pending, &bus, admission.testRequest(0, "first"));
        owner.durability.dirty = false;
        const result = notify(&owner, &pending, &bus, admission.testRequest(0, "second"));
        if (failure == .none) try result else try std.testing.expectError(error.BusLost, result);
        try std.testing.expectEqual(@as(u32, 2), bus.replies);
        try std.testing.expectEqual(@as(u32, if (failure == .reply) 0 else 1), bus.signals);
        try std.testing.expectEqualStrings(if (failure == .reply) "first" else "second", pending.desired.?.shown.summary);
    }
}

// Return to the common event loop after a bounded portion of bus traffic,
// even if the socket still has more queued messages.
// zig-audit: acknowledge anytype
// reason: Zig bus and bounded test transcript share exact message ownership.
// zig-audit: acknowledge anytype
// reason: Zig service and test dispatch transcript share the same intake loop.
fn intake(bus: anytype, service: anytype) !bool {
    for (0..intake_batch_max) |_| {
        defer bus.releaseMessage();
        const event = try bus.next();
        switch (event) {
            .method => |method| try service.dispatch(method),
            .reject => |err| try bus.replyError(err),
            .ignored => {},
            .idle => return false,
            .bus_lost => return error.BusLost,
            .name_lost => return error.NameLost,
        }
    }
    return true;
}

test "bounded real intake yields after 64 messages, then drains the remainder" {
    const Bus = struct {
        remaining: usize = 65,
        dispatched: usize = 0,
        rejected: usize = 0,
        ignored_first: bool = true,
        open_turn: bool = false,
        released: usize = 0,

        fn next(self: *@This()) !Event {
            try std.testing.expect(!self.open_turn);
            self.open_turn = true;
            if (self.ignored_first) {
                self.ignored_first = false;
                return .ignored;
            }
            if (self.remaining == 0) return .idle;
            self.remaining -= 1;
            return if (self.remaining == 1) .{ .reject = .invalid_signature } else .{ .method = .get_capabilities };
        }
        fn releaseMessage(self: *@This()) void {
            std.debug.assert(self.open_turn);
            self.open_turn = false;
            self.released += 1;
        }
        fn dispatch(self: *@This(), method: Method) !void {
            try std.testing.expect(self.open_turn);
            try std.testing.expect(method == .get_capabilities);
            self.dispatched += 1;
        }
        fn replyError(self: *@This(), err: ReplyError) !void {
            try std.testing.expect(self.open_turn);
            try std.testing.expectEqual(ReplyError.invalid_signature, err);
            self.rejected += 1;
        }
    };
    var bus: Bus = .{};
    try std.testing.expect(try intake(&bus, &bus));
    try std.testing.expectEqual(@as(usize, 63), bus.dispatched);
    try std.testing.expectEqual(@as(usize, 2), bus.remaining);
    try std.testing.expectEqual(@as(usize, 64), bus.released);
    try std.testing.expect(!bus.open_turn);
    try std.testing.expect(!try intake(&bus, &bus));
    try std.testing.expectEqual(@as(usize, 64), bus.dispatched);
    try std.testing.expectEqual(@as(usize, 1), bus.rejected);
    try std.testing.expectEqual(@as(usize, 0), bus.remaining);
    try std.testing.expectEqual(@as(usize, 67), bus.released);
    try std.testing.expect(!bus.open_turn);
}

// zig-audit: acknowledge anyerror
// reason: Only the three explicit connection-loss errors authorize a retry.
fn reconnectWait(err: anyerror) ?i64 {
    return switch (err) {
        error.BusLost, error.NameLost, error.SessionBusUnavailable => reconnect_wait_milliseconds,
        else => null,
    };
}

/// Standalone compatibility entrypoint, driven by the same sequential service
/// used by the unified resident. When hidden, no graphical connection is retained.
pub fn run(allocator: std.mem.Allocator, io: std.Io, state_home: ?[]const u8, home: ?[]const u8, env: *std.process.Environ.Map) !void {
    const stop = try Stop.open();
    defer stop.close();
    var surfaces: ShellSurfaces = .{ .env = env };
    var service = try Service.init(allocator, io, state_home, home, &surfaces, null);
    defer service.deinit();
    const result = serve(&service, stop.fd);
    // Preserve the original error if a final durability attempt also fails.
    if (result) |_| {
        try service.flush();
    } else |err| {
        if (service.owner.durability.failure == null) service.flush() catch |flush_error| {
            std.log.err("notification history final flush failed: {s}", .{@errorName(flush_error)});
        };
        return err;
    }
}

fn serve(service: *Service, stop_fd: std.posix.fd_t) !void {
    var bus_ready = true;
    while (true) {
        // Even a full intake batch yields to termination and Wayland input.
        const timeout: i32 = if (bus_ready) 0 else if (service.wake()) |end|
            @intCast(@min(end -| nowMilliseconds(service.owner.io), std.math.maxInt(i32)))
        else
            -1;
        var fds = [_]std.posix.pollfd{
            .{ .fd = stop_fd, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = try service.fd(), .events = std.posix.POLL.IN, .revents = 0 },
            service.surfaces.displayPollFd(),
        };
        const ready = try std.posix.poll(&fds, timeout);
        if (fds[0].revents != 0) {
            try Stop.consume(service.owner.io, stop_fd);
            return;
        }
        service.surfaces.readDisplay(fds[2].revents) catch |err| {
            std.log.warn("notification display failed: {s}", .{@errorName(err)});
            service.displayLost();
        };
        const signaled = try service.bannerTurn(nowMilliseconds(service.owner.io));
        if (bus_ready or signaled or ready == 0 or fds[1].revents != 0) {
            bus_ready = try service.tick(nowMilliseconds(service.owner.io));
        }
    }
}

test "a stale hidden generation cannot retire a newer presentation" {
    const allocator = std.testing.allocator;
    var owner: ShellSurfaces = .{};
    const source = admission.testRequest(0, "newer");
    var ui: Ui = .{
        .state = .{ .key = .{ .id = 7, .generation = 2 }, .deadline = 100 },
        .visible = try Presentation.init(allocator, .{ .id = 7, .generation = 2 }, source),
    };
    defer ui.clear(&owner, allocator);
    try ui.apply(&owner, allocator, std.testing.io, .{
        .hidden = .{ .id = 7, .generation = 1 },
    });
    try std.testing.expect(ui.visible != null);
    try std.testing.expectEqual(@as(u64, 2), ui.visible.?.generation);
    // Coalescing a new notification and its closure before presentation
    // must still retire the older surface and its presentation.
    try ui.apply(&owner, allocator, std.testing.io, .{
        .hidden = .{ .id = 8, .generation = 3 },
    });
    try std.testing.expect(ui.visible == null);
}

test "a new generation retains its expiry when banner initialization fails" {
    const allocator = std.testing.allocator;
    var owner: ShellSurfaces = .{}; // No display environment, by construction.
    const source = admission.testRequest(0, "replacement");
    var ui: Ui = .{
        .state = .{
            .key = .{ .id = 7, .generation = 1 },
            .deadline = 100,
            .reported = true,
        },
    };
    defer ui.clear(&owner, allocator);
    const value = try Presentation.init(allocator, .{ .id = 7, .generation = 2 }, source);
    try std.testing.expectError(
        error.WaylandDisplayEnvironment,
        ui.apply(&owner, allocator, std.testing.io, .{ .shown = value }),
    );
    try std.testing.expect(owner.surface(.notification) == null);
    try std.testing.expectEqual(@as(u8, 0), owner.transientCount());
    try std.testing.expect(ui.expired(ui.state.deadline - 1) == null);
    const closed = ui.expired(ui.state.deadline) orelse return error.MissingExpiry;
    try std.testing.expectEqual(Key{ .id = 7, .generation = 2 }, closed.key);
    try std.testing.expectEqual(CloseReason.expired, closed.reason);
    try std.testing.expect(ui.expired(ui.state.deadline) == null);
}

test "bounded intake retires incoming requests on every exit path" {
    const Bus = struct {
        event: Event,
        fail_next: bool = false,
        retained: bool = false,
        releases: usize = 0,

        fn next(self: *@This()) !Event {
            try std.testing.expect(!self.retained);
            self.retained = true;
            if (self.fail_next) return error.ReceiveFailed;
            return self.event;
        }

        fn dispatch(self: *@This(), _: Method) !void {
            try std.testing.expect(self.retained);
            return error.DispatchFailed;
        }

        fn replyError(self: *@This(), _: ReplyError) !void {
            try std.testing.expect(self.retained);
            return error.ReplyFailed;
        }

        fn releaseMessage(self: *@This()) void {
            std.debug.assert(self.retained);
            self.retained = false;
            self.releases += 1;
        }
    };
    var receive: Bus = .{ .event = .idle, .fail_next = true };
    try std.testing.expectError(error.ReceiveFailed, intake(&receive, &receive));
    try std.testing.expectEqual(@as(usize, 1), receive.releases);
    try std.testing.expect(!receive.retained);
    var dispatch: Bus = .{ .event = .{ .method = .get_capabilities } };
    try std.testing.expectError(error.DispatchFailed, intake(&dispatch, &dispatch));
    try std.testing.expectEqual(@as(usize, 1), dispatch.releases);
    try std.testing.expect(!dispatch.retained);
    var reject: Bus = .{ .event = .{ .reject = .invalid_signature } };
    try std.testing.expectError(error.ReplyFailed, intake(&reject, &reject));
    try std.testing.expectEqual(@as(usize, 1), reject.releases);
    try std.testing.expect(!reject.retained);
    var lost: Bus = .{ .event = .name_lost };
    try std.testing.expectError(error.NameLost, intake(&lost, &lost));
    try std.testing.expectEqual(@as(usize, 1), lost.releases);
    try std.testing.expect(!lost.retained);
    var disconnected: Bus = .{ .event = .bus_lost };
    try std.testing.expectError(error.BusLost, intake(&disconnected, &disconnected));
    try std.testing.expectEqual(@as(usize, 1), disconnected.releases);
    try std.testing.expect(!disconnected.retained);
}

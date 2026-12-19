//! Shell ownership for one shared display, transient role slots and the panel registry.
//! Wattle owns protocol objects; callers borrow only their role's surface.
const std = @import("std");
const Self = @This();
const shm = @import("surface.zig");

/// A transient shell role has at most one live occurrence.
pub const Role = enum { picker, clipboard, notification };
const Transient = struct {
    leased: bool = false,
    surface: ?*shm.Surface = null,
};

// The resident retains no connection while every role is cold. A picker
// can retire just its surface, keeping its display for the focus fence.
env: ?*std.process.Environ.Map = null,
connection: ?*shm.Display = null,
transient: std.enums.EnumArray(Role, Transient) = .initFill(.{}),
panel_registry: bool = false,

/// Acquire the role's own slot before creating its surface.
pub fn acquireTransient(self: *Self, role: Role, allocator: std.mem.Allocator, io: std.Io) !void {
    const slot = self.transient.getPtr(role);
    if (slot.leased) return error.TransientRoleAlreadyOwned;
    if ((role == .picker and self.transient.get(.clipboard).leased) or
        (role == .clipboard and self.transient.get(.picker).leased)) return error.ExclusiveShellRoleActive;
    try self.ensureDisplay(allocator, io);
    slot.leased = true;
}

/// Count leases for the existing resident status interface.
pub fn transientCount(self: *const Self) u8 {
    return @as(u8, @intFromBool(self.transient.get(.picker).leased)) +
        @as(u8, @intFromBool(self.transient.get(.notification).leased)) +
        @intFromBool(self.transient.get(.clipboard).leased);
}

/// Borrow this role's surface until it retires.
pub fn surface(self: *const Self, role: Role) ?*shm.Surface {
    return self.transient.get(role).surface;
}

/// Create exactly one transient surface on its admitted display.
pub fn createTransient(self: *Self, role: Role, extent: shm.Extent) !*shm.Surface {
    const slot = self.transient.getPtr(role);
    if (!slot.leased) return error.TransientRoleNotOwned;
    if (slot.surface != null) return error.TransientSurfaceAlreadyOpen;
    const layer: shm.Role = switch (role) {
        .picker => .picker,
        .clipboard => .clipboard,
        .notification => .notification,
    };
    const window = try shm.Surface.create(self.connection.?, layer, extent, null);
    slot.surface = window;
    return window;
}

/// Retire the role surface without releasing the display needed for a fence.
pub fn retireTransient(self: *Self, role: Role) void {
    const slot = self.transient.getPtr(role);
    const window = slot.surface orelse return;
    slot.surface = null;
    window.destroy() catch |err| {
        if (role == .picker or role == .clipboard) self.connection.?.failed = true;
        std.log.warn("{s} surface retirement failed: {s}", .{ @tagName(role), @errorName(err) });
    };
    std.log.info("{s} surface retired", .{@tagName(role)});
}

/// Borrow the display under its one independent panel registry lease.
pub fn acquirePanels(self: *Self, allocator: std.mem.Allocator, io: std.Io) !*shm.Display {
    if (self.panel_registry) return error.PanelRegistryAlreadyOwned;
    try self.ensureDisplay(allocator, io);
    self.panel_registry = true;
    return self.connection.?;
}

fn ensureDisplay(self: *Self, allocator: std.mem.Allocator, io: std.Io) !void {
    if (self.connection) |display| {
        if (display.failed) return error.WaylandConnectionFailed;
        std.debug.assert(self.transientCount() > 0 or self.panel_registry);
        return;
    }
    std.debug.assert(self.transientCount() == 0 and !self.panel_registry);
    const env = self.env orelse return error.WaylandDisplayEnvironment;
    const display = try shm.Display.open(allocator, env);
    errdefer display.destroy();
    const start = std.Io.Clock.awake.now(io);
    while (display.status() == .discovering) try readBefore(display, io, start);
    if (display.status() != .ready) return error.WaylandDisplayNotReady;
    self.connection = display;
    std.log.info("Wayland connection opened", .{});
}

/// Retire this role and relinquish its lease without touching a sibling.
pub fn releaseTransient(self: *Self, role: Role) void {
    const slot = self.transient.getPtr(role);
    if (!slot.leased) return;
    std.debug.assert(self.connection != null);
    self.retireTransient(role);
    slot.leased = false;
    self.retireIdle();
}

/// Release the registry after all panel surfaces have retired.
pub fn releasePanels(self: *Self) void {
    std.debug.assert(self.connection != null and self.panel_registry);
    self.panel_registry = false;
    self.retireIdle();
}

fn retireIdle(self: *Self) void {
    if (self.transientCount() != 0 or self.panel_registry) return;
    const display = self.connection.?;
    self.connection = null;
    display.destroy();
    std.log.info("Wayland connection retired", .{});
}

/// Reads one ready compositor turn within the caller's original two-second wait budget.
/// The transport's synchronous sends retain their separate socket timeout.
pub fn readBefore(display: *shm.Display, io: std.Io, start: std.Io.Timestamp) !void {
    const linux = std.os.linux;
    while (true) {
        if (display.failed) return error.WaylandConnectionFailed;
        const timeout = try remainingBefore(start, std.Io.Clock.awake.now(io));
        var fds = [_]std.posix.pollfd{display.pollFd()};
        const result = linux.poll(&fds, fds.len, timeout);
        switch (linux.errno(result)) {
            .SUCCESS => {
                if (result == 0) return error.DisplayDeadline;
                // Do not start a blocking read after the wait budget expired.
                const remaining = try remainingBefore(start, std.Io.Clock.awake.now(io));
                std.debug.assert(remaining > 0);
                return display.advance(fds[0].revents);
            },
            .INTR => {
                try io.checkCancel();
                continue;
            },
            else => return error.DisplayPollFailed,
        }
    }
}

fn remainingBefore(start: std.Io.Timestamp, now: std.Io.Timestamp) !i32 {
    const elapsed = start.durationTo(now).toNanoseconds();
    const budget = 2 * std.time.ns_per_s;
    if (elapsed < 0) return error.DisplayClockInvalid;
    if (elapsed >= budget) return error.DisplayDeadline;
    return @intCast(@divTrunc(budget - elapsed + std.time.ns_per_ms - 1, std.time.ns_per_ms));
}

test "Wayland wait budget uses the original monotonic start" {
    const start: std.Io.Timestamp = .zero;
    try std.testing.expectEqual(@as(i32, 2000), try remainingBefore(start, start));
    try std.testing.expectEqual(
        @as(i32, 1),
        try remainingBefore(start, .fromNanoseconds(2 * std.time.ns_per_s - 1)),
    );
    try std.testing.expectError(
        error.DisplayDeadline,
        remainingBefore(start, .fromNanoseconds(2 * std.time.ns_per_s)),
    );
    try std.testing.expectError(error.DisplayClockInvalid, remainingBefore(start, .fromNanoseconds(-1)));
}

/// Borrows display readiness, or a disabled poll entry when no lease is live.
pub fn displayPollFd(self: *const Self) std.posix.pollfd {
    return if (self.connection) |display| display.pollFd() else .{ .fd = -1, .events = 0, .revents = 0 };
}

/// Consume the outer loop's readiness once, before either role changes the lease.
pub fn readDisplay(self: *Self, events: i16) !void {
    if (events == 0) return;
    const display = self.connection orelse return error.WaylandDisplayNotReady;
    if (events & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
        display.failed = true;
        return error.WaylandConnectionFailed;
    }
    try display.advance(events);
}

test "failed role admission leaves both shell slots cold" {
    const t = std.testing;
    var owner: Self = .{};
    try t.expectError(error.TransientRoleNotOwned, owner.createTransient(.picker, .{ .width = 1, .height = 1 }));
    try t.expectError(error.WaylandDisplayEnvironment, owner.acquireTransient(.notification, t.allocator, t.io));
    owner.releaseTransient(.notification);
    try t.expect(owner.connection == null);
    try t.expectEqual(0, owner.transientCount());
    try t.expect(owner.surface(.picker) == null and owner.surface(.notification) == null);
}

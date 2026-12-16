//! Main-thread native display lifetime shared by transient graphical roles and panel registry.
const std = @import("std");
const Self = @This();
const shm = @import("surface.zig");

// One visible-session owner. Standalone and resident roles borrow the same
// API; the resident retains no native connection while all leases are cold.
env: ?*const std.process.Environ.Map = null,
native: ?*shm.Display = null,
native_users: u8 = 0,
panel_registry: bool = false,

/// Two independent visible legacy leases; the panel registry has its own lease.
pub fn acquireNative(self: *Self, allocator: std.mem.Allocator, io: std.Io) !*shm.Display {
    if (self.native) |display| if (display.failed) return error.NativeConnectionFailed;
    if (self.native_users >= shm.max_legacy_roles) return error.NativeLeaseLimit;
    const display = try self.ensureDisplay(allocator, io);
    self.native_users += 1;
    return display;
}

/// Borrow the display under its one independent panel registry lease.
pub fn acquirePanels(self: *Self, allocator: std.mem.Allocator, io: std.Io) !*shm.Display {
    if (self.panel_registry) return error.PanelRegistryAlreadyOwned;
    const display = try self.ensureDisplay(allocator, io);
    self.panel_registry = true;
    return display;
}

fn ensureDisplay(self: *Self, allocator: std.mem.Allocator, io: std.Io) !*shm.Display {
    if (self.native) |display| {
        if (display.failed) return error.NativeConnectionFailed;
        std.debug.assert(self.native_users > 0 or self.panel_registry);
        return display;
    }
    std.debug.assert(self.native_users == 0 and !self.panel_registry);
    const env = self.env orelse return error.NativeDisplayEnvironment;
    const display = try shm.Display.open(allocator, io, env);
    errdefer display.destroy();
    const start = std.Io.Clock.awake.now(io);
    while (display.status() == .discovering) try readBefore(display, io, start);
    if (display.status() != .ready) return error.NativeDisplayNotReady;
    self.native = display;
    std.log.info("native UI connection opened", .{});
    return display;
}

/// Release one picker or notification lease; retire only when all leases are cold.
pub fn releaseNative(self: *Self) void {
    std.debug.assert(self.native != null and self.native_users > 0 and self.native_users <= shm.max_legacy_roles);
    self.native_users -= 1;
    self.retireIdle();
}

/// Release the registry after all panel surfaces have retired.
pub fn releasePanels(self: *Self) void {
    std.debug.assert(self.native != null and self.panel_registry);
    self.panel_registry = false;
    self.retireIdle();
}

fn retireIdle(self: *Self) void {
    if (self.native_users != 0 or self.panel_registry) return;
    const display = self.native.?;
    self.native = null;
    display.destroy();
    std.log.info("native UI connection retired", .{});
}

/// Reads one ready compositor turn within the caller's original two-second wait budget.
/// The transport's synchronous sends retain their separate socket timeout.
pub fn readBefore(display: *shm.Display, io: std.Io, start: std.Io.Timestamp) !void {
    const linux = std.os.linux;
    while (true) {
        if (display.failed) return error.NativeConnectionFailed;
        const timeout = try remainingBefore(start, std.Io.Clock.awake.now(io));
        var fds = [_]std.posix.pollfd{.{ .fd = display.fd(), .events = std.posix.POLL.IN, .revents = 0 }};
        const result = linux.poll(&fds, fds.len, timeout);
        switch (linux.errno(result)) {
            .SUCCESS => {
                if (result == 0) return error.NativeUiDeadline;
                // Do not start a blocking read after the wait budget expired.
                const remaining = try remainingBefore(start, std.Io.Clock.awake.now(io));
                std.debug.assert(remaining > 0);
                return display.readReady();
            },
            .INTR => {
                try io.checkCancel();
                continue;
            },
            else => return error.NativeUiPollFailed,
        }
    }
}

fn remainingBefore(start: std.Io.Timestamp, now: std.Io.Timestamp) !i32 {
    const elapsed = start.durationTo(now).toNanoseconds();
    const budget = 2 * std.time.ns_per_s;
    if (elapsed < 0) return error.NativeUiClockInvalid;
    if (elapsed >= budget) return error.NativeUiDeadline;
    return @intCast(@divTrunc(budget - elapsed + std.time.ns_per_ms - 1, std.time.ns_per_ms));
}

test "native UI wait budget uses the original monotonic start" {
    const start: std.Io.Timestamp = .zero;
    try std.testing.expectEqual(@as(i32, 2000), try remainingBefore(start, start));
    try std.testing.expectEqual(
        @as(i32, 1),
        try remainingBefore(start, .fromNanoseconds(2 * std.time.ns_per_s - 1)),
    );
    try std.testing.expectError(
        error.NativeUiDeadline,
        remainingBefore(start, .fromNanoseconds(2 * std.time.ns_per_s)),
    );
    try std.testing.expectError(error.NativeUiClockInvalid, remainingBefore(start, .fromNanoseconds(-1)));
}

/// Borrows the display descriptor, or -1 when no role or registry holds a lease.
pub fn nativeFd(self: *const Self) std.posix.fd_t {
    return if (self.native) |display| display.fd() else -1;
}

/// Consume the outer loop's readiness once, before either role changes the lease.
pub fn readNative(self: *Self, events: i16) !void {
    if (events == 0) return;
    const display = self.native orelse return error.NativeDisplayNotReady;
    if (events & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
        display.failed = true;
        return error.NativeConnectionFailed;
    }
    if (events & std.posix.POLL.IN != 0) try display.readReady();
}

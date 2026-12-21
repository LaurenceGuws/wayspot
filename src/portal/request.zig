//! One asynchronous screenshot request. Its transport and UI borrow this owner.
const std = @import("std");

/// UI tokens are process-local, deliberately independent of D-Bus paths.
pub const Ticket = u64;
/// Bound the lifetime of an unanswered user prompt.
pub const timeout_ms: u64 = 60_000;

/// Screenshot v3 target values; the backend may select only one.
pub const Target = enum(u32) {
    choose = 0,
    screen = 1,
    window = 2,
    area = 4,
    active_window = 8,
};

/// Always-available exact-source modes, even without a Region selector.
pub const available_targets: u32 = @backingInt(Target.screen) | @backingInt(Target.window);

/// Unknown or unimplemented wire flags aren't usable as individual targets.
pub fn explicitTarget(value: u32) ?Target {
    return switch (value) {
        @backingInt(Target.screen) => .screen,
        @backingInt(Target.window) => .window,
        @backingInt(Target.area) => .area,
        else => null,
    };
}

/// An explicit app request cannot be widened by an authored picker.
pub fn permits(requested: Target, selected: Target) bool {
    return explicitTarget(@backingInt(selected)) != null and (requested == .choose or requested == selected);
}

/// Consent is single-use and precedes any pixel acquisition.
pub const Phase = enum { choosing, capturing };

/// The effect owned by the caller, never chosen by Lua.
pub const Purpose = enum { screenshot, screencast };

/// Minimal, owned data for a consent view. Empty app IDs are valid for host apps.
pub const View = struct {
    ticket: Ticket,
    phase: Phase = .choosing,
    target: Target,
    area_enabled: bool = false,
    purpose: Purpose = .screenshot,
    app: [160]u8 = undefined,
    app_len: usize,

    /// Borrow the checked application identifier for consent text.
    pub fn appId(self: *const View) []const u8 {
        return self.app[0..self.app_len];
    }
};

/// The bus owns object paths; the shell and worker only get a monotonic ticket.
pub const Request = struct {
    next: Ticket = 1,
    current: ?View = null,
    deadline: u64 = 0,

    /// Admit one new request without evicting the current requester.
    pub fn begin(self: *Request, app_id: []const u8, target: Target, now: u64) !Ticket {
        if (self.current != null) return error.PortalBusy;
        var pending: View = .{ .ticket = self.next, .target = target, .app_len = app_id.len };
        if (app_id.len > pending.app.len or !std.unicode.utf8ValidateSlice(app_id))
            return error.InvalidAppId;
        if (std.mem.indexOfAny(u8, app_id, "\x00\r\n") != null) return error.InvalidAppId;
        // Zig passes these values to Lua as positive signed integers.
        if (self.next > std.math.maxInt(i64)) return error.PortalTicketsExhausted;
        @memcpy(pending.app[0..app_id.len], app_id);
        self.current = pending;
        self.next += 1;
        self.deadline = now +| timeout_ms;
        return pending.ticket;
    }

    /// Borrow the pending request until the next state transition.
    pub fn view(self: *const Request) ?*const View {
        return if (self.current) |*current| current else null;
    }

    /// Crossing into capture needs a live, exact consent ticket.
    pub fn approve(self: *Request, ticket: Ticket, now: u64) bool {
        const current = if (self.current) |*value| value else return false;
        if (current.ticket != ticket or current.phase != .choosing or now >= self.deadline) return false;
        current.phase = .capturing;
        return true;
    }

    /// A result only belongs to an approved, unexpired request.
    pub fn complete(self: *Request, ticket: Ticket, now: u64) bool {
        const current = self.current orelse return false;
        if (current.ticket != ticket or current.phase != .capturing or now >= self.deadline) return false;
        return self.cancel(ticket);
    }

    /// Close, deny, or transport retirement withdraws this exact ticket.
    pub fn cancel(self: *Request, ticket: Ticket) bool {
        const current = self.current orelse return false;
        if (current.ticket != ticket) return false;
        self.current = null;
        return true;
    }

    /// Report the exact ticket to retire without changing transport state.
    pub fn expired(self: *const Request, now: u64) ?Ticket {
        const current = self.current orelse return null;
        return if (now >= self.deadline) current.ticket else null;
    }
};

test "a portal request cannot approve twice or publish after close" {
    var request: Request = .{};
    const old = try request.begin("org.example.Reader", .window, 100);
    try std.testing.expectEqualStrings("org.example.Reader", request.view().?.appId());
    try std.testing.expectError(error.PortalBusy, request.begin("", .screen, 101));
    try std.testing.expect(!request.complete(old, 102));
    try std.testing.expect(request.approve(old, 103));
    try std.testing.expect(!request.approve(old, 104));
    try std.testing.expect(request.cancel(old));
    const fresh = try request.begin("", .screen, 106);
    try std.testing.expect(fresh != old);
    try std.testing.expect(!request.complete(old, 107));
    try std.testing.expect(!request.cancel(old));
    try std.testing.expect(request.approve(fresh, 108));
    try std.testing.expect(request.complete(fresh, 109));
    try std.testing.expect(request.view() == null);
}

test "deadline denies admission and late completion without reusing a ticket" {
    var request: Request = .{};
    const old = try request.begin("", .window, 0);
    try std.testing.expect(!request.approve(old, timeout_ms));
    try std.testing.expectEqual(old, request.expired(timeout_ms).?);
    try std.testing.expect(request.cancel(old));
    const fresh = try request.begin("app", .screen, 100_000);
    try std.testing.expect(request.approve(fresh, 100_000));
    try std.testing.expect(!request.complete(fresh, 100_000 + timeout_ms));
    try std.testing.expectEqual(fresh, request.expired(100_000 + timeout_ms).?);
}

test "malformed app metadata never occupies the portal slot" {
    var request: Request = .{};
    try std.testing.expectError(error.InvalidAppId, request.begin("invalid\napp", .window, 0));
    try std.testing.expectError(error.InvalidAppId, request.begin("\xff", .window, 0));
    try std.testing.expectError(error.InvalidAppId, request.begin(&(@as([161]u8, @splat('x'))), .window, 0));
    try std.testing.expect(request.view() == null);
}

test "a strict window request cannot turn into a screen" {
    try std.testing.expect(!permits(.window, .screen));
    try std.testing.expect(!permits(.screen, .window));
    try std.testing.expect(permits(.choose, .window));
    try std.testing.expect(permits(.choose, .screen));
    try std.testing.expect(explicitTarget(available_targets) == null);
    try std.testing.expectEqual(Target.area, explicitTarget(@backingInt(Target.area)).?);
    try std.testing.expect(!permits(.window, .area));
}

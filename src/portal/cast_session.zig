//! One monitor ScreenCast session. Transport owns D-Bus handles; the shell owns
//! the prompt; this owner gates acquisition and publication on exact consent.
const std = @import("std");
const Consent = @import("request.zig");
const Target = @import("region.zig").Target;
const Cursor = @import("screencast.zig").CursorMode;

const Ticket = Consent.Ticket;
const View = Consent.View;

/// ScreenCast source-type bit, not the screenshot target enum.
pub const monitor: u32 = 1;

/// The exact mode is not a capability bitmask. Metadata is admitted only
/// when the currently selected display has an actual cursor source.
pub fn cursorMode(value: u32, metadata_available: bool) ?Cursor {
    return switch (value) {
        1 => .hidden,
        2 => .embedded,
        4 => if (metadata_available) .metadata else null,
        else => null,
    };
}

/// An output occurrence and configuration in the compositor that offered it.
pub const Output = struct {
    target: Target,
    incarnation: [32]u8,
};

/// The worker may acquire only this output with this cursor policy.
pub const Grant = struct {
    ticket: Ticket,
    output: Output,
    cursor: Cursor,
};

/// Include the stable PipeWire serial alongside the recyclable node ID.
pub const Stream = struct {
    node: u32,
    serial: u64,
};

const Phase = union(enum) {
    idle,
    created,
    configured: Cursor,
    choosing: Cursor,
    approved: Grant,
    acquiring: Grant,
    streaming: Grant,
    retiring: Ticket,
};

/// Single active session and the one consent ticket that can authorize capture.
pub const Session = struct {
    phase: Phase = .idle,
    consent: Consent.Request = .{},

    /// Reserve the single slot without showing a prompt or opening capture.
    pub fn create(self: *Session) bool {
        if (self.phase != .idle) return false;
        self.phase = .created;
        return true;
    }

    /// Configure only protocol options. Allow one monitor when multiple choices
    /// were offered, reject window-only requests and never restore old consent.
    pub fn configure(self: *Session, source_types: u32, cursor_mode: u32, metadata_available: bool) !void {
        if (self.phase != .created) return error.ScreenCastOrder;
        if (source_types & monitor == 0) return error.ScreenCastMonitorRequired;
        const cursor = cursorMode(cursor_mode, metadata_available) orelse return error.ScreenCastCursorUnsupported;
        self.phase = .{ .configured = cursor };
    }

    /// Start, not SelectSources, creates a fresh consent prompt.
    pub fn begin(self: *Session, app_id: []const u8, now: u64) !Ticket {
        if (self.phase != .configured) return error.ScreenCastOrder;
        const cursor = self.phase.configured;
        const ticket = try self.consent.begin(app_id, .screen, now);
        self.phase = .{ .choosing = cursor };
        return ticket;
    }

    /// Borrow only the outstanding prompt, never an older or approved request.
    pub fn view(self: *const Session) ?*const View {
        return if (self.phase == .choosing) self.consent.view() else null;
    }

    /// Called for the exact output shown by the consent surface.
    pub fn approve(self: *Session, ticket: Ticket, selected: Output, now: u64) bool {
        if (self.phase != .choosing or !self.consent.approve(ticket, now)) return false;
        const cursor = self.phase.choosing;
        self.phase = .{ .approved = .{ .ticket = ticket, .output = selected, .cursor = cursor } };
        return true;
    }

    /// Borrow the exact selection while waiting for the compositor fence.
    pub fn approvedOutput(self: *const Session) ?Output {
        return if (self.phase == .approved) self.phase.approved.output else null;
    }

    /// Start a worker only after the compositor acknowledged prompt removal.
    /// The caller supplies the current output inventory entry, never a fallback.
    pub fn afterPromptGone(self: *Session, ticket: Ticket, current: ?Output, now: u64) ?Grant {
        if (self.phase != .approved) return null;
        const grant = self.phase.approved;
        if (grant.ticket != ticket or !matches(grant, current) or self.consent.expired(now) != null) return null;
        self.phase = .{ .acquiring = grant };
        return grant;
    }

    /// Publish only the node of a still-approved, unchanged, exact producer.
    pub fn publish(self: *Session, ticket: Ticket, current: ?Output, stream: Stream, now: u64) bool {
        if (self.phase != .acquiring or stream.node == 0 or stream.node == std.math.maxInt(u32) or stream.serial == 0) return false;
        const grant = self.phase.acquiring;
        if (grant.ticket != ticket or !matches(grant, current) or !self.consent.complete(ticket, now)) return false;
        self.phase = .{ .streaming = grant };
        return true;
    }

    /// Only a published stream has a Stop control. A pending grant is not live.
    pub fn liveTicket(self: *const Session) ?Ticket {
        return if (self.phase == .streaming) self.phase.streaming.ticket else null;
    }

    /// Match the exact stream the control was painted for.
    pub fn canStop(self: *const Session, ticket: Ticket) bool {
        return self.liveTicket() == ticket;
    }

    /// Revalidate before publishing frames. Pass null on lock or disconnect;
    /// the caller must close, not retarget, a no-longer-current source.
    pub fn stillCurrent(self: *const Session, current: ?Output) bool {
        return switch (self.phase) {
            .approved, .acquiring, .streaming => |grant| matches(grant, current),
            else => false,
        };
    }

    /// Return the live unresolved consent which timed out, if any.
    pub fn expired(self: *const Session, now: u64) ?Ticket {
        return self.consent.expired(now);
    }

    /// A late completion cannot publish after Close. An acquired worker still
    /// owns resources until its exact retirement is acknowledged.
    pub fn close(self: *Session) ?Ticket {
        if (self.consent.view()) |pending| {
            const cancelled = self.consent.cancel(pending.ticket);
            std.debug.assert(cancelled);
        }
        const ticket = switch (self.phase) {
            .acquiring, .streaming => |grant| grant.ticket,
            .retiring => return null,
            else => {
                self.phase = .idle;
                return null;
            },
        };
        self.phase = .{ .retiring = ticket };
        return ticket;
    }

    /// Accept completion only from the producer we just asked to retire.
    pub fn retired(self: *Session, ticket: Ticket) bool {
        if (self.phase != .retiring or self.phase.retiring != ticket) return false;
        self.phase = .idle;
        return true;
    }
};

fn matches(grant: Grant, current: ?Output) bool {
    return std.meta.eql(grant.output, current orelse return false);
}

const output: Output = .{ .target = .{
    .output = 7,
    .occurrence = 4,
    .origin = .{ -1280, 0 },
    .logical = .{ .width = 1280, .height = 720 },
    .pixels = .{ .width = 1920, .height = 1080 },
    .scale = 180,
}, .incarnation = @splat('e') };
const node: Stream = .{ .node = 43, .serial = 95 };

test "misordered requests and window-only or unsupported cursor choices cannot open capture" {
    const t = std.testing;
    var session: Session = .{};
    try t.expectError(error.ScreenCastOrder, session.begin("", 0));
    try t.expect(session.create());
    try t.expect(!session.create());
    try t.expectError(error.ScreenCastMonitorRequired, session.configure(2, 2, false));
    try t.expectError(error.ScreenCastCursorUnsupported, session.configure(monitor, 4, false));
    try session.configure(monitor | 2, 2, false);
    try t.expect(session.view() == null);
    const ticket = try session.begin("org.example.Browser", 1);
    try t.expectEqualStrings("org.example.Browser", session.view().?.appId());
    try t.expect(session.afterPromptGone(ticket, output, 2) == null);
    try t.expect(!session.publish(ticket, output, node, 2));
    try t.expect(session.approve(ticket, output, 3));
    try t.expect(session.view() == null);
    try t.expect(!session.publish(ticket, output, node, 3));
    const grant = session.afterPromptGone(ticket, output, 4).?;
    try t.expectEqual(Cursor.embedded, grant.cursor);
    try t.expect(!session.canStop(ticket));
    try t.expect(!session.publish(ticket, output, .{ .node = node.node, .serial = 0 }, 4));
    try t.expect(session.publish(ticket, output, node, 5));
    try t.expect(session.canStop(ticket));
    try t.expect(!session.canStop(ticket + 1));
    try t.expect(!session.publish(ticket, output, node, 6));
    try t.expect(!session.stillCurrent(null));
    try t.expectEqual(ticket, session.close().?);
    try t.expect(!session.canStop(ticket));
    try t.expect(session.retired(ticket));
}

test "Close invalidates pending selection, late frames and stale retirement" {
    const t = std.testing;
    var session: Session = .{};
    try t.expect(session.create());
    try session.configure(monitor, 1, false);
    const cancelled = try session.begin("", 1);
    try t.expect(session.close() == null);
    try t.expect(session.create());
    try session.configure(monitor, 1, false);
    const active = try session.begin("", 2);
    try t.expect(active != cancelled);
    try t.expect(!session.approve(cancelled, output, 3));
    try t.expect(session.approve(active, output, 3));
    try t.expect(session.afterPromptGone(active, output, 4) != null);
    try t.expectEqual(active, session.close().?);
    try t.expect(!session.publish(active, output, node, 5));
    try t.expect(session.close() == null);
    try t.expect(!session.create());
    try t.expect(!session.retired(cancelled));
    try t.expect(session.retired(active));
    try t.expect(session.create());
}

test "deadline, replacement, compositor restart, and altered scale cannot retarget consent" {
    const t = std.testing;
    var session: Session = .{};
    try t.expect(session.create());
    try session.configure(monitor, 2, false);
    const ticket = try session.begin("", 1);
    try t.expect(session.approve(ticket, output, 2));
    const deadline = 1 + Consent.timeout_ms;
    try t.expectEqual(ticket, session.expired(deadline).?);
    try t.expect(session.afterPromptGone(ticket, output, deadline) == null);
    var replacement = output;
    replacement.target.occurrence += 1;
    try t.expect(session.afterPromptGone(ticket, replacement, 3) == null);
    replacement = output;
    replacement.incarnation = @splat('f');
    try t.expect(!session.stillCurrent(replacement));
    try t.expect(session.afterPromptGone(ticket, output, 4) != null);
    replacement = output;
    replacement.target.scale += 1;
    try t.expect(!session.publish(ticket, replacement, node, 5));
    try t.expect(!session.publish(ticket, output, node, deadline));
    try t.expect(!session.stillCurrent(null));
    try t.expectEqual(ticket, session.close().?);
    try t.expect(session.retired(ticket));
}

test "metadata is one exact available cursor mode, never an implicit default or combination" {
    var session: Session = .{};
    try std.testing.expect(session.create());
    try std.testing.expectError(error.ScreenCastCursorUnsupported, session.configure(monitor, 4, false));
    try std.testing.expectError(error.ScreenCastCursorUnsupported, session.configure(monitor, 5, true));
    try std.testing.expectError(error.ScreenCastCursorUnsupported, session.configure(monitor, 3, true));
    try session.configure(monitor, 4, true);
    const ticket = try session.begin("", 1);
    try std.testing.expect(session.approve(ticket, output, 2));
    const grant = session.afterPromptGone(ticket, output, 3).?;
    try std.testing.expectEqual(Cursor.metadata, grant.cursor);
    try std.testing.expect(session.publish(ticket, output, node, 4));
    try std.testing.expect(session.stillCurrent(output));
    try std.testing.expect(!session.stillCurrent(null)); // Lock/disconnected output.
    try std.testing.expectEqual(ticket, session.close().?);
    try std.testing.expect(!session.publish(ticket, output, node, 5));
    try std.testing.expect(session.retired(ticket));
}

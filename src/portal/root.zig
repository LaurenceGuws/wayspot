//! The optional resident screenshot backend coordinates transport, UI and pixels.
const std = @import("std");
const Bus = @import("bus.zig").Service;
const Screenshot = @import("capture.zig");
const Capture = Screenshot.Capture;
const Ticket = @import("request.zig").Ticket;
const LayerSurface = @import("../layer_surface.zig");
const Name = @import("../surface_name.zig");

/// Own one opt-in portal without adding a daemon or external dependency.
pub const Service = struct {
    bus: Bus,
    surface: Name,
    capture: ?Capture = null,
    prompt: ?Ticket = null,
    bus_ready: bool = true,
    child_ready: bool = false,
    // Screenshots returned to apps survive this process until session cleanup.
    // Bound exported files per service run. Only explicit clicks can consume it.
    exported: u8 = 0,

    /// Bind the Screenshot interface to one authored consent surface.
    pub fn open(surface: Name) !Service {
        return .{ .bus = try Bus.open(.window), .surface = surface };
    }

    /// Cancel the prompt and in-flight still before closing D-Bus.
    pub fn close(self: *Service, io: std.Io, panel: ?*LayerSurface) void {
        if (panel) |layer| layer.closePortalPrompt();
        if (self.capture) |*capture| capture.finish(io, false);
        self.bus.close();
    }

    /// Borrow the capture wait descriptor; absent work polls nothing.
    pub fn childFd(self: *const Service) i32 {
        return if (self.capture) |capture| capture.fd else -1;
    }

    /// Earliest prompt or capture deadline in resident monotonic time.
    pub fn wake(self: *const Service) ?u64 {
        var deadline: ?u64 = if (self.bus.request.view() != null) self.bus.request.deadline else null;
        if (self.capture) |capture| deadline = @min(deadline orelse capture.deadline, capture.deadline);
        return deadline;
    }

    /// Process one nonblocking transport and consent turn.
    pub fn advance(self: *Service, init: std.process.Init, panel: ?*LayerSurface, now: u64) !void {
        if (self.bus_ready) {
            self.bus_ready = try self.bus.advance(now, panel != null and self.exported < 32 and self.capture == null);
        }
        if (self.bus.request.expired(now)) |ticket| {
            if (!try self.bus.deny(ticket, true)) return error.PortalRequestMissing;
        }
        const ticket = if (self.bus.request.view()) |request| request.ticket else null;
        if (self.prompt != null and self.prompt != ticket) {
            self.prompt = null;
            if (panel) |layer| layer.closePortalPrompt();
        }
        if (self.capture) |*capture| {
            if (ticket != capture.ticket or now >= capture.deadline) {
                if (ticket == capture.ticket and !try self.bus.deny(capture.ticket, true)) return error.PortalRequestMissing;
                capture.finish(init.io, false);
                self.capture = null;
                self.child_ready = false;
                return;
            }
            if (!self.child_ready) return;
            self.child_ready = false;
            var retain = false;
            defer {
                capture.finish(init.io, retain);
                self.capture = null;
            }
            if (try capture.reap(init.io)) {
                var text: [Screenshot.uri_capacity:0]u8 = undefined;
                retain = try self.bus.success(capture.ticket, now, try capture.uri(&text));
                if (retain) self.exported += 1;
            } else if (!try self.bus.deny(capture.ticket, true)) return error.PortalRequestMissing;
            return;
        }

        const layer = panel orelse {
            if (ticket) |id| if (!try self.bus.deny(id, true)) return error.PortalRequestMissing;
            return;
        };
        const pending = self.bus.request.view() orelse return;
        if (self.prompt == null) {
            layer.openPortalPrompt(self.surface, pending.*, now) catch {
                if (!try self.bus.deny(pending.ticket, true)) return error.PortalRequestMissing;
                return;
            };
            self.prompt = pending.ticket;
            return;
        }
        if (layer.portal_intent) |intent| {
            layer.portal_intent = null;
            switch (intent) {
                .cancel => |id| {
                    if (!try self.bus.deny(id, false)) return error.PortalRequestMissing;
                },
                .approve => |selection| {
                    if (!self.bus.approve(selection.ticket, now)) return;
                    const peer = layer.endpoint orelse return error.PortalSourceUnavailable;
                    self.capture = Capture.start(init, peer, selection, now) catch |err| blk: {
                        std.log.warn("portal screenshot refused: {t}", .{err});
                        if (!try self.bus.deny(selection.ticket, true)) return error.PortalRequestMissing;
                        break :blk null;
                    };
                },
            }
            self.prompt = null;
            layer.closePortalPrompt();
            return;
        }
        if (layer.portal_prompt == null) {
            self.prompt = null;
            if (!try self.bus.deny(pending.ticket, false)) return error.PortalRequestMissing;
        }
    }
};

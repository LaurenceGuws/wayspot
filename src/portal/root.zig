//! The optional resident screenshot backend coordinates transport, UI and pixels.
const std = @import("std");
const Bus = @import("bus.zig").Service;
const Screenshot = @import("capture.zig");
const Capture = Screenshot.Capture;
const Ticket = @import("request.zig").Ticket;
const LayerSurface = @import("../shell/layers.zig");
const Name = @import("../surface_name.zig");

/// Own one opt-in portal without adding a daemon or external dependency.
pub const Service = struct {
    bus: Bus,
    surface: Name,
    region_surface: ?Name,
    capture: ?Capture = null,
    screen: ?struct { selection: Screenshot.Selection, deadline: u64, barrier: ?u64 = null } = null,
    prompt: ?Ticket = null,
    bus_ready: bool = true,
    child_ready: bool = false,
    // Screenshots returned to apps survive this process until session cleanup.
    // Bound exported files per service run. Only explicit clicks can consume it.
    exports: [32]Screenshot.Export = undefined,
    exported: usize = 0,

    /// Bind the Screenshot interface to one authored consent surface.
    pub fn open(surface: Name, region_surface: ?Name) !Service {
        return .{ .bus = try Bus.open(region_surface != null), .surface = surface, .region_surface = region_surface };
    }

    /// Cancel the prompt and in-flight still before closing D-Bus.
    pub fn close(self: *Service, io: std.Io, panel: ?*LayerSurface) void {
        if (panel) |layer| layer.closePortalPromptFor(.screenshot);
        if (self.capture) |*capture| capture.finish(io, false);
        self.bus.close();
    }

    /// Resolve only a screenshot actually returned by this resident.
    pub fn previewExport(self: *const Service, id: Screenshot.Id) ?Screenshot.Export {
        for (self.exports[0..self.exported]) |exported| {
            if (std.mem.eql(u8, &id, &exported.id)) return exported;
        }
        return null;
    }

    /// Borrow the capture wait descriptor; absent work polls nothing.
    pub fn childFd(self: *const Service) i32 {
        return if (self.capture) |capture| capture.fd else -1;
    }

    /// Earliest prompt or capture deadline in resident monotonic time.
    pub fn wake(self: *const Service) ?u64 {
        var deadline: ?u64 = if (self.bus.request.view() != null) self.bus.request.deadline else null;
        if (self.capture) |capture| if (!capture.retiring) {
            deadline = @min(deadline orelse capture.deadline, capture.deadline);
        };
        if (self.screen) |screen| {
            if (screen.barrier == null) return 0;
            deadline = @min(deadline orelse screen.deadline, screen.deadline);
        }
        return deadline;
    }

    /// Process one nonblocking transport and consent turn.
    pub fn advance(self: *Service, init: std.process.Init, panel: ?*LayerSurface, now: u64) !void {
        const decision_ready = if (panel) |layer| layer.portal_intent != null else false;
        if (self.bus_ready or decision_ready or self.screen != null or self.child_ready) {
            self.bus_ready = try self.bus.advance(now, panel != null and self.exported < 32 and
                self.capture == null and self.screen == null);
        }
        if (self.bus.request.expired(now)) |ticket| {
            if (!try self.bus.deny(ticket, true)) return error.PortalRequestMissing;
        }
        const ticket = if (self.bus.request.view()) |request| request.ticket else null;
        if (self.prompt != null and self.prompt != ticket) {
            self.prompt = null;
            if (panel) |layer| layer.closePortalPromptFor(.screenshot);
        }
        if (self.capture) |*capture| {
            if (!capture.retiring and (ticket != capture.ticket or now >= capture.deadline)) {
                if (ticket == capture.ticket and !try self.bus.deny(capture.ticket, true)) return error.PortalRequestMissing;
                try capture.cancel();
            }
            if (capture.retiring) {
                if (!self.child_ready) return;
                capture.finish(init.io, false);
                self.capture = null;
                self.child_ready = false;
                return;
            }
            // A bounded bus turn may leave a Close waiting behind other messages.
            // Drain it before exporting even if the worker already has pixels.
            if (self.bus_ready or !self.child_ready) return;
            self.child_ready = false;
            var retain = false;
            defer {
                capture.finish(init.io, retain);
                self.capture = null;
            }
            if (try capture.reap(init.io)) |result| {
                var text: [Screenshot.uri_capacity:0]u8 = undefined;
                retain = try self.bus.success(capture.ticket, now, try capture.uri(&text));
                if (retain) {
                    self.exports[self.exported] = result;
                    self.exported += 1;
                }
            } else if (!try self.bus.deny(capture.ticket, true)) return error.PortalRequestMissing;
            return;
        }

        if (self.screen) |*screen| {
            if (ticket != screen.selection.ticket) {
                self.screen = null;
                return;
            }
            if (now >= screen.deadline or panel == null) {
                if (!try self.bus.deny(screen.selection.ticket, true)) return error.PortalRequestMissing;
                self.screen = null;
                return;
            }
            if (self.bus_ready) return;
            const layer = panel.?;
            if (screen.barrier == null) {
                screen.barrier = layer.screenCaptureBarrier() catch |err| {
                    std.log.warn("portal screen barrier refused: {t}", .{err});
                    if (!try self.bus.deny(screen.selection.ticket, true)) return error.PortalRequestMissing;
                    self.screen = null;
                    return;
                };
                return;
            }
            if (!layer.screenCaptureReady(screen.barrier.?)) return;
            const selection = screen.selection;
            self.screen = null;
            if (selection.source == .region and !layer.regionStillCurrent(selection.source.region.target)) {
                if (!try self.bus.deny(selection.ticket, true)) return error.PortalRequestMissing;
                return;
            }
            try self.startCapture(init, layer, selection, now);
            return;
        }

        if (self.bus_ready) return;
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
                .begin_region => |choice| {
                    if (choice.ticket != pending.ticket) return;
                    const name = self.region_surface orelse return error.PortalRequestMissing;
                    layer.openPortalRegion(name, pending.*, choice.output, now) catch |err| {
                        std.log.info("region selector refused: {t}", .{err});
                        if (!try self.bus.deny(choice.ticket, true)) return error.PortalRequestMissing;
                        self.prompt = null;
                        layer.closePortalPrompt();
                    };
                    return;
                },
                .cancel => |id| {
                    if (!try self.bus.deny(id, false)) return error.PortalRequestMissing;
                },
                .approve => |selection| {
                    if (!self.bus.approve(selection.ticket, now)) return;
                    switch (selection.source) {
                        .window => try self.startCapture(init, layer, selection, now),
                        .output, .region => self.screen = .{ .selection = selection, .deadline = now +| 1500 },
                    }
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
    fn startCapture(self: *Service, init: std.process.Init, layer: *LayerSurface, selection: Screenshot.Selection, now: u64) !void {
        const peer = layer.endpoint orelse {
            if (!try self.bus.deny(selection.ticket, true)) return error.PortalRequestMissing;
            return;
        };
        self.capture = Capture.start(init, peer, selection, now) catch |err| blk: {
            std.log.warn("portal screenshot refused: {t}", .{err});
            if (!try self.bus.deny(selection.ticket, true)) return error.PortalRequestMissing;
            break :blk null;
        };
    }
};

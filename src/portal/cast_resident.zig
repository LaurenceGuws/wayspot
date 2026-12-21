//! Resident monitor sharing: one authored consent surface, one compositor
//! capture lifetime, one PipeWire node. Transport and policy remain separate.
const std = @import("std");
const Source = @import("pipewire_source");
const Bus = @import("cast_bus.zig").Service;
const Cast = @import("cast_session.zig");
const Layer = @import("../shell/layers.zig");
const Name = @import("../surface_name.zig");

/// Optional resident owner; neither discovery nor configuration starts capture.
pub const Service = struct {
    bus: Bus,
    name: Name,
    source: Source = undefined,
    source_open: bool = false,
    bus_ready: bool = true,
    prompt: ?u64 = null,
    panel: ?*Layer = null,
    fence: ?struct { ticket: u64, sync: ?u64 = null } = null,
    grant: ?Cast.Grant = null,
    next_frame: u64 = 0,
    startup_deadline: u64 = 0,
    last_pts: ?u64 = null,

    /// Use a distinct implementation route so Screenshot keeps its owner.
    pub fn open(name: Name) !Service {
        return .{ .name = name, .bus = try Bus.openNamed("org.freedesktop.impl.portal.desktop.wayspot.screencast") };
    }

    /// Stop publishing before retiring the route and its captured resources.
    pub fn close(self: *Service, panel: ?*Layer) void {
        self.retire(panel) catch |err| std.log.warn("ScreenCast retirement: {t}", .{err});
        if (panel) |active| active.setScreenCast(null);
        self.bus.close();
    }

    /// Poll the backend bus without waking an unused capability.
    pub fn busPoll(self: *const Service) !std.posix.pollfd {
        return .{ .fd = try self.bus.fd(), .events = std.posix.POLL.IN |
            (if (self.bus.outputPending()) @as(i16, std.posix.POLL.OUT) else 0), .revents = 0 };
    }

    /// A live producer owns the main-loop fd; inactive sessions poll nothing.
    pub fn pipewireFd(self: *const Service) i32 {
        return if (self.source_open) self.source.fd() else -1;
    }

    /// Earliest active deadline, or an immediate ordered pending turn.
    pub fn wake(self: *const Service, now: u64) ?u64 {
        if (self.bus_ready or self.bus.retire != null) return 0;
        if (self.fence != null or (self.grant != null and self.bus.pending != null)) return self.startup_deadline -| now;
        if (self.prompt != null) return self.bus.session.consent.deadline -| now;
        if (self.grant != null and self.next_frame > now) return self.next_frame - now;
        return null;
    }

    /// Run one resident turn. A lost, replaced or locked capture display
    /// cannot produce any more frames. Snowman's protected lock sends stopped
    /// on the capture session before it permits lock content to be presented.
    pub fn advance(self: *Service, init: std.process.Init, panel: ?*Layer, now: u64) !void {
        defer if (panel) |active| active.setScreenCast(self.bus.session.liveTicket());
        if (self.bus.retire != null) try self.retire(panel);
        if (self.bus_ready) self.bus_ready = try self.bus.advance(now);
        if (self.bus.retire != null) try self.retire(panel);
        if (panel) |active| if (active.screencast_stop) |ticket| {
            active.screencast_stop = null;
            if (self.bus.session.canStop(ticket)) return self.abort(panel, 0);
        };
        if (self.bus_ready) return;
        if (self.panel != null and self.panel != panel) return self.abort(panel, 2);
        if (self.bus.session.expired(now) != null) return self.abort(panel, 2);
        if (self.prompt != null and self.bus.session.view() == null) try self.retire(panel);
        const active = panel orelse {
            if (self.bus.pending != null) return self.abort(null, 2);
            return;
        };

        if (self.bus.session.view()) |pending| {
            if (self.prompt == null) {
                var offer = pending.*;
                offer.purpose = .screencast;
                active.openPortalPrompt(self.name, offer, now) catch return self.abort(panel, 2);
                self.panel = active;
                self.prompt = pending.ticket;
                return;
            }
            if (active.portal_intent) |intent| {
                active.portal_intent = null;
                switch (intent) {
                    .cancel => |ticket| if (ticket == pending.ticket) return self.abort(panel, 1),
                    .approve => |selection| {
                        if (selection.ticket != pending.ticket or selection.source != .output) return self.abort(panel, 2);
                        const exact = active.castTarget(selection.source.output) orelse return self.refuse(panel, error.ScreenCastOutputUnavailable);
                        if (!std.mem.eql(u8, &exact.incarnation, &selection.incarnation)) return self.refuse(panel, error.ScreenCastCompositorChanged);
                        if (!self.bus.session.approve(pending.ticket, exact, now)) return self.refuse(panel, error.ScreenCastConsentExpired);
                        self.fence = .{ .ticket = pending.ticket };
                        self.startup_deadline = now +| 4000;
                        self.prompt = null;
                        active.closePortalPromptFor(.screencast);
                    },
                    .begin_region => return self.abort(panel, 2),
                }
            } else {
                const showing = active.portal_prompt orelse return self.abort(panel, 1);
                if (showing.request.purpose != .screencast or showing.request.ticket != pending.ticket)
                    return self.abort(panel, 1);
            }
            return;
        }
        if (self.fence) |*fence| {
            if (now >= self.startup_deadline) return self.abort(panel, 2);
            if (fence.sync == null) {
                fence.sync = try active.screenCaptureBarrier();
                return;
            }
            if (!active.screenCaptureReady(fence.sync.?)) return;
            const selected = self.bus.session.approvedOutput() orelse return self.abort(panel, 2);
            const current = active.castTarget(selected.target.output);
            const grant = self.bus.session.afterPromptGone(fence.ticket, current, now) orelse return self.abort(panel, 2);
            self.fence = null;
            self.grant = grant;
            active.display.beginCapture(@fromBackingInt(grant.output.target.occurrence), grant.cursor == .embedded) catch |err| return self.refuse(panel, err);
        }
        const grant = self.grant orelse return;
        const current = active.castTarget(grant.output.target.output);
        const status = active.display.captureStatus();
        if (!self.bus.session.stillCurrent(current)) return self.refuse(panel, error.ScreenCastOutputChanged);
        if (status == .stopped or status == .idle) return self.refuse(panel, error.ScreenCastSourceStopped);
        if (self.bus.pending != null and now >= self.startup_deadline) return self.refuse(panel, error.ScreenCastStartTimedOut);
        if (active.display.capturedPixels()) |pixels| if (self.last_pts != pixels.presentation_ns) {
            const extent = grant.output.target.pixels;
            if (pixels.transform != .normal or pixels.extent.width != extent.width or pixels.extent.height != extent.height)
                return self.abort(panel, 2);
            if (!self.source_open) {
                self.source.open(init.gpa, "wayspot-monitor-share", .{ .width = extent.width, .height = extent.height }) catch |err| return self.refuse(panel, err);
                self.source_open = true;
            }
            self.source.offerPacked(pixels.bytes, pixels.stride, pixels.presentation_ns, if (pixels.format == .bgr888) .rgb else .bgrx) catch |err| return self.refuse(panel, err);
            self.last_pts = pixels.presentation_ns;
        };
        if (status == .ready and (!self.source_open or now >= self.next_frame)) {
            active.display.requestCapture() catch |err| return self.refuse(panel, err);
            self.next_frame = now +| 33;
        }
        if (self.source_open) {
            self.source.advance(0) catch |err| return self.refuse(panel, err);
            if (self.bus.pending != null) {
                if (self.source.node()) |node| if (self.source.serial()) |serial| {
                    if (!try self.bus.complete(grant.ticket, current.?, .{ .node = node, .serial = serial }, now))
                        return self.abort(panel, 2);
                };
            }
            self.source.tick() catch |err| return self.refuse(panel, err);
        }
    }

    // zig-audit: acknowledge anyerror
    // reason: Each exact claimed capture may fail in Wayland, PipeWire or the reactor.
    fn refuse(self: *Service, panel: ?*Layer, cause: anyerror) !void {
        std.log.info("monitor share retired: {t}", .{cause});
        try self.abort(panel, 2);
    }

    fn abort(self: *Service, panel: ?*Layer, code: u32) !void {
        self.bus.stop(code) catch |err| {
            try self.retire(panel);
            return err;
        };
        try self.retire(panel);
    }

    fn retire(self: *Service, panel: ?*Layer) !void {
        if (self.source_open) self.source.close();
        self.source_open = false;
        if (panel) |current| if (self.panel == current) {
            current.closePortalPromptFor(.screencast);
            if (self.grant != null) try current.display.endCapture();
        };
        self.panel = null;
        self.prompt = null;
        self.fence = null;
        self.grant = null;
        self.last_pts = null;
        self.next_frame = 0;
        if (self.bus.retire) |ticket| {
            if (!self.bus.session.retired(ticket)) return error.InvalidScreenCastRetirement;
            self.bus.retire = null;
        }
    }
};

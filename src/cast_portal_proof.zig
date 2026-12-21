//! Private one-monitor portal witness. Stdin is the deliberate test operator's
//! consent surface, not a production authorization mechanism.
const std = @import("std");
const linux = std.os.linux;
const native = @import("wattle_window");
const pw = @import("pipewire_source");
const cast = @import("portal/cast_session.zig");
const wire = @import("portal/cast_bus.zig");
const Display = native.Window.Display;

const App = struct {
    display: *Display,
    bus: *wire.Service,
    name: []const u8,
    incarnation: [32]u8,
    announced: ?u64 = null,
    grant: ?cast.Grant = null,
    source: pw = undefined,
    source_open: bool = false,
    capture_barrier: ?struct { ticket: u64, sync: u64 } = null,
    next_frame_ns: u64 = 0,
    worker_deadline: u64 = 0,
    last_pts: ?u64 = null,
    done: bool = false,

    fn output(self: *const App) ?cast.Output {
        for (self.display.outputSnapshot()) |slot| {
            const entry = slot orelse continue;
            if (!std.mem.eql(u8, entry.name, self.name)) continue;
            const logical = entry.logical orelse return null;
            const pixels = entry.pixels orelse return null;
            const id = @backingInt(entry.id);
            return .{ .incarnation = self.incarnation, .target = .{
                .output = id,
                .occurrence = id,
                .origin = .{ logical.x, logical.y },
                .logical = .{ .width = logical.width, .height = logical.height },
                .pixels = .{ .width = pixels.width, .height = pixels.height },
                .scale = entry.scale,
            } };
        }
        return null;
    }

    fn retire(self: *App) !void {
        if (self.source_open) self.source.close();
        self.source_open = false;
        if (self.grant != null) try self.display.endCapture();
        self.grant = null;
        self.last_pts = null;
        self.capture_barrier = null;
        if (self.bus.retire) |ticket| {
            if (!self.bus.session.retired(ticket)) return error.InvalidScreenCastRetirement;
            self.bus.retire = null;
        }
    }

    fn gate(self: *App, io: std.Io, now: u64) !void {
        var input: [96]u8 = undefined;
        const n = try std.Io.File.stdin().readStreaming(io, &.{&input});
        if (n == 0) {
            self.done = true;
            return;
        }
        const value = std.mem.trim(u8, input[0..n], " \r\n\t");
        if (std.mem.eql(u8, value, "deny")) {
            if (self.bus.session.view() != null) try self.bus.stop(1);
            return;
        }
        const ticket = std.fmt.parseUnsigned(u64, value, 10) catch return error.InvalidPrivateConsent;
        const selected = self.output() orelse return error.CaptureOutputUnavailable;
        if (!self.bus.session.approve(ticket, selected, now)) return;
        const sync = self.display.syncs + 1;
        try self.display.barrier();
        self.capture_barrier = .{ .ticket = ticket, .sync = sync };
    }

    fn advance(self: *App, init: std.process.Init, ns: u64) !void {
        const now = ns / std.time.ns_per_ms;
        if (self.bus.retire != null) try self.retire();
        if (self.bus.session.expired(now) != null) {
            try self.bus.stop(2);
            return;
        }
        if (self.bus.session.view()) |view| {
            if (self.announced != view.ticket) {
                self.announced = view.ticket;
                var buf: [60]u8 = undefined;
                try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&buf, "CONSENT {d}\n", .{view.ticket}));
            }
        } else {
            self.announced = null;
        }
        if (self.capture_barrier) |barrier| {
            if (self.bus.pending == null) {
                self.capture_barrier = null;
            } else if (self.display.syncs >= barrier.sync) {
                self.capture_barrier = null;
                const grant = self.bus.session.afterPromptGone(barrier.ticket, self.output(), now) orelse {
                    try self.bus.stop(2);
                    return;
                };
                self.grant = grant;
                self.worker_deadline = now + 4000;
                try self.display.beginCapture(@fromBackingInt(grant.output.target.occurrence), grant.cursor == .embedded);
            }
        }
        const grant = self.grant orelse return;
        if (!self.bus.session.stillCurrent(self.output()) or self.display.captureStatus() == .stopped or
            (!self.source_open and now >= self.worker_deadline))
        {
            try self.bus.stop(2);
            try self.retire();
            return;
        }

        if (self.display.capturedPixels()) |frame| if (self.last_pts != frame.presentation_ns) {
            const wanted = grant.output.target.pixels;
            if (frame.transform != .normal or frame.extent.width != wanted.width or frame.extent.height != wanted.height)
                return error.CaptureExtentChanged;
            if (!self.source_open) {
                try self.source.open(init.gpa, "wayspot-private-screen-cast", .{ .width = frame.extent.width, .height = frame.extent.height });
                self.source_open = true;
            }
            try self.source.offer(frame.bytes, frame.stride, frame.presentation_ns);
            self.last_pts = frame.presentation_ns;
        };
        if (self.display.captureStatus() == .ready and (!self.source_open or ns >= self.next_frame_ns)) {
            try self.display.requestCapture();
            self.next_frame_ns = ns + std.time.ns_per_s / 30;
        }
        if (self.source_open) {
            try self.source.advance(0);
            if (self.bus.pending != null) {
                if (self.source.node()) |node| if (self.source.serial()) |serial| {
                    if (!try self.bus.complete(grant.ticket, grant.output, .{ .node = node, .serial = serial }, now)) return error.CapturePublicationRefused;
                };
            }
            try self.source.tick();
        }
    }

    fn poll(self: *App, io: std.Io) !bool {
        switch (try self.display.flushSome()) {
            .idle, .blocked, .interrupted, .transferred => {},
        }
        var interest = try self.display.interest();
        var borrowed = true;
        defer if (borrowed) self.display.cancel(interest) catch |err| std.log.err("private portal poll lease: {t}", .{err});
        var fds = [_]linux.pollfd{
            interest.poll,
            .{ .fd = try self.bus.fd(), .events = linux.POLL.IN | (if (self.bus.outputPending()) @as(i16, linux.POLL.OUT) else 0), .revents = 0 },
            .{ .fd = std.Io.File.stdin().handle, .events = linux.POLL.IN, .revents = 0 },
        };
        const ns = try native.wait.nowNs();
        const duration: u64 = if (self.grant != null) 10 else 100;
        if (try native.wait.until(&fds, ns + duration * std.time.ns_per_ms) != .ready) return false;
        if (fds[0].revents != 0) {
            interest.poll.revents = fds[0].revents;
            borrowed = false;
            try self.display.advance(interest);
        } else {
            borrowed = false;
            try self.display.cancel(interest);
        }
        if (fds[1].revents != 0) {
            const more = try self.bus.advance((try native.wait.nowNs()) / std.time.ns_per_ms);
            if (more) return true;
        }
        // Drain Close before accepting an approval delivered in the same turn.
        if (fds[2].revents != 0) try self.gate(io, (try native.wait.nowNs()) / std.time.ns_per_ms);
        return false;
    }
};

/// Run only inside the disposable test runtime and its private session bus.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3 or args[2].len != 32) return error.ExpectedOutputAndIncarnation;
    const runtime = init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.PrivateRuntimeRequired;
    var address: [512]u8 = undefined;
    if (!std.mem.startsWith(u8, std.fs.path.basename(std.fs.path.dirname(runtime) orelse ""), "wayspot-cast-portal-proof.") or
        !std.mem.eql(u8, init.environ_map.get("PIPEWIRE_RUNTIME_DIR") orelse "", runtime) or
        !std.mem.eql(u8, init.environ_map.get("WAYLAND_DISPLAY") orelse "", "wayland-0") or
        !std.mem.eql(u8, init.environ_map.get("DBUS_SESSION_BUS_ADDRESS") orelse "", try std.fmt.bufPrint(&address, "unix:path={s}/bus", .{runtime})) or
        init.environ_map.get("WAYLAND_SOCKET") != null or init.environ_map.get("PIPEWIRE_REMOTE") != null)
        return error.PrivateRuntimeRequired;
    var domain = native.Domain.init(1);
    defer domain.deinit() catch |err| std.log.err("private portal domain: {t}", .{err});
    const display = try Display.open(init.gpa, &domain, init.environ_map, .{
        .surfaces = 1,
        .buffers_per_surface = 1,
        .max_side = 4096,
        .max_buffer_bytes = 40 * 1024 * 1024,
        .mapped_bytes = 40 * 1024 * 1024,
        .output_capture = true,
    });
    defer display.destroy() catch |err| std.log.err("private portal display: {t}", .{err});
    var bus = try wire.Service.open();
    defer bus.close();
    var app: App = .{ .display = display, .bus = &bus, .name = args[1], .incarnation = args[2][0..32].* };
    defer app.retire() catch |err| std.log.err("private portal retirement: {t}", .{err});
    while (!app.done) {
        // Close handled in poll() must withdraw the node before D-Bus can
        // flush that Close reply on the next turn.
        if (bus.retire != null) try app.retire();
        const ns = try native.wait.nowNs();
        const more = try bus.advance(ns / std.time.ns_per_ms);
        if (bus.retire != null) try app.retire();
        if (more) continue;
        app.advance(init, ns) catch |err| {
            std.log.warn("private ScreenCast failed closed: {t}", .{err});
            try bus.stop(2);
            try app.retire();
        };
        if (try app.poll(init.io)) continue;
    }
}

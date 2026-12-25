//! One approved Wayland capture and its one PipeWire producer. The resident
//! and its independent private portal witness share these exact pacing and
//! copy rules; neither may publish before its caller grants the output.
const std = @import("std");
const Window = @import("wattle_panel_window").Window;
const Source = @import("pipewire_source");
const Cast = @import("cast_session.zig");
const Cursor = @import("screencast.zig").CursorMode;

/// Own the actual capture and producer epoch; consent stays with Cast.Session.
pub const Capture = struct {
    source: Source = undefined,
    opened: bool = false,
    started: bool = false,
    next_frame: u64 = 0,
    last_pts: ?u64 = null,
    last_cursor_request: ?u64 = null,

    /// Begin only the already selected exact output and mode.
    pub fn begin(self: *Capture, display: *Window.Display, grant: Cast.Grant) !void {
        if (self.started) return error.ScreenCastOrder;
        const output: Window.OutputId = @fromBackingInt(grant.output.target.occurrence);
        if (grant.cursor == .metadata) {
            if (!display.cursorCaptureAvailable()) return error.ScreenCastCursorUnavailable;
            try display.beginCaptureWithCursor(output);
        } else try display.beginCapture(output, grant.cursor == .embedded);
        self.started = true;
    }

    /// Advance the same paced driver on screen or independent cursor changes.
    /// Cursor-only samples reuse the last clean screen pixels. An unavailable
    /// cursor or changed output never silently becomes an embedded stream.
    pub fn advance(self: *Capture, allocator: std.mem.Allocator, display: *Window.Display, grant: Cast.Grant, now: u64, name: [:0]const u8) !void {
        if (!self.started) return error.ScreenCastOrder;
        const status = display.captureStatus();
        if (status == .idle or status == .stopped) return error.ScreenCastSourceStopped;
        const metadata = grant.cursor == .metadata;
        if (metadata and (!display.cursorCaptureAvailable() or display.cursorCaptureStatus() == .stopped or display.cursorCaptureStatus() == .idle))
            return error.ScreenCastCursorUnavailable;

        if (display.capturedPixels()) |pixels| if (self.last_pts != pixels.presentation_ns) {
            const extent = grant.output.target.pixels;
            if (pixels.transform != .normal or pixels.extent.width != extent.width or pixels.extent.height != extent.height)
                return error.ScreenCastExtentChanged;
            if (!self.opened) {
                try self.source.openMode(allocator, name, .{ .width = extent.width, .height = extent.height }, metadata);
                self.opened = true;
            }
            try self.source.offerPacked(pixels.bytes, pixels.stride, pixels.presentation_ns, if (pixels.format == .bgr888) .rgb else .bgrx);
            self.last_pts = pixels.presentation_ns;
        };
        var cursor_sequence: u64 = 0;
        if (metadata) if (display.capturedCursor()) |snapshot| {
            cursor_sequence = snapshot.sequence;
            if (self.opened) {
                var update: Source.CursorUpdate = .{ .sequence = snapshot.sequence, .position = snapshot.position, .hotspot = snapshot.hotspot };
                if (snapshot.visible) {
                    const pixels = snapshot.pixels orelse return error.ScreenCastCursorUnavailable;
                    if (pixels.format != .argb8888 or pixels.transform != .normal) return error.ScreenCastCursorFormat;
                    update.bitmap = .{ .extent = .{ .width = pixels.extent.width, .height = pixels.extent.height }, .bytes = pixels.bytes, .stride = pixels.stride };
                } else if (snapshot.pixels != null) return error.ScreenCastCursorFormat;
                try self.source.offerCursor(update);
            }
        };

        if (self.opened) try self.source.advance(0);
        if (now < self.next_frame) return;
        var paced = false;
        if (status == .ready) {
            try display.requestCapture();
            paced = true;
        }
        if (metadata and display.cursorCaptureStatus() == .ready and self.last_cursor_request != cursor_sequence) {
            // The actual cursor owner refuses or ignores a request outside
            // its output. One attempt per observed sequence prevents an
            // invisible pointer from waking a static share repeatedly.
            try display.requestCursorCapture();
            self.last_cursor_request = cursor_sequence;
            paced = true;
        }
        if (self.opened and self.source.pending() and self.source.streaming()) {
            try self.source.tick();
            paced = true;
        }
        if (paced) self.next_frame = now +| 33;
    }

    /// Withdraw the exported node first, then both Wayland capture sessions.
    pub fn close(self: *Capture, display: ?*Window.Display) !void {
        if (self.opened) self.source.close();
        self.opened = false;
        defer self.* = .{};
        if (self.started) if (display) |d| try d.endCapture();
    }
};

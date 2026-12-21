//! Output-local region consent: no pixel acquisition or display ownership.
const std = @import("std");
const render = @import("wattle_render");

/// An exact output occurrence held through selection and checked again before capture.
pub const Target = struct {
    output: u64,
    occurrence: u64,
    origin: [2]i32,
    logical: render.Extent,
    pixels: render.Extent,
    scale: u32,
};

/// The contained, native-pixel rectangle to encode from the selected output.
pub const Crop = struct { target: Target, pixels: render.Rect };

const Point = struct { x: u32, y: u32 };

/// A bounded drag can only select pixels inside one configured output.
pub const Drag = struct {
    target: Target,
    start: ?Point = null,
    end: ?Point = null,
    held: bool = false,

    /// Replace the previous selection on a real left press.
    pub fn begin(self: *Drag, x: f64, y: f64) void {
        self.start = self.point(x, y);
        self.end = self.start;
        self.held = true;
    }

    /// Update the exact selected logical point, clipped to the same monitor.
    pub fn move(self: *Drag, x: f64, y: f64) bool {
        if (!self.held) return false;
        const next = self.point(x, y);
        if (std.meta.eql(self.end, @as(?Point, next))) return false;
        self.end = next;
        return true;
    }

    /// No consent before the left press is released.
    pub fn release(self: *Drag, x: f64, y: f64) void {
        if (!self.held) return;
        self.end = self.point(x, y);
        self.held = false;
    }

    /// Discard an incomplete drag if the surface loses its pointer.
    pub fn abandon(self: *Drag) bool {
        if (!self.held) return false;
        self.held = false;
        self.start = null;
        self.end = null;
        return true;
    }

    /// Borrow the logical rect for Lua's visual selector.
    pub fn box(self: *const Drag) ?render.Rect {
        const a = self.start orelse return null;
        const b = self.end orelse return null;
        const w = @max(a.x, b.x) - @min(a.x, b.x);
        const h = @max(a.y, b.y) - @min(a.y, b.y);
        if (w == 0 or h == 0) return null;
        return .{ .x = @intCast(@min(a.x, b.x)), .y = @intCast(@min(a.y, b.y)), .width = w, .height = h };
    }

    /// Snap inward to full pixels. Never add a boundary pixel outside consent.
    pub fn crop(self: *const Drag) ?Crop {
        if (self.held) return null;
        const rect = self.box() orelse return null;
        const l: u32 = @intCast(rect.x);
        const t: u32 = @intCast(rect.y);
        const width = self.target.logical.width;
        const height = self.target.logical.height;
        const px = self.target.pixels;
        const x0 = inwardStart(l, width, px.width);
        const y0 = inwardStart(t, height, px.height);
        const x1: u32 = @intCast(@as(u64, l + rect.width) * px.width / width);
        const y1: u32 = @intCast(@as(u64, t + rect.height) * px.height / height);
        if (x1 <= x0 or y1 <= y0) return null;
        return .{ .target = self.target, .pixels = .{ .x = @intCast(x0), .y = @intCast(y0), .width = x1 - x0, .height = y1 - y0 } };
    }

    fn point(self: *const Drag, x: f64, y: f64) Point {
        return .{
            .x = @intFromFloat(@max(0, @min(@as(f64, @floatFromInt(self.target.logical.width)), x))),
            .y = @intFromFloat(@max(0, @min(@as(f64, @floatFromInt(self.target.logical.height)), y))),
        };
    }
};

fn inwardStart(offset: u32, logical: u32, physical: u32) u32 {
    return @intCast((@as(u64, offset) * physical + logical - 1) / logical);
}

test "fractional drag snaps inward and preserves one output identity" {
    const t = std.testing;
    var drag: Drag = .{ .target = .{
        .output = 8,
        .occurrence = 9,
        .origin = .{ -1280, 0 },
        .logical = .{ .width = 1280, .height = 720 },
        .pixels = .{ .width = 1920, .height = 1080 },
        .scale = 240,
    } };
    drag.begin(211, 201);
    try t.expect(drag.move(101, 101));
    try t.expect(drag.crop() == null);
    drag.release(101, 101);
    const crop = drag.crop().?;
    try t.expectEqual(@as(u64, 8), crop.target.output);
    try t.expectEqual(render.Rect{ .x = 152, .y = 152, .width = 164, .height = 149 }, crop.pixels);
    drag.begin(4, 6);
    drag.release(5000, -20);
    try t.expectEqual(render.Rect{ .x = 6, .y = 0, .width = 1914, .height = 9 }, drag.crop().?.pixels);
    drag.begin(7, 12);
    try t.expect(drag.abandon() and drag.crop() == null);
}

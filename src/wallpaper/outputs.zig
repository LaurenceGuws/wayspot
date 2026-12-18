//! Physical output size and layer-configured logical size. No desktop position or focus.
const std = @import("std");
const wallpaper = @import("root.zig");

// Pixel or logical extent; the enclosing field supplies its units.
const Size = struct {
    width: u32,
    height: u32,

    fn eql(a: Size, b: Size) bool {
        return a.width == b.width and a.height == b.height;
    }
};

/// One admitted wallpaper buffer extent and its layer-configured destination.
pub const Geometry = struct {
    pixels: Size,
    logical: Size,

    fn eql(a: Geometry, b: Geometry) bool {
        return a.pixels.eql(b.pixels) and a.logical.eql(b.logical);
    }
};

/// Admitted output and layer sizes, plus the last published geometry.
pub const Facts = struct {
    pixels: ?Size = null,
    logical: ?Size = null,
    published: ?Geometry = null,

    /// Keep the last valid size when the compositor reports a mode this
    /// product cannot allocate. Return true only for a changed extent.
    pub fn updatePixels(self: *Facts, size: Size) !bool {
        const count = try wallpaper.surfacePixelCount(size.width, size.height);
        if (count > wallpaper.monitor_pixel_capacity) return error.MonitorPixelsTooMany;
        if (self.pixels) |old| if (old.eql(size)) return false;
        self.pixels = size;
        return true;
    }

    /// Returns a target only when committed pixels and an admitted logical
    /// layer extent are available. The layer callback validates logical size.
    pub fn geometry(self: Facts) ?Geometry {
        return .{ .pixels = self.pixels orelse return null, .logical = self.logical orelse return null };
    }

    /// True only when a complete target differs from the published geometry
    /// or no buffer has been published. Rotation is a separate caller policy.
    pub fn needsBuffer(self: Facts) bool {
        const target = self.geometry() orelse return false;
        return if (self.published) |old| !old.eql(target) else true;
    }
};

test "logical reconfigure changes only the affected output; no surface geometry means no buffer" {
    var a: Facts = .{ .pixels = .{ .width = 1920, .height = 1080 }, .logical = .{ .width = 1280, .height = 720 } };
    a.published = a.geometry();
    var b = a;
    b.logical = .{ .width = 1920, .height = 1080 };
    try std.testing.expect(!a.needsBuffer());
    try std.testing.expect(b.needsBuffer());
    b.logical = null;
    try std.testing.expect(!b.needsBuffer());
}

test "admit exact product budget and preserve old pixels on invalid modes" {
    const maximum: Size = .{ .width = 7680, .height = 4320 };
    var facts: Facts = .{ .logical = .{ .width = 3840, .height = 2160 } };
    try std.testing.expect(facts.geometry() == null);
    try std.testing.expect(try facts.updatePixels(maximum));
    facts.published = facts.geometry();
    try std.testing.expect(!try facts.updatePixels(maximum));
    try std.testing.expectError(error.MonitorPixelsTooMany, facts.updatePixels(.{ .width = maximum.width + 1, .height = maximum.height }));
    try std.testing.expectError(error.ImageDimensionsTooLarge, facts.updatePixels(.{ .width = std.math.maxInt(u32), .height = 1 }));
    try std.testing.expectError(error.ImageDimensionsZero, facts.updatePixels(.{ .width = 0, .height = 1080 }));
    try std.testing.expectEqual(maximum, facts.pixels.?);
    try std.testing.expect(!facts.needsBuffer());
    try std.testing.expect(try facts.updatePixels(.{ .width = 4320, .height = 7680 }));
    try std.testing.expect(facts.needsBuffer());
}

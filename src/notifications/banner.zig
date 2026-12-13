//! Native layer surface and painting for the current notification.

const std = @import("std");
const builtin = @import("builtin");
const render = @import("wattle_render");
const native_ui = @import("wattle_ui");
const UiOwner = @import("../ui/owner.zig");
const shm = @import("../ui/native_surface.zig");

const history = @import("history.zig");
const Key = history.Key;
const Presentation = history.Presentation;

const banner_width = 420;
const banner_height = 120;
const banner_font_size = 16;

/// Retains the surface and the identity of its last presented frame.
pub const Banner = struct {
    native_display: ?*shm.Display = null,
    native_surface: ?*shm.Surface = null,
    presented: ?Key = null,

    const PaintContext = struct {
        allocator: std.mem.Allocator,
        item: *const Presentation,
    };

    /// Acquire a native display and create the layer surface.
    pub fn init(banner: *Banner, ui_owner: *UiOwner, allocator: std.mem.Allocator, io: std.Io) !void {
        std.debug.assert(banner.native_display == null and banner.native_surface == null);
        errdefer banner.deinit(ui_owner);
        banner.native_display = try ui_owner.acquireNative(allocator, io);
        banner.native_surface = try shm.Surface.create(
            banner.native_display.?,
            .notification,
            .{ .width = banner_width, .height = banner_height },
            null,
        );
    }

    /// Retire the surface before releasing its display lease.
    pub fn deinit(banner: *Banner, ui_owner: *UiOwner) void {
        if (banner.native_surface) |surface| {
            surface.destroy() catch |err| std.log.warn("native notification retirement failed: {s}", .{@errorName(err)});
            std.log.info("native notification retired", .{});
        }
        if (banner.native_display != null) ui_owner.releaseNative();
        banner.* = .{};
    }

    /// Whether a surface has been allocated.
    pub fn exists(banner: *const Banner) bool {
        return banner.native_surface != null;
    }

    /// Whether a frame has been presented on a live surface.
    pub fn visibleNow(banner: *const Banner) bool {
        return banner.presented != null and banner.native_surface != null and !banner.closed();
    }

    /// Whether the compositor has retired the layer.
    pub fn closed(banner: *const Banner) bool {
        return if (banner.native_surface) |surface| surface.closed or surface.display.failed else false;
    }

    /// Invalidate layout and try to draw the newest presentation.
    pub fn draw(banner: *Banner, allocator: std.mem.Allocator, item: *const Presentation) !void {
        banner.native_surface.?.invalidate();
        try banner.drawNative(allocator, item);
    }

    /// Consume input for this layer. A click can dismiss only the submitted generation.
    pub fn turn(banner: *Banner, allocator: std.mem.Allocator, item: *const Presentation) !bool {
        const surface = banner.native_surface orelse return false;
        if (banner.closed()) return error.NativeBannerClosed;
        const input = &surface.display.input;
        while (input.popFor(surface.surface.?.id)) |event| {
            switch (event.value) {
                .button => |button| {
                    if (button.code != 272 or !button.pressed) continue;
                    const presented = banner.presented orelse continue;
                    if (presented.id == item.id and presented.generation == item.generation) return true;
                },
                else => {},
            }
        }
        try banner.drawNative(allocator, item);
        return false;
    }

    fn drawNative(banner: *Banner, allocator: std.mem.Allocator, item: *const Presentation) !void {
        const surface = banner.native_surface orelse return;
        const result = try surface.draw(
            PaintContext{ .allocator = allocator, .item = item },
            paintNative,
        );
        if (result == .closed) return error.NativeBannerClosed;
        if (result == .presented) {
            if (banner.presented == null) std.log.info("native notification first attach", .{});
            banner.presented = .{ .id = item.id, .generation = item.generation };
        }
    }

    fn paintNative(context: PaintContext, frame: shm.Frame) !void {
        // The frame is a synchronous writable SHM borrow. A fresh painter
        // retains glyphs only during this infrequent paint; no font or
        // texture state remains resident while the banner waits.
        const target = try render.Target.init(frame.pixels, .{
            .width_px = frame.extent.width,
            .height_px = frame.extent.height,
            .stride_bytes = frame.stride,
            .max_bytes = frame.pixels.len,
        });
        const viewport = try render.Viewport.fit(target, .{ .width = banner_width, .height = banner_height });
        const scale = @min(@as(f32, @floatFromInt(frame.extent.width)) / banner_width, @as(f32, @floatFromInt(frame.extent.height)) / banner_height);
        const renderer = try render.Renderer.init(context.allocator, .{ .limits = .{
            .max_textures = native_ui.glyph_cache_capacity,
            .max_texture_bytes = 16 * 1024 * 1024,
            .max_total_texture_bytes = 16 * 1024 * 1024,
        } });
        defer renderer.deinit();
        const painter = try native_ui.Painter.init(context.allocator, renderer, .{ .font_size = banner_font_size, .scale = scale });
        defer painter.deinit();
        const drawing = try renderer.begin(target, viewport);
        errdefer drawing.abort() catch |err| std.log.err("notification frame retirement failed: {t}", .{err});
        try drawing.clear(.{ .red = 18, .green = 18, .blue = 24 });
        try drawContents(try drawing.canvas(), painter, context.item);
        try drawing.end();
    }

    fn drawContents(root: render.Canvas, painter: *native_ui.Painter, item: *const Presentation) !void {
        const content = try root.child(.{ .x = 16, .y = 12, .width = banner_width - 32, .height = 90 });
        const summary = try content.child(.{ .x = 0, .y = 0, .width = 388, .height = 24 });
        try painter.draw(summary, item.summary, .{ .red = 235, .green = 235, .blue = 240 }, 0, 2);
        const body = try content.child(.{ .x = 0, .y = 30, .width = 388, .height = 60 });
        try painter.drawWrapped(body, item.body, .{ .red = 190, .green = 192, .blue = 202 }, 0, 2, 388, 60);
    }
};

test "borrowed banner canvas preserves absolute native drawing at mixed densities" {
    // Independent absolute region expression. The shared font engine and
    // blend semantics have their own Wattle proofs; this tests product
    // geometry, parent-local coordinates and lease/stride behavior.
    const Reference = struct {
        fn paint(frame: shm.Frame, item: *const Presentation) !void {
            const target = try render.Target.init(frame.pixels, .{
                .width_px = frame.extent.width,
                .height_px = frame.extent.height,
                .stride_bytes = frame.stride,
                .max_bytes = frame.pixels.len,
            });
            const scale = @min(@as(f32, @floatFromInt(frame.extent.width)) / banner_width, @as(f32, @floatFromInt(frame.extent.height)) / banner_height);
            // Compute the independent letterbox edges as integer geometry.
            const width = @min(frame.extent.width, frame.extent.height * banner_width / banner_height);
            const height = @min(frame.extent.height, frame.extent.width * banner_height / banner_width);
            const viewport: render.Viewport = .{
                .logical = .{ .width = banner_width, .height = banner_height },
                .physical = .{ .x = @intCast((frame.extent.width - width) / 2), .y = @intCast((frame.extent.height - height) / 2), .width = width, .height = height },
            };
            const renderer = try render.Renderer.init(std.testing.allocator, .{ .limits = .{
                .max_textures = native_ui.glyph_cache_capacity,
                .max_texture_bytes = 16 * 1024 * 1024,
                .max_total_texture_bytes = 16 * 1024 * 1024,
            } });
            defer renderer.deinit();
            const painter = try native_ui.Painter.init(std.testing.allocator, renderer, .{ .font_size = banner_font_size, .scale = scale });
            defer painter.deinit();
            const drawing = try renderer.begin(target, viewport);
            errdefer drawing.abort() catch |err| std.log.err("reference frame retirement failed: {t}", .{err});
            try drawing.clear(.{ .red = 18, .green = 18, .blue = 24 });
            const root = try drawing.canvas();
            const summary = try root.child(.{ .x = 16, .y = 12, .width = 388, .height = 24 });
            try painter.draw(summary, item.summary, .{ .red = 235, .green = 235, .blue = 240 }, 0, 2);
            const body = try root.child(.{ .x = 16, .y = 42, .width = 388, .height = 60 });
            try painter.drawWrapped(body, item.body, .{ .red = 190, .green = 192, .blue = 202 }, 0, 2, 388, 60);
            try drawing.end();
        }
    };
    var summary = ("Wide notification λ " ++ "WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW").*;
    var body = ("First line with several words and café λ; wrap across the region.\r\n" ++ "界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界界" ++ " last row\nclipped content").*;
    const item: Presentation = .{ .id = 1, .generation = 1, .storage = &.{}, .summary = &summary, .body = &body, .timeout_ms = 1000 };
    const logical: shm.Extent = .{ .width = banner_width, .height = banner_height };
    const scales = [_]u32{ 120, 150, 180, 192, 210, 240, 960 };
    for (scales, 0..) |scale, index| {
        const scaled = try logical.scaled(scale);
        const extent: shm.Extent = .{ .width = scaled.width, .height = scaled.height + @as(u32, if (index == 3) 11 else 0) };
        const stride = extent.width * 4 + 3;
        const expected = try std.testing.allocator.alloc(u8, stride * extent.height);
        defer std.testing.allocator.free(expected);
        const actual = try std.testing.allocator.alloc(u8, expected.len);
        defer std.testing.allocator.free(actual);
        @memset(expected, 0x5a);
        @memset(actual, 0x5a);
        var frame: shm.Frame = .{ .logical_extent = logical, .scale_120 = scale, .extent = extent, .stride = stride, .pixels = expected };
        try Reference.paint(frame, &item);
        frame.pixels = actual;
        try Banner.paintNative(.{ .allocator = std.testing.allocator, .item = &item }, frame);
        try std.testing.expectEqualSlices(u8, expected, actual);
        var changed: usize = 0;
        for (0..extent.height) |y| {
            for (0..extent.width) |x| {
                const word = std.mem.readInt(u32, actual[y * stride + x * 4 ..][0..4], builtin.cpu.arch.endian());
                if (word != 0x00121218) changed += 1;
                try std.testing.expect(word >> 24 == 0);
            }
            try std.testing.expectEqualSlices(u8, &.{ 0x5a, 0x5a, 0x5a }, actual[y * stride + extent.width * 4 ..][0..3]);
        }
        try std.testing.expect(changed > 0);
    }
}

test "banner paint allocation failures retire the incomplete frame and glyph owner" {
    const Proof = struct {
        fn paint(allocator: std.mem.Allocator) !void {
            var summary = "Alpha λ".*;
            var body = "A wrapped body".*;
            const item: Presentation = .{ .id = 1, .generation = 1, .storage = &.{}, .summary = &summary, .body = &body, .timeout_ms = 1000 };
            var pixels: [banner_width * banner_height * 4]u8 = undefined;
            try Banner.paintNative(.{ .allocator = allocator, .item = &item }, .{
                .logical_extent = .{ .width = banner_width, .height = banner_height },
                .scale_120 = 120,
                .extent = .{ .width = banner_width, .height = banner_height },
                .stride = banner_width * 4,
                .pixels = &pixels,
            });
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Proof.paint, .{});
}

// The logical lifetime does not depend on surface configuration or a draw.

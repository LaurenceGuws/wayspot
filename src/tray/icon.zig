//! Shared bounded tray icon preparation for picker and programmable panels.
const std = @import("std");
const render = @import("wattle_render");
const codec = @import("wattle_image");
const image = @import("../picker/image.zig");
const icon_path = @import("../picker/icon.zig");
const tray = @import("host.zig");

/// Caller-owned rendering, filesystem and physical extent; no texture cache here.
pub const Context = struct {
    allocator: std.mem.Allocator,
    renderer: *render.Renderer,
    io: std.Io,
    home: []const u8,
    side: u32,
    /// Resize bounded straight-alpha pixels into a physical icon texture.
    pub fn prepareIcon(self: Context, source: render.PixelView) !render.Texture {
        // Bound retained resources by the actual physical icon size, not
        // by the decoded PNG dimensions. No hidden global image cache.
        const side = self.side;
        if (side == 0 or side > 256) return error.IconScaleTooLarge;
        const bytes = try self.allocator.alloc(u8, @as(usize, side) * side * 4);
        defer self.allocator.free(bytes);
        const extent: render.Extent = .{ .width = side, .height = side };
        try render.resizeRgba(source, bytes, extent, side * 4, bytes.len);
        return self.renderer.createTexture(try render.PixelView.init(bytes, .{ .extent = extent, .stride_bytes = side * 4, .max_bytes = bytes.len, .format = .rgba8 }));
    }

    /// Decode and resize a bounded regular PNG icon.
    pub fn preparePng(self: Context, bytes: []const u8) !render.Texture {
        var decoded = try codec.decode(self.allocator, .png, bytes, .{
            .max_encoded_bytes = image.encoded_capacity,
            .max_side = image.side_capacity,
            .max_pixels = image.side_capacity * image.side_capacity,
            .max_output_bytes = image.side_capacity * image.side_capacity * 4,
            .max_allocated_bytes = 32 * 1024 * 1024,
            .max_chunks = 4096,
        });
        defer decoded.deinit();
        return self.prepareIcon(try render.PixelView.init(decoded.pixels, .{
            .extent = .{ .width = decoded.width, .height = decoded.height },
            .stride_bytes = decoded.width * 4,
            .max_bytes = decoded.pixels.len,
            .format = .rgba8,
        }));
    }

    /// Resolve a StatusNotifier pixmap or named icon using the existing icon search.
    pub fn makeTrayTexture(self: Context, entry: *const tray.Entry) !?render.Texture {
        if (entry.pixels) |raw| {
            // The host owns native numeric ARGB words, not RGBA byte
            // order. Preserve straight alpha without mutating its snapshot.
            if (entry.width == 0 or entry.height == 0 or entry.width > 128 or entry.height > 128 or raw.len != @as(usize, entry.width) * entry.height) return error.InvalidTrayPixels;
            const rgba = try self.allocator.alloc(u8, raw.len * 4);
            defer self.allocator.free(rgba);
            for (raw, 0..) |word, index| {
                rgba[index * 4 ..][0..4].* = .{ @truncate(word >> 16), @truncate(word >> 8), @truncate(word), @truncate(word >> 24) };
            }
            return try self.prepareIcon(try render.PixelView.init(rgba, .{
                .extent = .{ .width = entry.width, .height = entry.height },
                .stride_bytes = @as(usize, entry.width) * 4,
                .max_bytes = rgba.len,
                .format = .rgba8,
            }));
        }
        // A named icon is an external XDG fact, resolved fresh as before.
        if (entry.iconText().len == 0) return null;
        var candidates: icon_path.Paths = .{ .home = self.home, .icon = entry.iconText() };
        while (try candidates.next()) |filename| {
            const bytes = image.readRegular(self.io, self.allocator, filename, 128 * 1024 - 1) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            defer self.allocator.free(bytes);
            if (image.inspect(bytes) != null) continue;
            const texture = self.preparePng(bytes) catch |err| switch (err) {
                error.InvalidImage, error.UnsupportedFormat, error.LimitExceeded => continue,
                else => return err,
            };
            return texture;
        }
        return null;
    }
};

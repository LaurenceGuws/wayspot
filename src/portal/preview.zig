//! Decode one exact exported screenshot away from the resident's display loop.
const std = @import("std");
const linux = std.os.linux;
const image = @import("wattle_image");
const render = @import("wattle_render");
const Capture = @import("capture.zig");
const allocator = std.heap.page_allocator;
const max_bytes = 64 * 1024 * 1024;
const preview_side = 1600;
const limits: image.Limits = .{
    .max_encoded_bytes = max_bytes,
    .max_side = 8192,
    .max_pixels = 34_000_000,
    .max_output_bytes = 136_000_000,
    .max_allocated_bytes = 256 * 1024 * 1024,
    .max_chunks = 4096,
};

/// One bounded display copy of a completed PNG. The exported PNG remains untouched.
pub const Raster = struct {
    original: render.Extent,
    size: render.Extent,
    pixels: []u8,

    /// Clear the preview pixels when their only window retires or replaces them.
    pub fn deinit(self: Raster) void {
        std.crypto.secureZero(u8, self.pixels);
        allocator.free(self.pixels);
    }
};

/// One lazily allocated worker and one polled completion, never a queue.
pub const Job = struct {
    fd: i32 = -1,
    worker: ?std.Thread = null,
    result: ?DecodeError!Raster = null,

    /// Copy the exact committed file occurrence into one worker.
    pub fn start(self: *Job, io: std.Io, runtime: []const u8, exported: Capture.Export) !void {
        if (self.worker != null) return error.ScreenshotPreviewBusy;
        if (!std.fs.path.isAbsolute(runtime)) return error.InvalidRuntimeDirectory;
        const fd = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(fd) != .SUCCESS) return error.ScreenshotPreviewUnavailable;
        self.fd = @intCast(fd);
        errdefer self.closeFd();
        self.worker = try std.Thread.spawn(.{}, run, .{ self, io, runtime, exported });
    }

    /// Consumes the completion exactly once after the descriptor becomes ready.
    pub fn finish(self: *Job) !Raster {
        const worker = self.worker orelse return error.ScreenshotPreviewUnavailable;
        worker.join();
        self.worker = null;
        self.closeFd();
        const result = self.result orelse return error.ScreenshotPreviewUnavailable;
        self.result = null;
        return result;
    }

    /// Cleanup joins at most the single bounded decode before releasing its bytes.
    pub fn deinit(self: *Job) void {
        if (self.worker == null) return;
        if (self.finish()) |raster| raster.deinit() else |_| {}
    }

    fn closeFd(self: *Job) void {
        @import("../snowman.zig").close(self.fd);
        self.fd = -1;
    }

    fn run(self: *Job, io: std.Io, runtime: []const u8, exported: Capture.Export) void {
        self.result = decode(io, runtime, exported) catch |err| switch (err) {
            error.ScreenshotChanged => error.ScreenshotChanged,
            else => error.ScreenshotPreviewDecodeFailed,
        };
        const one: u64 = 1;
        while (true) {
            const result = linux.write(self.fd, std.mem.asBytes(&one).ptr, @sizeOf(u64));
            switch (linux.errno(result)) {
                .SUCCESS, .AGAIN => return,
                .INTR => continue,
                else => |err| {
                    std.log.err("screenshot preview notification failed: {t}", .{err});
                    return;
                },
            }
        }
    }
};

const DecodeError = error{ ScreenshotPreviewDecodeFailed, ScreenshotChanged };

fn decode(io: std.Io, runtime: []const u8, exported: Capture.Export) !Raster {
    const root = try std.Io.Dir.openDirAbsolute(io, runtime, .{ .follow_symlinks = false });
    defer root.close(io);
    const folder = try root.openDir(io, "wayspot-portal", .{ .follow_symlinks = false });
    defer folder.close(io);
    var name: [36:0]u8 = undefined;
    name[0..32].* = exported.id;
    name[32..36].* = ".png".*;
    name[36] = 0;
    const fd = linux.openat(folder.handle, &name, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return error.ScreenshotChanged;
    const file: std.Io.File = .{ .handle = @intCast(fd), .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = try file.stat(io);
    if (!exported.matches(stat) or stat.size < 24 or stat.size > max_bytes) return error.ScreenshotChanged;
    const bytes = try allocator.alloc(u8, @intCast(stat.size));
    defer allocator.free(bytes);
    defer std.crypto.secureZero(u8, bytes);
    const read = try file.readPositionalAll(io, bytes, 0);
    if (read != bytes.len or !exported.matches(try file.stat(io))) return error.ScreenshotChanged;

    var decoded = try image.decode(allocator, .png, bytes, limits);
    defer decoded.deinit();
    defer std.crypto.secureZero(u8, decoded.pixels);
    const original: render.Extent = .{ .width = decoded.width, .height = decoded.height };
    const side = @max(original.width, original.height);
    const size: render.Extent = if (side <= preview_side) original else .{
        .width = @max(1, original.width * preview_side / side),
        .height = @max(1, original.height * preview_side / side),
    };
    const pixels = try allocator.alloc(u8, @as(usize, size.width) * size.height * 4);
    errdefer {
        std.crypto.secureZero(u8, pixels);
        allocator.free(pixels);
    }
    if (side <= preview_side) {
        @memcpy(pixels, decoded.pixels);
    } else {
        const source = try render.PixelView.init(decoded.pixels, .{
            .extent = original,
            .stride_bytes = @as(usize, original.width) * 4,
            .max_bytes = limits.max_output_bytes,
            .format = .rgba8,
        });
        try render.resizeRgba(source, pixels, size, @as(usize, size.width) * 4, preview_side * preview_side * 4);
    }
    return .{ .original = original, .size = size, .pixels = pixels };
}

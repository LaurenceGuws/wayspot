//! App icon hints resolve away from the resident loop. One owner publishes
//! stable pixels for both launcher rows and windows resolved to a desktop ID.
const std = @import("std");
const linux = std.os.linux;
const desktop = @import("desktop_files.zig");
const resolver = @import("../icons.zig");

const max_names = 128;
// External hints may reuse the whole cache, but cannot fill it themselves.
const max_notification_names = 32;
const max_pixel_bytes = 4 * 1024 * 1024;
const icon_size = 24;
const thumbnail_side = 48;

/// Cache-owned straight RGBA pixels, reduced once if the artwork is large.
pub const Thumbnail = struct {
    width: u32,
    height: u32,
    pixels: []u8,

    fn deinit(self: Thumbnail) void {
        std.heap.page_allocator.free(self.pixels);
    }
};

const IconKind = enum { icon, desktop_entry };

const Entry = struct {
    kind: IconKind = .icon,
    name: [resolver.desktop_hint_capacity]u8 = undefined,
    len: usize,
    image: ?Thumbnail = null,
};

/// Append-only positive and negative results; handles never retarget. Keep the
/// cache and its source context alive at stable addresses from the first request.
pub const Cache = struct {
    fd: i32,
    source: resolver.Source,
    entries: [max_names]Entry = undefined,
    count: usize = 0,
    completed: usize = 0,
    notification_names: usize = 0,
    desktop_catalogue: ?desktop.Discovery = null,
    desktop_attempted: bool = false,
    pixel_bytes: usize = 0,
    worker: ?std.Thread = null,
    ready: std.atomic.Value(bool) = .init(false),
    result: ?Thumbnail = null,

    /// Allocate only the completion descriptor. No worker starts without a hint.
    pub fn init(source: resolver.Source) !Cache {
        const fd = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(fd) != .SUCCESS) return error.AppIconCompletionUnavailable;
        return .{ .fd = @intCast(fd), .source = source };
    }

    /// Join the current load (if any) and free all published and unpublished pixels.
    pub fn deinit(self: *Cache) void {
        if (self.worker) |worker| worker.join();
        if (self.result) |*pixels| pixels.deinit();
        if (self.desktop_catalogue) |*catalogue| catalogue.list.deinit();
        for (self.entries[0..self.completed]) |*entry| if (entry.image) |*pixels| pixels.deinit();
        if (linux.errno(linux.close(self.fd)) != .SUCCESS) std.log.warn("app icon completion close failed", .{});
        self.* = undefined;
    }

    fn find(self: *const Cache, kind: IconKind, name: []const u8) ?usize {
        if (name.len == 0 or name.len > resolver.desktop_hint_capacity) return null;
        for (self.entries[0..self.count], 0..) |*entry, index| {
            if (entry.kind == kind and std.mem.eql(u8, entry.name[0..entry.len], name)) return index;
        }
        return null;
    }

    fn handle(self: *const Cache, index: usize) ?u32 {
        if (index >= self.completed or self.entries[index].image == null) return null;
        return @intCast(index + 1);
    }

    /// Pure lookup for one admitted icon name while building a VM snapshot.
    pub fn lookup(self: *const Cache, name: []const u8) ?u32 {
        return self.handle(self.find(.icon, name) orelse return null);
    }

    /// Submit a used desktop-entry icon hint. A pending/missing name is a fallback.
    pub fn request(self: *Cache, name: []const u8) ?u32 {
        if (!resolver.validDesktopHint(name)) return null;
        return self.handle(self.requestKey(.icon, name, false) orelse return null);
    }

    /// Select an installed icon without trusting a pathname from a bus client.
    /// A pending explicit name wins over fallback until the worker settles it.
    pub fn notification(self: *Cache, image_name: []const u8, icon_name: []const u8, desktop_id: []const u8) ?u32 {
        for ([_][]const u8{ image_name, icon_name }) |name| {
            if (!resolver.validName(name)) continue;
            if (self.requestKey(.icon, name, true)) |index| {
                if (index >= self.completed) return null;
                if (self.handle(index)) |handle_id| return handle_id;
            }
        }
        if (!resolver.validName(desktop_id)) return null;
        return self.handle(self.requestKey(.desktop_entry, desktop_id, true) orelse return null);
    }

    fn requestKey(self: *Cache, kind: IconKind, name: []const u8, notification_hint: bool) ?usize {
        if (self.find(kind, name)) |index| return index;
        if (self.count == self.entries.len or self.pixel_bytes >= max_pixel_bytes) return null;
        if (notification_hint and self.notification_names == max_notification_names) return null;
        const index = self.count;
        const entry = &self.entries[index];
        entry.* = .{ .kind = kind, .len = name.len };
        @memcpy(entry.name[0..name.len], name);
        self.count += 1;
        if (notification_hint) self.notification_names += 1;
        self.start();
        return index;
    }

    /// Borrow immutable RGBA8 pixels until the owner is retired.
    pub fn image(self: *const Cache, id: u32) ?*const Thumbnail {
        if (id == 0 or id > self.completed) return null;
        return if (self.entries[id - 1].image) |*pixels| pixels else null;
    }

    /// Poll turn: publish the ready result, and start the next queued load.
    /// True requests a redraw; completing a missing name changes no pixels.
    pub fn advance(self: *Cache) bool {
        if (!self.ready.load(.acquire)) return false;
        const worker = self.worker orelse return false;
        worker.join();
        self.worker = null;
        self.ready.store(false, .release);
        var counter: u64 = undefined;
        const read = linux.read(self.fd, std.mem.asBytes(&counter).ptr, @sizeOf(u64));
        if (linux.errno(read) != .SUCCESS or read != @sizeOf(u64)) std.log.warn("app icon completion read failed", .{});
        const result = self.result;
        self.result = null;
        var changed = false;
        if (result) |pixels| {
            if (pixels.pixels.len <= max_pixel_bytes - self.pixel_bytes) {
                self.pixel_bytes += pixels.pixels.len;
                self.entries[self.completed].image = pixels;
                changed = true;
            } else {
                pixels.deinit();
            }
        }
        self.completed += 1;
        self.start();
        return changed;
    }

    fn start(self: *Cache) void {
        if (self.worker != null) return;
        while (self.completed < self.count) : (self.completed += 1) {
            if (self.pixel_bytes >= max_pixel_bytes) continue;
            const index = self.completed;
            self.worker = std.Thread.spawn(.{}, fetch, .{ self, index }) catch |err| {
                std.log.warn("app icon worker unavailable: {t}", .{err});
                continue;
            };
            return;
        }
    }

    fn fetch(self: *Cache, index: usize) void {
        const entry = &self.entries[index];
        self.result = self.loadEntry(entry) catch |err| blk: {
            std.log.warn("app icon resolution failed: {t}", .{err});
            break :blk null;
        };
        self.ready.store(true, .release);
        const counter: u64 = 1;
        const bytes = std.mem.asBytes(&counter);
        for (0..4) |_| {
            const wrote = linux.write(self.fd, bytes.ptr, bytes.len);
            switch (linux.errno(wrote)) {
                .SUCCESS, .AGAIN => return,
                .INTR => continue,
                else => break,
            }
        }
        std.log.warn("app icon completion wake failed", .{});
    }

    fn loadEntry(self: *Cache, entry: *const Entry) !?Thumbnail {
        const name = entry.name[0..entry.len];
        if (entry.kind == .icon) return self.loadThumbnail(name);
        // The worker owns this catalogue; the renderer never walks the filesystem.
        if (!self.desktop_attempted) {
            self.desktop_attempted = true;
            self.desktop_catalogue = try desktop.discover(std.heap.page_allocator, self.source.io, self.source.env);
        }
        const catalogue = if (self.desktop_catalogue) |*value| value else return null;
        const app = catalogue.windowApp(name) orelse return null;
        return self.loadThumbnail(app.icon orelse return null);
    }

    fn loadThumbnail(self: *const Cache, hint: []const u8) !?Thumbnail {
        var decoded = (try self.source.loadDesktop(std.heap.page_allocator, hint, icon_size)) orelse return null;
        defer decoded.deinit();
        const bounds = decoded.alphaBounds() orelse return null;
        const stride = @as(usize, decoded.width) * 4;
        const offset = bounds.y * stride + @as(usize, bounds.x) * 4;
        return try makeThumbnail(decoded.pixels[offset..], stride, bounds.width, bounds.height);
    }
};

fn makeThumbnail(input: []const u8, stride: usize, iw: u32, ih: u32) !Thumbnail {
    const allocator = std.heap.page_allocator;
    const largest = @max(iw, ih);
    const width = if (largest <= thumbnail_side) iw else @max(1, (iw * thumbnail_side + largest / 2) / largest);
    const height = if (largest <= thumbnail_side) ih else @max(1, (ih * thumbnail_side + largest / 2) / largest);
    const row_bytes = @as(usize, width) * 4;
    const pixels = try allocator.alloc(u8, row_bytes * height);
    if (largest > thumbnail_side) {
        downsample(input, stride, iw, ih, pixels, width, height);
    } else if (stride == row_bytes) {
        @memcpy(pixels, input[0..pixels.len]);
    } else {
        for (0..height) |y| @memcpy(pixels[y * row_bytes ..][0..row_bytes], input[y * stride ..][0..row_bytes]);
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

// Average each source box in premultiplied alpha, then store straight RGBA.
// Otherwise invisible RGB around the source border leaks into small icons.
fn downsample(input: []const u8, stride: usize, iw: u32, ih: u32, output: []u8, ow: u32, oh: u32) void {
    for (0..oh) |y| {
        const top = y * ih / oh;
        const bottom = (y + 1) * ih / oh;
        for (0..ow) |x| {
            const left = x * iw / ow;
            const right = (x + 1) * iw / ow;
            var alpha: u64 = 0;
            var rgb: [3]u64 = @splat(0);
            for (top..bottom) |sy| for (left..right) |sx| {
                const pixel = input[sy * stride + sx * 4 ..][0..4];
                alpha += pixel[3];
                inline for (0..3) |channel| rgb[channel] += @as(u64, pixel[channel]) * pixel[3];
            };
            const samples = (right - left) * (bottom - top);
            const pixel = output[(y * ow + x) * 4 ..][0..4];
            pixel[3] = @intCast((alpha + samples / 2) / samples);
            inline for (0..3) |channel| pixel[channel] = if (alpha == 0) 0 else @intCast((rgb[channel] + alpha / 2) / alpha);
        }
    }
}

test "thumbnail averaging does not bleed transparent color into opaque pixels" {
    const source = [_]u8{ 255, 0, 0, 0, 0, 100, 200, 255, 255, 0, 0, 0, 0, 100, 200, 255 };
    var result: [4]u8 = undefined;
    downsample(&source, 8, 2, 2, &result, 1, 1);
    try std.testing.expectEqualSlices(u8, &.{ 0, 100, 200, 128 }, &result);
}

test "thumbnail preserves cropped rows and their aspect ratio before resampling" {
    const t = std.testing;
    const padded = [_]u8{ 1, 2, 3, 255, 0, 0, 0, 0, 4, 5, 6, 1, 0, 0, 0, 0 };
    const small = try makeThumbnail(&padded, 8, 1, 2);
    defer small.deinit();
    try t.expectEqual(1, small.width);
    try t.expectEqual(2, small.height);
    try t.expectEqualSlices(u8, &.{ 1, 2, 3, 255, 4, 5, 6, 1 }, small.pixels);

    const pixel = [4]u8{ 20, 30, 40, 255 };
    var large: [100 * 50 * 4]u8 = @splat(0);
    for (0..50) |y| {
        for (4..84) |x| large[(y * 100 + x) * 4 ..][0..4].* = pixel;
    }
    const reduced = try makeThumbnail(large[16..], 100 * 4, 80, 50);
    defer reduced.deinit();
    try t.expectEqual(48, reduced.width);
    try t.expectEqual(30, reduced.height);
    for (0..48 * 30) |i| try t.expectEqualSlices(u8, &pixel, reduced.pixels[i * 4 ..][0..4]);
}

test "cache publishes one borrowed PNG and remembers misses without retargeting" {
    const io = std.testing.io;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const root = path[0..try fixture.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put("XDG_DATA_HOME", root);
    try env.put("XDG_DATA_DIRS", root);
    try fixture.dir.createDirPath(io, "icons");
    // A 1x1 straight-RGBA PNG from the resolver's owned test fixture.
    const rgba_png = [_]u8{ 0x89, 0x50, 0x4e, 0x47, 0xd, 0xa, 0x1a, 0xa, 0x0, 0x0, 0x0, 0xd, 0x49, 0x48, 0x44, 0x52, 0x0, 0x0, 0x0, 0x1, 0x0, 0x0, 0x0, 0x1, 0x8, 0x6, 0x0, 0x0, 0x0, 0x1f, 0x15, 0xc4, 0x89, 0x0, 0x0, 0x0, 0xd, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xb0, 0x4c, 0x2c, 0xfa, 0xf, 0x0, 0x3, 0xef, 0x2, 0xc, 0xa0, 0xb9, 0x13, 0x1c, 0x0, 0x0, 0x0, 0x0, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82 };
    try fixture.dir.writeFile(io, .{ .sub_path = "icons/wayspot-app-test.png", .data = &rgba_png });
    var cache = try Cache.init(.{ .io = io, .env = &env });
    defer cache.deinit();

    try std.testing.expect(cache.request("../wayspot-app-test") == null);
    try std.testing.expectEqual(0, cache.count);
    try std.testing.expect(cache.request("wayspot-app-test") == null);
    try std.testing.expect(cache.request("wayspot-app-test") == null);
    try std.testing.expect(cache.request("wayspot-app-test-missing") == null);
    try std.testing.expectEqual(2, cache.count);
    var poll = [_]std.posix.pollfd{.{ .fd = cache.fd, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(1, try std.posix.poll(&poll, 5000));
    try std.testing.expect(cache.advance());
    const id = cache.lookup("wayspot-app-test").?;
    const result = cache.image(id).?;
    try std.testing.expectEqualSlices(u8, &.{ 0x39, 0x61, 0x72, 0xff }, result.pixels);
    try std.testing.expectEqual(1, try std.posix.poll(&poll, 5000));
    try std.testing.expect(!cache.advance());
    try std.testing.expect(cache.request("wayspot-app-test-missing") == null);
    try std.testing.expect(cache.image(id + 1) == null);
    try std.testing.expectEqual(id, cache.request("wayspot-app-test").?);
    try std.testing.expectEqual(2, cache.count);
    try std.testing.expectEqual(0, try std.posix.poll(&poll, 0));
}

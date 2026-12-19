//! App icon hints resolve away from the resident loop. One owner publishes
//! stable pixels for both launcher rows and windows resolved to a desktop ID.
const std = @import("std");
const linux = std.os.linux;
const resolver = @import("../icons.zig");

const max_names = 128;
const max_pixel_bytes = 4 * 1024 * 1024;
const icon_size = 24;

const Entry = struct {
    name: [resolver.name_capacity]u8 = undefined,
    len: usize,
    image: ?resolver.Image = null,
};

/// Append-only positive and negative results; handles never retarget. Keep the
/// cache and its source context alive at stable addresses from the first request.
pub const Cache = struct {
    fd: i32,
    source: resolver.Source,
    entries: [max_names]Entry = undefined,
    count: usize = 0,
    completed: usize = 0,
    pixel_bytes: usize = 0,
    worker: ?std.Thread = null,
    ready: std.atomic.Value(bool) = .init(false),
    result: ?resolver.Image = null,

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
        for (self.entries[0..self.completed]) |*entry| if (entry.image) |*pixels| pixels.deinit();
        if (linux.errno(linux.close(self.fd)) != .SUCCESS) std.log.warn("app icon completion close failed", .{});
        self.* = undefined;
    }

    fn find(self: *const Cache, name: []const u8) ?usize {
        if (name.len == 0 or name.len > resolver.name_capacity) return null;
        for (self.entries[0..self.count], 0..) |*entry, index| {
            if (std.mem.eql(u8, entry.name[0..entry.len], name)) return index;
        }
        return null;
    }

    fn handle(self: *const Cache, index: usize) ?u32 {
        if (index >= self.completed or self.entries[index].image == null) return null;
        return @intCast(index + 1);
    }

    /// Pure lookup for one admitted icon name while building a VM snapshot.
    pub fn lookup(self: *const Cache, name: []const u8) ?u32 {
        return self.handle(self.find(name) orelse return null);
    }

    /// Submit a used desktop-entry icon hint. A pending/missing name is a fallback.
    pub fn request(self: *Cache, name: []const u8) ?u32 {
        if (!resolver.validName(name)) return null;
        if (self.find(name)) |index| return self.handle(index);
        if (self.count == self.entries.len or self.pixel_bytes >= max_pixel_bytes) return null;
        const entry = &self.entries[self.count];
        entry.* = .{ .len = name.len };
        @memcpy(entry.name[0..name.len], name);
        self.count += 1;
        self.start();
        return null;
    }

    /// Borrow immutable RGBA8 pixels until the owner is retired.
    pub fn image(self: *const Cache, id: u32) ?*const resolver.Image {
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
                var excess = pixels;
                excess.deinit();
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
        self.result = self.source.load(std.heap.page_allocator, entry.name[0..entry.len], icon_size) catch |err| blk: {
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
};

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

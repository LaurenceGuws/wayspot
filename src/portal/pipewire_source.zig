//! Fixed-size, CPU-backed PipeWire video source. The caller owns consent,
//! Wayland, pacing, and the lifetime of the exact stream grant.
const std = @import("std");
const c = @import("pipewire_c");
const Self = @This();

/// One bounded packed BGRx raster, negotiated without implicit transforms.
pub const Extent = struct { width: u32, height: u32 };
/// Byte order of already approved capture pixels, not a negotiated media type.
pub const Packing = enum { bgrx, rgb };
const max_side = 4096;
const max_cursor_side = 1024;
const max_cursor_bytes = max_cursor_side * max_cursor_side * 4;
const cursor_header_bytes = @sizeOf(c.struct_spa_meta_cursor) + @sizeOf(c.struct_spa_meta_bitmap);
const max_bytes = 40 * 1024 * 1024;

allocator: std.mem.Allocator,
loop: *c.pw_main_loop,
stream: ?*c.pw_stream = null,
extent: Extent,
stride: u32,
latest: []u8,
time: ?i64 = null,
last_sent: ?i64 = null,
revision: u64 = 0,
sent_revision: u64 = 0,
triggered: bool = false,
cursor_pixels: ?[]u8 = null,
cursor: ?CursorState = null,
published: u64 = 0,
failure: bool = false,

/// Exact physical cursor metadata. A null bitmap denotes a hidden cursor.
pub const CursorUpdate = struct {
    sequence: u64,
    position: [2]i32,
    hotspot: [2]i32,
    bitmap: ?struct { extent: Extent, bytes: []const u8, stride: usize } = null,
};

const CursorState = struct {
    sequence: u64,
    position: [2]i32,
    hotspot: [2]i32,
    extent: ?Extent,
};

const callbacks: c.pw_stream_events = blk: {
    var result: c.pw_stream_events = std.mem.zeroes(c.pw_stream_events);
    result.version = c.PW_VERSION_STREAM_EVENTS;
    result.param_changed = formatChanged;
    result.process = process;
    break :blk result;
};

/// Open in stable caller-owned storage. All calls and callbacks are driven
/// by one owner thread; the source has no application callback or capture FD.
pub fn open(self: *Self, allocator: std.mem.Allocator, name: [:0]const u8, extent: Extent) !void {
    return self.openMode(allocator, name, extent, false);
}

/// Select cursor metadata explicitly, with one bounded local bitmap.
pub fn openMode(self: *Self, allocator: std.mem.Allocator, name: [:0]const u8, extent: Extent, metadata: bool) !void {
    const stride, const size = try layout(extent);
    const latest = try allocator.alloc(u8, size);
    errdefer allocator.free(latest);
    const cursor_pixels = if (metadata) try allocator.alloc(u8, max_cursor_bytes) else null;
    errdefer if (cursor_pixels) |pixels| allocator.free(pixels);
    c.pw_init(null, null);
    errdefer c.pw_deinit();
    const loop = c.pw_main_loop_new(null) orelse return error.PipeWireLoop;
    errdefer c.pw_main_loop_destroy(loop);
    self.* = .{ .allocator = allocator, .loop = loop, .extent = extent, .stride = stride, .latest = latest, .cursor_pixels = cursor_pixels };
    const stream = c.wayspot_pw_source(loop, name, &callbacks, self) orelse return error.PipeWireStream;
    errdefer c.pw_stream_destroy(stream);
    self.stream = stream;
    if (c.wayspot_pw_connect(stream, extent.width, extent.height) < 0) return error.PipeWireConnect;
}

/// Leave no published node or queued callbacks after the owner is retired.
pub fn close(self: *Self) void {
    c.pw_stream_destroy(self.stream.?);
    c.pw_main_loop_destroy(self.loop);
    c.pw_deinit();
    self.allocator.free(self.latest);
    if (self.cursor_pixels) |pixels| self.allocator.free(pixels);
    self.* = undefined;
}

/// Borrow the PipeWire loop descriptor for the resident reactor.
pub fn fd(self: *const Self) i32 {
    return c.wayspot_pw_fd(self.loop);
}

/// Drive one producer turn before rechecking the caller's stop/deadline.
pub fn advance(self: *Self, timeout_ms: u16) !void {
    const result = c.wayspot_pw_iterate(self.loop, timeout_ms);
    if (result < 0 and result != -@as(c_int, @backingInt(std.os.linux.E.INTR))) return error.PipeWireDispatch;
    if (self.failure or self.state() == c.PW_STREAM_STATE_ERROR) return error.PipeWireStream;
}

/// The local node identity; production portal replies must additionally use
/// the server-attested PipeWire object serial before admitting consumers.
pub fn node(self: *const Self) ?u32 {
    const id = c.pw_stream_get_node_id(self.stream.?);
    return if (id == 0 or id == c.PW_ID_ANY) null else id;
}

/// Serial assigned by PipeWire to the exact exported object, if available.
pub fn serial(self: *const Self) ?u64 {
    const properties = c.pw_stream_get_properties(self.stream.?) orelse return null;
    const value = c.pw_properties_get(properties, c.PW_KEY_OBJECT_SERIAL) orelse return null;
    const id = std.fmt.parseUnsigned(u64, std.mem.span(value), 10) catch return null;
    return if (id != 0) id else null;
}

/// True only when PipeWire has negotiated a peer and can consume frames.
pub fn streaming(self: *const Self) bool {
    return self.state() == c.PW_STREAM_STATE_STREAMING;
}

/// Refresh the single full frame. The capture mapping may immediately retire.
pub fn offer(self: *Self, bytes: []const u8, stride: usize, presentation_ns: u64) !void {
    return self.offerPacked(bytes, stride, presentation_ns, .bgrx);
}

/// Copy one complete packed raster, converting RGB888 only when advertised.
pub fn offerPacked(self: *Self, bytes: []const u8, stride: usize, presentation_ns: u64, packing: Packing) !void {
    const expected_stride = if (packing == .bgrx) self.stride else self.extent.width * 3;
    if (stride != expected_stride or bytes.len != @as(usize, expected_stride) * self.extent.height) return error.PipeWireFrameLayout;
    const time = std.math.cast(i64, presentation_ns) orelse return error.PipeWireFrameTime;
    if (self.time) |prior| if (time <= prior) return error.PipeWireFrameTime;
    if (packing == .bgrx) @memcpy(self.latest, bytes) else expandRgb(self.latest, bytes);
    self.time = time;
    self.revision = try std.math.add(u64, self.revision, 1);
}

/// Copy a real premultiplied AR24 cursor before the capture mapping can
/// retire. Little-endian AR24 bytes are the SPA BGRA layout; padding is
/// not part of the bitmap. Every visible buffer includes the full image.
pub fn offerCursor(self: *Self, update: CursorUpdate) !void {
    const storage = self.cursor_pixels orelse return error.PipeWireCursorDisabled;
    if (update.sequence == 0 and update.bitmap != null) return error.PipeWireCursorSequence;
    if (self.cursor) |old| {
        if (update.sequence == old.sequence) return;
        if (update.sequence < old.sequence) return error.PipeWireCursorSequence;
    }
    if (@import("builtin").cpu.arch.endian() != .little) return error.PipeWireCursorByteOrder;
    const extent = if (update.bitmap) |bitmap| blk: {
        const shape = bitmap.extent;
        if (shape.width == 0 or shape.height == 0 or shape.width > max_cursor_side or shape.height > max_cursor_side) return error.PipeWireCursorLayout;
        const row: usize = @as(usize, shape.width) * 4;
        if (bitmap.stride < row) return error.PipeWireCursorLayout;
        const required = std.math.mul(usize, bitmap.stride, shape.height) catch return error.PipeWireCursorLayout;
        if (bitmap.bytes.len != required) return error.PipeWireCursorLayout;
        for (0..shape.height) |y| @memcpy(storage[y * row ..][0..row], bitmap.bytes[y * bitmap.stride ..][0..row]);
        break :blk shape;
    } else null;
    self.cursor = .{ .sequence = update.sequence, .position = update.position, .hotspot = update.hotspot, .extent = extent };
    self.revision = try std.math.add(u64, self.revision, 1);
}

/// True when a real raster or cursor update still needs a paced publication.
pub fn pending(self: *const Self) bool {
    return self.time != null and self.revision != self.sent_revision;
}

/// The caller chooses when to pace the driver. No frames before a complete offer.
pub fn tick(self: *Self) !void {
    if (self.failure) return error.PipeWireStream;
    if (!self.pending() or self.triggered or !self.streaming()) return;
    self.triggered = true;
    if (c.pw_stream_trigger_process(self.stream.?) < 0) {
        self.triggered = false;
        return error.PipeWireTrigger;
    }
}

fn writeCursor(self: *const Self, bytes: []u8) !void {
    if (bytes.len < @sizeOf(c.struct_spa_meta_cursor) or bytes.len > cursor_header_bytes + max_cursor_bytes) return error.PipeWireCursorCapacity;
    @memset(bytes, 0);
    const cursor_state = self.cursor orelse return;
    const extent = cursor_state.extent orelse return;
    const size = @as(usize, extent.width) * extent.height * 4;
    if (size > bytes.len -| cursor_header_bytes) return error.PipeWireCursorCapacity;
    const cursor: c.struct_spa_meta_cursor = .{
        .id = @as(u32, @intCast(cursor_state.sequence % std.math.maxInt(u32))) + 1,
        .flags = 0,
        .position = .{ .x = cursor_state.position[0], .y = cursor_state.position[1] },
        .hotspot = .{ .x = cursor_state.hotspot[0], .y = cursor_state.hotspot[1] },
        .bitmap_offset = @sizeOf(c.struct_spa_meta_cursor),
    };
    const bitmap: c.struct_spa_meta_bitmap = .{
        .format = c.SPA_VIDEO_FORMAT_BGRA,
        .size = .{ .width = extent.width, .height = extent.height },
        .stride = @intCast(extent.width * 4),
        .offset = @sizeOf(c.struct_spa_meta_bitmap),
    };
    @memcpy(bytes[0..@sizeOf(c.struct_spa_meta_cursor)], std.mem.asBytes(&cursor));
    @memcpy(bytes[@sizeOf(c.struct_spa_meta_cursor)..cursor_header_bytes], std.mem.asBytes(&bitmap));
    @memcpy(bytes[cursor_header_bytes..][0..size], self.cursor_pixels.?[0..size]);
}

fn queueTimestamp(self: *const Self) !i64 {
    const raster = self.time orelse return error.PipeWireFrameTime;
    if (self.cursor_pixels == null) return raster;
    // A cursor-only update is a new media sample of the retained raster,
    // not a claimed new compositor presentation. Stamp the actual queue time.
    var time: std.os.linux.timespec = undefined;
    if (std.os.linux.errno(std.os.linux.clock_gettime(.MONOTONIC, &time)) != .SUCCESS) return error.PipeWireFrameTime;
    const ns = try std.math.add(i64, try std.math.mul(i64, time.sec, std.time.ns_per_s), time.nsec);
    return @max(raster, ns);
}

fn state(self: *const Self) c.pw_stream_state {
    return c.pw_stream_get_state(self.stream.?, null);
}

fn layout(extent: Extent) !struct { u32, usize } {
    if (extent.width == 0 or extent.height == 0 or extent.width > max_side or extent.height > max_side) return error.PipeWireFrameLayout;
    const stride = extent.width * 4;
    const size = @as(usize, stride) * extent.height;
    if (size > max_bytes) return error.PipeWireFrameLayout;
    return .{ stride, size };
}

// zig-audit: acknowledge anyopaque
// reason: PipeWire callbacks round-trip a stable opaque user-data pointer.
fn formatChanged(data: ?*anyopaque, id: u32, format: [*c]const c.spa_pod) callconv(.c) void {
    if (id != c.SPA_PARAM_Format or format == null) return;
    // zig-audit: acknowledge ptr_cast
    // reason: PipeWire returns the exact stable Self pointer supplied at open.
    // zig-audit: acknowledge align_cast
    // reason: Caller-owned Self storage preserves its original alignment.
    const self: *Self = @ptrCast(@alignCast(data.?));
    if (c.wayspot_pw_buffers(self.stream.?, format, self.extent.width, self.extent.height, self.stride, @intCast(self.latest.len), self.cursor_pixels != null) < 0)
        self.failure = true;
}

// zig-audit: acknowledge anyopaque
// reason: PipeWire callbacks round-trip a stable opaque user-data pointer.
fn process(data: ?*anyopaque) callconv(.c) void {
    // zig-audit: acknowledge ptr_cast
    // reason: PipeWire returns the exact stable Self pointer supplied at open.
    // zig-audit: acknowledge align_cast
    // reason: Caller-owned Self storage preserves its original alignment.
    const self: *Self = @ptrCast(@alignCast(data.?));
    self.triggered = false;
    if (self.failure or !self.pending()) return;
    const time = self.queueTimestamp() catch {
        self.failure = true;
        return;
    };
    if (self.last_sent) |prior| if (time <= prior) return;
    const pipe_buffer = c.pw_stream_dequeue_buffer(self.stream.?) orelse return;
    const buffer = pipe_buffer.*.buffer;
    if (buffer == null or buffer.*.n_datas != 1 or buffer.*.datas == null) return self.reject(pipe_buffer);
    const plane = &buffer.*.datas[0];
    if (plane.chunk == null or plane.data == null or plane.maxsize < self.latest.len) return self.reject(pipe_buffer);
    // zig-audit: acknowledge ptr_cast
    // reason: The checked PipeWire plane exposes at least latest.len writable bytes.
    const bytes: [*]u8 = @ptrCast(plane.data.?);
    @memcpy(bytes[0..self.latest.len], self.latest);
    plane.chunk.*.offset = 0;
    plane.chunk.*.size = @intCast(self.latest.len);
    plane.chunk.*.stride = @intCast(self.stride);
    if (c.wayspot_pw_header(buffer)) |header| {
        header.*.pts = time;
        header.*.seq = self.published;
        header.*.flags = 0;
        header.*.offset = 0;
        header.*.dts_offset = 0;
    }
    if (self.cursor_pixels != null) {
        const meta = c.wayspot_pw_cursor(buffer) orelse return self.reject(pipe_buffer);
        if (meta.*.data == null) return self.reject(pipe_buffer);
        // zig-audit: acknowledge ptr_cast
        // reason: SPA owns the exact negotiated metadata span of meta.size bytes.
        const cursor_bytes: [*]u8 = @ptrCast(meta.*.data.?);
        self.writeCursor(cursor_bytes[0..meta.*.size]) catch return self.reject(pipe_buffer);
    }
    pipe_buffer.*.size = 1;
    if (c.pw_stream_queue_buffer(self.stream.?, pipe_buffer) < 0) {
        self.failure = true;
        return;
    }
    self.last_sent = time;
    self.sent_revision = self.revision;
    self.published +|= 1;
}

fn reject(self: *Self, buffer: *c.pw_buffer) void {
    self.failure = true;
    if (c.pw_stream_return_buffer(self.stream.?, buffer) < 0)
        std.log.warn("PipeWire rejected buffer could not be returned", .{});
}

fn expandRgb(dest: []u8, source: []const u8) void {
    std.debug.assert(dest.len % 4 == 0 and dest.len / 4 * 3 == source.len);
    for (0..dest.len / 4) |i| {
        const rgb = source[i * 3 ..][0..3];
        dest[i * 4 ..][0..4].* = .{ rgb[2], rgb[1], rgb[0], 255 };
    }
}

test "packed RGB bytes expand to BGRx with no uninitialized spare channel" {
    var pixels: [8]u8 = undefined;
    expandRgb(&pixels, &.{ 48, 64, 191, 22, 190, 84 });
    try std.testing.expectEqualSlices(u8, &.{ 191, 64, 48, 255, 84, 190, 22, 255 }, &pixels);
}

test "packed raster bounds reject zero and over-budget shapes" {
    const stride, const bytes = try layout(.{ .width = 3840, .height = 2160 });
    try std.testing.expectEqual(@as(u32, 15360), stride);
    try std.testing.expectEqual(@as(usize, 33177600), bytes);
    try std.testing.expectError(error.PipeWireFrameLayout, layout(.{ .width = 0, .height = 1 }));
    try std.testing.expectError(error.PipeWireFrameLayout, layout(.{ .width = 4096, .height = 4096 }));
}

test "cursor metadata includes the exact packed premultiplied bitmap and clears all hidden bytes" {
    var backing: [16]u8 = undefined;
    var source: Self = undefined;
    source.cursor_pixels = &backing;
    source.cursor = null;
    source.revision = 0;
    const pixels = [_]u8{ 16, 32, 64, 128, 4, 8, 16, 32, 0xee, 0xee, 0xee, 0xee };
    try source.offerCursor(.{ .sequence = 7, .position = .{ -3, 19 }, .hotspot = .{ 1, 0 }, .bitmap = .{ .extent = .{ .width = 2, .height = 1 }, .bytes = &pixels, .stride = 12 } });
    var bytes: [cursor_header_bytes + 16]u8 = @splat(0xaa);
    try source.writeCursor(&bytes);
    var cursor: c.struct_spa_meta_cursor = undefined;
    var bitmap: c.struct_spa_meta_bitmap = undefined;
    @memcpy(std.mem.asBytes(&cursor), bytes[0..@sizeOf(c.struct_spa_meta_cursor)]);
    @memcpy(std.mem.asBytes(&bitmap), bytes[@sizeOf(c.struct_spa_meta_cursor)..cursor_header_bytes]);
    try std.testing.expect(cursor.id != 0);
    try std.testing.expectEqual(@as(i32, -3), cursor.position.x);
    try std.testing.expectEqual(@as(i32, 19), cursor.position.y);
    try std.testing.expectEqual(@as(i32, 1), cursor.hotspot.x);
    try std.testing.expectEqual(@as(u32, @sizeOf(c.struct_spa_meta_cursor)), cursor.bitmap_offset);
    try std.testing.expectEqual(@as(u32, c.SPA_VIDEO_FORMAT_BGRA), bitmap.format);
    try std.testing.expectEqual(@as(u32, @sizeOf(c.struct_spa_meta_bitmap)), bitmap.offset);
    try std.testing.expectEqual(@as(u32, 2), bitmap.size.width);
    try std.testing.expectEqual(@as(i32, 8), bitmap.stride);
    try std.testing.expectEqualSlices(u8, pixels[0..8], bytes[cursor_header_bytes..][0..8]);
    try std.testing.expectEqualSlices(u8, &@as([8]u8, @splat(0)), bytes[cursor_header_bytes + 8 ..]);
    try std.testing.expectError(error.PipeWireCursorCapacity, source.writeCursor(bytes[0 .. cursor_header_bytes + 4]));
    try std.testing.expectEqual(@as(u64, 1), source.revision);
    try source.offerCursor(.{ .sequence = 7, .position = .{ 10, 10 }, .hotspot = .{ 0, 0 } });
    try std.testing.expectEqual(@as(u64, 1), source.revision);
    try std.testing.expectError(error.PipeWireCursorSequence, source.offerCursor(.{ .sequence = 6, .position = .{ 0, 0 }, .hotspot = .{ 0, 0 } }));
    try source.offerCursor(.{ .sequence = 8, .position = .{ 0, 0 }, .hotspot = .{ 0, 0 } });
    try source.writeCursor(&bytes);
    try std.testing.expectEqualSlices(u8, &@as([bytes.len]u8, @splat(0)), &bytes);
}

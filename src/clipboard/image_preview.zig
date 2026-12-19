//! One bounded PNG preview, decoded on the clipboard watcher. The socket
//! acknowledges an exact request; its pixels move through the resident slot.
const std = @import("std");
const sql = @import("sqlite");
const image = @import("wattle_image");
const render = @import("wattle_render");
const History = @import("history.zig");

/// Distinct watcher operation. It never publishes a clipboard selection.
pub const operation: u8 = 8;
const encoded_cap = 8 * 1024 * 1024;
const preview_side = 640;
const allocator = std.heap.page_allocator;
const limits: image.Limits = .{
    .max_encoded_bytes = encoded_cap,
    .max_side = 8192,
    .max_pixels = 12_000_000,
    .max_output_bytes = 48_000_000,
    .max_allocated_bytes = 128 * 1024 * 1024,
    .max_chunks = 4096,
};

/// Match both the retained row identity and a non-reused resident ticket.
pub const Request = [34]u8;

/// Build the exact authenticated watcher request.
pub fn packet(key: History.Key, ticket: u64) Request {
    var data: Request = undefined;
    data[0] = operation;
    data[1] = @intFromBool(key.pinned);
    std.mem.writeInt(i64, data[2..10], key.id, .little);
    data[10..26].* = key.token;
    std.mem.writeInt(u64, data[26..34], ticket, .little);
    return data;
}

/// Owned straight RGBA preview with original dimensions kept separately.
pub const Raster = struct {
    original: render.Extent,
    size: render.Extent,
    pixels: []u8,

    /// Clear sensitive display pixels before returning the allocation.
    pub fn deinit(self: Raster) void {
        std.crypto.secureZero(u8, self.pixels);
        allocator.free(self.pixels);
    }
};

/// Single in-process rendezvous. The worker never holds the lock while
/// reading SQLite, decoding, resizing, or freeing a retired raster.
pub const Slot = struct {
    io: std.Io = undefined,
    mutex: std.Io.Mutex = .init,
    wanted: ?Request = null,
    result: ?Raster = null,

    /// Install or retire a request, returning any raster to the caller.
    pub fn replace(self: *Slot, wanted: ?Request) ?Raster {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const prior = self.result;
        self.result = null;
        self.wanted = wanted;
        return prior;
    }

    /// Check that this exact packet originated from the attached resident.
    pub fn accepts(self: *Slot, request: Request) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const wanted = self.wanted orelse return false;
        return self.result == null and std.mem.eql(u8, &wanted, &request);
    }

    /// Transfer pixels only if this request is still wanted.
    pub fn publish(self: *Slot, request: Request, raster: Raster) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const wanted = self.wanted orelse return false;
        if (self.result != null or !std.mem.eql(u8, &wanted, &request)) return false;
        self.result = raster;
        return true;
    }
};

/// Read one PNG in an exact SQLite snapshot. Bound encoded allocation before
/// fetching overflow chunks and decoded allocation before unpacking pixels.
pub fn read(history: *const History, request: Request, now: i64) !Raster {
    if (request[0] != operation or request[1] > 1) return error.ClipboardPreviewUnavailable;
    const stmt = try History.prepare(history.db,
        \\SELECT copies.bytes, chunks.part, chunks.data
        \\FROM copies CROSS JOIN retention JOIN chunks ON chunks.copy=copies.id
        \\WHERE singleton=1 AND copies.id=?1 AND token=?2 AND pinned=?3 AND created>?4-seconds
        \\ AND mime='image/png' AND bytes BETWEEN 1 AND ?5 ORDER BY chunks.part
    );
    defer History.finalize(stmt);
    try History.check(sql.sqlite3_bind_int64(stmt, 1, std.mem.readInt(i64, request[2..10], .little)));
    try History.check(sql.sqlite3_bind_blob(stmt, 2, request[10..26].ptr, 16, sql.SQLITE_TRANSIENT));
    try History.check(sql.sqlite3_bind_int(stmt, 3, request[1]));
    try History.check(sql.sqlite3_bind_int64(stmt, 4, now));
    try History.check(sql.sqlite3_bind_int64(stmt, 5, encoded_cap));
    if (sql.sqlite3_step(stmt) != sql.SQLITE_ROW) return error.ClipboardPreviewUnavailable;
    const length = std.math.cast(usize, sql.sqlite3_column_int64(stmt, 0)) orelse return error.ClipboardPreviewUnavailable;
    if (length == 0 or length > encoded_cap) return error.ClipboardPreviewUnavailable;
    const bytes = try allocator.alloc(u8, length);
    var offset: usize = 0;
    defer allocator.free(bytes);
    defer std.crypto.secureZero(u8, bytes[0..offset]);
    var part: i64 = 0;
    while (true) : (part += 1) {
        if (sql.sqlite3_column_int64(stmt, 1) != part) return error.ClipboardPreviewUnavailable;
        const blob = sql.sqlite3_column_blob(stmt, 2) orelse return error.ClipboardPreviewUnavailable;
        const count = std.math.cast(usize, sql.sqlite3_column_bytes(stmt, 2)) orelse return error.ClipboardPreviewUnavailable;
        if (count == 0 or count > length - offset) return error.ClipboardPreviewUnavailable;
        // zig-audit: acknowledge ptr_cast
        // reason: The column reports the admitted blob size until the next step.
        const source: [*]const u8 = @ptrCast(blob);
        @memcpy(bytes[offset..][0..count], source[0..count]);
        offset += count;
        switch (sql.sqlite3_step(stmt)) {
            sql.SQLITE_ROW => {},
            sql.SQLITE_DONE => break,
            else => return error.ClipboardPreviewUnavailable,
        }
    }
    if (offset != bytes.len) return error.ClipboardPreviewUnavailable;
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
    errdefer allocator.free(pixels);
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

test "PNG preview is exact, bounded, and tied to the original retained key" {
    const t = std.testing;
    const List = @import("list.zig");
    const valid = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x02\x00\x00\x00\x01\x08\x06\x00\x00\x00\xf4\x22\x7f\x8a\x00\x00\x00\x0f\x49\x44\x41\x54\x78\x9c\x63\xf8\xcf\xc0\xf0\x1f\x08\x1b\x00\x10\x79\x03\x7e\x7d\x63\xce\xd7\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";
    const huge = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x20\x00\x00\x00\x20\x00\x08\x06\x00\x00\x00\x72\xaa\xca\x59\x00\x00\x00\x09\x49\x44\x41\x54\x78\x9c\x63\x00\x00\x00\x01\x00\x01\x5e\xff\x7d\xf9\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";
    var history = try History.open(":memory:", .{}, 100);
    defer history.deinit();
    for ([_][]const u8{ valid, huge, "not a png" }, 100..) |blob, at| {
        try history.begin("image/png", @intCast(at));
        try t.expect(try history.append(blob));
        try history.finish(@intCast(at));
    }
    var page_bytes: [List.receipt_capacity]u8 = undefined;
    const page = try List.decode(try List.list(&history, 103, &page_bytes));
    const wanted = packet(page.items[2].key, 1);
    const actual = try read(&history, wanted, 103);
    defer actual.deinit();
    try t.expectEqual(@as(u32, 2), actual.original.width);
    try t.expectEqual(@as(u32, 1), actual.original.height);
    try t.expectEqual(actual.original, actual.size);
    try t.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0, 255, 0, 128 }, actual.pixels);
    try t.expectError(error.LimitExceeded, read(&history, packet(page.items[1].key, 2), 103));
    try t.expectError(error.InvalidImage, read(&history, packet(page.items[0].key, 3), 103));
    try History.exec(history.db, "UPDATE copies SET token=randomblob(16)");
    try t.expectError(error.ClipboardPreviewUnavailable, read(&history, wanted, 104));
}

test "image slot rejects a result after its ticket is retired" {
    const t = std.testing;
    var slot: Slot = .{ .io = t.io };
    const key: History.Key = .{ .id = 1, .token = @splat(5), .pinned = false };
    const prior = packet(key, 1);
    const next = packet(key, 2);
    try t.expect(slot.replace(prior) == null);
    try t.expect(slot.accepts(prior));
    try t.expect(slot.replace(next) == null);
    const pixels = try allocator.alloc(u8, 4);
    @memset(pixels, 0);
    const raster: Raster = .{ .original = .{ .width = 1, .height = 1 }, .size = .{ .width = 1, .height = 1 }, .pixels = pixels };
    try t.expect(!slot.publish(prior, raster));
    try t.expect(slot.publish(next, raster));
    try t.expect(!slot.accepts(next));
    const received = slot.replace(null) orelse return error.TestExpectedEqual;
    defer received.deinit();
    try t.expectEqual(pixels.ptr, received.pixels.ptr);
    try t.expect(!slot.accepts(next));
}

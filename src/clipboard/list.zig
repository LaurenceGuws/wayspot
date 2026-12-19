//! Metadata and exact restore keys, never clipboard payload bytes.
const std = @import("std");
const sql = @import("sqlite");
const History = @import("history.zig");

/// Fixed request to the existing authenticated watcher endpoint.
pub const request = "history-list-v1";
/// The first browser asks for only one small page.
pub const capacity = 8;
const entry_bytes = 41;
const version = 1;
/// Maximum versioned metadata receipt.
pub const receipt_capacity = 2 + capacity * entry_bytes;

/// One retained copy's metadata, with its exact native identity.
pub const Entry = struct {
    key: History.Key,
    created: i64,
    bytes: i64,
    image: bool,
};

/// One immutable page; the popup never rebinds handles within this page.
pub const Page = struct {
    items: [capacity]Entry = undefined,
    len: usize = 0,

    /// Borrow just the admitted rows.
    pub fn slice(page: *const Page) []const Entry {
        return page.items[0..page.len];
    }
};

/// Use the watcher's own SQLite connection to project metadata at one instant.
pub fn list(history: *const History, now: i64, buffer: *[receipt_capacity]u8) ![]const u8 {
    const stmt = try History.prepare(history.db,
        \\SELECT id,token,pinned,created,bytes,mime='image/png'
        \\FROM copies CROSS JOIN retention
        \\WHERE singleton=1 AND created > ?1-seconds AND bytes > 0
        \\ORDER BY pinned DESC,id DESC LIMIT ?2
    );
    defer History.finalize(stmt);
    try History.check(sql.sqlite3_bind_int64(stmt, 1, now));
    try History.check(sql.sqlite3_bind_int(stmt, 2, capacity));
    var count: u8 = 0;
    while (true) switch (sql.sqlite3_step(stmt)) {
        sql.SQLITE_DONE => break,
        sql.SQLITE_ROW => {
            const token = sql.sqlite3_column_blob(stmt, 1) orelse return error.ClipboardMetadataInvalid;
            if (sql.sqlite3_column_bytes(stmt, 1) != 16 or count >= capacity) return error.ClipboardMetadataInvalid;
            const offset = 2 + @as(usize, count) * entry_bytes;
            const row = buffer[offset..][0..entry_bytes];
            std.mem.writeInt(i64, row[0..8], sql.sqlite3_column_int64(stmt, 0), .little);
            // zig-audit: acknowledge ptr_cast
            // reason: SQLite supplies exactly the 16 token bytes checked above.
            @memcpy(row[8..24], @as(*const [16]u8, @ptrCast(token)));
            std.mem.writeInt(i64, row[24..32], sql.sqlite3_column_int64(stmt, 3), .little);
            std.mem.writeInt(i64, row[32..40], sql.sqlite3_column_int64(stmt, 4), .little);
            row[40] = @as(u8, @intFromBool(sql.sqlite3_column_int(stmt, 2) != 0)) |
                (@as(u8, @intFromBool(sql.sqlite3_column_int(stmt, 5) != 0)) << 1);
            count += 1;
        },
        else => return error.ClipboardMetadataRead,
    };
    buffer[0] = version;
    buffer[1] = count;
    return buffer[0 .. 2 + @as(usize, count) * entry_bytes];
}

/// Copy a complete validated page from a watcher receipt.
pub fn decode(receipt: []const u8) !Page {
    if (receipt.len < 2 or receipt[0] != version) return error.ClipboardMetadataInvalid;
    const count = receipt[1];
    if (count > capacity or receipt.len != 2 + @as(usize, count) * entry_bytes) return error.ClipboardMetadataInvalid;
    var page: Page = .{ .len = count };
    for (page.items[0..count], 0..) |*entry, i| {
        const row = receipt[2 + i * entry_bytes ..][0..entry_bytes];
        const id = std.mem.readInt(i64, row[0..8], .little);
        const created = std.mem.readInt(i64, row[24..32], .little);
        const bytes = std.mem.readInt(i64, row[32..40], .little);
        if (id <= 0 or created < 0 or bytes <= 0 or row[40] > 3) return error.ClipboardMetadataInvalid;
        entry.* = .{ .key = .{ .id = id, .token = row[8..24].*, .pinned = row[40] & 1 != 0 }, .created = created, .bytes = bytes, .image = row[40] & 2 != 0 };
    }
    return page;
}

test "metadata carries no payload and keeps the exact pinned identity" {
    var history = try History.open(":memory:", .{}, 100);
    defer history.deinit();
    try history.begin("text/plain", 100);
    const text = "fixture content never belongs in the receipt";
    try std.testing.expect(try history.append(text));
    try history.finish(100);
    try History.exec(history.db, "UPDATE copies SET pinned=1");
    var buffer: [receipt_capacity]u8 = undefined;
    const bytes = try list(&history, 101, &buffer);
    try std.testing.expect(std.mem.indexOf(u8, bytes, text) == null);
    const page = try decode(bytes);
    try std.testing.expectEqual(1, page.len);
    const entry = page.items[0];
    try std.testing.expect(entry.key.pinned);
    try std.testing.expectEqual(100, entry.created);
    try std.testing.expectEqual(@as(i64, text.len), entry.bytes);
    try std.testing.expectEqual(0, (try decode(try list(&history, 100 + 31 * 86400, &buffer))).len);
}

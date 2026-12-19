//! A bounded history page with display excerpts and exact restore keys.
const std = @import("std");
const sql = @import("sqlite");
const History = @import("history.zig");
const Preview = @import("preview.zig");

/// Fixed request to the existing authenticated watcher endpoint.
pub const request = "history-list-v2";
/// Search extends the watcher protocol without changing the page receipt.
pub const search_tag = "history-search-v1:";
/// A bounded history window at a requested zero-based offset.
pub const window_tag = "history-window-v1:";
/// Offsets beyond the configured retention limit clamp to the last full window.
pub const offset_bytes = 4;
/// Bounded literal needle carried by the watcher and Lua view.
pub const Query = struct {
    bytes: [128]u8 = @splat(0),
    len: u8 = 0,

    /// Admit UTF-8 text without control characters.
    pub fn parse(raw: []const u8) !Query {
        var query: Query = .{};
        if (raw.len > query.bytes.len or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidClipboardQuery;
        for (raw) |byte| if (byte < 32 or byte == 127) return error.InvalidClipboardQuery;
        @memcpy(query.bytes[0..raw.len], raw);
        query.len = @intCast(raw.len);
        return query;
    }

    /// Borrow only the admitted query bytes.
    pub fn text(self: *const Query) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Keep at most two viewports of display metadata, never full payloads.
pub const capacity = 16;
const first_page_capacity = 8;
const window_header = 10;
const excerpt_capacity = 96;
const excerpt_offset = 42;
const entry_bytes = excerpt_offset + excerpt_capacity;
const version = 2;
/// Maximum versioned page receipt.
pub const receipt_capacity = window_header + capacity * entry_bytes;

/// One retained copy's metadata and short display excerpt, with its exact native identity.
pub const Entry = struct {
    key: History.Key,
    created: i64,
    bytes: i64,
    image: bool,
    excerpt_bytes: [excerpt_capacity]u8 = undefined,
    excerpt_len: u8 = 0,

    /// Borrow only the display bytes, never the original paste representation.
    pub fn excerpt(entry: *const Entry) []const u8 {
        return entry.excerpt_bytes[0..entry.excerpt_len];
    }
};

/// One immutable page; the popup never rebinds handles within this page.
pub const Page = struct {
    items: [capacity]Entry = undefined,
    len: usize = 0,
    offset: u32 = 0,
    total: u32 = 0,

    /// Borrow just the admitted rows.
    pub fn slice(page: *const Page) []const Entry {
        return page.items[0..page.len];
    }
};

/// Project one retained page and a short text prefix per row in the same SQLite snapshot.
pub fn list(history: *const History, now: i64, buffer: *[receipt_capacity]u8) ![]const u8 {
    return search(history, now, .{}, buffer);
}

/// Return the newest matches within pinned and recent groups, not just the current page.
pub fn search(history: *const History, now: i64, query: Query, buffer: *[receipt_capacity]u8) ![]const u8 {
    return project(history, now, query, 0, first_page_capacity, false, buffer);
}

/// Return an exact bounded window and its total from one SQLite read snapshot.
pub fn window(history: *const History, now: i64, query: Query, offset: u32, buffer: *[receipt_capacity]u8) ![]const u8 {
    return project(history, now, query, offset, capacity, true, buffer);
}

fn project(history: *const History, now: i64, query: Query, offset: u32, limit: u8, extended: bool, buffer: *[receipt_capacity]u8) ![]const u8 {
    const stmt = try History.prepare(history.db,
        \\WITH eligible AS MATERIALIZED (
        \\  SELECT id,token,pinned,created,bytes,mime,coalesce(recency,id) AS recent
        \\  FROM copies CROSS JOIN retention
        \\  WHERE singleton=1 AND created > ?1-seconds AND bytes > 0
        \\    AND (?4 IS NULL OR EXISTS (
        \\      SELECT 1 FROM search_prefix p WHERE p.copy=copies.id AND instr(p.data,lower(?4))>0
        \\    ))
        \\), bounds AS MATERIALIZED (
        \\  SELECT count(*) AS total, min(?5,max(count(*)-?2,0)) AS first FROM eligible
        \\), page AS MATERIALIZED (
        \\  SELECT * FROM eligible ORDER BY pinned DESC,recent DESC,id DESC LIMIT ?2
        \\  OFFSET (SELECT first FROM bounds)
        \\)
        \\SELECT page.id,token,pinned,created,bytes,mime='image/png',substr(chunks.data,1,?3),bounds.total,bounds.first
        \\FROM bounds LEFT JOIN page ON 1
        \\LEFT JOIN chunks ON chunks.copy=page.id AND chunks.part=0
        \\  AND page.mime IN ('text/plain','text/plain;charset=utf-8','text/plain;charset=UTF-8','UTF8_STRING')
        \\ORDER BY pinned DESC,recent DESC,page.id DESC
    );
    defer History.finalize(stmt);
    try History.check(sql.sqlite3_bind_int64(stmt, 1, now));
    try History.check(sql.sqlite3_bind_int(stmt, 2, limit));
    try History.check(sql.sqlite3_bind_int(stmt, 3, excerpt_capacity - "…".len));
    if (query.len != 0) try History.check(sql.sqlite3_bind_text(stmt, 4, query.text().ptr, query.len, sql.SQLITE_TRANSIENT));
    try History.check(sql.sqlite3_bind_int64(stmt, 5, offset));
    const header: usize = if (extended) window_header else 2;
    var count: u8 = 0;
    var total: u32 = 0;
    var first: u32 = 0;
    while (true) switch (sql.sqlite3_step(stmt)) {
        sql.SQLITE_DONE => break,
        sql.SQLITE_ROW => {
            total = std.math.cast(u32, sql.sqlite3_column_int64(stmt, 7)) orelse return error.ClipboardMetadataInvalid;
            first = std.math.cast(u32, sql.sqlite3_column_int64(stmt, 8)) orelse return error.ClipboardMetadataInvalid;
            if (sql.sqlite3_column_type(stmt, 0) == sql.SQLITE_NULL) break;
            const token = sql.sqlite3_column_blob(stmt, 1) orelse return error.ClipboardMetadataInvalid;
            if (sql.sqlite3_column_bytes(stmt, 1) != 16 or count >= limit) return error.ClipboardMetadataInvalid;
            const row_at = header + @as(usize, count) * entry_bytes;
            const row = buffer[row_at..][0..entry_bytes];
            std.mem.writeInt(i64, row[0..8], sql.sqlite3_column_int64(stmt, 0), .little);
            // zig-audit: acknowledge ptr_cast
            // reason: SQLite supplies exactly the 16 token bytes checked above.
            @memcpy(row[8..24], @as(*const [16]u8, @ptrCast(token)));
            std.mem.writeInt(i64, row[24..32], sql.sqlite3_column_int64(stmt, 3), .little);
            std.mem.writeInt(i64, row[32..40], sql.sqlite3_column_int64(stmt, 4), .little);
            row[40] = @as(u8, @intFromBool(sql.sqlite3_column_int(stmt, 2) != 0)) |
                (@as(u8, @intFromBool(sql.sqlite3_column_int(stmt, 5) != 0)) << 1);
            @memset(row[excerpt_offset..], 0);
            row[41] = 0;
            if (sql.sqlite3_column_blob(stmt, 6)) |data| {
                const len = std.math.cast(usize, sql.sqlite3_column_bytes(stmt, 6)) orelse return error.ClipboardMetadataInvalid;
                const size = sql.sqlite3_column_int64(stmt, 4);
                if (len > excerpt_capacity - "…".len or size < @as(i64, @intCast(len))) return error.ClipboardMetadataInvalid;
                // zig-audit: acknowledge ptr_cast
                // reason: SQLite owns the checked prefix until the next step.
                const source: [*]const u8 = @ptrCast(data);
                row[41] = @intCast(writeExcerpt(source[0..len], row[excerpt_offset..], size > @as(i64, @intCast(len))));
            }
            count += 1;
        },
        else => return error.ClipboardMetadataRead,
    };
    if (first > total or count != @min(limit, total - first)) return error.ClipboardMetadataInvalid;
    buffer[0] = if (extended) version + 1 else version;
    buffer[1] = count;
    if (extended) {
        std.mem.writeInt(u32, buffer[2..6], first, .little);
        std.mem.writeInt(u32, buffer[6..10], total, .little);
    }
    return buffer[0 .. header + @as(usize, count) * entry_bytes];
}

// Collapse line breaks and repeated spacing for the list; the selected preview keeps them.
fn writeExcerpt(source: []const u8, output: []u8, clipped: bool) usize {
    const len = Preview.sanitize(source, output, clipped);
    var written: usize = 0;
    var space = false;
    for (output[0..len]) |byte| {
        if (byte == ' ' or byte == '\n') {
            space = written != 0;
            continue;
        }
        if (space) {
            output[written] = ' ';
            written += 1;
            space = false;
        }
        output[written] = byte;
        written += 1;
    }
    if (clipped and written != 0) {
        @memcpy(output[written..][0.."…".len], "…");
        written += "…".len;
    }
    @memset(output[written..], 0);
    return written;
}

/// Copy a complete validated page from a watcher receipt.
pub fn decode(receipt: []const u8) !Page {
    if (receipt.len < 2) return error.ClipboardMetadataInvalid;
    const extended = receipt[0] == version + 1;
    if (!extended and receipt[0] != version) return error.ClipboardMetadataInvalid;
    const header: usize = if (extended) window_header else 2;
    const count = receipt[1];
    const limit: u8 = if (extended) capacity else first_page_capacity;
    if (count > limit or receipt.len != header + @as(usize, count) * entry_bytes) return error.ClipboardMetadataInvalid;
    const offset = if (extended) std.mem.readInt(u32, receipt[2..6], .little) else 0;
    const total = if (extended) std.mem.readInt(u32, receipt[6..10], .little) else count;
    if (offset > total -| capacity or count != @min(limit, total - offset)) return error.ClipboardMetadataInvalid;
    var page: Page = .{ .len = count, .offset = offset, .total = total };
    for (page.items[0..count], 0..) |*entry, i| {
        const row = receipt[header + i * entry_bytes ..][0..entry_bytes];
        const id = std.mem.readInt(i64, row[0..8], .little);
        const created = std.mem.readInt(i64, row[24..32], .little);
        const bytes = std.mem.readInt(i64, row[32..40], .little);
        if (id <= 0 or created < 0 or bytes <= 0 or row[40] > 3) return error.ClipboardMetadataInvalid;
        const image = row[40] & 2 != 0;
        const len = row[41];
        if (len > excerpt_capacity or (image and len != 0)) return error.ClipboardMetadataInvalid;
        const excerpt = row[excerpt_offset..][0..len];
        if (!std.unicode.utf8ValidateSlice(excerpt)) return error.ClipboardMetadataInvalid;
        for (excerpt) |byte| if (byte < 32 or byte == 127) return error.ClipboardMetadataInvalid;
        entry.* = .{
            .key = .{ .id = id, .token = row[8..24].*, .pinned = row[40] & 1 != 0 },
            .created = created,
            .bytes = bytes,
            .image = image,
            .excerpt_len = len,
        };
        @memcpy(entry.excerpt_bytes[0..len], excerpt);
    }
    return page;
}

test "history rows carry display excerpts and keep exact pinned identity" {
    var history = try History.open(":memory:", .{}, 100);
    defer history.deinit();
    try history.begin("text/plain", 100);
    const text = "  fixture\r\ncontent\t \xff tail  ";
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
    try std.testing.expectEqualStrings("fixture content ? tail", entry.excerpt());
    try std.testing.expectEqual(100, entry.created);
    try std.testing.expectEqual(@as(i64, text.len), entry.bytes);
    try std.testing.expectEqual(0, (try decode(try list(&history, 100 + 31 * 86400, &buffer))).len);
}

test "excerpts are bounded UTF-8, and image rows never include pixel bytes" {
    const t = std.testing;
    var history = try History.open(":memory:", .{}, 100);
    defer history.deinit();
    const content: [excerpt_capacity - 4]u8 = @splat('a');
    try history.begin("UTF8_STRING", 100);
    try t.expect(try history.append(&content));
    try t.expect(try history.append("€ unshown tail"));
    try history.finish(100);
    try history.begin("image/png", 101);
    try t.expect(try history.append("image fixture"));
    try history.finish(101);
    var buffer: [receipt_capacity]u8 = undefined;
    const page = try decode(try list(&history, 102, &buffer));
    try t.expectEqual(2, page.len);
    try t.expect(page.items[0].image);
    try t.expectEqualStrings("", page.items[0].excerpt());
    const excerpt = page.items[1].excerpt();
    try t.expectEqualStrings(&content, excerpt[0..content.len]);
    try t.expectEqualStrings("…", excerpt[content.len..]);
    buffer[2 + 41] = 1;
    try t.expectError(error.ClipboardMetadataInvalid, decode(buffer[0 .. 2 + 2 * entry_bytes]));
}

test "use order is exact, stable across pins, and independent of retention age" {
    const t = std.testing;
    var history = try History.open(":memory:", .{}, 100);
    defer history.deinit();
    for ([_][]const u8{ "first", "second", "pinned" }, 100..) |value, at| {
        try history.begin("text/plain", @intCast(at));
        try t.expect(try history.append(value));
        try history.finish(@intCast(at));
    }
    // An existing database's rows have no use counter yet.
    try History.exec(history.db, "UPDATE copies SET recency=NULL,pinned=(id=3)");
    var buffer: [receipt_capacity]u8 = undefined;
    var page = try decode(try list(&history, 104, &buffer));
    const first = page.items[2].key;
    var stale = first;
    stale.token[0] ^= 1;
    try history.markUsed(stale, 105);
    page = try decode(try list(&history, 105, &buffer));
    try t.expectEqualStrings("second", page.items[1].excerpt());
    try history.markUsed(first, 105);
    page = try decode(try list(&history, 105, &buffer));
    try t.expectEqualStrings("pinned", page.items[0].excerpt());
    try t.expectEqualStrings("first", page.items[1].excerpt());
    try t.expectEqual(100, page.items[1].created);
    try t.expect(History.Key.same(first, page.items[1].key));
    try history.markUsed(first, 105);
    try history.begin("text/plain", 105);
    try t.expect(try history.append("fresh"));
    try history.finish(105);
    page = try decode(try list(&history, 105, &buffer));
    try t.expectEqualStrings("fresh", page.items[1].excerpt());
    try t.expectEqualStrings("first", page.items[2].excerpt());
    try t.expectEqual(4, page.len);
}

test "search crosses the recent page, matches literal text, and respects retention" {
    const t = std.testing;
    var history = try History.open(":memory:", .{ .entries = 30 }, 100);
    defer history.deinit();
    const before_match: [300]u8 = @splat('a');
    const beyond_prefix: [4096]u8 = @splat('b');
    try history.begin("text/plain", 100);
    try t.expect(try history.append(&before_match));
    try t.expect(try history.append(" Payload[7] 100%_ café with 'quotes'"));
    try history.finish(100);
    try history.begin("UTF8_STRING", 101);
    try t.expect(try history.append("pinned payload[7]"));
    try history.finish(101);
    try History.exec(history.db, "UPDATE copies SET pinned=1 WHERE id=2");
    try history.begin("text/plain", 102);
    try t.expect(try history.append(&beyond_prefix));
    try t.expect(try history.append("past search limit payload[7]"));
    try history.finish(102);
    try history.begin("image/png", 103);
    try t.expect(try history.append("no search of png bytes payload[7]"));
    try history.finish(103);
    for (104..114) |clock| {
        var label: [32]u8 = undefined;
        try history.begin("text/plain", @intCast(clock));
        try t.expect(try history.append(try std.fmt.bufPrint(&label, "newer filler {d}", .{clock})));
        try history.finish(@intCast(clock));
    }

    var buffer: [receipt_capacity]u8 = undefined;
    const recent = try decode(try list(&history, 114, &buffer));
    for (recent.slice()) |entry| try t.expect(entry.key.id != 1);
    const by_token = try decode(try search(&history, 114, try Query.parse("PAYLOAD[7]"), &buffer));
    try t.expectEqual(2, by_token.len);
    try t.expect(by_token.items[0].key.pinned);
    try t.expectEqual(1, by_token.items[1].key.id);
    try t.expect(std.mem.indexOf(u8, by_token.items[1].excerpt(), "Payload") == null);

    for ([_][]const u8{ "100%_", "café", "'quotes'" }) |query| {
        const match = try decode(try search(&history, 114, try Query.parse(query), &buffer));
        try t.expectEqual(1, match.len);
        try t.expectEqual(1, match.items[0].key.id);
    }
    try t.expectEqual(0, (try decode(try search(&history, 100 + 31 * 86400, try Query.parse("payload"), &buffer))).len);

    // Legacy history and rollback writers may leave an unprojected copy.
    try History.exec(history.db, "DELETE FROM search_prefix WHERE copy=1");
    try t.expectEqual(1, (try decode(try search(&history, 114, try Query.parse("payload"), &buffer))).len);
    try history.indexPrefix(null);
    try t.expectEqual(2, (try decode(try search(&history, 114, try Query.parse("payload"), &buffer))).len);
    try History.exec(history.db, "DELETE FROM copies WHERE id=1");
    const orphan = try History.prepare(history.db, "SELECT 1 FROM search_prefix WHERE copy=1");
    defer History.finalize(orphan);
    try t.expectEqual(sql.SQLITE_DONE, sql.sqlite3_step(orphan));
    try t.expectError(error.InvalidClipboardQuery, Query.parse("a\x00b"));
    try t.expectError(error.InvalidClipboardQuery, Query.parse("\xff"));
    const long: [129]u8 = @splat('a');
    try t.expectError(error.InvalidClipboardQuery, Query.parse(&long));
}

test "bounded clipboard windows reach old entries and clamp after retention or query changes" {
    const t = std.testing;
    var history = try History.open(":memory:", .{ .entries = 48 }, 100);
    defer history.deinit();
    for (100..140) |at| {
        var label: [48]u8 = undefined;
        try history.begin("text/plain", @intCast(at));
        try t.expect(try history.append(try std.fmt.bufPrint(&label, "Clip {d}{s}", .{ at, if (at % 3 == 0) " needle" else "" })));
        try history.finish(@intCast(at));
    }
    var buffer: [receipt_capacity]u8 = undefined;
    const first = try decode(try window(&history, 140, .{}, 0, &buffer));
    try t.expectEqual(40, first.total);
    try t.expectEqual(capacity, first.len);
    try t.expectEqual(40, first.items[0].key.id);
    const tail = try decode(try window(&history, 140, .{}, 99, &buffer));
    try t.expectEqual(24, tail.offset);
    try t.expectEqual(1, tail.items[tail.len - 1].key.id);
    const filtered = try decode(try window(&history, 140, try Query.parse("needle"), 24, &buffer));
    try t.expectEqual(13, filtered.total);
    try t.expectEqual(0, filtered.offset);
    try t.expectEqual(13, filtered.len);
}

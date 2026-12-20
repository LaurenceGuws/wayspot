//! A bounded, read-only prefix for one exact retained text entry.
const std = @import("std");
const sql = @import("sqlite");
const grapheme = @import("wattle_unicode");
const History = @import("history.zig");

/// A distinct request from restore; it never changes the Wayland selection.
pub const operation: u8 = 2;
/// Maximum original bytes admitted from the first persisted chunk.
pub const capacity = 512;
/// Version and truncation flag followed by display text.
pub const receipt_capacity = 2 + capacity;

/// One safe display prefix, not a paste representation.
pub const Text = struct {
    bytes: [capacity]u8 = undefined,
    len: usize = 0,
    truncated: bool = false,

    /// Borrow the copied presentation bytes.
    pub fn slice(text: *const Text) []const u8 {
        return text.bytes[0..text.len];
    }
};

/// A transient's one preview, tied to its immutable presentation handle.
pub const Result = struct { handle: u64, text: ?Text = null };

/// Serialize only the identity; preview never needs a restore timestamp.
pub fn packet(key: History.Key) [26]u8 {
    var bytes: [26]u8 = undefined;
    bytes[0] = operation;
    bytes[1] = @intFromBool(key.pinned);
    std.mem.writeInt(i64, bytes[2..10], key.id, .little);
    bytes[10..26].* = key.token;
    return bytes;
}

/// Project the first chunk through the watcher's existing SQLite owner.
/// Reject stale generations, expired rows and non-text rather than guessing.
pub fn read(history: *const History, request: []const u8, now: i64, buffer: *[receipt_capacity]u8) ![]const u8 {
    if (request.len != 26 or request[0] != operation or request[1] > 1) return error.ClipboardPreviewInvalid;
    const stmt = try History.prepare(history.db,
        \\SELECT substr(chunks.data,1,?5), copies.bytes
        \\FROM copies JOIN chunks ON chunks.copy=copies.id AND chunks.part=0
        \\CROSS JOIN retention
        \\WHERE singleton=1 AND copies.id=?1 AND token=?2 AND pinned=?3 AND created>?4-seconds
        \\  AND mime IN ('text/plain','text/plain;charset=utf-8','text/plain;charset=UTF-8','UTF8_STRING')
    );
    defer History.finalize(stmt);
    try History.check(sql.sqlite3_bind_int64(stmt, 1, std.mem.readInt(i64, request[2..10], .little)));
    try History.check(sql.sqlite3_bind_blob(stmt, 2, request[10..26].ptr, 16, sql.SQLITE_TRANSIENT));
    try History.check(sql.sqlite3_bind_int(stmt, 3, request[1]));
    try History.check(sql.sqlite3_bind_int64(stmt, 4, now));
    try History.check(sql.sqlite3_bind_int(stmt, 5, capacity));
    switch (sql.sqlite3_step(stmt)) {
        sql.SQLITE_DONE => return error.ClipboardPreviewUnavailable,
        sql.SQLITE_ROW => {},
        else => return error.ClipboardPreviewRead,
    }
    const data = sql.sqlite3_column_blob(stmt, 0) orelse return error.ClipboardPreviewInvalid;
    const len = std.math.cast(usize, sql.sqlite3_column_bytes(stmt, 0)) orelse return error.ClipboardPreviewInvalid;
    const size = sql.sqlite3_column_int64(stmt, 1);
    if (len == 0 or len > capacity or size < @as(i64, @intCast(len))) return error.ClipboardPreviewInvalid;
    // zig-audit: acknowledge ptr_cast
    // reason: SQLite owns the checked blob until this statement is finalized.
    const source: [*]const u8 = @ptrCast(data);
    const clipped = size > @as(i64, @intCast(len));
    const written = sanitize(source[0..len], buffer[2..], clipped);
    buffer[0] = operation;
    buffer[1] = @intFromBool(clipped);
    return buffer[0 .. 2 + written];
}

/// Normalize a bounded payload prefix for display without splitting UTF-8.
pub fn sanitize(input: []const u8, output: []u8, clipped: bool) usize {
    var cursor: usize = 0;
    var written: usize = 0;
    while (cursor < input.len) {
        const b = input[cursor];
        if (b < 128) {
            output[written] = switch (b) {
                '\r', '\n' => '\n',
                0...9, 11...12, 14...31, 127 => ' ',
                else => b,
            };
            cursor += 1;
            if (b == '\r' and cursor < input.len and input[cursor] == '\n') cursor += 1;
            written += 1;
            continue;
        }
        const width = std.unicode.utf8ByteSequenceLength(b) catch 0;
        if (width != 0 and width > input.len - cursor and clipped) break;
        if (width == 0 or width > input.len - cursor or !std.unicode.utf8ValidateSlice(input[cursor..][0..width])) {
            output[written] = '?';
            written += 1;
            cursor += 1;
            continue;
        }
        @memcpy(output[written..][0..width], input[cursor..][0..width]);
        cursor += width;
        written += width;
    }
    return written;
}

/// Fit one sanitized line into a view's byte storage without losing part of
/// a grapheme. The painter separately decides how many pixels actually fit.
pub fn displayLine(line: []const u8, storage: []u8) ![]const u8 {
    if (line.len <= storage.len) return line;
    const suffix = "…";
    if (storage.len < suffix.len) return error.ClipboardPreviewInvalid;
    var clusters = try grapheme.Iterator.init(line);
    var end: usize = 0;
    while (clusters.next()) |cluster| {
        if (cluster.end > storage.len - suffix.len) break;
        end = cluster.end;
    }
    @memcpy(storage[0..end], line[0..end]);
    @memcpy(storage[end..][0..suffix.len], suffix);
    return storage[0 .. end + suffix.len];
}

test "preview line transport never cuts through a combining cluster" {
    const t = std.testing;
    const line = "abcd" ++ "e\u{301}" ++ "wxyz";
    var storage: [9]u8 = undefined;
    try t.expectEqualStrings("abcd…", try displayLine(line, &storage));
    try t.expectEqualStrings("é", try displayLine("é", &storage));
}

/// Validate one bounded preview receipt before admitting it to the view.
pub fn decode(receipt: []const u8) !Text {
    if (receipt.len < 2 or receipt.len > receipt_capacity or receipt[0] != operation or receipt[1] > 1)
        return error.ClipboardPreviewInvalid;
    const content = receipt[2..];
    if (!std.unicode.utf8ValidateSlice(content)) return error.ClipboardPreviewInvalid;
    for (content) |b| if (b < 32 and b != '\n' or b == 127) return error.ClipboardPreviewInvalid;
    var preview: Text = .{ .len = content.len, .truncated = receipt[1] == 1 };
    @memcpy(preview.bytes[0..content.len], content);
    return preview;
}

test "preview reads the exact text row and refuses stale and expired entries" {
    const t = std.testing;
    const List = @import("list.zig");
    var history = try History.open(":memory:", .{}, 100);
    defer history.deinit();
    try history.begin("text/plain", 100);
    try t.expect(try history.append("same\r\nolder\u{0} line\t\xff"));
    try history.finish(100);
    try history.begin("text/plain", 101);
    try t.expect(try history.append("same\nnewer line"));
    try history.finish(101);
    var list_storage: [List.receipt_capacity]u8 = undefined;
    const page = try List.decode(try List.list(&history, 102, &list_storage));
    var buffer: [receipt_capacity]u8 = undefined;
    const older = packet(page.items[1].key);
    const first = try decode(try read(&history, &older, 102, &buffer));
    const second = try decode(try read(&history, &packet(page.items[0].key), 102, &buffer));
    try t.expectEqualStrings("same\nolder  line ?", first.slice());
    try t.expectEqualStrings("same\nnewer line", second.slice());
    try t.expectError(error.ClipboardPreviewUnavailable, read(&history, &older, 100 + 31 * 86400, &buffer));
    try History.exec(history.db, "UPDATE copies SET token=randomblob(16) WHERE id=(SELECT min(id) FROM copies)");
    try t.expectError(error.ClipboardPreviewUnavailable, read(&history, &older, 102, &buffer));
}

test "preview never splits a UTF-8 sequence at the byte limit" {
    var buffer: [capacity]u8 = undefined;
    const len = sanitize("hello \xe2\x80", &buffer, true);
    try std.testing.expectEqualStrings("hello ", buffer[0..len]);
}

//! Exact, bounded text for the history editor. This path does not own selection.
const std = @import("std");
const sql = @import("sqlite");
const History = @import("history.zig");
const List = @import("list.zig");

/// Drafts are smaller than a history chunk and never silently truncated.
pub const capacity = 4096;
/// An exact-byte read, distinct from the display preview.
pub const read_tag: u8 = 6;
/// Insert a separate history row; never replace a row or publish a selection.
pub const save_tag: u8 = 7;
const header_bytes = 26;
/// Largest editor packet sent to the watcher.
pub const request_capacity = header_bytes + capacity;
/// Largest receipt returned by the watcher.
pub const receipt_capacity = @max(1 + capacity, 9 + List.receipt_capacity);

/// Only valid UTF-8, tabs, and line endings are editable; binary controls are not.
pub fn valid(bytes: []const u8) bool {
    if (bytes.len > capacity or !std.unicode.utf8ValidateSlice(bytes)) return false;
    for (bytes) |b| if (b < 32 and b != '\t' and b != '\r' and b != '\n' or b == 127) return false;
    return true;
}

/// Bind the exact editor source to either operation.
pub fn request(tag: u8, key: History.Key) [header_bytes]u8 {
    var bytes: [header_bytes]u8 = undefined;
    bytes[0] = tag;
    bytes[1] = @intFromBool(key.pinned);
    std.mem.writeInt(i64, bytes[2..10], key.id, .little);
    bytes[10..].* = key.token;
    return bytes;
}

/// Read the complete original bytes, without applying display substitutions.
pub fn read(history: *const History, packet: []const u8, now: i64, buffer: *[receipt_capacity]u8) ![]const u8 {
    const content = try readText(history, read_tag, packet, now, buffer[1 .. 1 + capacity]);
    buffer[0] = read_tag;
    return buffer[0 .. 1 + content.len];
}

fn readText(history: *const History, tag: u8, packet: []const u8, now: i64, buffer: []u8) ![]const u8 {
    if (packet.len != header_bytes or packet[0] != tag or packet[1] > 1) return error.ClipboardDraftInvalid;
    const stmt = try History.prepare(history.db,
        \\SELECT copies.bytes, chunks.data
        \\FROM copies CROSS JOIN retention
        \\LEFT JOIN chunks ON chunks.copy=copies.id AND chunks.part=0 AND copies.bytes<=?5
        \\WHERE singleton=1 AND copies.id=?1 AND token=?2 AND pinned=?3 AND created>?4-seconds
        \\  AND mime IN ('text/plain','text/plain;charset=utf-8','text/plain;charset=UTF-8','UTF8_STRING')
    );
    defer History.finalize(stmt);
    try History.check(sql.sqlite3_bind_int64(stmt, 1, std.mem.readInt(i64, packet[2..10], .little)));
    try History.check(sql.sqlite3_bind_blob(stmt, 2, packet[10..26].ptr, 16, sql.SQLITE_TRANSIENT));
    try History.check(sql.sqlite3_bind_int(stmt, 3, packet[1]));
    try History.check(sql.sqlite3_bind_int64(stmt, 4, now));
    try History.check(sql.sqlite3_bind_int(stmt, 5, capacity));
    switch (sql.sqlite3_step(stmt)) {
        sql.SQLITE_DONE => return error.ClipboardEntryChanged,
        sql.SQLITE_ROW => {},
        else => return error.ClipboardDraftRead,
    }
    const size = std.math.cast(usize, sql.sqlite3_column_int64(stmt, 0)) orelse return error.ClipboardDraftInvalid;
    if (size > capacity) return error.ClipboardDraftTooLarge;
    const data = sql.sqlite3_column_blob(stmt, 1) orelse return error.ClipboardDraftInvalid;
    if (size == 0 or size != sql.sqlite3_column_bytes(stmt, 1)) return error.ClipboardDraftInvalid;
    // zig-audit: acknowledge ptr_cast
    // reason: SQLite supplies a bounded blob that remains live until finalize.
    const bytes: [*]const u8 = @ptrCast(data);
    if (!valid(bytes[0..size])) return error.ClipboardDraftInvalid;
    @memcpy(buffer[0..size], bytes[0..size]);
    return buffer[0..size];
}

/// Save new bytes and return the committed page and exact chosen row ID.
/// No replacement, recopy deduplication, or eviction is permitted here.
pub fn save(history: *const History, packet: []const u8, now: i64, buffer: *[receipt_capacity]u8) ![]const u8 {
    if (packet.len <= header_bytes or !valid(packet[header_bytes..])) return error.ClipboardDraftInvalid;
    const bytes = packet[header_bytes..];
    try History.exec(history.db, "BEGIN IMMEDIATE");
    errdefer History.exec(history.db, "ROLLBACK") catch |err| std.log.err("clipboard draft rollback: {t}", .{err});
    var original: [capacity]u8 = undefined;
    defer std.crypto.secureZero(u8, &original);
    const prior = try readText(history, save_tag, packet[0..header_bytes], now, &original);
    const id = if (std.mem.eql(u8, prior, bytes))
        std.mem.readInt(i64, packet[2..10], .little)
    else
        try insert(history, bytes, now);
    var page: [List.receipt_capacity]u8 = undefined;
    const receipt = try List.window(history, now, .{}, 0, &page);
    buffer[0] = save_tag;
    std.mem.writeInt(i64, buffer[1..9], id, .little);
    @memcpy(buffer[9..][0..receipt.len], receipt);
    try History.exec(history.db, "COMMIT");
    return buffer[0 .. 9 + receipt.len];
}

fn insert(history: *const History, bytes: []const u8, now: i64) !i64 {
    if (bytes.len > history.limits.copy_bytes) return error.ClipboardDraftNoRoom;
    // Refuse a full history instead of evicting the original or any other row.
    // The watcher independently prunes expired entries at its normal wake.
    const stmt = try History.prepare(history.db,
        \\INSERT INTO copies(created,mime,bytes,xxh64,token,recency)
        \\SELECT ?1,'text/plain',?2,?3,randomblob(16),max(coalesce(recency,id))+1
        \\FROM copies HAVING count(*)<?4 AND coalesce(sum(bytes),0)<=?5
    );
    defer History.finalize(stmt);
    try History.check(sql.sqlite3_bind_int64(stmt, 1, now));
    try History.check(sql.sqlite3_bind_int64(stmt, 2, @intCast(bytes.len)));
    try History.check(sql.sqlite3_bind_int64(stmt, 3, @bitCast(std.hash.XxHash64.hash(0, bytes))));
    try History.check(sql.sqlite3_bind_int64(stmt, 4, history.limits.entries));
    try History.check(sql.sqlite3_bind_int64(stmt, 5, history.limits.total_bytes - @as(i64, @intCast(bytes.len))));
    if (sql.sqlite3_step(stmt) != sql.SQLITE_DONE) return error.ClipboardDraftWrite;
    if (sql.sqlite3_changes(history.db) != 1) return error.ClipboardDraftNoRoom;
    const id = sql.sqlite3_last_insert_rowid(history.db);
    const chunk = try History.prepare(history.db, "INSERT INTO chunks(copy,part,data) VALUES(?1,0,?2)");
    defer History.finalize(chunk);
    try History.check(sql.sqlite3_bind_int64(chunk, 1, id));
    try History.check(sql.sqlite3_bind_blob(chunk, 2, bytes.ptr, @intCast(bytes.len), sql.SQLITE_TRANSIENT));
    if (sql.sqlite3_step(chunk) != sql.SQLITE_DONE) return error.ClipboardDraftWrite;
    try history.indexPrefix(id);
    return id;
}

test "exact draft, unchanged save, duplicate target and full history preserve existing rows" {
    const t = std.testing;
    var history = try History.open(":memory:", .{ .entries = 3 }, 100);
    defer history.deinit();
    const old = "tab\tcrlf\r\n".* ++ @as([600]u8, @splat('x')) ++ "tail".*;
    const edited = "other\tentry\r\n";
    for ([_][]const u8{ &old, edited }) |value| {
        try history.begin("text/plain", 100);
        try t.expect(try history.append(value));
        try history.finish(100);
    }
    var listing: [List.receipt_capacity]u8 = undefined;
    const before = try List.decode(try List.list(&history, 101, &listing));
    const key = before.items[1].key;
    const other = before.items[0].key;
    var buffer: [receipt_capacity]u8 = undefined;
    try t.expectEqualStrings(&old, (try read(&history, &request(read_tag, key), 101, &buffer))[1..]);
    const unchanged = try save(&history, &(request(save_tag, key) ++ old), 101, &buffer);
    try t.expectEqual(key.id, std.mem.readInt(i64, unchanged[1..9], .little));
    const saved = try save(&history, &(request(save_tag, key) ++ edited.*), 101, &buffer);
    const page = try List.decode(saved[9..]);
    try t.expectEqual(3, page.len);
    try t.expect(page.items[1].key.same(other) and page.items[2].key.same(key));
    try t.expectEqualStrings(edited, (try read(&history, &request(read_tag, page.items[0].key), 101, &buffer))[1..]);
    try t.expectError(error.ClipboardDraftNoRoom, save(&history, &(request(save_tag, key) ++ "no space".*), 101, &buffer));
    try t.expectEqualStrings(&old, (try read(&history, &request(read_tag, key), 101, &buffer))[1..]);
    try History.exec(history.db, "UPDATE copies SET token=randomblob(16)");
    try t.expectError(error.ClipboardEntryChanged, save(&history, &(request(save_tag, key) ++ edited.*), 101, &buffer));
    try t.expectEqual(3, (try List.decode(try List.list(&history, 101, &listing))).len);
}

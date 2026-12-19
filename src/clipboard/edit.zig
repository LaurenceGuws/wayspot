//! Edit only the exact retained history row; never publish a Wayland selection.
const std = @import("std");
const sql = @import("sqlite");
const History = @import("history.zig");
const List = @import("list.zig");

/// Operation tags on the existing watcher endpoint, separate from restore and preview.
pub const Kind = enum(u8) { pin = 3, unpin = 4, remove = 5 };

/// Encode one mutation with the exact previously observed entry identity.
pub fn packet(kind: Kind, key: History.Key) [26]u8 {
    var bytes: [26]u8 = undefined;
    bytes[0] = @backingInt(kind);
    bytes[1] = @intFromBool(key.pinned);
    std.mem.writeInt(i64, bytes[2..10], key.id, .little);
    bytes[10..].* = key.token;
    return bytes;
}

/// Admit only history mutation tags; other requests have their own decoders.
pub fn kindOf(tag: u8) ?Kind {
    return switch (tag) {
        @backingInt(Kind.pin) => .pin,
        @backingInt(Kind.unpin) => .unpin,
        @backingInt(Kind.remove) => .remove,
        else => null,
    };
}

/// Run on the watcher, between transfers. Return the reordered page from the
/// same transaction so the UI never guesses at the result or another row's ID.
pub fn apply(history: *const History, kind: Kind, request: []const u8, now: i64, buffer: *[List.receipt_capacity]u8) ![]const u8 {
    if (request.len != 26 or request[0] != @backingInt(kind) or request[1] > 1) return error.ClipboardEditInvalid;
    if ((kind == .pin and request[1] != 0) or (kind == .unpin and request[1] != 1)) return error.ClipboardEditInvalid;
    try History.exec(history.db, "BEGIN IMMEDIATE");
    errdefer History.exec(history.db, "ROLLBACK") catch |err| std.log.err("clipboard edit rollback: {t}", .{err});
    {
        // Rotate the token for pin changes too: a pre-pin handle cannot regain
        // authority later through a pin -> unpin cycle.
        const exact = " WHERE id=?1 AND token=?2 AND pinned=?3 AND created>?4-(SELECT seconds FROM retention WHERE singleton=1)";
        const stmt = try History.prepare(history.db, switch (kind) {
            .pin => "UPDATE copies SET pinned=1,token=randomblob(16)" ++ exact,
            .unpin => "UPDATE copies SET pinned=0,token=randomblob(16)" ++ exact,
            .remove => "DELETE FROM copies" ++ exact,
        });
        defer History.finalize(stmt);
        try History.check(sql.sqlite3_bind_int64(stmt, 1, std.mem.readInt(i64, request[2..10], .little)));
        try History.check(sql.sqlite3_bind_blob(stmt, 2, request[10..26].ptr, 16, sql.SQLITE_TRANSIENT));
        try History.check(sql.sqlite3_bind_int(stmt, 3, request[1]));
        try History.check(sql.sqlite3_bind_int64(stmt, 4, now));
        if (sql.sqlite3_step(stmt) != sql.SQLITE_DONE) return error.ClipboardEditFailed;
        if (sql.sqlite3_changes(history.db) != 1) return error.ClipboardEntryChanged;
    }
    const result = try List.window(history, now, .{}, 0, buffer);
    try History.exec(history.db, "COMMIT");
    return result;
}

test "pin orders the exact row first, unpin rotates identity, remove cascades" {
    const t = std.testing;
    var history = try History.open(":memory:", .{}, 100);
    defer history.deinit();
    for ([_][]const u8{ "older", "newer" }, 100..) |value, at| {
        try history.begin("text/plain", @intCast(at));
        try t.expect(try history.append(value));
        try history.finish(@intCast(at));
    }
    var buffer: [List.receipt_capacity]u8 = undefined;
    var page = try List.decode(try List.list(&history, 102, &buffer));
    const original = page.items[1].key;
    page = try List.decode(try apply(&history, .pin, &packet(.pin, original), 102, &buffer));
    try t.expectEqualStrings("older", page.items[0].excerpt());
    try t.expect(page.items[0].key.pinned);
    const pinned = page.items[0].key;
    try t.expectError(error.ClipboardEntryChanged, apply(&history, .remove, &packet(.remove, original), 102, &buffer));
    page = try List.decode(try apply(&history, .unpin, &packet(.unpin, pinned), 102, &buffer));
    try t.expectEqualStrings("newer", page.items[0].excerpt());
    try t.expectEqual(original.id, page.items[1].key.id);
    try t.expect(!page.items[1].key.pinned);
    try t.expectError(error.ClipboardEntryChanged, apply(&history, .remove, &packet(.remove, original), 102, &buffer));
    try t.expectError(error.ClipboardEntryChanged, apply(&history, .remove, &packet(.remove, page.items[1].key), 102 + 31 * 86400, &buffer));
    page = try List.decode(try apply(&history, .remove, &packet(.remove, page.items[1].key), 102, &buffer));
    try t.expectEqual(1, page.len);
    const count = try History.prepare(history.db, "SELECT count(*) FROM chunks");
    defer History.finalize(count);
    try t.expectEqual(sql.SQLITE_ROW, sql.sqlite3_step(count));
    try t.expectEqual(1, sql.sqlite3_column_int(count, 0));
}

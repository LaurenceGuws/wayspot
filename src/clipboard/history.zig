//! One SQLite transaction per offer. Only EOF makes a copy visible.
//! A transfer uses fixed-size chunks even when the producer writes one byte at a time.
const std = @import("std");
const sql = @import("sqlite");
const Self = @This();

/// Limits count complete retained payloads. SQLite pages and journals are additional.
pub const Limits = struct {
    total_bytes: i64 = 2 * 1024 * 1024 * 1024,
    copy_bytes: i64 = 128 * 1024 * 1024,
    entries: u32 = 2000,
    days: u32 = 30,

    fn validate(l: Limits) !void {
        if (l.copy_bytes <= 0 or l.copy_bytes > l.total_bytes or l.entries == 0 or l.days == 0)
            return error.InvalidClipboardLimits;
    }
};

db: *sql.sqlite3,
limits: Limits,
insert: *sql.sqlite3_stmt,
bytes: i64 = 0,
used: usize = 0,
chunk: [64 * 1024]u8 = undefined,
oversized: u64 = 0,

fn check(rc: c_int) !void {
    if (rc != sql.SQLITE_OK) return error.ClipboardDatabase;
}

fn exec(db: *sql.sqlite3, query: [:0]const u8) !void {
    try check(sql.sqlite3_exec(db, query, null, null, null));
}

fn prepare(db: *sql.sqlite3, query: [:0]const u8) !*sql.sqlite3_stmt {
    var stmt: ?*sql.sqlite3_stmt = null;
    try check(sql.sqlite3_prepare_v2(db, query, -1, &stmt, null));
    return stmt orelse error.EmptyStatement;
}

fn finalize(stmt: *sql.sqlite3_stmt) void {
    // zig-audit: acknowledge discard
    // reason: Every statement checks its own step result before destruction.
    _ = sql.sqlite3_finalize(stmt);
}

fn close(db: *sql.sqlite3) void {
    if (sql.sqlite3_close(db) != sql.SQLITE_OK) std.log.err("clipboard database busy at close", .{});
}

/// The caller supplies a private database path and real time in Unix seconds.
pub fn open(path: [:0]const u8, limits: Limits, now: i64) !Self {
    try limits.validate();
    var handle: ?*sql.sqlite3 = null;
    const rc = sql.sqlite3_open_v2(path, &handle, sql.SQLITE_OPEN_READWRITE | sql.SQLITE_OPEN_CREATE | sql.SQLITE_OPEN_NOFOLLOW, null);
    const db = handle orelse return error.ClipboardDatabase;
    errdefer close(db);
    try check(rc);
    try exec(db,
        \\PRAGMA trusted_schema=OFF;
        \\PRAGMA foreign_keys=ON;
        \\PRAGMA secure_delete=ON;
        \\PRAGMA mmap_size=0;
        \\PRAGMA cache_size=-1024;
        \\CREATE TABLE IF NOT EXISTS copies(id INTEGER PRIMARY KEY,created INTEGER NOT NULL,mime TEXT NOT NULL,bytes INTEGER NOT NULL);
        \\CREATE TABLE IF NOT EXISTS chunks(copy INTEGER NOT NULL REFERENCES copies(id) ON DELETE CASCADE,
        \\  part INTEGER NOT NULL,data BLOB NOT NULL,PRIMARY KEY(copy,part)) WITHOUT ROWID;
    );
    const insert = try prepare(db, "INSERT INTO chunks VALUES((SELECT max(id) FROM copies),?1,?2)");
    errdefer finalize(insert);
    var self: Self = .{ .db = db, .limits = limits, .insert = insert };
    try self.prune(now);
    return self;
}

/// Rolls back incomplete transfers even on disconnect.
pub fn deinit(self: *Self) void {
    finalize(self.insert);
    close(self.db);
    std.crypto.secureZero(u8, &self.chunk);
}

/// Delete oldest entries until all three retention bounds hold, even after a restart.
pub fn prune(self: *Self, now: i64) !void {
    const stmt = try prepare(self.db,
        \\DELETE FROM copies WHERE created <= ?1 OR id IN (
        \\ SELECT id FROM (
        \\   SELECT id,row_number() OVER w AS n,sum(bytes) OVER w AS total
        \\   FROM copies WHERE created > ?1 WINDOW w AS (ORDER BY id DESC)
        \\ ) WHERE n > ?2 OR total > ?3);
    );
    defer finalize(stmt);
    try check(sql.sqlite3_bind_int64(stmt, 1, now -| @as(i64, self.limits.days) * 86400));
    try check(sql.sqlite3_bind_int64(stmt, 2, self.limits.entries));
    try check(sql.sqlite3_bind_int64(stmt, 3, self.limits.total_bytes));
    if (sql.sqlite3_step(stmt) != sql.SQLITE_DONE) return error.ClipboardPruneFailed;
}

/// Wake at the oldest expiry, rechecking wall time at least hourly.
pub fn expiryDelay(self: *Self, now: i64) !i64 {
    const stmt = try prepare(self.db, "SELECT min(created) FROM copies");
    defer finalize(stmt);
    if (sql.sqlite3_step(stmt) != sql.SQLITE_ROW) return error.ClipboardExpiryFailed;
    if (sql.sqlite3_column_type(stmt, 0) == sql.SQLITE_NULL) return 3600;
    const oldest = sql.sqlite3_column_int64(stmt, 0);
    const expiry = oldest +| @as(i64, self.limits.days) * 86400;
    return std.math.clamp(expiry -| now, 0, 3600);
}

/// Begin only after MIME and sensitivity admission.
pub fn begin(self: *Self, mime: [:0]const u8, now: i64) !void {
    try exec(self.db, "BEGIN IMMEDIATE");
    errdefer self.cancel() catch |err| std.log.err("clipboard rollback failed: {s}", .{@errorName(err)});
    const stmt = try prepare(self.db, "INSERT INTO copies(created,mime,bytes) VALUES(?1,?2,0)");
    defer finalize(stmt);
    try check(sql.sqlite3_bind_int64(stmt, 1, now));
    try check(sql.sqlite3_bind_text(stmt, 2, mime.ptr, -1, null));
    if (sql.sqlite3_step(stmt) != sql.SQLITE_DONE) return error.ClipboardInsertFailed;
    self.bytes = 0;
    self.used = 0;
}

/// Abandon the entire transfer including chunks already spilled to disk.
pub fn cancel(self: *Self) !void {
    std.crypto.secureZero(u8, self.chunk[0..self.used]);
    self.used = 0;
    if (sql.sqlite3_get_autocommit(self.db) == 0) try exec(self.db, "ROLLBACK");
}

fn flush(self: *Self) !void {
    std.debug.assert(self.used > 0);
    const offset = self.bytes - @as(i64, @intCast(self.used));
    try check(sql.sqlite3_bind_int64(self.insert, 1, @divExact(offset, self.chunk.len)));
    try check(sql.sqlite3_bind_blob(self.insert, 2, &self.chunk, @intCast(self.used), null));
    const result = sql.sqlite3_step(self.insert);
    const reset = sql.sqlite3_reset(self.insert);
    try check(sql.sqlite3_clear_bindings(self.insert));
    try check(reset);
    if (result != sql.SQLITE_DONE) return error.ClipboardWriteFailed;
    std.crypto.secureZero(u8, self.chunk[0..self.used]);
    self.used = 0;
}

/// False means the entire copy was skipped. The owner closes its reader once.
pub fn append(self: *Self, data: []const u8) !bool {
    if (data.len > self.limits.copy_bytes - self.bytes) {
        self.oversized +|= 1;
        try self.cancel();
        return false;
    }
    var remaining = data;
    while (remaining.len > 0) {
        const n = @min(self.chunk.len - self.used, remaining.len);
        @memcpy(self.chunk[self.used..][0..n], remaining[0..n]);
        self.used += n;
        self.bytes += @intCast(n);
        remaining = remaining[n..];
        if (self.used == self.chunk.len) try self.flush();
    }
    return true;
}

/// Commit payload, metadata and evictions together. Empty selections add nothing.
pub fn finish(self: *Self, now: i64) !void {
    if (self.bytes == 0) return self.cancel();
    if (self.used > 0) try self.flush();
    const stmt = try prepare(self.db, "UPDATE copies SET bytes=?1 WHERE id=(SELECT max(id) FROM copies)");
    defer finalize(stmt);
    try check(sql.sqlite3_bind_int64(stmt, 1, self.bytes));
    if (sql.sqlite3_step(stmt) != sql.SQLITE_DONE) return error.ClipboardUpdateFailed;
    try self.prune(now);
    try exec(self.db, "COMMIT");
}

fn expectRows(self: *Self, count: i64, bytes: i64, oldest: i64) !void {
    const stmt = try prepare(self.db, "SELECT count(*),sum(bytes),min(created),(SELECT sum(length(data)) FROM chunks) FROM copies");
    defer finalize(stmt);
    try std.testing.expectEqual(sql.SQLITE_ROW, sql.sqlite3_step(stmt));
    for ([_]i64{ count, bytes, oldest, bytes }, 0..) |want, index|
        try std.testing.expectEqual(want, sql.sqlite3_column_int64(stmt, @intCast(index)));
}

test "clipboard exact limit, overflow after spill, cancellation and recovery" {
    const limits: Limits = .{};
    try std.testing.expectEqual(2147483648, limits.total_bytes);
    try std.testing.expectEqual(134217728, limits.copy_bytes);
    try std.testing.expectEqual(2000, limits.entries);
    try std.testing.expectEqual(30, limits.days);
    try std.testing.expectError(error.InvalidClipboardLimits, open(":memory:", .{ .total_bytes = 1 }, 0));
    var h = try open(":memory:", .{ .copy_bytes = 65537 }, 1);
    defer h.deinit();
    const buf: [65536]u8 = @splat(0x42);
    for (0..3) |i| {
        try h.begin("image/png", 1);
        try std.testing.expect(try h.append(&buf));
        try std.testing.expect(try h.append("x"));
        if (i == 0) try h.finish(1) else if (i == 1) try std.testing.expect(!try h.append("!")) else try h.cancel();
        try h.expectRows(1, 65537, 1);
    }
    try std.testing.expectEqual(1, h.oversized);
    try h.begin("text/plain", 2);
    try std.testing.expect(try h.append("ok"));
    try h.finish(2);
    try h.expectRows(2, 65539, 1);
}

test "clipboard evicts by count, payload bytes and exact age" {
    var h = try open(":memory:", .{ .entries = 2, .total_bytes = 6, .copy_bytes = 6, .days = 1 }, 0);
    defer h.deinit();
    for ([_][]const u8{ "a", "bb", "ccc", "dddd" }, 1..) |data, t| {
        try h.begin("text/plain", @intCast(t));
        try std.testing.expect(try h.append(data));
        try h.finish(@intCast(t));
        if (t == 3) try h.expectRows(2, 5, 2);
    }
    try h.expectRows(1, 4, 4);
    try std.testing.expectEqual(1, try h.expiryDelay(86403));
    try h.prune(86403);
    try h.expectRows(1, 4, 4);
    try h.prune(86404);
    try h.expectRows(0, 0, 0);
}

test "clipboard default count and age bounds survive a full history" {
    var h = try open(":memory:", .{}, 0);
    defer h.deinit();
    try exec(h.db,
        \\WITH RECURSIVE seq(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM seq WHERE i<2000)
        \\INSERT INTO copies SELECT i,i,'text/plain',1 FROM seq;
        \\INSERT INTO chunks SELECT id,0,x'61' FROM copies;
    );
    try h.begin("text/plain", 2001);
    try std.testing.expect(try h.append("b"));
    try h.finish(2001);
    try h.expectRows(2000, 2000, 2);
    try h.prune(30 * 86400 + 2);
    try h.expectRows(1999, 1999, 3);
    try h.prune(30 * 86400 + 2001);
    try h.expectRows(0, 0, 0);
}

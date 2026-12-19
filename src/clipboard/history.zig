//! One SQLite transaction per offer. Only EOF makes a copy visible.
//! A transfer uses fixed-size chunks even when the producer writes one byte at a time.
const std = @import("std");
const sql = @import("sqlite");
const Self = @This();

const Token = [16]u8;

/// Identity includes the generation because SQLite can reuse deleted row IDs.
pub const Key = struct {
    id: i64,
    token: Token,
    pinned: bool,

    /// Compare the exact entry seen by the user.
    pub fn same(a: Key, b: Key) bool {
        return a.id == b.id and a.pinned == b.pinned and std.mem.eql(u8, &a.token, &b.token);
    }
};

/// Limits count complete retained payloads. SQLite pages and journals are additional.
pub const Limits = struct {
    total_bytes: i64 = 2 * 1024 * 1024 * 1024,
    copy_bytes: i64 = 128 * 1024 * 1024,
    entries: u32 = 2000,
    days: u32 = 30,

    /// Reject invalid bounds before starting either kind of watcher.
    pub fn validate(l: Limits) !void {
        if (l.copy_bytes <= 0 or l.copy_bytes > l.total_bytes or l.entries == 0 or l.days == 0)
            return error.InvalidClipboardLimits;
    }
};

db: *sql.sqlite3,
limits: Limits,
insert: *sql.sqlite3_stmt,
id: i64 = 0,
hash: std.hash.XxHash64 = .init(0),
bytes: i64 = 0,
used: usize = 0,
chunk: [64 * 1024]u8 = undefined,
oversized: u64 = 0,

/// Translate SQLite status without including any user data.
pub fn check(rc: c_int) !void {
    if (rc != sql.SQLITE_OK) return error.ClipboardDatabase;
}

/// Execute fixed transaction and schema statements.
pub fn exec(db: *sql.sqlite3, query: [:0]const u8) !void {
    try check(sql.sqlite3_exec(db, query, null, null, null));
}

/// Prepare a single owned statement for either history connection.
pub fn prepare(db: *sql.sqlite3, query: [:0]const u8) !*sql.sqlite3_stmt {
    var stmt: ?*sql.sqlite3_stmt = null;
    try check(sql.sqlite3_prepare_v2(db, query, -1, &stmt, null));
    return stmt orelse error.EmptyStatement;
}

/// Release a prepared statement after its result was checked.
pub fn finalize(stmt: *sql.sqlite3_stmt) void {
    // zig-audit: acknowledge discard
    // reason: Every statement checks its own step result before destruction.
    _ = sql.sqlite3_finalize(stmt);
}

/// Close a history connection after releasing all statements.
pub fn close(db: *sql.sqlite3) void {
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
    // Let a short picker read finish before dropping a capture on contention.
    try check(sql.sqlite3_busy_timeout(db, 150));
    try exec(db,
        \\PRAGMA trusted_schema=OFF;
        \\PRAGMA foreign_keys=ON;
        \\PRAGMA secure_delete=ON;
        \\PRAGMA mmap_size=0;
        \\PRAGMA cache_size=-1024;
        \\CREATE TABLE IF NOT EXISTS copies(id INTEGER PRIMARY KEY,created INTEGER NOT NULL,mime TEXT NOT NULL,bytes INTEGER NOT NULL,xxh64 INTEGER);
        \\CREATE TABLE IF NOT EXISTS chunks(copy INTEGER NOT NULL REFERENCES copies(id) ON DELETE CASCADE,
        \\  part INTEGER NOT NULL,data BLOB NOT NULL,PRIMARY KEY(copy,part)) WITHOUT ROWID;
    );
    // Existing trial rows have no fingerprint. Compare those exactly until
    // they expire or are recopied, without reading the entire database at startup.
    {
        const column = try prepare(db, "SELECT 1 FROM pragma_table_info('copies') WHERE name='xxh64'");
        defer finalize(column);
        switch (sql.sqlite3_step(column)) {
            sql.SQLITE_ROW => {},
            sql.SQLITE_DONE => try exec(db, "ALTER TABLE copies ADD COLUMN xxh64 INTEGER"),
            else => return error.ClipboardSchemaFailed,
        }
    }
    // Upgrade only on watcher startup. A picker must never create history.
    try exec(db, "BEGIN IMMEDIATE");
    {
        const column = try prepare(db, "SELECT 1 FROM pragma_table_info('copies') WHERE name='token'");
        defer finalize(column);
        switch (sql.sqlite3_step(column)) {
            sql.SQLITE_ROW => {},
            sql.SQLITE_DONE => try exec(db,
                \\ALTER TABLE copies ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0;
                \\ALTER TABLE copies ADD COLUMN token BLOB;
                \\UPDATE copies SET token=randomblob(16);
                \\CREATE TABLE retention(singleton INTEGER PRIMARY KEY CHECK(singleton=1), seconds INTEGER NOT NULL);
            ),
            else => return error.ClipboardSchemaFailed,
        }
    }
    {
        const column = try prepare(db, "SELECT 1 FROM pragma_table_info('copies') WHERE name='recency'");
        defer finalize(column);
        switch (sql.sqlite3_step(column)) {
            sql.SQLITE_ROW => {},
            sql.SQLITE_DONE => try exec(db, "ALTER TABLE copies ADD COLUMN recency INTEGER"),
            else => return error.ClipboardSchemaFailed,
        }
    }
    try exec(db, "CREATE TABLE IF NOT EXISTS search_prefix(copy INTEGER PRIMARY KEY REFERENCES copies(id) ON DELETE CASCADE, data TEXT NOT NULL)");
    const policy = try prepare(db, "INSERT OR REPLACE INTO retention VALUES(1,?1)");
    defer finalize(policy);
    try check(sql.sqlite3_bind_int64(policy, 1, @as(i64, limits.days) * 86400));
    if (sql.sqlite3_step(policy) != sql.SQLITE_DONE) return error.ClipboardSchemaFailed;
    const insert = try prepare(db, "INSERT INTO chunks VALUES(?1,?2,?3)");
    errdefer finalize(insert);
    var self: Self = .{ .db = db, .limits = limits, .insert = insert };
    try self.prune(now);
    // Also fill gaps left by a rollback writer; never reread projected payloads.
    try self.indexPrefix(null);
    try exec(db, "COMMIT");
    return self;
}

/// Index a bounded text prefix in the same transaction as the copy.
/// A null ID fills only missing prefixes for retained history on startup.
pub fn indexPrefix(self: *const Self, id: ?i64) !void {
    const stmt = try prepare(self.db,
        \\INSERT INTO search_prefix(copy,data)
        \\SELECT c.id,lower(CAST(substr(k.data,1,4096) AS TEXT))
        \\FROM copies c JOIN chunks k ON k.copy=c.id AND k.part=0
        \\WHERE c.id BETWEEN coalesce(?1,1) AND coalesce(?1,9223372036854775807) AND c.bytes>0
        \\  AND c.mime IN ('text/plain','text/plain;charset=utf-8','text/plain;charset=UTF-8','UTF8_STRING')
        \\  AND NOT EXISTS (SELECT 1 FROM search_prefix p WHERE p.copy=c.id)
    );
    defer finalize(stmt);
    if (id) |copy| try check(sql.sqlite3_bind_int64(stmt, 1, copy));
    if (sql.sqlite3_step(stmt) != sql.SQLITE_DONE) return error.ClipboardUpdateFailed;
}

/// Rolls back incomplete transfers even on disconnect.
pub fn deinit(self: *Self) void {
    finalize(self.insert);
    close(self.db);
    std.crypto.secureZero(u8, &self.chunk);
    std.crypto.secureZero(u8, std.mem.asBytes(&self.hash));
}

/// Expire both groups. Keep newest pins first, then newest ordinary entries.
/// Even pins can be evicted if the operator tightens the limits.
pub fn prune(self: *Self, now: i64) !void {
    const stmt = try prepare(self.db,
        \\DELETE FROM copies WHERE created <= ?1 OR id IN (
        \\ SELECT id FROM (
        \\   SELECT id,row_number() OVER w AS n,sum(bytes) OVER w AS total
        \\   FROM copies WHERE created > ?1 WINDOW w AS (ORDER BY pinned DESC,id DESC)
        \\ ) WHERE n > ?2 OR total > ?3);
    );
    defer finalize(stmt);
    try check(sql.sqlite3_bind_int64(stmt, 1, now -| @as(i64, self.limits.days) * 86400));
    try check(sql.sqlite3_bind_int64(stmt, 2, self.limits.entries));
    try check(sql.sqlite3_bind_int64(stmt, 3, self.limits.total_bytes));
    if (sql.sqlite3_step(stmt) != sql.SQLITE_DONE) return error.ClipboardPruneFailed;
}

// Older databases start in insertion order. Both capture and an acknowledged
// restore advance the same order, independent of clocks and retention age.
const next_recency = "(SELECT max(coalesce(recency,id))+1 FROM copies)";

/// Promote the exact echoed restore without touching its age, pin, or bytes.
pub fn markUsed(self: *Self, key: Key, now: i64) !void {
    const stmt = try prepare(self.db, "UPDATE copies SET recency=" ++ next_recency ++
        " WHERE id=?1 AND token=?2 AND pinned=?3 AND created>?4-(SELECT seconds FROM retention WHERE singleton=1)");
    defer finalize(stmt);
    try check(sql.sqlite3_bind_int64(stmt, 1, key.id));
    try check(sql.sqlite3_bind_blob(stmt, 2, &key.token, key.token.len, sql.SQLITE_TRANSIENT));
    try check(sql.sqlite3_bind_int(stmt, 3, @intFromBool(key.pinned)));
    try check(sql.sqlite3_bind_int64(stmt, 4, now));
    if (sql.sqlite3_step(stmt) != sql.SQLITE_DONE) return error.ClipboardUpdateFailed;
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
    const stmt = try prepare(self.db, "INSERT INTO copies(created,mime,bytes,token) VALUES(?1,?2,0,randomblob(16))");
    defer finalize(stmt);
    try check(sql.sqlite3_bind_int64(stmt, 1, now));
    try check(sql.sqlite3_bind_text(stmt, 2, mime.ptr, -1, null));
    if (sql.sqlite3_step(stmt) != sql.SQLITE_DONE) return error.ClipboardInsertFailed;
    self.id = sql.sqlite3_last_insert_rowid(self.db);
    self.hash = .init(0);
    self.bytes = 0;
    self.used = 0;
}

/// Abandon the entire transfer including chunks already spilled to disk.
pub fn cancel(self: *Self) !void {
    std.crypto.secureZero(u8, self.chunk[0..self.used]);
    std.crypto.secureZero(u8, std.mem.asBytes(&self.hash));
    self.used = 0;
    if (sql.sqlite3_get_autocommit(self.db) == 0) try exec(self.db, "ROLLBACK");
}

fn flush(self: *Self) !void {
    std.debug.assert(self.used > 0);
    const offset = self.bytes - @as(i64, @intCast(self.used));
    try check(sql.sqlite3_bind_int64(self.insert, 1, self.id));
    try check(sql.sqlite3_bind_int64(self.insert, 2, @divExact(offset, self.chunk.len)));
    try check(sql.sqlite3_bind_blob(self.insert, 3, &self.chunk, @intCast(self.used), null));
    const result = sql.sqlite3_step(self.insert);
    const reset = sql.sqlite3_reset(self.insert);
    try check(sql.sqlite3_clear_bindings(self.insert));
    try check(reset);
    if (result != sql.SQLITE_DONE) return error.ClipboardWriteFailed;
    self.hash.update(self.chunk[0..self.used]);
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
    // Filter by size and hash before touching blobs. Only identical bytes
    // qualify, even on a collision. Promote before eviction and preserve age.
    const fingerprint: i64 = @bitCast(self.hash.final());
    std.crypto.secureZero(u8, std.mem.asBytes(&self.hash));
    const repeats = try prepare(self.db,
        \\DELETE FROM copies AS old
        \\ WHERE old.id != ?1 AND old.bytes = ?2 AND old.created > ?3
        \\   AND (old.xxh64 IS NULL OR old.xxh64 = ?4)
        \\   AND old.mime = (SELECT mime FROM copies WHERE id = ?1)
        \\   AND NOT EXISTS (
        \\     SELECT 1 FROM chunks AS fresh
        \\     LEFT JOIN chunks AS prior ON prior.copy = old.id AND prior.part = fresh.part
        \\     WHERE fresh.copy = ?1 AND prior.data IS NOT fresh.data
        \\   )
        \\ RETURNING created,pinned;
    );
    defer finalize(repeats);
    try check(sql.sqlite3_bind_int64(repeats, 1, self.id));
    try check(sql.sqlite3_bind_int64(repeats, 2, self.bytes));
    try check(sql.sqlite3_bind_int64(repeats, 3, now -| @as(i64, self.limits.days) * 86400));
    try check(sql.sqlite3_bind_int64(repeats, 4, fingerprint));
    var oldest = now;
    var pinned = false;
    while (true) switch (sql.sqlite3_step(repeats)) {
        sql.SQLITE_ROW => {
            oldest = @min(oldest, sql.sqlite3_column_int64(repeats, 0));
            pinned = pinned or sql.sqlite3_column_int(repeats, 1) != 0;
        },
        sql.SQLITE_DONE => break,
        else => return error.ClipboardComparisonFailed,
    };
    const stmt = try prepare(self.db, "UPDATE copies SET bytes=?1,created=min(created,?2),xxh64=?4,pinned=?5,recency=" ++ next_recency ++ " WHERE id=?3");
    defer finalize(stmt);
    try check(sql.sqlite3_bind_int64(stmt, 1, self.bytes));
    try check(sql.sqlite3_bind_int64(stmt, 2, oldest));
    try check(sql.sqlite3_bind_int64(stmt, 3, self.id));
    try check(sql.sqlite3_bind_int64(stmt, 4, fingerprint));
    try check(sql.sqlite3_bind_int(stmt, 5, @intFromBool(pinned)));
    if (sql.sqlite3_step(stmt) != sql.SQLITE_DONE) return error.ClipboardUpdateFailed;
    try self.indexPrefix(self.id);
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
        \\INSERT INTO copies(id,created,mime,bytes) SELECT i,i,'text/plain',1 FROM seq;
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

test "clipboard repeat promotes exact representation without extending its original lifetime" {
    var h = try open(":memory:", .{ .entries = 3, .days = 1 }, 0);
    defer h.deinit();
    const prefix: [65536]u8 = @splat('a');
    for ([_][]const u8{ "x", "y", "x", "x" }, 1..) |suffix, tick| {
        // Force a collision on the unequal tail and exercise the original
        // trial schema's missing fingerprint on the equal row.
        if (tick == 4) {
            try exec(h.db, "UPDATE copies SET xxh64=(SELECT xxh64 FROM copies WHERE id=1) WHERE id=2");
            try exec(h.db, "UPDATE copies SET xxh64=NULL WHERE id=1");
        }
        try h.begin(if (tick == 3) "image/png" else "text/plain", @intCast(tick));
        try std.testing.expect(try h.append(prefix[0..tick]));
        try std.testing.expect(try h.append(prefix[tick..]));
        try std.testing.expect(try h.append(suffix));
        try h.finish(@intCast(tick));
    }
    try h.expectRows(3, 3 * 65537, 1);
    const stmt = try prepare(h.db, "SELECT id,created FROM copies ORDER BY id");
    defer finalize(stmt);
    for ([_]i64{ 2, 3, 1 }, 2..) |created, id| {
        try std.testing.expectEqual(sql.SQLITE_ROW, sql.sqlite3_step(stmt));
        try std.testing.expectEqual(@as(i64, @intCast(id)), sql.sqlite3_column_int64(stmt, 0));
        try std.testing.expectEqual(created, sql.sqlite3_column_int64(stmt, 1));
    }
    try std.testing.expectEqual(sql.SQLITE_DONE, sql.sqlite3_step(stmt));
    try h.prune(86401);
    try h.expectRows(2, 2 * 65537, 2);
}

test "clipboard failure after duplicate deletion rolls back promotion and permits another copy" {
    var h = try open(":memory:", .{}, 0);
    defer h.deinit();
    try h.begin("text/plain", 1);
    try std.testing.expect(try h.append("first"));
    try h.finish(1);
    try exec(h.db, "CREATE TEMP TRIGGER fail_update BEFORE UPDATE ON copies BEGIN SELECT RAISE(ABORT,'write failure'); END");
    try h.begin("text/plain", 2);
    try std.testing.expect(try h.append("first"));
    try std.testing.expectError(error.ClipboardUpdateFailed, h.finish(2));
    try h.cancel();
    try h.expectRows(1, 5, 1);
    try exec(h.db, "DROP TRIGGER fail_update");
    try h.begin("text/plain", 3);
    try std.testing.expect(try h.append("next"));
    try h.finish(3);
    try h.expectRows(2, 9, 1);
}

test "clipboard SQLite full during chunk write preserves prior history and recovers" {
    var h = try open(":memory:", .{}, 0);
    defer h.deinit();
    try h.begin("text/plain", 1);
    try std.testing.expect(try h.append("prior"));
    try h.finish(1);
    try exec(h.db, "PRAGMA max_page_count=1");
    const chunk: [65536]u8 = @splat('x');
    try h.begin("text/plain", 2);
    try std.testing.expectError(error.ClipboardDatabase, h.append(&chunk));
    try std.testing.expectEqual(sql.SQLITE_FULL, sql.sqlite3_errcode(h.db));
    try h.cancel();
    try h.expectRows(1, 5, 1);
    try exec(h.db, "PRAGMA max_page_count=1000");
    try h.begin("text/plain", 3);
    try std.testing.expect(try h.append(&chunk));
    try h.finish(3);
    try h.expectRows(2, 65541, 1);
}

test "pins outlive ordinary copies under pressure but preserve expiry and obey both limits" {
    var h = try open(":memory:", .{ .entries = 2, .total_bytes = 6, .copy_bytes = 6 }, 0);
    defer h.deinit();
    for ([_][]const u8{ "aa", "b", "cc", "aa", "dddd", "eeeee" }, 1..) |data, t| {
        try h.begin("text/plain", @intCast(t));
        try std.testing.expect(try h.append(data));
        try h.finish(@intCast(t));
        switch (t) {
            1 => try exec(h.db, "UPDATE copies SET pinned=1"),
            3, 4 => try h.expectRows(2, 4, 1),
            5 => try h.expectRows(2, 6, 1),
            6 => try h.expectRows(1, 2, 1),
            else => {},
        }
    }
    try h.prune(30 * 86400 + 1);
    try h.expectRows(0, 0, 0);
    for ([_][]const u8{ "aa", "bbb" }, 1..) |data, t| {
        try h.begin("text/plain", @intCast(t));
        try std.testing.expect(try h.append(data));
        try h.finish(@intCast(t));
    }
    try exec(h.db, "UPDATE copies SET pinned=1");
    h.limits.entries = 1;
    try h.prune(3);
    try h.expectRows(1, 3, 2);
    h.limits.total_bytes = 2;
    h.limits.copy_bytes = 2;
    try h.prune(4);
    try h.expectRows(0, 0, 0);
}

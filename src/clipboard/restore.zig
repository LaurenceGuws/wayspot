//! A restore transfers an exact row identity to the watcher, never payload
//! bytes to the picker. The watcher stages a private anonymous file so later
//! pinning, deletion and expiry cannot change an already published selection.
const std = @import("std");
const linux = std.os.linux;
const sql = @import("sqlite");
const History = @import("history.zig");
const Self = @This();
const wayland = @import("wattle_wayland_client");
const clipboard = wayland.clipboard;
const timeout = 30_000;

/// Separate endpoint for exactly one directory and Wayland session.
pub fn endpoint(init: std.process.Init, directory: []const u8) ![32]u8 {
    const session = try @import("../resident.zig").signature(init);
    var digest: [32]u8 = undefined;
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update("wayspot-restore-v1");
    hash.update(&session);
    hash.update(directory);
    hash.final(&digest);
    return std.fmt.bytesToHex(digest[0..16], .lower);
}

/// Bound queue residence even if the watcher was stopped or busy on disk.
pub fn packet(key: History.Key, now: u64) [32]u8 {
    var bytes: [32]u8 = undefined;
    bytes[0] = 1;
    bytes[1] = @intFromBool(key.pinned);
    std.mem.writeInt(i64, bytes[2..10], key.id, .little);
    bytes[10..26].* = key.token;
    std.mem.writeInt(u48, bytes[26..32], @intCast(now), .little);
    return bytes;
}

const Reader = struct {
    fd: i32 = -1,
    offset: i64 = 0,
    deadline: u64 = 0,

    fn close(self: *Reader) void {
        if (self.fd >= 0) closeFd(self.fd);
        self.* = .{};
    }
};

/// Close exactly once, including on peer disappearance.
pub fn closeFd(fd: i32) void {
    switch (linux.errno(linux.close(fd))) {
        .SUCCESS, .INTR => {},
        else => std.log.warn("clipboard descriptor close failed", .{}),
    }
}

const types = [_][:0]const u8{ "image/png", "text/plain;charset=utf-8", "text/plain;charset=UTF-8", "text/plain", "UTF8_STRING" };
/// One ready chunk per turn per reader keeps replacement and cancellation responsive.
pub const capacity = 8;
const prefix = "application/x-wayspot-restore-";
key: History.Key,
file: i32,
mime: [:0]const u8,
marker: [prefix.len + 32:0]u8,
bytes: i64,
digest: ?i64,
hash: std.hash.XxHash64 = .init(0),
written: i64 = 0,
deadline: u64,
chunks: ?*sql.sqlite3_stmt = null,
source: ?wayland.objects.Handle = null,
observed: bool = false,
readers: [capacity]Reader = @splat(.{}),

fn lookup(db: *sql.sqlite3, key: History.Key) !*sql.sqlite3_stmt {
    const stmt = try History.prepare(db,
        \\SELECT mime,bytes,xxh64 FROM copies
        \\WHERE id=?1 AND token=?2 AND pinned=?3 AND created>unixepoch()-(SELECT seconds FROM retention WHERE singleton=1)
    );
    errdefer History.finalize(stmt);
    try History.check(sql.sqlite3_bind_int64(stmt, 1, key.id));
    try History.check(sql.sqlite3_bind_blob(stmt, 2, &key.token, key.token.len, sql.SQLITE_TRANSIENT));
    try History.check(sql.sqlite3_bind_int(stmt, 3, @intFromBool(key.pinned)));
    switch (sql.sqlite3_step(stmt)) {
        sql.SQLITE_DONE => return error.ClipboardChanged,
        sql.SQLITE_ROW => return stmt,
        else => return error.ClipboardReadFailed,
    }
}

/// Admit only the drawn version of a retained entry. No untrusted MIME is advertised.
pub fn open(h: *History, dir: i32, request: []const u8, now: u64, selection_at: u64) !Self {
    if (request.len != 32 or request[0] != 1 or request[1] > 1) return error.InvalidRestore;
    const start = std.mem.readInt(u48, request[26..32], .little);
    if (start > now or now - start >= 2000) return error.ClipboardTimedOut;
    // A queued click must not overwrite a newer clear or sensitive offer.
    if (start <= selection_at) return error.ClipboardChanged;
    const key: History.Key = .{ .id = std.mem.readInt(i64, request[2..10], .little), .pinned = request[1] == 1, .token = request[10..26].* };
    const row = try lookup(h.db, key);
    defer History.finalize(row);
    const size = sql.sqlite3_column_int64(row, 1);
    if (size <= 0 or size > h.limits.copy_bytes) return error.InvalidRestore;
    const text = sql.sqlite3_column_text(row, 0) orelse return error.InvalidRestore;
    const label = text[0..@intCast(sql.sqlite3_column_bytes(row, 0))];
    const mime = for (types) |known| {
        if (std.mem.eql(u8, known, label)) break known;
    } else return error.InvalidRestore;
    var nonce: [16]u8 = undefined;
    if (linux.getrandom(&nonce, nonce.len, 0) != nonce.len) return error.ClipboardRandomFailed;
    var marker: [prefix.len + 32:0]u8 = @splat(0);
    @memcpy(marker[0..prefix.len], prefix);
    @memcpy(marker[prefix.len..], &std.fmt.bytesToHex(nonce, .lower));
    const file = try std.posix.openat(dir, ".", .{ .ACCMODE = .RDWR, .TMPFILE = true, .DIRECTORY = true, .EXCL = true, .CLOEXEC = true }, 0o600);
    errdefer closeFd(file);
    const chunks = try History.prepare(h.db, "SELECT part,data FROM chunks JOIN copies ON id=copy WHERE copy=?1 AND token=?2 ORDER BY part");
    errdefer History.finalize(chunks);
    try History.check(sql.sqlite3_bind_int64(chunks, 1, key.id));
    try History.check(sql.sqlite3_bind_blob(chunks, 2, &key.token, key.token.len, sql.SQLITE_TRANSIENT));
    return .{
        .file = file,
        .key = key,
        .mime = mime,
        .marker = marker,
        .bytes = size,
        .digest = if (sql.sqlite3_column_type(row, 2) == sql.SQLITE_NULL) null else sql.sqlite3_column_int64(row, 2),
        .chunks = chunks,
        .deadline = now + timeout,
    };
}

/// Finish the read before waiting for any compositor receipt or paste consumer.
pub fn step(self: *Self) !bool {
    const stmt = self.chunks.?;
    switch (sql.sqlite3_step(stmt)) {
        sql.SQLITE_DONE => {
            History.finalize(stmt);
            self.chunks = null;
            if (self.written != self.bytes) return error.IncompleteRestore;
            if (self.digest) |expected| if (expected != @as(i64, @bitCast(self.hash.final()))) return error.CorruptRestore;
            return true;
        },
        sql.SQLITE_ROW => {},
        else => return error.ClipboardReadFailed,
    }
    if (sql.sqlite3_column_int64(stmt, 0) != @divTrunc(self.written, 65536)) return error.IncompleteRestore;
    const len = sql.sqlite3_column_bytes(stmt, 1);
    if (len <= 0 or len != @min(65536, self.bytes - self.written)) return error.IncompleteRestore;
    const part = sql.sqlite3_column_blob(stmt, 1) orelse return error.IncompleteRestore;
    // zig-audit: acknowledge ptr_cast
    // reason: SQLite owns these bytes until the next step. No pointer escapes this turn.
    const bytes: [*]const u8 = @ptrCast(part);
    const data = bytes[0..@intCast(len)];
    self.hash.update(data);
    var rest = data;
    while (rest.len != 0) {
        const n = linux.write(self.file, rest.ptr, rest.len);
        if (linux.errno(n) == .INTR) continue;
        if (linux.errno(n) != .SUCCESS or n == 0) return error.ClipboardStageFailed;
        rest = rest[n..];
    }
    self.written += len;
    return false;
}

/// A second lookup closes the gap between staging and publication.
pub fn validate(self: *const Self, db: *sql.sqlite3) !void {
    const row = try lookup(db, self.key);
    defer History.finalize(row);
    if (sql.sqlite3_column_int64(row, 1) != self.bytes) return error.ClipboardChanged;
}

/// Serve the original representation. UTF-8 spellings are interchangeable.
/// Plain text without a charset is never relabelled as guaranteed UTF-8.
pub fn offers(self: *const Self, name: []const u8) bool {
    if (std.mem.eql(u8, self.mime, name)) return true;
    if (std.mem.eql(u8, self.mime, types[0]) or std.mem.eql(u8, self.mime, "text/plain")) return false;
    for (types[1..]) |text| if (std.mem.eql(u8, text, name)) return true;
    return false;
}

/// Hand the protocol all supported representations plus a one-publication echo tag.
pub fn advertise(self: *Self, conn: *wayland.Connection) !void {
    const source = self.source.?;
    var bytes: [256]u8 = undefined;
    try (try clipboard.advertise(&conn.objects, source, self.mime, &bytes)).enqueue(conn);
    for (types) |name| if (!std.mem.eql(u8, name, self.mime) and self.offers(name))
        try (try clipboard.advertise(&conn.objects, source, name, &bytes)).enqueue(conn);
    try (try clipboard.advertise(&conn.objects, source, &self.marker, &bytes)).enqueue(conn);
}

/// Take ownership of a send fd, including unknown MIME, saturation and abandoned readers.
pub fn send(self: *Self, fd: i32, mime: []const u8, now: u64) void {
    if (self.offers(mime)) for (&self.readers) |*r| {
        if (r.fd >= 0) continue;
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.errno(flags) != .SUCCESS) break;
        const nonblock: linux.O = .{ .NONBLOCK = true };
        if (linux.errno(linux.fcntl(fd, linux.F.SETFL, flags | @as(u32, @bitCast(nonblock)))) != .SUCCESS) break;
        r.* = .{ .fd = fd, .deadline = now + timeout };
        return;
    };
    closeFd(fd);
}

/// Only occupied readers contribute a descriptor and a deadline.
pub fn prepare(self: *Self, fds: *[capacity]std.posix.pollfd, wake: *u64, now: u64) void {
    for (&self.readers, fds) |*r, *slot| {
        if (r.fd < 0) continue;
        if (now >= r.deadline) {
            r.close();
            continue;
        }
        slot.* = .{ .fd = r.fd, .events = std.posix.POLL.OUT, .revents = 0 };
        wake.* = @min(wake.*, r.deadline);
    }
}

/// Independent offsets allow simultaneous pastes without buffering a full copy in RAM.
pub fn pump(self: *Self, fds: *const [capacity]std.posix.pollfd) void {
    for (&self.readers, fds) |*r, slot| {
        if (r.fd < 0 or r.fd != slot.fd or slot.revents == 0) continue;
        if (slot.revents & std.posix.POLL.OUT == 0) {
            r.close();
            continue;
        }
        const n = linux.sendfile(r.fd, self.file, &r.offset, @intCast(@min(65536, self.bytes - r.offset)));
        switch (linux.errno(n)) {
            .INTR, .AGAIN => continue,
            .SUCCESS => if (n == 0 or r.offset >= self.bytes) r.close(),
            else => r.close(),
        }
    }
}

/// The Wayland object is retired by its listener or by connection teardown.
pub fn deinit(self: *Self) void {
    if (self.chunks) |stmt| History.finalize(stmt);
    for (&self.readers) |*r| r.close();
    closeFd(self.file);
    std.crypto.secureZero(u8, std.mem.asBytes(&self.hash));
    self.* = undefined;
}

test "restore requires a fresh exact key and a complete unexpired representation" {
    const t = std.testing;
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var h = try History.open(":memory:", .{}, 0);
    defer h.deinit();
    try History.exec(h.db,
        \\INSERT INTO copies(id,created,mime,bytes,token,pinned) VALUES(1,unixepoch(),'text/plain;charset=utf-8',3,zeroblob(16),1);
        \\INSERT INTO chunks VALUES(1,0,x'616263');
    );
    const key: History.Key = .{ .id = 1, .pinned = true, .token = @splat(0) };
    const bytes = packet(key, 100);
    try t.expectError(error.InvalidRestore, open(&h, dir.dir.handle, bytes[0..31], 100, 0));
    try t.expectError(error.ClipboardTimedOut, open(&h, dir.dir.handle, &bytes, 2100, 0));
    try t.expectError(error.ClipboardChanged, open(&h, dir.dir.handle, &bytes, 102, 101));
    var stale = key;
    stale.token[0] = 1;
    try t.expectError(error.ClipboardChanged, open(&h, dir.dir.handle, &packet(stale, 100), 102, 0));
    var stage = try open(&h, dir.dir.handle, &bytes, 102, 0);
    defer stage.deinit();
    try t.expect(stage.offers("UTF8_STRING") and stage.offers("text/plain") and !stage.offers("image/png"));
    try t.expectEqual(@as(u8, 0), stage.marker[stage.marker.len]);
    try t.expect(!try stage.step());
    try t.expect(try stage.step());
    try stage.validate(h.db);
    try History.exec(h.db, "UPDATE copies SET pinned=0");
    try t.expectError(error.ClipboardChanged, stage.validate(h.db));
    try History.exec(h.db, "UPDATE copies SET pinned=1,xxh64=0");
    var bad = try open(&h, dir.dir.handle, &bytes, 102, 0);
    defer bad.deinit();
    try t.expect(!try bad.step());
    try t.expectError(error.CorruptRestore, bad.step());
    try History.exec(h.db, "UPDATE copies SET created=unixepoch()-2592000");
    try t.expectError(error.ClipboardChanged, open(&h, dir.dir.handle, &bytes, 102, 0));
    try History.exec(h.db, "DELETE FROM copies");
    var result: [3]u8 = undefined;
    try t.expectEqual(3, linux.pread(stage.file, &result, result.len, 0));
    try t.expectEqualStrings("abc", &result);
}

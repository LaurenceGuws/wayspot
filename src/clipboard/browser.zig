//! One on-demand clipboard snapshot. Workers own their connection and copies of
//! every input. Closing a picker drops its interest without waiting for disk I/O.
const std = @import("std");
const linux = std.os.linux;
const sql = @import("sqlite");
const history = @import("history.zig");
const codec = @import("wattle_image");
const render = @import("wattle_render");
const time = @import("time_c");
const Self = @This();
const heap = std.heap.page_allocator;
const max_entries = 4096;
const max_png = 16 * 1024 * 1024;
const max_visible = 14;
const detail_limit = 4096;
const Restore = @import("restore.zig");
const Control = @import("../control.zig");
/// Identity shared by the displayed row and the watcher.
pub const Key = history.Key;

/// Visible history metadata and a single-line, bounded UTF-8 prefix.
pub const Entry = struct {
    key: Key,
    image: bool,
    bytes: i64,
    created: i64,
    preview: [512]u8 = undefined,
    len: usize = 0,

    /// No pointers into SQLite survive a step.
    pub fn title(self: *const Entry) []const u8 {
        return self.preview[0..self.len];
    }

    fn describe(self: *Entry, bytes: []const u8) !void {
        self.len = 0;
        if (self.image) {
            self.len = (try std.fmt.bufPrint(&self.preview, "PNG image", .{})).len;
            if (bytes.len >= 24 and std.mem.startsWith(u8, bytes, "\x89PNG\r\n\x1a\n") and std.mem.eql(u8, bytes[12..16], "IHDR")) {
                self.len = (try std.fmt.bufPrint(&self.preview, "PNG image   {d} × {d}", .{ std.mem.readInt(u32, bytes[16..20], .big), std.mem.readInt(u32, bytes[20..24], .big) })).len;
            }
            return;
        }
        var rest = bytes[0..@min(bytes.len, self.preview.len)];
        while (rest.len > 0) {
            const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
            if (n > rest.len) break;
            const cp = if (n == 1 and rest[0] >= 128) 0 else std.unicode.utf8Decode(rest[0..n]) catch 0;
            if (cp <= 32 or (cp >= 127 and cp <= 159) or (cp >= 0x2028 and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069)) {
                if (self.len > 0 and self.preview[self.len - 1] != ' ') {
                    self.preview[self.len] = ' ';
                    self.len += 1;
                }
            } else {
                @memcpy(self.preview[self.len..][0..n], rest[0..n]);
                self.len += n;
            }
            rest = rest[n..];
        }
        if (self.len == 0) self.len = (try std.fmt.bufPrint(&self.preview, "Plain text", .{})).len;
    }
};

/// Thumbnail storage never exceeds one visible page per completed batch.
pub const Thumbnail = struct {
    key: Key,
    bytes: usize,
    width: u32 = 0,
    height: u32 = 0,
    pixels: [48 * 48 * 4]u8 = undefined,

    fn load(self: *Thumbnail, db: *sql.sqlite3) !void {
        const buffer = try heap.alloc(u8, self.bytes);
        defer {
            std.crypto.secureZero(u8, buffer);
            heap.free(buffer);
        }
        {
            const stmt = try history.prepare(db,
                \\SELECT data FROM chunks JOIN copies ON copy=id
                \\WHERE id=?1 AND token=?2 ORDER BY part
            );
            defer history.finalize(stmt);
            try history.check(sql.sqlite3_bind_int64(stmt, 1, self.key.id));
            try history.check(sql.sqlite3_bind_blob(stmt, 2, &self.key.token, 16, null));
            var used: usize = 0;
            while (true) switch (sql.sqlite3_step(stmt)) {
                sql.SQLITE_DONE => break,
                sql.SQLITE_ROW => {
                    const part = try blob(stmt, 0);
                    if (part.len > buffer.len - used) return error.InvalidThumbnail;
                    @memcpy(buffer[used..][0..part.len], part);
                    used += part.len;
                },
                else => return error.ClipboardReadFailed,
            };
            if (used != buffer.len) return error.ClipboardChanged;
        }
        // Release the statement and its read lock before invoking Wattle.
        var decoded = try codec.decode(heap, .png, buffer, .{
            .max_encoded_bytes = max_png,
            .max_side = 8192,
            .max_pixels = 12 * 1024 * 1024,
            .max_output_bytes = 48 * 1024 * 1024,
            .max_allocated_bytes = 128 * 1024 * 1024,
            .max_chunks = 4096,
        });
        defer decoded.deinit();
        const src = try render.PixelView.init(decoded.pixels, .{
            .extent = .{ .width = decoded.width, .height = decoded.height },
            .stride_bytes = decoded.width * 4,
            .max_bytes = decoded.pixels.len,
            .format = .rgba8,
        });
        const side = @max(decoded.width, decoded.height);
        const width = @max(1, decoded.width * 48 / side);
        const height = @max(1, decoded.height * 48 / side);
        try render.resizeRgba(src, &self.pixels, .{ .width = width, .height = height }, width * 4, self.pixels.len);
        self.width = width;
        self.height = height;
    }
};

// Keep indentation and newlines for comparison; reject control and bidi
// commands and never produce a partial UTF-8 scalar in displayed text.
fn cleanDetail(out: *[detail_limit]u8, raw: []const u8) usize {
    var rest = raw[0..@min(raw.len, out.len)];
    var len: usize = 0;
    while (rest.len != 0) {
        const n = std.unicode.utf8ByteSequenceLength(rest[0]) catch 1;
        if (n > rest.len) break;
        const scalar = if (n == 1 and rest[0] >= 128) 0 else std.unicode.utf8Decode(rest[0..n]) catch 0;
        if (scalar == '\n') {
            out[len] = '\n';
            len += 1;
        } else if (scalar >= 32 and !(scalar >= 127 and scalar <= 159) and
            !(scalar >= 0x2028 and scalar <= 0x202e) and !(scalar >= 0x2066 and scalar <= 0x2069))
        {
            @memcpy(out[len..][0..n], rest[0..n]);
            len += n;
        } else if (scalar == '\t') {
            out[len] = ' ';
            len += 1;
        }
        rest = rest[n..];
    }
    return len;
}

fn blob(stmt: *sql.sqlite3_stmt, col: c_int) ![]const u8 {
    // zig-audit: acknowledge ptr_cast
    // reason: SQLite's borrowed blob has byte alignment and remains valid until the next step.
    const ptr: [*]const u8 = @ptrCast(sql.sqlite3_column_blob(stmt, col) orelse return error.InvalidClipboardRecord);
    return ptr[0..@intCast(sql.sqlite3_column_bytes(stmt, col))];
}

/// Changes are explicit and target the drawn row, never its position.
pub const Request = union(enum) { list, pictures, detail: Key, pin: Key, remove: Key };
const Snapshot = struct {
    entries: [max_entries]Entry = undefined,
    len: usize = 0,
    more: bool = false,
    expires: i64,
};

fn readSnapshot(db: *sql.sqlite3, snapshot: *Snapshot, cancelled: *const std.atomic.Value(bool)) !void {
    snapshot.expires = std.math.maxInt(i64);
    const stmt = try history.prepare(db,
        \\SELECT id,token,pinned,created,bytes,mime='image/png',
        \\ (SELECT substr(data,1,512) FROM chunks WHERE copy=copies.id AND part=0),seconds
        \\FROM copies CROSS JOIN retention
        \\WHERE singleton=1 AND created > unixepoch()-seconds
        \\ORDER BY pinned DESC,id DESC LIMIT 4097
    );
    defer history.finalize(stmt);
    while (!cancelled.load(.acquire)) switch (sql.sqlite3_step(stmt)) {
        sql.SQLITE_DONE => return,
        sql.SQLITE_ROW => {
            if (snapshot.len == max_entries) {
                snapshot.more = true;
                return;
            }
            const token = try blob(stmt, 1);
            if (token.len != 16) return error.InvalidClipboardRecord;
            const item = &snapshot.entries[snapshot.len];
            item.* = .{
                .key = .{ .id = sql.sqlite3_column_int64(stmt, 0), .token = token[0..16].*, .pinned = sql.sqlite3_column_int(stmt, 2) != 0 },
                .created = sql.sqlite3_column_int64(stmt, 3),
                .bytes = sql.sqlite3_column_int64(stmt, 4),
                .image = sql.sqlite3_column_int(stmt, 5) != 0,
            };
            if (item.bytes <= 0) return error.InvalidClipboardRecord;
            snapshot.expires = @min(snapshot.expires, item.created +| sql.sqlite3_column_int64(stmt, 7));
            try item.describe(try blob(stmt, 6));
            snapshot.len += 1;
        },
        else => return error.ClipboardReadFailed,
    };
}

fn change(db: *sql.sqlite3, request: Request) !void {
    const key = switch (request) {
        .pin, .remove => |k| k,
        else => return error.InvalidClipboardAction,
    };
    const target = " WHERE id=?1 AND token=?2 AND pinned=?3 AND created>unixepoch()-(SELECT seconds FROM retention WHERE singleton=1)";
    const stmt = try history.prepare(db, if (request == .pin) "UPDATE copies SET pinned=1-pinned" ++ target else "DELETE FROM copies" ++ target);
    defer history.finalize(stmt);
    try history.check(sql.sqlite3_bind_int64(stmt, 1, key.id));
    try history.check(sql.sqlite3_bind_blob(stmt, 2, &key.token, key.token.len, null));
    try history.check(sql.sqlite3_bind_int(stmt, 3, @intFromBool(key.pinned)));
    if (sql.sqlite3_step(stmt) != sql.SQLITE_DONE) return error.ClipboardWriteFailed;
    if (sql.sqlite3_changes(db) != 1) return error.ClipboardChanged;
}

// Cap detached work even if a slow filesystem outlives multiple picker invocations.
var active: std.atomic.Value(u32) = .init(0);
fn releaseSlot() void {
    const previous = active.fetchSub(1, .acq_rel);
    std.debug.assert(previous > 0);
}

const Job = struct {
    refs: std.atomic.Value(u32) = .init(2),
    ready: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    fd: i32,
    path: [std.fs.max_path_bytes]u8 = undefined,
    len: usize,
    request: Request,
    failed: bool = false,
    stale: bool = false,
    snapshot: ?*Snapshot = null,
    pictures: [max_visible]Thumbnail = undefined,
    count: usize = 0,
    detail_bytes: [detail_limit]u8 = undefined,
    detail_len: usize = 0,

    fn create(dir: []const u8, request: Request) !*Job {
        if (!std.fs.path.isAbsolute(dir) or dir.len + "/clipboard.sqlite3".len >= std.fs.max_path_bytes) return error.InvalidHistoryPath;
        const job = try heap.create(Job);
        errdefer heap.destroy(job);
        const wake = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(wake) != .SUCCESS) return error.ClipboardWakeFailed;
        job.* = .{ .fd = @intCast(wake), .request = request, .len = dir.len };
        @memcpy(job.path[0..dir.len], dir);
        job.path[dir.len] = 0;
        return job;
    }

    fn start(job: *Job) !void {
        if (active.fetchAdd(1, .acq_rel) >= 3) {
            releaseSlot();
            return error.ClipboardWorkerBusy;
        }
        errdefer releaseSlot();
        const thread = try std.Thread.spawn(.{}, work, .{job});
        thread.detach();
    }

    fn release(job: *Job) void {
        if (job.refs.fetchSub(1, .acq_rel) != 1) return;
        if (job.snapshot) |snapshot| {
            std.crypto.secureZero(u8, std.mem.sliceAsBytes(snapshot.entries[0..snapshot.len]));
            heap.destroy(snapshot);
        }
        std.crypto.secureZero(u8, std.mem.sliceAsBytes(job.pictures[0..job.count]));
        std.crypto.secureZero(u8, job.detail_bytes[0..job.detail_len]);
        if (linux.errno(linux.close(job.fd)) != .SUCCESS) std.log.warn("clipboard wake close failed", .{});
        heap.destroy(job);
    }

    fn work(job: *Job) void {
        defer job.release();
        defer releaseSlot();
        job.execute() catch |err| {
            job.failed = true;
            job.stale = err == error.ClipboardChanged;
        };
        job.ready.store(true, .release);
        const value: u64 = 1;
        while (true) {
            const rc = linux.write(job.fd, std.mem.asBytes(&value), @sizeOf(u64));
            if (linux.errno(rc) == .INTR) continue;
            if (rc != @sizeOf(u64)) std.log.warn("clipboard wake failed", .{});
            break;
        }
    }

    fn execute(job: *Job) !void {
        var stat: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, job.path[0..job.len :0], linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .UID = true, .MODE = true }, &stat)) != .SUCCESS or
            !stat.mask.TYPE or !stat.mask.UID or !stat.mask.MODE or stat.uid != linux.geteuid() or
            stat.mode & linux.S.IFMT != linux.S.IFDIR or stat.mode & 0o077 != 0) return error.PrivateClipboardDirectoryRequired;
        const suffix = "/clipboard.sqlite3";
        @memcpy(job.path[job.len..][0..suffix.len], suffix);
        job.len += suffix.len;
        job.path[job.len] = 0;
        const write = job.request == .pin or job.request == .remove;
        const flags: c_int = if (write) sql.SQLITE_OPEN_READWRITE else sql.SQLITE_OPEN_READONLY;
        var handle: ?*sql.sqlite3 = null;
        const result = sql.sqlite3_open_v2(job.path[0..job.len :0], &handle, flags | sql.SQLITE_OPEN_NOFOLLOW, null);
        const db = handle orelse return error.ClipboardDatabase;
        defer history.close(db);
        try history.check(result);
        try history.check(sql.sqlite3_busy_timeout(db, 150));
        try history.exec(db, "PRAGMA trusted_schema=OFF; PRAGMA foreign_keys=ON; PRAGMA secure_delete=ON; PRAGMA cache_size=-512; PRAGMA temp_store=MEMORY;");
        if (job.request == .detail) {
            const key = job.request.detail;
            const stmt = try history.prepare(db,
                \\SELECT mime='image/png',bytes,substr(data,1,4096) FROM copies
                \\JOIN chunks ON copy=id AND part=0 CROSS JOIN retention
                \\WHERE id=?1 AND token=?2 AND pinned=?3 AND singleton=1 AND created>unixepoch()-seconds
            );
            defer history.finalize(stmt);
            try history.check(sql.sqlite3_bind_int64(stmt, 1, key.id));
            try history.check(sql.sqlite3_bind_blob(stmt, 2, &key.token, key.token.len, null));
            try history.check(sql.sqlite3_bind_int(stmt, 3, @intFromBool(key.pinned)));
            switch (sql.sqlite3_step(stmt)) {
                sql.SQLITE_ROW => {},
                sql.SQLITE_DONE => return error.ClipboardChanged,
                else => return error.ClipboardReadFailed,
            }
            if (sql.sqlite3_column_int(stmt, 0) != 0) {
                const bytes = sql.sqlite3_column_int64(stmt, 1);
                if (bytes <= 0 or bytes > max_png) return;
                job.pictures[0] = .{ .key = key, .bytes = @intCast(bytes) };
                job.count = 1;
            } else {
                const raw = try blob(stmt, 2);
                job.detail_len = cleanDetail(&job.detail_bytes, raw);
            }
        }
        if (job.request == .pictures or job.request == .detail) {
            for (job.pictures[0..job.count]) |*picture| {
                if (job.cancelled.load(.acquire)) return;
                picture.load(db) catch continue;
            }
            return;
        }
        if (write) try change(db, job.request);
        if (job.cancelled.load(.acquire)) return;
        const snapshot = try heap.create(Snapshot);
        snapshot.len = 0;
        snapshot.more = false;
        job.snapshot = snapshot;
        try readSnapshot(db, snapshot, &job.cancelled);
    }
};

/// A borrowed row for the current visible frame.
pub const Row = struct {
    entry: *const Entry,
    thumbnail: ?*const Thumbnail,
    confirm: bool,
};

/// The session supplies only a precomputed address and its monotonic clock.
pub const Target = struct { address: [32]u8, io: std.Io };
directory: ?[]const u8 = null,
target: ?Target = null,
receipt: i32 = -1,
deadline: u64 = 0,
pending: ?*Job = null,
listing: ?*Job = null,
images: ?*Job = null,
detail: ?*Job = null,
matches: [max_entries]u16 = undefined,
count: usize = 0,
confirm: ?Key = null,
status: enum { disabled, loading, ready, busy, changed, unavailable, restoring, restored, refused } = .disabled,

fn abandon(job: ?*Job) void {
    if (job) |j| {
        j.cancelled.store(true, .release);
        j.release();
    }
}

/// Retire the UI's references. No worker borrows a session pointer.
pub fn deinit(self: *Self) void {
    abandon(self.pending);
    abandon(self.listing);
    abandon(self.images);
    abandon(self.detail);
    if (self.receipt >= 0) Restore.closeFd(self.receipt);
    self.* = .{ .directory = self.directory, .target = self.target };
}

/// Only the currently pending job needs a wake in either picker loop.
pub fn fd(self: *const Self) i32 {
    return if (self.pending) |job| job.fd else self.receipt;
}

/// Completion is published before the eventfd signal.
pub fn ready(self: *const Self) bool {
    if (self.receipt >= 0) {
        if (std.Io.Clock.awake.now(self.target.?.io).toMilliseconds() >= self.deadline) return true;
        var fds = [_]std.posix.pollfd{.{ .fd = self.receipt, .events = std.posix.POLL.IN, .revents = 0 }};
        return (std.posix.poll(&fds, 0) catch return true) != 0;
    }
    return if (self.pending) |job| job.ready.load(.acquire) else false;
}

fn submit(self: *Self, job: *Job) void {
    job.start() catch {
        // A failed thumbnail launch leaves metadata and row actions usable.
        // No thread started, so this path owns both references.
        if (job.request != .pictures and job.request != .detail) {
            self.deinit();
            self.status = .unavailable;
        }
        job.release();
        job.release();
        return;
    };
    self.pending = job;
}

/// A user action may supersede thumbnail work. Never replay an edit on contention.
pub fn submitRequest(self: *Self, action: Request) void {
    if (self.receipt >= 0) return;
    const dir = self.directory orelse return;
    if (self.pending) |job| {
        if (job.request != .pictures and job.request != .detail) return;
        abandon(job);
        self.pending = null;
    }
    self.confirm = null;
    self.status = if (action == .list) .loading else .busy;
    const job = Job.create(dir, action) catch {
        self.deinit();
        self.status = .unavailable;
        return;
    };
    self.submit(job);
}

/// No database read or blocking wait on the picker thread. Closing the picker
/// closes the request, allowing the watcher to discard unfinished staging.
pub fn restore(self: *Self, key: Key) void {
    if (self.status != .ready or self.confirm != null) return;
    self.deinit();
    self.status = .refused;
    const target = self.target orelse return;
    const now: u64 = @intCast(std.Io.Clock.awake.now(target.io).toMilliseconds());
    self.receipt = Control.beginCall(&target.address, &Restore.packet(key, now)) catch return;
    self.deadline = now + 30_000;
    self.status = .restoring;
}

/// Filter the immutable metadata in memory. No disk access per keystroke.
pub fn filter(self: *Self, term: []const u8) void {
    self.confirm = null;
    self.count = 0;
    const snapshot = (self.listing orelse return).snapshot.?;
    for (snapshot.entries[0..snapshot.len], 0..) |*item, i| {
        if (term.len != 0 and std.ascii.findIgnoreCase(item.title(), term) == null and
            !(item.key.pinned and std.ascii.eqlIgnoreCase(term, "pinned"))) continue;
        self.matches[self.count] = @intCast(i);
        self.count += 1;
    }
}

/// Indicate when a custom watcher limit exceeds this picker's bounded view.
pub fn truncated(self: *const Self) bool {
    return if (self.listing) |job| job.snapshot.?.more else false;
}

/// The selected row is stable until a completed snapshot is adopted.
pub fn row(self: *const Self, index: usize) ?Row {
    if (index >= self.count) return null;
    const entry = &self.listing.?.snapshot.?.entries[self.matches[index]];
    var result: Row = .{ .entry = entry, .thumbnail = null, .confirm = if (self.confirm) |key| entry.key.same(key) else false };
    if (self.images) |images| for (images.pictures[0..images.count]) |*thumb| {
        if (thumb.key.same(entry.key)) {
            result.thumbnail = thumb;
            break;
        }
    };
    return result;
}

/// Take ownership of completed results, returning whether the row positions changed.
pub fn receive(self: *Self, term: []const u8) bool {
    if (!self.ready()) return false;
    if (self.receipt >= 0) {
        var buffer: [128]u8 = undefined;
        const n = linux.recvfrom(self.receipt, &buffer, buffer.len, linux.MSG.DONTWAIT | linux.MSG.TRUNC, null, null);
        Restore.closeFd(self.receipt);
        self.receipt = -1;
        const reply = if (n <= buffer.len) buffer[0..n] else "";
        self.status = if (std.mem.eql(u8, reply, "ok\n")) .restored else if (std.mem.eql(u8, reply, "error:ClipboardChanged\n")) .changed else .refused;
        return true;
    }
    const job = self.pending.?;
    self.pending = null;
    if (job.request == .detail) {
        abandon(self.detail);
        self.detail = job;
        return false;
    }
    if (job.request == .pictures) {
        abandon(self.images);
        self.images = job;
        return false;
    }
    abandon(self.images);
    self.images = null;
    abandon(self.detail);
    self.detail = null;
    abandon(self.listing);
    self.listing = null;
    if (job.failed) {
        self.status = if (job.stale) .changed else .unavailable;
        job.release();
    } else {
        self.listing = job;
        self.status = .ready;
    }
    self.filter(term);
    return true;
}

/// Time until the currently displayed snapshot expires, even without input.
pub fn expiryWait(self: *const Self) ?u64 {
    const job = self.listing orelse return null;
    return @as(u64, @intCast(@max(0, job.snapshot.?.expires -| time.time(null)))) *| 1000;
}

/// Drop stale previews on the next input or clock redraw even if the watcher
/// has exited. Never cancel an explicit edit or wait for SQLite on this turn.
pub fn retireExpired(self: *Self) bool {
    const listing = self.listing orelse return false;
    if (time.time(null) < listing.snapshot.?.expires) return false;
    abandon(listing);
    self.listing = null;
    abandon(self.images);
    self.images = null;
    abandon(self.detail);
    self.detail = null;
    self.count = 0;
    self.confirm = null;
    self.submitRequest(.list);
    return true;
}

/// Start just one exact selected-row preview. Selection can supersede a
/// prior read without waiting for SQLite or image decoding.
pub fn preview(self: *Self, key: Key) void {
    if (self.status != .ready) return;
    if (self.pending) |job| {
        if (job.request != .detail) return;
        abandon(job);
        self.pending = null;
    }
    abandon(self.detail);
    self.detail = null;
    const job = Job.create(self.directory.?, .{ .detail = key }) catch return;
    self.submit(job);
}

/// Bounded safe display data, available only for the exact requested row.
pub const Detail = struct { text: []const u8, thumbnail: ?*const Thumbnail, failed: bool };

/// Borrow the preview only if it belongs to the highlighted occurrence.
pub fn selectedDetail(self: *const Self, key: Key) ?Detail {
    const job = self.detail orelse return null;
    if (!job.request.detail.same(key)) return null;
    return .{
        .text = job.detail_bytes[0..job.detail_len],
        .thumbnail = if (job.count == 1 and job.pictures[0].width != 0) &job.pictures[0] else null,
        .failed = job.failed,
    };
}

/// Request one visible batch, retaining neither full images nor offscreen textures.
pub fn thumbnails(self: *Self, first: usize, visible: usize) void {
    if (self.pending != null or self.status != .ready) return;
    const end = @min(first + visible, self.count);
    if (end <= first) return;
    var missing = false;
    for (first..end) |index| {
        const item = self.row(index).?;
        if (item.entry.image and item.entry.bytes <= max_png and item.thumbnail == null) missing = true;
    }
    if (!missing) return;
    const job = Job.create(self.directory.?, .pictures) catch return;
    for (first..end) |index| {
        const entry = self.row(index).?.entry;
        if (!entry.image or entry.bytes > max_png or job.count == job.pictures.len) continue;
        job.pictures[job.count] = .{ .key = entry.key, .bytes = @intCast(entry.bytes) };
        job.count += 1;
    }
    self.submit(job);
}

/// Display age in the metadata column. A clock moving backwards cannot underflow.
pub fn age(entry: *const Entry, buffer: []u8) ![]const u8 {
    const seconds = @max(0, time.time(null) -| entry.created);
    if (seconds < 60) return "now";
    if (seconds < 3600) return std.fmt.bufPrint(buffer, "{d}m", .{@divTrunc(seconds, 60)});
    if (seconds < 86400) return std.fmt.bufPrint(buffer, "{d}h", .{@divTrunc(seconds, 3600)});
    return std.fmt.bufPrint(buffer, "{d}d", .{@divTrunc(seconds, 86400)});
}

test "clipboard preview cannot turn malformed input or a truncated scalar into invalid text" {
    var item: Entry = .{ .key = undefined, .image = false, .bytes = 1, .created = 0 };
    try item.describe("\xff  Hello\n\t\x00world\x80 \u{202e}🏔\xe2\x82");
    try std.testing.expectEqualStrings("Hello world 🏔", item.title());
    var split: [513]u8 = @splat(120);
    @memcpy(split[511..], "é");
    try item.describe(&split);
    try std.testing.expectEqual(511, item.title().len);
    try item.describe("\r\n");
    try std.testing.expectEqualStrings("Plain text", item.title());
}

test "clipboard actions refuse expired, repinned and recycled rows and remove payloads" {
    var h = try history.open(":memory:", .{ .days = 1 }, time.time(null));
    defer h.deinit();
    try history.exec(h.db,
        \\INSERT INTO copies(created,mime,bytes,token,pinned) VALUES
        \\ (unixepoch()-86400,'text/plain',1,randomblob(16),1),
        \\ (unixepoch()-60,'text/plain',1,randomblob(16),1),
        \\ (unixepoch(),'text/plain',1,randomblob(16),0);
        \\INSERT INTO chunks SELECT id,0,x'61' FROM copies;
    );
    const snapshot = try std.testing.allocator.create(Snapshot);
    defer std.testing.allocator.destroy(snapshot);
    snapshot.len = 0;
    snapshot.more = false;
    const cancelled: std.atomic.Value(bool) = .init(false);
    try readSnapshot(h.db, snapshot, &cancelled);
    try std.testing.expectEqual(2, snapshot.len);
    try std.testing.expect(snapshot.expires <= time.time(null) + 86400 - 60);
    const pin = snapshot.entries[0].key;
    const recent = snapshot.entries[1].key;
    try std.testing.expectEqual(2, pin.id);
    try std.testing.expect(pin.pinned);
    try change(h.db, .{ .pin = pin });
    try std.testing.expectError(error.ClipboardChanged, change(h.db, .{ .pin = pin }));
    try change(h.db, .{ .remove = recent });
    try h.begin("text/plain", time.time(null));
    try std.testing.expect(try h.append("new"));
    try h.finish(time.time(null));
    try std.testing.expectEqual(recent.id, h.id);
    try std.testing.expectError(error.ClipboardChanged, change(h.db, .{ .remove = recent }));
    snapshot.len = 0;
    try readSnapshot(h.db, snapshot, &cancelled);
    try std.testing.expectEqual(2, snapshot.len);
    try std.testing.expectEqualStrings("new", snapshot.entries[0].title());
    try std.testing.expect(!snapshot.entries[1].key.pinned);
    try history.exec(h.db, "UPDATE copies SET created=unixepoch()-86400");
    try std.testing.expectError(error.ClipboardChanged, change(h.db, .{ .remove = snapshot.entries[0].key }));
}

test "detail preserves multiple lines without accepting terminal or bidi controls" {
    const t = std.testing;
    var out: [detail_limit]u8 = undefined;
    const source = "one\ntwo\tthree\x1b\xe2\x80\xae\nfour";
    const n = cleanDetail(&out, source);
    try t.expectEqualStrings("one\ntwo three\nfour", out[0..n]);
}

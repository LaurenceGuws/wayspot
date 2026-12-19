//! Admits notifications and owns live identity, retained records and durable JSONL storage.

const std = @import("std");
const builtin = @import("builtin");
const audio = @import("sound.zig");

const app_name_capacity = 256;
const app_icon_capacity = 1024;
/// Maximum bytes retained from the optional desktop-entry hint.
pub const desktop_entry_capacity = @import("../apps/desktop_files.zig").id_capacity;
const summary_capacity = 1024;
const body_capacity = 16 * 1024;

/// Borrows all text from the caller until admission returns.
pub const Request = struct {
    replaces_id: u32,
    app_name: []const u8,
    app_icon: []const u8,
    desktop_entry: []const u8 = "",
    image_path: []const u8 = "",
    summary: []const u8,
    body: []const u8,
    expire_timeout: i32,
    sound: audio.Hints = .{},
};

const timeout_default_ms: u32 = 5_000;
/// Maximum lifetime of a displayed notification, including persistent requests.
pub const timeout_max_ms: u32 = 60_000;
const Generation = u64;

/// An id and its exact replacement generation.
pub const Key = struct {
    id: u32,
    generation: Generation,
};

/// Owned visible text that survives message release and history eviction.
pub const Presentation = struct {
    id: u32,
    generation: Generation,
    storage: []u8,
    app_name: []const u8,
    app_icon: []const u8,
    desktop_entry: []const u8,
    image_path: []const u8,
    summary: []const u8,
    body: []const u8,
    timeout_ms: u32,
    received_at: i64 = 0,
    sound: audio.Choice = .silent,

    /// Copy the visible fields of a validated request for independent display.
    pub fn init(allocator: std.mem.Allocator, key: Key, source: Request) error{OutOfMemory}!Presentation {
        const choice = source.sound.choose();
        const summary_end = source.app_name.len + source.summary.len;
        const body_end = summary_end + source.body.len;
        const icon_end = body_end + source.app_icon.len;
        const desktop_end = icon_end + source.desktop_entry.len;
        const visible_len = desktop_end + source.image_path.len;
        const storage = try allocator.alloc(u8, visible_len + choice.text().len);
        @memcpy(storage[0..source.app_name.len], source.app_name);
        @memcpy(storage[source.app_name.len..summary_end], source.summary);
        @memcpy(storage[summary_end..body_end], source.body);
        @memcpy(storage[body_end..icon_end], source.app_icon);
        @memcpy(storage[icon_end..desktop_end], source.desktop_entry);
        @memcpy(storage[desktop_end..visible_len], source.image_path);
        @memcpy(storage[visible_len..], choice.text());
        return .{
            .id = key.id,
            .generation = key.generation,
            .storage = storage,
            .app_name = storage[0..source.app_name.len],
            .summary = storage[source.app_name.len..summary_end],
            .body = storage[summary_end..body_end],
            .app_icon = storage[body_end..icon_end],
            .desktop_entry = storage[icon_end..desktop_end],
            .image_path = storage[desktop_end..visible_len],
            .sound = switch (choice) {
                .silent => .silent,
                .theme => .{ .theme = storage[visible_len..] },
                .file => .{ .file = storage[visible_len..] },
            },
            .timeout_ms = if (source.expire_timeout < 0)
                timeout_default_ms
            else if (source.expire_timeout == 0)
                timeout_max_ms
            else
                @min(@as(u32, @intCast(source.expire_timeout)), timeout_max_ms),
        };
    }

    /// Free both text slices through their one backing allocation.
    pub fn deinit(value: *Presentation, allocator: std.mem.Allocator) void {
        allocator.free(value.storage);
        value.* = undefined;
    }
};

fn validateRequest(request: Request) Error!void {
    try validateField(request.app_name, app_name_capacity);
    try validateField(request.app_icon, app_icon_capacity);
    try validateField(request.desktop_entry, desktop_entry_capacity);
    try validateField(request.image_path, app_icon_capacity);
    try validateField(request.summary, summary_capacity);
    try validateField(request.body, body_capacity);
}

fn validateField(text: []const u8, limit: usize) Error!void {
    if (text.len > limit) return error.FieldTooLong;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
}

/// Maximum records in one retained history and its picker view.
pub const record_capacity = 4096;
const file_capacity = 32 * 1024 * 1024;
const line_capacity = 18_432;
const retention_seconds: i64 = 30 * 24 * 60 * 60;

/// Bounded notification admission, retained-state and persistence failures.
pub const Error = error{
    OutOfMemory,
    InvalidUtf8,
    FieldTooLong,
    IdExhausted,
    GenerationExhausted,
    PathMissing,
    HistoryOpenFailed,
    HistoryAlreadyOwned,
    HistoryLockFailed,
    HistoryReadFailed,
    HistoryCorrupt,
    HistoryTooLarge,
    LineTooLong,
    HistoryIdExhausted,
    HistoryWriteFailed,
    HistorySyncFailed,
    HistoryReplaceFailed,
    HistoryCleanupFailed,
    ClockInvalid,
};

/// Record owns exactly the retained text and its complete encoded line length.
pub const Record = struct {
    received_unix_seconds: i64,
    history_id: u64,
    storage: []u8,
    app_name: []u8,
    summary: []u8,
    body: []u8,
    line_bytes: usize,

    fn init(
        allocator: std.mem.Allocator,
        received_unix_seconds: i64,
        history_id: u64,
        app_name: []const u8,
        summary: []const u8,
        body: []const u8,
    ) Error!Record {
        if (received_unix_seconds < 0 or history_id == 0) return error.HistoryCorrupt;
        const storage = allocator.alloc(u8, app_name.len + summary.len + body.len) catch {
            return error.OutOfMemory;
        };
        errdefer allocator.free(storage);
        var offset: usize = 0;
        const record = Record{
            .received_unix_seconds = received_unix_seconds,
            .history_id = history_id,
            .storage = storage,
            .app_name = copy(storage, &offset, app_name),
            .summary = copy(storage, &offset, summary),
            .body = copy(storage, &offset, body),
            .line_bytes = 0,
        };
        var result = record;
        result.line_bytes = try lineLength(result);
        return result;
    }

    fn deinit(record: *Record, allocator: std.mem.Allocator) void {
        allocator.free(record.storage);
        record.* = undefined;
    }
};

const Active = struct {
    notification_id: u32,
    generation: Generation,
    history_id: u64,
};

/// History owns oldest-first retained records and runtime-only active-id associations.
pub const History = struct {
    records: [record_capacity]?Record = @splat(null),
    count: usize = 0,
    file_bytes: usize = 0,
    next_history_id: u64 = 1,
    active: ?Active = null,

    /// Releases all owned records, including a partially constructed parse.
    /// Uses the allocator that supplied the retained record allocations.
    pub fn deinit(history: *History, allocator: std.mem.Allocator) void {
        // A failed parse has not necessarily reached its final retention bounds.
        std.debug.assert(history.count <= record_capacity);
        for (history.records[0..history.count]) |*slot| slot.*.?.deinit(allocator);
        history.* = .{};
    }

    // Adds or replaces one accepted notification, then prunes oldest records.
    fn accepted(
        history: *History,
        allocator: std.mem.Allocator,
        now: i64,
        key: Key,
        source: Request,
        replaces: bool,
    ) Error!void {
        history.assertValid();
        const replacing = replaces and history.active != null and
            history.active.?.notification_id == key.id;
        const history_id = if (replacing)
            history.active.?.history_id
        else blk: {
            if (history.next_history_id == std.math.maxInt(u64)) {
                return error.HistoryIdExhausted;
            }
            break :blk history.next_history_id;
        };
        var record = try Record.init(
            allocator,
            now,
            history_id,
            source.app_name,
            source.summary,
            source.body,
        );
        errdefer record.deinit(allocator);

        if (history.findRecord(history_id)) |index| history.removeRecord(allocator, index);
        history.retain(allocator, record);
        history.active = .{
            .notification_id = key.id,
            .generation = key.generation,
            .history_id = history_id,
        };
        if (!replacing) history.next_history_id += 1;
        history.prune(allocator, now);
        history.assertValid();
    }

    // Forgets the runtime-only association for one closed Freedesktop id.
    fn closed(history: *History, key: Key) bool {
        if (history.active == null or
            history.active.?.notification_id != key.id or
            history.active.?.generation != key.generation) return false;
        history.active = null;
        history.assertValid();
        return true;
    }

    fn append(history: *History, record: Record) void {
        std.debug.assert(history.count < history.records.len);
        history.records[history.count] = record;
        history.count += 1;
        history.file_bytes += record.line_bytes;
    }

    fn retain(history: *History, allocator: std.mem.Allocator, record: Record) void {
        if (history.count == history.records.len) {
            // A new record at the same timestamp follows the existing ones.
            // Drop it only when its timestamp is strictly older than the floor.
            if (record.received_unix_seconds < history.records[0].?.received_unix_seconds) {
                var discarded = record;
                discarded.deinit(allocator);
                return;
            }
            history.removeRecord(allocator, 0);
        }
        var index = history.count;
        while (index > 0 and
            history.records[index - 1].?.received_unix_seconds > record.received_unix_seconds)
        {
            history.records[index] = history.records[index - 1];
            index -= 1;
        }
        history.records[index] = record;
        history.count += 1;
        history.file_bytes += record.line_bytes;
    }

    fn prune(history: *History, allocator: std.mem.Allocator, now: i64) void {
        const cutoff = if (now >= retention_seconds) now - retention_seconds else 0;
        while (history.count > 0 and history.records[0].?.received_unix_seconds < cutoff) {
            history.removeRecord(allocator, 0);
        }
        while (history.count > record_capacity or history.file_bytes > file_capacity) {
            history.removeRecord(allocator, 0);
        }
    }

    fn removeRecord(history: *History, allocator: std.mem.Allocator, index: usize) void {
        std.debug.assert(index < history.count);
        history.file_bytes -= history.records[index].?.line_bytes;
        history.records[index].?.deinit(allocator);
        var cursor = index;
        while (cursor + 1 < history.count) : (cursor += 1) {
            history.records[cursor] = history.records[cursor + 1];
        }
        history.count -= 1;
        history.records[history.count] = null;
    }

    fn findRecord(history: *const History, history_id: u64) ?usize {
        for (history.records[0..history.count], 0..) |slot, index| {
            if (slot.?.history_id == history_id) return index;
        }
        return null;
    }

    /// Check bounds and the retained identity ordering after an intake turn.
    pub fn assertValid(history: *const History) void {
        std.debug.assert(history.count <= record_capacity);
        std.debug.assert(history.next_history_id != 0);
        if (history.active) |active| {
            std.debug.assert(active.notification_id != 0);
            std.debug.assert(active.generation != 0);
            // Retention and the live notification lifetime are independent.
            // A clock rollback can evict the active record; replacements still
            // use its reserved history id, and closure still uses its key.
            std.debug.assert(active.history_id != 0);
            std.debug.assert(active.history_id < history.next_history_id);
        }
        var bytes: usize = 0;
        for (history.records, 0..) |slot, index| {
            std.debug.assert((index < history.count) == (slot != null));
            const record = slot orelse continue;
            std.debug.assert(record.history_id != 0);
            std.debug.assert(record.line_bytes <= line_capacity);
            if (index > 0) {
                std.debug.assert(
                    history.records[index - 1].?.received_unix_seconds <=
                        record.received_unix_seconds,
                );
            }
            bytes += record.line_bytes;
            for (history.records[index + 1 .. history.count]) |other| {
                std.debug.assert(record.history_id != other.?.history_id);
            }
        }
        std.debug.assert(bytes == history.file_bytes);
        std.debug.assert(history.file_bytes <= file_capacity);
    }
};

const Wire = struct {
    received_unix_seconds: i64,
    history_id: u64,
    app_name: []const u8,
    summary: []const u8,
    body: []const u8,
};

const PublicRecord = struct {
    app_name: []const u8,
    summary: []const u8,
    body: []const u8,
};

/// Parses only a complete bounded JSONL file and publishes no partial history.
pub fn parse(allocator: std.mem.Allocator, bytes: []const u8, now: i64) Error!History {
    if (bytes.len > file_capacity) return error.HistoryTooLarge;
    if (bytes.len > 0 and bytes[bytes.len - 1] != '\n') return error.HistoryCorrupt;
    var history: History = .{};
    errdefer history.deinit(allocator);
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) {
            if (lines.peek() == null) break;
            return error.HistoryCorrupt;
        }
        if (line.len + 1 > line_capacity) return error.LineTooLong;
        // The canonical writer never emits more than this many records.
        // Do not evict during admission: duplicate identities must remain
        // detectable throughout the complete input snapshot.
        if (history.count == record_capacity) return error.HistoryTooLarge;
        var parsed = std.json.parseFromSlice(Wire, allocator, line, .{
            .allocate = .alloc_always,
            .ignore_unknown_fields = false,
            .max_value_len = line_capacity,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.HistoryCorrupt,
        };
        defer parsed.deinit();
        if (history.findRecord(parsed.value.history_id) != null) return error.HistoryCorrupt;
        validateField(parsed.value.app_name, app_name_capacity) catch return error.HistoryCorrupt;
        validateField(parsed.value.summary, summary_capacity) catch return error.HistoryCorrupt;
        validateField(parsed.value.body, body_capacity) catch return error.HistoryCorrupt;
        var record = try Record.init(
            allocator,
            parsed.value.received_unix_seconds,
            parsed.value.history_id,
            parsed.value.app_name,
            parsed.value.summary,
            parsed.value.body,
        );
        errdefer record.deinit(allocator);
        history.retain(allocator, record);
    }
    history.prune(allocator, now);
    var greatest: u64 = 0;
    for (history.records[0..history.count]) |slot| greatest = @max(greatest, slot.?.history_id);
    if (greatest == std.math.maxInt(u64)) return error.HistoryIdExhausted;
    history.next_history_id = greatest + 1;
    history.assertValid();
    return history;
}

// Reads one complete owned byte snapshot through the sole history writer.
fn load(source: *FileWriter, now: i64) Error!History {
    const bytes = try source.read();
    defer source.allocator.free(bytes);
    return parse(source.allocator, bytes, now);
}

fn encode(allocator: std.mem.Allocator, history: *const History) Error![]u8 {
    history.assertValid();
    const bytes = allocator.alloc(u8, history.file_bytes) catch return error.OutOfMemory;
    errdefer allocator.free(bytes);
    var writer: std.Io.Writer = .fixed(bytes);
    for (history.records[0..history.count]) |slot| writeLine(&writer, slot.?) catch {
        return error.HistoryCorrupt;
    };
    std.debug.assert(writer.buffered().len == bytes.len);
    return bytes;
}

/// Formats one complete newest-first public view before any caller writes it.
pub fn format(allocator: std.mem.Allocator, history: *const History) Error![]u8 {
    history.assertValid();
    var length: usize = 0;
    var line: [line_capacity]u8 = undefined;
    for (history.records[0..history.count]) |slot| {
        var writer: std.Io.Writer = .fixed(&line);
        writePublicLine(&writer, slot.?) catch return error.LineTooLong;
        length = std.math.add(usize, length, writer.buffered().len) catch {
            return error.HistoryTooLarge;
        };
        if (length > file_capacity) return error.HistoryTooLarge;
    }
    const bytes = allocator.alloc(u8, length) catch return error.OutOfMemory;
    errdefer allocator.free(bytes);
    var writer: std.Io.Writer = .fixed(bytes);
    var index = history.count;
    while (index > 0) {
        index -= 1;
        writePublicLine(&writer, history.records[index].?) catch return error.HistoryCorrupt;
    }
    std.debug.assert(writer.buffered().len == bytes.len);
    return bytes;
}

fn lineLength(record: Record) Error!usize {
    var bytes: [line_capacity]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&bytes);
    writeLine(&writer, record) catch return error.LineTooLong;
    return writer.buffered().len;
}

fn writeLine(writer: *std.Io.Writer, record: Record) !void {
    try std.json.Stringify.value(Wire{
        .received_unix_seconds = record.received_unix_seconds,
        .history_id = record.history_id,
        .app_name = record.app_name,
        .summary = record.summary,
        .body = record.body,
    }, .{}, writer);
    try writer.writeByte('\n');
}

fn writePublicLine(writer: *std.Io.Writer, record: Record) !void {
    try std.json.Stringify.value(PublicRecord{
        .app_name = record.app_name,
        .summary = record.summary,
        .body = record.body,
    }, .{}, writer);
    try writer.writeByte('\n');
}

fn copy(storage: []u8, offset: *usize, bytes: []const u8) []u8 {
    const result = storage[offset.*..][0..bytes.len];
    @memcpy(result, bytes);
    offset.* += bytes.len;
    return result;
}

// Executes one exact temporary-write, sync, replace, and parent-sync history.
// zig-audit: acknowledge anytype
// reason: Filesystem persistence and the strict failure transcript share this exact ordering.
fn persist(source: anytype, bytes: []const u8) !void {
    try source.begin();
    source.write(bytes) catch |err| {
        source.abort() catch return error.HistoryCleanupFailed;
        return err;
    };
    source.syncFile() catch |err| {
        source.abort() catch return error.HistoryCleanupFailed;
        return err;
    };
    source.adopt() catch |err| {
        source.abort() catch return error.HistoryCleanupFailed;
        return err;
    };
    try source.syncParent();
}

// Owns the private directory and at most one exclusively created temporary sibling.
const FileWriter = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    directory_path: []u8,
    directory: std.Io.Dir,
    temporary_name: [64]u8 = undefined,
    temporary_name_length: usize = 0,
    temporary: ?std.Io.File = null,

    fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        state_home: ?[]const u8,
        home: ?[]const u8,
    ) Error!FileWriter {
        const owned_path = try directoryPath(allocator, state_home, home);
        errdefer allocator.free(owned_path);
        const directory = std.Io.Dir.cwd().createDirPathOpen(io, owned_path, .{
            .open_options = .{ .iterate = true },
            .permissions = .fromMode(0o700),
        }) catch return error.HistoryOpenFailed;
        errdefer directory.close(io);
        directory.setPermissions(io, .fromMode(0o700)) catch return error.HistoryOpenFailed;
        return .{
            .allocator = allocator,
            .io = io,
            .directory_path = owned_path,
            .directory = directory,
        };
    }

    fn deinit(storage: *FileWriter) void {
        std.debug.assert(storage.temporary == null);
        storage.directory.close(storage.io);
        storage.allocator.free(storage.directory_path);
        storage.* = undefined;
    }

    const RetainedFile = struct {
        file: std.Io.File,
        stat: std.Io.File.Stat,
    };

    fn openRetained(storage: *FileWriter) Error!?RetainedFile {
        const file = (try openHistoryFile(storage.directory, storage.io)) orelse return null;
        errdefer file.close(storage.io);
        const stat = file.stat(storage.io) catch return error.HistoryReadFailed;
        if (stat.kind != .file) return error.HistoryOpenFailed;
        if (stat.size > file_capacity) return error.HistoryTooLarge;
        return .{ .file = file, .stat = stat };
    }

    fn read(storage: *FileWriter) Error![]u8 {
        const retained = (try storage.openRetained()) orelse
            return storage.allocator.alloc(u8, 0) catch error.OutOfMemory;
        const file = retained.file;
        const stat = retained.stat;
        defer file.close(storage.io);
        if (stat.permissions.toMode() & 0o7777 != 0o600) {
            file.setPermissions(storage.io, .fromMode(0o600)) catch
                return error.HistoryOpenFailed;
        }
        const size = stat.size;
        const bytes = storage.allocator.alloc(u8, @intCast(size)) catch return error.OutOfMemory;
        errdefer storage.allocator.free(bytes);
        const count = file.readPositionalAll(storage.io, bytes, 0) catch return error.HistoryReadFailed;
        if (count != bytes.len) return error.HistoryReadFailed;
        return bytes;
    }

    fn begin(storage: *FileWriter) Error!void {
        std.debug.assert(storage.temporary == null);
        std.debug.assert(storage.temporary_name_length == 0);
        // Only exclusively created names belong to this transaction.
        // A collision never authorizes unlinking someone else's entry.
        for (0..4) |_| {
            var random: [8]u8 = undefined;
            storage.io.random(&random);
            const name = std.fmt.bufPrint(
                &storage.temporary_name,
                "notifications.{d}.{x}.tmp",
                .{ std.os.linux.getpid(), std.mem.readInt(u64, &random, .little) },
            ) catch return error.HistoryOpenFailed;
            const temporary = storage.directory.createFile(storage.io, name, .{
                .permissions = .fromMode(0o600),
                .exclusive = true,
            }) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return error.HistoryOpenFailed,
            };
            storage.temporary = temporary;
            storage.temporary_name_length = name.len;
            // The process umask may have removed owner permission bits.
            temporary.setPermissions(storage.io, .fromMode(0o600)) catch {
                try storage.abort();
                return error.HistoryOpenFailed;
            };
            return;
        }
        return error.HistoryOpenFailed;
    }

    fn write(storage: *FileWriter, bytes: []const u8) Error!void {
        const temporary = storage.temporary orelse return error.HistoryWriteFailed;
        temporary.writeStreamingAll(storage.io, bytes) catch return error.HistoryWriteFailed;
    }

    fn syncFile(storage: *FileWriter) Error!void {
        const temporary = storage.temporary orelse return error.HistorySyncFailed;
        temporary.sync(storage.io) catch return error.HistorySyncFailed;
    }

    fn adopt(storage: *FileWriter) Error!void {
        const temporary = storage.temporary orelse return error.HistoryReplaceFailed;
        temporary.close(storage.io);
        storage.temporary = null;
        storage.directory.rename(
            storage.temporary_name[0..storage.temporary_name_length],
            storage.directory,
            "notifications.jsonl",
            storage.io,
        ) catch return error.HistoryReplaceFailed;
        storage.temporary_name_length = 0;
    }

    // Borrows the existing directory descriptor; never close this File view.
    fn directoryFile(storage: *const FileWriter) std.Io.File {
        return .{ .handle = storage.directory.handle, .flags = .{ .nonblocking = false } };
    }

    fn syncParent(storage: *FileWriter) Error!void {
        storage.directoryFile().sync(storage.io) catch return error.HistorySyncFailed;
    }

    fn abort(storage: *FileWriter) Error!void {
        if (storage.temporary_name_length == 0) return;
        if (storage.temporary) |temporary| {
            temporary.close(storage.io);
            storage.temporary = null;
        }
        storage.directory.deleteFile(
            storage.io,
            storage.temporary_name[0..storage.temporary_name_length],
        ) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return error.HistoryCleanupFailed,
        };
        storage.temporary_name_length = 0;
    }
};

fn directoryPath(
    allocator: std.mem.Allocator,
    state_home: ?[]const u8,
    home: ?[]const u8,
) Error![]u8 {
    if (state_home) |path| {
        if (path.len > 0 and std.fs.path.isAbsolute(path)) {
            return std.fs.path.join(allocator, &.{ path, "wayspot" }) catch error.OutOfMemory;
        }
    }
    const path = home orelse return error.PathMissing;
    if (path.len == 0 or !std.fs.path.isAbsolute(path)) return error.PathMissing;
    return std.fs.path.join(allocator, &.{ path, ".local", "state", "wayspot" }) catch error.OutOfMemory;
}

// The std.Io open options cannot request O_NONBLOCK for a plain read.
// Keep the existing regular-file symlink semantics, but never wait for a
// FIFO peer. Both callers stat the actual opened target before using it.
fn openHistoryFile(directory: std.Io.Dir, io: std.Io) Error!?std.Io.File {
    const linux = std.os.linux;
    while (true) {
        const result = linux.openat(directory.handle, "notifications.jsonl", .{
            .ACCMODE = .RDONLY,
            .CLOEXEC = true,
            .NONBLOCK = true,
            .NOCTTY = true,
        }, 0);
        switch (linux.errno(result)) {
            .SUCCESS => return .{
                .handle = @intCast(result),
                .flags = .{ .nonblocking = true },
            },
            .NOENT => return null,
            .INTR => {
                io.checkCancel() catch return error.HistoryOpenFailed;
                continue;
            },
            else => return error.HistoryOpenFailed,
        }
    }
}

const ReadStat = struct {
    kind: std.Io.File.Kind,
    mode: u16,
    size: u64,
};

/// Reads one complete retained byte snapshot and closes each opened handle once.
// zig-audit: acknowledge anytype
// reason: Filesystem read-only handles and the strict read transcript share this lifetime.
fn readRetained(source: anytype, allocator: std.mem.Allocator) Error!?[]u8 {
    if (!try source.openDirectory()) return null;
    defer source.closeDirectory();
    const directory = try source.statDirectory();
    if (directory.kind != .directory or directory.mode != 0o700) return error.HistoryOpenFailed;

    if (!try source.openFile()) return null;
    defer source.closeFile();
    const file = try source.statFile();
    if (file.kind != .file or file.mode != 0o600) return error.HistoryOpenFailed;
    if (file.size > file_capacity) return error.HistoryTooLarge;

    const bytes = allocator.alloc(u8, @intCast(file.size)) catch return error.OutOfMemory;
    errdefer allocator.free(bytes);
    if (try source.read(bytes) != bytes.len) return error.HistoryReadFailed;
    return bytes;
}

/// Owns read-only handles for the one retained notification file.
const FileReader = struct {
    io: std.Io,
    path: []const u8,
    directory: ?std.Io.Dir = null,
    file: ?std.Io.File = null,

    fn openDirectory(storage: *FileReader) Error!bool {
        std.debug.assert(storage.directory == null);
        storage.directory = std.Io.Dir.cwd().openDir(storage.io, storage.path, .{
            .follow_symlinks = true,
        }) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return error.HistoryOpenFailed,
        };
        return true;
    }

    fn statDirectory(storage: *FileReader) Error!ReadStat {
        const stat = (storage.directory orelse return error.HistoryOpenFailed).stat(storage.io) catch {
            return error.HistoryOpenFailed;
        };
        return statValue(stat);
    }

    fn openFile(storage: *FileReader) Error!bool {
        std.debug.assert(storage.file == null);
        const directory = storage.directory orelse return error.HistoryOpenFailed;
        storage.file = try openHistoryFile(directory, storage.io);
        return storage.file != null;
    }

    fn statFile(storage: *FileReader) Error!ReadStat {
        const stat = (storage.file orelse return error.HistoryOpenFailed).stat(storage.io) catch {
            return error.HistoryReadFailed;
        };
        return statValue(stat);
    }

    fn read(storage: *FileReader, bytes: []u8) Error!usize {
        const file = storage.file orelse return error.HistoryReadFailed;
        return file.readPositionalAll(storage.io, bytes, 0) catch error.HistoryReadFailed;
    }

    fn closeFile(storage: *FileReader) void {
        // zig-audit: acknowledge orelse_unreachable
        // reason: readRetained defers this close only after a successful openFile.
        const file = storage.file orelse unreachable;
        file.close(storage.io);
        storage.file = null;
    }

    fn closeDirectory(storage: *FileReader) void {
        std.debug.assert(storage.file == null);
        // zig-audit: acknowledge orelse_unreachable
        // reason: readRetained defers this close only after a successful openDirectory.
        const directory = storage.directory orelse unreachable;
        directory.close(storage.io);
        storage.directory = null;
    }
};

fn statValue(stat: std.Io.File.Stat) ReadStat {
    return .{
        .kind = stat.kind,
        .mode = @intCast(stat.permissions.toMode() & 0o777),
        .size = stat.size,
    };
}

/// Reads and prunes retained records without creating or changing filesystem state.
///
/// Path and file symlinks are followed here. Privacy and regular-file checks
/// apply to the opened targets, avoiding a separate path-stat race.
pub fn inspect(
    allocator: std.mem.Allocator,
    io: std.Io,
    state_home: ?[]const u8,
    home: ?[]const u8,
) Error!History {
    const path = try directoryPath(allocator, state_home, home);
    defer allocator.free(path);
    var storage = FileReader{ .io = io, .path = path };
    const bytes = try readRetained(&storage, allocator) orelse return .{};
    defer allocator.free(bytes);
    std.debug.assert(storage.directory == null);
    std.debug.assert(storage.file == null);
    return parse(allocator, bytes, try unixSeconds(io));
}

/// Owner keeps retained memory and its canonical file synchronized in the service.
const Durability = struct {
    dirty: bool = false,
    failure: ?Error = null,

    fn mark(durability: *Durability) void {
        durability.dirty = true;
    }

    fn begin(durability: *Durability) !bool {
        if (durability.failure) |err| return err;
        return durability.dirty;
    }

    fn succeeded(durability: *Durability) void {
        std.debug.assert(durability.dirty);
        std.debug.assert(durability.failure == null);
        durability.dirty = false;
    }

    fn failed(durability: *Durability, err: Error) void {
        std.debug.assert(durability.dirty);
        std.debug.assert(durability.failure == null);
        durability.failure = err;
    }
};

/// Single writer of the active identity and its bounded retained history.
pub const Owner = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    history: History,
    storage: FileWriter,
    durability: Durability = .{},
    last_id: u32 = 0,
    next_generation: Generation = 1,

    /// Open the state directory without adopting history before bus ownership.
    pub fn init(
        allocator: std.mem.Allocator,
        io: std.Io,
        state_home: ?[]const u8,
        home: ?[]const u8,
    ) Error!Owner {
        var storage = try FileWriter.init(allocator, io, state_home, home);
        errdefer storage.deinit();
        // Preserve immediate wrong-kind/oversize rejection without adopting
        // a snapshot before the notification bus name is owned.
        if (try storage.openRetained()) |retained| retained.file.close(io);
        return .{
            .allocator = allocator,
            .io = io,
            .history = .{},
            .storage = storage,
        };
    }

    /// Lock the writer directory and adopt the latest canonical snapshot.
    pub fn acquireHistory(owner: *Owner) Error!void {
        std.debug.assert(owner.history.active == null);
        std.debug.assert(owner.durability.failure == null);
        const directory = owner.storage.directoryFile();
        const locked = directory.tryLock(owner.io, .exclusive) catch return error.HistoryLockFailed;
        if (!locked) return error.HistoryAlreadyOwned;
        errdefer directory.unlock(owner.io);

        var history = try load(&owner.storage, try unixSeconds(owner.io));
        // Keep process-local allocated identities monotonic across reconnects.
        history.next_history_id = @max(history.next_history_id, owner.history.next_history_id);
        owner.history.deinit(owner.allocator);
        owner.history = history;
        owner.durability.mark();
    }

    /// Release the writer lease after the final flush.
    pub fn releaseHistory(owner: *Owner) void {
        owner.storage.directoryFile().unlock(owner.io);
    }

    /// Release the retained records and directory handles.
    pub fn deinit(owner: *Owner) void {
        owner.history.deinit(owner.allocator);
        owner.storage.deinit();
        owner.* = undefined;
    }

    /// Publish a dirty snapshot or propagate the first durability failure.
    pub fn flush(owner: *Owner) Error!void {
        if (!try owner.durability.begin()) return;
        const bytes = encode(owner.allocator, &owner.history) catch |err| {
            owner.durability.failed(err);
            return err;
        };
        defer owner.allocator.free(bytes);
        persist(&owner.storage, bytes) catch |err| {
            owner.durability.failed(err);
            return err;
        };
        owner.durability.succeeded();
    }

    /// Validate and copy borrowed fields before publishing a new active identity.
    pub fn accept(owner: *Owner, request: Request) Error!Accepted {
        return owner.acceptAt(request, try unixSeconds(owner.io));
    }

    /// Admit at a supplied wall time so clock changes are reproducible.
    pub fn acceptAt(owner: *Owner, request: Request, now: i64) Error!Accepted {
        try validateRequest(request);
        const current = owner.history.active;
        const replaces = request.replaces_id != 0 and current != null and
            request.replaces_id == current.?.notification_id;
        const id = if (replaces) request.replaces_id else try owner.nextId();
        const generation = owner.next_generation;
        if (generation == std.math.maxInt(Generation)) return error.GenerationExhausted;
        const key: Key = .{ .id = id, .generation = generation };
        var presentation = try Presentation.init(owner.allocator, key, request);
        presentation.received_at = now;
        errdefer presentation.deinit(owner.allocator);
        try owner.history.accepted(owner.allocator, now, key, request, replaces);
        owner.durability.mark();
        owner.next_generation += 1;
        if (!replaces) owner.last_id = id;
        return .{
            .presentation = presentation,
            .displaced = if (!replaces and current != null) .{
                .id = current.?.notification_id,
                .generation = current.?.generation,
            } else null,
        };
    }

    /// Look up the current generation for a client close request.
    pub fn activeKey(owner: *const Owner, id: u32) ?Key {
        const active = owner.history.active orelse return null;
        if (active.notification_id != id) return null;
        return .{ .id = id, .generation = active.generation };
    }

    fn nextId(owner: *Owner) Error!u32 {
        const active_id = if (owner.history.active) |active| active.notification_id else 0;
        var id = owner.last_id;
        for (0..2) |_| {
            id +%= 1;
            if (id == 0) id = 1;
            if (id != active_id) return id;
        }
        return error.IdExhausted;
    }

    /// Retire only the active generation and mark its history dirty.
    pub fn close(owner: *Owner, key: Key) bool {
        if (!owner.history.closed(key)) return false;
        owner.durability.mark();
        return true;
    }
};

/// Transfers the presentation to the caller and identifies any displaced generation.
pub const Accepted = struct {
    presentation: Presentation,
    displaced: ?Key,
};

test "admission owns text independently of the bus message and retained history" {
    const allocator = std.testing.allocator;
    var owner = testOwner(allocator);
    var app = "app".*;
    var summary = "summary".*;
    var body = "body".*;
    var request = testRequest(0, &summary);
    request.app_name = &app;
    request.body = &body;
    var accepted = try owner.acceptAt(request, 1);
    defer accepted.presentation.deinit(allocator);
    {
        defer owner.history.deinit(allocator);
        @memset(&app, 'x');
        @memset(&summary, 'x');
        @memset(&body, 'x');
        const record = owner.history.records[0].?;
        try std.testing.expectEqualStrings("app", record.app_name);
        try std.testing.expectEqualStrings("summary", record.summary);
        try std.testing.expectEqualStrings("body", record.body);
    }
    try std.testing.expectEqualStrings("summary", accepted.presentation.summary);
    try std.testing.expectEqualStrings("body", accepted.presentation.body);
}

/// In-memory fixture for admission tests. Only history is initialized for cleanup.
pub fn testOwner(allocator: std.mem.Allocator) Owner {
    return .{
        .allocator = allocator,
        .io = std.testing.io,
        .history = .{},
        .storage = undefined,
    };
}

test "one active identity replaces in place and a new identity displaces once" {
    var owner = testOwner(std.testing.allocator);
    defer owner.history.deinit(std.testing.allocator);
    var first = try owner.acceptAt(testRequest(0, "first"), 1);
    defer first.presentation.deinit(std.testing.allocator);
    try std.testing.expect(owner.durability.dirty);
    try std.testing.expectEqual(@as(u32, 1), first.presentation.id);
    try std.testing.expectEqual(@as(Generation, 1), first.presentation.generation);
    try std.testing.expectEqual(@as(?Key, null), first.displaced);

    owner.durability.dirty = false;
    var replacement = try owner.acceptAt(testRequest(1, "replacement"), 2);
    defer replacement.presentation.deinit(std.testing.allocator);
    try std.testing.expect(owner.durability.dirty);
    try std.testing.expectEqual(@as(u32, 1), replacement.presentation.id);
    try std.testing.expectEqual(@as(Generation, 2), replacement.presentation.generation);
    try std.testing.expectEqual(@as(?Key, null), replacement.displaced);
    try std.testing.expectEqual(@as(usize, 1), owner.history.count);

    var newest = try owner.acceptAt(testRequest(0, "newest"), 3);
    defer newest.presentation.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 2), newest.presentation.id);
    try std.testing.expectEqual(Key{ .id = 1, .generation = 2 }, newest.displaced.?);
    try std.testing.expectEqual(@as(u32, 2), owner.history.active.?.notification_id);
}

test "stale replacement generation cannot close the current same id" {
    var owner = testOwner(std.testing.allocator);
    defer owner.history.deinit(std.testing.allocator);
    var first = try owner.acceptAt(testRequest(0, "first"), 1);
    defer first.presentation.deinit(std.testing.allocator);
    var replacement = try owner.acceptAt(testRequest(1, "replacement"), 2);
    defer replacement.presentation.deinit(std.testing.allocator);
    owner.durability.dirty = false;
    try std.testing.expect(!owner.close(.{ .id = 1, .generation = first.presentation.generation }));
    try std.testing.expect(!owner.durability.dirty);
    try std.testing.expectEqual(replacement.presentation.generation, owner.history.active.?.generation);
    try std.testing.expect(owner.close(.{ .id = 1, .generation = replacement.presentation.generation }));
    try std.testing.expect(owner.durability.dirty);
    try std.testing.expect(owner.history.active == null);
}

test "generation never wraps and exhaustion changes no state" {
    var owner = testOwner(std.testing.allocator);
    defer owner.history.deinit(std.testing.allocator);
    owner.next_generation = std.math.maxInt(Generation) - 1;
    var last = try owner.acceptAt(testRequest(0, "last"), 1);
    defer last.presentation.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.math.maxInt(Generation) - 1, last.presentation.generation);
    const count = owner.history.count;
    try std.testing.expectError(
        error.GenerationExhausted,
        owner.acceptAt(testRequest(last.presentation.id, "rejected"), 2),
    );
    try std.testing.expectEqual(count, owner.history.count);
    try std.testing.expectEqual(last.presentation.generation, owner.history.active.?.generation);
}

test "accept allocation failures publish no partial identity or history" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, acceptAllocationFailure, .{});
}

fn acceptAllocationFailure(allocator: std.mem.Allocator) !void {
    var owner = testOwner(allocator);
    defer owner.history.deinit(allocator);
    var accepted = owner.acceptAt(testRequest(0, "complete"), 1) catch |err| {
        try std.testing.expectEqual(@as(usize, 0), owner.history.count);
        try std.testing.expect(owner.history.active == null);
        try std.testing.expect(!owner.durability.dirty);
        return err;
    };
    defer accepted.presentation.deinit(allocator);
}

test "presentation timeout has exact default persistent and maximum bounds" {
    var value = testRequest(0, "timeout");
    inline for (.{
        .{ -1, timeout_default_ms },
        .{ 0, timeout_max_ms },
        .{ 1, 1 },
        .{ 60_000, timeout_max_ms },
        .{ std.math.maxInt(i32), timeout_max_ms },
    }) |case| {
        value.expire_timeout = case[0];
        var presentation = try Presentation.init(std.testing.allocator, .{ .id = 1, .generation = 1 }, value);
        defer presentation.deinit(std.testing.allocator);
        try std.testing.expectEqual(@as(u32, case[1]), presentation.timeout_ms);
    }
}

test "request fields accept exact bounds and reject one extra atomically" {
    var app_name: [app_name_capacity]u8 = @splat('a');
    var app_icon: [app_icon_capacity]u8 = @splat('i');
    var summary: [summary_capacity]u8 = @splat('s');
    var body: [body_capacity]u8 = @splat('b');
    try validateRequest(.{
        .replaces_id = 0,
        .app_name = &app_name,
        .app_icon = &app_icon,
        .summary = &summary,
        .body = &body,
        .expire_timeout = -1,
    });
    var too_long: [summary_capacity + 1]u8 = @splat('x');
    try std.testing.expectError(
        error.FieldTooLong,
        validateRequest(testRequest(0, &too_long)),
    );
    try std.testing.expectError(
        error.InvalidUtf8,
        validateRequest(testRequest(0, &.{0xff})),
    );
}

/// A borrowed request for notification and service tests.
pub fn testRequest(replaces_id: u32, summary: []const u8) Request {
    return .{
        .replaces_id = replaces_id,
        .app_name = "app",
        .app_icon = "",
        .summary = summary,
        .body = "body",
        .expire_timeout = -1,
    };
}

fn unixSeconds(io: std.Io) Error!i64 {
    const nanoseconds = std.Io.Clock.real.now(io).nanoseconds;
    if (nanoseconds < 0) return error.ClockInvalid;
    const seconds = @divFloor(nanoseconds, std.time.ns_per_s);
    if (seconds > std.math.maxInt(i64)) return error.ClockInvalid;
    return @intCast(seconds);
}

test "new records replace active identity and close ends replacement identity" {
    var history: History = .{};
    defer history.deinit(std.testing.allocator);
    const first = testRequest(0, "first");
    try history.accepted(std.testing.allocator, 100, .{ .id = 7, .generation = 7 }, first, false);
    try std.testing.expectEqual(@as(u64, 1), history.records[0].?.history_id);
    const replacement = testRequest(0, "replacement");
    try history.accepted(std.testing.allocator, 200, .{ .id = 7, .generation = 7 }, replacement, true);
    try std.testing.expectEqual(@as(usize, 1), history.count);
    try std.testing.expectEqual(@as(u64, 1), history.records[0].?.history_id);
    try std.testing.expectEqualStrings("replacement", history.records[0].?.summary);
    try std.testing.expect(history.closed(.{ .id = 7, .generation = 7 }));
    try history.accepted(std.testing.allocator, 300, .{ .id = 7, .generation = 7 }, replacement, true);
    try std.testing.expectEqual(@as(u64, 2), history.records[1].?.history_id);
}

test "age is strict and JSONL round trips escaped private text" {
    var history: History = .{};
    defer history.deinit(std.testing.allocator);
    const first = testRequest(0, "quote \" slash \\\\");
    try history.accepted(std.testing.allocator, 10, .{ .id = 1, .generation = 1 }, first, false);
    const bytes = try encode(std.testing.allocator, &history);
    defer std.testing.allocator.free(bytes);
    var retained = try parse(std.testing.allocator, bytes, 10 + retention_seconds);
    defer retained.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), retained.count);
    var pruned = try parse(std.testing.allocator, bytes, 11 + retention_seconds);
    defer pruned.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 0), pruned.count);
}

test "public JSONL is complete newest first and excludes retained identity" {
    var history: History = .{};
    defer history.deinit(std.testing.allocator);
    const first = testRequest(0, "first\nline");
    try history.accepted(std.testing.allocator, 10, .{ .id = 1, .generation = 1 }, first, false);
    const second = testRequest(0, "quote \" and $HOME");
    try history.accepted(std.testing.allocator, 20, .{ .id = 2, .generation = 2 }, second, false);
    const bytes = try format(std.testing.allocator, &history);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqualStrings(
        "{\"app_name\":\"app\",\"summary\":\"quote \\\" and $HOME\",\"body\":\"body\"}\n" ++
            "{\"app_name\":\"app\",\"summary\":\"first\\nline\",\"body\":\"body\"}\n",
        bytes,
    );
    try std.testing.expect(std.mem.indexOf(u8, bytes, "history_id") == null);
    try std.testing.expect(std.mem.indexOf(u8, bytes, "received_unix_seconds") == null);
}

test "empty public history is empty output" {
    const history: History = .{};
    const bytes = try format(std.testing.allocator, &history);
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 0), bytes.len);
}

test "retained fields obey the same byte limits as incoming notifications" {
    inline for (.{
        .{ @as([app_name_capacity + 1]u8, @splat('a')), "", "" },
        .{ "", @as([summary_capacity + 1]u8, @splat('s')), "" },
        .{ "", "", @as([body_capacity + 1]u8, @splat('b')) },
    }) |fields| {
        const line = "{\"received_unix_seconds\":1,\"history_id\":1,\"app_name\":\"" ++
            fields[0] ++ "\",\"summary\":\"" ++ fields[1] ++ "\",\"body\":\"" ++ fields[2] ++ "\"}\n";
        try std.testing.expectError(error.HistoryCorrupt, parse(std.testing.allocator, line, 1));
    }
}

test "corrupt incomplete oversized and duplicate input publishes no history" {
    try std.testing.expectError(error.HistoryCorrupt, parse(std.testing.allocator, "{}", 0));
    var oversized: [line_capacity + 1]u8 = @splat('x');
    oversized[oversized.len - 1] = '\n';
    try std.testing.expectError(error.LineTooLong, parse(std.testing.allocator, &oversized, 0));
    const line =
        \\{"received_unix_seconds":1,"history_id":1,"app_name":"a","summary":"s","body":"b"}
    ;
    const duplicate = try std.fmt.allocPrint(std.testing.allocator, "{s}\n{s}\n", .{ line, line });
    defer std.testing.allocator.free(duplicate);
    try std.testing.expectError(error.HistoryCorrupt, parse(std.testing.allocator, duplicate, 0));
}

test "greatest retained id allocates next and max never wraps" {
    const last_line =
        \\{"received_unix_seconds":1,"history_id":18446744073709551614,"app_name":"a","summary":"s","body":"b"}
        \\
    ;
    var last = try parse(std.testing.allocator, last_line, 1);
    defer last.deinit(std.testing.allocator);
    try std.testing.expectEqual(std.math.maxInt(u64), last.next_history_id);
    const max_line =
        \\{"received_unix_seconds":1,"history_id":18446744073709551615,"app_name":"a","summary":"s","body":"b"}
        \\
    ;
    try std.testing.expectError(error.HistoryIdExhausted, parse(std.testing.allocator, max_line, 1));
}

test "max minus one is last assignable id and reserved max fails atomically" {
    var history: History = .{ .next_history_id = std.math.maxInt(u64) - 1 };
    defer history.deinit(std.testing.allocator);
    const last = testRequest(0, "last");
    try history.accepted(std.testing.allocator, 1, .{ .id = 1, .generation = 1 }, last, false);
    try std.testing.expectEqual(std.math.maxInt(u64) - 1, history.records[0].?.history_id);
    try std.testing.expectEqual(std.math.maxInt(u64), history.next_history_id);

    const count = history.count;
    const active = history.active;
    const file_bytes = history.file_bytes;
    const rejected = testRequest(0, "rejected");
    try std.testing.expectError(
        error.HistoryIdExhausted,
        history.accepted(std.testing.allocator, 2, .{ .id = 2, .generation = 2 }, rejected, false),
    );
    try std.testing.expectEqual(count, history.count);
    try std.testing.expectEqual(active, history.active);
    try std.testing.expectEqual(file_bytes, history.file_bytes);
    try std.testing.expectEqual(std.math.maxInt(u64), history.next_history_id);
    for (history.records[0..history.count]) |slot| {
        try std.testing.expect(slot.?.history_id != std.math.maxInt(u64));
    }
    const encoded = try encode(std.testing.allocator, &history);
    defer std.testing.allocator.free(encoded);
    try std.testing.expect(std.mem.indexOf(
        u8,
        encoded,
        "\"history_id\":18446744073709551615",
    ) == null);
}

test "state path uses absolute XDG state then absolute HOME fallback" {
    const xdg = try directoryPath(std.testing.allocator, "/state", "/home/user");
    defer std.testing.allocator.free(xdg);
    try std.testing.expectEqualStrings("/state/wayspot", xdg);
    const fallback = try directoryPath(std.testing.allocator, "", "/home/user");
    defer std.testing.allocator.free(fallback);
    try std.testing.expectEqualStrings("/home/user/.local/state/wayspot", fallback);
    const relative = try directoryPath(std.testing.allocator, "relative", "/home/user");
    defer std.testing.allocator.free(relative);
    try std.testing.expectEqualStrings("/home/user/.local/state/wayspot", relative);
    try std.testing.expectError(error.PathMissing, directoryPath(std.testing.allocator, null, null));
}

test "count and byte bounds remove oldest complete records" {
    var count_history: History = .{};
    defer count_history.deinit(std.testing.allocator);
    for (1..record_capacity + 2) |id| {
        if (count_history.count == record_capacity) {
            count_history.removeRecord(std.testing.allocator, 0);
        }
        count_history.append(try Record.init(
            std.testing.allocator,
            @intCast(id),
            @intCast(id),
            "app",
            "summary",
            "body",
        ));
    }
    count_history.assertValid();
    try std.testing.expectEqual(@as(usize, record_capacity), count_history.count);
    try std.testing.expectEqual(@as(u64, 2), count_history.records[0].?.history_id);

    var body: [body_capacity]u8 = @splat('b');
    var byte_history: History = .{};
    defer byte_history.deinit(std.testing.allocator);
    for (1..record_capacity + 1) |id| {
        byte_history.append(try Record.init(
            std.testing.allocator,
            @intCast(id),
            @intCast(id),
            "app",
            "summary",
            &body,
        ));
        byte_history.prune(std.testing.allocator, @intCast(id));
    }
    byte_history.assertValid();
    try std.testing.expect(byte_history.file_bytes <= file_capacity);
    try std.testing.expect(byte_history.records[0].?.history_id > 1);
}

test "replacement allocation failure preserves the prior complete record" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, replaceAllocationFailure, .{});
}

fn replaceAllocationFailure(allocator: std.mem.Allocator) !void {
    var history: History = .{};
    defer history.deinit(allocator);
    const first = testRequest(0, "first");
    try history.accepted(allocator, 1, .{ .id = 1, .generation = 1 }, first, false);
    const replacement = testRequest(0, "replacement");
    history.accepted(allocator, 2, .{ .id = 1, .generation = 1 }, replacement, true) catch |err| {
        try std.testing.expectEqualStrings("first", history.records[0].?.summary);
        try std.testing.expectEqual(@as(u64, 1), history.records[0].?.history_id);
        return err;
    };
}

const OpenRead = enum { opened, missing, failed };
const StatRead = union(enum) { value: ReadStat, failed };
const BytesRead = union(enum) {
    complete: []const u8,
    short: usize,
    failed,
};

const ReadStep = union(enum) {
    open_directory: OpenRead,
    stat_directory: StatRead,
    open_file: OpenRead,
    stat_file: StatRead,
    read: BytesRead,
    close_file,
    close_directory,
};

const HistoryReadTranscript = struct {
    steps: []const ReadStep,
    index: usize = 0,
    directory_open: bool = false,
    file_open: bool = false,
    close_mismatch: bool = false,

    fn openDirectory(transcript: *HistoryReadTranscript) Error!bool {
        const result = switch (try transcript.next()) {
            .open_directory => |value| value,
            else => return error.HistoryOpenFailed,
        };
        return switch (result) {
            .opened => blk: {
                transcript.directory_open = true;
                break :blk true;
            },
            .missing => false,
            .failed => error.HistoryOpenFailed,
        };
    }

    fn statDirectory(transcript: *HistoryReadTranscript) Error!ReadStat {
        std.debug.assert(transcript.directory_open);
        return switch (try transcript.next()) {
            .stat_directory => |result| switch (result) {
                .value => |value| value,
                .failed => error.HistoryOpenFailed,
            },
            else => error.HistoryOpenFailed,
        };
    }

    fn openFile(transcript: *HistoryReadTranscript) Error!bool {
        std.debug.assert(transcript.directory_open);
        const result = switch (try transcript.next()) {
            .open_file => |value| value,
            else => return error.HistoryOpenFailed,
        };
        return switch (result) {
            .opened => blk: {
                transcript.file_open = true;
                break :blk true;
            },
            .missing => false,
            .failed => error.HistoryOpenFailed,
        };
    }

    fn statFile(transcript: *HistoryReadTranscript) Error!ReadStat {
        std.debug.assert(transcript.file_open);
        return switch (try transcript.next()) {
            .stat_file => |result| switch (result) {
                .value => |value| value,
                .failed => error.HistoryReadFailed,
            },
            else => error.HistoryReadFailed,
        };
    }

    fn read(transcript: *HistoryReadTranscript, bytes: []u8) Error!usize {
        std.debug.assert(transcript.file_open);
        return switch (try transcript.next()) {
            .read => |result| switch (result) {
                .complete => |source| blk: {
                    if (source.len != bytes.len) return error.HistoryReadFailed;
                    @memcpy(bytes, source);
                    break :blk bytes.len;
                },
                .short => |count| blk: {
                    if (count >= bytes.len) return error.HistoryReadFailed;
                    @memset(bytes[0..count], 0);
                    break :blk count;
                },
                .failed => error.HistoryReadFailed,
            },
            else => error.HistoryReadFailed,
        };
    }

    fn closeFile(transcript: *HistoryReadTranscript) void {
        std.debug.assert(transcript.file_open);
        defer transcript.file_open = false;
        const step = transcript.next() catch {
            transcript.close_mismatch = true;
            return;
        };
        if (step != .close_file) transcript.close_mismatch = true;
    }

    fn closeDirectory(transcript: *HistoryReadTranscript) void {
        std.debug.assert(transcript.directory_open);
        std.debug.assert(!transcript.file_open);
        defer transcript.directory_open = false;
        const step = transcript.next() catch {
            transcript.close_mismatch = true;
            return;
        };
        if (step != .close_directory) transcript.close_mismatch = true;
    }

    fn done(transcript: *const HistoryReadTranscript) !void {
        try std.testing.expectEqual(transcript.steps.len, transcript.index);
        try std.testing.expect(!transcript.directory_open);
        try std.testing.expect(!transcript.file_open);
        try std.testing.expect(!transcript.close_mismatch);
    }

    fn next(transcript: *HistoryReadTranscript) Error!ReadStep {
        if (transcript.index == transcript.steps.len) return error.HistoryReadFailed;
        defer transcript.index += 1;
        return transcript.steps[transcript.index];
    }
};

const private_directory = ReadStat{ .kind = .directory, .mode = 0o700, .size = 0 };

fn privateFile(size: u64) ReadStat {
    return .{ .kind = .file, .mode = 0o600, .size = size };
}

fn expectReadFailure(expected: Error, steps: []const ReadStep) !void {
    var transcript = HistoryReadTranscript{ .steps = steps };
    try std.testing.expectError(expected, readRetained(&transcript, std.testing.allocator));
    try transcript.done();
}

test "history read transcript opens stats reads and closes in exact order" {
    const line =
        \\{"received_unix_seconds":1,"history_id":1,"app_name":"app","summary":"summary","body":"body"}
        \\
    ;
    var transcript = HistoryReadTranscript{ .steps = &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = private_directory } },
        .{ .open_file = .opened },
        .{ .stat_file = .{ .value = privateFile(line.len) } },
        .{ .read = .{ .complete = line } },
        .close_file,
        .close_directory,
    } };
    const bytes = (try readRetained(&transcript, std.testing.allocator)).?;
    defer std.testing.allocator.free(bytes);
    try transcript.done();
    var history = try parse(std.testing.allocator, bytes, 1);
    defer history.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), history.count);
}

test "missing history directory and file are empty success with exact cleanup" {
    var no_directory = HistoryReadTranscript{ .steps = &.{
        .{ .open_directory = .missing },
    } };
    try std.testing.expectEqual(null, try readRetained(&no_directory, std.testing.allocator));
    try no_directory.done();

    var no_file = HistoryReadTranscript{ .steps = &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = private_directory } },
        .{ .open_file = .missing },
        .close_directory,
    } };
    try std.testing.expectEqual(null, try readRetained(&no_file, std.testing.allocator));
    try no_file.done();
}

test "history open stat kind and private-mode failures close exact handles" {
    try expectReadFailure(error.HistoryOpenFailed, &.{
        .{ .open_directory = .failed },
    });
    try expectReadFailure(error.HistoryOpenFailed, &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .failed },
        .close_directory,
    });
    try expectReadFailure(error.HistoryOpenFailed, &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = .{ .kind = .file, .mode = 0o700, .size = 0 } } },
        .close_directory,
    });
    try expectReadFailure(error.HistoryOpenFailed, &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = .{ .kind = .directory, .mode = 0o755, .size = 0 } } },
        .close_directory,
    });
    try expectReadFailure(error.HistoryOpenFailed, &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = private_directory } },
        .{ .open_file = .failed },
        .close_directory,
    });
    try expectReadFailure(error.HistoryReadFailed, &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = private_directory } },
        .{ .open_file = .opened },
        .{ .stat_file = .failed },
        .close_file,
        .close_directory,
    });
    try expectReadFailure(error.HistoryOpenFailed, &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = private_directory } },
        .{ .open_file = .opened },
        .{ .stat_file = .{ .value = .{ .kind = .directory, .mode = 0o600, .size = 0 } } },
        .close_file,
        .close_directory,
    });
    try expectReadFailure(error.HistoryOpenFailed, &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = private_directory } },
        .{ .open_file = .opened },
        .{ .stat_file = .{ .value = .{ .kind = .file, .mode = 0o640, .size = 0 } } },
        .close_file,
        .close_directory,
    });
}

test "history size read short-read and malformed failures publish nothing" {
    try expectReadFailure(error.HistoryTooLarge, &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = private_directory } },
        .{ .open_file = .opened },
        .{ .stat_file = .{ .value = privateFile(file_capacity + 1) } },
        .close_file,
        .close_directory,
    });
    try expectReadFailure(error.HistoryReadFailed, &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = private_directory } },
        .{ .open_file = .opened },
        .{ .stat_file = .{ .value = privateFile(4) } },
        .{ .read = .failed },
        .close_file,
        .close_directory,
    });
    try expectReadFailure(error.HistoryReadFailed, &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = private_directory } },
        .{ .open_file = .opened },
        .{ .stat_file = .{ .value = privateFile(4) } },
        .{ .read = .{ .short = 3 } },
        .close_file,
        .close_directory,
    });

    var malformed = HistoryReadTranscript{ .steps = &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = private_directory } },
        .{ .open_file = .opened },
        .{ .stat_file = .{ .value = privateFile(2) } },
        .{ .read = .{ .complete = "{}" } },
        .close_file,
        .close_directory,
    } };
    const bytes = (try readRetained(&malformed, std.testing.allocator)).?;
    defer std.testing.allocator.free(bytes);
    try malformed.done();
    try std.testing.expectError(error.HistoryCorrupt, parse(std.testing.allocator, bytes, 1));
}

test "history read allocation failure closes file and directory" {
    var transcript = HistoryReadTranscript{ .steps = &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = private_directory } },
        .{ .open_file = .opened },
        .{ .stat_file = .{ .value = privateFile(4) } },
        .close_file,
        .close_directory,
    } };
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, readRetained(&transcript, failing.allocator()));
    try transcript.done();
}

const Step = union(enum) {
    begin: bool,
    write: struct { bytes: []const u8, ok: bool },
    sync_file: bool,
    adopt: bool,
    sync_parent: bool,
    abort: bool,
};

const Transcript = struct {
    steps: []const Step,
    index: usize = 0,
    canonical: []const u8 = "old\n",
    temporary: ?[]const u8 = null,

    fn begin(transcript: *Transcript) !void {
        if (!try transcript.boolean(.begin)) return error.BeginFailed;
        transcript.temporary = "";
    }

    fn write(transcript: *Transcript, bytes: []const u8) !void {
        const expected = switch (try transcript.next()) {
            .write => |value| value,
            else => return error.TranscriptMismatch,
        };
        if (!std.mem.eql(u8, expected.bytes, bytes)) return error.TranscriptMismatch;
        if (!expected.ok) return error.WriteFailed;
        transcript.temporary = bytes;
    }

    fn syncFile(transcript: *Transcript) !void {
        if (!try transcript.boolean(.sync_file)) return error.SyncFailed;
    }

    fn adopt(transcript: *Transcript) !void {
        if (!try transcript.boolean(.adopt)) return error.AdoptFailed;
        transcript.canonical = transcript.temporary orelse return error.TranscriptMismatch;
        transcript.temporary = null;
    }

    fn syncParent(transcript: *Transcript) !void {
        if (!try transcript.boolean(.sync_parent)) return error.ParentSyncFailed;
    }

    fn abort(transcript: *Transcript) !void {
        const ok = switch (try transcript.next()) {
            .abort => |value| value,
            else => return error.TranscriptMismatch,
        };
        if (!ok) return error.AbortFailed;
        transcript.temporary = null;
    }

    fn boolean(transcript: *Transcript, tag: std.meta.Tag(Step)) !bool {
        const step = try transcript.next();
        if (std.meta.activeTag(step) != tag) return error.TranscriptMismatch;
        return switch (step) {
            .begin, .sync_file, .adopt, .sync_parent => |value| value,
            else => error.TranscriptMismatch,
        };
    }

    fn next(transcript: *Transcript) !Step {
        if (transcript.index == transcript.steps.len) return error.TranscriptMismatch;
        defer transcript.index += 1;
        return transcript.steps[transcript.index];
    }
};

test "replacement transcript writes exact bytes and aborts every pre-adoption failure" {
    var success = Transcript{ .steps = &.{
        .{ .begin = true },
        .{ .write = .{ .bytes = "complete\n", .ok = true } },
        .{ .sync_file = true },
        .{ .adopt = true },
        .{ .sync_parent = true },
    } };
    try persist(&success, "complete\n");
    try std.testing.expectEqual(success.steps.len, success.index);
    try std.testing.expectEqualStrings("complete\n", success.canonical);

    var write_failed = Transcript{ .steps = &.{
        .{ .begin = true },
        .{ .write = .{ .bytes = "complete\n", .ok = false } },
        .{ .abort = true },
    } };
    try std.testing.expectError(error.WriteFailed, persist(&write_failed, "complete\n"));
    try std.testing.expectEqualStrings("old\n", write_failed.canonical);

    var sync_failed = Transcript{ .steps = &.{
        .{ .begin = true },
        .{ .write = .{ .bytes = "complete\n", .ok = true } },
        .{ .sync_file = false },
        .{ .abort = true },
    } };
    try std.testing.expectError(error.SyncFailed, persist(&sync_failed, "complete\n"));
    try std.testing.expectEqualStrings("old\n", sync_failed.canonical);

    var adopt_failed = Transcript{ .steps = &.{
        .{ .begin = true },
        .{ .write = .{ .bytes = "complete\n", .ok = true } },
        .{ .sync_file = true },
        .{ .adopt = false },
        .{ .abort = true },
    } };
    try std.testing.expectError(error.AdoptFailed, persist(&adopt_failed, "complete\n"));
    try std.testing.expectEqualStrings("old\n", adopt_failed.canonical);

    var cleanup_failed = Transcript{ .steps = &.{
        .{ .begin = true },
        .{ .write = .{ .bytes = "complete\n", .ok = false } },
        .{ .abort = false },
    } };
    try std.testing.expectError(error.HistoryCleanupFailed, persist(&cleanup_failed, "complete\n"));
    try std.testing.expectEqualStrings("old\n", cleanup_failed.canonical);

    var parent_failed = Transcript{ .steps = &.{
        .{ .begin = true },
        .{ .write = .{ .bytes = "complete\n", .ok = true } },
        .{ .sync_file = true },
        .{ .adopt = true },
        .{ .sync_parent = false },
    } };
    try std.testing.expectError(error.ParentSyncFailed, persist(&parent_failed, "complete\n"));
    try std.testing.expectEqual(parent_failed.steps.len, parent_failed.index);
    try std.testing.expectEqualStrings("complete\n", parent_failed.canonical);
}

test "generated JSONL bytes and record histories remain bounded" {
    if (builtin.fuzz) {
        try std.testing.fuzz({}, fuzzHistory, .{});
        return;
    }
    var empty = std.testing.Smith{ .in = "" };
    try fuzzHistory({}, &empty);
}

test "generated malformed JSONL publishes either one complete history or an exact error" {
    if (builtin.fuzz) {
        try std.testing.fuzz({}, fuzzBytes, .{});
        return;
    }
    var empty = std.testing.Smith{ .in = "" };
    try fuzzBytes({}, &empty);
}

fn fuzzBytes(_: void, smith: *std.testing.Smith) !void {
    var bytes: [4096]u8 = undefined;
    const input = bytes[0..smith.slice(&bytes)];
    var history = parse(std.testing.allocator, input, @as(i64, smith.value(u32))) catch |err| switch (err) {
        error.HistoryCorrupt, error.LineTooLong, error.HistoryIdExhausted => return,
        else => return err,
    };
    defer history.deinit(std.testing.allocator);
    history.assertValid();
}

fn fuzzHistory(_: void, smith: *std.testing.Smith) !void {
    var history: History = .{};
    defer history.deinit(std.testing.allocator);
    var bytes: [128]u8 = undefined;
    for (0..512) |_| {
        if (smith.eosWeightedSimple(1, 7)) break;
        const text = bytes[0..smith.slice(&bytes)];
        const id = @as(u32, smith.value(u8)) + 1;
        const key: Key = .{ .id = id, .generation = id };
        const source = testRequest(0, text);
        validateRequest(source) catch continue;
        history.accepted(
            std.testing.allocator,
            @as(i64, smith.value(u32)),
            key,
            source,
            smith.value(bool),
        ) catch |err| switch (err) {
            error.HistoryCorrupt, error.LineTooLong => {},
            else => return err,
        };
        if (smith.value(bool)) try std.testing.expect(history.closed(key));
        history.assertValid();
    }
    const encoded = try encode(std.testing.allocator, &history);
    defer std.testing.allocator.free(encoded);
    const public = try format(std.testing.allocator, &history);
    defer std.testing.allocator.free(public);
    try std.testing.expect(public.len <= file_capacity);
    if (public.len > 0) try std.testing.expectEqual(@as(u8, '\n'), public[public.len - 1]);
    var parsed = try parse(std.testing.allocator, encoded, 0);
    defer parsed.deinit(std.testing.allocator);
}

fn filledHistoryForTest(allocator: std.mem.Allocator, now: i64) !History {
    var history: History = .{};
    errdefer history.deinit(allocator);
    for (1..record_capacity + 1) |id| {
        history.append(try Record.init(allocator, now, @intCast(id), "app", "old", "body"));
    }
    history.next_history_id = record_capacity + 1;
    return history;
}

test "full history retains newest accepted record at equal timestamps" {
    const allocator = std.testing.allocator;
    var owner = testOwner(allocator);
    owner.history = try filledHistoryForTest(allocator, 100);
    defer owner.history.deinit(allocator);
    var accepted = try owner.acceptAt(testRequest(0, "new"), 100);
    defer accepted.presentation.deinit(allocator);
    try std.testing.expectEqual(@as(usize, record_capacity), owner.history.count);
    try std.testing.expectEqual(@as(u64, 2), owner.history.records[0].?.history_id);
    try std.testing.expectEqualStrings("new", owner.history.records[record_capacity - 1].?.summary);
    try std.testing.expectEqual(@as(u64, record_capacity + 1), owner.history.active.?.history_id);
}

test "clock rollback can evict history without losing the live notification identity" {
    const allocator = std.testing.allocator;
    var owner = testOwner(allocator);
    owner.history = try filledHistoryForTest(allocator, 100);
    defer owner.history.deinit(allocator);
    var accepted = try owner.acceptAt(testRequest(0, "rolled back"), 99);
    defer accepted.presentation.deinit(allocator);
    const identity = owner.history.active.?;
    try std.testing.expectEqual(@as(usize, record_capacity), owner.history.count);
    try std.testing.expect(owner.history.findRecord(identity.history_id) == null);
    try std.testing.expectEqual(accepted.presentation.id, identity.notification_id);

    var replacement = try owner.acceptAt(
        testRequest(identity.notification_id, "restored"),
        101,
    );
    defer replacement.presentation.deinit(allocator);
    try std.testing.expect(replacement.displaced == null);
    try std.testing.expectEqual(identity.notification_id, replacement.presentation.id);
    try std.testing.expectEqual(identity.history_id, owner.history.active.?.history_id);
    try std.testing.expectEqualStrings("restored", owner.history.records[record_capacity - 1].?.summary);
    try std.testing.expect(owner.close(.{
        .id = replacement.presentation.id,
        .generation = replacement.presentation.generation,
    }));
    try std.testing.expect(owner.history.active == null);
}

test "canonical history accepts the exact record limit and rejects excess before eviction" {
    const allocator = std.testing.allocator;
    var history = try filledHistoryForTest(allocator, 100);
    defer history.deinit(allocator);
    const encoded = try encode(allocator, &history);
    defer allocator.free(encoded);
    var parsed = try parse(allocator, encoded, 100);
    defer parsed.deinit(allocator);
    try std.testing.expectEqual(@as(usize, record_capacity), parsed.count);
    try std.testing.expectEqual(@as(u64, record_capacity + 1), parsed.next_history_id);

    const extra =
        "{\"received_unix_seconds\":101,\"history_id\":4097," ++
        "\"app_name\":\"a\",\"summary\":\"new\",\"body\":\"b\"}\n";
    const overflow = try std.mem.concat(allocator, u8, &.{ encoded, extra });
    defer allocator.free(overflow);
    try std.testing.expectError(error.HistoryTooLarge, parse(allocator, overflow, 100));

    // Old parsing could evict the first id and admit its duplicate later.
    const duplicate =
        "{\"received_unix_seconds\":102,\"history_id\":1," ++
        "\"app_name\":\"a\",\"summary\":\"duplicate\",\"body\":\"b\"}\n";
    const repeated = try std.mem.concat(allocator, u8, &.{ overflow, duplicate });
    defer allocator.free(repeated);
    try std.testing.expectError(error.HistoryTooLarge, parse(allocator, repeated, 100));
}

test "Filesystem persistence never deletes an unowned legacy temporary name" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path[0..try fixture.dir.realPath(io, &path)];
    var storage = try FileWriter.init(allocator, io, root, null);
    defer storage.deinit();
    var legacy_name: [64]u8 = undefined;
    const legacy = try std.fmt.bufPrint(
        &legacy_name,
        "notifications.{d}.tmp",
        .{std.os.linux.getpid()},
    );
    try storage.directory.writeFile(io, .{ .sub_path = legacy, .data = "unowned" });

    try storage.abort();
    try persist(&storage, "complete\n");
    try std.testing.expect(storage.temporary == null);
    try std.testing.expectEqual(@as(usize, 0), storage.temporary_name_length);
    const old = try storage.directory.readFileAlloc(io, legacy, allocator, .limited(64));
    defer allocator.free(old);
    try std.testing.expectEqualStrings("unowned", old);
    const current = try storage.read();
    defer allocator.free(current);
    try std.testing.expectEqualStrings("complete\n", current);
    const stat = try storage.directory.statFile(io, "notifications.jsonl", .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, stat.permissions.toMode() & 0o7777));
}

test "failed adoption retires only the exclusively created sibling" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path[0..try fixture.dir.realPath(io, &path)];
    var storage = try FileWriter.init(allocator, io, root, null);
    defer storage.deinit();
    try storage.directory.createDir(io, "notifications.jsonl", .fromMode(0o700));
    try storage.directory.writeFile(io, .{ .sub_path = "unowned", .data = "keep" });
    try storage.begin();
    var temporary_name: [64]u8 = undefined;
    const name = temporary_name[0..storage.temporary_name_length];
    @memcpy(name, storage.temporary_name[0..storage.temporary_name_length]);
    try storage.write("complete\n");
    try storage.syncFile();
    try std.testing.expectError(error.HistoryReplaceFailed, storage.adopt());
    try std.testing.expect(storage.temporary == null);
    try storage.abort();
    try std.testing.expectEqual(@as(usize, 0), storage.temporary_name_length);
    try std.testing.expectError(error.FileNotFound, storage.directory.statFile(io, name, .{}));
    const target = try storage.directory.statFile(io, "notifications.jsonl", .{});
    try std.testing.expectEqual(std.Io.File.Kind.directory, target.kind);
    const old = try storage.directory.readFileAlloc(io, "unowned", allocator, .limited(64));
    defer allocator.free(old);
    try std.testing.expectEqualStrings("keep", old);
}

test "history close transcript reports missing cleanup in all optimization modes" {
    var transcript = HistoryReadTranscript{ .steps = &.{
        .{ .open_directory = .opened },
        .{ .stat_directory = .{ .value = private_directory } },
        .{ .open_file = .opened },
        .{ .stat_file = .failed },
    } };
    try std.testing.expectError(
        error.HistoryReadFailed,
        readRetained(&transcript, std.testing.allocator),
    );
    try std.testing.expect(transcript.close_mismatch);
    try std.testing.expect(!transcript.file_open and !transcript.directory_open);
}

test "history writer lease reloads the canonical snapshot and rejects competing owners" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path[0..try fixture.dir.realPath(io, &path)];
    var first = try Owner.init(allocator, io, root, null);
    defer first.deinit();
    var second = try Owner.init(allocator, io, root, null);
    defer second.deinit();
    try std.testing.expectEqual(@as(usize, 0), second.history.count);
    try first.acquireHistory();
    var first_held = true;
    defer if (first_held) first.releaseHistory();
    try std.testing.expectError(error.HistoryAlreadyOwned, second.acquireHistory());

    const now = try unixSeconds(io);
    var accepted = try first.acceptAt(testRequest(0, "first owner"), now);
    defer accepted.presentation.deinit(allocator);
    try std.testing.expect(first.close(.{
        .id = accepted.presentation.id,
        .generation = accepted.presentation.generation,
    }));
    try first.flush();
    first.releaseHistory();
    first_held = false;

    try second.acquireHistory();
    defer second.releaseHistory();
    try std.testing.expectEqual(@as(usize, 1), second.history.count);
    try std.testing.expectEqualStrings("first owner", second.history.records[0].?.summary);
    try std.testing.expectError(error.HistoryAlreadyOwned, first.acquireHistory());
}

test "failed history acquisition does not retain the directory lease" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    var path: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path[0..try fixture.dir.realPath(io, &path)];
    var first = try Owner.init(allocator, io, root, null);
    defer first.deinit();
    var second = try Owner.init(allocator, io, root, null);
    defer second.deinit();

    try first.storage.directory.writeFile(io, .{
        .sub_path = "notifications.jsonl",
        .data = "not valid JSONL\n",
        .flags = .{ .permissions = .fromMode(0o600) },
    });
    try std.testing.expectError(error.HistoryCorrupt, first.acquireHistory());
    const directory = second.storage.directoryFile();
    try std.testing.expect(try directory.tryLock(io, .exclusive));
    defer directory.unlock(io);
    try std.testing.expect(!first.durability.dirty);
    try std.testing.expectEqual(@as(usize, 0), first.history.count);
}

test "escaped line overflow rejects admission without displacing the active generation" {
    const allocator = std.testing.allocator;
    var owner = testOwner(allocator);
    defer owner.history.deinit(allocator);
    var first = try owner.acceptAt(testRequest(0, "first"), 1);
    defer first.presentation.deinit(allocator);
    owner.durability.dirty = false;
    const old_active = owner.history.active;
    const old_next = owner.next_generation;
    var quotes: [body_capacity]u8 = @splat('"');
    var request = testRequest(first.presentation.id, "too much encoded text");
    request.body = &quotes;
    try std.testing.expectError(error.LineTooLong, owner.acceptAt(request, 2));
    try std.testing.expectEqual(old_active, owner.history.active);
    try std.testing.expectEqual(old_next, owner.next_generation);
    try std.testing.expectEqual(@as(usize, 1), owner.history.count);
    try std.testing.expectEqualStrings("first", owner.history.records[0].?.summary);
    try std.testing.expect(!owner.durability.dirty);
}

test "a failed history write prevents later flush attempts" {
    var durability: Durability = .{ .dirty = true };
    try std.testing.expect(try durability.begin());
    durability.failed(error.HistoryWriteFailed);
    try std.testing.expectError(error.HistoryWriteFailed, durability.begin());
}

test "admitted audio hint survives borrowed message release independently of history" {
    var name = "dialog-warning".*;
    var request = testRequest(0, "summary");
    request.sound.name = &name;
    var presentation = try Presentation.init(std.testing.allocator, .{ .id = 1, .generation = 1 }, request);
    defer presentation.deinit(std.testing.allocator);
    @memset(&name, 'x');
    try std.testing.expectEqualStrings("dialog-warning", presentation.sound.theme);
    try std.testing.expectEqualStrings("summary", presentation.summary);
    try std.testing.expectEqualStrings("body", presentation.body);
}

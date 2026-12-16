//! Bounded regular-file configuration admission; never wait for a FIFO writer.
const std = @import("std");
const posix = std.posix;

/// Read a stable regular file into caller storage; refuse truncation and nonregular paths.
pub fn read(io: std.Io, path: []const u8, storage: []u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, path, 0) != null) return error.ResidentConfigPathInvalid;
    const cwd = std.Io.Dir.cwd();
    const known = try cwd.statFile(io, path, .{ .follow_symlinks = true });
    if (known.kind != .file) return error.ResidentConfigNotRegularFile;
    // Keep regular-file symlinks valid, but do not wait for a FIFO writer
    // if the path changes between the preliminary check and open.
    const fd = try posix.openat(cwd.handle, path, .{
        .ACCMODE = .RDONLY,
        .CLOEXEC = true,
        .NONBLOCK = true,
        .NOCTTY = true,
    }, 0);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file) return error.ResidentConfigNotRegularFile;
    if (stat.size >= storage.len) return error.StreamTooLong;
    const len = try file.readPositionalAll(io, storage, 0);
    if (len >= storage.len) return error.StreamTooLong;
    if (len != stat.size) return error.ResidentConfigChanged;
    return storage[0..len];
}

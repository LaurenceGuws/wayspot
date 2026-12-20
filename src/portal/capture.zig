//! Produce one private PNG from a user-selected, exact Snowman window.
const std = @import("std");
const endpoint = @import("../snowman.zig").Endpoint;
const Ticket = @import("request.zig").Ticket;
const linux = std.os.linux;

const lifetime_ms: u64 = 5000;
const max_path = 511;
/// Worst-case percent encoding plus scheme and terminator.
pub const uri_capacity = max_path * 3 + 8;
const hex = "0123456789ABCDEF";

/// The exact window in the compositor incarnation shown by the consent surface.
pub const Selection = struct {
    ticket: Ticket,
    window: u64,
    incarnation: [32]u8,
};

/// An in-flight child is polled independently of the bus and Wayland.
pub const Capture = struct {
    child: std.process.Child,
    fd: std.posix.fd_t,
    ticket: Ticket,
    deadline: u64,
    path: [max_path]u8,
    len: usize,

    /// Spawn one bounded, non-shell Snowman capture and retain its pidfd.
    pub fn start(init: std.process.Init, peer: endpoint, selected: Selection, now: u64) !Capture {
        const runtime = init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.RuntimeDirectoryMissing;
        if (!std.fs.path.isAbsolute(runtime) or std.mem.indexOfScalar(u8, runtime, 0) != null)
            return error.InvalidRuntimeDirectory;
        const folder = try std.Io.Dir.openDirAbsolute(init.io, runtime, .{});
        defer folder.close(init.io);
        folder.createDir(init.io, "wayspot-portal", .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        const owned = try folder.openDir(init.io, "wayspot-portal", .{ .follow_symlinks = false });
        defer owned.close(init.io);
        var randomness: [16]u8 = undefined;
        init.io.random(&randomness);
        const nonce = std.fmt.bytesToHex(randomness, .lower);
        var result: Capture = undefined;
        const path = try std.fmt.bufPrint(&result.path, "{s}/wayspot-portal/{s}.png", .{ runtime, nonce });
        result.len = path.len;
        result.ticket = selected.ticket;
        result.deadline = now +| lifetime_ms;
        var id: [20]u8 = undefined;
        const window = try std.fmt.bufPrint(&id, "{d}", .{selected.window});
        // The command implements exclusive 0600 file creation and verifies the
        // compositor incarnation. Lua cannot provide argv, file paths or PIDs.
        const command = init.environ_map.get("WAYSPOT_SNOWMAN") orelse "/usr/local/bin/snowman";
        if (!std.fs.path.isAbsolute(command)) return error.InvalidSnowmanPath;
        result.child = try std.process.spawn(init.io, .{
            .argv = &.{ command, "--socket", peer.path[0..peer.path_len], "--expect-incarnation", &selected.incarnation, "capture", "window", window, "--file", path },
            .environ_map = init.environ_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer {
            result.child.kill(init.io);
            result.remove(init.io);
        }
        const fd = linux.pidfd_open(result.child.id orelse return error.CaptureChildMissing, 0);
        if (linux.errno(fd) != .SUCCESS) return error.CaptureWaitUnavailable;
        result.fd = @intCast(fd);
        return result;
    }

    /// Called only after pidfd readiness. The PNG remains available for export.
    pub fn reap(self: *Capture, io: std.Io) !bool {
        const term = try self.child.wait(io);
        if (term != .exited or term.exited != 0) return false;
        const info = std.Io.Dir.cwd().statFile(io, self.path[0..self.len], .{ .follow_symlinks = false }) catch return false;
        return info.kind == .file and info.size >= 24 and info.size <= 64 * 1024 * 1024;
    }

    /// Reap unfinished work and delete anything not returned to the app.
    pub fn finish(self: *Capture, io: std.Io, retain: bool) void {
        defer @import("../snowman.zig").close(self.fd);
        if (self.child.id != null) self.child.kill(io);
        if (!retain) self.remove(io);
    }

    /// Encode the service-owned PNG path for the public frontend.
    pub fn uri(self: *const Capture, out: *[uri_capacity:0]u8) ![:0]const u8 {
        return fileUri(self.path[0..self.len], out);
    }

    fn remove(self: *const Capture, io: std.Io) void {
        std.Io.Dir.deleteFileAbsolute(io, self.path[0..self.len]) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.warn("screenshot retirement: {t}", .{err}),
        };
    }
};

fn fileUri(path: []const u8, out: []u8) ![:0]const u8 {
    var writer: std.Io.Writer = .fixed(out);
    try writer.writeAll("file://");
    for (path) |ch| {
        if (std.ascii.isAlphanumeric(ch) or std.mem.indexOfScalar(u8, "-._~/", ch) != null) {
            try writer.writeByte(ch);
        } else try writer.writeAll(&.{ '%', hex[ch >> 4], hex[ch & 15] });
    }
    try writer.writeByte(0);
    return out[0 .. writer.end - 1 :0];
}

test "local screenshot file URIs escape syntax and UTF-8 bytes" {
    var output: [128]u8 = undefined;
    try std.testing.expectEqualStrings("file:///run/user/42/Wayspot%20%23%25/%C3%A9.png", try fileUri("/run/user/42/Wayspot #%/é.png", &output));
}

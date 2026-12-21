//! Produce one private PNG from a user-selected, exact Snowman source.
const std = @import("std");
const endpoint = @import("../snowman.zig").Endpoint;
const Region = @import("region.zig");
const Ticket = @import("request.zig").Ticket;
const linux = std.os.linux;

const lifetime_ms: u64 = 5000;
const max_path = 511;
/// Worst-case percent encoding plus scheme and terminator.
pub const uri_capacity = max_path * 3 + 8;
const hex = "0123456789ABCDEF";

/// A file identity from this resident's exact successful export, not a caller path.
pub const Export = struct {
    id: Id,
    stat: std.Io.File.Stat,

    /// Reject a replaced or changed screenshot before and after reading it.
    pub fn matches(self: Export, stat: std.Io.File.Stat) bool {
        return stat.kind == .file and stat.permissions.toMode() & 0o7777 == 0o600 and
            stat.inode == self.stat.inode and stat.size == self.stat.size and
            std.meta.eql(self.stat.ctime, stat.ctime) and std.meta.eql(self.stat.mtime, stat.mtime);
    }
};

/// Lowercase opaque ID of a single randomly named export.
pub const Id = [32]u8;

/// Decode only a non-path token that fits the server's export namespace.
pub fn parseId(text: []const u8) !Id {
    if (text.len != @sizeOf(Id)) return error.InvalidScreenshotId;
    for (text) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return error.InvalidScreenshotId;
    return text[0..@sizeOf(Id)].*;
}

/// Match the exact URI spelling emitted for this session's private directory.
pub fn previewId(runtime: []const u8, uri: []const u8) !Id {
    if (!std.mem.endsWith(u8, uri, ".png")) return error.ScreenshotNotOwned;
    const slash = std.mem.lastIndexOfScalar(u8, uri, '/') orelse return error.ScreenshotNotOwned;
    if (slash + 5 > uri.len) return error.ScreenshotNotOwned;
    const id = try parseId(uri[slash + 1 .. uri.len - 4]);
    var path: [max_path]u8 = undefined;
    const exact = try std.fmt.bufPrint(&path, "{s}/wayspot-portal/{s}.png", .{ runtime, id });
    var text: [uri_capacity]u8 = undefined;
    if (!std.mem.eql(u8, try fileUri(exact, &text), uri)) return error.ScreenshotNotOwned;
    return id;
}

/// Exact Window or Screen capture ID, resolved only from the receipt.
pub const Source = union(enum) { window: u64, output: u64, region: Region.Crop };

/// The exact source in the compositor incarnation shown by the consent surface.
pub const Selection = struct {
    ticket: Ticket,
    source: Source,
    incarnation: [32]u8,
};

/// An in-flight child is polled independently of the bus and Wayland.
pub const Capture = struct {
    child: std.process.Child,
    fd: std.posix.fd_t,
    ticket: Ticket,
    id: Id,
    deadline: u64,
    retiring: bool = false,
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
        result.id = nonce;
        result.deadline = now +| lifetime_ms;
        result.retiring = false;
        var id: [20]u8 = undefined;
        const source_id = try std.fmt.bufPrint(&id, "{d}", .{switch (selected.source) {
            .window, .output => |value| value,
            .region => |region| region.target.output,
        }});
        const command = init.environ_map.get("WAYSPOT_SNOWMAN") orelse "/usr/local/bin/snowman";
        if (!std.fs.path.isAbsolute(command)) return error.InvalidSnowmanPath;
        var argv: [13][]const u8 = undefined;
        argv[0..10].* = .{ command, "--socket", peer.path[0..peer.path_len], "--expect-incarnation", &selected.incarnation, "capture", if (selected.source == .window) "window" else "output", source_id, "--file", path };
        var region_text: [64]u8 = undefined;
        var extent_text: [32]u8 = undefined;
        var argc: usize = 10;
        if (selected.source == .region) {
            const region = selected.source.region;
            const box = region.pixels;
            argv[10] = try std.fmt.bufPrint(&region_text, "--region={d},{d},{d},{d}", .{ box.x, box.y, box.width, box.height });
            argv[11] = try std.fmt.bufPrint(&extent_text, "--extent={d},{d}", .{ region.target.pixels.width, region.target.pixels.height });
            argc = 12;
        }
        // The exact compositor and exclusive 0600 export remain Snowman's responsibility.
        result.child = try std.process.spawn(init.io, .{
            .argv = argv[0..argc],
            .environ_map = init.environ_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        errdefer {
            terminateOwnedChild(&result.child, init.io);
            result.remove(init.io);
        }
        const fd = linux.pidfd_open(result.child.id orelse return error.CaptureChildMissing, 0);
        if (linux.errno(fd) != .SUCCESS) return error.CaptureWaitUnavailable;
        result.fd = @intCast(fd);
        return result;
    }

    /// Signal the exact process without waiting inside the resident. The
    /// child inherits the resident's blocked SIGTERM, so use unmaskable KILL.
    pub fn cancel(self: *Capture) !void {
        if (self.retiring) return;
        while (true) switch (linux.errno(linux.pidfd_send_signal(self.fd, .KILL, null, 0))) {
            .SUCCESS, .SRCH => {
                self.retiring = true;
                return;
            },
            .INTR => continue,
            else => return error.CaptureCancelUnavailable,
        };
    }

    /// Called only after pidfd readiness. The PNG remains available for export.
    pub fn reap(self: *Capture, io: std.Io) !?Export {
        const term = try self.child.wait(io);
        if (term != .exited or term.exited != 0) return null;
        const info = std.Io.Dir.cwd().statFile(io, self.path[0..self.len], .{ .follow_symlinks = false }) catch return null;
        if (info.kind != .file or info.size < 24 or info.size > 64 * 1024 * 1024) return null;
        return .{ .id = self.id, .stat = info };
    }

    /// Reap unfinished work and delete anything not returned to the app.
    pub fn finish(self: *Capture, io: std.Io, retain: bool) void {
        defer @import("../snowman.zig").close(self.fd);
        terminateOwnedChild(&self.child, io);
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

fn terminateOwnedChild(child: *std.process.Child, io: std.Io) void {
    const pid = child.id orelse return;
    // A direct child that we have not reaped cannot have a recycled PID.
    // Also covers spawn failure before a pidfd was acquired and shutdown.
    while (true) switch (linux.errno(linux.kill(pid, .KILL))) {
        .INTR => continue,
        .SUCCESS, .SRCH => break,
        else => |err| {
            std.log.warn("capture termination: {t}", .{err});
            break;
        },
    };
    child.kill(io);
}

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

test "preview handoff decodes only the canonical export URI in this session" {
    const token = "0123456789abcdef0123456789abcdef";
    const runtime = "/run/user/42/path with space";
    const uri = "file:///run/user/42/path%20with%20space/wayspot-portal/" ++ token ++ ".png";
    try std.testing.expectEqual(token.*, try previewId(runtime, uri));
    try std.testing.expectError(error.ScreenshotNotOwned, previewId("/run/user/43", uri));
    try std.testing.expectError(error.ScreenshotNotOwned, previewId(runtime, uri ++ "?x"));
    try std.testing.expectError(error.InvalidScreenshotId, parseId("../0123456789abcdef0123456789abc"));
}

//! Notification audio is a daemon policy, not an application subprocess.
//! Borrow the desktop's native sound theme/driver via libcanberra. Only the
//! newest admitted presentation owns a playback context, never a queue.
const std = @import("std");
const ca = @import("canberra_c");

/// A named theme event or an explicitly supplied local sound file.
pub const Choice = union(enum) {
    silent,
    theme: []const u8,
    file: []const u8,

    /// Borrow the exact bounded value, for the presentation's owned copy.
    pub fn text(self: Choice) []const u8 {
        return switch (self) {
            .silent => "",
            .theme, .file => |value| value,
        };
    }
};

/// Freedesktop audio hints. Borrow the current D-Bus message until admission.
pub const Hints = struct {
    suppress: bool = false,
    name: ?[]const u8 = null,
    file: ?[]const u8 = null,

    /// Suppression always wins. Explicit but invalid audio must not
    /// fall back to an unexpected beep. Default to a standard theme event.
    pub fn choose(self: Hints) Choice {
        if (self.suppress) return .silent;
        if (self.file) |path| {
            if (!std.fs.path.isAbsolute(path) or path.len > 4096 or
                std.mem.indexOfScalar(u8, path, 0) != null) return .silent;
            return .{ .file = path };
        }
        const name = self.name orelse "message-new-instant";
        if (name.len == 0 or name.len > 128 or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return .silent;
        for (name) |byte| {
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_' and byte != '.') return .silent;
        }
        return .{ .theme = name };
    }
};

/// At most one async libcanberra playback. The file descriptor, if any,
/// stays alive until context destruction, so a pathname replacement cannot
/// change the admitted file. No audio context while the service is idle.
pub const Player = struct {
    context: ?*ca.ca_context = null,
    file: ?std.Io.File = null,

    /// Cancel and release the current sound before admitting a successor.
    pub fn stop(self: *Player, io: std.Io) void {
        if (self.context) |context| {
            if (ca.ca_context_destroy(context) < 0)
                std.log.warn("notification audio context retirement failed", .{});
        }
        if (self.file) |file| file.close(io);
        self.* = .{};
    }

    /// Native playback is asynchronous; initial sound-driver connection
    /// and local decode admission are library calls, not an idle worker.
    /// Failure is advisory and never prevents a notification banner.
    pub fn play(self: *Player, io: std.Io, choice: Choice) !void {
        self.stop(io);
        if (choice == .silent) return;
        errdefer self.stop(io);

        var event: [129:0]u8 = @splat(0);
        var descriptor: [64]u8 = undefined;
        const value: [:0]const u8 = switch (choice) {
            .silent => return,
            .theme => |name| blk: {
                if (name.len > 128) return error.InvalidSoundName;
                @memcpy(event[0..name.len], name);
                break :blk event[0..name.len :0];
            },
            .file => |path| blk: {
                // Never wait for a FIFO writer or hand a device to the
                // decoder. Retain the verified regular-file identity.
                const fd = try std.posix.openat(std.os.linux.AT.FDCWD, path, .{
                    .ACCMODE = .RDONLY,
                    .CLOEXEC = true,
                    .NONBLOCK = true,
                    .NOFOLLOW = true,
                    .NOCTTY = true,
                }, 0);
                self.file = .{ .handle = fd, .flags = .{ .nonblocking = true } };
                const stat = try self.file.?.stat(io);
                if (stat.kind != .file or stat.size == 0 or stat.size > 16 * 1024 * 1024)
                    return error.InvalidSoundFile;
                break :blk try std.fmt.bufPrintSentinel(&descriptor, "/proc/self/fd/{d}", .{fd}, 0);
            },
        };
        var context: ?*ca.ca_context = null;
        if (ca.ca_context_create(&context) < 0 or context == null) return error.SoundContext;
        self.context = context;
        var props: ?*ca.ca_proplist = null;
        if (ca.ca_proplist_create(&props) < 0 or props == null) return error.SoundProperties;
        defer {
            if (ca.ca_proplist_destroy(props) < 0)
                std.log.warn("notification audio properties retirement failed", .{});
        }
        if (ca.ca_proplist_sets(props, ca.CA_PROP_APPLICATION_NAME, "Wayspot") < 0 or
            ca.ca_proplist_sets(props, ca.CA_PROP_MEDIA_ROLE, "event") < 0 or
            ca.ca_proplist_sets(props, ca.CA_PROP_CANBERRA_CACHE_CONTROL, "never") < 0 or
            ca.ca_proplist_sets(props, if (choice == .theme) ca.CA_PROP_EVENT_ID else ca.CA_PROP_MEDIA_FILENAME, value.ptr) < 0)
            return error.SoundProperties;
        const result = ca.ca_context_play_full(context, 1, props, null, null);
        if (result < 0) {
            std.log.warn("notification audio refused: {s}", .{std.mem.span(ca.ca_strerror(result))});
            return error.SoundPlayback;
        }
    }
};

test "notification audio precedence and invalid explicit requests" {
    try std.testing.expectEqualStrings("message-new-instant", (Hints{}).choose().theme);
    try std.testing.expectEqualStrings("dialog-warning", (Hints{ .name = "dialog-warning" }).choose().theme);
    try std.testing.expectEqualStrings("/sound.oga", (Hints{ .name = "bell", .file = "/sound.oga" }).choose().file);
    try std.testing.expect((Hints{ .suppress = true, .file = "/sound.oga", .name = "bell" }).choose() == .silent);
    try std.testing.expect((Hints{ .name = "../bell" }).choose() == .silent);
    try std.testing.expect((Hints{ .file = "relative.oga" }).choose() == .silent);
}

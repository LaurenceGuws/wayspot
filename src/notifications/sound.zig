//! Notification audio is a daemon policy, not an external application subprocess.
//! Borrow the desktop's sound theme/driver via libcanberra. Only the
//! newest admitted presentation owns a playback context, never a queue.
//! A private same-binary child isolates the foreign driver from the resident.
const std = @import("std");
const ca = @import("canberra_c");
const linux = std.os.linux;

/// Private same-binary worker; not a public notification command.
pub const endpoint = "--notification-audio";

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
const Context = struct {
    context: ?*ca.ca_context = null,
    file: ?std.Io.File = null,

    /// Cancel and release the current sound before admitting a successor.
    pub fn stop(self: *Context, io: std.Io) void {
        if (self.context) |context| {
            if (ca.ca_context_destroy(context) < 0)
                std.log.warn("notification audio context retirement failed", .{});
        }
        if (self.file) |file| file.close(io);
        self.* = .{};
    }

    /// Playback is asynchronous after the driver handshake and decode.
    /// These potentially blocking library calls run only in the child.
    /// Failure is advisory and never prevents a notification banner.
    pub fn play(self: *Context, io: std.Io, choice: Choice) !void {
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

/// A copied, bounded request; replacing it never borrows a retired presentation.
const Request = struct {
    kind: enum { theme, file },
    len: u16,
    bytes: [4096]u8 = undefined,

    fn init(choice: Choice) !?Request {
        if (choice == .silent) return null;
        const text = choice.text();
        if (text.len == 0 or text.len > 4096) return error.InvalidSoundRequest;
        var result: Request = .{ .kind = if (choice == .theme) .theme else .file, .len = @intCast(text.len) };
        @memcpy(result.bytes[0..text.len], text);
        return result;
    }
};

/// Own one exact child and at most one newest pending sound. libcanberra's
/// handshake, decode and destruction are foreign calls that can block; none
/// run on the notification event loop. A direct child PID is not reusable
/// until reaped, even if acquiring its optional pidfd failed.
pub const Player = struct {
    pid: ?linux.pid_t = null,
    pidfd: std.posix.fd_t = -1,
    retiring: bool = false,
    pending: ?Request = null,
    retry_at: ?u64 = null,

    /// Borrow the child exit descriptor, or -1 when absent.
    pub fn fd(self: *const Player) std.posix.fd_t {
        return self.pidfd;
    }

    /// Normally pidfd readiness drives reaping. Only the rare failed pidfd
    /// acquisition needs a bounded retry while canceling the direct child.
    pub fn wake(self: *const Player) ?u64 {
        return self.retry_at;
    }

    /// Supersede the previous presentation and copy only the latest sound.
    pub fn play(self: *Player, choice: Choice) !void {
        self.stop();
        self.pending = try Request.init(choice);
    }

    /// Retire audio without waiting; no queued request survives.
    pub fn stop(self: *Player) void {
        self.pending = null;
        self.cancel();
        // zig-audit: acknowledge discard
        // reason: Pending child exit is handled by pidfd readiness.
        _ = self.reap();
    }

    fn cancel(self: *Player) void {
        const pid = self.pid orelse return;
        if (self.retiring) return;
        while (true) {
            const result = if (self.pidfd >= 0) linux.pidfd_send_signal(self.pidfd, .KILL, null, 0) else linux.kill(pid, .KILL);
            switch (linux.errno(result)) {
                .INTR => continue,
                .SUCCESS, .SRCH => self.retiring = true,
                else => |err| std.log.warn("notification audio cancellation: {t}", .{err}),
            }
            break;
        }
    }

    fn clearChild(self: *Player) void {
        if (self.pidfd >= 0) {
            switch (linux.errno(linux.close(self.pidfd))) {
                .SUCCESS, .INTR => {},
                else => |err| std.log.warn("notification audio descriptor retirement: {t}", .{err}),
            }
            self.pidfd = -1;
        }
        self.pid = null;
        self.retiring = false;
        self.retry_at = null;
    }

    /// No wait is allowed to block, including during shutdown.
    fn reap(self: *Player) bool {
        const pid = self.pid orelse return true;
        var status: i32 = undefined;
        while (true) {
            const result = linux.wait4(pid, &status, linux.W.NOHANG, null);
            switch (linux.errno(result)) {
                .SUCCESS => if (result != 0) {
                    self.clearChild();
                    return true;
                } else return false,
                .INTR => continue,
                .CHILD => {
                    self.clearChild();
                    return true;
                },
                else => |err| {
                    std.log.warn("notification audio reap: {t}", .{err});
                    return false;
                },
            }
        }
    }

    /// Process exits and latest-only replacement after the service admits its
    /// newest notification. The child's argv owns the exact copied request.
    pub fn advance(self: *Player, io: std.Io, now: u64) !void {
        if (!self.reap()) {
            if (self.pidfd < 0) self.retry_at = now +| 25;
            return;
        }
        const request = self.pending orelse return;
        self.pending = null;
        var parent_text: [20]u8 = undefined;
        const parent = try std.fmt.bufPrint(&parent_text, "{d}", .{linux.getpid()});
        const child = try std.process.spawn(io, .{
            .argv = &.{ "/proc/self/exe", endpoint, parent, @tagName(request.kind), request.bytes[0..request.len] },
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .inherit,
        });
        // No stdio pipes, progress node or resource accounting were requested.
        self.pid = child.id orelse return error.SoundChildMissing;
        const descriptor = linux.pidfd_open(self.pid.?, 0);
        if (linux.errno(descriptor) != .SUCCESS) {
            self.cancel();
            self.retry_at = now +| 25;
            return error.SoundWaitUnavailable;
        }
        self.pidfd = @intCast(descriptor);
    }

    /// At process exit only: signal the child and allow a short reap grace.
    /// A stuck kernel operation cannot indefinitely retain the resident.
    /// The worker also has a parent-death SIGKILL guard.
    pub fn deinit(self: *Player) void {
        self.stop();
        if (self.pidfd >= 0) {
            var fds = [_]std.posix.pollfd{.{ .fd = self.pidfd, .events = std.posix.POLL.IN, .revents = 0 }};
            const ready = std.posix.poll(&fds, 100) catch 0;
            if (ready != 0 and self.reap()) return;
        }
        if (self.pid != null) {
            std.log.warn("notification audio retirement still pending at process exit", .{});
            self.clearChild();
        }
    }
};

/// Same executable, exact direct-parent identity, no desktop or D-Bus owner.
pub fn runWorker(io: std.Io, argv: []const []const u8) !void {
    if (argv.len != 3) return error.InvalidSoundWorker;
    const parent = try std.fmt.parseInt(linux.pid_t, argv[0], 10);
    if (parent <= 1 or linux.getppid() != parent) return error.InvalidSoundWorker;
    if (linux.errno(linux.prctl(@backingInt(linux.PR.SET_PDEATHSIG), @backingInt(linux.SIG.KILL), 0, 0, 0)) != .SUCCESS or
        linux.getppid() != parent) return error.SoundParentUnavailable;
    const hints: Hints = if (std.mem.eql(u8, argv[1], "theme"))
        .{ .name = argv[2] }
    else if (std.mem.eql(u8, argv[1], "file"))
        .{ .file = argv[2] }
    else
        return error.InvalidSoundWorker;
    const choice = hints.choose();
    if (choice == .silent) return error.InvalidSoundWorker;
    var context: Context = .{};
    defer context.stop(io);
    try context.play(io, choice);
    // Preserve the existing one-presentation lifetime until the exact owner
    // retires it. The kernel retires all child resources even if a driver
    // handshake or destruction never returns.
    var fds: [0]std.posix.pollfd = .{};
    while (true) {
        const ready = try std.posix.poll(&fds, -1);
        std.debug.assert(ready == 0);
    }
}

test "sound request owns bounded text and silent has no pending work" {
    var bytes = [_]u8{ 'b', 'e', 'l', 'l' };
    const request = (try Request.init(.{ .theme = &bytes })).?;
    bytes[0] = 'x';
    try std.testing.expectEqualStrings("bell", request.bytes[0..request.len]);
    try std.testing.expect((try Request.init(.silent)) == null);
    var player: Player = .{};
    try player.play(.{ .theme = "first" });
    try player.play(.{ .theme = "latest" });
    try std.testing.expectEqualStrings("latest", player.pending.?.bytes[0..player.pending.?.len]);
    player.stop();
    try std.testing.expect(player.pending == null and player.pid == null);
}

test "notification audio precedence and invalid explicit requests" {
    try std.testing.expectEqualStrings("message-new-instant", (Hints{}).choose().theme);
    try std.testing.expectEqualStrings("dialog-warning", (Hints{ .name = "dialog-warning" }).choose().theme);
    try std.testing.expectEqualStrings("/sound.oga", (Hints{ .name = "bell", .file = "/sound.oga" }).choose().file);
    try std.testing.expect((Hints{ .suppress = true, .file = "/sound.oga", .name = "bell" }).choose() == .silent);
    try std.testing.expect((Hints{ .name = "../bell" }).choose() == .silent);
    try std.testing.expect((Hints{ .file = "relative.oga" }).choose() == .silent);
}

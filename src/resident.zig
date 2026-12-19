//! One sequential event owner for independently configured desktop capabilities.
const std = @import("std");
const Lua = @import("lua_mod");
const posix = std.posix;
const Control = @import("control.zig");
const config_file = @import("config_file.zig");
const Stop = @import("stop.zig");
const Notification = @import("notifications/root.zig").Service;
const Wallpaper = @import("wallpaper/service.zig").Service;
const Clipboard = @import("clipboard/watch.zig");
const Watcher = @import("tray/watcher.zig").Watcher;
const Taskbar = @import("taskbar.zig");

const config_capacity = 16 * 1024;

// A new descriptor must have a named slot and an explicit poll mask.
// Disabled capabilities use fd -1 and contribute no readiness.
const PollSet = std.enums.EnumArray(enum {
    stop,
    listener,
    client,
    notifications,
    tray,
    wallpaper,
    taskbar_display,
    taskbar_desktop,
    taskbar_focus,
}, posix.pollfd);

/// Independently enabled capabilities for one session-owned resident.
pub const Config = struct {
    // Accept existing profiles without claiming a graphical capability.
    shell: ?[]const u8 = null,
    picker: bool = true,
    notifications: bool = true,
    tray: bool = true,
    wallpaper: ?[]const u8 = null,
    clipboard: ?Clipboard.Config = null,
    panel: ?Taskbar.Config = null,
};

const LegacyConfig = struct {
    shell: ?[]const u8 = null,
    picker: bool = true,
    notifications: bool = true,
    tray: bool = true,
    wallpaper: ?[]const u8 = null,
    clipboard: ?Clipboard.Config = null,
};

/// Derives the session identity from its exact runtime and display names.
pub fn signature(init: std.process.Init) ![32]u8 {
    return @import("wallpaper/service.zig").sessionIdentifier(init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.RuntimeDirectoryMissing, init.environ_map.get("WAYLAND_DISPLAY") orelse return error.WaylandDisplayMissing);
}

/// Sends one control command and exposes its accepted receipt or refusal.
pub fn request(init: std.process.Init, command: Control.Command) !void {
    var buffer: [1024]u8 = undefined;
    const reply = try Control.call(init.io, &(try signature(init)), command, &buffer);
    if (std.mem.startsWith(u8, reply, "error:")) {
        try std.Io.File.stderr().writeStreamingAll(init.io, reply);
        return error.ResidentCommandRejected;
    }
    if (command == .status) {
        try std.Io.File.stdout().writeStreamingAll(init.io, reply);
    } else if (!std.mem.eql(u8, reply, "ok\n")) return error.ControlReceiptInvalid;
}

fn readConfig(init: std.process.Init, allocator: std.mem.Allocator, explicit: ?[]const u8) !Config {
    if (explicit) |path| return readProfile(init.io, allocator, path);
    const xdg = init.environ_map.get("XDG_CONFIG_HOME") orelse "";
    const root = if (std.fs.path.isAbsolute(xdg))
        try std.fs.path.join(init.gpa, &.{ xdg, "wayspot" })
    else blk: {
        const home = init.environ_map.get("HOME") orelse "";
        if (!std.fs.path.isAbsolute(home)) {
            std.log.err("set an absolute XDG_CONFIG_HOME or HOME, or pass a resident config path", .{});
            return error.ResidentConfigHomeMissing;
        }
        break :blk try std.fs.path.join(init.gpa, &.{ home, ".config", "wayspot" });
    };
    defer init.gpa.free(root);

    const desktop = init.environ_map.get("XDG_SESSION_DESKTOP") orelse
        init.environ_map.get("XDG_CURRENT_DESKTOP") orelse "";
    const profiles: []const []const u8 = if (std.mem.eql(u8, desktop, "Snowman"))
        &.{ "snowman.lua", "snowman.json", "resident.lua", "resident.json" }
    else
        &.{ "resident.lua", "resident.json" };
    // Preserve desktop-specific selection, even for an old JSON profile.
    // Fall back only on absence; a bad selected file must fail startup.
    for (profiles) |name| {
        const path = try std.fs.path.join(init.gpa, &.{ root, name });
        defer init.gpa.free(path);
        return readProfile(init.io, allocator, path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
    }
    std.log.err("no resident config in {s}; create resident.lua or pass a path", .{root});
    return error.FileNotFound;
}

fn readProfile(io: std.Io, allocator: std.mem.Allocator, path: []const u8) !Config {
    var storage: [config_capacity]u8 = undefined;
    const bytes = try config_file.read(io, path, &storage);
    if (std.mem.endsWith(u8, path, ".lua")) return parseLuaConfig(allocator, bytes);
    const raw = try std.json.parseFromSliceLeaky(LegacyConfig, allocator, bytes, .{ .allocate = .alloc_always });
    return .{ .shell = raw.shell, .picker = raw.picker, .notifications = raw.notifications, .tray = raw.tray, .wallpaper = raw.wallpaper, .clipboard = raw.clipboard };
}

// No globals are needed to return a config table. Copy data while the VM
// is alive, then retire it before acquiring any desktop capability.
fn parseLuaConfig(allocator: std.mem.Allocator, source: []const u8) !Config {
    var lua: Lua = undefined;
    try lua.init(.{ .source_bytes = config_capacity - 1 });
    defer lua.deinit();
    const value = try lua.run(source);
    var fields = try value.table();
    defer fields.deinit();
    var config: Config = .{};
    while (fields.next()) |entry| {
        const key = entry.key.string() orelse return error.ExpectedConfigKey;
        if (std.mem.eql(u8, key, "notifications")) {
            config.notifications = entry.value.boolean() orelse return error.ExpectedBoolean;
        } else if (std.mem.eql(u8, key, "tray")) {
            config.tray = entry.value.boolean() orelse return error.ExpectedBoolean;
        } else if (std.mem.eql(u8, key, "wallpaper")) {
            const path = entry.value.string() orelse return error.ExpectedString;
            if (std.mem.indexOfScalar(u8, path, 0) != null) return error.WallpaperRootInvalid;
            config.wallpaper = try allocator.dupe(u8, path);
        } else if (std.mem.eql(u8, key, "clipboard")) {
            config.clipboard = try parseClipboardConfig(allocator, entry.value);
        } else if (std.mem.eql(u8, key, "panel")) {
            config.panel = try Taskbar.Config.parse(allocator, entry.value);
        } else return error.UnknownField;
    }
    return config;
}

fn parseClipboardConfig(allocator: std.mem.Allocator, value: Lua.Value) !Clipboard.Config {
    var fields = try value.table();
    defer fields.deinit();
    var directory: ?[]const u8 = null;
    var limits: @FieldType(Clipboard.Config, "limits") = .{};
    while (fields.next()) |entry| {
        const key = entry.key.string() orelse return error.ExpectedConfigKey;
        if (std.mem.eql(u8, key, "directory")) {
            directory = entry.value.string() orelse return error.ExpectedString;
        } else if (std.mem.eql(u8, key, "limits")) {
            var options = try entry.value.table();
            defer options.deinit();
            while (options.next()) |option| {
                const name = option.key.string() orelse return error.ExpectedConfigKey;
                matched: {
                    inline for (.{ "total_bytes", "copy_bytes", "entries", "days" }) |field| {
                        if (std.mem.eql(u8, name, field)) {
                            const number = option.value.integer() orelse return error.ExpectedInteger;
                            @field(limits, field) = std.math.cast(@TypeOf(@field(limits, field)), number) orelse return error.InvalidClipboardLimits;
                            break :matched;
                        }
                    }
                    return error.UnknownField;
                }
            }
        } else return error.UnknownField;
    }
    const capture: Clipboard.Config = .{ .directory = directory orelse return error.MissingField, .limits = limits };
    try capture.validate();
    return .{ .directory = try allocator.dupe(u8, capture.directory), .limits = limits };
}

/// Owns the configured capability lifetimes and their sequential readiness loop.
pub fn run(init: std.process.Init, path: ?[]const u8) !void {
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    const config = try readConfig(init, arena.allocator(), path);
    if (config.shell != null) std.log.warn("shell configuration is inactive in this service-only build", .{});
    if (config.wallpaper) |root| if (!std.fs.path.isAbsolute(root)) return error.WallpaperRootInvalid;
    if (config.clipboard) |capture| {
        try capture.validate();
        // An inherited single connection cannot be consumed by two owners.
        if (init.environ_map.get("WAYLAND_SOCKET") != null) return error.ClipboardNeedsDedicatedConnection;
    }
    const stop = try Stop.open();
    defer stop.close();
    const identity = try signature(init);
    var control = try Control.open(&identity);
    defer control.deinit();
    var notifications: ?Notification = if (!config.notifications) null else try Notification.init(init.gpa, init.io, init.environ_map.get("XDG_STATE_HOME"), init.environ_map.get("HOME"));
    defer if (notifications) |*service| {
        service.flush() catch |err| std.log.err("notification final flush failed: {s}", .{@errorName(err)});
        service.deinit();
    };
    var wallpaper: ?Wallpaper = if (config.wallpaper) |root| try Wallpaper.init(init, root) else null;
    defer if (wallpaper) |*service| service.deinit();
    if (wallpaper) |*service| try service.reserveStandalone(&identity);
    var tray: ?Watcher = if (config.tray) .{} else null;
    defer if (tray) |*service| service.close();
    if (tray) |*service| try service.open();
    var clipboard: Clipboard.Resident = .{};
    defer clipboard.deinit();
    if (config.clipboard) |capture| try clipboard.start(init, capture);
    var taskbar: ?*Taskbar = if (config.panel) |panel| Taskbar.open(init, panel, now(init.io)) catch |err| blk: {
        std.log.warn("taskbar unavailable: {t}", .{err});
        break :blk null;
    } else null;
    defer if (taskbar) |panel| panel.close();
    var rotating = false;
    var tray_retry: ?u64 = null;
    var notification_ready = notifications != null;
    var tray_ready = tray != null;
    var wallpaper_ready = wallpaper != null;
    var control_ready = true;
    var wallpaper_deadline: ?u64 = null;
    std.log.info("wayspot resident ready", .{});
    while (true) {
        const tick = now(init.io);
        if (notifications) |*service| {
            const signaled = try service.expire(tick);
            if (notification_ready or signaled or due(service.wake(), tick)) {
                notification_ready = try service.tick(tick);
            }
        }
        if (tray) |*service| {
            if (tray_retry) |end| {
                if (tick >= end) {
                    if (service.open()) |_| {
                        tray_retry = null;
                        tray_ready = true;
                    } else |err| switch (err) {
                        error.TrayBusUnavailable => tray_retry = tick +| 1000,
                        else => return err,
                    }
                }
            }
            if (tray_retry == null and tray_ready) {
                tray_ready = service.advance() catch |err| switch (err) {
                    error.TrayBusDisconnected => blk: {
                        service.close();
                        tray_retry = tick +| 1000;
                        break :blk false;
                    },
                    else => return err,
                };
            }
        }
        const command = if (control_ready or due(control.deadline, tick)) try control.advance(tick) else null;
        control_ready = false;
        if (command) |action| {
            if (rotating) {
                control.reject(error.RotationBusy);
            } else switch (action) {
                .rotate => {
                    if (wallpaper) |*service| {
                        if (service.request()) |_| {
                            rotating = true;
                            wallpaper_ready = true;
                        } else |err| control.reject(err);
                    } else control.reject(error.WallpaperDisabled);
                },
                .status => {
                    var buffer: [1024]u8 = undefined;
                    var writer: std.Io.Writer = .fixed(&buffer);
                    try std.json.Stringify.value(.{
                        .schema = "wayspot-resident/v1",
                        .pid = std.os.linux.getpid(),
                        .picker = false,
                        .clipboard = config.clipboard != null,
                        .clipboard_state = clipboard.status(),
                        .notifications = config.notifications,
                        .wallpaper = wallpaper != null,
                        .wallpaper_outputs = if (wallpaper) |*service| service.count() else 0,
                        .tray = config.tray,
                        .tray_items = if (tray) |*service| service.count() else 0,
                        .taskbar = if (taskbar) |panel| if (panel.hasPresented()) @as([]const u8, "visible") else "starting" else if (config.panel != null) "failed" else "disabled",
                    }, .{}, &writer);
                    try writer.writeByte('\n');
                    control.reply(writer.buffered());
                },
            }
        }
        if (wallpaper) |*service| {
            if (wallpaper_ready or due(wallpaper_deadline, now(init.io))) {
                service.advance(stop.fd) catch |err| switch (err) {
                    error.Stopped => {
                        if (notifications) |*owner| try owner.flush();
                        return;
                    },
                    else => return err,
                };
                wallpaper_ready = false;
                const current_time = now(init.io);
                wallpaper_deadline = if (service.wake(current_time)) |delay| current_time +| delay else null;
                if (service.takeResult()) |success| {
                    if (rotating) {
                        if (success) control.reply("ok\n") else control.reject(error.RotationRejected);
                    }
                    rotating = false;
                }
            }
        }
        if (taskbar) |panel| panel.turn(init.environ_map, now(init.io)) catch |err| retireTaskbar(&taskbar, err);
        const time = now(init.io);
        var timeout: ?u64 = if (notification_ready or tray_ready) 0 else null;
        if (notifications) |*service| if (service.wake()) |end| shorten(&timeout, end -| time);
        if (wallpaper_deadline) |end| shorten(&timeout, end -| time);
        if (tray_retry) |end| shorten(&timeout, end -| time);
        if (control.deadline) |end| shorten(&timeout, end -| time);
        const taskbar_display = if (taskbar) |panel| panel.displayPoll() catch |err| blk: {
            retireTaskbar(&taskbar, err);
            break :blk pollFd(-1);
        } else pollFd(-1);
        if (taskbar) |panel| if (panel.wait(time)) |ms| shorten(&timeout, ms);
        var fds = PollSet.init(.{
            .stop = pollFd(stop.fd),
            .listener = pollFd(control.listener),
            .client = pollFd(control.client),
            .notifications = pollFd(if (notifications) |*service| try service.fd() else -1),
            .tray = pollFd(if (tray) |*service| try service.fd() else -1),
            .wallpaper = if (wallpaper) |*service| service.pollFd() else pollFd(-1),
            .taskbar_display = taskbar_display,
            .taskbar_desktop = pollFd(if (taskbar) |panel| panel.watch else -1),
            .taskbar_focus = pollFd(if (taskbar) |panel| panel.receipt else -1),
        });
        const ready = (try pollTurn(init.io, &fds.values, timeout)) orelse continue;
        if (ready == 0) continue;
        if (fds.get(.stop).revents != 0) {
            try Stop.consume(init.io, stop.fd);
            if (notifications) |*service| try service.flush();
            return;
        }
        control_ready = fds.get(.listener).revents != 0 or fds.get(.client).revents != 0;
        notification_ready = notification_ready or fds.get(.notifications).revents != 0;
        tray_ready = tray_ready or fds.get(.tray).revents != 0;
        wallpaper_ready = fds.get(.wallpaper).revents != 0;
        if (taskbar) |panel| if (fds.get(.taskbar_display).revents != 0)
            panel.advanceDisplay(fds.get(.taskbar_display).revents) catch |err| retireTaskbar(&taskbar, err);
        if (taskbar) |panel| if (fds.get(.taskbar_desktop).revents != 0)
            panel.observe() catch |err| retireTaskbar(&taskbar, err);
        if (taskbar) |panel| if (fds.get(.taskbar_focus).revents != 0)
            panel.receiveFocus() catch |err| std.log.warn("taskbar focus: {t}", .{err});
    }
}

// zig-audit: acknowledge anyerror
// reason: An optional panel's transport or presentation error must not stop resident capabilities.
fn retireTaskbar(taskbar: *?*Taskbar, err: anyerror) void {
    std.log.warn("taskbar retired: {t}", .{err});
    if (taskbar.*) |bar| bar.close();
    taskbar.* = null;
}

// An interrupted wait belongs to the deadline owner, not a relative-timeout
// retry loop. Discard the interrupted revents and recompute all readiness.
fn pollTurn(io: std.Io, fds: []posix.pollfd, timeout: ?u64) !?usize {
    const linux = std.os.linux;
    const delay: i32 = if (timeout) |ms| @intCast(@min(ms, std.math.maxInt(i32))) else -1;
    const result = linux.poll(fds.ptr, fds.len, delay);
    switch (linux.errno(result)) {
        .SUCCESS => return result,
        .INTR => {
            try io.checkCancel();
            return null;
        },
        .NOMEM => return error.SystemResources,
        else => return error.ResidentPollFailed,
    }
}

fn due(deadline: ?u64, tick: u64) bool {
    return if (deadline) |end| tick >= end else false;
}

fn now(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).toMilliseconds());
}
fn pollFd(fd: posix.fd_t) posix.pollfd {
    return .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
}
fn shorten(timeout: *?u64, delay: u64) void {
    timeout.* = if (timeout.*) |old| @min(old, delay) else delay;
}

test "capability configuration is strict and individually optional" {
    const value = try std.json.parseFromSlice(Config, std.testing.allocator, "{\"picker\":false,\"notifications\":false,\"tray\":false,\"wallpaper\":null}", .{});
    defer value.deinit();
    try std.testing.expect(!value.value.picker and !value.value.notifications and !value.value.tray and value.value.wallpaper == null);
    try std.testing.expectError(error.UnknownField, std.json.parseFromSlice(Config, std.testing.allocator, "{\"unknown\":true}", .{}));
}

test "resident config admits only bounded regular file bytes" {
    const io = std.testing.io;
    const linux = std.os.linux;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try fixture.dir.realPath(io, &root_buf)];
    const good = "{\"picker\":false,\"notifications\":false,\"tray\":false,\"wallpaper\":null}";
    try fixture.dir.writeFile(io, .{ .sub_path = "config", .data = good });
    try fixture.dir.symLink(io, "config", "linked", .{});
    try fixture.dir.createDir(io, "directory", .default_dir);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(
        fixture.dir.handle,
        "fifo",
        linux.S.IFIFO | 0o600,
        0,
    )));
    try fixture.dir.symLink(io, "fifo", "linked-fifo", .{});
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var bytes: [config_capacity]u8 = undefined;
    for ([_][]const u8{ "config", "linked" }) |name| {
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ root, name });
        try std.testing.expectEqualStrings(good, try @import("config_file.zig").read(io, path, &bytes));
    }
    for ([_][]const u8{ "directory", "fifo", "linked-fifo" }) |name| {
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ root, name });
        try std.testing.expectError(error.ResidentConfigNotRegularFile, @import("config_file.zig").read(io, path, &bytes));
    }
    var padded: [config_capacity]u8 = @splat(' ');
    @memcpy(padded[0..good.len], good);
    try fixture.dir.writeFile(io, .{ .sub_path = "below", .data = padded[0 .. padded.len - 1] });
    try fixture.dir.writeFile(io, .{ .sub_path = "limit", .data = &padded });
    const below = try std.fmt.bufPrint(&path_buf, "{s}/below", .{root});
    try std.testing.expectEqualSlices(u8, padded[0 .. padded.len - 1], try @import("config_file.zig").read(io, below, &bytes));
    const limit = try std.fmt.bufPrint(&path_buf, "{s}/limit", .{root});
    try std.testing.expectError(error.StreamTooLong, @import("config_file.zig").read(io, limit, &bytes));
}

test "resident poll distinguishes timeout from actual descriptor readiness" {
    const io = std.testing.io;
    const linux = std.os.linux;
    const fd_result = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(fd_result));
    const fd: posix.fd_t = @intCast(fd_result);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    var fds = [_]posix.pollfd{pollFd(fd)};
    try std.testing.expectEqual(@as(?usize, 0), try pollTurn(io, &fds, 0));
    try std.testing.expectEqual(@as(i16, 0), fds[0].revents);
    const value: u64 = 1;
    try file.writeStreamingAll(io, std.mem.asBytes(&value));
    try std.testing.expectEqual(@as(?usize, 1), try pollTurn(io, &fds, 0));
    try std.testing.expect(fds[0].revents & posix.POLL.IN != 0);
}

test "clipboard capture requires explicit private path and validated limits" {
    const t = std.testing;
    const defaults = try std.json.parseFromSlice(Config, t.allocator, "{}", .{});
    defer defaults.deinit();
    try t.expect(defaults.value.clipboard == null);
    const off = try std.json.parseFromSlice(Config, t.allocator, "{\"clipboard\":null}", .{});
    defer off.deinit();
    try t.expect(off.value.clipboard == null);
    const enabled = try std.json.parseFromSlice(Config, t.allocator,
        \\{"picker":false,"clipboard":{"directory":"/private/history","limits":{"days":7,"entries":12}}}
    , .{});
    defer enabled.deinit();
    const capture = enabled.value.clipboard.?;
    try capture.validate();
    try t.expectEqual(7, capture.limits.days);
    try t.expectEqual(12, capture.limits.entries);
    try t.expectEqual(128 * 1024 * 1024, capture.limits.copy_bytes);
    try t.expectEqual(2 * 1024 * 1024 * 1024, capture.limits.total_bytes);
    try t.expectError(error.MissingField, std.json.parseFromSlice(Config, t.allocator, "{\"clipboard\":{}}", .{}));
    try t.expectError(error.UnknownField, std.json.parseFromSlice(Config, t.allocator,
        \\{"clipboard":{"directory":"/private/history","limits":{"day":3}}}
    , .{}));
    for ([_][]const u8{ "", "relative", "/private\x00other" }) |directory| {
        const invalid: Clipboard.Config = .{ .directory = directory };
        try t.expectError(error.PrivateClipboardDirectoryRequired, invalid.validate());
    }
    const invalid: Clipboard.Config = .{ .directory = "/private", .limits = .{ .total_bytes = 1 } };
    try t.expectError(error.InvalidClipboardLimits, invalid.validate());
}

test "resident Lua config has the same policy and owns data after Lua closes" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const off = try parseLuaConfig(arena.allocator(), "return { wallpaper = nil, clipboard = nil }");
    try t.expect(off.notifications and off.tray and off.wallpaper == null and off.clipboard == null);
    const value = try parseLuaConfig(arena.allocator(),
        \\local home = "/fixture"
        \\return {
        \\    notifications = false, tray = true, wallpaper = home .. "/images",
        \\    clipboard = { directory = home .. "/history", limits = { days = 7, entries = 12 } },
        \\}
    );
    try t.expect(!value.notifications and value.tray);
    try t.expectEqualStrings("/fixture/images", value.wallpaper.?);
    try t.expectEqualStrings("/fixture/history", value.clipboard.?.directory);
    try t.expectEqual(7, value.clipboard.?.limits.days);
    try t.expectEqual(12, value.clipboard.?.limits.entries);
    try t.expectEqual(128 * 1024 * 1024, value.clipboard.?.limits.copy_bytes);
}

test "resident Lua refuses unknown keys, wrong types and unbounded scripts" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectError(error.ExpectedTable, parseLuaConfig(a, "return false"));
    try t.expectError(error.ExpectedConfigKey, parseLuaConfig(a, "return { true }"));
    try t.expectError(error.ExpectedBoolean, parseLuaConfig(a, "return { notifications = 1 }"));
    try t.expectError(error.UnknownField, parseLuaConfig(a, "return { notification = true }"));
    try t.expectError(error.UnknownField, parseLuaConfig(a, "return { clipboard = { directory = '/private', limits = { day = 3 } } }"));
    try t.expectError(error.MissingField, parseLuaConfig(a, "return { clipboard = {} }"));
    try t.expectError(error.ExpectedInteger, parseLuaConfig(a, "return { clipboard = { directory = '/private', limits = { entries = 1.5 } } }"));
    try t.expectError(error.InvalidClipboardLimits, parseLuaConfig(a, "return { clipboard = { directory = '/private', limits = { days = -1 } } }"));
    try t.expectError(error.ScriptRejected, parseLuaConfig(a, "return os.getenv('HOME')"));
    try t.expectError(error.InstructionLimit, parseLuaConfig(a, "while true do end"));
}

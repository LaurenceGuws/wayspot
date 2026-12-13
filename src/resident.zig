//! One sequential event owner for independently configured desktop capabilities.
const std = @import("std");
const posix = std.posix;
const Control = @import("control.zig");
const Stop = @import("stop.zig");
const UiOwner = @import("ui/owner.zig");
const Picker = @import("picker/session.zig");
const picker = @import("picker/root.zig");
const Notification = @import("notifications/root.zig").Service;
const Wallpaper = @import("wallpaper/wayland.zig").Service;
const Clipboard = @import("clipboard/watch.zig");
const Watcher = @import("tray/watcher.zig").Watcher;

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
    display,
    tray_worker,
    clipboard_worker,
}, posix.pollfd);

/// Independently enabled capabilities for one session-owned resident.
pub const Config = struct {
    picker: bool = true,
    notifications: bool = true,
    tray: bool = true,
    wallpaper: ?[]const u8 = null,
    clipboard: ?Clipboard.Config = null,
};

/// Derives the session identity from its exact runtime and display names.
pub fn signature(init: std.process.Init) ![32]u8 {
    return @import("wallpaper/wayland.zig").sessionIdentifier(init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.RuntimeDirectoryMissing, init.environ_map.get("WAYLAND_DISPLAY") orelse return error.WaylandDisplayMissing);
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

fn readConfig(io: std.Io, path: []const u8, storage: *[config_capacity]u8) ![]const u8 {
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

/// Owns the configured capability lifetimes and their sequential readiness loop.
pub fn run(init: std.process.Init, path: []const u8) !void {
    var storage: [config_capacity]u8 = undefined;
    const bytes = try readConfig(init.io, path, &storage);
    const parsed = try std.json.parseFromSlice(Config, init.gpa, bytes, .{});
    defer parsed.deinit();
    const config = parsed.value;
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
    var ui_owner: UiOwner = .{ .env = init.environ_map };
    // libdbus can also be used by the existing bounded picker tray worker.
    if ((config.notifications or config.tray) and @import("dbus_c").dbus_threads_init_default() == 0) return error.DbusThreadsUnavailable;
    var notifications: ?Notification = if (config.notifications) try Notification.init(init.gpa, init.io, init.environ_map.get("XDG_STATE_HOME"), init.environ_map.get("HOME"), &ui_owner) else null;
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
    const picker_directory = if (config.clipboard) |capture| capture.directory else init.environ_map.get("WAYSPOT_CLIPBOARD_DIR");
    var current: ?*Picker = null;
    defer closePicker(&current, .dismiss);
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
            const signaled = try service.nativeTurn(tick);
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
                .summon => {
                    if (!config.picker) {
                        control.reject(error.PickerDisabled);
                    } else if (current != null) {
                        control.reply("ok\n");
                    } else if (Picker.open(init, &ui_owner, config.tray, picker_directory)) |session| {
                        current = session;
                        control.reply("ok\n");
                    } else |err| control.reject(err);
                },
                .dismiss => {
                    if (!config.picker) {
                        control.reject(error.PickerDisabled);
                    } else {
                        if (finishPicker(&current, .dismiss)) |_| control.reply("ok\n") else |err| control.reject(err);
                    }
                },
                .rotate => {
                    if (wallpaper) |*service| {
                        if (service.request()) |_| {
                            rotating = true;
                            wallpaper_ready = true;
                        } else |err| control.reject(err);
                    } else control.reject(error.WallpaperDisabled);
                },
                .status => {
                    var buffer: [512]u8 = undefined;
                    var writer: std.Io.Writer = .fixed(&buffer);
                    try std.json.Stringify.value(.{
                        .schema = "wayspot-resident/v1",
                        .pid = std.os.linux.getpid(),
                        .picker = config.picker,
                        .picker_visible = current != null,
                        .clipboard = config.clipboard != null,
                        .clipboard_state = clipboard.status(),
                        .notifications = config.notifications,
                        .notification_visible = if (notifications) |*service| service.visible() else false,
                        .wallpaper = wallpaper != null,
                        .wallpaper_outputs = if (wallpaper) |*service| service.count() else 0,
                        .tray = config.tray,
                        .tray_items = if (tray) |*service| service.count() else 0,
                        .video_users = 0, // Retained for resident/v1 clients.
                        .native_ui_users = ui_owner.native_users,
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
        const picker_more = pump(&current);
        if (notifications) |*service| {
            // Picker startup and focus fences can dispatch events for the banner.
            if (try service.nativeTurn(now(init.io))) notification_ready = true;
        }
        const time = now(init.io);
        var timeout: ?u64 = if (notification_ready or tray_ready or picker_more) 0 else null;
        if (notifications) |*service| if (service.wake()) |end| shorten(&timeout, end -| time);
        if (wallpaper_deadline) |end| shorten(&timeout, end -| time);
        if (tray_retry) |end| shorten(&timeout, end -| time);
        if (control.deadline) |end| shorten(&timeout, end -| time);
        if (current) |session| shorten(&timeout, session.view.waitTimeout());
        var fds = PollSet.init(.{
            .stop = pollFd(stop.fd),
            .listener = pollFd(control.listener),
            .client = pollFd(control.client),
            .notifications = pollFd(if (notifications) |*service| try service.fd() else -1),
            .tray = pollFd(if (tray) |*service| try service.fd() else -1),
            .wallpaper = if (wallpaper) |*service| service.pollFd() else pollFd(-1),
            .display = pollFd(ui_owner.nativeFd()),
            .clipboard_worker = pollFd(if (current) |session| session.state.clipboardFd() else -1),
            .tray_worker = pollFd(if (current) |session| session.view.tray_wake_fd else -1),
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
        ui_owner.readNative(fds.get(.display).revents) catch |err| {
            std.log.warn("native UI display failed: {s}", .{@errorName(err)});
            closePicker(&current, .dismiss);
            if (notifications) |*service| service.displayLost();
        };
        if (fds.get(.tray_worker).revents & (posix.POLL.HUP | posix.POLL.ERR | posix.POLL.NVAL) != 0) {
            std.log.warn("picker tray wake descriptor failed", .{});
            closePicker(&current, .dismiss);
        }
    }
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

fn pump(current: *?*Picker) bool {
    const session = current.* orelse return false;
    var batch: picker.Events = .{};
    session.view.nativeEvents(&batch) catch |err| {
        std.log.warn("picker input failed: {s}", .{@errorName(err)});
        closePicker(current, .dismiss);
        return false;
    };
    if (batch.count == 0) return false;
    const action = session.advance(&batch) catch |err| {
        std.log.warn("picker transition failed: {s}", .{@errorName(err)});
        closePicker(current, .dismiss);
        return false;
    };
    switch (action) {
        .wait, .draw => return batch.more,
        .dismiss, .launch, .focus => {
            closePicker(current, action);
            return false;
        },
    }
}

fn finishPicker(current: *?*Picker, selected: picker.Action) !void {
    const session = current.* orelse return;
    current.* = null;
    try session.finish(selected);
}

fn closePicker(current: *?*Picker, selected: picker.Action) void {
    const init = if (current.*) |session| session.process else return;
    finishPicker(current, selected) catch |err| {
        if (selected == .focus) @import("picker/navigator.zig").reportFailure(init, err) else std.log.err("picker finish failed: {s}", .{@errorName(err)});
    };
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
        try std.testing.expectEqualStrings(good, try readConfig(io, path, &bytes));
    }
    for ([_][]const u8{ "directory", "fifo", "linked-fifo" }) |name| {
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ root, name });
        try std.testing.expectError(error.ResidentConfigNotRegularFile, readConfig(io, path, &bytes));
    }
    var padded: [config_capacity]u8 = @splat(' ');
    @memcpy(padded[0..good.len], good);
    try fixture.dir.writeFile(io, .{ .sub_path = "below", .data = padded[0 .. padded.len - 1] });
    try fixture.dir.writeFile(io, .{ .sub_path = "limit", .data = &padded });
    const below = try std.fmt.bufPrint(&path_buf, "{s}/below", .{root});
    try std.testing.expectEqualSlices(u8, padded[0 .. padded.len - 1], try readConfig(io, below, &bytes));
    const limit = try std.fmt.bufPrint(&path_buf, "{s}/limit", .{root});
    try std.testing.expectError(error.StreamTooLong, readConfig(io, limit, &bytes));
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

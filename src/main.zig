//! Starts one native Wayspot process.

const std = @import("std");
const apps = @import("apps/catalog.zig");
const cli = @import("cli.zig");
const cmd = @import("cmd.zig");
const tray_watcher = @import("tray/watcher.zig");
const desktop_files = @import("apps/desktop_files.zig");
const launch = @import("apps/launch.zig");
const notification = @import("notifications/history.zig");
const Picker = @import("picker/session.zig");
const wallpaper = @import("wallpaper/wayland.zig");
const resident = @import("resident.zig");

/// Dispatches one foreground desktop capability or the default application picker.
pub fn main(init: std.process.Init) !u8 {
    var argument_iterator = try std.process.Args.Iterator.initAllocator(
        init.minimal.args,
        init.gpa,
    );
    defer argument_iterator.deinit();
    if (!argument_iterator.skip()) return error.ArgumentsInvalid;
    // The private helper has its own argv limit, plus the dispatch word.
    const argument_capacity = @max(cmd.argument_capacity + 1, launch.argument_capacity + 1);
    var arguments: [argument_capacity][]const u8 = undefined;
    var argument_count: usize = 0;
    while (argument_iterator.next()) |argument| {
        if (argument_count == arguments.len) return error.TooManyArguments;
        arguments[argument_count] = argument;
        argument_count += 1;
    }

    const argv = arguments[0..argument_count];
    if (argument_count > 0 and std.mem.eql(u8, argv[0], "--launch-plan")) {
        try launch.runPlan(init, argv[1..]);
        return 0;
    }
    if (argument_count > cmd.argument_capacity) return 2;
    if (argument_count > 0 and std.mem.eql(u8, argv[0], "clipboard")) {
        if (argument_count < 3 or argument_count > 4 or !std.mem.eql(u8, argv[1], "watch")) return 2;
        try @import("clipboard/watch.zig").run(init, argv[2], if (argument_count == 4) argv[3] else "{}");
        return 0;
    }
    if (argument_count > 0 and std.mem.eql(u8, argv[0], "resident")) {
        if (argument_count != 2) return 2;
        if (std.mem.eql(u8, argv[1], "status")) {
            try resident.request(init, .status);
        } else {
            try resident.run(init, argv[1]);
        }
        return 0;
    }
    if (argument_count > 0 and std.mem.eql(u8, argv[0], "picker")) {
        if (argument_count == 1) {
            try resident.request(init, .summon);
        } else if (argument_count == 2 and std.mem.eql(u8, argv[1], "dismiss")) {
            try resident.request(init, .dismiss);
        } else return 2;
        return 0;
    }
    if (argument_count > 0) {
        if (std.mem.eql(u8, argv[0], "tray")) {
            if (argument_count != 1) return 2;
            try tray_watcher.run(init.io);
            return 0;
        }
        if (cmd.resolveCompletion(argv) catch return 2) |meaning| {
            return perform(init, meaning, null);
        }
        if (cmd.resolveWallpaper(argv) catch return 2) |meaning| {
            return perform(init, meaning, null);
        }
        if (cmd.resolveNotifications(argv) catch return 2) |meaning| {
            return perform(init, meaning, null);
        }
    }

    return runApplications(init, argv);
}

// Inlining this path makes every resident probe the standalone picker's large stack frame.
noinline fn runApplications(init: std.process.Init, argv: []const []const u8) !u8 {
    if (argv.len == 0) return Picker.run(init);
    var found = try desktop_files.discover(init.gpa, init.io, init.environ_map);
    defer found.list.deinit();

    var query_bytes: [apps.query_capacity]u8 = undefined;
    const meaning = cmd.resolveApps(argv, found.list.slice(), &query_bytes) catch |err| {
        return switch (err) {
            error.ArgumentsInvalid,
            error.QueryInvalid,
            error.QueryTooLong,
            error.ApplicationAmbiguous,
            error.ApplicationNotFound,
            => {
                var stdout_buffer: [4096]u8 = undefined;
                var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
                try stdout_writer.interface.writeAll(cli.help);
                try stdout_writer.interface.flush();
                return 2;
            },
            else => |other| return other,
        };
    };
    return perform(init, meaning, &found);
}

fn perform(init: std.process.Init, meaning: cmd.Cmd, discovery: ?*const desktop_files.Discovery) !u8 {
    switch (meaning) {
        .completion => {
            var stdout_buffer: [4096]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
            try cli.writeBash(&stdout_writer.interface);
            try stdout_writer.interface.flush();
        },
        .wallpaper => |wallpaper_command| switch (wallpaper_command) {
            .run => |root| try runWallpaper(init, root),
            .rotate => {
                if (resident.request(init, .rotate)) |_| {
                    return 0;
                } else |err| {
                    if (err != error.ResidentUnavailable) return err;
                }
                const runtime = init.environ_map.get("XDG_RUNTIME_DIR") orelse
                    return error.RuntimeDirectoryMissing;
                const display = init.environ_map.get("WAYLAND_DISPLAY") orelse
                    return error.WaylandDisplayMissing;
                const identifier = try wallpaper.sessionIdentifier(runtime, display);
                try wallpaper.requestRotation(init.io, &identifier);
            },
        },
        .apps => |app| {
            const found = discovery orelse return error.ApplicationDiscoveryMissing;
            const applications = found.list.slice();
            switch (app) {
                .list => |query| {
                    var stdout_buffer: [4096]u8 = undefined;
                    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
                    try cli.writeApps(&stdout_writer.interface, applications, query);
                    try stdout_writer.interface.flush();
                },
                .open => |index| {
                    if (index >= applications.len) return error.ApplicationIndexInvalid;
                    var process = launch.Native{ .io = init.io, .environ_map = init.environ_map };
                    try launch.spawn(&process, &applications[index], found.terminal, found.home);
                },
            }
        },
        .notifications => |notification_command| switch (notification_command) {
            .run => try runNotifications(init),
            .history => try printNotificationHistory(init),
        },
    }
    return 0;
}

fn runWallpaper(init: std.process.Init, root: []const u8) !void {
    try wallpaper.run(init, root);
}

fn runNotifications(init: std.process.Init) !void {
    try @import("notifications/root.zig").run(
        init.gpa,
        init.io,
        init.environ_map.get("XDG_STATE_HOME"),
        init.environ_map.get("HOME"),
        init.environ_map,
    );
}

fn printNotificationHistory(init: std.process.Init) !void {
    var history = try notification.inspect(
        init.gpa,
        init.io,
        init.environ_map.get("XDG_STATE_HOME"),
        init.environ_map.get("HOME"),
    );
    defer history.deinit(init.gpa);
    const bytes = try notification.format(init.gpa, &history);
    defer init.gpa.free(bytes);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    try stdout_writer.interface.writeAll(bytes);
    try stdout_writer.interface.flush();
}

//! Starts one Wayspot process.

const std = @import("std");
const apps = @import("apps/catalog.zig");
const cli = @import("cli.zig");
const cmd = @import("cmd.zig");
const tray_watcher = @import("tray/watcher.zig");
const desktop_files = @import("apps/desktop_files.zig");
const launch = @import("apps/launch.zig");
const notification = @import("notifications/history.zig");
const Picker = @import("picker/session.zig");
const wallpaper = @import("wallpaper/service.zig");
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
    if (argument_count > 0 and std.mem.eql(u8, argv[0], cmd.launch_endpoint)) {
        try launch.runPlan(init, argv[1..]);
        return 0;
    }
    // Preserve the fresh-process picker fast path: no grammar scratch,
    // completion discovery, or other capability work before picker startup.
    if (argv.len == 0) return runApplications(init, &.{}, false);
    return dispatch(init, argv);
}

// Do not reserve parser/dispatch workspace in the default picker entrypoint.
noinline fn dispatch(init: std.process.Init, argv: []const []const u8) !u8 {
    if (std.mem.eql(u8, argv[0], cli.describe_endpoint)) {
        if (argv.len != 1) return 2;
        try cli.writeSchema(init);
        return 0;
    }
    if (std.mem.eql(u8, argv[0], cli.complete_endpoint)) {
        if (argv.len < 2 or argv.len > cmd.argument_capacity + 1) return 2;
        cli.writeCompletion(init, argv[1 .. argv.len - 1], argv[argv.len - 1]) catch return 2;
        return 0;
    }
    var scratch: [cmd.argument_capacity]cli.Binding = undefined;
    const parsed = cmd.admit(argv, &scratch);
    switch (parsed) {
        .failure => |failure| {
            try cli.writeDiagnostic(init, failure);
            return 2;
        },
        .version => return 2,
        .help => |scope| {
            try cli.writeHelp(init, scope);
            return 0;
        },
        .invoke => |call| return perform(init, call, argv),
    }
}

// Inlining this path makes every resident probe the standalone picker's large stack frame.
noinline fn runApplications(init: std.process.Init, values: []const []const u8, list: bool) !u8 {
    if (values.len == 0 and !list) return Picker.run(init);
    var found = try desktop_files.discover(init.gpa, init.io, init.environ_map);
    defer found.list.deinit();

    var query_bytes: [apps.query_capacity]u8 = undefined;
    const meaning = cmd.resolveApps(values, list, found.list.slice(), &query_bytes) catch |err| {
        return switch (err) {
            error.ArgumentsInvalid,
            error.QueryInvalid,
            error.QueryTooLong,
            error.ApplicationAmbiguous,
            error.ApplicationNotFound,
            => {
                const scope = cmd.admit(&.{"--help"}, &.{}).help;
                try cli.writeHelp(init, scope);
                return 2;
            },
            else => |other| return other,
        };
    };
    switch (meaning) {
        .list => |query| {
            var stdout_buffer: [4096]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
            try cli.writeApps(&stdout_writer.interface, found.list.slice(), query);
            try stdout_writer.interface.flush();
        },
        .open => |index| {
            const applications = found.list.slice();
            if (index >= applications.len) return error.ApplicationIndexInvalid;
            var process = launch.Process{ .io = init.io, .environ_map = init.environ_map };
            try launch.spawn(&process, &applications[index], found.terminal, found.home);
        },
    }
    return 0;
}

noinline fn perform(init: std.process.Init, call: cmd.G.Invocation, argv: []const []const u8) !u8 {
    switch (call.action) {
        .open_app => return runApplications(init, argv, false),
        .list_apps => return runApplications(init, argv[1..], true),
        .completion => try cli.writeShell(init, call.argument(0).?.asEnum(cmd.Shell).?),
        .clipboard_show => try resident.request(init, .clipboard),
        .clipboard_watch => try runClipboard(init, call.argument(0).?.text, if (call.argument(1)) |value| value.text else "{}"),
        .resident => try resident.run(init, if (call.argument(0)) |arg| arg.text else null),
        .status => try resident.request(init, .status),
        .picker => try resident.request(init, .summon),
        .dismiss => try resident.request(init, .dismiss),
        .tray => try runTray(init),
        .wallpaper => try runWallpaper(init, call.argument(0).?.text),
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
        .notifications => try runNotifications(init),
        .history => try printNotificationHistory(init),
    }
    return 0;
}

// Long-lived capability frames must not reserve storage for other routes.
noinline fn runClipboard(init: std.process.Init, directory: []const u8, limits: []const u8) !void {
    try @import("clipboard/watch.zig").run(init, directory, limits);
}

noinline fn runTray(init: std.process.Init) !void {
    try tray_watcher.run(init.io);
}

noinline fn runWallpaper(init: std.process.Init, root: []const u8) !void {
    try wallpaper.run(init, root);
}

noinline fn runNotifications(init: std.process.Init) !void {
    try @import("notifications/root.zig").run(
        init.gpa,
        init.io,
        init.environ_map.get("XDG_STATE_HOME"),
        init.environ_map.get("HOME"),
        init.environ_map,
    );
}

noinline fn printNotificationHistory(init: std.process.Init) !void {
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

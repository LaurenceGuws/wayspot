//! Resolves bounded command arguments before invoking desktop capabilities.

const std = @import("std");
const builtin = @import("builtin");
const apps = @import("apps/catalog.zig");

/// Maximum public command arguments, excluding the executable name.
pub const argument_capacity = 64;
const query_capacity = apps.query_capacity;
/// Top-level words offered by Bash completion; hidden helpers are not included.
pub const modes = [_][]const u8{
    "apps", "notifications", "wallpaper", "tray", "resident", "picker", "clipboard",
};
/// Notification subcommands offered by Bash completion.
pub const notification_operations = [_][]const u8{"history"};
/// Wallpaper subcommands offered alongside directory completion.
pub const wallpaper_operations = [_][]const u8{"rotate"};

/// Resolved commands for the shared capability dispatcher.
/// Paths and queries borrow caller storage; application indexes refer to the supplied list.
pub const Cmd = union(enum) {
    completion: enum { bash },
    wallpaper: union(enum) { run: []const u8, rotate },
    apps: union(enum) {
        list: []const u8,
        open: u16,
    },
    notifications: union(enum) {
        run,
        history,
    },
};

comptime {
    std.debug.assert(std.meta.fieldNames(Cmd).len == 4);
    std.debug.assert(std.meta.fieldNames(@FieldType(Cmd, "wallpaper")).len == 2);
    std.debug.assert(std.meta.fieldNames(@FieldType(Cmd, "apps")).len == 2);
    std.debug.assert(std.meta.fieldNames(@FieldType(Cmd, "notifications")).len == 2);
    std.debug.assert(modes.len == 7);
    std.debug.assert(apps.app_capacity <= std.math.maxInt(u16) + 1);
}

/// Returns null outside completion mode; rejects anything except completion bash.
pub fn resolveCompletion(argv: []const []const u8) !?Cmd {
    if (argv.len == 0 or !std.mem.eql(u8, argv[0], "completion")) return null;
    if (argv.len == 2 and std.mem.eql(u8, argv[1], "bash")) return .{ .completion = .bash };
    return error.CompletionArgumentsInvalid;
}

/// Returns null outside wallpaper mode; borrows one root or selects exact rotate.
pub fn resolveWallpaper(argv: []const []const u8) !?Cmd {
    if (argv.len == 0 or !std.mem.eql(u8, argv[0], "wallpaper")) return null;
    if (argv.len != 2) return error.WallpaperArgumentsInvalid;
    if (std.mem.eql(u8, argv[1], "rotate")) return .{ .wallpaper = .rotate };
    return .{ .wallpaper = .{ .run = argv[1] } };
}

/// Returns null outside notification mode; admits only run and history.
pub fn resolveNotifications(argv: []const []const u8) !?Cmd {
    if (argv.len > argument_capacity) return error.TooManyArguments;
    if (argv.len == 0 or !std.mem.eql(u8, argv[0], "notifications")) return null;
    if (argv.len == 1) return .{ .notifications = .run };
    if (argv.len == 2 and std.mem.eql(u8, argv[1], "history")) {
        return .{ .notifications = .history };
    }
    return error.NotificationArgumentsInvalid;
}

/// Joins valid arguments into the bounded caller buffer, then resolves list or exact launch.
/// Invalid UTF-8, argument count and query length leave the buffer unchanged.
/// A list borrows the buffer; an exact launch returns an index into applications.
pub fn resolveApps(
    argv: []const []const u8,
    applications: []const apps.App,
    query_bytes: *[query_capacity]u8,
) !Cmd {
    if (argv.len == 0) return error.ArgumentsInvalid;
    if (argv.len > argument_capacity) return error.TooManyArguments;
    if (applications.len > apps.app_capacity) return error.TooManyApplications;

    const values = if (std.mem.eql(u8, argv[0], "apps")) argv[1..] else argv;
    var next: [query_capacity]u8 = undefined;
    var length: usize = 0;
    for (values, 0..) |value, index| {
        if (!std.unicode.utf8ValidateSlice(value)) return error.QueryInvalid;
        if (index > 0) {
            if (length == query_capacity) return error.QueryTooLong;
            next[length] = ' ';
            length += 1;
        }
        if (value.len > query_capacity - length) return error.QueryTooLong;
        @memcpy(next[length..][0..value.len], value);
        length += value.len;
    }
    @memcpy(query_bytes[0..length], next[0..length]);
    const query = query_bytes[0..length];
    if (std.mem.eql(u8, argv[0], "apps")) return .{ .apps = .{ .list = query } };

    const index = try apps.exact(applications, query);
    if (index > std.math.maxInt(u16)) return error.ApplicationIndexTooLarge;
    return .{ .apps = .{ .open = @intCast(index) } };
}

test "notification meanings resolve before applications exist" {
    try expectNotifications(&.{"notifications"}, .run);
    try expectNotifications(&.{ "notifications", "history" }, .history);
    try std.testing.expectEqual(@as(?Cmd, null), try resolveNotifications(&.{"apps"}));
    try std.testing.expectError(
        error.NotificationArgumentsInvalid,
        resolveNotifications(&.{ "notifications", "unknown" }),
    );
}

test "Bash completion resolves before applications exist" {
    try std.testing.expectEqual(
        .bash,
        (try resolveCompletion(&.{ "completion", "bash" })).?.completion,
    );
    try std.testing.expectEqual(@as(?Cmd, null), try resolveCompletion(&.{"apps"}));
    try std.testing.expectError(
        error.CompletionArgumentsInvalid,
        resolveCompletion(&.{"completion"}),
    );
    try std.testing.expectError(
        error.CompletionArgumentsInvalid,
        resolveCompletion(&.{ "completion", "unknown" }),
    );
}

test "wallpaper borrows one root or resolves exact rotate before applications exist" {
    const path = "/wallpapers";
    const meaning = (try resolveWallpaper(&.{ "wallpaper", path })).?;
    try std.testing.expectEqualStrings(path, meaning.wallpaper.run);
    try std.testing.expectEqual(@intFromPtr(path.ptr), @intFromPtr(meaning.wallpaper.run.ptr));
    try std.testing.expectEqual(
        .rotate,
        (try resolveWallpaper(&.{ "wallpaper", "rotate" })).?.wallpaper,
    );
    try std.testing.expectEqual(@as(?Cmd, null), try resolveWallpaper(&.{"apps"}));
    try std.testing.expectEqual(@as(?Cmd, null), try resolveWallpaper(&.{"notifications"}));
    try std.testing.expectError(error.WallpaperArgumentsInvalid, resolveWallpaper(&.{"wallpaper"}));
    try std.testing.expectError(
        error.WallpaperArgumentsInvalid,
        resolveWallpaper(&.{ "wallpaper", path, "extra" }),
    );
}

test "apps list borrows one exact bounded query" {
    var bytes: [query_capacity]u8 = @splat(0xaa);
    const command = try resolveApps(&.{ "apps", "terminal", "editor" }, &.{}, &bytes);
    try std.testing.expectEqualStrings("terminal editor", command.apps.list);

    const exact: [query_capacity]u8 = @splat('x');
    const boundary = try resolveApps(&.{ "apps", &exact }, &.{}, &bytes);
    try std.testing.expectEqualStrings(&exact, boundary.apps.list);

    const before = bytes;
    try std.testing.expectError(
        error.QueryTooLong,
        resolveApps(&.{ "apps", &exact, "" }, &.{}, &bytes),
    );
    try std.testing.expectEqualSlices(u8, &before, &bytes);
}

test "only exact identities become checked app indexes" {
    const applications = [_]apps.App{
        testApp("alpha.desktop", "Alpha"),
        testApp("ghostty.desktop", "Ghostty"),
        testApp("other-ghostty.desktop", "Ghostty"),
    };
    var bytes: [query_capacity]u8 = undefined;
    try expectOpen(try resolveApps(&.{"Alpha"}, &applications, &bytes), 0);
    try expectOpen(try resolveApps(&.{"ghostty.desktop"}, &applications, &bytes), 1);
    try std.testing.expectError(
        error.ApplicationAmbiguous,
        resolveApps(&.{"Ghostty"}, &applications, &bytes),
    );
    try std.testing.expectError(
        error.ApplicationNotFound,
        resolveApps(&.{"ghsotty"}, &applications, &bytes),
    );
}

test "invalid UTF-8 and argument overflow publish no command or query" {
    var bytes: [query_capacity]u8 = @splat(0x5a);
    const before = bytes;
    try std.testing.expectError(
        error.QueryInvalid,
        resolveApps(&.{ "apps", "\xff" }, &.{}, &bytes),
    );
    try std.testing.expectEqualSlices(u8, &before, &bytes);

    const too_many: [argument_capacity + 1][]const u8 = @splat("x");
    try std.testing.expectError(
        error.TooManyArguments,
        resolveApps(&too_many, &.{}, &bytes),
    );
    try std.testing.expectError(error.TooManyArguments, resolveNotifications(&too_many));
    try std.testing.expectEqualSlices(u8, &before, &bytes);
}

test "exact argument capacity is accepted and the next argument is rejected" {
    var exact: [argument_capacity][]const u8 = @splat("");
    exact[0] = "apps";
    var bytes: [query_capacity]u8 = undefined;
    const command = try resolveApps(&exact, &.{}, &bytes);
    try std.testing.expect(command == .apps);
    try std.testing.expectEqual(argument_capacity - 2, command.apps.list.len);

    const too_many: [argument_capacity + 1][]const u8 = @splat("");
    try std.testing.expectError(
        error.TooManyArguments,
        resolveApps(&too_many, &.{}, &bytes),
    );
}

test "arbitrary app argument bytes remain bounded and exact" {
    if (builtin.fuzz) {
        try std.testing.fuzz({}, fuzzArguments, .{});
        return;
    }
    var empty = std.testing.Smith{ .in = "" };
    try fuzzArguments({}, &empty);
}

fn fuzzArguments(_: void, smith: *std.testing.Smith) !void {
    var input: [query_capacity + 1]u8 = undefined;
    const value = input[0..smith.slice(&input)];
    const values = [_][]const u8{ "", "app", "λ", value };
    var argv: [argument_capacity + 1][]const u8 = undefined;
    argv[0] = "apps";
    const count = smith.valueRangeAtMost(u8, 1, argv.len);
    for (argv[1..count]) |*argument| {
        argument.* = values[smith.valueRangeLessThan(u8, 0, values.len)];
    }

    var bytes: [query_capacity]u8 = @splat(0x7f);
    const before = bytes;
    const command = resolveApps(argv[0..count], &.{}, &bytes) catch {
        try std.testing.expectEqualSlices(u8, &before, &bytes);
        return;
    };
    try std.testing.expect(command == .apps);
    try std.testing.expect(command.apps == .list);
    try std.testing.expect(command.apps.list.len <= query_capacity);
    try std.testing.expect(std.unicode.utf8ValidateSlice(command.apps.list));
}

fn expectNotifications(argv: []const []const u8, expected: @FieldType(Cmd, "notifications")) !void {
    const command = (try resolveNotifications(argv)).?;
    try std.testing.expect(command == .notifications);
    try std.testing.expectEqual(expected, command.notifications);
}

fn expectOpen(command: Cmd, expected: u16) !void {
    try std.testing.expect(command == .apps);
    try std.testing.expect(command.apps == .open);
    try std.testing.expectEqual(expected, command.apps.open);
}

fn testApp(id: []const u8, name: []const u8) apps.App {
    return .{
        .storage = &.{},
        .id = id,
        .name = name,
        .generic_name = null,
        .keywords = null,
        .icon = null,
        .exec = "true",
        .try_exec = null,
        .only_show_in = null,
        .not_show_in = null,
        .path = null,
        .terminal = false,
        .issues = .empty,
    };
}

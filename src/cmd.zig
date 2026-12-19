//! Resolves bounded command arguments before invoking desktop capabilities.

const std = @import("std");
const builtin = @import("builtin");
const apps = @import("apps/catalog.zig");

/// Maximum public command arguments, excluding the executable name.
pub const argument_capacity = 64;
const query_capacity = apps.query_capacity;
const cli = @import("cli");

/// Private exact-argv launch helper spelling; excluded from the public grammar.
pub const launch_endpoint = "--launch-plan";

/// Whether a token at argv[0] is reserved for an out-of-grammar entrypoint.
pub fn privateEntrypoint(word: []const u8) bool {
    return std.mem.eql(u8, word, launch_endpoint) or
        std.mem.eql(u8, word, cli.introspection.endpoint) or
        std.mem.eql(u8, word, cli.shell.endpoint);
}

/// Product-owned shell selection.
pub const Shell = enum { bash, fish, zsh, nu, pwsh };

/// Product execution routes. Grammar admission never executes them.
pub const Action = enum {
    open_app,
    list_apps,
    notifications,
    history,
    wallpaper,
    rotate,
    tray,
    resident,
    status,
    picker,
    dismiss,
    clipboard_watch,
    clipboard_show,
    completion,
};

/// The single immutable Wayspot command catalogue.
pub const G = cli.Grammar(Action);

/// Public argv bounds preserve the existing 64-token admission limit.
pub const limits: cli.Limits = .{ .tokens = argument_capacity, .bytes = std.math.maxInt(usize) };

/// Product grammar; the default action opens the picker when no name is supplied.
pub const root: G.Command = .{
    .name = "wayspot",
    .description = "Fresh desktop application picker and desktop tools",
    .action = .open_app,
    .literal_arguments = true,
    .version_options = &.{},
    .arguments = &.{.{ .name = "APP", .description = "Exact application name or desktop id; omit for the picker", .min = 0, .max = argument_capacity }},
    .children = &.{
        .{ .name = "apps", .description = "List ranked matching applications, one name per line", .action = .list_apps, .literal_arguments = true, .arguments = &.{
            .{ .name = "TERM", .description = "Search terms joined with spaces", .min = 0, .max = argument_capacity - 1 },
        } },
        .{ .name = "notifications", .description = "Run the notification service", .action = .notifications, .delimiter = .forbidden, .help_standalone = true, .children = &.{
            .{ .name = "history", .description = "Print retained notification history", .action = .history, .delimiter = .forbidden },
        } },
        .{ .name = "wallpaper", .description = "Run the wallpaper service for a directory", .action = .wallpaper, .literal_arguments = true, .arguments = &.{
            .{ .name = "ROOT", .description = "Wallpaper directory" },
        }, .children = &.{.{ .name = "rotate", .description = "Request wallpaper rotation", .action = .rotate, .delimiter = .forbidden }} },
        .{ .name = "tray", .description = "Run the status notifier watcher", .action = .tray, .delimiter = .forbidden },
        .{ .name = "resident", .description = "Run the unified desktop resident", .action = .resident, .literal_arguments = true, .arguments = &.{
            .{ .name = "CONFIG", .description = "Override the default Wayspot config in the XDG config directory", .min = 0 },
        }, .children = &.{.{ .name = "status", .description = "Query the resident status", .action = .status, .delimiter = .forbidden }} },
        .{ .name = "picker", .description = "Summon the resident picker", .action = .picker, .delimiter = .forbidden, .help_standalone = true, .children = &.{
            .{ .name = "dismiss", .description = "Dismiss the resident picker", .action = .dismiss, .delimiter = .forbidden },
        } },
        .{ .name = "clipboard", .description = "Browse or capture private clipboard history", .require_child = true, .children = &.{
            .{ .name = "show", .description = "Open the resident clipboard history view", .action = .clipboard_show },
            .{ .name = "watch", .description = "Watch regular copies in a private directory", .action = .clipboard_watch, .literal_arguments = true, .arguments = &.{
                .{ .name = "PRIVATE_DIRECTORY", .description = "Existing owner-only history directory" },
                .{ .name = "LIMITS_JSON", .description = "Optional retention limits JSON object", .min = 0 },
            } },
        } },
        .{ .name = "completion", .description = "Generate a sourceable shell completion script", .action = .completion, .delimiter = .forbidden, .help_standalone = true, .arguments = &.{
            .{ .name = "SHELL", .description = "Shell adapter", .choices = cli.enumChoices(Shell) },
        } },
    },
    .examples = &.{ "wayspot", "wayspot apps terminal", "wayspot help wallpaper" },
};

/// Resolved application operation, borrowing query storage or a catalogue index.
pub const AppCommand = union(enum) { list: []const u8, open: u16 };

comptime {
    std.debug.assert(apps.app_capacity <= std.math.maxInt(u16) + 1);
    G.validate(&root);
}

/// Admit public command syntax without invoking any product capability.
pub fn admit(argv: []const []const u8, scratch: []cli.Binding) G.Result {
    return G.parse(&root, argv, scratch, limits);
}

/// Join literal query tokens in the existing bounded query format. Failure
/// leaves caller storage unchanged; success borrows that storage.
pub fn joinQuery(values: []const []const u8, query_bytes: *[query_capacity]u8) ![]const u8 {
    if (values.len > argument_capacity) return error.TooManyArguments;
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
    return query_bytes[0..length];
}

/// Joins valid arguments into the bounded caller buffer, then resolves list or exact launch.
/// Invalid UTF-8, argument count and query length leave the buffer unchanged.
/// A list borrows the buffer; an exact launch returns an index into applications.
pub fn resolveApps(
    values: []const []const u8,
    list: bool,
    applications: []const apps.App,
    query_bytes: *[query_capacity]u8,
) !AppCommand {
    if (values.len == 0 and !list) return error.ArgumentsInvalid;
    if (applications.len > apps.app_capacity) return error.TooManyApplications;
    const query = try joinQuery(values, query_bytes);
    if (list) return .{ .list = query };
    const index = try apps.exact(applications, query);
    if (index > std.math.maxInt(u16)) return error.ApplicationIndexTooLarge;
    return .{ .open = @intCast(index) };
}

test "grammar preserves capability routing and literal argument boundaries" {
    var scratch: [argument_capacity]cli.Binding = undefined;
    const Case = struct { argv: []const []const u8, action: Action };
    for ([_]Case{
        .{ .argv = &.{}, .action = .open_app },
        .{ .argv = &.{ "Alpha", "apps", "--help" }, .action = .open_app },
        .{ .argv = &.{ "apps", "--help", "--" }, .action = .list_apps },
        .{ .argv = &.{"notifications"}, .action = .notifications },
        .{ .argv = &.{ "notifications", "history" }, .action = .history },
        .{ .argv = &.{ "wallpaper", "rotate" }, .action = .rotate },
        .{ .argv = &.{ "wallpaper", "--" }, .action = .wallpaper },
        .{ .argv = &.{"tray"}, .action = .tray },
        .{ .argv = &.{"resident"}, .action = .resident },
        .{ .argv = &.{ "resident", "status" }, .action = .status },
        .{ .argv = &.{ "resident", "-config" }, .action = .resident },
        .{ .argv = &.{"picker"}, .action = .picker },
        .{ .argv = &.{ "picker", "dismiss" }, .action = .dismiss },
        .{ .argv = &.{ "clipboard", "watch", "/private", "{}" }, .action = .clipboard_watch },
        .{ .argv = &.{ "completion", "bash" }, .action = .completion },
        .{ .argv = &.{ "completion", "pwsh" }, .action = .completion },
    }) |case| try std.testing.expectEqual(case.action, admit(case.argv, &scratch).invoke.action);
    for ([_][]const []const u8{
        &.{"wallpaper"},          &.{ "resident", "one", "extra" },    &.{"clipboard"},            &.{"completion"},
        &.{ "tray", "extra" },    &.{ "resident", "status", "extra" }, &.{ "clipboard", "watch" }, &.{ "notifications", "unknown" },
        &.{ "completion", "sh" }, &.{ "picker", "unknown" },
    }) |argv| try std.testing.expect(admit(argv, &scratch) == .failure);
    try std.testing.expect(admit(&.{"--help"}, &scratch) == .help);
    try std.testing.expectEqualStrings("apps", admit(&.{ "help", "apps" }, &scratch).help.current().name);
}

test "apps list borrows one exact bounded query" {
    var bytes: [query_capacity]u8 = @splat(0xaa);
    const command = try resolveApps(&.{ "terminal", "editor" }, true, &.{}, &bytes);
    try std.testing.expectEqualStrings("terminal editor", command.list);

    const exact: [query_capacity]u8 = @splat('x');
    const boundary = try resolveApps(&.{&exact}, true, &.{}, &bytes);
    try std.testing.expectEqualStrings(&exact, boundary.list);

    const before = bytes;
    try std.testing.expectError(
        error.QueryTooLong,
        resolveApps(&.{ &exact, "" }, true, &.{}, &bytes),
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
    try expectOpen(try resolveApps(&.{"Alpha"}, false, &applications, &bytes), 0);
    try expectOpen(try resolveApps(&.{"ghostty.desktop"}, false, &applications, &bytes), 1);
    try std.testing.expectError(
        error.ApplicationAmbiguous,
        resolveApps(&.{"Ghostty"}, false, &applications, &bytes),
    );
    try std.testing.expectError(
        error.ApplicationNotFound,
        resolveApps(&.{"ghsotty"}, false, &applications, &bytes),
    );
}

test "invalid UTF-8 and argument overflow publish no command or query" {
    var bytes: [query_capacity]u8 = @splat(0x5a);
    const before = bytes;
    try std.testing.expectError(
        error.QueryInvalid,
        resolveApps(&.{"\xff"}, true, &.{}, &bytes),
    );
    try std.testing.expectEqualSlices(u8, &before, &bytes);

    const too_many: [argument_capacity + 1][]const u8 = @splat("x");
    try std.testing.expectError(
        error.TooManyArguments,
        resolveApps(&too_many, true, &.{}, &bytes),
    );

    try std.testing.expectEqualSlices(u8, &before, &bytes);
}

test "exact argument capacity is accepted and the next argument is rejected" {
    var exact: [argument_capacity][]const u8 = @splat("");
    exact[0] = "apps";
    var bytes: [query_capacity]u8 = undefined;
    const command = try resolveApps(exact[1..], true, &.{}, &bytes);
    try std.testing.expect(command == .list);
    try std.testing.expectEqual(argument_capacity - 2, command.list.len);

    const too_many: [argument_capacity + 1][]const u8 = @splat("");
    try std.testing.expectError(
        error.TooManyArguments,
        resolveApps(&too_many, true, &.{}, &bytes),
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
    const command = resolveApps(argv[1..count], true, &.{}, &bytes) catch {
        try std.testing.expectEqualSlices(u8, &before, &bytes);
        return;
    };
    try std.testing.expect(command == .list);
    try std.testing.expect(command.list.len <= query_capacity);
    try std.testing.expect(std.unicode.utf8ValidateSlice(command.list));
}

fn expectOpen(command: AppCommand, expected: u16) !void {
    try std.testing.expect(command == .open);
    try std.testing.expectEqual(expected, command.open);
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

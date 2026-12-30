//! Starts one Wayspot process.

const std = @import("std");
const builtin = @import("builtin");
const apps = @import("apps/catalog.zig");
const shared = @import("cli");
const tray_watcher = @import("tray/watcher.zig");
const desktop_files = @import("apps/desktop_files.zig");
const launch = @import("apps/launch.zig");
const notification = @import("notifications/history.zig");
const notification_audio = @import("notifications/sound.zig");
const wallpaper = @import("wallpaper/service.zig");
const resident = @import("resident.zig");

/// Maximum public command arguments, excluding the executable name.
const argument_capacity = 64;
const query_capacity = apps.query_capacity;

/// Private exact-argv launch helper spelling; excluded from the public grammar.
const launch_endpoint = "--launch-plan";

/// Whether a token at argv[0] is reserved for an out-of-grammar entrypoint.
fn privateEntrypoint(word: []const u8) bool {
    return std.mem.eql(u8, word, launch_endpoint) or
        std.mem.eql(u8, word, notification_audio.endpoint) or
        std.mem.eql(u8, word, shared.introspection.endpoint) or
        std.mem.eql(u8, word, shared.shell.endpoint);
}

/// Product-owned shell selection.
const Shell = enum { bash, fish, zsh, nu, pwsh };

/// Product execution routes. Grammar admission never executes them.
const Action = enum {
    open_app,
    list_apps,
    notifications,
    history,
    wallpaper,
    rotate,
    tray,
    resident,
    status,
    reload,
    popup_toggle,
    surface_toggle,
    clipboard_watch,
    screenshot,
    portal_wait_ready,
    record,
    lock,
    completion,
};

/// The single immutable Wayspot command catalogue.
const G = shared.Grammar(Action);

/// Public argv bounds preserve the existing 64-token admission limit.
const parse_limits: shared.Limits = .{ .tokens = argument_capacity, .bytes = std.math.maxInt(usize) };

/// Service commands plus exact application launch.
const command_tree: G.Command = .{
    .name = "wayspot",
    .description = "Desktop services and exact application launch",
    .action = .open_app,
    .literal_arguments = true,
    .version_options = &.{},
    .arguments = &.{.{ .name = "APP", .description = "Exact application name or desktop id", .min = 0, .max = argument_capacity }},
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
        .{ .name = "resident", .description = "Run the unified desktop resident", .action = .resident, .help_standalone = true, .arguments = &.{
            .{ .name = "CONFIG", .description = "Override the default Lua config in the XDG config directory", .min = 0 },
        }, .children = &.{
            .{ .name = "status", .description = "Query the resident status", .action = .status, .delimiter = .forbidden },
            .{ .name = "reload", .description = "Reload the running Lua shell profile", .action = .reload, .delimiter = .forbidden },
        } },
        .{ .name = "popup", .description = "Control the authored resident popup", .require_child = true, .children = &.{
            .{ .name = "toggle", .description = "Toggle the popup at its painted button", .action = .popup_toggle, .delimiter = .forbidden },
        } },
        .{ .name = "surface", .description = "Control independent surfaces in the resident", .require_child = true, .children = &.{
            .{ .name = "toggle", .description = "Toggle an authored surface by name", .action = .surface_toggle, .arguments = &.{
                .{ .name = "NAME", .description = "A name from the profile's surfaces table" },
            } },
        } },
        .{ .name = "portal", .description = "Desktop portal service readiness", .require_child = true, .children = &.{
            .{ .name = "wait-ready", .description = "Wait for both configured Snowman portal backends", .action = .portal_wait_ready, .delimiter = .forbidden },
        } },
        .{ .name = "screenshot", .description = "Choose a window or screen and print its screenshot URI", .action = .screenshot, .delimiter = .forbidden, .options = &.{
            .{ .name = "region", .description = "Choose a rectangle on one monitor instead of a window or screen" },
            .{ .name = "preview", .description = "Also open the completed screenshot in the configured Wayspot preview window" },
        } },
        .{ .name = "record", .description = "Choose a monitor and record video until Ctrl+C", .action = .record, .delimiter = .forbidden, .arguments = &.{
            .{ .name = "OUTPUT", .description = "Absolute path to a new .mp4 file" },
        }, .options = &.{
            .{ .name = "hide-cursor", .description = "Leave the pointer out of the recording" },
        } },
        .{ .name = "lock", .description = "Run the session lock provider on its dedicated connection", .action = .lock, .delimiter = .forbidden },
        .{ .name = "clipboard", .description = "Capture private clipboard history", .require_child = true, .children = &.{
            .{ .name = "watch", .description = "Watch regular copies in a private directory", .action = .clipboard_watch, .literal_arguments = true, .arguments = &.{
                .{ .name = "PRIVATE_DIRECTORY", .description = "Existing owner-only history directory" },
                .{ .name = "LIMITS_JSON", .description = "Optional retention limits JSON object", .min = 0 },
            } },
        } },
        .{ .name = "completion", .description = "Generate a sourceable shell completion script", .action = .completion, .delimiter = .forbidden, .help_standalone = true, .arguments = &.{
            .{ .name = "SHELL", .description = "Shell adapter", .choices = shared.enumChoices(Shell) },
        } },
    },
    .examples = &.{ "wayspot", "wayspot apps terminal", "wayspot help wallpaper" },
};

/// Resolved application operation, borrowing query storage or a catalogue index.
const AppCommand = union(enum) { list: []const u8, open: u16 };

comptime {
    std.debug.assert(apps.app_capacity <= std.math.maxInt(u16) + 1);
    G.validate(&command_tree);
}

/// Admit public command syntax without invoking any product capability.
fn admit(argv: []const []const u8, scratch: []shared.Binding) G.Result {
    return G.parse(&command_tree, argv, scratch, parse_limits);
}

/// Join literal query tokens in the existing bounded query format. Failure
/// leaves caller storage unchanged; success borrows that storage.
fn joinQuery(values: []const []const u8, query_bytes: *[query_capacity]u8) ![]const u8 {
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
fn resolveApps(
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

/// Dispatch one foreground desktop capability.
pub fn main(init: std.process.Init) !u8 {
    var argument_iterator = try std.process.Args.Iterator.initAllocator(
        init.minimal.args,
        init.gpa,
    );
    defer argument_iterator.deinit();
    if (!argument_iterator.skip()) return error.ArgumentsInvalid;
    // The private helper has its own argv limit, plus the dispatch word.
    const dispatch_capacity = @max(argument_capacity + 1, launch.argument_capacity + 1);
    var arguments: [dispatch_capacity][]const u8 = undefined;
    var argument_count: usize = 0;
    while (argument_iterator.next()) |argument| {
        if (argument_count == arguments.len) return error.TooManyArguments;
        arguments[argument_count] = argument;
        argument_count += 1;
    }

    const argv = arguments[0..argument_count];
    if (argument_count > 0 and std.mem.eql(u8, argv[0], launch_endpoint)) {
        try launch.runPlan(init, argv[1..]);
        return 0;
    }
    if (argv.len != 0 and std.mem.eql(u8, argv[0], notification_audio.endpoint)) {
        try notification_audio.runWorker(init.io, argv[1..]);
        return 0;
    }
    if (argv.len == 0) {
        try writeHelp(init, admit(&.{"--help"}, &.{}).help);
        return 0;
    }
    return dispatch(init, argv);
}

noinline fn dispatch(init: std.process.Init, argv: []const []const u8) !u8 {
    if (std.mem.eql(u8, argv[0], shared.introspection.endpoint)) {
        if (argv.len != 1) return 2;
        try writeSchema(init);
        return 0;
    }
    if (std.mem.eql(u8, argv[0], shared.shell.endpoint)) {
        if (argv.len < 2 or argv.len > argument_capacity + 1) return 2;
        writeCompletion(init, argv[1 .. argv.len - 1], argv[argv.len - 1]) catch return 2;
        return 0;
    }
    var scratch: [argument_capacity]shared.Binding = undefined;
    const parsed = admit(argv, &scratch);
    switch (parsed) {
        .failure => |failure| {
            try writeDiagnostic(init, failure);
            return 2;
        },
        .version => return 2,
        .help => |scope| {
            try writeHelp(init, scope);
            return 0;
        },
        .invoke => |call| return perform(init, call, argv),
    }
}

noinline fn runApplications(init: std.process.Init, values: []const []const u8, list: bool) !u8 {
    var found = try desktop_files.discover(init.gpa, init.io, init.environ_map);
    defer found.list.deinit();

    var query_bytes: [apps.query_capacity]u8 = undefined;
    const meaning = resolveApps(values, list, found.list.slice(), &query_bytes) catch |err| {
        return switch (err) {
            error.ArgumentsInvalid,
            error.QueryInvalid,
            error.QueryTooLong,
            error.ApplicationAmbiguous,
            error.ApplicationNotFound,
            => {
                const scope = admit(&.{"--help"}, &.{}).help;
                try writeHelp(init, scope);
                return 2;
            },
            else => |other| return other,
        };
    };
    switch (meaning) {
        .list => |query| {
            var stdout_buffer: [4096]u8 = undefined;
            var stdout_writer = std.Io.File.stdout().writer(init.io, &stdout_buffer);
            try writeApps(&stdout_writer.interface, found.list.slice(), query);
            try stdout_writer.interface.flush();
        },
        .open => |index| {
            const applications = found.list.slice();
            if (index >= applications.len) return error.ApplicationIndexInvalid;
            if (launch.inSnowman(init.environ_map)) {
                var process: launch.Snowman = .{ .allocator = init.gpa, .io = init.io, .environ_map = init.environ_map };
                try launch.spawn(&process, &applications[index], found.terminal, found.home);
            } else {
                var process: launch.Process = .{ .io = init.io, .environ_map = init.environ_map };
                try launch.spawn(&process, &applications[index], found.terminal, found.home);
            }
        },
    }
    return 0;
}

noinline fn perform(init: std.process.Init, call: G.Invocation, argv: []const []const u8) !u8 {
    switch (call.action) {
        .open_app => return runApplications(init, argv, false),
        .list_apps => return runApplications(init, argv[1..], true),
        .record => try @import("portal/screencast.zig").record(init, call.argument(0).?.text, if (call.option("hide-cursor") == null) .embedded else .hidden),
        .lock => return @import("locker").run(init, argv[1..]),
        .portal_wait_ready => {
            const result = @import("portal/readiness.zig").run(init) catch |err| {
                std.log.warn("Wayspot portal readiness refused: {t}", .{err});
                return 1;
            };
            std.log.info("Wayspot portal readiness: {t}", .{result});
        },
        .screenshot => try @import("portal/client.zig").screenshot(init, call.option("preview") != null, call.option("region") != null),
        .completion => try writeShell(init, call.argument(0).?.asEnum(Shell).?),
        .clipboard_watch => try runClipboard(init, call.argument(0).?.text, if (call.argument(1)) |value| value.text else "{}"),
        .resident => try resident.run(init, if (call.argument(0)) |arg| arg.text else null),
        .status => try resident.request(init, .status),
        .reload => try resident.request(init, .reload),
        .popup_toggle => try resident.request(init, .popup_toggle),
        .surface_toggle => try resident.request(init, .{ .surface_toggle = try @import("surface_name.zig").parse(call.argument(0).?.text) }),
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

/// Render contextual generated help to the selected stdout stream.
fn writeHelp(init: std.process.Init, scope: G.Scope) !void {
    var buffer: [4096]u8 = undefined;
    const file = std.Io.File.stdout();
    var stdout = file.writer(init.io, &buffer);
    try G.writeHelp(scope, &stdout.interface, try shared.fileStyle(file, init.io, init.environ_map));
    try stdout.interface.flush();
}

/// Public syntax errors belong on stderr, without echoing supplied values.
/// The caller retains the usage exit status; offline completion stays silent.
noinline fn writeDiagnostic(init: std.process.Init, failure: G.Failure) !void {
    var buffer: [1024]u8 = undefined;
    const file = std.Io.File.stderr();
    var stderr = file.writer(init.io, &buffer);
    try G.writeDiagnostic(failure, &stderr.interface, try shared.fileStyle(file, init.io, init.environ_map));
    try stderr.interface.flush();
}

/// Publish the immutable public grammar without desktop discovery or UI.
fn writeSchema(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try G.writeSchema(&command_tree, parse_limits, &stdout.interface);
    try stdout.interface.flush();
}

/// Generate one shell registration without modifying the shell.
fn writeShell(init: std.process.Init, shell: Shell) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const writer = &stdout.interface;
    switch (shell) {
        .bash => try shared.shell.writeBash(command_tree.name, writer),
        .fish => try shared.shell.writeFish(command_tree.name, writer),
        .zsh => try shared.shell.writeZsh(command_tree.name, writer),
        .nu => try shared.shell.writeNu(command_tree.name, writer),
        .pwsh => try shared.shell.writePwsh(command_tree.name, writer),
    }
    try writer.flush();
}

/// Writes matched application names in rank order, one per line, to the borrowed writer.
/// Applications and query must satisfy the catalog bounds; the caller owns flushing.
fn writeApps(
    output: *std.Io.Writer,
    applications: []const apps.App,
    query: []const u8,
) std.Io.Writer.Error!void {
    const found = apps.Matches.init(applications, query);
    for (found.slice()) |index| {
        const name = applications[index].name;
        std.debug.assert(name.len <= apps.name_capacity);
        try output.writeAll(name);
        try output.writeAll("\n");
    }
}

/// Complete one admitted grammar position, staging all records before output.
/// Keep provider buffers off the picker and long-lived service entry stacks.
/// Static requests never discover applications or touch the desktop.
noinline fn writeCompletion(init: std.process.Init, argv: []const []const u8, prefix: []const u8) !void {
    if (argv.len != 0 and privateEntrypoint(argv[0])) return error.InvalidCompletionRequest;
    var scratch: [argument_capacity]shared.Binding = undefined;
    var candidates: [shared.shell.max_records]shared.Candidate = undefined;
    const result = G.complete(&command_tree, argv, prefix, &scratch, &candidates, parse_limits);
    const suggestions = switch (result) {
        .failure => return error.InvalidCompletionRequest,
        .suggestions => |value| value,
    };
    var bytes: [shared.shell.max_bytes]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    var records: shared.shell.Records = .{ .writer = &writer };
    for (suggestions.candidates) |candidate| try records.writeStatic(candidate);
    if (suggestions.value) |request| {
        const action = suggestions.scope.current().action orelse return error.InvalidCompletionRequest;
        switch (action) {
            .open_app, .list_apps => {
                // The existing catalogue remains the sole application authority.
                if (desktop_files.discover(init.gpa, init.io, init.environ_map)) |discovery| {
                    var found = discovery;
                    defer found.list.deinit();
                    const terms = argv[suggestions.scope.len - 1 ..];
                    try writeAppCandidates(&records, found.list.slice(), suggestions.scope, request, terms, action == .open_app);
                } else |err| {
                    // A mixed static/dynamic request can still publish its
                    // complete grammar candidates without a desktop catalogue.
                    if (action != .open_app or suggestions.candidates.len == 0) return err;
                }
            },
            .wallpaper, .resident, .clipboard_watch => {
                if (request.source != .argument) return error.InvalidCompletionRequest;
                if (action == .clipboard_watch) {
                    if (std.mem.eql(u8, request.source.argument.name, "PRIVATE_DIRECTORY")) {
                        if (request.prefix.len == 0) {
                            try records.write("/", "Absolute private directory");
                        } else if (std.fs.path.isAbsolute(request.prefix)) {
                            try writePathCandidates(init, &records, suggestions.scope, request, .{ .directories_only = true });
                        }
                    }
                } else {
                    try writePathCandidates(init, &records, suggestions.scope, request, .{
                        .directories_only = action == .wallpaper,
                        .follow_symlinks = true,
                    });
                }
            },
            else => {},
        }
    }
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &stdout_buffer);
    try stdout.interface.writeAll(writer.buffered());
    try stdout.interface.flush();
}

fn writePathCandidates(init: std.process.Init, records: *shared.shell.Records, scope: G.Scope, request: G.ValueRequest, options: shared.paths.Options) !void {
    var matches: [shared.shell.max_records]shared.paths.Match = undefined;
    var storage: [shared.shell.max_bytes]u8 = undefined;
    const found = try shared.paths.collect(init.io, .cwd(), request.prefix, &matches, &storage, options);
    for (found) |entry| {
        if (!request.accepts(scope, entry.value)) continue;
        try records.write(entry.value, if (entry.directory) "Directory" else "Configuration file");
    }
}

/// Match the original joined query, but only replace the current token.
/// A candidate must preserve previously completed terms and, for direct
/// launch, select exactly one application. No fuzzy suggestion can launch
/// a different application. Duplicate replacement tokens are omitted.
fn writeAppCandidates(
    records: *shared.shell.Records,
    applications: []const apps.App,
    scope: G.Scope,
    request: G.ValueRequest,
    terms: []const []const u8,
    exact_launch: bool,
) !void {
    var previous_bytes: [apps.query_capacity]u8 = undefined;
    const previous = try joinQuery(terms, &previous_bytes);
    var query_values: [argument_capacity][]const u8 = undefined;
    if (terms.len == query_values.len) return error.QueryTooLong;
    @memcpy(query_values[0..terms.len], terms);
    query_values[terms.len] = request.prefix;
    var query_bytes: [apps.query_capacity]u8 = undefined;
    const query = try joinQuery(query_values[0 .. terms.len + 1], &query_bytes);
    const ranked = apps.Matches.init(applications, query);
    var emitted: [shared.shell.max_records][]const u8 = undefined;
    var count: usize = 0;
    for ([_]bool{ false, true }) |fuzzy| {
        if (fuzzy and (exact_launch or count != 0 or records.count != 0)) break;
        for (ranked.slice()) |index| {
            const app = applications[index];
            for ([_][]const u8{ app.name, app.id }) |identity| {
                if (identity.len > apps.query_capacity or !shared.shell.validField(identity)) continue;
                const value = if (terms.len == 0) identity else blk: {
                    if (!std.mem.startsWith(u8, identity, previous) or identity.len <= previous.len or identity[previous.len] != ' ') continue;
                    break :blk identity[previous.len + 1 ..];
                };
                if (value.len == 0 or !request.accepts(scope, value)) continue;
                if (!fuzzy and (value.len < request.prefix.len or
                    !std.ascii.eqlIgnoreCase(value[0..request.prefix.len], request.prefix))) continue;
                if (exact_launch) {
                    if (terms.len == 0 and privateEntrypoint(value)) continue;
                    const admitted = apps.exact(applications, identity) catch continue;
                    if (admitted != index) continue;
                }
                var duplicate = false;
                for (emitted[0..count]) |old| {
                    if (std.mem.eql(u8, old, value)) {
                        duplicate = true;
                        break;
                    }
                }
                if (duplicate) break;
                if (!shared.shell.validField(app.name)) continue;
                // Publish a deterministic highest-ranked subset within the wire
                // budget. ResponseLimit is checked before any record bytes.
                records.write(value, app.name) catch |err| switch (err) {
                    error.ResponseLimit => return,
                    else => return err,
                };
                emitted[count] = value;
                count += 1;
                break;
            }
        }
    }
}

test "apps output is bounded and byte exact" {
    const applications = [_]apps.App{
        testApp("alpha.desktop", "Alpha"),
        testApp("beta.desktop", "Beta"),
    };
    var buffer: [32]u8 = undefined;
    var output = std.Io.Writer.fixed(&buffer);
    try writeApps(&output, &applications, "");
    try std.testing.expectEqualStrings("Alpha\nBeta\n", output.buffered());

    output = .fixed(&buffer);
    try writeApps(&output, &applications, "bet");
    try std.testing.expectEqualStrings("Beta\n", output.buffered());

    output = .fixed(&buffer);
    try writeApps(&output, &applications, "unmatched");
    try std.testing.expectEqualStrings("", output.buffered());
}

test "typo output remains a suggestion" {
    const ghostty = testApp("ghostty.desktop", "Ghostty");
    var buffer: [16]u8 = undefined;
    var listed = std.Io.Writer.fixed(&buffer);
    try writeApps(&listed, &.{ghostty}, "ghsotty");
    try std.testing.expectEqualStrings("Ghostty\n", listed.buffered());
}

test "application completion replaces only the active word and avoids ambiguous launches" {
    const applications = [_]apps.App{
        testApp("alpha.desktop", "Alpha Editor"),
        testApp("dup-a.desktop", "Duplicate"),
        testApp("dup-b.desktop", "Duplicate"),
        testApp("apps.desktop", "apps"),
    };
    var bindings: [argument_capacity]shared.Binding = undefined;
    var candidates: [16]shared.Candidate = undefined;
    var bytes: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    var records: shared.shell.Records = .{ .writer = &writer };
    const completion = G.complete(&command_tree, &.{ "apps", "Alpha" }, "Ed", &bindings, &candidates, parse_limits).suggestions;
    try writeAppCandidates(&records, &applications, completion.scope, completion.value.?, &.{"Alpha"}, false);
    try std.testing.expectEqualStrings("Editor\tAlpha Editor\n", writer.buffered());
    writer = .fixed(&bytes);
    records = .{ .writer = &writer };
    const root = G.complete(&command_tree, &.{}, "Dup", &bindings, &candidates, parse_limits).suggestions;
    try writeAppCandidates(&records, &applications, root.scope, root.value.?, &.{}, true);
    try std.testing.expectEqualStrings("dup-a.desktop\tDuplicate\ndup-b.desktop\tDuplicate\n", writer.buffered());
    writer = .fixed(&bytes);
    records = .{ .writer = &writer };
    const id = G.complete(&command_tree, &.{}, "dup-a", &bindings, &candidates, parse_limits).suggestions;
    try writeAppCandidates(&records, &applications, id.scope, id.value.?, &.{}, true);
    try std.testing.expectEqualStrings("dup-a.desktop\tDuplicate\n", writer.buffered());
}

test "grammar preserves capability routing and literal argument boundaries" {
    var scratch: [argument_capacity]shared.Binding = undefined;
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
        .{ .argv = &.{"lock"}, .action = .lock },
        .{ .argv = &.{"resident"}, .action = .resident },
        .{ .argv = &.{ "resident", "status" }, .action = .status },
        .{ .argv = &.{ "resident", "reload" }, .action = .reload },
        .{ .argv = &.{ "popup", "toggle" }, .action = .popup_toggle },
        .{ .argv = &.{ "surface", "toggle", "apps" }, .action = .surface_toggle },
        .{ .argv = &.{ "resident", "--", "-config" }, .action = .resident },
        .{ .argv = &.{ "resident", "--", "--help" }, .action = .resident },
        .{ .argv = &.{ "clipboard", "watch", "/private", "{}" }, .action = .clipboard_watch },
        .{ .argv = &.{ "completion", "bash" }, .action = .completion },
        .{ .argv = &.{ "completion", "pwsh" }, .action = .completion },
    }) |case| try std.testing.expectEqual(case.action, admit(case.argv, &scratch).invoke.action);
    for ([_][]const []const u8{
        &.{"wallpaper"},          &.{ "resident", "one", "extra" },          &.{"clipboard"},               &.{"completion"},
        &.{ "tray", "extra" },    &.{ "resident", "status", "extra" },       &.{ "clipboard", "watch" },    &.{ "notifications", "unknown" },
        &.{ "completion", "sh" }, &.{ "resident", "profile.lua", "--help" }, &.{ "resident", "--unknown" },
    }) |argv| try std.testing.expect(admit(argv, &scratch) == .failure);
    try std.testing.expect(admit(&.{ "lock", "--simulate-unlock" }, &scratch) == .failure);
    try std.testing.expect(admit(&.{ "lock", "--fixture-kind" }, &scratch) == .failure);
    try std.testing.expect(admit(&.{"--help"}, &scratch) == .help);
    try std.testing.expectEqualStrings("resident", admit(&.{ "resident", "--help" }, &scratch).help.current().name);
    try std.testing.expectEqualStrings("resident", admit(&.{ "resident", "-h" }, &scratch).help.current().name);
    try std.testing.expectEqualStrings("reload", admit(&.{ "resident", "reload", "--help" }, &scratch).help.current().name);
    const literal = admit(&.{ "resident", "--", "--help" }, &scratch).invoke;
    try std.testing.expectEqualStrings("--help", literal.argument(0).?.text);
    try std.testing.expectEqualStrings("apps", admit(&.{ "help", "apps" }, &scratch).help.current().name);
}

test "recording hides the cursor only when explicitly requested" {
    var scratch: [argument_capacity]shared.Binding = undefined;
    const ordinary = admit(&.{ "record", "/video.mp4" }, &scratch).invoke;
    try std.testing.expectEqual(Action.record, ordinary.action);
    try std.testing.expect(ordinary.option("hide-cursor") == null);
    const hidden = admit(&.{ "record", "--hide-cursor", "/video.mp4" }, &scratch).invoke;
    try std.testing.expectEqual(Action.record, hidden.action);
    try std.testing.expect(hidden.option("hide-cursor") != null);
    try std.testing.expectEqualStrings("/video.mp4", hidden.argument(0).?.text);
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

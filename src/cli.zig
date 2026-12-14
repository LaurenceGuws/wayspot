//! Owns bounded CLI presentation.

const std = @import("std");
const apps = @import("apps/catalog.zig");
const cmd = @import("cmd.zig");

const shared = @import("cli");
const desktop_files = @import("apps/desktop_files.zig");

/// Shared caller-owned parser scratch entry.
pub const Binding = shared.Binding;
/// Explicit offline grammar endpoint, never an application identity.
pub const describe_endpoint = shared.introspection.endpoint;
/// Explicit offline completion endpoint, never an application identity.
pub const complete_endpoint = shared.shell.endpoint;

/// Render contextual generated help to the selected stdout stream.
pub fn writeHelp(init: std.process.Init, scope: cmd.G.Scope) !void {
    var buffer: [4096]u8 = undefined;
    const file = std.Io.File.stdout();
    var stdout = file.writer(init.io, &buffer);
    try cmd.G.writeHelp(scope, &stdout.interface, try shared.fileStyle(file, init.io, init.environ_map));
    try stdout.interface.flush();
}

/// Public syntax errors belong on stderr, without echoing supplied values.
/// The caller retains the usage exit status; offline completion stays silent.
pub noinline fn writeDiagnostic(init: std.process.Init, failure: cmd.G.Failure) !void {
    var buffer: [1024]u8 = undefined;
    const file = std.Io.File.stderr();
    var stderr = file.writer(init.io, &buffer);
    try cmd.G.writeDiagnostic(failure, &stderr.interface, try shared.fileStyle(file, init.io, init.environ_map));
    try stderr.interface.flush();
}

/// Publish the immutable public grammar without desktop discovery or UI.
pub fn writeSchema(init: std.process.Init) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    try cmd.G.writeSchema(&cmd.root, cmd.limits, &stdout.interface);
    try stdout.interface.flush();
}

/// Generate one native shell registration without modifying the shell.
pub fn writeShell(init: std.process.Init, shell: cmd.Shell) !void {
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(init.io, &buffer);
    const writer = &stdout.interface;
    switch (shell) {
        .bash => try shared.shell.writeBash(cmd.root.name, writer),
        .fish => try shared.shell.writeFish(cmd.root.name, writer),
        .zsh => try shared.shell.writeZsh(cmd.root.name, writer),
        .nu => try shared.shell.writeNu(cmd.root.name, writer),
        .pwsh => try shared.shell.writePwsh(cmd.root.name, writer),
    }
    try writer.flush();
}

/// Writes matched application names in rank order, one per line, to the borrowed writer.
/// Applications and query must satisfy the catalog bounds; the caller owns flushing.
pub fn writeApps(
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
pub noinline fn writeCompletion(init: std.process.Init, argv: []const []const u8, prefix: []const u8) !void {
    if (argv.len != 0 and cmd.privateEntrypoint(argv[0])) return error.InvalidCompletionRequest;
    var scratch: [cmd.argument_capacity]shared.Binding = undefined;
    var candidates: [shared.shell.max_records]shared.Candidate = undefined;
    const result = cmd.G.complete(&cmd.root, argv, prefix, &scratch, &candidates, cmd.limits);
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

fn writePathCandidates(init: std.process.Init, records: *shared.shell.Records, scope: cmd.G.Scope, request: cmd.G.ValueRequest, options: shared.paths.Options) !void {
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
    scope: cmd.G.Scope,
    request: cmd.G.ValueRequest,
    terms: []const []const u8,
    exact_launch: bool,
) !void {
    var previous_bytes: [apps.query_capacity]u8 = undefined;
    const previous = try cmd.joinQuery(terms, &previous_bytes);
    var query_values: [cmd.argument_capacity][]const u8 = undefined;
    if (terms.len == query_values.len) return error.QueryTooLong;
    @memcpy(query_values[0..terms.len], terms);
    query_values[terms.len] = request.prefix;
    var query_bytes: [apps.query_capacity]u8 = undefined;
    const query = try cmd.joinQuery(query_values[0 .. terms.len + 1], &query_bytes);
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
                    if (terms.len == 0 and cmd.privateEntrypoint(value)) continue;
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
    var bindings: [cmd.argument_capacity]shared.Binding = undefined;
    var candidates: [16]shared.Candidate = undefined;
    var bytes: [2048]u8 = undefined;
    var writer = std.Io.Writer.fixed(&bytes);
    var records: shared.shell.Records = .{ .writer = &writer };
    const completion = cmd.G.complete(&cmd.root, &.{ "apps", "Alpha" }, "Ed", &bindings, &candidates, cmd.limits).suggestions;
    try writeAppCandidates(&records, &applications, completion.scope, completion.value.?, &.{"Alpha"}, false);
    try std.testing.expectEqualStrings("Editor\tAlpha Editor\n", writer.buffered());
    writer = .fixed(&bytes);
    records = .{ .writer = &writer };
    const root = cmd.G.complete(&cmd.root, &.{}, "Dup", &bindings, &candidates, cmd.limits).suggestions;
    try writeAppCandidates(&records, &applications, root.scope, root.value.?, &.{}, true);
    try std.testing.expectEqualStrings("dup-a.desktop\tDuplicate\ndup-b.desktop\tDuplicate\n", writer.buffered());
    writer = .fixed(&bytes);
    records = .{ .writer = &writer };
    const id = cmd.G.complete(&cmd.root, &.{}, "dup-a", &bindings, &candidates, cmd.limits).suggestions;
    try writeAppCandidates(&records, &applications, id.scope, id.value.?, &.{}, true);
    try std.testing.expectEqualStrings("dup-a.desktop\tDuplicate\n", writer.buffered());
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

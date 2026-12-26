//! Turns one desktop application into bounded argv and starts it independently.

const std = @import("std");
const builtin = @import("builtin");
const apps = @import("catalog.zig");

/// Maximum application argv count, including its executable and any terminal prefix.
pub const argument_capacity = 64;
const storage_capacity = 8192;

/// Plan owns argv bytes and borrows cwd; moving it after init invalidates argv slices.
const Plan = struct {
    storage: [storage_capacity]u8 = undefined,
    used: usize = 0,
    argv: [argument_capacity][]const u8 = undefined,
    count: usize = 0,
    cwd: ?[]const u8 = null,

    fn init(
        plan: *Plan,
        app: *const apps.App,
        terminal: ?[]const u8,
        home: []const u8,
    ) !void {
        plan.* = .{};
        errdefer plan.* = .{};
        if (!std.fs.path.isAbsolute(home)) return error.HomeInvalid;
        if (home.len > apps.path_capacity) return error.HomeTooLong;
        const cwd = app.path orelse home;
        try validateCwd(cwd);
        if (app.terminal) {
            const name = terminal orelse return error.TerminalUnavailable;
            if (!std.mem.eql(u8, name, "kitty")) return error.TerminalUnsupported;
            try plan.add(name);
            try plan.add("--");
        }
        const app_start = plan.count;
        try plan.parseExec(app);
        if (plan.count == app_start) return error.ExecutableMissing;
        if (plan.argv[app_start].len == 0) return error.ExecutableMissing;
        if (std.mem.indexOfScalar(u8, plan.argv[app_start], '=') != null) {
            return error.ExecutableInvalid;
        }
        plan.cwd = cwd;
    }

    fn arguments(plan: *const Plan) []const []const u8 {
        return plan.argv[0..plan.count];
    }

    fn parseExec(plan: *Plan, app: *const apps.App) !void {
        var index: usize = 0;
        var file_code_seen = false;
        while (index < app.exec.len) {
            while (index < app.exec.len and app.exec[index] == ' ') index += 1;
            if (index == app.exec.len) break;
            if (app.exec[index] == '\t') return error.UnquotedReservedCharacter;

            const start = plan.used;
            const quoted = app.exec[index] == '"';
            if (quoted) index += 1;
            var closed = !quoted;
            while (index < app.exec.len) {
                const current = app.exec[index];
                if (quoted and current == '"') {
                    index += 1;
                    closed = true;
                    break;
                }
                if (!quoted and current == ' ') break;
                if (quoted) {
                    if (std.ascii.isControl(current)) return error.ControlCharacter;
                    if (current == '%') return error.QuotedFieldCode;
                    if (current == '\\') {
                        index += 1;
                        if (index == app.exec.len) return error.InvalidQuoteEscape;
                        const escaped = app.exec[index];
                        switch (escaped) {
                            '"', '`', '$', '\\' => {},
                            else => return error.InvalidQuoteEscape,
                        }
                        try plan.byte(escaped);
                    } else {
                        try plan.byte(current);
                    }
                    index += 1;
                    continue;
                }
                if (reserved(current)) return error.UnquotedReservedCharacter;
                if (current != '%') {
                    try plan.byte(current);
                    index += 1;
                    continue;
                }
                index += 1;
                if (index == app.exec.len) return error.InvalidFieldCode;
                const code = app.exec[index];
                index += 1;
                switch (code) {
                    '%' => try plan.byte('%'),
                    'c' => try plan.bytes(app.name),
                    'f', 'u' => {
                        if (file_code_seen) return error.RepeatedFileCode;
                        file_code_seen = true;
                    },
                    'F', 'U' => {
                        if (file_code_seen) return error.RepeatedFileCode;
                        if (plan.used != start) return error.FieldCodeNotWholeArgument;
                        if (index < app.exec.len and app.exec[index] != ' ') {
                            return error.FieldCodeNotWholeArgument;
                        }
                        file_code_seen = true;
                    },
                    'd', 'D', 'n', 'N', 'v', 'm' => {},
                    'i', 'k' => return error.UnsupportedFieldCode,
                    else => return error.InvalidFieldCode,
                }
            }
            if (!closed) return error.UnclosedQuote;
            if (quoted and index < app.exec.len and app.exec[index] != ' ') {
                return error.QuotedArgumentNotWhole;
            }
            if (plan.used > start or quoted) try plan.finish(start);
        }
    }

    fn add(plan: *Plan, value: []const u8) !void {
        const start = plan.used;
        try plan.bytes(value);
        try plan.finish(start);
    }

    fn byte(plan: *Plan, value: u8) !void {
        if (plan.used == storage_capacity) return error.ArgumentBytesTooLong;
        plan.storage[plan.used] = value;
        plan.used += 1;
    }

    fn bytes(plan: *Plan, value: []const u8) !void {
        if (value.len > storage_capacity - plan.used) return error.ArgumentBytesTooLong;
        if (std.mem.indexOfScalar(u8, value, 0) != null) return error.ArgumentContainsNul;
        @memcpy(plan.storage[plan.used..][0..value.len], value);
        plan.used += value.len;
    }

    fn finish(plan: *Plan, start: usize) !void {
        if (plan.count == argument_capacity) return error.TooManyArguments;
        plan.argv[plan.count] = plan.storage[start..plan.used];
        plan.count += 1;
    }
};

fn reserved(byte: u8) bool {
    if (std.ascii.isControl(byte)) return true;
    return switch (byte) {
        '"',
        '\'',
        '\\',
        '>',
        '<',
        '~',
        '|',
        '&',
        ';',
        '$',
        '*',
        '?',
        '#',
        '(',
        ')',
        '`',
        => true,
        else => false,
    };
}

fn validateCwd(cwd: ?[]const u8) !void {
    if (cwd) |path| {
        if (std.mem.indexOfScalar(u8, path, 0) != null) return error.WorkingDirectoryInvalid;
    }
}

fn validateArguments(argv: []const []const u8) !void {
    if (argv.len == 0 or argv.len > argument_capacity) return error.LaunchArgumentsInvalid;
    if (argv[0].len == 0) return error.ExecutableMissing;
    for (argv) |argument| {
        if (std.mem.indexOfScalar(u8, argument, 0) != null) return error.ArgumentContainsNul;
    }
}

/// The compositor's authored current-desktop fact selects its process owner.
pub fn inSnowman(env: *const std.process.Environ.Map) bool {
    return std.mem.eql(u8, env.get("XDG_CURRENT_DESKTOP") orelse "", "Snowman");
}

/// Submit the exact catalogue plan to this session's existing child owner.
/// No inherited environment is forwarded and an uncertain reply is never retried.
pub const Snowman = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    environ_map: *const std.process.Environ.Map,
    display_fd: ?i32 = null,

    /// A mounted resident witnesses its existing Wayland connection; one-shot
    /// callers witness the same display socket without creating protocol objects.
    pub fn spawn(self: *Snowman, argv: []const []const u8, cwd: ?[]const u8) !void {
        try validateArguments(argv);
        try validateCwd(cwd);
        const client = @import("snowman_client");
        const children = client.children;
        const runtime = self.environ_map.get("XDG_RUNTIME_DIR") orelse return error.SnowmanLaunchUnavailable;
        const display = self.environ_map.get("WAYLAND_DISPLAY") orelse return error.SnowmanLaunchUnavailable;
        const path = try children.sessionPath(self.allocator, runtime, display);
        defer self.allocator.free(path);
        const peer = if (self.display_fd) |fd| try client.peerIdentity(fd) else try children.sessionPeer(self.allocator, runtime, display);
        // Missing Path inherited this caller's cwd; relative Path was relative
        // to it. Never accidentally borrow the compositor's working directory.
        const resolved = blk: {
            if (cwd) |path_value| {
                if (std.fs.path.isAbsolute(path_value)) break :blk null;
            }
            const current = try std.Io.Dir.cwd().realPathFileAlloc(self.io, ".", self.allocator);
            if (cwd) |relative| {
                defer self.allocator.free(current);
                break :blk try std.fs.path.join(self.allocator, &.{ current, relative });
            }
            break :blk current;
        };
        defer if (resolved) |absolute| self.allocator.free(absolute);
        const absolute_cwd: []const u8 = resolved orelse cwd.?;
        const receipt = try children.run(self.allocator, path, .{
            .action = .launch,
            .launch = .{ .argv = argv, .cwd = absolute_cwd },
        }, peer, client.timeout_ms);
        defer self.allocator.free(receipt.frame);
        if (!receipt.success or receipt.pid == null) return error.SnowmanLaunchRefused;
    }
};

/// One-shot process adapter; callers exit after launching the application.
pub const Process = struct {
    io: std.Io,
    environ_map: *const std.process.Environ.Map,

    /// Starts one new process group with standard streams redirected to /dev/null.
    ///
    /// Wayspot exits immediately after success; the system process owner then
    /// adopts and reaps the application.
    pub fn spawn(self: *Process, argv: []const []const u8, cwd: ?[]const u8) !void {
        try validateArguments(argv);
        try validateCwd(cwd);
        // zig-audit: acknowledge discard
        // reason: One-shot Linux caller exits; no parent pipe handles or application wait.
        _ = try std.process.spawn(self.io, .{
            .argv = argv,
            .environ_map = self.environ_map,
            .cwd = if (cwd) |path| .{ .path = path } else .inherit,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
            .pgid = 0,
        });
    }
};

/// A resident cannot abandon direct children as the one-shot picker can.
/// Run the exact already-validated argv through a short-lived launch helper;
/// wait only for that helper, never for the desktop application. No shell.
pub const Detached = struct {
    io: std.Io,
    environ_map: *const std.process.Environ.Map,

    /// Starts and waits for the launch helper, never the application itself.
    /// argv and cwd are borrowed until the spawn and helper receipt complete.
    pub fn spawn(self: *Detached, argv: []const []const u8, cwd: ?[]const u8) !void {
        try validateArguments(argv);
        try validateCwd(cwd);
        var args: [argument_capacity + 2][]const u8 = undefined;
        args[0] = "/proc/self/exe";
        args[1] = "--launch-plan";
        @memcpy(args[2..][0..argv.len], argv);
        var child = try std.process.spawn(self.io, .{
            .argv = args[0 .. argv.len + 2],
            .environ_map = self.environ_map,
            .cwd = if (cwd) |path| .{ .path = path } else .inherit,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .inherit,
        });
        if (!(try child.wait(self.io)).success()) return error.DetachedLaunchFailed;
    }
};

/// Executes the private helper's already tokenized application arguments, then exits.
pub fn runPlan(init: std.process.Init, argv: []const []const u8) !void {
    try validateArguments(argv);
    // The resident uses signalfd; do not export its blocked termination signals
    // to unrelated desktop applications.
    var mask = std.posix.sigemptyset();
    std.posix.sigaddset(&mask, .INT);
    std.posix.sigaddset(&mask, .TERM);
    std.posix.sigprocmask(std.posix.SIG.UNBLOCK, &mask, null);
    var self: Process = .{ .io = init.io, .environ_map = init.environ_map };
    try self.spawn(argv, null);
}

/// Starts one complete plan without keeping Wayspot attached to the application.
pub fn spawn(
    // zig-audit: acknowledge anytype
    // reason: The owning launch adapters and transcript share this synchronous borrowed plan.
    operations: anytype,
    app: *const apps.App,
    terminal: ?[]const u8,
    home: []const u8,
) !void {
    var plan: Plan = .{};
    try plan.init(app, terminal, home);
    try operations.spawn(plan.arguments(), plan.cwd);
}

/// Removes every app whose complete launch plan is invalid.
pub fn apply(list: *apps.List, terminal: ?[]const u8, home: []const u8) !void {
    if (!std.fs.path.isAbsolute(home)) return error.HomeInvalid;
    if (home.len > apps.path_capacity) return error.HomeTooLong;
    var invalid: [apps.app_capacity]bool = @splat(false);
    for (list.slice(), 0..) |*app, index| {
        var plan: Plan = .{};
        plan.init(app, terminal, home) catch {
            invalid[index] = true;
        };
    }
    var index = list.count;
    while (index > 0) {
        index -= 1;
        if (invalid[index]) list.rejectExec(index);
    }
}

const Transcript = struct {
    argv: []const []const u8,
    cwd: ?[]const u8,
    called: bool = false,

    fn spawn(transcript: *Transcript, argv: []const []const u8, cwd: ?[]const u8) !void {
        if (transcript.called or argv.len != transcript.argv.len) return error.TranscriptMismatch;
        for (argv, transcript.argv) |actual, expected| {
            if (!std.mem.eql(u8, actual, expected)) return error.TranscriptMismatch;
        }
        if (!optionalEqual(cwd, transcript.cwd)) return error.TranscriptMismatch;
        transcript.called = true;
        return error.SpawnStopped;
    }
};

fn optionalEqual(left: ?[]const u8, right: ?[]const u8) bool {
    if (left == null or right == null) return left == null and right == null;
    return std.mem.eql(u8, left.?, right.?);
}

test "plain and terminal plans preserve exact argv and working directory" {
    const plain = testApp("Editor", "\"editor path\" --name=%c %U %%", "/work", false);
    var plain_transcript = Transcript{
        .argv = &.{ "editor path", "--name=Editor", "%" },
        .cwd = "/work",
    };
    try std.testing.expectError(
        error.SpawnStopped,
        spawn(&plain_transcript, &plain, null, "/home/user"),
    );
    try std.testing.expect(plain_transcript.called);

    const terminal = testApp("Monitor", "btop", null, true);
    var terminal_transcript = Transcript{
        .argv = &.{ "kitty", "--", "btop" },
        .cwd = "/home/user",
    };
    try std.testing.expectError(
        error.SpawnStopped,
        spawn(&terminal_transcript, &terminal, "kitty", "/home/user"),
    );
    try std.testing.expect(terminal_transcript.called);
}

test "detached start presents the same bounded plan without replacing the CLI" {
    const app = testApp("Browser", "browser --new-window", null, false);
    var transcript = Transcript{
        .argv = &.{ "browser", "--new-window" },
        .cwd = "/home/user",
    };
    try std.testing.expectError(error.SpawnStopped, spawn(&transcript, &app, null, "/home/user"));
    try std.testing.expect(transcript.called);

    var environ_map = std.process.Environ.Map.init(std.testing.allocator);
    defer environ_map.deinit();
    var self = Process{ .io = std.Io.failing, .environ_map = &environ_map };
    try std.testing.expectError(
        error.OperationUnsupported,
        spawn(&self, &app, null, "/home/user"),
    );
}

test "malformed input publishes no process operation" {
    const cases = .{
        .{ "\"open", error.UnclosedQuote },
        .{ "open\"bad", error.UnquotedReservedCharacter },
        .{ "\"open\"tail", error.QuotedArgumentNotWhole },
        .{ "\"open%f\"", error.QuotedFieldCode },
        .{ "\"open\\q\"", error.InvalidQuoteEscape },
        .{ "open %f %U", error.RepeatedFileCode },
        .{ "open before%F", error.FieldCodeNotWholeArgument },
        .{ "open %Uafter", error.FieldCodeNotWholeArgument },
        .{ "open %i", error.UnsupportedFieldCode },
        .{ "open %z", error.InvalidFieldCode },
        .{ "open \"bad\tvalue\"", error.ControlCharacter },
        .{ "NAME=value", error.ExecutableInvalid },
        .{ "\"\"", error.ExecutableMissing },
    };
    inline for (cases) |case| {
        const app = testApp("App", case[0], null, false);
        var transcript = Transcript{ .argv = &.{"never"}, .cwd = null };
        try std.testing.expectError(case[1], spawn(&transcript, &app, null, "/home/user"));
        try std.testing.expect(!transcript.called);
    }
}

test "invalid launch rows are removed before picker publication" {
    const source = [_]apps.DesktopFile{
        .{
            .root = 0,
            .id = "good.desktop",
            .bytes = "[Desktop Entry]\nType=Application\nName=Good\nExec=good",
        },
        .{
            .root = 0,
            .id = "bad.desktop",
            .bytes = "[Desktop Entry]\nType=Application\nName=Bad\nExec=bad %z",
        },
    };
    var list = try apps.load(std.testing.allocator, &source, "Hyprland");
    defer list.deinit();
    try apply(&list, null, "/home/user");
    try std.testing.expectEqual(@as(usize, 1), list.count);
    try std.testing.expectEqualStrings("Good", list.slice()[0].name);
    try std.testing.expectEqual(
        @as(usize, 1),
        list.report.decisions[@backingInt(apps.Decision.invalid_exec)],
    );
}

test "argument and byte bounds are exact and failure atomic" {
    var many: [argument_capacity * 2 + 1]u8 = undefined;
    for (0..argument_capacity) |index| {
        many[index * 2] = 'a';
        many[index * 2 + 1] = ' ';
    }
    many[many.len - 1] = 'a';
    var plan: Plan = .{};
    const app_many = testApp("App", &many, null, false);
    try std.testing.expectError(error.TooManyArguments, plan.init(&app_many, null, "/home/user"));
    try std.testing.expectEqual(@as(usize, 0), plan.count);
    try std.testing.expectEqual(@as(usize, 0), plan.used);

    const exact: [storage_capacity]u8 = @splat('x');
    const app_exact = testApp("App", &exact, null, false);
    try plan.init(&app_exact, null, "/home/user");
    try std.testing.expectEqual(storage_capacity, plan.used);
    const app_over = testApp("App", exact ++ "x", null, false);
    try std.testing.expectError(
        error.ArgumentBytesTooLong,
        plan.init(&app_over, null, "/home/user"),
    );
    try std.testing.expectEqual(@as(usize, 0), plan.used);
}

test "terminal policy is explicit and process spawn failure is visible" {
    const terminal = testApp("Monitor", "btop", null, true);
    var transcript = Transcript{ .argv = &.{"never"}, .cwd = null };
    try std.testing.expectError(
        error.TerminalUnavailable,
        spawn(&transcript, &terminal, null, "/home/user"),
    );
    try std.testing.expectError(
        error.TerminalUnsupported,
        spawn(&transcript, &terminal, "foot", "/home/user"),
    );
    try std.testing.expectError(
        error.HomeInvalid,
        spawn(&transcript, &terminal, "kitty", "relative"),
    );

    const plain = testApp("App", "app", null, false);
    var environ_map = std.process.Environ.Map.init(std.testing.allocator);
    defer environ_map.deinit();
    var self = Process{ .io = std.Io.failing, .environ_map = &environ_map };
    try std.testing.expectError(
        error.OperationUnsupported,
        spawn(&self, &plain, null, "/home/user"),
    );
}

test "arbitrary Exec bytes remain bounded" {
    if (builtin.fuzz) {
        try std.testing.fuzz({}, fuzzExec, .{});
        return;
    }
    var empty = std.testing.Smith{ .in = "" };
    try fuzzExec({}, &empty);
}

fn fuzzExec(_: void, smith: *std.testing.Smith) !void {
    var input: [apps.exec_capacity]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    const app = testApp("App", bytes, null, false);
    var plan: Plan = .{};
    plan.init(&app, null, "/home/user") catch return;
    try std.testing.expect(plan.count > 0);
    try std.testing.expect(plan.count <= argument_capacity);
    try std.testing.expect(plan.used <= storage_capacity);
}

fn testApp(name: []const u8, exec: []const u8, path: ?[]const u8, terminal: bool) apps.App {
    return .{
        .storage = &.{},
        .id = "test.desktop",
        .name = name,
        .generic_name = null,
        .keywords = null,
        .icon = null,
        .exec = exec,
        .try_exec = null,
        .only_show_in = null,
        .not_show_in = null,
        .path = path,
        .terminal = terminal,
        .issues = .empty,
    };
}

test "expanded arguments and working directory cannot carry embedded NUL" {
    var plan: Plan = .{};
    const bad_name = testApp("Name\x00suffix", "app %c", null, false);
    try std.testing.expectError(
        error.ArgumentContainsNul,
        plan.init(&bad_name, null, "/home/user"),
    );
    try std.testing.expectEqual(@as(usize, 0), plan.count);
    try std.testing.expectEqual(@as(usize, 0), plan.used);

    const bad_path = testApp("App", "app", "/work\x00suffix", false);
    try std.testing.expectError(
        error.WorkingDirectoryInvalid,
        plan.init(&bad_path, null, "/home/user"),
    );
    try std.testing.expectEqual(@as(usize, 0), plan.count);
}

test "raw launch adapters refuse nonrepresentable arguments before process creation" {
    var environ_map = std.process.Environ.Map.init(std.testing.allocator);
    defer environ_map.deinit();
    var self = Process{ .io = std.Io.failing, .environ_map = &environ_map };
    var detached = Detached{ .io = std.Io.failing, .environ_map = &environ_map };
    try std.testing.expectError(error.ArgumentContainsNul, self.spawn(
        &.{ "app", "prefix\x00suffix" },
        null,
    ));
    try std.testing.expectError(error.ArgumentContainsNul, detached.spawn(
        &.{ "app", "prefix\x00suffix" },
        null,
    ));
    try std.testing.expectError(error.WorkingDirectoryInvalid, detached.spawn(
        &.{"app"},
        "/work\x00suffix",
    ));
    try std.testing.expectError(error.ExecutableMissing, self.spawn(&.{""}, null));
    try std.testing.expectError(error.LaunchArgumentsInvalid, detached.spawn(&.{}, null));
    try std.testing.expectError(error.OperationUnsupported, detached.spawn(&.{"app"}, null));
}

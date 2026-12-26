//! Reads bounded desktop files in deterministic XDG precedence order.

const std = @import("std");
const launch = @import("launch.zig");
const apps = @import("catalog.zig");

const file_capacity = apps.app_capacity;
// Bound all visited entries, including non-desktop files, across the roots.
// Depth bounds the number of simultaneously open directory handles.
const traversal_entry_capacity = 64 * 1024;
const traversal_depth_capacity = 32;
/// Maximum admitted desktop file identity in bytes.
pub const id_capacity = 256;
const root_capacity = 16;
const data_directories_capacity = root_capacity * std.Io.Dir.max_path_bytes;
const path_environment_capacity = 64 * 1024;
const terminal_capacity = 256;

/// Bounded resident view. Never gives presentation code an Exec line or path.
pub const SearchResults = struct {
    /// Largest window of labels copied into a resident view.
    pub const capacity = 16;
    /// A display name and exact ID borrowed from the catalogue.
    pub const Row = struct { id: []const u8, name: []const u8, icon: ?[]const u8 = null };
    rows: [capacity]Row = undefined,
    count: usize = 0,
    offset: usize = 0,
    total: usize = 0,

    /// Borrows the ranked window and the catalogue's strings.
    pub fn slice(self: *const SearchResults) []const Row {
        return self.rows[0..self.count];
    }
};

/// Owns the admitted applications and borrows HOME and TERMINAL from the environment.
pub const Discovery = struct {
    list: apps.List,
    home: []const u8,
    terminal: ?[]const u8,
    file_count: usize,
    report: Report,

    /// Rank all admitted matches once per query, without filesystem I/O.
    pub fn rank(self: *const Discovery, query: []const u8) !apps.Matches {
        if (query.len > apps.query_capacity) return error.QueryTooLong;
        if (!std.unicode.utf8ValidateSlice(query)) return error.QueryInvalid;
        return apps.Matches.init(self.list.slice(), query);
    }

    /// Copy only the requested label window from this catalogue's ranking.
    pub fn window(self: *const Discovery, ranking: *const apps.Matches, first: usize, limit: usize) SearchResults {
        const total = ranking.count;
        const count = @min(total, @min(limit, SearchResults.capacity));
        const offset = @min(first, total - count);
        var result: SearchResults = .{ .offset = offset, .total = total };
        const applications = self.list.slice();
        for (ranking.slice()[offset..][0..count]) |index| {
            const app = &applications[index];
            result.rows[result.count] = .{ .id = app.id, .name = app.name, .icon = app.icon };
            result.count += 1;
        }
        return result;
    }

    /// Borrow a bounded preview of the highest ranked matches.
    pub fn search(self: *const Discovery, query: []const u8, limit: usize) !SearchResults {
        const ranking = try self.rank(query);
        return self.window(&ranking, 0, limit);
    }

    fn byId(self: *const Discovery, id: []const u8) !*const apps.App {
        if (id.len == 0 or id.len > id_capacity) return error.ApplicationNotFound;
        for (self.list.slice()) |*app| {
            if (std.mem.eql(u8, app.id, id)) return app;
        }
        return error.ApplicationNotFound;
    }

    /// Return only the icon hint declared by the exact installed desktop entry.
    pub fn iconName(self: *const Discovery, desktop_id: []const u8) ?[]const u8 {
        const app = self.byId(desktop_id) catch return null;
        return app.icon;
    }

    /// Match the window's advertised identity, never its title or an executable.
    pub fn windowApp(self: *const Discovery, app_id: []const u8) ?SearchResults.Row {
        if (app_id.len == 0) return null;
        var buffer: [id_capacity]u8 = undefined;
        const id = if (std.mem.endsWith(u8, app_id, ".desktop")) app_id else std.fmt.bufPrint(&buffer, "{s}.desktop", .{app_id}) catch return null;
        const app = self.byId(id) catch return null;
        return .{ .id = app.id, .name = app.name, .icon = app.icon };
    }

    /// Launch only an exact desktop ID from this catalogue, not a name or query.
    pub fn launchExact(self: *const Discovery, allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, id: []const u8, display_fd: ?i32) !void {
        const app = try self.byId(id);
        if (launch.inSnowman(env)) {
            var process: launch.Snowman = .{ .allocator = allocator, .io = io, .environ_map = env, .display_fd = display_fd orelse return error.SnowmanLaunchUnavailable };
            return launch.spawn(&process, app, self.terminal, self.home);
        }
        var process: launch.Detached = .{ .io = io, .environ_map = env };
        try launch.spawn(&process, app, self.terminal, self.home);
    }

    /// Reports discovery decisions without retaining file contents.
    pub fn log(self: *const Discovery) void {
        const applications = &self.list;
        std.log.info(
            "desktop files={d} apps={d} malformed={d} duplicates={d} " ++
                "unavailable_roots={d} unreadable={d} oversized={d}",
            .{
                self.file_count,
                applications.count,
                applications.report.malformed,
                applications.report.duplicates,
                self.report.roots_unavailable,
                self.report.files_unreadable,
                self.report.files_too_long,
            },
        );
        for (std.enums.values(apps.Decision)) |decision| {
            const count = applications.report.decisions[@backingInt(decision)];
            if (count > 0) {
                std.log.info("desktop decision={s} count={d}", .{ @tagName(decision), count });
            }
        }
        for (std.enums.values(apps.Issue)) |issue| {
            const count = applications.report.issues[@backingInt(issue)];
            if (count > 0) std.log.info("desktop issue={s} count={d}", .{ @tagName(issue), count });
        }
    }
};

/// Rebuilds launchable applications for each command or summon. Only the list needs deinit.
pub fn discover(allocator: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Discovery {
    const home = env.get("HOME") orelse return error.HomeMissing;
    var files = try collect(allocator, io, .{
        .home = home,
        .data_home = env.get("XDG_DATA_HOME"),
        .data_dirs = env.get("XDG_DATA_DIRS"),
    });
    defer files.deinit();
    var list = try apps.load(allocator, files.items.items, env.get("XDG_CURRENT_DESKTOP"));
    errdefer list.deinit();
    const path = env.get("PATH");
    try applyTryExec(io, path, &list);
    const terminal = try applyTerminal(io, path, env.get("TERMINAL"), &list);
    try launch.apply(&list, terminal, home);
    return .{ .list = list, .home = home, .terminal = terminal, .file_count = files.items.items.len, .report = files.report };
}

/// Borrows the original HOME and XDG data-directory environment for one discovery.
const Environment = struct {
    home: ?[]const u8,
    data_home: ?[]const u8,
    data_dirs: ?[]const u8,
};

/// Counts unavailable roots and individual desktop candidates rejected during discovery.
const Report = struct {
    roots_unavailable: usize = 0,
    files_unreadable: usize = 0,
    files_too_long: usize = 0,
    ids_too_long: usize = 0,
};

/// Files owns every desktop id and file byte slice in items.
const Files = struct {
    allocator: std.mem.Allocator,
    items: std.ArrayListUnmanaged(apps.DesktopFile) = .empty,
    report: Report = .{},

    /// Frees the owned file bytes and desktop ids, then invalidates this collection.
    fn deinit(files: *Files) void {
        for (files.items.items) |file| {
            files.allocator.free(file.id);
            files.allocator.free(file.bytes);
        }
        files.items.deinit(files.allocator);
        files.* = undefined;
    }
};

/// Reads available XDG roots in precedence order, within the discovery bounds.
/// Missing or inaccessible roots and unreadable candidates are counted.
/// Traversal failure returns no partial collection.
fn collect(
    allocator: std.mem.Allocator,
    io: std.Io,
    environment: Environment,
) !Files {
    var files = Files{ .allocator = allocator };
    errdefer files.deinit();

    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const roots = try applicationRoots(arena.allocator(), environment);
    var entries_seen: usize = 0;
    for (roots, 0..) |root, root_index| {
        try collectRoot(&files, io, root, @intCast(root_index), &entries_seen);
    }
    std.mem.sortUnstable(apps.DesktopFile, files.items.items, {}, lessThan);
    return files;
}

/// Removes apps whose TryExec is not executable, after every check succeeds.
fn applyTryExec(io: std.Io, path_environment: ?[]const u8, list: *apps.List) !void {
    const path = path_environment orelse "";
    if (path.len > path_environment_capacity) return error.PathEnvironmentTooLong;

    var unavailable: [apps.app_capacity]bool = @splat(false);
    for (list.slice(), 0..) |app, index| {
        const try_exec = app.try_exec orelse continue;
        unavailable[index] = !try executable(io, path, try_exec);
    }
    var index = list.count;
    while (index > 0) {
        index -= 1;
        if (unavailable[index]) list.rejectTryExec(index);
    }
}

/// Keeps terminal apps only when Wayspot can execute the configured terminal.
fn applyTerminal(
    io: std.Io,
    path_environment: ?[]const u8,
    terminal: ?[]const u8,
    list: *apps.List,
) !?[]const u8 {
    const name = terminal orelse {
        rejectTerminalApps(list);
        return null;
    };
    if (name.len == 0 or name.len > terminal_capacity) return error.TerminalInvalid;
    if (!std.mem.eql(u8, name, "kitty")) return error.TerminalUnsupported;
    const path = path_environment orelse "";
    if (path.len > path_environment_capacity) return error.PathEnvironmentTooLong;
    if (!try executable(io, path, name)) {
        rejectTerminalApps(list);
        return null;
    }
    return name;
}

fn rejectTerminalApps(list: *apps.List) void {
    var index = list.count;
    while (index > 0) {
        index -= 1;
        if (list.items[index].terminal) list.rejectTerminal(index);
    }
}

fn executable(io: std.Io, path_environment: []const u8, name: []const u8) !bool {
    if (std.fs.path.isAbsolute(name)) return canExecute(io, name);
    var directories = std.mem.splitScalar(u8, path_environment, std.fs.path.delimiter);
    var candidate: [std.Io.Dir.max_path_bytes]u8 = undefined;
    while (directories.next()) |directory| {
        const path = if (directory.len == 0)
            name
        else
            std.fmt.bufPrint(&candidate, "{s}/{s}", .{ directory, name }) catch
                return error.TryExecPathTooLong;
        if (try canExecute(io, path)) return true;
    }
    return false;
}

fn canExecute(io: std.Io, path: []const u8) !bool {
    std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch |failure| switch (failure) {
        error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.SymLinkLoop => {
            return false;
        },
        else => return failure,
    };
    // X_OK alone tests directory search permission as well as file execution.
    return regularFile(io, .cwd(), path);
}

fn collectRoot(
    files: *Files,
    io: std.Io,
    path: []const u8,
    root: u8,
    entries_seen: *usize,
) !void {
    var directory = std.Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch |err|
        switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied => {
                files.report.roots_unavailable += 1;
                return;
            },
            else => return err,
        };
    defer directory.close(io);

    var walker = try directory.walkSelectively(files.allocator);
    defer {
        // Zig 0.17's deinit frees walker memory, not the remaining open children.
        // The root handle belongs to this function, not the walker.
        while (walker.stack.items.len > 1) walker.leave(io);
        walker.deinit();
    }
    while (try walker.next(io)) |entry| {
        if (entries_seen.* == traversal_entry_capacity) return error.TooManyDiscoveryEntries;
        entries_seen.* += 1;
        if (entry.kind == .directory) {
            if (entry.depth() > traversal_depth_capacity) return error.DiscoveryTooDeep;
            try walker.enter(io, entry);
            continue;
        }
        try collectDesktopFile(files, io, entry, root);
    }
}

fn collectDesktopFile(
    files: *Files,
    io: std.Io,
    entry: std.Io.Dir.Walker.Entry,
    root: u8,
) !void {
    if (entry.kind != .file and entry.kind != .sym_link) return;
    if (!std.mem.endsWith(u8, entry.path, ".desktop")) return;
    if (entry.path.len > id_capacity) {
        files.report.ids_too_long += 1;
        return;
    }
    if (files.items.items.len == file_capacity) return error.TooManyDesktopFiles;

    // Preserve ordinary desktop-file symlinks, but never intentionally read
    // a known directory, FIFO, device or other non-regular symlink target.
    if (entry.kind == .sym_link and !try regularFile(io, entry.dir, entry.basename)) {
        files.report.files_unreadable += 1;
        return;
    }
    const bytes = entry.dir.readFileAlloc(
        io,
        entry.basename,
        files.allocator,
        .limited(apps.desktop_file_capacity + 1),
    ) catch |failure| switch (failure) {
        error.FileNotFound,
        error.NotDir,
        error.AccessDenied,
        error.PermissionDenied,
        error.IsDir,
        error.SymLinkLoop,
        => {
            files.report.files_unreadable += 1;
            return;
        },
        error.StreamTooLong => {
            files.report.files_too_long += 1;
            return;
        },
        else => return failure,
    };
    errdefer files.allocator.free(bytes);
    const id = try files.allocator.dupe(u8, entry.path);
    errdefer files.allocator.free(id);
    std.mem.replaceScalar(u8, id, '/', '-');
    try files.items.append(files.allocator, .{
        .root = root,
        .id = id,
        .bytes = bytes,
    });
}

fn regularFile(io: std.Io, dir: std.Io.Dir, path: []const u8) !bool {
    const stat = dir.statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound,
        error.NotDir,
        error.AccessDenied,
        error.PermissionDenied,
        error.SymLinkLoop,
        => return false,
        else => return err,
    };
    return stat.kind == .file;
}

fn lessThan(_: void, left: apps.DesktopFile, right: apps.DesktopFile) bool {
    if (left.root != right.root) return left.root < right.root;
    return std.mem.lessThan(u8, left.id, right.id);
}

fn applicationRoots(allocator: std.mem.Allocator, environment: Environment) ![]const []const u8 {
    var roots: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer roots.deinit(allocator);

    if (absolute(environment.data_home)) |data_home| {
        try appendRoot(&roots, allocator, data_home);
    } else if (absolute(environment.home)) |home| {
        const data_home = try std.fmt.allocPrint(allocator, "{s}/.local/share", .{home});
        try appendRoot(&roots, allocator, data_home);
    }

    const data_dirs = environment.data_dirs orelse "/usr/local/share:/usr/share";
    if (data_dirs.len > data_directories_capacity) return error.DataDirectoriesTooLong;
    var directories = std.mem.splitScalar(u8, data_dirs, ':');
    while (directories.next()) |directory| {
        const path = absolute(directory) orelse continue;
        try appendRoot(&roots, allocator, path);
    }
    return roots.items;
}

fn appendRoot(
    roots: *std.ArrayListUnmanaged([]const u8),
    allocator: std.mem.Allocator,
    data: []const u8,
) !void {
    if (data.len > std.Io.Dir.max_path_bytes - "/applications".len) {
        return error.DataDirectoryTooLong;
    }
    const path = try std.fmt.allocPrint(
        allocator,
        "{s}/applications",
        .{std.mem.trimEnd(u8, data, "/")},
    );
    for (roots.items) |existing| {
        if (std.mem.eql(u8, existing, path)) return;
    }
    if (roots.items.len == root_capacity) return error.TooManyDataDirectories;
    try roots.append(allocator, path);
}

fn absolute(path: ?[]const u8) ?[]const u8 {
    const value = path orelse return null;
    if (value.len == 0 or !std.fs.path.isAbsolute(value)) return null;
    return value;
}

test "XDG roots preserve precedence defaults and reject relative paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    const explicit = try applicationRoots(arena.allocator(), .{
        .home = "/home/user",
        .data_home = "/data",
        .data_dirs = "/first:/second:relative:/first",
    });
    try expectRoots(explicit, &.{
        "/data/applications",
        "/first/applications",
        "/second/applications",
    });

    const defaults = try applicationRoots(arena.allocator(), .{
        .home = "/home/user",
        .data_home = null,
        .data_dirs = null,
    });
    try expectRoots(defaults, &.{
        "/home/user/.local/share/applications",
        "/usr/local/share/applications",
        "/usr/share/applications",
    });
}

fn expectRoots(actual: []const []const u8, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, actual.len);
    for (actual, expected) |actual_root, expected_root| {
        try std.testing.expectEqualStrings(expected_root, actual_root);
    }
}

test "failing Io yields no files and counts every absent root" {
    var files = try collect(std.testing.allocator, std.Io.failing, .{
        .home = "/home/user",
        .data_home = null,
        .data_dirs = null,
    });
    defer files.deinit();
    try std.testing.expectEqual(@as(usize, 0), files.items.items.len);
    try std.testing.expectEqual(@as(usize, 3), files.report.roots_unavailable);
}

test "file ordering is root precedence then desktop id" {
    var items = [_]apps.DesktopFile{
        .{ .root = 1, .id = "a.desktop", .bytes = "" },
        .{ .root = 0, .id = "z.desktop", .bytes = "" },
        .{ .root = 0, .id = "a.desktop", .bytes = "" },
    };
    std.mem.sortUnstable(apps.DesktopFile, &items, {}, lessThan);
    try std.testing.expectEqual(@as(u8, 0), items[0].root);
    try std.testing.expectEqualStrings("a.desktop", items[0].id);
    try std.testing.expectEqualStrings("z.desktop", items[1].id);
    try std.testing.expectEqual(@as(u8, 1), items[2].root);
}

test "TryExec removal commits only after bounded availability checks" {
    const source = [_]apps.DesktopFile{
        .{
            .root = 0,
            .id = "plain.desktop",
            .bytes = "[Desktop Entry]\nType=Application\nName=Plain\nExec=plain",
        },
        .{
            .root = 0,
            .id = "checked.desktop",
            .bytes = "[Desktop Entry]\nType=Application\nName=Checked\n" ++
                "Exec=checked\nTryExec=checked",
        },
    };
    var list = try apps.load(std.testing.allocator, &source, "Hyprland");
    defer list.deinit();
    try applyTryExec(std.Io.failing, "/bin:/usr/bin", &list);
    try std.testing.expectEqual(@as(usize, 1), list.count);
    try std.testing.expectEqualStrings("Plain", list.slice()[0].name);
    try std.testing.expectEqual(
        @as(usize, 1),
        list.report.decisions[@backingInt(apps.Decision.unavailable_try_exec)],
    );
}

test "terminal applications require the supported executable" {
    const source = [_]apps.DesktopFile{.{
        .root = 0,
        .id = "terminal.desktop",
        .bytes = "[Desktop Entry]\nType=Application\nName=Terminal\nExec=btop\nTerminal=true",
    }};
    var list = try apps.load(std.testing.allocator, &source, "Hyprland");
    defer list.deinit();
    try std.testing.expectEqual(@as(usize, 1), list.count);
    try std.testing.expectEqual(null, try applyTerminal(std.Io.failing, "/bin", null, &list));
    try std.testing.expectEqual(@as(usize, 0), list.count);
    try std.testing.expectEqual(
        @as(usize, 1),
        list.report.decisions[@backingInt(apps.Decision.unavailable_terminal)],
    );
}

fn countOpenDirectoryTest(path: []const u8) !usize {
    const io = std.testing.io;
    var dir = try std.Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var iter = dir.iterate();
    var count: usize = 0;
    while (try iter.next(io)) |entry| {
        var target: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const length = dir.readLink(io, entry.name, &target) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (std.mem.eql(u8, target[0..length], path)) count += 1;
    }
    return count;
}

test "execute access to a directory is not an executable file" {
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    const io = std.testing.io;
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = buffer[0..try fixture.dir.realPath(io, &buffer)];
    try std.testing.expect(!try canExecute(io, path));
}

test "early desktop discovery failure retires nested directory handles" {
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    const io = std.testing.io;
    try fixture.dir.createDirPath(io, "nested");
    try fixture.dir.writeFile(io, .{ .sub_path = "nested/one.desktop", .data = "test" });
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try fixture.dir.realPath(io, &root_buffer)];
    var nested_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const nested = try std.fmt.bufPrint(&nested_buffer, "{s}/nested", .{root});
    var files = Files{ .allocator = std.testing.allocator };
    defer files.deinit();
    try files.items.resize(files.allocator, file_capacity);
    @memset(files.items.items, .{ .root = 0, .id = &.{}, .bytes = &.{} });
    try std.testing.expectEqual(@as(usize, 0), try countOpenDirectoryTest(nested));
    var entries_seen: usize = 0;
    try std.testing.expectError(
        error.TooManyDesktopFiles,
        collectRoot(&files, io, root, 0, &entries_seen),
    );
    try std.testing.expectEqual(@as(usize, 0), try countOpenDirectoryTest(nested));
}

test "discovery bounds all entries and nested directory handles" {
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    const io = std.testing.io;
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try fixture.dir.realPath(io, &root_buffer)];

    var files = Files{ .allocator = std.testing.allocator };
    defer files.deinit();
    try fixture.dir.writeFile(io, .{ .sub_path = "ignored.txt", .data = "" });
    var entries_seen: usize = traversal_entry_capacity;
    try std.testing.expectError(
        error.TooManyDiscoveryEntries,
        collectRoot(&files, io, root, 0, &entries_seen),
    );

    var nested: [traversal_depth_capacity * 2 + 1]u8 = undefined;
    for (0..traversal_depth_capacity) |depth| {
        nested[depth * 2] = 'd';
        nested[depth * 2 + 1] = '/';
    }
    nested[nested.len - 1] = 'd';
    try fixture.dir.createDirPath(io, &nested);
    entries_seen = 0;
    try std.testing.expectError(
        error.DiscoveryTooDeep,
        collectRoot(&files, io, root, 0, &entries_seen),
    );
    var child_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const child = try std.fmt.bufPrint(&child_buffer, "{s}/d", .{root});
    try std.testing.expectEqual(@as(usize, 0), try countOpenDirectoryTest(child));
}

test "desktop discovery follows regular links and skips missing or special targets" {
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    const io = std.testing.io;
    const linux = std.os.linux;
    try fixture.dir.writeFile(io, .{ .sub_path = "source", .data = "desktop bytes" });
    try fixture.dir.symLink(io, "source", "regular.desktop", .{});
    try fixture.dir.symLink(io, "missing", "missing.desktop", .{});
    try fixture.dir.symLink(io, ".", "directory.desktop", .{});
    try fixture.dir.symLink(io, "loop.desktop", "loop.desktop", .{});
    try std.testing.expectEqual(
        linux.E.SUCCESS,
        linux.errno(linux.mknodat(fixture.dir.handle, "fifo", linux.S.IFIFO | 0o600, 0)),
    );
    try fixture.dir.symLink(io, "fifo", "pipe.desktop", .{});
    var root_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buffer[0..try fixture.dir.realPath(io, &root_buffer)];
    var files = Files{ .allocator = std.testing.allocator };
    defer files.deinit();
    var entries_seen: usize = 0;
    try collectRoot(&files, io, root, 0, &entries_seen);
    try std.testing.expectEqual(@as(usize, 1), files.items.items.len);
    try std.testing.expectEqualStrings("regular.desktop", files.items.items[0].id);
    try std.testing.expectEqualStrings("desktop bytes", files.items.items[0].bytes);
    try std.testing.expectEqual(@as(usize, 4), files.report.files_unreadable);
}

test "each discovery owns a fresh catalogue and unwinds failed launch checks" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    try fixture.dir.createDirPath(io, "applications");
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try fixture.dir.realPath(io, &buffer)];
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("XDG_DATA_HOME", root);
    try env.put("XDG_DATA_DIRS", "");
    try env.put("PATH", root);
    const path = "applications/one.desktop";
    const entry = "[Desktop Entry]\nType=Application\nExec=one\nName=";
    try fixture.dir.writeFile(io, .{ .sub_path = path, .data = entry ++ "First\n" });
    var first = try discover(allocator, io, &env);
    defer first.list.deinit();
    try std.testing.expectEqual(1, first.list.count);

    try fixture.dir.writeFile(io, .{ .sub_path = path, .data = entry ++ "Second\nTryExec=absent\n" });
    var second = try discover(allocator, io, &env);
    defer second.list.deinit();
    try std.testing.expectEqual(1, second.file_count);
    try std.testing.expectEqual(0, second.list.count);
    try std.testing.expectEqual(1, second.list.report.decisions[@backingInt(apps.Decision.unavailable_try_exec)]);
    try std.testing.expectEqualStrings("First", first.list.slice()[0].name);

    try fixture.dir.writeFile(io, .{ .sub_path = path, .data = entry ++ "Third\nTerminal=true\n" });
    try env.put("TERMINAL", "unsupported");
    try std.testing.expectError(error.TerminalUnsupported, discover(allocator, io, &env));
}

test "resident search is bounded and launch identity is exact, not a display name" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    try fixture.dir.createDirPath(io, "applications");
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try fixture.dir.realPath(io, &buffer)];
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("XDG_DATA_HOME", root);
    try env.put("XDG_DATA_DIRS", root);
    try env.put("PATH", root);
    const entry = "[Desktop Entry]\nType=Application\nExec=example\nName=";
    try fixture.dir.writeFile(io, .{ .sub_path = "applications/editor.desktop", .data = entry ++ "Editor\n" });
    try fixture.dir.writeFile(io, .{ .sub_path = "applications/manager.desktop", .data = entry ++ "File Manager\n" });
    try fixture.dir.writeFile(io, .{ .sub_path = "applications/hidden.desktop", .data = entry ++ "Editor Hidden\nHidden=true\n" });
    for (0..SearchResults.capacity) |index| {
        var filename: [64]u8 = undefined;
        const path = try std.fmt.bufPrint(&filename, "applications/filler-{d}.desktop", .{index});
        try fixture.dir.writeFile(io, .{ .sub_path = path, .data = entry ++ "Dummy\n" });
    }
    var found = try discover(allocator, io, &env);
    defer found.list.deinit();

    const first = try found.search("Editor", 1);
    try std.testing.expectEqual(1, first.count);
    try std.testing.expectEqualStrings("editor.desktop", first.slice()[0].id);
    const manager = try found.search("File", SearchResults.capacity);
    try std.testing.expectEqual(1, manager.count);
    try std.testing.expectEqualStrings("File Manager", manager.slice()[0].name);
    const capped = try found.search("", SearchResults.capacity + 10);
    try std.testing.expectEqual(SearchResults.capacity, capped.count);
    try std.testing.expectEqual(SearchResults.capacity + 2, capped.total);
    const ranked = try found.rank("");
    const tail = found.window(&ranked, 99, SearchResults.capacity);
    try std.testing.expectEqual(2, tail.offset);
    try std.testing.expectEqualStrings("manager.desktop", tail.slice()[tail.count - 1].id);
    for (capped.slice()) |row| try std.testing.expectEqualStrings("Dummy", row.name);
    try std.testing.expectEqualStrings("File Manager", (try found.byId("manager.desktop")).name);
    const empty = try found.search("", 0);
    try std.testing.expectEqual(0, empty.count);
    try std.testing.expectError(error.QueryInvalid, found.search("\xff", 1));
    const oversized: [apps.query_capacity + 1]u8 = @splat('x');
    try std.testing.expectError(error.QueryTooLong, found.search(&oversized, 1));
    try std.testing.expectEqualStrings("Editor", (try found.byId(first.slice()[0].id)).name);
    for ([_][]const u8{ "Editor", "EDITOR.desktop", "hidden.desktop", "/usr/bin/bash", "editor.desktop; example" }) |invalid| {
        try std.testing.expectError(error.ApplicationNotFound, found.launchExact(std.testing.allocator, io, &env, invalid, null));
    }
}

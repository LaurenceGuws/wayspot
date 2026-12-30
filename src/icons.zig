//! Resolve installed PNG icons off the render loop; tray and desktop entry inputs have different authority.
const std = @import("std");
const codec = @import("wattle_image");
const regularFile = @import("wayspot_view").profile;

const index_limit = 64 * 1024;
const Limits = struct {
    encoded: usize,
    side: u16,
    memory: usize,

    const tray: Limits = .{ .encoded = 256 * 1024, .side = 128, .memory = 2 * 1024 * 1024 };
    const desktop: Limits = .{ .encoded = 1024 * 1024, .side = 512, .memory = 8 * 1024 * 1024 };
};
const directory_limit = 1024;
const theme_limit = 12;
/// Maximum bytes in an admitted icon or theme name.
pub const name_capacity = 160;
/// Maximum path bytes obtained from an installed desktop entry.
pub const desktop_hint_capacity = 256;

/// Decoded straight RGBA pixels from the existing Wattle codec.
pub const Image = codec.Image;

/// Immutable resident context; caller owns the lifetime through the worker join.
pub const Source = struct {
    io: std.Io,
    env: *const std.process.Environ.Map,
    theme: []const u8 = "hicolor",

    /// Resolve one bounded name. Neither app-supplied paths nor SVGs are admitted.
    pub fn load(source: Source, allocator: std.mem.Allocator, name: []const u8, size: u16) error{OutOfMemory}!?Image {
        return source.loadName(allocator, name, size, .tray);
    }

    /// Read the icon hint from a catalogued desktop entry, not from a tray client or Lua.
    pub fn loadDesktop(source: Source, allocator: std.mem.Allocator, hint: []const u8, size: u16) error{OutOfMemory}!?Image {
        if (!validDesktopHint(hint)) return null;
        if (std.fs.path.isAbsolute(hint)) return source.decode(allocator, hint, .desktop);
        return source.loadName(allocator, hint, size, .desktop);
    }

    fn loadName(source: Source, allocator: std.mem.Allocator, name: []const u8, size: u16, limits: Limits) error{OutOfMemory}!?Image {
        if (!validName(name)) return null;
        var root_paths: [10][std.fs.max_path_bytes]u8 = undefined;
        var roots: Roots = .{};
        const home = source.env.get("HOME") orelse "";
        if (std.fs.path.isAbsolute(home)) roots.add(&root_paths, home, ".icons");
        if (source.env.get("XDG_DATA_HOME")) |data| {
            if (std.fs.path.isAbsolute(data)) roots.add(&root_paths, data, "icons") else if (std.fs.path.isAbsolute(home)) roots.add(&root_paths, home, ".local/share/icons");
        } else if (std.fs.path.isAbsolute(home)) roots.add(&root_paths, home, ".local/share/icons");
        const data_dirs = source.env.get("XDG_DATA_DIRS") orelse "";
        var paths = std.mem.splitScalar(u8, if (data_dirs.len > 0) data_dirs else "/usr/local/share:/usr/share", ':');
        var attempts: usize = 0;
        while (attempts < 32) : (attempts += 1) {
            const path = paths.next() orelse break;
            if (std.fs.path.isAbsolute(path)) roots.add(&root_paths, path, "icons");
        }

        var visited: Visited = .{};
        if (validName(source.theme) and !same(source.theme, "hicolor")) {
            if (try source.fromTheme(allocator, &roots, &visited, source.theme, name, size, limits)) |icon| return icon;
        }
        if (try source.fromTheme(allocator, &roots, &visited, "hicolor", name, size, limits)) |icon| return icon;
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        for (roots.items[0..roots.count]) |root| {
            const path = std.fmt.bufPrint(&path_buf, "{s}/{s}.png", .{ root, name }) catch continue;
            if (try source.decode(allocator, path, limits)) |icon| return icon;
        }
        const path = std.fmt.bufPrint(&path_buf, "/usr/share/pixmaps/{s}.png", .{name}) catch return null;
        return source.decode(allocator, path, limits);
    }

    fn fromTheme(source: Source, allocator: std.mem.Allocator, roots: *const Roots, visited: *Visited, theme: []const u8, icon: []const u8, size: u16, limits: Limits) error{OutOfMemory}!?Image {
        if (!validName(theme) or !visited.add(theme)) return null;
        // Each inheritance level only retains small metadata across recursion.
        var parents: [1024]u8 = undefined;
        const len, const match = try source.themeLookup(allocator, roots, theme, icon, size, &parents, limits);
        if (match) |image| return image;
        var inherited = std.mem.splitScalar(u8, parents[0..len], ',');
        while (inherited.next()) |raw| {
            const parent = std.mem.trim(u8, raw, " \t");
            if (same(parent, "hicolor")) continue;
            if (try source.fromTheme(allocator, roots, visited, parent, icon, size, limits)) |image| return image;
        }
        return null;
    }

    fn themeLookup(source: Source, allocator: std.mem.Allocator, roots: *const Roots, theme: []const u8, icon: []const u8, size: u16, parents: []u8, limits: Limits) error{OutOfMemory}!struct { usize, ?Image } {
        var index: [index_limit + 1]u8 = undefined;
        var candidate_buf: [std.fs.max_path_bytes]u8 = undefined;
        const metadata = for (roots.items[0..roots.count]) |root| {
            const candidate = std.fmt.bufPrint(&candidate_buf, "{s}/{s}/index.theme", .{ root, theme }) catch continue;
            break regularFile.read(source.io, candidate, &index) catch continue;
        } else return .{ 0, null };
        const header = section(metadata, "Icon Theme") orelse return .{ 0, null };
        const inherited = header.get("Inherits") orelse "";
        const parent_len = if (inherited.len <= parents.len) inherited.len else 0;
        @memcpy(parents[0..parent_len], inherited[0..parent_len]);
        const directories = header.get("Directories") orelse return .{ parent_len, null };

        var best: [std.fs.max_path_bytes]u8 = undefined;
        var best_len: usize = 0;
        var best_distance: u32 = std.math.maxInt(u32);
        var names = std.mem.splitScalar(u8, directories, ',');
        for (0..directory_limit) |_| {
            const dir = names.next() orelse break;
            if (!directoryName(dir)) continue;
            const metadata_section = section(metadata, dir) orelse continue;
            const distance = metadata_section.distance(size, limits.side) orelse continue;
            if (distance >= best_distance) continue;
            for (roots.items[0..roots.count]) |root| {
                const candidate = std.fmt.bufPrint(&candidate_buf, "{s}/{s}/{s}/{s}.png", .{ root, theme, dir, icon }) catch continue;
                const stat = std.Io.Dir.cwd().statFile(source.io, candidate, .{ .follow_symlinks = true }) catch continue;
                if (stat.kind != .file or stat.size > limits.encoded) continue;
                @memcpy(best[0..candidate.len], candidate);
                best_len = candidate.len;
                best_distance = distance;
                break;
            }
            if (best_distance == 0) break;
        }
        if (best_len == 0) return .{ parent_len, null };
        return .{ parent_len, try source.decode(allocator, best[0..best_len], limits) };
    }

    fn decode(source: Source, allocator: std.mem.Allocator, path: []const u8, limits: Limits) error{OutOfMemory}!?Image {
        const stat = std.Io.Dir.cwd().statFile(source.io, path, .{ .follow_symlinks = true }) catch return null;
        if (stat.kind != .file or stat.size > limits.encoded) return null;
        const storage = try allocator.alloc(u8, @as(usize, @intCast(stat.size)) + 1);
        defer allocator.free(storage);
        const encoded = regularFile.read(source.io, path, storage) catch return null;
        const side: u32 = limits.side;
        return codec.decode(allocator, .png, encoded, .{
            .max_encoded_bytes = limits.encoded,
            .max_side = side,
            .max_pixels = side * side,
            .max_output_bytes = side * side * 4,
            .max_allocated_bytes = limits.memory,
            .max_chunks = 512,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }
};

const Roots = struct {
    items: [10][]const u8 = undefined,
    count: usize = 0,

    fn add(roots: *Roots, paths: *[10][std.fs.max_path_bytes]u8, root: []const u8, leaf: []const u8) void {
        if (roots.count == roots.items.len) return;
        const path = std.fmt.bufPrint(&paths[roots.count], "{s}/{s}", .{ root, leaf }) catch return;
        roots.items[roots.count] = path;
        roots.count += 1;
    }
};

const Visited = struct {
    items: [theme_limit][name_capacity]u8 = undefined,
    lengths: [theme_limit]usize = undefined,
    count: usize = 0,

    fn add(visited: *Visited, name: []const u8) bool {
        for (visited.items[0..visited.count], visited.lengths[0..visited.count]) |*item, len| {
            if (same(item[0..len], name)) return false;
        }
        if (visited.count == visited.items.len) return false;
        @memcpy(visited.items[visited.count][0..name.len], name);
        visited.lengths[visited.count] = name.len;
        visited.count += 1;
        return true;
    }
};

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Accept a bounded icon or theme name, never a path.
pub fn validName(value: []const u8) bool {
    if (value.len == 0 or value.len > name_capacity or value[0] == '.') return false;
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and std.mem.indexOfScalar(u8, "-_.+@", byte) == null) return false;
    }
    return true;
}

/// The app catalogue can admit a name or an absolute PNG path. The tray never uses this.
pub fn validDesktopHint(hint: []const u8) bool {
    if (validName(hint)) return true;
    if (hint.len > desktop_hint_capacity or !std.fs.path.isAbsolute(hint) or
        !std.ascii.endsWithIgnoreCase(hint, ".png")) return false;
    for (hint) |byte| if (byte < 32 or byte == 127) return false;
    return true;
}

fn directoryName(value: []const u8) bool {
    if (value.len > name_capacity) return false;
    var pieces = std.mem.splitScalar(u8, value, '/');
    while (pieces.next()) |piece| if (!validName(piece)) return false;
    return true;
}

const Section = struct {
    text: []const u8,

    fn get(group: Section, key: []const u8) ?[]const u8 {
        var lines = std.mem.splitScalar(u8, group.text, '\n');
        while (lines.next()) |raw| {
            const line = std.mem.trim(u8, raw, " \t\r");
            const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
            if (same(std.mem.trim(u8, line[0..eq], " \t"), key)) return std.mem.trim(u8, line[eq + 1 ..], " \t");
        }
        return null;
    }

    fn number(group: Section, key: []const u8, default: u16) ?u16 {
        return if (group.get(key)) |value| std.fmt.parseInt(u16, value, 10) catch null else default;
    }

    fn distance(group: Section, requested: u16, side_limit: u16) ?u32 {
        const size = group.number("Size", 0) orelse return null;
        const scale = group.number("Scale", 1) orelse return null;
        if (size == 0 or size > side_limit or scale == 0 or scale > 4 or size * scale > side_limit) return null;
        const kind = group.get("Type") orelse "Threshold";
        var low = size;
        var high = size;
        if (same(kind, "Scalable")) {
            low = group.number("MinSize", size) orelse return null;
            high = group.number("MaxSize", size) orelse return null;
        } else if (!same(kind, "Fixed")) {
            const threshold = group.number("Threshold", 2) orelse return null;
            low = size -| threshold;
            high = size +| threshold;
        }
        if (low > high) return null;
        const lower = @as(u32, low) * scale;
        const upper = @as(u32, high) * scale;
        return (lower -| requested) + (requested -| upper);
    }
};

fn section(bytes: []const u8, name: []const u8) ?Section {
    var buf: [name_capacity + 4]u8 = undefined;
    const pattern = std.fmt.bufPrint(&buf, "\n[{s}]", .{name}) catch return null;
    const at = if (std.mem.startsWith(u8, bytes, pattern[1..]))
        pattern.len - 1
    else
        (std.mem.indexOf(u8, bytes, pattern) orelse return null) + pattern.len;
    if (at >= bytes.len or (bytes[at] != '\n' and bytes[at] != '\r')) return null;
    const body = bytes[at..];
    return .{ .text = body[0 .. std.mem.indexOf(u8, body, "\n[") orelse body.len] };
}

test "theme names cannot be paths and directory distances use logical size" {
    try std.testing.expect(validName("org.example.App-status@2x"));
    for ([_][]const u8{ "../private", "/usr/share/icon.png", ".hidden", "terminal\x00png", "one\\two" }) |name|
        try std.testing.expect(!validName(name));
    try std.testing.expect(directoryName("22x22/apps"));
    try std.testing.expect(!directoryName("22x22/../../apps"));
    const metadata = "[Icon Theme]\r\nDirectories=16x16/apps,24x24/apps\r\n[16x16/apps]\r\nSize=16\r\nType=Fixed\r\n[24x24/apps]\nSize=24\nType=Threshold\n";
    try std.testing.expectEqualStrings("16x16/apps,24x24/apps", section(metadata, "Icon Theme").?.get("Directories").?);
    try std.testing.expectEqual(@as(?u32, 6), section(metadata, "16x16/apps").?.distance(22, Limits.tray.side));
    try std.testing.expectEqual(@as(?u32, 0), section(metadata, "24x24/apps").?.distance(22, Limits.tray.side));
}

test "resolves a real user PNG override and keeps unresolvable names empty" {
    const io = std.testing.io;
    const allocator = std.testing.allocator;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    var path: [std.fs.max_path_bytes]u8 = undefined;
    const root = path[0..try fixture.dir.realPath(io, &path)];
    var env = std.process.Environ.Map.init(allocator);
    defer env.deinit();
    try env.put("XDG_DATA_HOME", root);
    try env.put("XDG_DATA_DIRS", root);
    try fixture.dir.createDirPath(io, "icons/hicolor/22x22/status");
    try fixture.dir.writeFile(io, .{
        .sub_path = "icons/hicolor/index.theme",
        .data = "[Icon Theme]\nDirectories=22x22/status\n[22x22/status]\nSize=22\nType=Fixed\n",
    });
    const pixel_png = [_]u8{ 0x89, 0x50, 0x4e, 0x47, 0xd, 0xa, 0x1a, 0xa, 0x0, 0x0, 0x0, 0xd, 0x49, 0x48, 0x44, 0x52, 0x0, 0x0, 0x0, 0x1, 0x0, 0x0, 0x0, 0x1, 0x8, 0x6, 0x0, 0x0, 0x0, 0x1f, 0x15, 0xc4, 0x89, 0x0, 0x0, 0x0, 0xd, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xb0, 0x4c, 0x2c, 0xfa, 0xf, 0x0, 0x3, 0xef, 0x2, 0xc, 0xa0, 0xb9, 0x13, 0x1c, 0x0, 0x0, 0x0, 0x0, 0x49, 0x45, 0x4e, 0x44, 0xae, 0x42, 0x60, 0x82 };
    try fixture.dir.writeFile(io, .{
        .sub_path = "icons/hicolor/22x22/status/wayspot-test-icon.png",
        .data = &pixel_png,
    });
    const source: Source = .{ .io = io, .env = &env, .theme = "missing-custom-theme" };
    var image = (try source.load(allocator, "wayspot-test-icon", 22)).?;
    defer image.deinit();
    try std.testing.expectEqual(@as(u32, 1), image.width);
    try std.testing.expectEqual(@as(u32, 1), image.height);
    try std.testing.expectEqualSlices(u8, &.{ 0x39, 0x61, 0x72, 0xff }, image.pixels);
    try std.testing.expect(try source.load(allocator, "../wayspot-test-icon", 22) == null);
    try std.testing.expect(try source.load(allocator, "wayspot-no-such-icon", 22) == null);
}

//! Bounded regular-file configuration admission; never wait for a FIFO writer.
const std = @import("std");
const posix = std.posix;
const Lua = @import("lua_mod");

/// Trusted lexical profile environment and local module loader.
pub const lua_source = @embedFile("profile.lua");

/// The same absolute Wayspot configuration directory for both authored roles.
pub fn directory(allocator: std.mem.Allocator, xdg: ?[]const u8, home: ?[]const u8) ![]u8 {
    if (xdg) |path| if (std.fs.path.isAbsolute(path)) return std.fs.path.join(allocator, &.{ path, "wayspot" });
    if (home) |path| if (std.fs.path.isAbsolute(path)) return std.fs.path.join(allocator, &.{ path, ".config", "wayspot" });
    return error.ResidentConfigHomeMissing;
}

/// Load the user's text as its own bounded chunk with the trusted role bootstrap.
pub fn configure(vm: *Lua, bootstrap: Lua.Callback, install_imports: Lua.Callback, modules: *Modules, text: []const u8) !Lua.Value {
    if (modules.root != null) {
        // zig-audit: acknowledge discard
        // reason: The trusted bootstrap installs the source adapter without returning a value.
        _ = try vm.callWithSourceProvider(install_imports, &modules.provider);
    }
    // zig-audit: acknowledge discard
    // reason: runWithEnvironment consumes the retained factory's result slot.
    _ = try vm.call(bootstrap, 0, 100_000);
    const config = try vm.runWithEnvironment(text);
    var fields = try config.table();
    fields.deinit();
    return vm.callWithResult(bootstrap, 100_000);
}

/// Read a stable regular file into caller storage; refuse truncation and nonregular paths.
pub fn read(io: std.Io, path: []const u8, storage: []u8) ![]const u8 {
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
    return readFile(io, fd, storage);
}

fn readFile(io: std.Io, fd: posix.fd_t, storage: []u8) ![]const u8 {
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

/// Startup-only Lua module files, rooted at one opened profile directory.
pub const Modules = struct {
    provider: Lua.SourceProvider = undefined,
    storage: [16 * 1024 + 1]u8 = undefined,
    root: ?std.Io.Dir = null,
    io: std.Io = undefined,
    files: usize = 0,
    bytes: usize = 0,

    /// Bind module admission to the selected profile, not the process cwd.
    pub fn open(self: *Modules, io: std.Io, profile: []const u8) !void {
        std.debug.assert(self.root == null);
        const parent = std.fs.path.dirname(profile) orelse ".";
        self.root = try std.Io.Dir.cwd().openDir(io, parent, .{});
        self.io = io;
        self.files = 0;
        self.bytes = 0;
        self.provider = .{ .storage = &self.storage, .read = provide };
    }

    /// Close imports after startup. A cached Lua result needs no native reads.
    pub fn close(self: *Modules) void {
        if (self.root) |dir| dir.close(self.io);
        self.root = null;
    }

    fn provide(provider: *Lua.SourceProvider, name: []const u8) ?usize {
        const self: *Modules = @fieldParentPtr("provider", provider);
        const root = self.root orelse return null;
        if (!validName(name) or self.files >= 32) return null;
        const source = readModule(self.io, root.handle, name, provider.storage) catch return null;
        if (self.bytes + source.len > 128 * 1024) return null;
        self.files += 1;
        self.bytes += source.len;
        return source.len;
    }
};

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > 160) return false;
    var parts = std.mem.splitScalar(u8, name, '.');
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (depth > 8 or part.len == 0 or !(std.ascii.isAlphabetic(part[0]) or part[0] == '_')) return false;
        for (part[1..]) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return true;
}

fn readModule(io: std.Io, root: posix.fd_t, name: []const u8, storage: []u8) ![]const u8 {
    var dir = root;
    defer if (dir != root) (std.Io.Dir{ .handle = dir }).close(io);
    var parts = std.mem.splitScalar(u8, name, '.');
    while (parts.next()) |part| {
        if (parts.peek() != null) {
            const next = try posix.openat(dir, part, .{ .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
            if (dir != root) (std.Io.Dir{ .handle = dir }).close(io);
            dir = next;
        } else {
            var buffer: [165]u8 = undefined;
            const filename = try std.fmt.bufPrint(&buffer, "{s}.lua", .{part});
            const known = try (std.Io.Dir{ .handle = dir }).statFile(io, filename, .{ .follow_symlinks = false });
            if (known.kind != .file) return error.ResidentConfigNotRegularFile;
            const fd = try posix.openat(dir, filename, .{
                .ACCMODE = .RDONLY,
                .CLOEXEC = true,
                .NOFOLLOW = true,
                .NONBLOCK = true,
                .NOCTTY = true,
            }, 0);
            return readFile(io, fd, storage);
        }
    }
    return error.ModuleNameInvalid;
}

test "local Lua names are identifiers, not paths" {
    try std.testing.expect(validName("myBeautifulComponents.clipboard"));
    for ([_][]const u8{ "", "a..b", "../b", "/a", "a/b", "a\\b", "a.2b", "a.b.c.d.e.f.g.h.i", "a\x00b" }) |name|
        try std.testing.expect(!validName(name));
}

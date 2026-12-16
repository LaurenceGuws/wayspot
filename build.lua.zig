const std = @import("std");
const Link = enum { auto, system, bundled };
const SystemLua = struct { module: []const u8, version: std.SemanticVersion };
const lua_sources = &[_][]const u8{
    "lapi.c", "lcode.c", "lctype.c", "ldebug.c", "ldo.c", "ldump.c", "lfunc.c", "lgc.c", "llex.c", "lmem.c", "lobject.c", "lopcodes.c", "lparser.c", "lstate.c", "lstring.c", "ltable.c", "ltm.c", "lundump.c", "lvm.c", "lzio.c", "lauxlib.c", "lbaselib.c", "lcorolib.c", "ldblib.c", "liolib.c", "lmathlib.c", "loadlib.c", "loslib.c", "lstrlib.c", "ltablib.c", "lutf8lib.c", "linit.c",
};

fn findSystemLua(b: *std.Build) ?SystemLua {
    // System package metadata is mutable, so never cache this selection across builds.
    const pc = b.findProgram(.{ .names = &.{"pkg-config"} }) orelse return null;
    for ([_][]const u8{ "lua5.5", "lua55", "lua-5.5", "lua" }) |name| {
        switch (b.runFallible(&.{ pc, "--modversion", name }, .{ .stderr_behavior = .ignore, .stdout_limit = .limited(1024) })) {
            .success => |out| {
                const version = std.SemanticVersion.parse(std.mem.trim(u8, out, " \r\n\t")) catch continue;
                if (version.major != 5 or version.minor != 5 or version.patch < 1 or version.patch > 99 or version.pre != null) continue;
                return .{ .module = name, .version = version };
            },
            else => continue,
        }
    }
    return null;
}

/// Select Lua linkage and attach the compatible C boundary to each product root.
pub fn add(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, roots: []const *std.Build.Module) bool {
    const mode = b.option(Link, "lua-link", "auto: compatible native system else pinned bundled; system: require it; bundled: pinned source") orelse .auto;
    const system: ?SystemLua = if (mode != .bundled and target.query.isNative()) findSystemLua(b) else null;
    if (mode == .system and system == null) {
        const fail = b.addFail("system Lua requested but native stable Lua >=5.5.1 <5.6.0 development package unavailable");
        b.getInstallStep().dependOn(&fail.step);
        b.step("test", "Run tests").dependOn(&fail.step);
        return false;
    }
    var lib: ?*std.Build.Step.Compile = null;
    var headers: ?std.Build.LazyPath = null;
    var release: usize = 50501;
    if (system) |sys| {
        release = 50500 + sys.version.patch;
        std.debug.print("LUA_SELECTION system {s} {f}\n", .{ sys.module, sys.version });
    } else {
        std.debug.print("LUA_SELECTION bundled 5.5.1 ({s})\n", .{if (mode == .bundled) "explicit" else if (!target.query.isNative()) "non-native target" else "no compatible system package"});
        const dep = b.dependency("lua", .{});
        headers = dep.path("");
        lib = b.addLibrary(.{ .name = "lua-pinned", .linkage = .static, .root_module = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true, .strip = true }), .use_llvm = true });
        lib.?.root_module.addCSourceFiles(.{ .root = dep.path(""), .files = lua_sources, .flags = &.{ "-std=c99", "-DLUA_USE_POSIX", "-D_XOPEN_SOURCE=700" } });
        lib.?.root_module.addIncludePath(dep.path(""));
        lib.?.root_module.linkSystemLibrary("m", .{});
        b.getInstallStep().dependOn(&b.addInstallFile(dep.path("lua.h"), "share/licenses/lua/lua.h").step);
    }
    for (roots) |root| {
        root.addCSourceFile(.{ .file = b.path("src/shell_lua.c"), .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror", b.fmt("-DWAYS_EXPECTED_LUA_RELEASE={d}", .{release}) } });
        if (system) |sys| {
            root.linkSystemLibrary(sys.module, .{ .use_pkg_config = .force, .preferred_link_mode = .dynamic, .search_strategy = .mode_first });
        } else {
            root.addIncludePath(headers.?);
            root.linkLibrary(lib.?);
        }
    }
    return true;
}

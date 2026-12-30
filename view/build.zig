//! Source-only shared view package; each host supplies its own exact module pins.
const std = @import("std");
const Build = std.Build;

pub fn build(b: *Build) void {
    b.addNamedLazyPath("source", b.path("root.zig"));
}

/// Construct one module using the caller's existing Wattle and Lua module instances.
pub fn module(b: *Build, source: *Build.Dependency, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, wattle: *Build.Dependency, lua: *Build.Module) *Build.Module {
    return b.createModule(.{
        .root_source_file = source.namedLazyPath("source"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "wattle_render", .module = wattle.module("wattle_render") },
            .{ .name = "wattle_ui", .module = wattle.module("wattle_ui") },
            .{ .name = "wattle_text_visual", .module = wattle.module("wattle_text_visual") },
            .{ .name = "wattle_unicode", .module = wattle.module("wattle_unicode") },
            .{ .name = "lua_mod", .module = lua },
        },
    });
}

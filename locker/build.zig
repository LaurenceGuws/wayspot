//! Standalone locker package: real install and separate opt-in synthetic artifacts.
const std = @import("std");
const Build = std.Build;
const pam_c_flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" };
const Kind = enum { lock, window, preview, lock_fixture, window_fixture };

pub fn build(b: *Build) void {
    const requested = b.standardTargetOptions(.{});
    var query = requested.query;
    query.cpu_model = .baseline;
    query.cpu_features_add = .empty;
    query.cpu_features_sub = .empty;
    const target = b.resolveTargetQuery(query);
    const optimize: std.builtin.OptimizeMode = .ReleaseSafe;
    const is_x86_64_linux = target.result.cpu.arch == .x86_64 and target.result.os.tag == .linux;
    const test_llvm: ?bool = b.option(bool, "test-llvm", "Use LLVM for development and synthetic locker checks") orelse (if (is_x86_64_linux) false else null);
    const wayland = b.dependency("wayland", .{ .target = target, .optimize = optimize });
    const official = wayland.namedLazyPath("wayland-protocols");
    const bindings = @import("wayland").addProtocols(b, wayland, .{
        .target = target,
        .optimize = optimize,
        .extra = &.{
            official.path(b, "staging/ext-session-lock/ext-session-lock-v1.xml"),
            official.path(b, "staging/fractional-scale/fractional-scale-v1.xml"),
            official.path(b, "stable/viewporter/viewporter.xml"),
        },
    });
    const present = @import("wayland").addPresent(b, wayland, bindings);
    const wattle = b.dependency("wattle", .{
        .target = target,
        .optimize = optimize,
        .packages = @as([]const []const u8, &.{"ui"}),
        .@"text-visual-layout" = true,
        .@"ui-grapheme-editor" = true,
    });
    const lua = b.dependency("lua_mod", .{ .target = target, .optimize = optimize });
    const view = @import("view").module(b, b.dependency("view", .{}), target, optimize, wattle, lua.module("lua"));
    const wayland_imports = [_]Build.Module.Import{
        .{ .name = "wayland-client", .module = wayland.module("client") },
        .{ .name = "wayland-protocols", .module = bindings },
        .{ .name = "wayland-present", .module = present },
    };
    const imports = wayland_imports ++ [_]Build.Module.Import{
        .{ .name = "wattle_render", .module = wattle.module("wattle_render") },
        .{ .name = "wattle_ui", .module = wattle.module("wattle_ui") },
        .{ .name = "wayspot_view", .module = view },
        .{ .name = "lua_mod", .module = lua.module("lua") },
    };
    // Share the exact Wayland bindings with the integrated application. Its
    // other imports come from the enclosing Wayspot build.
    for (wayland_imports) |entry| {
        // zig-audit: acknowledge panic
        // reason: Build graph construction cannot continue without the named imports.
        b.modules.put(b.allocator, entry.name, entry.module) catch @panic("OOM");
    }

    const locker = graphical(b, target, optimize, &imports, .lock, true, null);
    b.installArtifact(locker);
    const check = b.step("check", "Check standalone locker refusals without authenticating");
    const locker_check = if (test_llvm orelse true) locker else graphical(b, target, optimize, &imports, .lock, false, null);
    const view_tests = b.createModule(.{
        .root_source_file = b.path("src/view.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &imports,
    });
    const view_run = b.addRunArtifact(b.addTest(.{ .root_module = view_tests, .use_llvm = test_llvm, .use_lld = test_llvm }));
    b.step("test:view", "Run pure authored presentation tests").dependOn(&view_run.step);
    check.dependOn(&view_run.step);
    const guard = b.addRunArtifact(locker_check);
    guard.clearEnvironment();
    guard.addArg("--simulate-unlock");
    guard.expectExitCode(1);
    guard.expectStdErrEqual("error: InvalidArguments\n");
    check.dependOn(&guard.step);
    const real_identity = b.addRunArtifact(locker_check);
    real_identity.clearEnvironment();
    real_identity.addArg("--fixture-kind");
    real_identity.expectExitCode(1);
    real_identity.expectStdErrEqual("error: InvalidArguments\n");
    check.dependOn(&real_identity.step);

    const trial_module = b.createModule(.{
        .root_source_file = b.path("src/pam-trial.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    trial_module.addCMacro("SNOW_LOCK_TERMINAL", "1");
    trial_module.addCSourceFile(.{ .file = b.path("src/auth.c"), .flags = pam_c_flags });
    trial_module.linkSystemLibrary("pam", .{});
    trial_module.linkSystemLibrary("bsd", .{});
    // libbsd.so is a linker script; retain the established LLVM linker.
    const trial = b.addExecutable(.{ .name = "snowman-pam-trial", .root_module = trial_module, .use_llvm = true, .use_lld = true });
    const no_input = b.addRunArtifact(trial);
    no_input.clearEnvironment();
    no_input.setStdIn(.{ .bytes = "" });
    no_input.expectExitCode(2);
    no_input.expectStdErrEqual("A foreground terminal is required.\n");
    check.dependOn(&no_input.step);
    const no_args = b.addRunArtifact(trial);
    no_args.clearEnvironment();
    no_args.addArg("--simulate-unlock");
    no_args.expectExitCode(2);
    no_args.expectStdErrEqual("This trial accepts no arguments.\n");
    check.dependOn(&no_args.step);
    const local_trial = b.addRunArtifact(trial);
    local_trial.clearEnvironment();
    local_trial.stdio = .inherit;
    b.step("lock-pam-trial", "One attended local PAM check in a foreground terminal").dependOn(&local_trial.step);

    const window = graphical(b, target, optimize, &imports, .window, test_llvm, null);
    const refused = b.addRunArtifact(window);
    refused.clearEnvironment();
    refused.expectExitCode(1);
    refused.expectStdErrEqual("error: ForegroundTerminalRequired\n");
    check.dependOn(&refused.step);
    const window_run = b.addRunArtifact(window);
    window_run.clearEnvironment();
    for ([_][]const u8{ "XDG_RUNTIME_DIR", "WAYLAND_DISPLAY" }) |key|
        if (b.graph.environ_map.get(key)) |value| window_run.setEnvironmentVariable(key, value);
    window_run.stdio = .inherit;
    b.step("lock-pam-window", "One attended normal-window PAM check, not a session lock").dependOn(&window_run.step);

    // No fixture source or PAM policy is embedded in normal product artifacts.
    // Only a separate opt-in build may consume a prebuilt private policy from
    // the independent snowman-fixtures repository.
    const fixtures = b.step("fixtures", "Stage only synthetic locker artifacts");
    const policy = b.option([]const u8, "fixture-policy", "Explicit absolute prebuilt synthetic PAM policy file");
    if (policy) |path| {
        if (!std.fs.path.isAbsolute(path) or !std.mem.eql(u8, std.fs.path.basename(path), "snowman-lock")) {
            fixtures.dependOn(&b.addFail("fixtures requires absolute -Dfixture-policy pointing at a private snowman-lock service").step);
            return;
        }
        const test_service: Build.LazyPath = .{ .cwd_relative = path };
        for ([_]Kind{ .preview, .lock_fixture, .window_fixture }) |kind| {
            const exe = graphical(b, target, optimize, &imports, kind, test_llvm, if (kind == .preview) null else test_service);
            fixtures.dependOn(&b.addInstallArtifact(exe, .{}).step);
        }
    } else fixtures.dependOn(&b.addFail("fixtures requires an explicit private -Dfixture-policy path").step);
}

fn graphical(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, imports: []const Build.Module.Import, kind: Kind, llvm: ?bool, fixture_policy: ?Build.LazyPath) *Build.Step.Compile {
    const client = clientModule(b, b.path("src/main.zig"), b.path("src/auth.c"), target, optimize, imports, kind, fixture_policy);
    return b.addExecutable(.{
        .name = switch (kind) {
            .lock => "snowman-lock",
            .window => "snowman-pam-window",
            .preview => "snowman-lock-preview",
            .lock_fixture => "snowman-lock-pam-fixture",
            .window_fixture => "snowman-pam-window-fixture",
        },
        .root_module = client,
        .use_llvm = llvm,
        .use_lld = llvm,
    });
}

/// Real locker role, using the enclosing product's shared UI and Lua modules.
pub fn applicationModule(b: *Build, source: *Build.Dependency, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, wattle: *Build.Dependency, view: *Build.Module, lua: *Build.Module) *Build.Module {
    return clientModule(b, source.path("src/main.zig"), source.path("src/auth.c"), target, optimize, &.{
        .{ .name = "wayland-client", .module = source.module("wayland-client") },
        .{ .name = "wayland-protocols", .module = source.module("wayland-protocols") },
        .{ .name = "wayland-present", .module = source.module("wayland-present") },
        .{ .name = "wattle_render", .module = wattle.module("wattle_render") },
        .{ .name = "wattle_ui", .module = wattle.module("wattle_ui") },
        .{ .name = "wayspot_view", .module = view },
        .{ .name = "lua_mod", .module = lua },
    }, .lock, null);
}

fn clientModule(b: *Build, root: Build.LazyPath, auth: Build.LazyPath, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, imports: []const Build.Module.Import, kind: Kind, fixture_policy: ?Build.LazyPath) *Build.Module {
    const synthetic = kind == .lock_fixture or kind == .window_fixture;
    std.debug.assert(synthetic == (fixture_policy != null));
    const pam = kind != .preview;
    const client = b.createModule(.{
        .root_source_file = root,
        .target = target,
        .optimize = optimize,
        .link_libc = pam,
        .imports = imports,
    });
    const options = b.addOptions();
    options.addOption(bool, "pam", pam);
    options.addOption(bool, "window", kind == .window or kind == .window_fixture);
    const fixture_kind: ?[]const u8 = switch (kind) {
        .preview => "preview",
        .lock_fixture => "pam-lock",
        .window_fixture => "pam-window",
        .lock, .window => null,
    };
    if (fixture_kind) |name| options.addOption([]const u8, "fixture_kind", name);
    if (pam) {
        client.linkSystemLibrary("pam", .{});
        client.linkSystemLibrary("xkbcommon", .{});
        client.addCSourceFile(.{ .file = auth, .flags = pam_c_flags });
    }
    if (fixture_policy) |path| {
        client.addCMacro("SNOW_LOCK_TEST", "1");
        options.addOptionPath("test_service", path);
    }
    client.addOptions("lock_options", options);
    return client;
}

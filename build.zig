const std = @import("std");
const Build = std.Build;
pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const wattle = b.dependency("wattle", .{
        .target = target,
        .optimize = optimize,
        .packages = @as([]const []const u8, &.{ "ui", "image", "window", "platform" }),
        .@"window-backends" = .wattle,
        .@"ui-grapheme-editor" = true,
        .@"text-visual-layout" = true,
    });
    const clipboard = wattle.module("wattle_data_control");
    const wallpaper_window = wattle.module("wattle_window_cpu");

    const cli = b.dependency("cli_mod", .{ .target = target, .optimize = optimize }).module("cli");
    const product = rootModule(b, target, optimize, "src/main.zig");
    const tests = rootModule(b, target, optimize, "src/tests.zig");
    const xml = b.dependency("zxml", .{ .target = target, .optimize = optimize }).module("zxml");
    product.addImport("zxml", xml);
    tests.addImport("zxml", xml);
    const snowman = b.dependency("snowman_client", .{ .target = target, .optimize = optimize }).module("snowman_client");
    product.addImport("snowman_client", snowman);
    tests.addImport("snowman_client", snowman);
    product.addImport("wattle_window", wallpaper_window);
    tests.addImport("wattle_window", wallpaper_window);
    product.addImport("cli", cli);
    tests.addImport("cli", cli);
    product.addImport("wattle_data_control", clipboard);
    tests.addImport("wattle_data_control", clipboard);
    addDependencies(b, target, optimize, wattle, product, tests);
    const cast_proof = b.option(bool, "screencast-proof", "Build the private Wattle-to-PipeWire witnesses") orelse false;
    const features = b.addOptions();
    features.addOption(bool, "accessibility_proof", b.option(bool, "accessibility-proof", "Build the private Clipboard AT-SPI witness") orelse false);
    for ([_]*Build.Module{ product, tests }) |root| root.addOptions("wayspot_features", features);
    const producer = addPipeWire(b, target, optimize);
    for ([_]*Build.Module{ product, tests }) |root| root.addImport("pipewire_source", producer);

    const Link = enum { auto, system, bundled };
    const lua_link = b.option(Link, "lua-link", "auto: compatible host system else pinned bundled; system: require it; bundled: pinned source") orelse .auto;
    const lua = b.dependency("lua_mod", .{ .target = target, .optimize = optimize, .@"lua-link" = lua_link });
    product.addImport("lua_mod", lua.module("lua"));
    tests.addImport("lua_mod", lua.module("lua"));
    const view = @import("view").module(b, b.dependency("view", .{}), target, optimize, wattle, lua.module("lua"));
    product.addImport("wayspot_view", view);
    tests.addImport("wayspot_view", view);
    // Only bundled selection publishes a license path; the module owns selection.
    if (lua.builder.named_lazy_paths.get("lua-license")) |license| {
        b.getInstallStep().dependOn(&b.addInstallFile(license, "share/licenses/lua/lua.h").step);
    }
    b.getInstallStep().dependOn(&b.addInstallFile(wattle.namedLazyPath("wattle_lucide_license"), "share/licenses/wayspot/Lucide-LICENSE").step);
    b.getInstallStep().dependOn(&b.addInstallFile(wattle.namedLazyPath("wattle_feather_license"), "share/licenses/wayspot/Feather-LICENSE").step);
    const executable = b.addExecutable(.{ .name = "wayspot", .root_module = product, .use_llvm = optimize != .debug, .use_lld = false });
    tests.addAnonymousImport("displays.lua", .{ .root_source_file = b.path("examples/displays.lua") });
    tests.addAnonymousImport("settings.lua", .{ .root_source_file = b.path("profiles/snow-desktop/views/settings.lua") });
    tests.addAnonymousImport("appearance.lua", .{ .root_source_file = b.path("profiles/snow-desktop/views/appearance.lua") });
    tests.addAnonymousImport("framed-window.lua", .{ .root_source_file = b.path("profiles/snow-desktop/views/framed_window.lua") });
    tests.addAnonymousImport("apps-canary.lua", .{ .root_source_file = b.path("profiles/snow-desktop/views/apps.lua") });
    tests.addAnonymousImport("app-label.lua", .{ .root_source_file = b.path("profiles/snow-desktop/views/app_label.lua") });
    tests.addAnonymousImport("tray-menu-canary.lua", .{ .root_source_file = b.path("profiles/snow-desktop/views/tray_menu.lua") });
    tests.addAnonymousImport("clipboard-canary.lua", .{ .root_source_file = b.path("profiles/snow-desktop/views/clipboard.lua") });
    tests.addAnonymousImport("consent-canary.lua", .{ .root_source_file = b.path("profiles/snow-desktop/views/screenshot.lua") });
    tests.addAnonymousImport("notification-canary.lua", .{ .root_source_file = b.path("profiles/snow-desktop/views/notification.lua") });
    tests.addAnonymousImport("scroll-thumb.lua", .{ .root_source_file = b.path("profiles/snow-desktop/views/scroll_thumb.lua") });
    tests.addAnonymousImport("clipboard-theme.lua", .{ .root_source_file = b.path("profiles/snow-desktop/theme.lua") });
    const source_tests = b.addTest(.{ .root_module = tests, .use_llvm = false, .use_lld = false });
    b.installArtifact(executable);
    b.installDirectory(.{
        .source_dir = b.path("profiles/snow-desktop"),
        .install_dir = .prefix,
        .install_subdir = "share/wayspot/snow-desktop",
        .include_extensions = &.{ ".lua", ".png", "CREDITS.md" },
    });
    // The lock command runs the real locker directly with the shared UI.
    const locker = b.dependency("locker", .{ .target = target });
    product.addImport("locker", @import("locker").applicationModule(b, locker, target, optimize, wattle, view, lua.module("lua")));
    const lock_refusal = b.addRunArtifact(executable);
    lock_refusal.clearEnvironment();
    lock_refusal.addArg("lock");
    lock_refusal.expectExitCode(1);
    lock_refusal.expectStdErrMatch("ProviderSocketRequired");
    b.step("lock-check", "Check integrated locker admission without authenticating").dependOn(&lock_refusal.step);
    const locker_check = b.step("locker-check", "Check integrated locker and independent offline witnesses");
    locker_check.dependOn(&lock_refusal.step);
    locker_check.dependOn(&locker.builder.top_level_steps.get("check").?.step);
    const run = b.addRunArtifact(executable);
    run.addPassthruArgs();
    b.step("run", "Run Wayspot").dependOn(&run.step);

    const test_step = b.step("test", "Run Wayspot tests");
    test_step.dependOn(&b.addRunArtifact(source_tests).step);
    const view_tests = b.addTest(.{ .root_module = view, .use_llvm = false, .use_lld = false });
    const test_view = b.step("test-view", "Run only the shared view tests");
    test_view.dependOn(&b.addRunArtifact(view_tests).step);
    test_step.dependOn(test_view);
    // Keep tests for the Wattle packages still used by services.
    // Wattle's independent legacy comparison remains in its default graph.
    test_step.dependOn(&wattle.builder.top_level_steps.get("test").?.step);
    addChecks(b, test_step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = producer, .use_llvm = false, .use_lld = false })).step);
    if (cast_proof) addScreenCastProof(b, target, optimize, wallpaper_window, wattle.module("wattle_window"), product, producer);
}

fn addPipeWire(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *Build.Module {
    const translate = b.addTranslateC(.{ .root_source_file = b.path("src/portal/pipewire_abi.h"), .target = target, .optimize = optimize });
    translate.linkSystemLibrary("libpipewire-0.3", .{});
    const producer = rootModule(b, target, optimize, "src/portal/pipewire_source.zig");
    producer.addImport("pipewire_c", translate.createModule());
    producer.linkSystemLibrary("libpipewire-0.3", .{});
    producer.addCSourceFile(.{ .file = b.path("src/portal/pipewire_abi.c"), .flags = &.{"-std=gnu11"} });
    return producer;
}

fn addScreenCastProof(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, window: *Build.Module, input_window: *Build.Module, product: *Build.Module, producer: *Build.Module) void {
    const probe = rootModule(b, target, optimize, "src/portal/pipewire_proof.zig");
    probe.addImport("pipewire_source", producer);
    probe.addImport("wattle_window", window);
    const artifact = b.addExecutable(.{
        .name = "wayspot-screencast-proof",
        .root_module = probe,
        .use_llvm = optimize != .debug,
        .use_lld = false,
    });
    const proof_step = b.step("screencast-proof-build", "Install only the opt-in ScreenCast witnesses");
    proof_step.dependOn(&b.addInstallArtifact(artifact, .{}).step);
    const consumer = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    consumer.addCSourceFile(.{ .file = b.path("src/portal/pipewire_consumer_proof.c"), .flags = &.{"-std=gnu11"} });
    consumer.linkSystemLibrary("libpipewire-0.3", .{});
    proof_step.dependOn(&b.addInstallArtifact(b.addExecutable(.{
        .name = "wayspot-pipewire-consumer-proof",
        .root_module = consumer,
        .use_llvm = optimize != .debug,
        .use_lld = false,
    }), .{}).step);
    const portal = rootModule(b, target, optimize, "src/cast_portal_proof.zig");
    portal.addImport("pipewire_source", producer);
    portal.addImport("wattle_window", input_window);
    portal.addImport("wattle_panel_window", input_window);
    portal.addImport("wattle_render", product.import_table.get("wattle_render").?);
    portal.addImport("dbus_c", product.import_table.get("dbus_c").?);
    portal.linkSystemLibrary("dbus-1", .{});
    proof_step.dependOn(&b.addInstallArtifact(b.addExecutable(.{
        .name = "wayspot-cast-portal-proof",
        .root_module = portal,
        .use_llvm = optimize != .debug,
        .use_lld = false,
    }), .{}).step);
}

fn rootModule(b: *Build, target: Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, path: []const u8) *Build.Module {
    return b.createModule(.{ .root_source_file = b.path(path), .target = target, .optimize = optimize, .link_libc = true });
}

fn addDependencies(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    wattle: *Build.Dependency,
    product: *Build.Module,
    tests: *Build.Module,
) void {
    const headers = b.addWriteFiles();
    const dbus_header = headers.add("wayspot-dbus.h", "#include <dbus/dbus.h>\n");
    const dbus_translate = b.addTranslateC(.{
        .root_source_file = dbus_header,
        .target = target,
        .optimize = optimize,
    });
    dbus_translate.linkSystemLibrary("dbus-1", .{});
    const dbus_c = dbus_translate.createModule();

    for ([_]*Build.Module{ product, tests }) |root| {
        root.linkSystemLibrary("dbus-1", .{});
        root.addImport("dbus_c", dbus_c);
    }
    const sql = b.addTranslateC(.{
        .root_source_file = headers.add("wayspot-sql.h", "#include <sqlite3.h>\n"),
        .target = target,
        .optimize = optimize,
    });
    sql.linkSystemLibrary("sqlite3", .{});
    const sqlite = sql.createModule();
    const sound_header = headers.add("wayspot-canberra.h", "#include <canberra.h>\n");
    const sound_translate = b.addTranslateC(.{
        .root_source_file = sound_header,
        .target = target,
        .optimize = optimize,
    });
    sound_translate.linkSystemLibrary("libcanberra", .{});
    const sound_c = sound_translate.createModule();
    const roots = [_]*Build.Module{ product, tests };
    for (roots) |root| {
        root.addImport("wattle_panel_window", wattle.module("wattle_window"));
        root.addImport("wattle_platform", wattle.module("wattle_platform"));
        root.addImport("wattle_ui", wattle.module("wattle_ui"));
        root.addImport("wattle_icons", wattle.module("wattle_icons"));
        root.addImport("wattle_text_visual", wattle.module("wattle_text_visual"));
        root.addImport("wattle_unicode", wattle.module("wattle_unicode"));
        root.addImport("wattle_ui_grapheme_editor", wattle.module("wattle_ui_grapheme_editor"));
        root.addImport("wattle_render", wattle.module("wattle_render"));
        root.addImport("wattle_image", wattle.module("wattle_image"));
        root.addImport("canberra_c", sound_c);
        root.linkSystemLibrary("libcanberra", .{});
        root.addImport("sqlite", sqlite);
        root.linkSystemLibrary("sqlite3", .{});
    }
}

fn addChecks(b: *Build, test_step: *Build.Step) void {
    // Enforce the complete Git-discovered owned Zig source scope.
    const audit = b.step("audit", "Audit all owned Wayspot Zig source");
    const audit_command = b.addSystemCommand(&.{ "zig-audit", "check" });
    audit_command.setCwd(b.path("."));
    audit.dependOn(&audit_command.step);

    const formatting = b.addFmt(.{
        .paths = &.{
            b.path("build.zig"),
            b.path("build.zig.zon"),
            b.path("src"),
            b.path("view"),
        },
        .check = true,
    });
    const check = b.step("check", "Check formatting, audit owned source, and run regression tests");
    check.dependOn(&formatting.step);
    check.dependOn(audit);
    check.dependOn(test_step);
}

fn optimizeOption(b: *Build) std.builtin.OptimizeMode {
    if (b.option(
        std.builtin.OptimizeMode,
        "optimize",
        "Prioritize performance, safety, or binary size (default: ReleaseSafe)",
    )) |mode| return mode;

    return switch (b.graph.release_mode) {
        .off, .any, .safe => .safe,
        .fast => .fast,
        .small => .small,
    };
}

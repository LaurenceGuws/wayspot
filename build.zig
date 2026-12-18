const std = @import("std");
const Build = std.Build;
pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = optimizeOption(b);
    const wattle = b.dependency("wattle", .{
        .target = target,
        .optimize = optimize,
        .packages = @as([]const []const u8, &.{ "ui", "image" }),
        .@"text-visual-layout" = true,
    });

    // Qualify clipboard independently from the existing UI/render pin.
    const clipboard = b.dependency("wattle_clipboard", .{
        .target = target,
        .optimize = optimize,
        .packages = @as([]const []const u8, &.{"wayland_client"}),
    }).module("wattle_wayland_client");

    const cli = b.dependency("cli_mod", .{ .target = target, .optimize = optimize }).module("cli");
    const product = rootModule(b, target, optimize, "src/main.zig");
    const tests = rootModule(b, target, optimize, "src/tests.zig");
    const tray = rootModule(b, target, optimize, "tools/tray_canary.zig");
    product.addImport("cli", cli);
    tests.addImport("cli", cli);
    product.addImport("wattle_wayland_client", clipboard);
    tests.addImport("wattle_wayland_client", clipboard);
    tests.addAnonymousImport("shell-example.lua", .{ .root_source_file = b.path("assets/examples/shell.lua") });
    addDependencies(b, target, optimize, wattle, product, tests, tray);

    const Link = enum { auto, system, bundled };
    const lua_link = b.option(Link, "lua-link", "auto: compatible host system else pinned bundled; system: require it; bundled: pinned source") orelse .auto;
    const lua = b.dependency("lua_mod", .{ .target = target, .optimize = optimize, .@"lua-link" = lua_link });
    product.addImport("lua_mod", lua.module("lua"));
    tests.addImport("lua_mod", lua.module("lua"));
    // Only bundled selection publishes a license path; the module owns selection.
    if (lua.builder.named_lazy_paths.get("lua-license")) |license| {
        b.getInstallStep().dependOn(&b.addInstallFile(license, "share/licenses/lua/lua.h").step);
    }
    const executable = b.addExecutable(.{ .name = "wayspot", .root_module = product });
    const source_tests = b.addTest(.{ .root_module = tests });
    const canary = b.addExecutable(.{ .name = "wayspot-tray-canary", .root_module = tray });
    for ([_]*Build.Step.Compile{ executable, source_tests, canary }) |artifact| {
        artifact.use_llvm = true;
        artifact.use_lld = false;
    }
    b.installArtifact(executable);
    b.getInstallStep().dependOn(&b.addInstallFile(b.path("assets/examples/shell.lua"), "share/wayspot/examples/shell.lua").step);
    const run = b.addRunArtifact(executable);
    run.addPassthruArgs();
    b.step("run", "Run Wayspot").dependOn(&run.step);

    // The standalone wallpaper-catalog diagnostic is maintained Zig too.
    // Exercise its source-local tests without making it an installed product.
    const wallpaper_catalog_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/wallpaper_catalog.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const test_step = b.step("test", "Run Wayspot tests");
    test_step.dependOn(&b.addRunArtifact(source_tests).step);
    // Keep the exact selected Wattle UI, renderer, icon and image tests.
    // Wattle's independent legacy comparison remains in its default graph.
    test_step.dependOn(&wattle.builder.top_level_steps.get("test").?.step);
    test_step.dependOn(&canary.step);
    test_step.dependOn(&b.addRunArtifact(wallpaper_catalog_tests).step);
    const cli_contract = b.addSystemCommand(&.{ "python3", "-B", "tools/cli_test.py" });
    cli_contract.addArtifactArg(executable);
    cli_contract.setCwd(b.path("."));
    test_step.dependOn(&cli_contract.step);
    const completion_test = b.addSystemCommand(&.{ "python3", "-B", "tools/cli_test.py" });
    completion_test.addArtifactArg(executable);
    completion_test.addArg("--native");
    completion_test.setCwd(b.path("."));
    b.step("native-completion-test", "Qualify actual shell completion and application launch").dependOn(&completion_test.step);

    addChecks(b, test_step);

    // The private compositor gates are opt-in. The canary is never a desktop service.
    b.step("tray-canary", "Build the disposable tray canary")
        .dependOn(&b.addInstallArtifact(canary, .{}).step);
    addLiveTests(b, executable.getEmittedBin(), source_tests.getEmittedBin(), canary.getEmittedBin());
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
    tray: *Build.Module,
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

    const wayland_dep = b.dependency("wayland", .{ .target = target, .optimize = optimize });
    const layer_xml = b.path("protocols/wlr-layer-shell-unstable-v1.xml");
    const viewport_xml = b.path("protocols/viewporter.xml");
    const xml = wayland_dep.namedLazyPath("wayland-protocols");
    const protocols = @import("wayland").addProtocols(b, wayland_dep, .{
        .target = target,
        .optimize = optimize,
        .extra = &.{
            layer_xml,
            viewport_xml,
            xml.path(b, "staging/ext-data-control/ext-data-control-v1.xml"),
            xml.path(b, "staging/fractional-scale/fractional-scale-v1.xml"),
            xml.path(b, "unstable/text-input/text-input-unstable-v3.xml"),
            xml.path(b, "stable/tablet/tablet-v2.xml"),
            xml.path(b, "staging/cursor-shape/cursor-shape-v1.xml"),
        },
    });
    const present = @import("wayland").addPresent(b, wayland_dep, protocols);

    // The tray canary needs the same Wayland and D-Bus bindings,
    // but none of the product's rendering, keyboard or wallpaper dependencies.
    for ([_]*Build.Module{ product, tests, tray }) |root| {
        root.linkSystemLibrary("dbus-1", .{});
        root.addImport("dbus_c", dbus_c);
        root.addImport("wayland-client", wayland_dep.module("client"));
        root.addImport("wayland-protocols", protocols);
        root.addImport("wayland-present", present);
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
    const time_header = headers.add("wayspot-time.h", "#include <time.h>\n");
    const time_translate = b.addTranslateC(.{
        .root_source_file = time_header,
        .target = target,
        .optimize = optimize,
    });
    const time_c = time_translate.createModule();

    const xkb_header = headers.add("wayspot-xkb.h",
        \\#include <xkbcommon/xkbcommon.h>
        \\#include <xkbcommon/xkbcommon-names.h>
        \\#include <xkbcommon/xkbcommon-compose.h>
        \\
    );
    const xkb_translate = b.addTranslateC(.{ .root_source_file = xkb_header, .target = target, .optimize = optimize });
    xkb_translate.linkSystemLibrary("xkbcommon", .{});
    const xkb_c = xkb_translate.createModule();
    const roots = [_]*Build.Module{ product, tests };
    for (roots) |root| {
        for ([_][]const u8{
            "wattle_render",    "wattle_image",              "wattle_ui",
            "wattle_ui_editor", "wattle_ui_grapheme_editor", "wattle_ui_composition",
            "wattle_text",      "wattle_text_visual",
        }) |name| root.addImport(name, wattle.module(name));
        root.addImport("wayland-wire", wayland_dep.module("protocol"));
        root.addImport("time_c", time_c);
        root.addImport("canberra_c", sound_c);
        root.linkSystemLibrary("libcanberra", .{});
        root.addImport("sqlite", sqlite);
        root.linkSystemLibrary("sqlite3", .{});
        root.addImport("xkb_c", xkb_c);
        root.linkSystemLibrary("xkbcommon", .{});
    }
    addWallpaper(b, target, optimize, &roots, layer_xml, viewport_xml, xml.path(b, "stable/xdg-shell/xdg-shell.xml"));
}

// Wallpaper still uses libwayland. The C shim includes the generated
// layer-shell implementation and links the viewporter and XDG definitions.
fn addWallpaper(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    roots: []const *Build.Module,
    layer_xml: Build.LazyPath,
    viewport_xml: Build.LazyPath,
    xdg_shell_xml: Build.LazyPath,
) void {
    const layer_header = waylandHeader(b, layer_xml, "wlr-layer-shell-unstable-v1");
    const layer_code = waylandCode(b, layer_xml, "wlr-layer-shell-unstable-v1");
    const viewport_header = waylandHeader(b, viewport_xml, "viewporter");
    const viewport_code = waylandCode(b, viewport_xml, "viewporter");
    // Layer-shell's get_popup signature references xdg_popup_interface
    // even though wallpaper never invokes that request. Use the exact
    // same pinned xdg-shell XML as the bindings, not SDL symbols.
    const xdg_shell_code = waylandCode(b, xdg_shell_xml, "xdg-shell");
    const wayland_protocol_module = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    wayland_protocol_module.addIncludePath(layer_header.dirname());
    wayland_protocol_module.addIncludePath(layer_code.dirname());
    wayland_protocol_module.addIncludePath(viewport_header.dirname());
    wayland_protocol_module.addIncludePath(b.path("src/wayland"));
    wayland_protocol_module.addCSourceFile(.{ .file = b.path("src/wayland/protocol.c") });
    wayland_protocol_module.addCSourceFile(.{ .file = viewport_code });
    wayland_protocol_module.addCSourceFile(.{ .file = xdg_shell_code });
    wayland_protocol_module.linkSystemLibrary("wayland-client", .{});
    const wayland_protocol = b.addLibrary(.{
        .name = "wayspot_wayland_protocol",
        .linkage = .static,
        .root_module = wayland_protocol_module,
    });
    const wayland_translate = b.addTranslateC(.{
        .root_source_file = b.path("src/wayland/protocol.h"),
        .target = target,
        .optimize = optimize,
    });
    wayland_translate.linkSystemLibrary("wayland-client", .{});
    const wayland_c = wayland_translate.createModule();
    for (roots) |root| {
        root.linkLibrary(wayland_protocol);
        root.addImport("wayland_c", wayland_c);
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
            b.path("tools"),
        },
        .check = true,
    });
    const check = b.step("check", "Check formatting, audit owned source, and run regression tests");
    check.dependOn(&formatting.step);
    check.dependOn(audit);
    check.dependOn(test_step);
}

fn addLiveTests(b: *Build, wayspot: Build.LazyPath, tests: Build.LazyPath, canary: Build.LazyPath) void {
    const surface_fixture = b.path("tools/native-surface-live.py");
    const resident = b.path("tools/resident-live.py");
    const cli_picker = liveTest(b, "python3", b.path("tools/cli_picker_live.py"), wayspot);
    b.step("cli-picker-live", "Compare actual picker startup and resident command dispatch in a private session").dependOn(&cli_picker.step);
    const surface = liveTest(b, "python3", surface_fixture, tests);
    b.step("native-surface-live", "Prove the Wayland surface owner on an explicit private compositor").dependOn(&surface.step);
    const scale = liveTest(b, "python3", surface_fixture, tests);
    scale.addArg("--mixed");
    b.step("native-scale-live", "Prove real mixed-density layers and in-place scale changes").dependOn(&scale.step);
    const input = liveTest(b, "python3", surface_fixture, tests);
    input.addArg("--input");
    b.step("native-input-live", "Prove actual Wayland keyboard and pointer events on a private seat").dependOn(&input.step);

    const wallpaper = liveTest(b, "bash", b.path("tools/wallpaper-live.sh"), wayspot);
    b.step("wallpaper-live", "Prove Wayland wallpaper against explicit isolated compositor").dependOn(&wallpaper.step);
    const shell = liveTest(b, "python3", b.path("tools/shell-live.py"), wayspot);
    b.step("shell-live", "Prove unified roles and fault containment on an explicit private compositor").dependOn(&shell.step);
    const clipboard = liveTest(b, "python3", resident, wayspot);
    clipboard.addArg("--clipboard-only");
    b.step("clipboard-live", "Prove private clipboard capture, filtering and restore").dependOn(&clipboard.step);
    const combined = liveTest(b, "python3", resident, wayspot);
    b.step("resident-live", "Prove all capabilities in an explicit isolated session").dependOn(&combined.step);
    const tray = liveTest(b, "python3", resident, wayspot);
    tray.addArg("--tray-canary");
    tray.addFileArg(canary);
    b.step("tray-live", "Prove tray and menu actions in an isolated session").dependOn(&tray.step);
}

fn liveTest(b: *Build, interpreter: []const u8, script: Build.LazyPath, binary: Build.LazyPath) *Build.Step.Run {
    const command = b.addSystemCommand(&.{interpreter});
    command.addFileArg(script);
    command.addFileArg(binary);
    command.setCwd(b.path("."));
    command.has_side_effects = true;
    return command;
}

fn waylandHeader(
    b: *Build,
    xml: Build.LazyPath,
    name: []const u8,
) Build.LazyPath {
    const command = b.addSystemCommand(&.{ "wayland-scanner", "client-header" });
    command.addFileArg(xml);
    return command.addOutputFileArg(b.fmt("{s}-client.h", .{name}));
}

fn waylandCode(b: *Build, xml: Build.LazyPath, name: []const u8) Build.LazyPath {
    const command = b.addSystemCommand(&.{ "wayland-scanner", "private-code" });
    command.addFileArg(xml);
    return command.addOutputFileArg(b.fmt("{s}.c", .{name}));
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

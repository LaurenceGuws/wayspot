//! One module root for all owned colocated source tests and simulators.

test {
    // zig-audit: acknowledge discard
    // reason: Referencing this compile-time namespace tuple admits every owned source module's colocated tests into this test root.
    _ = .{
        @import("apps/catalog.zig"),
        @import("apps/desktop_files.zig"),
        @import("apps/launch.zig"),
        @import("cli.zig"),
        @import("clipboard/history.zig"),
        @import("clipboard/watch.zig"),
        @import("cmd.zig"),
        @import("control.zig"),
        @import("main.zig"),
        @import("notifications/banner.zig"),
        @import("notifications/bus.zig"),
        @import("notifications/history.zig"),
        @import("notifications/root.zig"),
        @import("picker/clock.zig"),
        @import("picker/geometry.zig"),
        @import("picker/icon.zig"),
        @import("picker/image.zig"),
        @import("picker/navigator.zig"),
        @import("picker/root.zig"),
        @import("picker/session.zig"),
        @import("picker/simulator.zig"),
        @import("picker/view.zig"),
        @import("resident.zig"),
        @import("stop.zig"),
        @import("tray/host.zig"),
        @import("tray/menu.zig"),
        @import("tray/watcher.zig"),
        @import("ui/cursor.zig"),
        @import("ui/input.zig"),
        @import("ui/surface.zig"),
        @import("ui/surface_test.zig"),
        @import("ui/owner.zig"),
        @import("wallpaper/outputs.zig"),
        @import("wallpaper/root.zig"),
        @import("wallpaper/simulator.zig"),
        @import("wallpaper/wayland.zig"),
    };
}

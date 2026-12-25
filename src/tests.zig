//! One module root for all owned colocated source tests and simulators.

test {
    // zig-audit: acknowledge discard
    // reason: Referencing this compile-time namespace tuple admits every owned source module's colocated tests into this test root.
    _ = .{
        @import("apps/catalog.zig"),
        @import("apps/desktop_files.zig"),
        @import("apps/icons.zig"),
        @import("apps/launch.zig"),
        @import("clipboard/history.zig"),
        @import("clipboard/edit.zig"),
        @import("clipboard/watch.zig"),
        @import("clipboard/restore.zig"),
        @import("control.zig"),
        @import("main.zig"),
        @import("notifications/bus.zig"),
        @import("notifications/history.zig"),
        @import("notifications/root.zig"),
        @import("notifications/sound.zig"),
        @import("portal/bus.zig"),
        @import("portal/readiness.zig"),
        @import("portal/cast_session.zig"),
        @import("recording.zig"),
        @import("resident.zig"),
        @import("shell/layers.zig"),
        @import("snowman.zig"),
        @import("config_file.zig"),
        @import("stop.zig"),
        @import("tray/host.zig"),
        @import("tray/menu.zig"),
        @import("tray/watcher.zig"),
        @import("wallpaper/outputs.zig"),
        @import("wallpaper/root.zig"),
        @import("wallpaper/simulator.zig"),
        @import("wallpaper/service.zig"),
    };
}

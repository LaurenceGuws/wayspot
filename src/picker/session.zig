//! A picker invocation owns its fresh application facts and Wayland layer.
//! Allocate at a stable address; close the surface before executing selection.
const std = @import("std");
const Stop = @import("../stop.zig");
const desktop_files = @import("../apps/desktop_files.zig");
const launch = @import("../apps/launch.zig");
const notification = @import("../notifications/history.zig");
const picker = @import("root.zig");
const navigator = @import("navigator.zig");
const geometry = @import("geometry.zig");
const View = @import("view.zig").View;
const ShellSurfaces = @import("../shell/surfaces.zig");
const Self = @This();

process: std.process.Init,
discovery: desktop_files.Discovery,
state: picker.State,
view: View,

/// Runs a standalone invocation with its own display and signal handling.
pub fn run(init: std.process.Init) !u8 {
    var surfaces: ShellSurfaces = .{ .env = init.environ_map };
    var self: Self = undefined;
    try self.prepare(init, &surfaces, true, init.environ_map.get("WAYSPOT_CLIPBOARD_DIR"), .{});
    defer self.deinit();
    self.discovery.log();
    self.runStandalone() catch |err| {
        if (self.state.window_backend != .snowman) return err;
        navigator.reportFailure(init, err);
        return 4;
    };
    return 0;
}

fn runStandalone(self: *Self) !void {
    const selected = blk: {
        const stop = try Stop.open();
        defer stop.close();
        self.view.stop_fd = stop.fd;
        break :blk try picker.run(&self.state, &self.view, self, self.navigation());
    };
    // The child must inherit the caller's original signal mask.
    if (selected) |index| try self.spawn(launch.Process, index);
}

/// Opens one resident invocation on the shared display, rolling back partial startup.
pub fn open(init: std.process.Init, surfaces: *ShellSurfaces, tray_enabled: bool, directory: ?[]const u8, layout: geometry.Layout) !*Self {
    const self = try init.gpa.create(Self);
    errdefer init.gpa.destroy(self);
    try self.prepare(init, surfaces, tray_enabled, directory, layout);
    errdefer self.deinit();
    try picker.open(&self.state, &self.view);
    return self;
}

// Initialise in place because state and view borrow slices into this session.
fn prepare(self: *Self, init: std.process.Init, surfaces: *ShellSurfaces, tray_enabled: bool, directory: ?[]const u8, layout: geometry.Layout) !void {
    self.discovery = try desktop_files.discover(init.gpa, init.io, init.environ_map);
    self.process = init;
    self.state = .{
        .allocator = init.gpa,
        .clipboard_dir = directory,
        .restore_target = if (directory) |dir| blk: {
            const address = @import("../clipboard/restore.zig").endpoint(init, dir) catch break :blk null;
            break :blk .{ .address = address, .io = init.io };
        } else null,
        .self_pid = @intCast(std.os.linux.getpid()),
        .window_backend = navigator.backendForSession(init.environ_map.get("XDG_SESSION_DESKTOP")),
        .applications = self.discovery.list.slice(),
    };
    self.view = .{
        .surfaces = surfaces,
        .layout = layout,
        .model = &self.state,
        .applications = self.discovery.list.slice(),
        .allocator = init.gpa,
        .io = init.io,
        .home = self.discovery.home,
        .tray_enabled = tray_enabled,
    };
}

fn deinit(self: *Self) void {
    self.state.deinit();
    self.discovery.list.deinit();
}

/// Consumes the resident session even when teardown or selection fails.
pub fn finish(self: *Self, selected: picker.Action) !void {
    const allocator = self.process.gpa;
    defer allocator.destroy(self);
    defer self.deinit();
    if (try picker.finish(&self.state, &self.view, self.navigation(), selected)) |index| {
        try self.spawn(launch.Detached, index);
    }
}

fn spawn(self: *Self, comptime Process: type, index: usize) !void {
    var process: Process = .{ .io = self.process.io, .environ_map = self.process.environ_map };
    try launch.spawn(&process, &self.state.applications[index], self.discovery.terminal, self.discovery.home);
}

fn navigation(self: *const Self) navigator.CommandRunner {
    return .{ .io = self.process.io, .environ_map = self.process.environ_map };
}

/// Reads the retained notification history only on explicit picker demand.
pub fn readHistory(self: *Self) !notification.History {
    return notification.inspect(self.process.gpa, self.process.io, self.process.environ_map.get("XDG_STATE_HOME"), self.discovery.home);
}

/// Consumes one input batch and draws only when the picker requests it.
pub fn advance(self: *Self, events: *const picker.Events) !picker.Action {
    return picker.turn(&self.state, &self.view, self, self.navigation(), events);
}

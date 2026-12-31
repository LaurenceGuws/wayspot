//! An authored XDG toplevel. No layer keyboard leases or focus-loss dismissal.
const std = @import("std");
const wattle = @import("wattle_panel_window");
const render = @import("wattle_render");
const Shell = @import("runtime.zig");
const Snowman = @import("../snowman.zig");
const Snapshot = @import("snapshot.zig");
const View = @import("wayspot_view").layout;
const Presentation = @import("wayspot_view").presentation.Renderer(Shell.Action, Shell.Image);
const Preview = @import("../portal/preview.zig");
const Name = @import("../surface_name.zig");
const Self = @This();
const Window = wattle.Window;

name: Name,
spec: Shell.Toplevel,
surface: *Window.Surface,
presentation: Presentation,
view: Shell.Frame = .{},
extent: ?Window.Extent = null,
pointer: ?[2]f64 = null,
pressed: ?Presentation.Hit = null,
gap_request: ?Snowman.Gap = null,
focused: bool = false,
paint_pending: bool = true,
refresh_requested: bool = false,
screenshot: ?Preview.Raster = null,
ready_by: u64,

/// Create a genuine toplevel on the shell's existing display.
pub fn open(allocator: std.mem.Allocator, display: *Window.Display, renderer: *render.Renderer, name: Name, spec: Shell.Toplevel, now: u64) !Self {
    const surface = try Window.Surface.create(display, .{ .width = spec.width, .height = spec.height }, .{
        .toplevel = .{ .title = spec.title, .app_id = spec.app_id },
    });
    return .{
        .name = name,
        .spec = spec,
        .surface = surface,
        .presentation = .{ .allocator = allocator, .renderer = renderer },
        .ready_by = now +| 3000,
    };
}

/// Retire the exact window and its paint cache.
pub fn close(self: *Self) void {
    self.surface.destroy() catch |err| std.log.warn("window retirement: {t}", .{err});
    self.presentation.resetPainters();
    if (self.screenshot) |raster| raster.deinit();
}

/// Transfer the new screenshot into this exact window, retiring the previous pixels.
pub fn setScreenshot(self: *Self, raster: Preview.Raster) void {
    if (self.screenshot) |previous| previous.deinit();
    self.screenshot = raster;
    self.requestRefresh();
}

/// Retire actions from the old snapshot before dispatching any queued input.
pub fn requestRefresh(self: *Self) void {
    self.invalidateActions();
    self.refresh_requested = true;
}

fn compose(self: *Self, vm: *Shell.Runtime, names: []const Name, displays: ?*const Snowman.Displays) !void {
    const extent = self.extent orelse return;
    // Borrow the report only during composition. A page change may read
    // displays for the first time while another view already has the modes.
    var state: Snapshot.State = .{
        .displays = if (self.view.displays or self.view.tree.count == 0) displays else null,
        .width = extent.width,
        .height = extent.height,
        .keyboard_focused = self.focused,
        .visible_windows = names,
        .screenshot_size = if (self.screenshot) |raster| raster.original else null,
    };
    errdefer std.log.warn("Lua window view rejected: {s}", .{vm.vm.lastDiagnostic()});
    var frame = try Shell.renderView(vm, self.spec.view, state);
    if (frame.displays and state.displays == null and displays != null) {
        state.displays = displays;
        frame = try Shell.renderView(vm, self.spec.view, state);
    }
    self.paint_pending = true;
    self.view = frame;
    self.surface.invalidate();
}

fn paint(self: *Self, frame: Window.Frame) !void {
    var inputs: [View.max_nodes]Presentation.NodeInput = @splat(.{});
    for (self.view.tree.nodes[0..self.view.tree.count], inputs[0..self.view.tree.count]) |node, *input| {
        input.mask = try Shell.controlMask(node, frame.scale);
        if (self.screenshot) |raster| {
            if (node.image != null and node.image.? == .screenshot) input.pixels = .{ .bytes = raster.pixels, .width = raster.size.width, .height = raster.size.height };
        }
    }
    try self.presentation.paint(.{
        .view = &self.view.tree,
        .input = inputs[0..self.view.tree.count],
        .pointer = self.pointer,
    }, try Presentation.Frame.init(frame.pixels, .{ .width = frame.logical.width, .height = frame.logical.height }, .{ .width = frame.layout.extent.width, .height = frame.layout.extent.height }, frame.layout.stride, frame.scale));
}

fn hover(self: *Self, point: ?[2]f64) void {
    const hits = &self.presentation.painted;
    const previous = if (self.pointer) |p| hits.at(p[0], p[1]) else null;
    const next = if (point) |p| hits.at(p[0], p[1]) else null;
    self.pointer = point;
    if (!std.meta.eql(previous, next)) self.surface.invalidate();
}

// A model edit invalidates the previous frame's actions, even if a control
// reappears at identical coordinates. Hover-only repaints keep the press.
fn invalidateActions(self: *Self) void {
    self.pressed = null;
    self.paint_pending = true;
}

/// Draw and dispatch only to the exact window; false means retire this window.
pub fn turn(self: *Self, display: *Window.Display, vm: *Shell.Runtime, names: []const Name, names_changed: bool, displays: ?*const Snowman.Displays, now: u64) !bool {
    if (self.surface.closed or (self.surface.presents == 0 and now >= self.ready_by)) return false;
    var dirty = names_changed or self.refresh_requested;
    self.refresh_requested = false;
    if (self.surface.logical) |extent| {
        if (!std.meta.eql(self.extent, @as(?Window.Extent, extent))) {
            self.extent = extent;
            self.invalidateActions();
            dirty = true;
        }
    }
    for (0..64) |_| {
        const delivery = display.input.popDeliveryFor(self.surface.surface) orelse break;
        if (delivery != .input) continue;
        const event = delivery.input;
        switch (event.value) {
            .keyboard_enter, .keyboard_leave => {
                self.focused = event.value == .keyboard_enter;
                dirty = true;
            },
            .key => |key| {
                if (!self.focused or key.repeated) continue;
                const handler = self.spec.on_key orelse continue;
                var storage: [64]u8 = undefined;
                const effect = try Shell.onKey(vm, handler, .{
                    .name = @TypeOf(display.input).keyName(key.symbol, &storage) orelse "",
                    .text = if (key.pressed) key.utf8() else "",
                    .pressed = key.pressed,
                    .shift = key.modifiers.shift,
                    .control = key.modifiers.control,
                    .alt = key.modifiers.alt,
                    .logo = key.modifiers.logo,
                });
                switch (effect) {
                    .redraw => {
                        dirty = true;
                        self.invalidateActions();
                    },
                    .activate => |action| if (!self.paint_pending and action == .window_close and self.presentation.painted.contains(action)) return false,
                    else => {},
                }
            },
            .pointer_enter => |ent| self.hover(.{ ent.at.x.toDouble(), ent.at.y.toDouble() }),
            .motion => |motion| self.hover(.{ motion.at.x.toDouble(), motion.at.y.toDouble() }),
            .pointer_leave => {
                self.pressed = null;
                self.hover(null);
            },
            .axis => |axis| if (axis.axis == .vertical_scroll) {
                if (self.spec.on_scroll) |scroll| {
                    if (try Shell.onScroll(vm, scroll, axis.value.toDouble())) {
                        dirty = true;
                        self.invalidateActions();
                    }
                }
            },
            .button => |button| {
                if (button.code != 272) continue;
                if (self.paint_pending) {
                    self.pressed = null;
                    continue;
                }
                const hit = self.presentation.painted.hitAt(button.at.x.toDouble(), button.at.y.toDouble());
                if (button.pressed) {
                    self.pressed = null;
                    const target = (hit orelse continue).target;
                    switch (target) {
                        .window_move => if (event.toplevelTrigger()) |trigger|
                            self.surface.requestMove(trigger) catch |err| std.log.info("window move declined: {t}", .{err}),
                        .window_resize => |edge| if (event.toplevelTrigger()) |trigger|
                            self.surface.requestResize(trigger, resizeEdge(edge)) catch |err| std.log.info("window resize declined: {t}", .{err}),
                        .window_close, .window_action, .output_gap => self.pressed = hit,
                        else => {},
                    }
                } else {
                    const prior = self.pressed orelse continue;
                    self.pressed = null;
                    if (!std.meta.eql(prior, hit orelse continue)) continue;
                    switch (prior.target) {
                        .window_close => return false,
                        .output_gap => |change| {
                            if (!self.view.displays) continue;
                            self.gap_request = change;
                            self.invalidateActions();
                            dirty = true;
                        },
                        .window_action => |token| {
                            const handler = self.spec.on_action orelse continue;
                            if (try Shell.onAction(vm, handler, token)) {
                                dirty = true;
                                self.invalidateActions();
                            }
                        },
                        else => continue,
                    }
                }
            },
            else => {},
        }
    }
    if (dirty) try self.compose(vm, names, displays);
    switch (try self.surface.draw(self, paint)) {
        .closed => return false,
        .presented => {
            self.presentation.present();
            self.paint_pending = false;
        },
        else => {},
    }
    return true;
}

fn resizeEdge(edge: Shell.Resize) Window.ResizeEdge {
    return switch (edge) {
        .top => .top,
        .bottom => .bottom,
        .left => .left,
        .right => .right,
        .top_left => .top_left,
        .top_right => .top_right,
        .bottom_left => .bottom_left,
        .bottom_right => .bottom_right,
    };
}

const std = @import("std");
const shm = @import("ui/surface.zig");
const UiOwner = @import("ui/owner.zig");
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const clock = @import("picker/clock.zig");
const time = @import("time_c");
const linux = std.os.linux;
const shell_abi = @import("shell_composition.zig");
const Node = shell_abi.Node;
const admission = @import("shell_admission.zig");
const Generation = @import("shell_generation.zig").Generation;
const Composition = @import("shell_generation.zig").Composition;
const Properties = @import("shell_generation.zig").Properties;
const desktop = @import("shell_desktop.zig");
const navigator = @import("picker/navigator.zig");
const tray = @import("tray/host.zig");
const tray_icon = @import("tray/icon.zig");
const tray_watcher = @import("tray/watcher.zig");
const tray_menu = @import("tray/menu.zig");
const MenuViewport = @import("tray/viewport.zig").Viewport;
const Feed = @import("tray/feed.zig").Feed;
// Native geometry is the sole source used for both painting and hit testing.
// Each allocated child fits entirely inside its parent; no overlapping siblings.

const Native = struct {
    clock_bytes: [32]u8 = undefined,
    clock_len: usize = 0,
    timer: i32 = -1,
    receipt: []const u8 = "Not requested",
    picker_visible: bool = false,
    properties: Properties = .{},
    clock_updates: u32 = 0,
    collection: ?*const desktop.Desktop = null,
    tray_feed: ?*Feed = null,
    operations: navigator.Native,

    fn close(self: *Native) void {
        if (self.timer >= 0 and linux.errno(linux.close(self.timer)) != .SUCCESS) std.log.warn("panel timer close failed", .{});
        self.timer = -1;
    }
    fn configureClock(self: *Native, enabled: bool) !void {
        if (!enabled) {
            if (self.timer >= 0 and linux.errno(linux.close(self.timer)) != .SUCCESS) std.log.warn("panel timer close failed", .{});
            self.timer = -1;
            return;
        }
        if (self.timer < 0) {
            const fd = linux.timerfd_create(.REALTIME, .{ .CLOEXEC = true, .NONBLOCK = true });
            if (linux.errno(fd) != .SUCCESS) return error.TimerCreate;
            self.timer = @intCast(fd);
        }
        // zig-audit: acknowledge discard
        // reason: The initial clock is painted through the surface initial invalidation; no extra damage is required.
        _ = try self.refreshClock();
    }
    fn refreshClock(self: *Native) !bool {
        var bytes: [32]u8 = undefined;
        const epoch = time.time(null);
        if (epoch < 0) return error.ClockTimeUnavailable;
        var local: time.struct_tm = undefined;
        if (time.localtime_r(&epoch, &local) == null) return error.ClockLocalTimeUnavailable;
        const text = try clock.format(.{
            .weekday = std.math.cast(u8, local.tm_wday) orelse return error.ClockDateInvalid,
            .month = std.math.cast(u8, local.tm_mon) orelse return error.ClockDateInvalid,
            .day = std.math.cast(u8, local.tm_mday) orelse return error.ClockDateInvalid,
            .hour = std.math.cast(u8, local.tm_hour) orelse return error.ClockDateInvalid,
            .minute = std.math.cast(u8, local.tm_min) orelse return error.ClockDateInvalid,
        }, &bytes);
        const next = epoch + @divTrunc(clock.nextMinuteMilliseconds(epoch), 1000);
        const spec: linux.itimerspec = .{ .it_interval = .{ .sec = 0, .nsec = 0 }, .it_value = .{ .sec = @intCast(next), .nsec = 0 } };
        if (linux.errno(linux.timerfd_settime(self.timer, .{ .ABSTIME = true, .CANCEL_ON_SET = true }, &spec, null)) != .SUCCESS) return error.TimerArm;
        if (std.mem.eql(u8, self.clock_bytes[0..self.clock_len], text)) return false;
        @memcpy(self.clock_bytes[0..text.len], text);
        self.clock_len = text.len;
        self.clock_updates += 1;
        std.log.debug("CLOCK_UPDATE n={d} text={s}", .{ self.clock_updates, text });
        return true;
    }
    fn timerReady(self: *Native) !bool {
        var count: u64 = 0;
        const n = linux.read(self.timer, std.mem.asBytes(&count).ptr, @sizeOf(u64));
        switch (linux.errno(n)) {
            .SUCCESS => if (n != @sizeOf(u64) or count != 1) return error.TimerRead,
            .CANCELED => {},
            .AGAIN, .INTR => return false,
            else => return error.TimerRead,
        }
        return self.refreshClock();
    }
    fn label(self: *const Native, n: *const Node) ![]const u8 {
        if (n.record_slot != 0) {
            const list = self.collection orelse return error.DesktopProviderUnavailable;
            if (n.action == shell_abi.workspace_focus_action)
                return (list.workspaces.at(n.record_slot) orelse return error.WorkspaceItemUnavailable).label.slice();
            return (list.windows.at(n.record_slot) orelse return error.WindowItemUnavailable).title.slice();
        }
        return switch (n.binding) {
            0 => n.text[0..n.len],
            shell_abi.clock_binding => self.clock_bytes[0..self.clock_len],
            shell_abi.picker_receipt_binding => self.receipt,
            shell_abi.picker_visible_binding => if (self.picker_visible) "Visible" else "Hidden",
            else => self.properties.text(n.binding),
        };
    }
};

fn rgb(color: u32) render.Rgb {
    return .{ .red = @truncate(color >> 16), .green = @truncate(color >> 8), .blue = @truncate(color) };
}
fn hit(g: *const Composition, at: shm.Input.Point) ?usize {
    for (g.config.nodes[0..g.config.count], 0..) |n, i| {
        if (n.kind != 2 or !g.visible[i]) continue;
        const r = g.rects[i];
        if (at.x >= @as(f64, @floatFromInt(r.x)) and at.x < @as(f64, @floatFromInt(r.x + @as(i32, @intCast(r.width)))) and
            at.y >= @as(f64, @floatFromInt(r.y)) and at.y < @as(f64, @floatFromInt(r.y + @as(i32, @intCast(r.height))))) return i;
    }
    return null;
}
const Graphics = struct {
    allocator: std.mem.Allocator,
    renderer: ?*render.Renderer = null,
    painter: ?*ui.Painter = null,
    scale: f32 = 0,
    occurrence: u64,
    tray_revision: ?u64 = null,
    tray_textures: [tray.capacity]?render.Texture = @splat(null),
    fn close(self: *Graphics) void {
        if (self.painter) |p| p.deinit();
        if (self.renderer) |r| r.deinit();
        self.tray_revision = null;
        self.tray_textures = @splat(null);
        self.painter = null;
        self.renderer = null;
        self.scale = 0;
    }
    fn prepare(self: *Graphics, scale: f32, tray_enabled: bool) !void {
        if (self.renderer != null and self.scale == scale) return;
        self.close();
        const icon_slots: u32 = if (tray_enabled) tray.capacity else 0;
        self.renderer = try render.Renderer.init(self.allocator, .{ .limits = .{ .max_textures = ui.glyph_cache_capacity + icon_slots, .max_texture_bytes = 16 * 1024 * 1024, .max_total_texture_bytes = 16 * 1024 * 1024 + icon_slots * 256 * 256 * 4 } });
        errdefer self.close();
        self.painter = try ui.Painter.init(self.allocator, self.renderer.?, .{ .font_size = 16, .scale = scale });
        self.scale = scale;
        std.log.debug("PAINTER_CREATED occurrence={d} scale={d}", .{ self.occurrence, scale });
    }

    fn prepareTray(self: *Graphics, native: *const Native) !void {
        const feed = native.tray_feed orelse return;
        if (self.tray_revision == feed.revision) return;
        const renderer = self.renderer.?;
        for (&self.tray_textures) |*texture| {
            if (texture.*) |value| try renderer.destroyTexture(value);
            texture.* = null;
        }
        const ctx: tray_icon.Context = .{
            .allocator = self.allocator,
            .renderer = renderer,
            .io = native.operations.io,
            .home = if (native.operations.environ_map) |env| env.get("HOME") orelse "" else "",
            .side = @min(256, @max(1, @as(u32, @intFromFloat(@round(24 * self.scale))))),
        };
        for (feed.snapshot.entries[0..feed.snapshot.count], 0..) |*entry, i| {
            self.tray_textures[i] = ctx.makeTrayTexture(entry) catch |err| blk: {
                std.log.warn("panel tray texture unavailable: {t}", .{err});
                break :blk null;
            };
        }
        self.tray_revision = feed.revision;
    }
};
// Geometry staged for this exact buffer. Publish to hit testing only after
// Surface.draw confirms the transaction, not when width measurement succeeds.
const Paint = struct {
    graphics: *Graphics,
    generation: *const Composition,
    native: *const Native,
    output: []const u8,
    rects: *[shell_abi.max_nodes]render.Rect,
};
fn paint(ctx: Paint, frame: shm.Frame) !void {
    const g = ctx.generation;
    const panel = g.config.nodes[0];
    const target = try render.Target.init(frame.pixels, .{ .width_px = frame.extent.width, .height_px = frame.extent.height, .stride_bytes = frame.stride, .max_bytes = frame.pixels.len });
    const viewport = try render.Viewport.fit(target, .{ .width = panel.width, .height = panel.height });
    const scale = @min(@as(f32, @floatFromInt(frame.extent.width)) / @as(f32, @floatFromInt(panel.width)), @as(f32, @floatFromInt(frame.extent.height)) / @as(f32, @floatFromInt(panel.height)));
    var tray_enabled = false;
    for (g.config.nodes[1..g.config.count]) |n| if (n.action == shell_abi.tray_activate_action) {
        tray_enabled = true;
        break;
    };
    try ctx.graphics.prepare(scale, tray_enabled);
    const painter = ctx.graphics.painter.?;
    for (g.config.nodes[1..g.config.count], g.visible[1..g.config.count]) |n, visible| {
        if (visible and n.action == shell_abi.tray_activate_action) {
            try ctx.graphics.prepareTray(ctx.native);
            break;
        }
    }
    var measured: [shell_abi.max_nodes]u32 = @splat(0);
    var has_text_fit = false;
    for (g.config.nodes[1..g.config.count], 1..) |*n, i| {
        if (!g.visible[i] or !n.fitsText()) continue;
        measured[i] = try n.fittedWidth(try painter.width(try ctx.native.label(n)));
        has_text_fit = true;
    }
    if (has_text_fit) ctx.rects.* = try shell_abi.layoutMeasured(&g.config, &g.visible, &measured);
    const drawing = try ctx.graphics.renderer.?.begin(target, viewport);
    errdefer drawing.abort() catch |err| std.log.err("frame abort: {t}", .{err});
    try drawing.clear(rgb(panel.color));
    const root = try drawing.canvas();
    for (g.config.nodes[1..g.config.count], 1..) |*n, i| {
        if (!g.visible[i]) continue;
        const child = try root.child(ctx.rects[i]);
        const color = if (n.action == shell_abi.workspace_focus_action)
            (ctx.native.collection orelse return error.DesktopProviderUnavailable).workspaceColor(n, ctx.output)
        else
            n.color;
        try child.fill(rgb(color));
        if (n.action == shell_abi.tray_activate_action) {
            const feed = ctx.native.tray_feed orelse return error.TrayUnavailable;
            const index = n.record_slot - 1;
            if (ctx.graphics.tray_textures[index]) |texture| {
                const side = @min(24, @min(child.bounds.width, child.bounds.height));
                try child.drawTexture(texture, .{ .destination = .{
                    .x = @floatFromInt((child.bounds.width - side) / 2),
                    .y = @floatFromInt((child.bounds.height - side) / 2),
                    .width = @floatFromInt(side),
                    .height = @floatFromInt(side),
                }, .filter = .linear });
            } else {
                const title = feed.snapshot.entries[index].titleText();
                try painter.draw(child, title, rgb(n.foreground), @floatFromInt(n.inset_x), @floatFromInt(n.inset_y));
            }
        } else if (n.kind <= 2) try painter.draw(child, try ctx.native.label(n), rgb(n.foreground), @floatFromInt(n.inset_x), @floatFromInt(n.inset_y));
    }
    try drawing.end();
}
const Panel = struct {
    surface: *shm.Surface,
    occurrence: u64,
    global: u32,
    name_bytes: [96]u8,
    name_len: usize,
    composition: Composition,
    graphics: Graphics,
    revision: u32 = 0,
    presented_generation: u32 = 0,
    presented_revision: u32 = 0,
    pressed: ?u32 = null,
    pressed_button: u32 = 0,
    fn name(self: *const Panel) []const u8 {
        return self.name_bytes[0..self.name_len];
    }
    fn changed(self: *Panel) !void {
        self.revision = try std.math.add(u32, self.revision, 1);
        self.surface.invalidate();
    }
};
// Popup is a transient child of an exact panel occurrence. It owns its
// subscription and graphics, never the provider's borrowed item pixels.
const Popup = struct {
    surface: *shm.Surface,
    parent: *Panel,
    anchor: [4]i32,
    watch: tray_menu.Watch,
    menu: MenuViewport,
    graphics: Graphics,
    pressed: ?usize = null,
    presented: bool = false,
    entered: bool = false,

    fn extent(menu: *const MenuViewport) shm.Extent {
        return .{ .width = menu.widget.layout.bounds.width, .height = menu.widget.layout.bounds.height };
    }

    fn paint(self: *Popup, frame: shm.Frame) !void {
        const size = extent(&self.menu);
        const target = try render.Target.init(frame.pixels, .{ .width_px = frame.extent.width, .height_px = frame.extent.height, .stride_bytes = frame.stride, .max_bytes = frame.pixels.len });
        const viewport = try render.Viewport.fit(target, .{ .width = size.width, .height = size.height });
        const scale = @min(@as(f32, @floatFromInt(frame.extent.width)) / @as(f32, @floatFromInt(size.width)), @as(f32, @floatFromInt(frame.extent.height)) / @as(f32, @floatFromInt(size.height)));
        try self.graphics.prepare(scale, false);
        const drawing = try self.graphics.renderer.?.begin(target, viewport);
        errdefer drawing.abort() catch |err| std.log.err("popup frame abort: {t}", .{err});
        try drawing.clear(rgb(0x202830));
        const root = try drawing.canvas();
        for (self.menu.data.rows[self.menu.offset..][0..self.menu.widget.layout.count()], 0..) |*row, index| {
            try self.menu.widget.drawRow(root, self.graphics.painter.?, index, .{ .label = if (row.separator) "────────" else row.text(), .enabled = row.enabled, .submenu = row.submenu });
        }
        try drawing.end();
    }

    fn path(self: *const Popup) [:0]const u8 {
        return std.mem.sliceTo(&self.watch.path, 0);
    }

    fn replace(self: *Popup, data: tray_menu.Menu) !void {
        const previous = extent(&self.menu);
        self.menu = MenuViewport.positioned(data, 0, 0);
        self.pressed = null;
        self.presented = false;
        if (!std.meta.eql(previous, extent(&self.menu))) {
            try self.surface.resizePopup(extent(&self.menu), self.anchor);
        } else self.surface.invalidate();
    }

    fn activate(self: *Popup, index: usize) !bool {
        if (!self.presented or index >= self.menu.data.count or !self.menu.data.rows[index].enabled) return false;
        const current = try tray_menu.refresh(self.watch.destination(), self.path(), self.menu.data.parent) orelse return true;
        if (!self.menu.data.same(&current)) {
            try self.replace(current);
            return false;
        }
        const row = self.menu.data.rows[index];
        if (row.submenu) {
            const next = try tray_menu.fetch(self.watch.destination(), self.path(), row.id) orelse return false;
            try self.replace(next);
            return false;
        }
        try tray_menu.click(self.watch.destination(), self.path(), row.id);
        return true;
    }
};

const Panels = struct {
    allocator: std.mem.Allocator,
    slots: [shm.max_outputs]?*Panel = @splat(null),
    suppressed: [shm.max_outputs]?u32 = @splat(null),
    next_occurrence: u64 = 1,
    presentations: u64 = 0,
    popup: ?*Popup = null,

    fn closePopup(self: *Panels) void {
        const popup = self.popup orelse return;
        self.popup = null;
        popup.watch.deinit();
        popup.graphics.close();
        popup.surface.destroy() catch |err| std.log.warn("panel popup retirement: {t}", .{err});
        self.allocator.destroy(popup);
        std.log.debug("TRAY_POPUP_RETIRE", .{});
    }

    fn openPopup(self: *Panels, parent: *Panel, item: *const tray.Entry, rect: render.Rect) !bool {
        self.closePopup();
        if (parent.surface.display.wm_base == null) return false;
        var watch = try tray_menu.Watch.init(item.serviceName(), item.menuPath());
        var transferred = false;
        defer if (!transferred) watch.deinit();
        const data = try tray_menu.fetch(watch.destination(), item.menuPath(), 0) orelse return false;
        const menu = MenuViewport.positioned(data, 0, 0);
        const anchor: [4]i32 = .{ rect.x, rect.y, @intCast(rect.width), @intCast(rect.height) };
        const popup = try self.allocator.create(Popup);
        errdefer self.allocator.destroy(popup);
        const surface = try shm.Surface.createPopup(parent.surface, Popup.extent(&menu), anchor);
        popup.* = .{ .surface = surface, .parent = parent, .anchor = anchor, .watch = watch, .menu = menu, .graphics = .{ .allocator = self.allocator, .occurrence = parent.occurrence } };
        transferred = true;
        self.popup = popup;
        std.log.info("TRAY_POPUP_OPEN output={s} rows={d}", .{ parent.name(), data.count });
        return true;
    }

    fn tickPopup(self: *Panels) !void {
        const p = self.popup orelse return;
        if (p.surface.closed) return self.closePopup();
        switch (p.watch.advance()) {
            .none => {},
            .lost => return self.closePopup(),
            .refresh => {
                const data = tray_menu.refresh(p.watch.destination(), p.path(), p.menu.data.parent) catch |err| {
                    std.log.warn("panel popup refresh: {t}", .{err});
                    return self.closePopup();
                } orelse return self.closePopup();
                if (!p.menu.data.same(&data)) try p.replace(data);
            },
        }
        while (p.surface.display.input.popFor(p.surface.surface.?.id)) |event| {
            switch (event.value) {
                .pointer_enter, .motion => |point| {
                    p.entered = true;
                    if (p.menu.widget.hover(@floatCast(point.x), @floatCast(point.y))) p.surface.invalidate();
                },
                .pointer_leave => {
                    p.pressed = null;
                    if (p.entered) return self.closePopup();
                },
                .scroll => |rows| {
                    p.pressed = null;
                    if (p.menu.scroll(rows)) {
                        p.presented = false;
                        p.surface.invalidate();
                    }
                },
                .button => |button| {
                    if (button.code != 272) continue;
                    const row = if (p.presented) p.menu.widget.at(@floatCast(button.at.x), @floatCast(button.at.y)) else null;
                    if (button.pressed) {
                        p.pressed = if (row) |i| p.menu.offset + i else null;
                    } else {
                        const pressed = p.pressed;
                        p.pressed = null;
                        if (row) |i| if (pressed != null and pressed.? == p.menu.offset + i) {
                            if (p.activate(pressed.?) catch |err| {
                                std.log.warn("panel menu action: {t}", .{err});
                                return self.closePopup();
                            }) return self.closePopup();
                        };
                    }
                },
                else => {},
            }
        }
        if (try p.surface.draw(p, Popup.paint) == .presented) {
            p.presented = true;
            std.log.debug("TRAY_POPUP_PRESENT rows={d} offset={d}", .{ p.menu.data.count, p.menu.offset });
        }
    }

    fn retire(self: *Panels, i: usize) !void {
        const p = self.slots[i] orelse return;
        if (self.popup) |popup| if (popup.parent == p) self.closePopup();
        std.log.info("PANEL_RETIRE output={s} global={d} occurrence={d} surface_id={d}", .{ p.name(), p.global, p.occurrence, @backingInt(p.surface.surface.?.id) });
        self.slots[i] = null;
        defer self.allocator.destroy(p);
        p.graphics.close();
        try p.surface.destroy();
    }
    fn close(self: *Panels) void {
        for (0..self.slots.len) |i| self.retire(i) catch |err| std.log.err("panel retirement: {t}", .{err});
    }
    fn reconcile(self: *Panels, display: *shm.Display, g: *const Generation, native: *const Native) !void {
        for (display.outputs, 0..) |out, i| {
            if (self.suppressed[i] != null and (out == null or out.?.global != self.suppressed[i].?)) self.suppressed[i] = null;
            if (self.slots[i]) |p| {
                if (out == null or out.?.global != p.global or g.select(p.name()) == null) {
                    try self.retire(i);
                } else if (p.surface.closed) {
                    // A compositor-closed role is not a retry trigger. Wait for
                    // a new registry occurrence rather than remapping in a loop.
                    self.suppressed[i] = p.global;
                    try self.retire(i);
                }
            }
            if (self.slots[i] != null) continue;
            const output = out orelse continue;
            if (!output.ready or self.suppressed[i] == output.global) continue;
            const selected = g.select(output.name()) orelse continue;
            var composition = g.instantiate(selected);
            composition.window_count = if (native.collection) |list| list.windows.count else 0;
            composition.workspace_count = if (native.collection) |list| list.workspaces.count else 0;
            composition.tray_count = if (native.tray_feed) |feed| feed.snapshot.count else 0;
            // zig-audit: acknowledge discard
            // reason: The initial surface already needs presentation; only its admitted visible geometry matters.
            _ = try composition.refresh(&native.properties);
            const p = try self.allocator.create(Panel);
            errdefer self.allocator.destroy(p);
            const surface = try shm.Surface.create(display, .panel, composition.extent(), output.object);
            p.* = .{
                .surface = surface,
                .occurrence = self.next_occurrence,
                .global = output.global,
                .name_bytes = output.name_bytes,
                .name_len = output.name_len,
                .composition = composition,
                .graphics = .{ .allocator = self.allocator, .occurrence = self.next_occurrence },
            };
            self.next_occurrence += 1;
            self.slots[i] = p;
            std.log.info("PANEL_CREATE output={s} global={d} occurrence={d} surface_id={d}", .{ p.name(), p.global, p.occurrence, @backingInt(surface.surface.?.id) });
        }
    }
    fn binds(self: *const Panels, binding: u32) bool {
        for (self.slots) |slot| if (slot) |p| {
            if (p.composition.binds(binding)) return true;
        };
        return false;
    }
    fn invalidateBinding(self: *Panels, binding: u32) !void {
        for (self.slots) |slot| if (slot) |p| {
            if (p.composition.binds(binding)) try p.changed();
        };
    }
    fn propertyChanged(self: *Panels, binding: u32, properties: *const Properties) !void {
        for (self.slots) |slot| if (slot) |p| {
            const label_changed = p.composition.binds(binding);
            const structure_changed = p.composition.watches(binding) and try p.composition.refresh(properties);
            if (structure_changed) p.pressed = null;
            if (label_changed or structure_changed) try p.changed();
        };
    }
    fn desktopChanged(self: *Panels, old: *const desktop.Desktop, next: *const desktop.Desktop, properties: *const Properties) !void {
        for (self.slots) |slot| if (slot) |p| {
            var changed = false;
            for (p.composition.config.nodes[0..p.composition.config.count], p.composition.visible[0..p.composition.config.count]) |n, visible| {
                if (!visible or n.record_slot == 0 or n.action == shell_abi.tray_activate_action) continue;
                if (n.action == shell_abi.workspace_focus_action) {
                    if (!old.sameWorkspaceAt(next, &n, p.name())) changed = true;
                } else if (!old.windows.sameAt(&next.windows, n.record_slot)) changed = true;
            }
            p.composition.window_count = next.windows.count;
            p.composition.workspace_count = next.workspaces.count;
            const reflow = try p.composition.refresh(properties);
            if (changed or reflow) {
                // The record identity, rather than a displayed position, owns
                // a click. Any changed visible projection cancels old presses.
                p.pressed = null;
                try p.changed();
            }
        };
    }

    fn trayChanged(self: *Panels, feed: *const Feed, properties: *const Properties, changed: bool, disarm: bool) !void {
        if (disarm or changed) self.closePopup();
        for (self.slots) |slot| if (slot) |p| {
            var subscribed = false;
            for (p.composition.config.nodes[0..p.composition.config.count]) |n| {
                if (n.action == shell_abi.tray_activate_action) {
                    subscribed = true;
                    if (disarm and p.pressed == n.key) p.pressed = null;
                }
            }
            if (!subscribed or !changed) continue;
            p.composition.tray_count = feed.snapshot.count;
            // zig-audit: acknowledge discard
            // reason: Changed tray pixels or membership require damage regardless of layout result.
            _ = try p.composition.refresh(properties);
            p.pressed = null;
            try p.changed();
            // Retire old icon textures even if the collection becomes empty.
            if (p.graphics.renderer != null) {
                for (&p.graphics.tray_textures) |*texture| {
                    if (texture.*) |value| try p.graphics.renderer.?.destroyTexture(value);
                    texture.* = null;
                }
                p.graphics.tray_revision = null;
            }
        };
    }

    fn drain(self: *Panels, display: *shm.Display, g: *const Generation, native: *Native, generation: u32) !bool {
        var summon = false;
        for (self.slots) |slot| {
            const p = slot orelse continue;
            while (display.input.popFor(p.surface.surface.?.id)) |event| {
                switch (event.value) {
                    .pointer_leave => {
                        p.pressed = null;
                        if (self.popup) |popup| {
                            if (popup.parent == p and !popup.entered and display.input.pointer_focus != popup.surface.surface.?.id) self.closePopup();
                        }
                    },
                    .button => |button| {
                        if (button.code != 272 and button.code != 273 and button.code != 274) continue;
                        const selected = if (p.presented_generation == generation and p.presented_revision == p.revision) hit(&p.composition, button.at) else null;
                        if (button.pressed) {
                            self.closePopup();
                            p.pressed = null;
                            if (selected) |i| {
                                const node = p.composition.config.nodes[i];
                                if (node.action == shell_abi.tray_activate_action) {
                                    if (native.tray_feed) |feed| if (feed.current) {
                                        p.pressed = node.key;
                                    };
                                } else if (button.code == 272) p.pressed = node.key;
                            }
                            p.pressed_button = button.code;
                            continue;
                        }
                        const previous = p.pressed;
                        p.pressed = null;
                        if (previous == null or selected == null or p.pressed_button != button.code) continue;
                        const i = selected.?;
                        const n = &p.composition.config.nodes[i];
                        if (previous.? != n.key) continue;
                        if (n.action == shell_abi.tray_activate_action) {
                            const feed = native.tray_feed orelse continue;
                            if (!feed.current) continue;
                            const code: u8 = switch (button.code) {
                                272 => 1,
                                273 => 3,
                                274 => 2,
                                else => continue,
                            };
                            const item = &feed.snapshot.entries[n.record_slot - 1];
                            if ((code == 3 or item.item_is_menu) and item.menu_len != 0 and !native.picker_visible) {
                                if (self.openPopup(p, item, p.composition.rects[i]) catch |err| blk: {
                                    std.log.warn("panel menu unavailable: {t}", .{err});
                                    break :blk false;
                                }) continue;
                            }
                            feed.snapshot.activate(n.record_slot - 1, @intFromFloat(button.at.x), @intFromFloat(button.at.y), code) catch |err| {
                                std.log.warn("panel tray activation failed: {t}", .{err});
                            };
                            continue;
                        }
                        if (button.code != 272) continue;
                        if (n.action == 2) {
                            summon = true;
                            continue;
                        }
                        if (n.action == shell_abi.window_focus_action) {
                            const list = native.collection orelse continue;
                            const record = list.windows.at(n.record_slot) orelse continue;
                            navigator.focus(native.operations, self.allocator, .snowman, record.id.slice(), list.windows.incarnation) catch |err| {
                                std.log.warn("panel window focus failed: {t}", .{err});
                                continue;
                            };
                            continue;
                        }
                        if (n.action == shell_abi.workspace_focus_action) {
                            const list = native.collection orelse continue;
                            const record = list.workspaces.at(n.record_slot) orelse continue;
                            navigator.focusWorkspace(native.operations, self.allocator, record.label.slice(), list.windows.incarnation) catch |err| {
                                std.log.warn("panel workspace focus failed: {t}", .{err});
                                continue;
                            };
                            continue;
                        }
                        if (n.action == shell_abi.adjust_action) {
                            const altered = try native.properties.adjust(n.adjust_binding, n.delta);
                            if (altered) try self.propertyChanged(n.adjust_binding, &native.properties);
                            std.log.info("PROPERTY_UPDATE binding={d} changed={} value={s}", .{ n.adjust_binding, altered, try native.properties.text(n.adjust_binding) });
                            continue;
                        }
                        const next = std.math.add(u32, p.composition.counts[i], 1) catch {
                            std.log.warn("panel action count exhausted", .{});
                            continue;
                        };
                        const result = admission.action(g.lua.?, n.handler, next) catch |err| {
                            std.log.info("ACTION_REFUSED output={s} generation={d} reason={t}", .{ p.name(), generation, err });
                            continue;
                        };
                        if (!std.unicode.utf8ValidateSlice(result.text[0..result.len])) {
                            std.log.info("ACTION_REFUSED output={s} generation={d}", .{ p.name(), generation });
                            continue;
                        }
                        p.composition.counts[i] = next;
                        n.color = result.color;
                        n.len = result.len;
                        n.text = result.text;
                        try p.changed();
                        std.log.info("ACTION_PASS output={s} occurrence={d} generation={d} key={d} count={d}", .{ p.name(), p.occurrence, generation, n.key, next });
                    },
                    else => {},
                }
            }
        }
        return summon;
    }
    fn draw(self: *Panels, g: *const Generation, native: *const Native, generation: u32) !void {
        for (self.slots) |slot| if (slot) |p| {
            var rects = p.composition.rects;
            const result = try p.surface.draw(Paint{ .graphics = &p.graphics, .generation = &p.composition, .native = native, .output = p.name(), .rects = &rects }, paint);
            if (result == .presented) {
                if (!std.meta.eql(p.composition.rects, rects)) {
                    p.pressed = null;
                    p.composition.rects = rects;
                }
                self.presentations +|= 1;
                p.presented_generation = generation;
                p.presented_revision = p.revision;
                std.log.debug("PRESENT output={s} occurrence={d} generation={d} revision={d} scale={d} lua_bytes={d} surface_id={d}", .{ p.name(), p.occurrence, generation, p.revision, p.surface.scale_120, g.liveBytes(), @backingInt(p.surface.surface.?.id) });
            }
        };
    }
};

/// The actual resident owns the poll loop and dispatches the typed summon effect.
pub const Host = struct {
    owner: *UiOwner,
    display: *shm.Display,
    panels: Panels,
    native: Native,
    watch: ?*desktop.Watch = null,
    desktop_state: []const u8 = "disabled",
    window_enabled: bool = false,
    workspace_enabled: bool = false,

    /// Acquire the panel registry lease on the resident's shared display.
    pub fn init(owner: *UiOwner, process: std.process.Init, generation: *const Generation, now: u64) !Host {
        const properties = try Properties.init(generation.properties);
        var self: Host = .{
            .owner = owner,
            .display = try owner.acquirePanels(process.gpa, process.io),
            .panels = .{ .allocator = process.gpa },
            .native = .{ .properties = properties, .operations = .{ .io = process.io, .environ_map = process.environ_map } },
        };
        errdefer owner.releasePanels();
        if (generation.tray_limit != 0) {
            const feed = try process.gpa.create(Feed);
            errdefer process.gpa.destroy(feed);
            feed.* = try Feed.init(generation.tray_limit);
            self.native.tray_feed = feed;
        }
        self.window_enabled = generation.window_limit != 0;
        self.workspace_enabled = generation.workspace_limit != 0;
        if (self.window_enabled or self.workspace_enabled) {
            self.desktop_state = "failed";
            self.watch = self.openDesktop(process, generation.window_limit, generation.workspace_limit, now) catch |err| blk: {
                std.log.warn("shell desktop provider unavailable until restart: {t}", .{err});
                break :blk null;
            };
            if (self.watch) |watch| {
                self.native.collection = &watch.current;
                self.desktop_state = "waiting";
            }
        }
        return self;
    }

    fn openDesktop(self: *Host, process: std.process.Init, limit: usize, workspace_limit: usize, now: u64) !*desktop.Watch {
        const watch = try self.panels.allocator.create(desktop.Watch);
        errdefer self.panels.allocator.destroy(watch);
        watch.* = try desktop.Watch.open(process, self.display.fd(), limit, workspace_limit, now);
        return watch;
    }

    fn closeDesktop(self: *Host) void {
        if (self.watch) |watch| {
            watch.close();
            self.panels.allocator.destroy(watch);
        }
        self.watch = null;
        self.native.collection = null;
    }

    fn failDesktop(self: *Host) !void {
        if (self.watch) |watch| {
            const empty: desktop.Desktop = .{};
            try self.panels.desktopChanged(&watch.current, &empty, &self.native.properties);
        }
        self.closeDesktop();
        self.desktop_state = "failed";
    }

    /// The provider is optional; only an admitted desktop collection owns a socket.
    pub fn desktopFd(self: *const Host) i32 {
        return if (self.watch) |watch| watch.fd else -1;
    }

    /// Initial snapshot has a bounded deadline, then the fd sleeps indefinitely.
    pub fn desktopDeadline(self: *const Host) ?u64 {
        return if (self.watch) |watch| watch.deadline else null;
    }

    /// Read one ready native snapshot, contain provider errors independently.
    pub fn desktopReady(self: *Host, events: i16) !void {
        const watch = self.watch orelse return;
        if (events & (std.posix.POLL.HUP | std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0) {
            std.log.warn("shell desktop provider disconnected", .{});
            return self.failDesktop();
        }
        if (events & std.posix.POLL.IN == 0) return;
        const next = watch.receive(self.panels.allocator) catch |err| {
            std.log.warn("shell desktop provider refused snapshot: {t}", .{err});
            return self.failDesktop();
        } orelse return;
        try self.panels.desktopChanged(&watch.current, &next, &self.native.properties);
        watch.current = next;
        watch.deadline = null;
        self.desktop_state = "active";
    }

    /// The admitted visible prefix of the authoritative current list.
    pub fn windowCount(self: *const Host) usize {
        return if (self.watch) |watch| watch.current.windows.count else 0;
    }

    /// The same provider also exposes the bounded workspace prefix.
    pub fn workspaceCount(self: *const Host) usize {
        return if (self.watch) |watch| watch.current.workspaces.count else 0;
    }

    /// Registered tray projection uses the resident's existing watcher.
    pub fn syncTray(self: *Host, service: *const tray_watcher.Watcher) !void {
        const feed = self.native.tray_feed orelse return;
        const disarm = feed.seen_revision != service.revision;
        const changed = feed.advance(service);
        if (changed or disarm) try self.panels.trayChanged(feed, &self.native.properties, changed, disarm);
    }

    /// Borrow the open panel menu descriptor or -1 when closed.
    pub fn menuFd(self: *const Host) i32 {
        return if (self.panels.popup) |popup| popup.watch.fd else -1;
    }

    /// Borrow the completion descriptor only when the tray is declared.
    pub fn trayFd(self: *const Host) i32 {
        return if (self.native.tray_feed) |feed| feed.fd else -1;
    }

    /// Current admitted active tray item count.
    pub fn trayCount(self: *const Host) usize {
        return if (self.native.tray_feed) |feed| feed.snapshot.count else 0;
    }

    /// Observed native provider state, distinct from watcher registration count.
    pub fn trayState(self: *const Host) []const u8 {
        return if (self.native.tray_feed) |feed| feed.state else "disabled";
    }

    /// Retire panel surfaces, timer and registry lease in ownership order.
    pub fn deinit(self: *Host) void {
        self.closeDesktop();
        self.native.close();
        self.panels.close();
        if (self.native.tray_feed) |feed| {
            feed.deinit();
            self.panels.allocator.destroy(feed);
            self.native.tray_feed = null;
        }
        self.owner.releasePanels();
    }

    /// Reconcile output roles, consume panel-local input and paint admitted damage.
    pub fn tick(self: *Host, generation: *const Generation, picker_visible: bool, now: u64) !bool {
        if (self.desktopDeadline()) |deadline| if (now >= deadline) {
            std.log.warn("shell desktop provider initial snapshot timed out", .{});
            try self.failDesktop();
        };
        if (self.native.picker_visible != picker_visible) {
            self.native.picker_visible = picker_visible;
            try self.panels.invalidateBinding(shell_abi.picker_visible_binding);
        }
        try self.panels.reconcile(self.display, generation, &self.native);
        if (picker_visible) self.panels.closePopup();
        const summon = try self.panels.drain(self.display, generation, &self.native, 1);
        if (summon) self.panels.closePopup();
        self.panels.tickPopup() catch |err| {
            std.log.warn("panel popup failed: {t}", .{err});
            self.panels.closePopup();
            if (self.display.failed) return err;
        };
        // Conditional membership can change subscriptions during input drain.
        const wants_clock = self.panels.binds(shell_abi.clock_binding);
        if (wants_clock != (self.native.timer >= 0)) {
            try self.native.configureClock(wants_clock);
            std.log.info("CLOCK_SUBSCRIPTION enabled={}", .{wants_clock});
        }
        try self.panels.draw(generation, &self.native, 1);
        return summon;
    }

    /// Bind the actual native picker receipt into affected panels.
    pub fn completePicker(self: *Host, accepted: bool, enabled: bool) !void {
        const text = if (accepted) "Summon accepted" else if (!enabled) "Picker disabled" else "Picker unavailable";
        if (!std.mem.eql(u8, self.native.receipt, text)) {
            self.native.receipt = text;
            try self.panels.invalidateBinding(shell_abi.picker_receipt_binding);
        }
        std.log.info("PANEL_PICKER_RECEIPT accepted={} enabled={}", .{ accepted, enabled });
    }

    /// Borrow the shared clock descriptor or -1 when no panel subscribes.
    pub fn clockFd(self: *const Host) i32 {
        return self.native.timer;
    }

    /// Refresh the shared clock and invalidate only its subscribers.
    pub fn clockReady(self: *Host) !void {
        if (try self.native.timerReady()) try self.panels.invalidateBinding(shell_abi.clock_binding);
    }

    /// Cumulative actual panel presentations for the current host lifetime.
    pub fn presentations(self: *const Host) u64 {
        return self.panels.presentations;
    }

    /// Number of currently owned panel occurrences.
    pub fn count(self: *const Host) usize {
        var n: usize = 0;
        for (self.panels.slots) |slot| if (slot != null) {
            n += 1;
        };
        return n;
    }
};

test "hidden controls are not hit and trailing button reflows into the visible slot" {
    const source =
        \\return Shell{properties={{name='n',initial=0,min=0,max=1}},panels={
        \\ Panel{id=1,width=240,height=40,padding=2,gap=2,color=0,children={
        \\  Button{id=2,width=80,height=30,color=0,text='Hidden',when={property='n',equals=1},adjust={property='n',delta=-1}},
        \\  Button{id=3,width=80,height=30,color=0,text='Show',adjust={property='n',delta=1}}
        \\ }}}}
    ;
    var generation = try Generation.fromSource(std.testing.allocator, source);
    defer generation.close();
    var properties = try Properties.init(generation.properties);
    var c = generation.instantiate(0);
    try std.testing.expect(try c.refresh(&properties));
    try std.testing.expectEqual(@as(?usize, 2), hit(&c, .{ .x = 20, .y = 10 }));
    try std.testing.expectEqual(@as(?usize, null), hit(&c, .{ .x = 100, .y = 10 }));
    try std.testing.expect(try properties.adjust(shell_abi.property_base, 1));
    try std.testing.expect(try c.refresh(&properties));
    try std.testing.expectEqual(@as(?usize, 1), hit(&c, .{ .x = 20, .y = 10 }));
    try std.testing.expectEqual(@as(?usize, 2), hit(&c, .{ .x = 100, .y = 10 }));
    try std.testing.expectEqual(@as(?usize, null), hit(&c, .{ .x = 82, .y = 10 }));
}

test "text fit uses native Wattle shaped advance at the painting density" {
    const source = "return Shell{panels={Panel{id=1,width=240,height=40,padding=0,gap=4,color=0,children={Label{id=2,width='fit',max_width=100,height=30,color=0,text='iiii'},Label{id=3,width='fit',max_width=100,height=30,color=0,text='WWWW'}}}}}";
    var generation = try Generation.fromSource(std.testing.allocator, source);
    defer generation.close();
    const c = generation.instantiate(0);
    var graphics: Graphics = .{ .allocator = std.testing.allocator, .occurrence = 1 };
    defer graphics.close();
    for ([_]f32{ 1, 1.5, 1.75 }) |density| {
        try graphics.prepare(density, false);
        const painter = graphics.painter.?;
        const narrow = try c.config.nodes[1].fittedWidth(try painter.width("iiii"));
        const wide = try c.config.nodes[2].fittedWidth(try painter.width("WWWW"));
        try std.testing.expect(wide > narrow + 20 and wide <= 100);
        const capped = try c.config.nodes[2].fittedWidth(try painter.width("WWWWWWWWWWWWWWWWWWWW"));
        try std.testing.expectEqual(@as(u32, 100), capped);
        const combining = try c.config.nodes[2].fittedWidth(try painter.width("Cafe\u{301}"));
        try std.testing.expect(combining >= 24 and combining <= 100);
    }
}

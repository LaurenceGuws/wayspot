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
const Action = shell_abi.Action;
const shell_action = shell_abi.shell_action;
const Generation = @import("shell_generation.zig").Generation;
const Composition = @import("shell_generation.zig").Composition;
// Native geometry is the sole source used for both painting and hit testing.
// Each fixed-size child fits entirely inside its parent; no overlapping siblings.

const Native = struct {
    clock_bytes: [32]u8 = undefined,
    clock_len: usize = 0,
    timer: i32 = -1,
    receipt: []const u8 = "Not requested",
    clock_updates: u32 = 0,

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
        return switch (n.binding) {
            0 => n.text[0..n.len],
            1 => self.clock_bytes[0..self.clock_len],
            2 => self.receipt,
            else => error.InvalidPanelBinding,
        };
    }
};

fn rgb(color: u32) render.Rgb {
    return .{ .red = @truncate(color >> 16), .green = @truncate(color >> 8), .blue = @truncate(color) };
}
fn hit(g: *const Composition, at: shm.Input.Point) ?usize {
    for (g.config.nodes[0..g.config.count], 0..) |n, i| {
        if (n.kind != 2) continue;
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
    fn close(self: *Graphics) void {
        if (self.painter) |p| p.deinit();
        if (self.renderer) |r| r.deinit();
        self.painter = null;
        self.renderer = null;
        self.scale = 0;
    }
    fn prepare(self: *Graphics, scale: f32) !void {
        if (self.renderer != null and self.scale == scale) return;
        self.close();
        self.renderer = try render.Renderer.init(self.allocator, .{ .limits = .{ .max_textures = ui.glyph_cache_capacity, .max_texture_bytes = 16 * 1024 * 1024, .max_total_texture_bytes = 16 * 1024 * 1024 } });
        errdefer self.close();
        self.painter = try ui.Painter.init(self.allocator, self.renderer.?, .{ .font_size = 16, .scale = scale });
        self.scale = scale;
        std.log.debug("PAINTER_CREATED occurrence={d} scale={d}", .{ self.occurrence, scale });
    }
};
const Paint = struct { graphics: *Graphics, generation: *const Composition, native: *const Native };
fn paint(ctx: Paint, frame: shm.Frame) !void {
    const g = ctx.generation;
    const panel = g.config.nodes[0];
    const target = try render.Target.init(frame.pixels, .{ .width_px = frame.extent.width, .height_px = frame.extent.height, .stride_bytes = frame.stride, .max_bytes = frame.pixels.len });
    const viewport = try render.Viewport.fit(target, .{ .width = panel.width, .height = panel.height });
    const scale = @min(@as(f32, @floatFromInt(frame.extent.width)) / @as(f32, @floatFromInt(panel.width)), @as(f32, @floatFromInt(frame.extent.height)) / @as(f32, @floatFromInt(panel.height)));
    try ctx.graphics.prepare(scale);
    const drawing = try ctx.graphics.renderer.?.begin(target, viewport);
    errdefer drawing.abort() catch |err| std.log.err("frame abort: {t}", .{err});
    try drawing.clear(rgb(panel.color));
    const root = try drawing.canvas();
    for (g.config.nodes[1..g.config.count], 1..) |*n, i| {
        const child = try root.child(g.rects[i]);
        try child.fill(rgb(n.color));
        if (n.kind <= 2) try ctx.graphics.painter.?.draw(child, try ctx.native.label(n), rgb(n.foreground), @floatFromInt(n.inset_x), @floatFromInt(n.inset_y));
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
    fn name(self: *const Panel) []const u8 {
        return self.name_bytes[0..self.name_len];
    }
    fn changed(self: *Panel) !void {
        self.revision = try std.math.add(u32, self.revision, 1);
        self.surface.invalidate();
    }
};
const Panels = struct {
    allocator: std.mem.Allocator,
    slots: [shm.max_outputs]?*Panel = @splat(null),
    suppressed: [shm.max_outputs]?u32 = @splat(null),
    next_occurrence: u64 = 1,

    fn retire(self: *Panels, i: usize) !void {
        const p = self.slots[i] orelse return;
        std.log.info("PANEL_RETIRE output={s} global={d} occurrence={d} surface_id={d}", .{ p.name(), p.global, p.occurrence, @backingInt(p.surface.surface.?.id) });
        self.slots[i] = null;
        defer self.allocator.destroy(p);
        p.graphics.close();
        try p.surface.destroy();
    }
    fn close(self: *Panels) void {
        for (0..self.slots.len) |i| self.retire(i) catch |err| std.log.err("panel retirement: {t}", .{err});
    }
    fn reconcile(self: *Panels, display: *shm.Display, g: *const Generation) !void {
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
            const composition = g.instantiate(selected);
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
    fn drain(self: *Panels, display: *shm.Display, g: *const Generation, generation: u32) !bool {
        var summon = false;
        for (self.slots) |slot| {
            const p = slot orelse continue;
            while (display.input.popFor(p.surface.surface.?.id)) |event| {
                switch (event.value) {
                    .pointer_leave => p.pressed = null,
                    .button => |button| {
                        if (button.code != 272) continue;
                        const selected = if (p.presented_generation == generation and p.presented_revision == p.revision) hit(&p.composition, button.at) else null;
                        if (button.pressed) {
                            p.pressed = if (selected) |i| p.composition.config.nodes[i].key else null;
                            continue;
                        }
                        const previous = p.pressed;
                        p.pressed = null;
                        if (previous == null or selected == null) continue;
                        const i = selected.?;
                        const n = &p.composition.config.nodes[i];
                        if (previous.? != n.key) continue;
                        if (n.action == 2) {
                            summon = true;
                            continue;
                        }
                        const next = std.math.add(u32, p.composition.counts[i], 1) catch {
                            std.log.warn("panel action count exhausted", .{});
                            continue;
                        };
                        var result: Action = undefined;
                        if (shell_action(g.lua.?, n.handler, next, &result) == 0 or !std.unicode.utf8ValidateSlice(result.text[0..result.len])) {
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
            const result = try p.surface.draw(Paint{ .graphics = &p.graphics, .generation = &p.composition, .native = native }, paint);
            if (result == .presented) {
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
    native: Native = .{},

    /// Acquire the panel registry lease on the resident's shared display.
    pub fn init(owner: *UiOwner, process: std.process.Init) !Host {
        return .{ .owner = owner, .display = try owner.acquirePanels(process.gpa, process.io), .panels = .{ .allocator = process.gpa } };
    }

    /// Retire panel surfaces, timer and registry lease in ownership order.
    pub fn deinit(self: *Host) void {
        self.native.close();
        self.panels.close();
        self.owner.releasePanels();
    }

    /// Reconcile output roles, consume panel-local input and paint admitted damage.
    pub fn tick(self: *Host, generation: *const Generation) !bool {
        try self.panels.reconcile(self.display, generation);
        const wants_clock = self.panels.binds(1);
        if (wants_clock != (self.native.timer >= 0)) {
            try self.native.configureClock(wants_clock);
            std.log.info("CLOCK_SUBSCRIPTION enabled={}", .{wants_clock});
        }
        const summon = try self.panels.drain(self.display, generation, 1);
        try self.panels.draw(generation, &self.native, 1);
        return summon;
    }

    /// Bind the actual native picker receipt into affected panels.
    pub fn completePicker(self: *Host, accepted: bool, enabled: bool) !void {
        self.native.receipt = if (accepted) "Summon accepted" else if (!enabled) "Picker disabled" else "Picker unavailable";
        try self.panels.invalidateBinding(2);
        std.log.info("PANEL_PICKER_RECEIPT accepted={} enabled={}", .{ accepted, enabled });
    }

    /// Borrow the shared clock descriptor or -1 when no panel subscribes.
    pub fn clockFd(self: *const Host) i32 {
        return self.native.timer;
    }

    /// Refresh the shared clock and invalidate only its subscribers.
    pub fn clockReady(self: *Host) !void {
        if (try self.native.timerReady()) try self.panels.invalidateBinding(1);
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

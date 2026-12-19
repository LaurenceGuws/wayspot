//! Presents one Lua-authored layer and dispatches actions from painted hit targets. The display owns buffers and input; Snowman owns focus.
const std = @import("std");
const wattle = @import("wattle_panel_window");
const Window = wattle.Window;
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const Snowman = @import("snowman.zig");
const posix = std.posix;
const Self = @This();

const Shell = @import("shell.zig");

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const Hit = struct { bounds: render.Rect, target: Snowman.Target };
fn hitContains(b: render.Rect, x: f64, y: f64) bool {
    return x >= @as(f64, @floatFromInt(b.x)) and x < @as(f64, @floatFromInt(@as(i64, b.x) + b.width)) and
        y >= @as(f64, @floatFromInt(b.y)) and y < @as(f64, @floatFromInt(@as(i64, b.y) + b.height));
}

const Hits = struct {
    items: [64]Hit = undefined,
    count: usize = 0,

    fn at(self: *const Hits, x: f64, y: f64) ?Snowman.Target {
        for (self.items[0..self.count]) |hit| {
            const b = hit.bounds;
            if (hitContains(b, x, y)) return hit.target;
        }
        return null;
    }

    fn add(self: *Hits, bounds: render.Rect, target: ?Snowman.Target) void {
        const id = target orelse return;
        if (self.count == self.items.len) return;
        self.items[self.count] = .{ .bounds = bounds, .target = id };
        self.count += 1;
    }
};

allocator: std.mem.Allocator,
config: Shell.Layer,
vm: *Shell.Runtime,
view: Shell.Frame = .{},
domain: wattle.Domain,
display: *Window.Display = undefined,
surface: ?*Window.Surface = null,
renderer: *render.Renderer,
painter: ?*ui.Painter = null,
scale: u32 = 0,
output: [96]u8 = undefined,
output_len: usize = 0,
endpoint: ?Snowman.Endpoint = null,
watch: i32 = -1,
receipt: i32 = -1,
deadline: ?u64 = null,
startup_deadline: ?u64,
snapshot: ?Snowman.Snapshot = null,
staged: Hits = .{},
painted: Hits = .{},
pressed: ?Snowman.Target = null,
pointer: ?[2]f64 = null,

/// Start private panel discovery without claiming any desktop services.
pub fn open(init: std.process.Init, vm: *Shell.Runtime, config: Shell.Layer, now: u64) !*Self {
    const self = try init.gpa.create(Self);
    errdefer init.gpa.destroy(self);
    const renderer = try render.Renderer.init(init.gpa, .{ .limits = .{
        .max_textures = ui.glyph_cache_capacity,
        .max_texture_bytes = 16 * 1024 * 1024,
        .max_total_texture_bytes = 16 * 1024 * 1024,
    } });
    errdefer renderer.deinit();
    self.* = .{ .allocator = init.gpa, .config = config, .vm = vm, .domain = wattle.Domain.init(1), .renderer = renderer, .startup_deadline = now + 3000 };
    self.display = try Window.Display.open(init.gpa, &self.domain, init.environ_map, .{
        .surfaces = 1,
        .buffers_per_surface = 3,
        .max_side = 8192,
        .max_buffer_bytes = 16 * 1024 * 1024,
        .mapped_bytes = 48 * 1024 * 1024,
        .seat_name = "seat0",
        .compose_locale = "C.UTF-8",
    });
    return self;
}

/// Retire the panel, its watch, and local graphics resources.
pub fn close(self: *Self) void {
    Snowman.close(self.watch);
    Snowman.close(self.receipt);
    if (self.surface) |surface| surface.destroy() catch |err| std.log.warn("layer surface retirement: {t}", .{err});
    self.display.destroy() catch |err| std.log.warn("layer display retirement: {t}", .{err});
    self.domain.deinit() catch |err| std.log.warn("layer domain retirement: {t}", .{err});
    if (self.painter) |painter| painter.deinit();
    self.renderer.deinit();
    self.allocator.destroy(self);
}

/// Whether Wattle has submitted a frame for this panel.
pub fn hasPresented(self: *const Self) bool {
    const surface = self.surface orelse return false;
    return surface.presents != 0;
}

/// Borrow a poll descriptor without retaining a prepared read.
pub fn displayPoll(self: *Self) !posix.pollfd {
    const interest = try self.display.interest();
    try self.display.cancel(interest);
    return interest.poll;
}

/// Pass the resident's exact readiness to Wattle.
pub fn advanceDisplay(self: *Self, revents: i16) !void {
    var interest = try self.display.interest();
    interest.poll.revents = revents;
    try self.display.advance(interest);
}

/// Adopt a changed desktop snapshot and request a repaint.
pub fn observe(self: *Self) !void {
    const current = (try Snowman.read(self.watch, self.allocator, self.output[0..self.output_len])) orelse return;
    if (self.snapshot) |*previous| {
        const prior: *const Snowman.Snapshot = previous;
        if (!std.mem.eql(u8, &prior.incarnation, &current.incarnation)) return error.DesktopIncarnationChanged;
        if (prior.workspace == current.workspace and prior.focused == current.focused and
            std.meta.eql(prior.workspaces[0..prior.workspace_count], current.workspaces[0..current.workspace_count]) and
            std.meta.eql(prior.windows[0..prior.window_count], current.windows[0..current.window_count])) return;
    }
    self.snapshot = current;
    self.refreshView();
}

fn refreshView(self: *Self) void {
    // An invalid view leaves the last painted geometry intact.
    self.view = Shell.renderFrame(self.vm, self.config, if (self.snapshot) |*value| value else null) catch |err| {
        std.log.warn("Lua layer view rejected: {t} {s}", .{ err, self.vm.vm.lastDiagnostic() });
        return;
    };
    if (self.surface) |surface| surface.invalidate();
}

/// Lose the optional feed without losing the Wattle surface or resident.
pub fn snowmanUnavailable(self: *Self) void {
    Snowman.close(self.watch);
    Snowman.close(self.receipt);
    self.watch = -1;
    self.receipt = -1;
    self.endpoint = null;
    self.snapshot = null;
    self.pressed = null;
    self.deadline = null;
    self.refreshView();
}

fn subscribe(self: *Self, env: *const std.process.Environ.Map) !void {
    const endpoint = try Snowman.Endpoint.init(env, (try self.displayPoll()).fd);
    self.watch = try endpoint.subscribe();
    self.endpoint = endpoint;
}

/// Retire one focus receipt; only the watch changes highlights.
pub fn receiveFocus(self: *Self) !void {
    var bytes: [2048]u8 = undefined;
    const receipt = (Snowman.receive(self.receipt, &bytes) catch |err| {
        Snowman.close(self.receipt);
        self.receipt = -1;
        self.deadline = null;
        return err;
    }) orelse return;
    Snowman.close(self.receipt);
    self.receipt = -1;
    self.deadline = null;
    const Reply = struct { schema: []const u8, ok: bool, operation: []const u8 };
    const value = try std.json.parseFromSlice(Reply, self.allocator, receipt, .{ .ignore_unknown_fields = true });
    defer value.deinit();
    if (!value.value.ok or !same(value.value.schema, "snowman-command/v1") or
        (!same(value.value.operation, "window_focus") and !same(value.value.operation, "workspace_focus"))) return error.PanelFocusRefused;
}

/// Next bounded startup or action wait, or immediate queued input.
pub fn wait(self: *const Self, now: u64) ?u64 {
    if (self.surface) |surface| if (self.display.input.hasFor(surface.surface)) return 0;
    const end = self.startup_deadline orelse self.deadline orelse return null;
    return end -| now;
}

fn movePointer(self: *Self, surface: *Window.Surface, point: ?[2]f64) void {
    const before = if (self.pointer) |at| self.painted.at(at[0], at[1]) else null;
    const after = if (point) |at| self.painted.at(at[0], at[1]) else null;
    self.pointer = point;
    if (!std.meta.eql(before, after)) surface.invalidate();
}

/// Reconcile output discovery, pointer input, and frame publication.
pub fn turn(self: *Self, env: *const std.process.Environ.Map, now: u64) !void {
    if (self.deadline) |end| if (now >= end) {
        Snowman.close(self.receipt);
        self.receipt = -1;
        self.deadline = null;
        std.log.warn("layer focus receipt timed out", .{});
    };
    if (self.surface == null and self.display.ready()) {
        const name = for (self.display.outputSnapshot()) |slot| {
            const output = slot orelse continue;
            if (self.config.output) |target| if (!same(target, output.name)) continue;
            if (output.name.len == 0 or output.name.len > self.output.len) continue;
            break output.name;
        } else null;
        if (name) |output| {
            self.output_len = output.len;
            @memcpy(self.output[0..output.len], output);
            const margin: i32 = @intCast(self.config.margin);
            self.surface = try Window.Surface.create(self.display, .{ .width = self.config.width, .height = self.config.height }, .{ .layer = .{
                .output = self.display.outputNamed(output),
                .namespace = "wayspot-shell",
                .level = .top,
                .anchor = .{
                    .top = self.config.edge == .top,
                    .bottom = self.config.edge == .bottom,
                    .left = self.config.edge == .left,
                    .right = self.config.edge == .right,
                },
                .exclusive_zone = if (!self.config.reserve) 0 else @intCast(switch (self.config.edge) {
                    .top, .bottom => self.config.height,
                    .left, .right => self.config.width,
                }),
                .keyboard = .none,
                .margin = switch (self.config.edge) {
                    .top => .{ margin, 0, 0, 0 },
                    .right => .{ 0, margin, 0, 0 },
                    .bottom => .{ 0, 0, margin, 0 },
                    .left => .{ 0, 0, 0, margin },
                },
            } });
            // Render even without Snowman; only a consumed source opens a watch.
            self.refreshView();
            if (self.view.snowman) self.subscribe(env) catch |err|
                std.log.info("layer Snowman data unavailable: {t}", .{err});
        }
    }
    if (self.startup_deadline) |end| {
        if (self.surface != null) self.startup_deadline = null else if (now >= end) return error.LayerNotReady;
    }
    if (self.surface) |surface| {
        for (0..64) |_| {
            const event = self.display.input.popDeliveryFor(surface.surface) orelse break;
            if (event != .input) continue;
            switch (event.input.value) {
                .pointer_enter => |ent| self.movePointer(surface, .{ ent.at.x.toDouble(), ent.at.y.toDouble() }),
                .motion => |motion| self.movePointer(surface, .{ motion.at.x.toDouble(), motion.at.y.toDouble() }),
                .pointer_leave => {
                    self.pressed = null;
                    self.movePointer(surface, null);
                },
                .button => |button| {
                    if (button.code != 272) continue;
                    const hit = self.painted.at(button.at.x.toDouble(), button.at.y.toDouble());
                    if (button.pressed) {
                        self.pressed = hit;
                        continue;
                    }
                    const pressed = self.pressed;
                    self.pressed = null;
                    if (hit == null or pressed == null or !std.meta.eql(hit.?, pressed.?) or self.receipt >= 0) continue;
                    if (self.snapshot) |*snapshot| if (snapshot.contains(hit.?)) {
                        self.receipt = self.endpoint.?.focus(snapshot.incarnation, hit.?) catch |err| {
                            std.log.warn("layer focus not sent: {t}", .{err});
                            continue;
                        };
                        self.deadline = now + 1000;
                    };
                },
                else => {},
            }
        }
        switch (try surface.draw(self, paint)) {
            .closed => return error.LayerClosed,
            .presented => self.painted = self.staged,
            else => {},
        }
    }
    for (0..16) |_| switch (try self.display.flushSome()) {
        .transferred => continue,
        .idle, .blocked, .interrupted => break,
    };
}

fn rgb(value: u32) render.Rgb {
    return .{ .red = @truncate(value >> 16), .green = @truncate(value >> 8), .blue = @truncate(value) };
}

fn paint(self: *Self, frame: Window.Frame) !void {
    if (self.scale != frame.scale or self.painter == null) {
        if (self.painter) |painter| painter.deinit();
        self.painter = null;
        self.painter = try ui.Painter.init(self.allocator, self.renderer, .{ .font_size = 14, .scale = @as(f32, @floatFromInt(frame.scale)) / 120 });
        self.scale = frame.scale;
    }
    const pixels = std.mem.sliceAsBytes(frame.pixels);
    const target = try render.Target.init(pixels, .{ .width_px = frame.layout.extent.width, .height_px = frame.layout.extent.height, .stride_bytes = frame.layout.stride, .max_bytes = pixels.len });
    const viewport = try render.Viewport.fit(target, .{ .width = frame.logical.width, .height = frame.logical.height });
    const pass = try self.renderer.begin(target, viewport);
    errdefer pass.abort() catch |err| std.log.warn("layer paint retirement: {t}", .{err});
    try pass.clear(rgb(0x10131e));
    const canvas = try pass.canvas();
    self.staged.count = 0;
    for (self.view.nodes[0..self.view.count]) |node| {
        if (node.x + node.width > frame.logical.width or node.y + node.height > frame.logical.height) continue;
        const rect: render.Rect = .{ .x = @intCast(node.x), .y = @intCast(node.y), .width = node.width, .height = node.height };
        const child = try canvas.child(rect);
        const hovered = node.action != null and if (self.pointer) |at| hitContains(rect, at[0], at[1]) else false;
        if ((if (hovered) node.hover orelse node.fill else node.fill)) |fill| try child.roundedRect(
            render.FractionalRect.fromRect(.{ .x = 0, .y = 0, .width = node.width, .height = node.height }),
            .{ .radius = @floatFromInt(@min(node.radius, @min(node.width, node.height) / 2)), .color = rgb(fill) },
        );
        if (node.len > 0) {
            const label = node.bytes[0..node.len];
            const painter = self.painter.?;
            const width = try painter.width(label);
            const x: f32 = @max(4, (@as(f32, @floatFromInt(node.width)) - width) / 2);
            const y: f32 = @floatFromInt((node.height -| 17) / 2);
            try painter.draw(child, label, rgb(node.color), x, y);
        }
        self.staged.add(rect, node.action);
    }
    try pass.end();
}

test "painted task targets include only their actual logical geometry" {
    var hits: Hits = .{};
    hits.add(.{ .x = 10, .y = 4, .width = 16, .height = 10 }, .{ .kind = .workspace, .id = 4 });
    try std.testing.expectEqual(@as(?Snowman.Target, .{ .kind = .workspace, .id = 4 }), hits.at(10, 4));
    try std.testing.expect(hits.at(26, 4) == null and hits.at(12, 14) == null);
}

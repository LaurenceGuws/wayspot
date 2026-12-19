//! One Lua-authored panel. The display owns buffers and input; Snowman owns focus.
const std = @import("std");
const Lua = @import("lua_mod");
const wattle = @import("wattle_panel_window");
const Window = wattle.Window;
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const Desktop = @import("shell_desktop.zig");
const posix = std.posix;
const Self = @This();

/// Startup-only panel geometry, colors, and ordered content lanes.
pub const Config = struct {
    output: ?[]const u8 = null,
    edge: enum { top, bottom } = .bottom,
    width: u32 = 928,
    height: u32 = 52,
    margin: u32 = 0,
    reserve: bool = true,
    padding: u32 = 10,
    gap: u32 = 6,
    radius: u32 = 11,
    background: u32 = 0x10131e,
    border: u32 = 0x323951,
    count: usize = 0,
    items: [8]Item = undefined,

    const Item = struct {
        content: union(enum) { text: []const u8, workspaces, windows } = .{ .text = "" },
        width: u32 = 128,
        alignment: enum { start, center, end } = .start,
        limit: u32 = 5,
        fill: u32 = 0x22283b,
        text: u32 = 0xe1e7fc,
        active: u32 = 0xadc6ff,
        active_text: u32 = 0x11192d,
        occupied: u32 = 0x343e59,
        hover: u32 = 0x40516a,
    };

    /// Validate the Lua layout and copy its text before the VM closes.
    pub fn parse(allocator: std.mem.Allocator, value: Lua.Value) !Config {
        var result: Config = .{};
        var fields = try value.table();
        defer fields.deinit();
        while (fields.next()) |entry| {
            const key = entry.key.string() orelse return error.ExpectedConfigKey;
            if (same(key, "items")) {
                var items = try entry.value.array(result.items.len);
                defer items.deinit();
                while (items.next()) |item| {
                    result.items[result.count] = try parseItem(allocator, item);
                    result.count += 1;
                }
            } else if (same(key, "output")) {
                result.output = try ownedText(allocator, entry.value, 96);
            } else if (same(key, "edge")) {
                result.edge = std.meta.stringToEnum(@FieldType(Config, "edge"), entry.value.string() orelse return error.ExpectedString) orelse return error.PanelEdge;
            } else if (same(key, "reserve")) {
                result.reserve = entry.value.boolean() orelse return error.ExpectedBoolean;
            } else {
                matched: {
                    inline for (.{ "width", "height", "margin", "padding", "gap", "radius", "background", "border" }) |field| {
                        if (same(key, field)) {
                            @field(result, field) = try number(entry.value, if (same(field, "background") or same(field, "border")) 0xffffff else 4096);
                            break :matched;
                        }
                    }
                    return error.UnknownField;
                }
            }
        }
        if (result.count == 0 or result.width < 160 or result.height < 24 or result.height > 96 or
            result.padding * 2 >= result.height or result.margin > 64 or result.gap > 48 or result.radius > 48)
            return error.PanelGeometry;
        var minimum = result.padding * 2;
        for (result.items[0..result.count], 0..) |item, i| {
            if (item.alignment == .end and (i + 1 != result.count or item.content != .text))
                return error.PanelEndRequiresFinalLabel;
            minimum += item.width + result.gap;
        }
        if (minimum - result.gap > result.width) return error.PanelItemsDoNotFit;
        return result;
    }

    fn parseItem(allocator: std.mem.Allocator, value: Lua.Value) !Item {
        var result: Item = .{};
        var found = false;
        var fields = try value.table();
        defer fields.deinit();
        while (fields.next()) |entry| {
            const key = entry.key.string() orelse return error.ExpectedConfigKey;
            if (same(key, "label") or same(key, "bind")) {
                if (found) return error.PanelItemContent;
                found = true;
                result.content = if (same(key, "label")) .{ .text = try ownedText(allocator, entry.value, 128) } else blk: {
                    const binding = entry.value.string() orelse return error.ExpectedString;
                    if (same(binding, "workspaces")) break :blk .workspaces;
                    if (same(binding, "windows")) break :blk .windows;
                    return error.PanelBinding;
                };
            } else if (same(key, "align")) {
                result.alignment = std.meta.stringToEnum(@FieldType(Item, "alignment"), entry.value.string() orelse return error.ExpectedString) orelse return error.PanelAlignment;
            } else {
                matched: {
                    inline for (.{ "width", "limit", "fill", "text", "active", "active_text", "occupied", "hover" }) |field| {
                        if (same(key, field)) {
                            @field(result, field) = try number(entry.value, if (same(field, "width")) 1024 else if (same(field, "limit")) 16 else 0xffffff);
                            break :matched;
                        }
                    }
                    return error.UnknownField;
                }
            }
        }
        if (!found or result.width < 24 or result.limit == 0) return error.PanelItemContent;
        return result;
    }
};

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn number(value: Lua.Value, max: u32) !u32 {
    const n = value.integer() orelse return error.ExpectedInteger;
    if (n < 0 or n > max) return error.PanelValueBounds;
    return @intCast(n);
}

fn ownedText(allocator: std.mem.Allocator, value: Lua.Value, cap: usize) ![]const u8 {
    const bytes = value.string() orelse return error.ExpectedString;
    if (bytes.len == 0 or bytes.len > cap or !std.unicode.utf8ValidateSlice(bytes)) return error.PanelTextBounds;
    for (bytes) |byte| if (byte < 32 or byte == 127) return error.PanelTextBounds;
    return allocator.dupe(u8, bytes);
}

const Hit = struct { bounds: render.Rect, target: Desktop.Target };
fn hitContains(b: render.Rect, x: f64, y: f64) bool {
    return x >= @as(f64, @floatFromInt(b.x)) and x < @as(f64, @floatFromInt(@as(i64, b.x) + b.width)) and
        y >= @as(f64, @floatFromInt(b.y)) and y < @as(f64, @floatFromInt(@as(i64, b.y) + b.height));
}

const Hits = struct {
    items: [32]Hit = undefined,
    count: usize = 0,

    fn at(self: *const Hits, x: f64, y: f64) ?Desktop.Target {
        for (self.items[0..self.count]) |hit| {
            const b = hit.bounds;
            if (hitContains(b, x, y)) return hit.target;
        }
        return null;
    }

    fn add(self: *Hits, bounds: render.Rect, target: ?Desktop.Target) void {
        const id = target orelse return;
        if (self.count == self.items.len) return;
        self.items[self.count] = .{ .bounds = bounds, .target = id };
        self.count += 1;
    }
};

allocator: std.mem.Allocator,
config: Config,
domain: wattle.Domain,
display: *Window.Display = undefined,
surface: ?*Window.Surface = null,
renderer: *render.Renderer,
painter: ?*ui.Painter = null,
scale: u32 = 0,
output: [96]u8 = undefined,
output_len: usize = 0,
endpoint: ?Desktop.Endpoint = null,
watch: i32 = -1,
receipt: i32 = -1,
deadline: ?u64 = null,
startup_deadline: ?u64,
snapshot: ?Desktop.Snapshot = null,
staged: Hits = .{},
painted: Hits = .{},
pressed: ?Desktop.Target = null,
pointer: ?[2]f64 = null,

/// Start private panel discovery without claiming any desktop services.
pub fn open(init: std.process.Init, config: Config, now: u64) !*Self {
    const self = try init.gpa.create(Self);
    errdefer init.gpa.destroy(self);
    const renderer = try render.Renderer.init(init.gpa, .{ .limits = .{
        .max_textures = ui.glyph_cache_capacity,
        .max_texture_bytes = 16 * 1024 * 1024,
        .max_total_texture_bytes = 16 * 1024 * 1024,
    } });
    errdefer renderer.deinit();
    self.* = .{ .allocator = init.gpa, .config = config, .domain = wattle.Domain.init(1), .renderer = renderer, .startup_deadline = now + 3000 };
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
    Desktop.close(self.watch);
    Desktop.close(self.receipt);
    if (self.surface) |surface| surface.destroy() catch |err| std.log.warn("taskbar surface retirement: {t}", .{err});
    self.display.destroy() catch |err| std.log.warn("taskbar display retirement: {t}", .{err});
    self.domain.deinit() catch |err| std.log.warn("taskbar domain retirement: {t}", .{err});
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
    const current = (try Desktop.read(self.watch, self.allocator, self.output[0..self.output_len])) orelse return;
    if (self.snapshot) |*previous| {
        const prior: *const Desktop.Snapshot = previous;
        if (!std.mem.eql(u8, &prior.incarnation, &current.incarnation)) return error.DesktopIncarnationChanged;
        if (prior.workspace == current.workspace and prior.focused == current.focused and
            std.meta.eql(prior.workspaces[0..prior.workspace_count], current.workspaces[0..current.workspace_count]) and
            std.meta.eql(prior.windows[0..prior.window_count], current.windows[0..current.window_count])) return;
    }
    self.snapshot = current;
    if (self.surface) |surface| surface.invalidate();
}

/// Retire one focus receipt; only the watch changes highlights.
pub fn receiveFocus(self: *Self) !void {
    var bytes: [2048]u8 = undefined;
    const receipt = (Desktop.receive(self.receipt, &bytes) catch |err| {
        Desktop.close(self.receipt);
        self.receipt = -1;
        self.deadline = null;
        return err;
    }) orelse return;
    Desktop.close(self.receipt);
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
        Desktop.close(self.receipt);
        self.receipt = -1;
        self.deadline = null;
        std.log.warn("taskbar focus receipt timed out", .{});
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
            self.endpoint = try Desktop.Endpoint.init(env, (try self.displayPoll()).fd);
            self.watch = try self.endpoint.?.subscribe();
            const top = self.config.edge == .top;
            const margin: i32 = @intCast(self.config.margin);
            self.surface = try Window.Surface.create(self.display, .{ .width = self.config.width, .height = self.config.height }, .{ .layer = .{
                .output = self.display.outputNamed(output),
                .namespace = "wayspot-taskbar",
                .level = .top,
                .anchor = .{ .top = top, .bottom = !top },
                .exclusive_zone = if (self.config.reserve) @intCast(self.config.height) else 0,
                .keyboard = .none,
                .margin = .{ if (top) margin else 0, 0, if (top) 0 else margin, 0 },
            } });
        }
    }
    if (self.startup_deadline) |end| {
        if (self.surface != null and self.snapshot != null) self.startup_deadline = null else if (now >= end) return error.TaskbarNotReady;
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
                            std.log.warn("taskbar focus not sent: {t}", .{err});
                            continue;
                        };
                        self.deadline = now + 1000;
                    };
                },
                else => {},
            }
        }
        switch (try surface.draw(self, paint)) {
            .closed => return error.TaskbarClosed,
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

const Row = struct {
    x: u32,
    width: u32,
    height: u32,
    y: u32,
    gap: u32,
    radius: u32,
    canvas: render.Canvas,
    painter: *ui.Painter,
    hits: *Hits,
    pointer: ?[2]f64,

    fn chip(row: *Row, style: Config.Item, label: []const u8, active: bool, occupied: bool, target: ?Desktop.Target) !void {
        if (row.x + style.width > row.width) return;
        const box: render.Rect = .{ .x = @intCast(row.x), .y = @intCast(row.y), .width = style.width, .height = row.height };
        const canvas = try row.canvas.child(box);
        const hovered = target != null and if (row.pointer) |at| hitContains(box, at[0], at[1]) else false;
        const color = if (active) style.active else if (hovered) style.hover else if (occupied) style.occupied else style.fill;
        try canvas.roundedRect(render.FractionalRect.fromRect(.{ .x = 0, .y = 0, .width = box.width, .height = box.height }), .{ .radius = @floatFromInt(@min(row.radius, row.height / 2)), .color = rgb(color) });
        const text_width = try row.painter.width(label);
        const x: f32 = @max(8, (@as(f32, @floatFromInt(box.width)) - text_width) / 2);
        const text_area = try canvas.child(.{ .x = 0, .y = 0, .width = box.width - 6, .height = box.height });
        const y: f32 = @floatFromInt((row.height -| 17) / 2);
        try row.painter.draw(text_area, label, rgb(if (active) style.active_text else style.text), x, y);
        row.hits.add(box, target);
        row.x += style.width + row.gap;
    }
};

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
    errdefer pass.abort() catch |err| std.log.warn("taskbar paint retirement: {t}", .{err});
    const config = self.config;
    try pass.clear(rgb(config.background));
    const canvas = try pass.canvas();
    const line_y: i32 = if (config.edge == .bottom) 0 else @intCast(frame.logical.height - 1);
    try canvas.fillRect(.{ .x = 0, .y = line_y, .width = frame.logical.width, .height = 1 }, rgb(config.border));
    self.staged.count = 0;
    var row: Row = .{
        .x = config.padding,
        .width = frame.logical.width -| config.padding,
        .height = frame.logical.height -| (config.padding * 2),
        .y = config.padding,
        .gap = config.gap,
        .radius = config.radius,
        .canvas = canvas,
        .painter = self.painter.?,
        .hits = &self.staged,
        .pointer = self.pointer,
    };
    if (row.height > 0) for (config.items[0..config.count], 0..) |item, i| {
        // Reserve room for one chip from each later group before expanding this one.
        var reserve: u32 = 0;
        for (config.items[i + 1 .. config.count]) |next| reserve += next.width + config.gap;
        row.width = (frame.logical.width -| config.padding) -| reserve;
        if (item.alignment == .end) row.x = row.width -| item.width;
        if (item.alignment == .center) {
            const available = row.width -| row.x;
            const capacity = (available + row.gap) / (item.width + row.gap);
            const count: u32 = @intCast(switch (item.content) {
                .text => 1,
                .workspaces => if (self.snapshot) |snapshot| @min(snapshot.workspace_count, item.limit) else 0,
                .windows => if (self.snapshot) |snapshot| @min(snapshot.window_count, item.limit) else 0,
            });
            const span = @min(capacity, count) * (item.width + row.gap) -| row.gap;
            if (span != 0) row.x = std.math.clamp((frame.logical.width -| span) / 2, row.x, row.width - span);
        }
        switch (item.content) {
            .text => |label| try row.chip(item, label, false, false, null),
            .workspaces => if (self.snapshot) |*snapshot| {
                for (snapshot.workspaces[0..@min(snapshot.workspace_count, item.limit)]) |space| {
                    var text: [24]u8 = undefined;
                    const label = try std.fmt.bufPrint(&text, "{d}", .{space.id});
                    try row.chip(item, label, snapshot.workspace == space.id, space.occupied, .{ .kind = .workspace, .id = space.id });
                }
            },
            .windows => if (self.snapshot) |*snapshot| {
                for (snapshot.windows[0..@min(snapshot.window_count, item.limit)]) |window|
                    try row.chip(item, window.text(), snapshot.focused == window.id, false, .{ .kind = .window, .id = window.id });
            },
        }
    };
    try pass.end();
}

test "painted task targets include only their actual logical geometry" {
    var hits: Hits = .{};
    hits.add(.{ .x = 10, .y = 4, .width = 16, .height = 10 }, .{ .kind = .workspace, .id = 4 });
    try std.testing.expectEqual(@as(?Desktop.Target, .{ .kind = .workspace, .id = 4 }), hits.at(10, 4));
    try std.testing.expect(hits.at(26, 4) == null and hits.at(12, 14) == null);
}

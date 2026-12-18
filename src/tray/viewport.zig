//! Shared content-sized menu geometry. Only available surface height limits
//! presentation; the DBusMenu owner's independent admission bound is unchanged.
const std = @import("std");
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const tray_menu = @import("menu.zig");
const pixels = @import("../picker/geometry.zig");

/// Content-sized shared picker and panel menu geometry.
pub const Viewport = struct {
    item: usize = 0,
    data: tray_menu.Menu,
    bounds: render.Rect,
    limit: u32,
    offset: usize = 0,
    hovered: ?usize = null,

    /// Logical menu width shared by both native presenters.
    pub const width = 306;
    const row_height = 27;
    const separator_height = 9;

    fn height(row: tray_menu.Row) u32 {
        return if (row.separator) separator_height else row_height;
    }

    fn naturalHeight(data: *const tray_menu.Menu) u32 {
        var total: u32 = 0;
        for (data.rows[0..data.count]) |row| total += height(row);
        return total;
    }

    /// Admit geometry against the caller-provided available height.
    pub fn positioned(data: tray_menu.Menu, x: i32, y: i32, available: u32) Viewport {
        std.debug.assert(data.count <= tray_menu.capacity and available >= row_height);
        const total = naturalHeight(&data);
        return .{ .data = data, .limit = available, .bounds = .{ .x = x, .y = y, .width = width, .height = @min(total, available) } };
    }

    /// Position a menu within the fixed logical picker canvas.
    pub fn init(item: usize, data: tray_menu.Menu, bar: render.Rect) Viewport {
        // The picker is a fixed logical canvas; never paint or hit outside it.
        const preferred = std.math.clamp(bar.y + 34, 0, pixels.window_height - row_height);
        const natural = naturalHeight(&data);
        const top = if (natural <= pixels.window_height) @min(preferred, pixels.window_height - @as(i32, @intCast(natural))) else preferred;
        const x = std.math.clamp(bar.x + 390, 0, pixels.window_width - width);
        var self = Viewport.positioned(data, x, top, pixels.window_height - @as(u32, @intCast(top)));
        self.item = item;
        return self;
    }

    /// Number of complete visible rows at the current offset.
    pub fn count(self: *const Viewport) usize {
        var used: u32 = 0;
        for (self.data.rows[self.offset..self.data.count], 0..) |row, i| {
            used += height(row);
            if (used > self.bounds.height) return i;
        }
        return self.data.count - self.offset;
    }

    fn lastOffset(self: *const Viewport) usize {
        var i = self.data.count;
        var used: u32 = 0;
        while (i != 0) {
            used += height(self.data.rows[i - 1]);
            if (used > self.bounds.height) break;
            i -= 1;
        }
        return i;
    }

    fn rect(self: *const Viewport, index: usize) render.Rect {
        std.debug.assert(index < self.count());
        var y: u32 = 0;
        for (self.data.rows[self.offset..][0..index]) |row| y += height(row);
        return .{ .x = 0, .y = @intCast(y), .width = width, .height = height(self.data.rows[self.offset + index]) };
    }

    /// Resolve the exact visible row from a half-open logical point.
    pub fn at(self: *const Viewport, x: f32, y: f32) ?usize {
        const local_x = x - @as(f32, @floatFromInt(self.bounds.x));
        const local_y = y - @as(f32, @floatFromInt(self.bounds.y));
        if (!(local_x >= 0 and local_x < width and local_y >= 0 and local_y < @as(f32, @floatFromInt(self.bounds.height)))) return null;
        var bottom: u32 = 0;
        for (self.data.rows[self.offset..][0..self.count()], 0..) |row, i| {
            bottom += height(row);
            if (local_y < @as(f32, @floatFromInt(bottom))) return i;
        }
        return null;
    }

    /// Update pointer selection, returning whether it changed.
    pub fn hover(self: *Viewport, x: f32, y: f32) bool {
        const next = self.at(x, y);
        if (self.hovered == next) return false;
        self.hovered = next;
        return true;
    }

    /// Current keyboard candidate, if a row is visible.
    pub fn selected(self: *const Viewport) ?usize {
        const index = self.hovered orelse 0;
        return if (index < self.count()) index else null;
    }

    /// Scroll only when the complete contents exceed the height limit.
    pub fn scroll(self: *Viewport, rows: i8) bool {
        const last = self.lastOffset();
        const next = if (rows < 0) self.offset -| @as(usize, @intCast(-@as(i16, rows))) else @min(last, self.offset + @as(usize, @intCast(rows)));
        if (next == self.offset) return false;
        self.offset = next;
        self.hovered = null;
        return true;
    }

    /// Move across every row, scrolling only to reveal the next selection.
    pub fn move(self: *Viewport, direction: ui.Menu.Direction) bool {
        const visible = self.count();
        if (visible == 0) return false;
        const index = self.hovered orelse {
            self.hovered = if (direction == .up) visible - 1 else 0;
            return true;
        };
        const absolute = self.offset + index;
        const next = if (direction == .up) absolute -| 1 else @min(self.data.count - 1, absolute + 1);
        if (next < self.offset) self.offset = next;
        while (next >= self.offset + self.count()) self.offset += 1;
        self.hovered = next - self.offset;
        return true;
    }

    /// Use Wattle's normal row drawing; separators are actual geometry, not text.
    /// Only overflowing menus paint a narrow scroll-position indicator.
    pub fn draw(self: *const Viewport, root: render.Canvas, painter: *ui.Painter) !void {
        if (self.data.count == 0) return;
        const panel = try root.child(self.bounds);
        try panel.fill(.{ .red = 30, .green = 34, .blue = 44 });
        for (self.data.rows[self.offset..][0..self.count()], 0..) |*row, i| {
            const r = self.rect(i);
            if (row.separator) {
                try panel.fillRect(.{ .x = 8, .y = r.y + 4, .width = width - 16, .height = 1 }, .{ .red = 79, .green = 88, .blue = 103 });
            } else {
                const row_canvas = try panel.child(r);
                var widget = try ui.Menu.init(.{ .x = 0, .y = 0, .width = r.width, .height = r.height }, row_height);
                if (self.hovered == i) widget.hovered = 0;
                try widget.drawRow(row_canvas, painter, 0, .{ .label = row.text(), .enabled = row.enabled, .submenu = row.submenu });
            }
        }
        const last = self.lastOffset();
        if (last != 0) {
            const extent = self.bounds.height;
            const thumb = @max(4, extent * @as(u32, @intCast(self.count())) / @as(u32, @intCast(self.data.count)));
            const top = (extent - thumb) * @as(u32, @intCast(@min(self.offset, last))) / @as(u32, @intCast(last));
            try panel.fillRect(.{ .x = width - 3, .y = @intCast(top), .width = 3, .height = thumb }, .{ .red = 106, .green = 121, .blue = 143 });
        }
    }
};

test "Teams-shaped menu fits picker, separators compact and exact final row hittable" {
    var data: tray_menu.Menu = .{ .count = 17 };
    for (data.rows[0..data.count], 0..) |*row, i| row.* = .{ .id = @intCast(i + 1) };
    for ([_]usize{ 6, 11, 14 }) |i| {
        data.rows[i].separator = true;
        data.rows[i].enabled = false;
    }
    data.rows[16].id = 114;
    var view = Viewport.init(0, data, pixels.toolbar);
    try std.testing.expectEqual(@as(usize, 17), view.count());
    try std.testing.expectEqual(@as(u32, 405), view.bounds.height);
    try std.testing.expect(!view.scroll(1));
    try std.testing.expectEqual(@as(?usize, 6), view.at(420, 42 + 162 + 4));
    try std.testing.expectEqual(@as(?usize, 16), view.at(420, 42 + 404));
    try std.testing.expectEqual(@as(?usize, null), view.at(420, 42 + 405));
    try std.testing.expectEqual(@as(i32, 114), view.data.rows[view.at(420, 445).?].id);
    view = Viewport.positioned(data, 0, 0, 180);
    try std.testing.expect(view.scroll(127));
    try std.testing.expectEqual(@as(usize, 17), view.offset + view.count());
    try std.testing.expect(view.scroll(-128));
    try std.testing.expectEqual(@as(usize, 0), view.offset);
}

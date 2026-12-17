//! Shared bounded menu geometry and navigation for picker and panel.
const std = @import("std");
const render = @import("wattle_render");
const Menu = @import("wattle_ui").Menu;
const tray_menu = @import("menu.zig");
/// Shared bounded row selection and scrolling.
pub const Viewport = struct {
    item: usize = 0,

    data: tray_menu.Menu,
    widget: Menu,
    offset: usize = 0,
    /// Maximum visible rows independent of the retained menu count.
    pub const viewport_rows = 12;

    /// Create the viewport in logical surface coordinates.
    pub fn positioned(data: tray_menu.Menu, x: i32, y: i32) Viewport {
        std.debug.assert(data.count <= tray_menu.capacity);
        return .{
            .data = data,
            // zig-audit: acknowledge catch_unreachable
            // reason: Fixed positive width/pitch, count bounded by tray_menu.capacity.
            .widget = Menu.init(.{ .x = x, .y = y, .width = 306, .height = 27 * @as(u32, @intCast(@min(data.count, viewport_rows))) }, 27) catch unreachable,
        };
    }

    /// Construct the picker placement with its retained item index.
    pub fn init(item: usize, data: tray_menu.Menu, bar: render.Rect) Viewport {
        var self = Viewport.positioned(data, bar.x + 390, bar.y + 34);
        self.item = item;
        return self;
    }
    /// Scroll the visible bounded window without changing the menu rows.
    pub fn scroll(self: *Viewport, rows: i8) bool {
        const last = self.data.count -| viewport_rows;
        const next = if (rows < 0) self.offset -| @as(usize, @intCast(-@as(i16, rows))) else @min(last, self.offset + @as(usize, @intCast(rows)));
        if (next == self.offset) return false;
        self.offset = next;
        self.widget.hovered = null;
        return true;
    }

    /// Move selection across the complete admitted menu.
    pub fn move(self: *Viewport, direction: Menu.Direction) bool {
        if (self.widget.hovered) |at| {
            if (direction == .down and at + 1 == self.widget.layout.count() and self.offset + at + 1 < self.data.count) {
                self.offset += 1;
                return true;
            }
            if (direction == .up and at == 0 and self.offset != 0) {
                self.offset -= 1;
                return true;
            }
        }
        return self.widget.move(direction);
    }
};

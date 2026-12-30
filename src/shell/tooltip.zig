//! One passive tooltip for an authored semantic label. No input or Lua callback.
const std = @import("std");
const Window = @import("wattle_panel_window").Window;
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const Presentation = @import("wayspot_view").presentation.Renderer(Shell.Action, Shell.Image);
const Shell = @import("runtime.zig");
const View = @import("wayspot_view").layout;

/// The named painted rectangle must stay under the pointer until the deadline.
pub const Target = struct { surface: u64, bounds: render.Rect, name: ui.semantics.Name };

/// A single hover deadline and optional passive child; neither polls when idle.
pub const Hover = struct {
    target: Target,
    due: ?u64,
    popup: ?Popup = null,

    /// Retire the popup without rearming the same stationary pointer.
    pub fn dismiss(self: *Hover) void {
        if (self.popup) |*popup| popup.close();
        self.popup = null;
        self.due = null;
    }
};

/// Pick only enabled named controls from the exact presented hit rectangles.
pub fn target(surface: u64, hits: *const Presentation.Hits, pointer: ?[2]f64) ?Target {
    const point = pointer orelse return null;
    const hit = hits.hitAt(point[0], point[1]) orelse return null;
    const semantics = hit.semantic orelse return null;
    if (!semantics.enabled) return null;
    return .{ .surface = surface, .bounds = hit.bounds, .name = semantics.name };
}

/// An XDG layer child with an empty input region and no keyboard lease.
pub const Popup = struct {
    surface: *Window.Surface,
    presentation: Presentation,
    name: ui.semantics.Name,

    /// Measure once at the parent's density and leave repositioning to the compositor.
    pub fn open(allocator: std.mem.Allocator, renderer: *render.Renderer, parent: *Window.Surface, placement: Window.PopupPlacement, name: ui.semantics.Name) !Popup {
        var presentation: Presentation = .{ .allocator = allocator, .renderer = renderer };
        errdefer presentation.resetPainters();
        const text_width = try presentation.labelWidth(parent.scale, name.text());
        const width: u32 = @intFromFloat(@ceil(@min(text_width, 304)));
        return .{
            .surface = try Window.Surface.create(parent.display, .{ .width = width + 16, .height = 26 }, .{ .layer_popup = .{
                .parent = parent,
                .placement = placement,
                .pointer_passthrough = true,
                .alpha = true,
            } }),
            .presentation = presentation,
            .name = name,
        };
    }

    /// Repaint only when the ordinary surface lifecycle asks for pixels.
    pub fn draw(self: *Popup) !bool {
        return (try self.surface.draw(self, paint)) != .closed;
    }

    /// The parent must outlive this child.
    pub fn close(self: *Popup) void {
        self.surface.destroy() catch |err| std.log.warn("tooltip retirement: {t}", .{err});
        self.presentation.resetPainters();
    }

    fn paint(self: *Popup, frame: Window.Frame) !void {
        if (frame.logical.width < 16) return error.TooltipTooSmall;
        var view: View.Frame(Shell.Action, Shell.Image) = .{ .count = 1 };
        view.nodes[0] = .{
            .width = frame.logical.width,
            .height = frame.logical.height,
            .fill = 0x202633,
            .color = 0xf5f6f8,
            .padding = .{ 0, 8, 0, 8 },
            .overflow = .ellipsis,
            .len = self.name.len,
        };
        @memcpy(view.nodes[0].bytes[0..self.name.len], self.name.text());
        try self.presentation.paint(.{
            .frame_style = .{ .radius = 6, .corner_style = .circular, .border = .{ .width = 1, .color = 0x455168 } },
            .view = &view,
        }, try Presentation.Frame.init(frame.pixels, .{ .width = frame.logical.width, .height = frame.logical.height }, .{ .width = frame.layout.extent.width, .height = frame.layout.extent.height }, frame.layout.stride, frame.scale));
    }
};

test "tooltip label comes from the enabled painted occurrence under the pointer" {
    const t = std.testing;
    var hits: Presentation.Hits = .{};
    hits.append(.{ .bounds = .{ .x = 8, .y = 2, .width = 12, .height = 12 }, .target = .popup_toggle });
    try t.expect(target(7, &hits, .{ 10, 4 }) == null);
    hits.items[0].semantic = .{ .name = try ui.semantics.Name.init("Clipboard"), .role = .button };
    const hovered = target(7, &hits, .{ 10, 4 }).?;
    try t.expectEqualStrings("Clipboard", hovered.name.text());
    try t.expectEqual(@as(u64, 7), hovered.surface);
    try t.expect(target(7, &hits, .{ 20, 4 }) == null);
    hits.items[0].semantic.?.enabled = false;
    try t.expect(target(7, &hits, .{ 10, 4 }) == null);
}

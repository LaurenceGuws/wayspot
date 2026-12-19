//! Zig bounded composition records and layout.
const std = @import("std");
const render = @import("wattle_render");
/// Maximum nodes in any one presentation tree.
pub const max_nodes = 32;
/// Maximum output templates per admitted shell.
pub const max_templates = 8;
/// Maximum generation-wide integer properties.
pub const max_properties = 16;
/// Built-in binding IDs shared with the protected Lua admission parser.
pub const clock_binding = 1;
/// Last panel picker request receipt.
pub const picker_receipt_binding = 2;
/// Current picker visibility, including external requests.
pub const picker_visible_binding = 5;
/// First named property binding; subsequent IDs are dense slots.
pub const property_base = 6;
/// Zig signed adjustment action, with no Lua callback.
pub const adjust_action = 3;
/// Zig exact-window focus action, admitted only inside Windows.
pub const window_focus_action = 4;
/// Zig exact-workspace selection, admitted only inside Workspaces.
pub const workspace_focus_action = 5;
/// Zig StatusNotifier item activation.
pub const tray_activate_action = 6;
/// Conditional component equality comparison.
pub const when_equals = 1;
/// Conditional component lower-bound comparison (also used by Repeat).
pub const when_at_least = 2;
/// Symbolic dimensions retain the numeric minimum or text-fit cap; fixed dimensions are exact.
const fixed = 0;
const fit = 1;
const fill = 2;
/// Zig bounded component record; the schema resolves action and binding slots.
pub const Node = struct {
    kind: u32,
    key: u32,
    parent: u32,
    width: u32,
    height: u32,
    width_mode: u32,
    height_mode: u32,
    padding: u32,
    padding_y: u32,
    gap: u32,
    color: u32,
    foreground: u32,
    inset_x: u32,
    inset_y: u32,
    wrap: u32,
    len: u32,
    binding: u32,
    action: u32,
    handler: u16,
    adjust_binding: u32,
    delta: i32,
    when_binding: u32,
    when_op: u32,
    record_slot: u32,
    active_color: u32,
    occupied_color: u32,
    when_value: i32,
    text: [96]u8,

    /// Leaf fit consumes the current shaped advance, bounded by its admitted width.
    pub fn fitsText(self: *const Node) bool {
        return self.kind <= 2 and self.width_mode == fit;
    }

    /// Convert Wattle's logical shaped advance to a bounded logical extent.
    /// Long text remains clipped by the child canvas at the cap.
    pub fn fittedWidth(self: *const Node, advance: f32) !u32 {
        if (!self.fitsText() or self.width < 24 or self.width <= 2 * self.inset_x or
            !std.math.isFinite(advance) or advance < 0) return error.LayoutTextExtent;
        const padded = @ceil(advance) + @as(f32, @floatFromInt(2 * self.inset_x));
        return @intFromFloat(@min(@as(f32, @floatFromInt(self.width)), @max(24, padded)));
    }
};
/// One parsed presentation tree in preorder.
pub const Config = struct { count: u32, nodes: [max_nodes]Node };
/// Output selector and one parsed presentation tree.
pub const Template = struct { selector_len: u32, selector: [96]u8, config: Config };
/// Named bounded signed integer property, resolved to an index at admission.
pub const Property = struct {
    name_len: u32,
    name: [32]u8,
    initial: i32,
    min: i32,
    max: i32,
};
/// Bounded clipboard view geometry and palette; never holds clip data.
pub const ClipboardPlan = struct {
    width: u32,
    height: u32,
    list_width: u32,
    background: u32,
    pane: u32,
    selected: u32,
};

/// One parsed shell, including optional surface role declarations.
pub const ShellConfig = struct {
    count: u32,
    templates: [max_templates]Template,
    has_picker: u32,
    has_notification: u32,
    picker: Template,
    notification: Template,
    clipboard: ?ClipboardPlan,
    property_count: u32,
    properties: [max_properties]Property,
};
/// Bounded callback result, validated before publication.
pub const Action = struct { color: u32, len: u32, text: [96]u8 };
const Size = struct { width: u32 = 0, height: u32 = 0 };

/// Validate the maximum admitted tree, including currently hidden nodes.
pub fn layout(c: *const Config) ![max_nodes]render.Rect {
    return layoutVisible(c, &@as([max_nodes]bool, @splat(true)));
}

/// Measure subtree minimums bottom-up, then allocate the fixed root top-down.
/// Fit uses visible content plus padding; fill first reserves its minimum,
/// then shares remaining main-axis pixels equally (earlier siblings get the
/// remainder), or takes the entire inner cross-axis. A fill below a fit
/// contributes only its minimum, which avoids any sizing dependency cycle.
/// No heap state or interpreter; the same rectangles own painting and input.
pub fn layoutVisible(c: *const Config, visible: *const [max_nodes]bool) ![max_nodes]render.Rect {
    return layoutMeasured(c, visible, null);
}

/// A presentable text extent is measured by the existing frame painter.
/// Null uses maximum admitted caps; a measured pass can only reduce them.
/// All other nodes use the exact same structural fit/fill solver.
pub fn layoutMeasured(c: *const Config, visible: *const [max_nodes]bool, widths: ?*const [max_nodes]u32) ![max_nodes]render.Rect {
    if (c.count < 2 or c.count > max_nodes or !visible[0]) return error.TreeBounds;
    if (c.nodes[0].width_mode != fixed or c.nodes[0].height_mode != fixed) return error.LayoutMode;
    var minimum: [max_nodes]Size = @splat(.{});
    var content: [max_nodes]Size = @splat(.{});
    var child_count: [max_nodes]u32 = @splat(0);
    var fill_count: [max_nodes]u32 = @splat(0);

    var i: usize = c.count;
    while (i != 0) {
        i -= 1;
        if (!visible[i]) continue;
        const n = c.nodes[i];
        const container = n.kind == 3 or n.kind == 4;
        if (n.width_mode > fill or n.height_mode > fill or (!container and (n.height_mode == fit or (n.width_mode == fit and !n.fitsText())))) return error.LayoutMode;
        var need: Size = .{ .width = n.width, .height = n.height };
        if (n.fitsText()) {
            if (n.width < 24 or n.width <= 2 * n.inset_x) return error.LayoutTextExtent;
            if (widths) |measured| {
                if (measured[i] < 24 or measured[i] > n.width) return error.LayoutTextExtent;
                need.width = measured[i];
            }
        }
        if (container) {
            if ((n.width_mode == fixed and 2 * n.padding >= n.width) or
                (n.height_mode == fixed and 2 * n.padding_y >= n.height)) return error.LayoutPadding;
            // Empty fitting containers keep their existing minimum and enough
            // room for padding, not the extent of their absent children.
            const w = 2 * n.padding + @max(1, content[i].width);
            const h = 2 * n.padding_y + @max(1, content[i].height);
            if ((n.width_mode == fixed and w > n.width) or (n.height_mode == fixed and h > n.height)) return error.LayoutOverflow;
            need.width = @max(need.width, w);
            need.height = @max(need.height, h);
        }
        minimum[i] = need;
        if (i == 0) continue;
        if (n.parent >= i or !visible[n.parent]) return error.TreeParent;
        const p = c.nodes[n.parent];
        if (p.kind != 3 and p.kind != 4) return error.TreeParent;
        const gap = if (child_count[n.parent] == 0) 0 else p.gap;
        child_count[n.parent] += 1;
        const total = &content[n.parent];
        if (p.kind == 3) {
            total.width += need.width + gap;
            total.height = @max(total.height, need.height);
            if (n.width_mode == fill) fill_count[n.parent] += 1;
        } else {
            total.height += need.height + gap;
            total.width = @max(total.width, need.width);
            if (n.height_mode == fill) fill_count[n.parent] += 1;
        }
    }

    var rects: [max_nodes]render.Rect = @splat(.{ .x = 0, .y = 0, .width = 0, .height = 0 });
    rects[0] = .{ .x = 0, .y = 0, .width = minimum[0].width, .height = minimum[0].height };
    for (c.nodes[0..c.count], 0..) |p, parent| {
        if (!visible[parent] or (p.kind != 3 and p.kind != 4)) continue;
        const r = rects[parent];
        const row = p.kind == 3;
        const inner_w = r.width - 2 * p.padding;
        const inner_h = r.height - 2 * p.padding_y;
        const spare = if (row) inner_w - content[parent].width else inner_h - content[parent].height;
        const share = if (fill_count[parent] == 0) 0 else spare / fill_count[parent];
        var remainder = if (fill_count[parent] == 0) 0 else spare % fill_count[parent];
        var cursor = if (row) p.padding else p.padding_y;
        // Trees are bounded to 32 nodes; direct-child scan avoids retaining a
        // second adjacency structure or using recursive allocation.
        for (c.nodes[parent + 1 .. c.count], parent + 1..) |n, child| {
            if (!visible[child] or n.parent != parent) continue;
            var size = minimum[child];
            if (row) {
                if (n.width_mode == fill) {
                    size.width += share + @as(u32, @intFromBool(remainder != 0));
                    remainder -|= 1;
                }
                if (n.height_mode == fill) size.height = inner_h;
            } else {
                if (n.height_mode == fill) {
                    size.height += share + @as(u32, @intFromBool(remainder != 0));
                    remainder -|= 1;
                }
                if (n.width_mode == fill) size.width = inner_w;
            }
            const x = if (row) cursor else p.padding;
            const y = if (row) p.padding_y else cursor;
            rects[child] = .{ .x = r.x + @as(i32, @intCast(x)), .y = r.y + @as(i32, @intCast(y)), .width = size.width, .height = size.height };
            cursor += (if (row) size.width else size.height) + p.gap;
        }
    }
    return rects;
}

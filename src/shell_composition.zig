//! Shared bounded Lua admission ABI and native fixed-size layout.
const render = @import("wattle_render");
/// Maximum nodes in any one presentation tree.
pub const max_nodes = 32;
/// Maximum output templates per admitted shell.
pub const max_templates = 8;
/// C-compatible bounded component record; numbers match shell_lua.c.
pub const Node = extern struct {
    kind: u32,
    key: u32,
    parent: u32,
    width: u32,
    height: u32,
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
    handler: i32,
    text: [96]u8,
};
/// One parsed presentation tree in preorder.
pub const Config = extern struct { count: u32, nodes: [max_nodes]Node };
/// Output selector and one parsed presentation tree.
pub const Template = extern struct { selector_len: u32, selector: [96]u8, config: Config };
/// One parsed shell, including optional native role declarations.
pub const ShellConfig = extern struct { count: u32, templates: [max_templates]Template, has_picker: u32, has_notification: u32, picker: Template, notification: Template };
/// Bounded callback result, validated before native publication.
pub const Action = extern struct { color: u32, len: u32, text: [96]u8 };
/// Opaque C-owned interpreter; Zig may only use the declared lifecycle functions.
// zig-audit: acknowledge opaque_type
// reason: The foreign C allocator owns this handle; Zig must not dereference it or infer a layout.
pub const Lua = opaque {};
/// Admit text in the bounded interpreter and return its owning handle.
pub extern "c" fn shell_load(source: [*]const u8, len: usize, out: *ShellConfig) ?*Lua;
/// Destroy the C interpreter and verify its accounted bytes retire.
pub extern "c" fn shell_close(owner: *Lua) void;
/// Evaluate one registered callback and return success only with a valid result.
pub extern "c" fn shell_action(owner: *Lua, handler: i32, count: u32, out: *Action) c_int;
/// Current interpreter allocator bytes, excluding other process storage.
pub extern "c" fn shell_bytes(owner: *Lua) usize;

/// Resolve parent-local fixed rectangles without overlap or overflow.
pub fn layout(c: *const Config) ![max_nodes]render.Rect {
    if (c.count < 2 or c.count > max_nodes) return error.TreeBounds;
    var rects: [max_nodes]render.Rect = undefined;
    var cursors: [max_nodes]u32 = @splat(0);
    rects[0] = .{ .x = 0, .y = 0, .width = c.nodes[0].width, .height = c.nodes[0].height };
    for (c.nodes[0..c.count], 0..) |n, i| {
        if (n.kind == 3 or n.kind == 4) {
            if (2 * n.padding >= n.width or 2 * n.padding_y >= n.height) return error.LayoutPadding;
            cursors[i] = if (n.kind == 3) n.padding else n.padding_y;
        }
        if (i == 0) continue;
        if (n.parent >= i) return error.TreeParent;
        const p = c.nodes[n.parent];
        if (p.kind != 3 and p.kind != 4) return error.TreeParent;
        const row = p.kind == 3;
        const x = if (row) cursors[n.parent] else p.padding;
        const y = if (row) p.padding_y else cursors[n.parent];
        if (x + n.width + p.padding > p.width or y + n.height + p.padding_y > p.height) return error.LayoutOverflow;
        const parent = rects[n.parent];
        rects[i] = .{ .x = parent.x + @as(i32, @intCast(x)), .y = parent.y + @as(i32, @intCast(y)), .width = n.width, .height = n.height };
        cursors[n.parent] += (if (row) n.width else n.height) + p.gap;
    }
    return rects;
}

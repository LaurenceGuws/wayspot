//! Native geometry for the bounded Lua layout compiler.
const std = @import("std");
const RowLayout = @import("wattle_ui").RowLayout;
const RowRange = @import("wattle_ui").RowRange;

/// Trusted lexical Lua compiler source.
pub const source = @embedFile("view.lua");

/// Maximum UTF-8 bytes for one authored caption before presentation overflow.
pub const text_capacity = 128;

// No trailing gap is required after the last painted row. Wattle supplies
// the same slot capacity and paint rectangle, whether or not the list fills it.
fn rowGeometry(args: [4]i64) ?[3]i64 {
    const height = std.math.cast(u16, args[0]) orelse return null;
    const row_height = std.math.cast(u16, args[1]) orelse return null;
    const gap = std.math.cast(u16, args[2]) orelse return null;
    if (height > 8192 or row_height == 0 or row_height > 8192 or gap > 8192) return null;
    const pitch = row_height + gap;
    const complete = (@as(u32, height) + gap) / pitch * pitch;
    const rows = RowLayout.init(.{ .x = 0, .y = 0, .width = 1, .height = complete }, pitch, gap) catch return null;
    const index = std.math.cast(usize, args[3]) orelse return null;
    if (index == 0) return .{ @intCast(rows.count()), 0, 0 };
    const row = rows.row(index - 1) orelse return null;
    return .{ @intCast(rows.count()), row.y, row.height };
}

/// The private VM adapter uses Lua's one-based rows. State and policy remain authored.
pub fn geometry(args: [5]i64) ?[3]i64 {
    switch (args[0]) {
        0 => return rowGeometry(args[1..5].*),
        1 => {
            const total = std.math.cast(usize, args[1]) orelse return null;
            const slots = std.math.cast(usize, args[2]) orelse return null;
            const first = std.math.cast(usize, @max(args[3], 1) - 1) orelse return null;
            const range = RowRange.fit(total, slots, first);
            return .{ @intCast(range.first + 1), @intCast(range.len), @intCast(range.last_start + 1) };
        },
        else => return null,
    }
}

/// Captions are always quoted data. Escape every byte, not just quotes, so
/// compositor-provided text cannot contribute syntax to the bootstrap call.
pub fn literal(out: *std.Io.Writer, bytes: []const u8) !void {
    try out.writeByte('"');
    for (bytes) |byte| try out.print("\\{d:0>3}", .{byte});
    try out.writeByte('"');
}

test "the bounded compiler accepts a caller's action admission without resident services" {
    var vm: Lua = undefined;
    try vm.initWithLibraries(.{ .source_bytes = 64 * 1024, .callbacks = 4 }, .{
        .base = true,
        .string = true,
        .table = true,
        .math = true,
    });
    defer vm.deinit();
    const proof =
        \\local compiler = viewCompiler(function(node)
        \\    if not node.action then return nil end
        \\    assert(node.action.kind == "example")
        \\    return { kind = "accepted", id = node.action.id }
        \\end)
        \\local layout = compiler.modules["wattle.layout"]
        \\local button = compiler.modules["wattle.button"]
        \\local text = compiler.modules["wattle.text"]
        \\local tree = layout.row({ gap = 1, children = {
        \\    button.new({width=10, height=8, action={kind="example", id=4}}),
        \\    text.new({width=7, height=8, text="example"})
        \\}})
        \\local nodes = compiler.compile(tree, 18, 8, 2)
        \\assert(#nodes == 2 and nodes[1].action.kind == "accepted" and nodes[1].action.id == 4)
        \\assert(nodes[2].x == 11 and nodes[2].width == 7 and nodes[2].text == "example")
    ;
    const result = try vm.run(source ++ "\n" ++ proof ++ "\nreturn true");
    try std.testing.expect(result.boolean() orelse false);
    vm.discardResult();
    try std.testing.expectError(error.ScriptRejected, vm.run(source ++ "\n" ++ proof ++ "\nreturn compiler.compile(tree, 18, 8, 1)"));
    try std.testing.expect(std.mem.indexOf(u8, vm.lastDiagnostic(), "view exceeds its painted node limit") != null);
    try std.testing.expectError(error.ScriptRejected, vm.run(source ++ "\n" ++ proof ++ "\ntree.children[1].action.kind = 'unknown'; return compiler.compile(tree, 18, 8, 2)"));
}

const Lua = @import("lua_mod");
const Render = @import("wattle_render");
const Semantics = @import("wattle_ui").semantics;

/// Shared bound for authored nodes and painted hits.
pub const max_nodes = 64;

/// An anchored layer edge. A null edge centers a fixed-size layer.
pub const Edge = enum { top, bottom, left, right };

/// Caller-authored inset border shared by layer and popup roles.
pub const Border = struct {
    width: u32,
    color: u32,

    /// Parse exact authored border width and RGB color.
    pub fn parse(value: Lua.Value) !Border {
        var width: ?u32 = null;
        var color: ?u32 = null;
        var fields = try value.table();
        defer fields.deinit();
        while (fields.next()) |entry| {
            const key = entry.key.string() orelse return error.LayerBorder;
            if (eq(key, "width")) {
                width = try number(entry.value, 64);
            } else if (eq(key, "color")) {
                color = try number(entry.value, 0xffffff);
            } else return error.LayerBorder;
        }
        const thickness = width orelse return error.LayerBorder;
        if (thickness == 0) return error.LayerBorder;
        return .{ .width = thickness, .color = color orelse return error.LayerBorder };
    }
};

/// The shell's two font roles. Renderers own their actual painter instances.
pub const Font = enum { ui, monospace };

/// One copied rectangle with optional paint, text, and click action.
pub fn Node(comptime Action: type, comptime Image: type) type {
    return struct {
        x: u32 = 0,
        y: u32 = 0,
        width: u32 = 0,
        height: u32 = 0,
        /// Explicit logical top, right, bottom, left; null preserves legacy text inset.
        padding: ?[4]u32 = null,
        radius: u32 = 0,
        corner_style: Render.CornerStyle = .circular,
        fill: ?u32 = null,
        fill_opacity: u8 = 255,
        hover: ?u32 = null,
        expanded_fill: ?u32 = null,
        selection_fill: ?u32 = null,
        color: u32 = 0xffffff,
        text_align: enum { left, center, right } = .center,
        overflow: enum { clip, ellipsis } = .clip,
        font: Font = .ui,
        bytes: [text_capacity]u8 = undefined,
        len: usize = 0,
        action: ?Action = null,
        semantic: ?Semantics.Control = null,
        /// Optional owner-defined secondary target ID; the painter never interprets it.
        secondary_id: ?u32 = null,
        image: ?Image = null,
    };
}

/// Bounded frame storage, with native geometry validation and typed host decoding.
pub fn Frame(comptime Action: type, comptime Image: type) type {
    return struct {
        const Self = @This();
        nodes: [max_nodes]Node(Action, Image) = undefined,
        count: usize = 0,

        /// Read one compiled tree; the host owns action/asset fields and their policy.
        pub fn read(value: Lua.Value, width: u32, height: u32, comptime Domain: type, context: *Domain) !Self {
            var frame: Self = .{};
            var nodes = try value.field("nodes");
            defer nodes.deinit();
            var items = try (nodes.value orelse return error.ExpectedTable).array(frame.nodes.len);
            defer items.deinit();
            while (items.next()) |value_node| {
                var node: Node(Action, Image) = .{};
                var fields = try value_node.table();
                defer fields.deinit();
                while (fields.next()) |entry| {
                    const key = entry.key.string() orelse return error.ExpectedConfigKey;
                    if (eq(key, "text")) {
                        const label = try checkedText(entry.value, node.bytes.len);
                        @memcpy(node.bytes[0..label.len], label);
                        node.len = label.len;
                    } else if (eq(key, "semantic_name")) {
                        const name = try Semantics.Name.init(entry.value.string() orelse return error.ExpectedString);
                        node.semantic = .{ .name = name, .role = .button };
                    } else if (eq(key, "padding")) {
                        var sides = try entry.value.array(4);
                        defer sides.deinit();
                        var inset: [4]u32 = undefined;
                        for (&inset) |*side| side.* = try number(sides.next() orelse return error.ViewPadding, 8192);
                        node.padding = inset;
                    } else if (eq(key, "font")) {
                        node.font = std.meta.stringToEnum(Font, entry.value.string() orelse return error.ExpectedString) orelse return error.ViewFont;
                    } else if (eq(key, "overflow")) {
                        node.overflow = std.meta.stringToEnum(@FieldType(Node(Action, Image), "overflow"), entry.value.string() orelse return error.ExpectedString) orelse return error.TextOverflow;
                    } else if (eq(key, "text_align")) {
                        const alignment = entry.value.string() orelse return error.ExpectedString;
                        node.text_align = std.meta.stringToEnum(@FieldType(Node(Action, Image), "text_align"), alignment) orelse return error.TextAlignment;
                    } else if (eq(key, "fill_opacity")) {
                        node.fill_opacity = @intCast(try number(entry.value, 255));
                    } else if (eq(key, "corner_style")) {
                        const style = entry.value.string() orelse return error.ExpectedString;
                        node.corner_style = std.meta.stringToEnum(Render.CornerStyle, style) orelse return error.CornerStyle;
                    } else {
                        matched: {
                            inline for (.{ "x", "y", "width", "height", "radius", "fill", "hover", "expanded_fill", "color", "selection_fill" }) |field| {
                                if (eq(key, field)) {
                                    const color_field = eq(field, "fill") or eq(field, "hover") or eq(field, "expanded_fill") or eq(field, "color") or eq(field, "selection_fill");
                                    @field(node, field) = try number(entry.value, if (color_field) 0xffffff else 8192);
                                    break :matched;
                                }
                            }
                            try Domain.field(context, &node, key, entry.value);
                        }
                    }
                }
                if (node.width == 0 or node.height == 0 or node.x + node.width > width or node.y + node.height > height)
                    return error.NodeOutOfBounds;
                if (node.padding) |pad| {
                    if (pad[1] + pad[3] >= node.width or pad[0] + pad[2] >= node.height) return error.ViewPadding;
                }
                try Domain.finish(context, &node);
                if (node.semantic != null and node.action == null) return error.ViewAction;
                frame.nodes[frame.count] = node;
                frame.count += 1;
            }
            return frame;
        }
    };
}

/// Compare field names without allocating.
pub fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Read a bounded unsigned Lua integer.
pub fn number(value: Lua.Value, max: u32) !u32 {
    const n = value.integer() orelse return error.ExpectedInteger;
    if (n < 0 or n > max) return error.ViewValueBounds;
    return @intCast(n);
}

/// Read a bounded printable UTF-8 caption.
pub fn checkedText(value: Lua.Value, max: usize) ![]const u8 {
    const bytes = value.string() orelse return error.ExpectedString;
    if (bytes.len == 0 or bytes.len > max or !std.unicode.utf8ValidateSlice(bytes)) return error.ViewTextBounds;
    for (bytes) |b| if (b < 32 or b == 127) return error.ViewTextBounds;
    return bytes;
}

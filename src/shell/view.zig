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
    const Lua = @import("lua_mod");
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

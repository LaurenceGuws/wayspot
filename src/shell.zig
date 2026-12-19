//! Loads the Wayspot Lua modules and copies a validated frame across the VM boundary.
const std = @import("std");
const Lua = @import("lua_mod");
const Desktop = @import("shell_desktop.zig");

/// Placement and reservation policy for one authored surface.
pub const Layer = struct {
    output: ?[]const u8 = null,
    edge: enum { top, bottom, left, right } = .bottom,
    width: u32 = 928,
    height: u32 = 52,
    margin: u32 = 0,
    reserve: bool = true,

    /// Copy the layer options while the startup result is borrowed.
    pub fn parse(allocator: std.mem.Allocator, value: Lua.Value) !Layer {
        var config: Layer = .{};
        var has_render = false;
        var fields = try value.table();
        defer fields.deinit();
        while (fields.next()) |entry| {
            const key = entry.key.string() orelse return error.ExpectedConfigKey;
            if (eq(key, "view")) {
                has_render = true;
            } else if (eq(key, "output")) {
                config.output = try allocator.dupe(u8, try checkedText(entry.value, 96));
            } else if (eq(key, "edge")) {
                config.edge = std.meta.stringToEnum(@FieldType(Layer, "edge"), entry.value.string() orelse return error.ExpectedString) orelse return error.LayerEdge;
            } else if (eq(key, "reserve")) {
                config.reserve = entry.value.boolean() orelse return error.ExpectedBoolean;
            } else {
                matched: {
                    inline for (.{ "width", "height", "margin" }) |field| {
                        if (eq(key, field)) {
                            @field(config, field) = try number(entry.value, if (eq(field, "margin")) 64 else 4096);
                            break :matched;
                        }
                    }
                    return error.UnknownField;
                }
            }
        }
        if (!has_render or config.width == 0 or config.height == 0 or @as(u64, config.width) * config.height > 4 * 1024 * 1024)
            return error.LayerConfig;
        return config;
    }
};

/// One copied rectangle with optional paint, text, and click action.
pub const Node = struct {
    x: u32 = 0,
    y: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    radius: u32 = 0,
    fill: ?u32 = null,
    hover: ?u32 = null,
    color: u32 = 0xffffff,
    bytes: [128]u8 = undefined,
    len: usize = 0,
    action: ?Desktop.Target = null,
};

/// Bounded, validated geometry shared by painting and hit testing.
pub const Frame = struct {
    nodes: [64]Node = undefined,
    count: usize = 0,

    fn read(value: Lua.Value, width: u32, height: u32) !Frame {
        var frame: Frame = .{};
        var items = try value.array(frame.nodes.len);
        defer items.deinit();
        while (items.next()) |value_node| {
            var node: Node = .{};
            var fields = try value_node.table();
            defer fields.deinit();
            while (fields.next()) |entry| {
                const key = entry.key.string() orelse return error.ExpectedConfigKey;
                if (eq(key, "text")) {
                    const label = try checkedText(entry.value, node.bytes.len);
                    @memcpy(node.bytes[0..label.len], label);
                    node.len = label.len;
                } else if (eq(key, "action")) {
                    node.action = try action(entry.value);
                } else {
                    matched: {
                        inline for (.{ "x", "y", "width", "height", "radius", "fill", "hover", "color" }) |field| {
                            if (eq(key, field)) {
                                const color_field = eq(field, "fill") or eq(field, "hover") or eq(field, "color");
                                @field(node, field) = try number(entry.value, if (color_field) 0xffffff else 4096);
                                break :matched;
                            }
                        }
                        return error.UnknownField;
                    }
                }
            }
            if (node.width == 0 or node.height == 0 or node.x + node.width > width or node.y + node.height > height)
                return error.NodeOutOfBounds;
            frame.nodes[frame.count] = node;
            frame.count += 1;
        }
        return frame;
    }
};

/// Install restricted libraries and Wayspot imports before reading user config.
pub fn init(vm: *Lua) !void {
    try vm.initWithLibraries(.{ .source_bytes = 32 * 1024 }, .{
        .base = true,
        .string = true,
        .table = true,
        .math = true,
    });
    errdefer vm.deinit();
    const loaded = try vm.run(@embedFile("shell.lua"));
    if (loaded.boolean() != true) return error.ShellBootstrap;
    vm.discardResult();
}

/// Install the authored view under private bootstrap entry points. The config
/// is evaluated once. The derived frame is evaluated only on a state change.
pub fn configure(vm: *Lua, allocator: std.mem.Allocator, config: []const u8) !Lua.Value {
    const wrapped = try std.fmt.allocPrint(allocator,
        \\local compile = __wayspot_compile
        \\local config = (function()
        \\{s}
        \\end)()
        \\if type(config) == "table" and type(config.layer) == "table" then
        \\    local layer = config.layer
        \\    assert(type(layer.view) == "function", "layer.view must be a function")
        \\    local view, width, height = layer.view, layer.width or 928, layer.height or 52
        \\    __wayspot_frame = function(state)
        \\        return compile(view, state, width, height)
        \\    end
        \\end
        \\return config
    , .{config});
    defer allocator.free(wrapped);
    return vm.run(wrapped);
}

/// Captions are always quoted data. Escape every byte, not just quotes, so
/// compositor-provided text cannot contribute syntax to the bootstrap call.
fn literal(out: *std.Io.Writer, bytes: []const u8) !void {
    try out.writeByte('"');
    for (bytes) |byte| try out.print("\\{d:0>3}", .{byte});
    try out.writeByte('"');
}

/// Rebuild the view from the latest desktop state, not from a paint callback.
pub fn renderFrame(vm: *Lua, layer: Layer, snapshot: *const Desktop.Snapshot) !Frame {
    var storage: [24 * 1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&storage);
    try out.writeAll("return __wayspot_frame({ workspaces = {");
    for (snapshot.workspaces[0..snapshot.workspace_count]) |workspace| try out.print(
        "{{id={d},active={},occupied={}}},",
        .{ workspace.id, workspace.id == snapshot.workspace, workspace.occupied },
    );
    try out.writeAll("}, windows = {");
    for (snapshot.windows[0..snapshot.window_count]) |window| {
        try out.print("{{id={d},active={},title=", .{ window.id, window.id == snapshot.focused });
        try literal(&out, window.text());
        try out.writeAll("},");
    }
    try out.writeAll("} })");
    const value = try vm.run(out.buffered());
    defer vm.discardResult();
    return Frame.read(value, layer.width, layer.height);
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn number(value: Lua.Value, max: u32) !u32 {
    const n = value.integer() orelse return error.ExpectedInteger;
    if (n < 0 or n > max) return error.ViewValueBounds;
    return @intCast(n);
}

fn checkedText(value: Lua.Value, max: usize) ![]const u8 {
    const bytes = value.string() orelse return error.ExpectedString;
    if (bytes.len == 0 or bytes.len > max or !std.unicode.utf8ValidateSlice(bytes)) return error.ViewTextBounds;
    for (bytes) |b| if (b < 32 or b == 127) return error.ViewTextBounds;
    return bytes;
}

fn action(value: Lua.Value) !Desktop.Target {
    var fields = try value.table();
    defer fields.deinit();
    var kind: ?@FieldType(Desktop.Target, "kind") = null;
    var id: ?u64 = null;
    while (fields.next()) |entry| {
        const key = entry.key.string() orelse return error.ExpectedConfigKey;
        if (eq(key, "kind")) {
            kind = std.meta.stringToEnum(@FieldType(Desktop.Target, "kind"), entry.value.string() orelse return error.ExpectedString);
        } else if (eq(key, "id")) {
            const n = entry.value.integer() orelse return error.ExpectedInteger;
            if (n < 0) return error.ViewAction;
            id = @intCast(n);
        } else return error.UnknownField;
    }
    return .{ .kind = kind orelse return error.ViewAction, .id = id orelse return error.ViewAction };
}

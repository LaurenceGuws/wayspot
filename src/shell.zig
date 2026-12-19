//! Loads the Wayspot Lua modules and copies a validated frame across the VM boundary.
const std = @import("std");
const Lua = @import("lua_mod");
const Snowman = @import("snowman.zig");

/// Placement and reservation policy for one authored surface.
pub const Layer = struct {
    output: ?[]const u8 = null,
    edge: enum { top, bottom, left, right } = .bottom,
    width: u32 = 928,
    height: u32 = 52,
    margin: u32 = 0,
    reserve: bool = true,
    view: Lua.Callback,

    /// Copy the layer options while the startup result is borrowed.
    pub fn parse(allocator: std.mem.Allocator, vm: *Lua, value: Lua.Value) !Layer {
        var config: Layer = .{ .view = undefined };
        var has_render = false;
        var fields = try value.table();
        defer fields.deinit();
        while (fields.next()) |entry| {
            const key = entry.key.string() orelse return error.ExpectedConfigKey;
            if (eq(key, "view")) {
                config.view = try vm.retain(entry.value);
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
    action: ?Snowman.Target = null,
};

/// Bounded, validated geometry shared by painting and hit testing.
pub const Frame = struct {
    nodes: [64]Node = undefined,
    count: usize = 0,
    snowman: bool = false,

    fn read(value: Lua.Value, width: u32, height: u32) !Frame {
        var frame: Frame = .{};
        {
            var use = try value.field("snowman");
            defer use.deinit();
            frame.snowman = (use.value orelse return error.ExpectedBoolean).boolean() orelse return error.ExpectedBoolean;
        }
        var nodes = try value.field("nodes");
        defer nodes.deinit();
        var items = try (nodes.value orelse return error.ExpectedTable).array(frame.nodes.len);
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

/// Private interpreter and bootstrap, owned by one resident.
pub const Runtime = struct {
    vm: Lua,
    bootstrap: Lua.Callback,

    /// Keep the runtime at a stable address for its VM and callback lifetime.
    pub fn init(self: *Runtime) !void {
        try self.vm.initWithLibraries(.{ .source_bytes = 32 * 1024, .callbacks = 2 }, .{
            .base = true,
            .string = true,
            .table = true,
            .math = true,
        });
        errdefer self.vm.deinit();
        self.bootstrap = try self.vm.retain(try self.vm.run(@embedFile("shell.lua")));
        self.vm.discardResult();
    }

    /// Retire all borrowed values and private callbacks with the interpreter.
    pub fn deinit(self: *Runtime) void {
        self.vm.deinit();
    }

    /// Load the user's text as its own chunk, not as text in the trusted bootstrap.
    pub fn configure(self: *Runtime, source: []const u8) !Lua.Value {
        // zig-audit: acknowledge discard
        // reason: runWithEnvironment consumes the retained factory's result slot.
        _ = try self.vm.call(self.bootstrap, 0, 100_000);
        const config = try self.vm.runWithEnvironment(source);
        var fields = try config.table();
        fields.deinit();
        return self.vm.callWithResult(self.bootstrap, 100_000);
    }
};

/// Captions are always quoted data. Escape every byte, not just quotes, so
/// compositor-provided text cannot contribute syntax to the bootstrap call.
fn literal(out: *std.Io.Writer, bytes: []const u8) !void {
    try out.writeByte('"');
    for (bytes) |byte| try out.print("\\{d:0>3}", .{byte});
    try out.writeByte('"');
}

/// Rebuild the view from the latest desktop state, not from a paint callback.
pub fn renderFrame(runtime: *Runtime, layer: Layer, snapshot: ?*const Snowman.Snapshot) !Frame {
    const vm = &runtime.vm;
    var storage: [24 * 1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&storage);
    if (snapshot) |data| {
        try out.writeAll("return { workspaces = {");
        for (data.workspaces[0..data.workspace_count]) |workspace| try out.print(
            "{{id={d},active={},occupied={}}},",
            .{ workspace.id, workspace.id == data.workspace, workspace.occupied },
        );
        try out.writeAll("}, windows = {");
        for (data.windows[0..data.window_count]) |window| {
            try out.print("{{id={d},active={},title=", .{ window.id, window.id == data.focused });
            try literal(&out, window.text());
            try out.writeAll("},");
        }
        try out.writeAll("} }");
    } else try out.writeAll("return nil");
    // zig-audit: acknowledge discard
    // reason: The retained callback consumes this protected chunk's result slot.
    _ = try vm.run(out.buffered());
    defer vm.discardResult();
    const value = try vm.callWithResult(layer.view, 100_000);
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

fn action(value: Lua.Value) !Snowman.Target {
    var fields = try value.table();
    defer fields.deinit();
    var kind: ?@FieldType(Snowman.Target, "kind") = null;
    var id: ?u64 = null;
    while (fields.next()) |entry| {
        const key = entry.key.string() orelse return error.ExpectedConfigKey;
        if (eq(key, "kind")) {
            kind = std.meta.stringToEnum(@FieldType(Snowman.Target, "kind"), entry.value.string() orelse return error.ExpectedString);
        } else if (eq(key, "id")) {
            const n = entry.value.integer() orelse return error.ExpectedInteger;
            if (n < 0) return error.ViewAction;
            id = @intCast(n);
        } else return error.UnknownField;
    }
    return .{ .kind = kind orelse return error.ViewAction, .id = id orelse return error.ViewAction };
}

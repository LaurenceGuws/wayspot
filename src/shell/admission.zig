//! Product-owned schema. Lua borrows never escape admission; only function slots do.
const std = @import("std");
const abi = @import("composition.zig");
const Lua = @import("lua_mod");
const Value = Lua.Value;
const eql = std.mem.eql;

/// Stable generation-local interpreter.
pub const Owner = Lua;

/// Admit a complete source or release the stable interpreter.
pub fn load(allocator: std.mem.Allocator, source: []const u8, out: *abi.ShellConfig) !*Owner {
    if (source.len == 0 or source.len > 65536) return error.InvalidSourceSize;
    const vm = try allocator.create(Owner);
    errdefer allocator.destroy(vm);
    try vm.initWithLibraries(.{ .callbacks = (abi.max_templates + 2) * abi.max_nodes }, .{ .base = true, .string = true, .table = true, .math = true });
    errdefer vm.deinit();
    errdefer report(vm);
    const constructors = try vm.run(@embedFile("constructors.lua"));
    // A trusted definition-only chunk must return no value.
    std.debug.assert(constructors.string() == null and constructors.integer() == null);
    const root = try vm.run(source);
    out.* = std.mem.zeroes(abi.ShellConfig);
    try parseShell(vm, root, out);
    vm.discardResult();
    return vm;
}

/// Retire all callbacks and free the stable owner.
pub fn close(allocator: std.mem.Allocator, vm: *Owner) void {
    vm.deinit();
    allocator.destroy(vm);
}

/// Protected evaluation followed by product-owned result validation.
pub fn action(vm: *Owner, slot: u16, count: u32) !abi.Action {
    errdefer report(vm);
    const v = try vm.call(.{ .owner = vm, .slot = slot }, count, 10000);
    try fields(v, &.{ "color", "text" });
    var out = std.mem.zeroes(abi.Action);
    out.color = try integer(v, "color", 0, 0xffffff);
    out.len = try text(v, "text", &out.text);
    return out;
}

fn report(vm: *const Owner) void {
    if (vm.lastDiagnostic().len != 0) std.log.warn("LUA_REFUSAL {s}", .{vm.lastDiagnostic()});
}

fn fields(v: Value, allowed: []const []const u8) !void {
    var it = try v.table();
    defer it.deinit();
    while (it.next()) |entry| {
        const key = entry.key.string() orelse return error.UnknownField;
        for (allowed) |name| {
            if (eql(u8, key, name)) break;
        } else return error.UnknownField;
    }
}

fn integer(v: Value, key: []const u8, min: u32, max: u32) !u32 {
    var f = try v.field(key);
    defer f.deinit();
    const n = (f.value orelse return error.RequiredField).integer() orelse return error.ExpectedInteger;
    if (n < min or n > max) return error.IntegerBounds;
    return @intCast(n);
}
fn optionalInteger(v: Value, key: []const u8, fallback: u32, max: u32) !u32 {
    var f = try v.field(key);
    defer f.deinit();
    const n = (f.value orelse return fallback).integer() orelse return error.ExpectedInteger;
    if (n < 0 or n > max) return error.IntegerBounds;
    return @intCast(n);
}
fn signedInteger(v: Value, key: []const u8) !i32 {
    var f = try v.field(key);
    defer f.deinit();
    return std.math.cast(i32, (f.value orelse return error.RequiredField).integer() orelse return error.ExpectedInteger) orelse error.IntegerBounds;
}
fn boundedString(v: Value, out: []u8) !u32 {
    const bytes = v.string() orelse return error.ExpectedString;
    if (bytes.len == 0 or bytes.len >= out.len or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.TextBounds;
    @memcpy(out[0..bytes.len], bytes);
    return @intCast(bytes.len);
}
fn text(v: Value, key: []const u8, out: []u8) !u32 {
    var f = try v.field(key);
    defer f.deinit();
    return boundedString(f.value orelse return error.RequiredField, out);
}
fn absent(v: Value, key: []const u8) !bool {
    var f = try v.field(key);
    defer f.deinit();
    return f.value == null;
}
fn builtinBinding(name: []const u8) u32 {
    for ([_][]const u8{ "clock", "picker_receipt", "notification_summary", "notification_body", "picker_visible" }, 1..) |key, i| {
        if (eql(u8, key, name)) return @intCast(i);
    }
    return 0;
}
fn propertyBinding(shell: *const abi.ShellConfig, name: []const u8) u32 {
    for (shell.properties[0..shell.property_count], 0..) |*p, i| {
        if (eql(u8, p.name[0..p.name_len], name)) return abi.property_base + @as(u32, @intCast(i));
    }
    return 0;
}
fn parseProperty(v: Value, shell: *abi.ShellConfig) !void {
    try fields(v, &.{ "name", "initial", "min", "max" });
    if (shell.property_count >= abi.max_properties) return error.PropertyBounds;
    const p = &shell.properties[shell.property_count];
    p.name_len = try text(v, "name", &p.name);
    const name = p.name[0..p.name_len];
    for (name, 0..) |c, i| {
        if (!std.ascii.isAlphabetic(c) and c != '_' and !(i != 0 and std.ascii.isDigit(c))) return error.InvalidPropertyName;
    }
    if (builtinBinding(name) != 0 or propertyBinding(shell, name) != 0) return error.DuplicateProperty;
    p.initial = try signedInteger(v, "initial");
    p.min = try signedInteger(v, "min");
    p.max = try signedInteger(v, "max");
    if (p.min > p.max or p.initial < p.min or p.initial > p.max) return error.PropertyBounds;
    shell.property_count += 1;
}
fn namedProperty(v: Value, shell: *const abi.ShellConfig) !u32 {
    var f = try v.field("property");
    defer f.deinit();
    const name = (f.value orelse return error.RequiredField).string() orelse return error.ExpectedString;
    const binding = propertyBinding(shell, name);
    return if (binding != 0) binding else error.UnknownProperty;
}
fn parseWhen(v: Value, shell: *const abi.ShellConfig, n: *abi.Node, dynamic: bool) !void {
    var f = try v.field("when");
    defer f.deinit();
    const condition = f.value orelse return;
    if (!dynamic) return error.InvalidCondition;
    try fields(condition, &.{ "property", "equals", "at_least" });
    n.when_binding = try namedProperty(condition, shell);
    const eq = !try absent(condition, "equals");
    if (eq == !try absent(condition, "at_least")) return error.InvalidCondition;
    n.when_op = if (eq) abi.when_equals else abi.when_at_least;
    n.when_value = try signedInteger(condition, if (eq) "equals" else "at_least");
}
fn dimension(v: Value, key: []const u8, min: u32, max: u32, flexible: bool, allow_fit: bool, mode: *u32) !u32 {
    var f = try v.field(key);
    defer f.deinit();
    const item = f.value orelse return error.RequiredField;
    if (flexible) {
        if (item.string()) |symbol| {
            if (eql(u8, symbol, "fill")) {
                mode.* = 2;
                return min;
            }
            if (allow_fit and eql(u8, symbol, "fit")) {
                mode.* = 1;
                return min;
            }
        }
    }
    const n = item.integer() orelse return error.ExpectedInteger;
    if (n < min or n > max) return error.IntegerBounds;
    return @intCast(n);
}
fn nodeFields(v: Value, kind: u32, depth: usize) !void {
    const allowed: []const []const u8 = switch (kind) {
        3, 4 => if (depth == 0) &.{ "kind", "id", "width", "height", "color", "output", "padding", "padding_y", "gap", "children" } else &.{ "kind", "id", "width", "height", "color", "padding", "padding_y", "gap", "children", "when" },
        1 => &.{ "kind", "id", "width", "max_width", "height", "color", "foreground", "inset_x", "inset_y", "wrap", "bind", "text", "when" },
        2 => blk: {
            var f = try v.field("action");
            defer f.deinit();
            if (f.value) |item| {
                if (item.string()) |name| {
                    if (eql(u8, name, "workspace_focus")) break :blk &.{ "kind", "id", "width", "max_width", "height", "color", "foreground", "inset_x", "inset_y", "text", "action", "on_click", "adjust", "when", "active_color", "occupied_color" };
                }
            }
            break :blk &.{ "kind", "id", "width", "max_width", "height", "color", "foreground", "inset_x", "inset_y", "text", "action", "on_click", "adjust", "when" };
        },
        8 => &.{ "kind", "id", "width", "height", "color", "foreground" },
        else => &.{ "kind", "id", "width", "height", "color" },
    };
    try fields(v, allowed);
}
const ParseError = error{
    ExpectedTable,
    OutOfMemory,
    SparseArray,
    ArrayBounds,
    ExpectedFunction,
    CallbackLimit,
    ScriptRejected,
    InstructionLimit,
    UnknownField,
    RequiredField,
    ExpectedInteger,
    IntegerBounds,
    ExpectedString,
    TextBounds,
    PropertyBounds,
    InvalidPropertyName,
    DuplicateProperty,
    UnknownProperty,
    InvalidCondition,
    ChildBounds,
    InvalidRecordItem,
    TreeBounds,
    DuplicateComponent,
    InvalidDimension,
    InvalidBinding,
    InvalidAction,
};

fn parseItems(vm: *Owner, v: Value, shell: *const abi.ShellConfig, config: *abi.Config, parent: u32, depth: usize, dynamic: bool, repeated: u32, record: u32) ParseError!void {
    var items = try v.array(abi.max_nodes);
    defer items.deinit();
    if (items.len == 0 or (record == abi.tray_activate_action and items.len > 12)) return error.ChildBounds;
    if (repeated != 0) {
        const p = &shell.properties[repeated - abi.property_base];
        if (p.min < 0 or p.max > items.len) return error.PropertyBounds;
    }
    while (items.next()) |item| {
        const child = config.count;
        try parseNode(vm, item, shell, config, parent, depth + 1, dynamic);
        const n = &config.nodes[child];
        if (repeated != 0) {
            if (n.when_op != 0) return error.InvalidCondition;
            n.when_binding = repeated;
            n.when_op = abi.when_at_least;
            n.when_value = @intCast(items.cursor);
        }
        if (record != 0) {
            if (n.kind != 2 or n.action != record or n.when_op != 0) return error.InvalidRecordItem;
            n.record_slot = @intCast(items.cursor);
        }
    }
}
fn parseChildren(vm: *Owner, v: Value, shell: *const abi.ShellConfig, config: *abi.Config, parent: u32, depth: usize, dynamic: bool) !void {
    var f = try v.field("children");
    defer f.deinit();
    const children = f.value orelse return error.RequiredField;
    {
        var repeat = try children.field("repeat_children");
        defer repeat.deinit();
        if (repeat.value) |item| {
            if (!dynamic or item.boolean() != true) return error.InvalidCondition;
            try fields(children, &.{ "repeat_children", "property", "items" });
            const binding = try namedProperty(children, shell);
            var items = try children.field("items");
            defer items.deinit();
            return parseItems(vm, items.value orelse return error.RequiredField, shell, config, parent, depth, dynamic, binding, 0);
        }
    }
    {
        var record = try children.field("record_children");
        defer record.deinit();
        if (record.value) |item| {
            if (!dynamic) return error.InvalidRecordItem;
            const name = item.string() orelse return error.ExpectedString;
            const id: u32 = if (eql(u8, name, "windows")) abi.window_focus_action else if (eql(u8, name, "workspaces")) abi.workspace_focus_action else if (eql(u8, name, "tray")) abi.tray_activate_action else return error.InvalidRecordItem;
            try fields(children, &.{ "record_children", "items" });
            var items = try children.field("items");
            defer items.deinit();
            return parseItems(vm, items.value orelse return error.RequiredField, shell, config, parent, depth, dynamic, 0, id);
        }
    }
    return parseItems(vm, children, shell, config, parent, depth, dynamic, 0, 0);
}
fn parseNode(vm: *Owner, v: Value, shell: *const abi.ShellConfig, config: *abi.Config, parent: u32, depth: usize, dynamic: bool) !void {
    if (depth > 6 or config.count >= abi.max_nodes) return error.TreeBounds;
    const index = config.count;
    config.count += 1;
    const n = &config.nodes[index];
    n.parent = parent;
    n.kind = try integer(v, "kind", 1, 8);
    try nodeFields(v, n.kind, depth);
    n.key = try integer(v, "id", 1, std.math.maxInt(u32));
    for (config.nodes[0..index]) |prior| {
        if (prior.key == n.key) return error.DuplicateComponent;
    }
    const flex = dynamic and depth > 0 and n.kind <= 4;
    const container = n.kind == 3 or n.kind == 4;
    n.width = try dimension(v, "width", if (n.kind == 8) 4 else 24, 1280, flex, true, &n.width_mode);
    n.height = try dimension(v, "height", 20, 520, flex, container, &n.height_mode);
    if (n.kind <= 2) {
        if (n.width_mode == 1) n.width = try integer(v, "max_width", 24, 1280) else if (!try absent(v, "max_width")) return error.InvalidDimension;
    }
    n.color = try integer(v, "color", 0, 0xffffff);
    try parseWhen(v, shell, n, dynamic);
    if (container) {
        n.padding = try integer(v, "padding", 0, 24);
        n.padding_y = try optionalInteger(v, "padding_y", n.padding, 24);
        n.gap = try integer(v, "gap", 0, 24);
        return parseChildren(vm, v, shell, config, index, depth, dynamic);
    }
    n.foreground = try optionalInteger(v, "foreground", 0xf4f4f4, 0xffffff);
    if (n.kind >= 5) return;
    n.inset_x = try optionalInteger(v, "inset_x", 6, 24);
    n.inset_y = try optionalInteger(v, "inset_y", 1, 24);
    if (n.width_mode == 1 and n.width <= 2 * n.inset_x) return error.InvalidDimension;
    n.wrap = try optionalInteger(v, "wrap", 0, 1);
    {
        var binding = try v.field("bind");
        defer binding.deinit();
        if (binding.value) |item| {
            if (n.kind != 1) return error.InvalidBinding;
            const name = item.string() orelse return error.ExpectedString;
            n.binding = builtinBinding(name);
            if (n.binding == 0) n.binding = propertyBinding(shell, name);
            if (n.binding == 0) return error.InvalidBinding;
        }
    }
    if (n.binding == 0) n.len = try text(v, "text", &n.text);
    if (n.kind != 2) return;
    {
        var adjust = try v.field("adjust");
        defer adjust.deinit();
        if (adjust.value) |item| {
            try fields(item, &.{ "property", "delta" });
            n.adjust_binding = try namedProperty(item, shell);
            n.delta = try signedInteger(item, "delta");
            if (n.delta == 0 or !try absent(v, "action") or !try absent(v, "on_click")) return error.InvalidAction;
            n.action = abi.adjust_action;
            return;
        }
    }
    var act = try v.field("action");
    defer act.deinit();
    var click = try v.field("on_click");
    defer click.deinit();
    if (act.value) |item| {
        if (click.value != null) return error.InvalidAction;
        const name = item.string() orelse return error.ExpectedString;
        n.action = if (eql(u8, name, "picker")) 2 else if (dynamic and eql(u8, name, "window_focus")) abi.window_focus_action else if (dynamic and eql(u8, name, "workspace_focus")) abi.workspace_focus_action else if (dynamic and eql(u8, name, "tray_activate")) abi.tray_activate_action else return error.InvalidAction;
        if (n.action == abi.tray_activate_action and n.width_mode == 1) return error.InvalidDimension;
        if (n.action == abi.workspace_focus_action) {
            n.active_color = try optionalInteger(v, "active_color", n.color, 0xffffff);
            n.occupied_color = try optionalInteger(v, "occupied_color", n.color, 0xffffff);
        }
    } else {
        const cb = try vm.retain(click.value orelse return error.RequiredField);
        n.action = 1;
        n.handler = cb.slot;
    }
}
fn parseTemplate(vm: *Owner, v: Value, shell: *const abi.ShellConfig, t: *abi.Template, dynamic: bool) !void {
    {
        var output = try v.field("output");
        defer output.deinit();
        if (output.value) |item| {
            t.selector_len = try boundedString(item, &t.selector);
        } else {
            t.selector[0] = '*';
            t.selector_len = 1;
        }
    }
    try parseNode(vm, v, shell, &t.config, std.math.maxInt(u32), 0, dynamic);
    for (t.config.nodes[0..t.config.count]) |n| {
        if ((n.action == abi.window_focus_action or n.action == abi.workspace_focus_action or n.action == abi.tray_activate_action) and n.record_slot == 0) return error.InvalidRecordItem;
    }
    const root = t.config.nodes[0];
    if ((root.kind != 3 and root.kind != 4) or root.width < 200 or root.height < 32) return error.InvalidRoot;
}
fn parseShell(vm: *Owner, v: Value, out: *abi.ShellConfig) !void {
    try fields(v, &.{ "shell", "properties", "panels", "picker", "notification", "clipboard" });
    {
        var marker = try v.field("shell");
        defer marker.deinit();
        if ((marker.value orelse return error.InvalidRoot).boolean() != true) return error.InvalidRoot;
    }
    {
        var props = try v.field("properties");
        defer props.deinit();
        if (props.value) |item| {
            var entries = try item.array(abi.max_properties);
            defer entries.deinit();
            while (entries.next()) |entry| try parseProperty(entry, out);
        }
    }
    {
        var panels = try v.field("panels");
        defer panels.deinit();
        if (panels.value) |item| {
            var entries = try item.array(abi.max_templates);
            defer entries.deinit();
            while (entries.next()) |entry| {
                const t = &out.templates[out.count];
                try parseTemplate(vm, entry, out, t, true);
                for (out.templates[0..out.count]) |*prior| {
                    if (eql(u8, prior.selector[0..prior.selector_len], t.selector[0..t.selector_len])) return error.DuplicateSelector;
                }
                out.count += 1;
            }
        }
    }
    {
        var picker = try v.field("picker");
        defer picker.deinit();
        if (picker.value) |item| {
            try parseTemplate(vm, item, out, &out.picker, false);
            out.has_picker = 1;
        }
    }
    {
        var clipboard = try v.field("clipboard");
        defer clipboard.deinit();
        if (clipboard.value) |item| {
            try fields(item, &.{ "width", "height", "list_width", "background", "pane", "selected" });
            const width = try integer(item, "width", 620, 1100);
            out.clipboard = .{
                .width = width,
                .height = try integer(item, "height", 320, 600),
                .list_width = try integer(item, "list_width", 225, width - 275),
                .background = try optionalInteger(item, "background", 0x121218, 0xffffff),
                .pane = try optionalInteger(item, "pane", 0x1d212b, 0xffffff),
                .selected = try optionalInteger(item, "selected", 0x315070, 0xffffff),
            };
        }
    }
    {
        var notification = try v.field("notification");
        defer notification.deinit();
        if (notification.value) |item| {
            try parseTemplate(vm, item, out, &out.notification, false);
            out.has_notification = 1;
        }
    }
}

test "schema retains callbacks independently of their parsed tree" {
    var config: abi.ShellConfig = undefined;
    const source = "return Shell{panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Button{id=2,width=80,height=30,color=0,text='Start',on_click=function(n) return {color=n,text=tostring(n)} end}}}}}";
    const vm = try load(std.testing.allocator, source, &config);
    defer close(std.testing.allocator, vm);
    const slot = config.templates[0].config.nodes[1].handler;
    const first = try action(vm, slot, 7);
    try std.testing.expectEqual(@as(u32, 7), first.color);
    try std.testing.expectEqualStrings("7", first.text[0..first.len]);
    const second = try action(vm, slot, 9);
    try std.testing.expectEqualStrings("9", second.text[0..second.len]);
}

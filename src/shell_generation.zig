//! One admitted generation; native plans are values, Lua survives only for actual callbacks.
const std = @import("std");
const abi = @import("shell_composition.zig");
const render = @import("wattle_render");
const shm = @import("ui/surface.zig");
const picker = @import("picker/composition.zig");
const PickerLayout = @import("picker/geometry.zig").Layout;
const NotificationPlan = @import("notifications/composition.zig").Plan;

/// Per-output native instance of the admitted presentation and callback counters.
pub const Composition = struct {
    config: abi.Config,
    rects: [abi.max_nodes]render.Rect,
    counts: [abi.max_nodes]u32 = @splat(0),
    /// Return whether this instance requires a native binding.
    pub fn binds(self: *const Composition, binding: u32) bool {
        for (self.config.nodes[0..self.config.count]) |n| if (n.binding == binding) return true;
        return false;
    }
    /// Logical panel extent from the admitted root.
    pub fn extent(self: *const Composition) shm.Extent {
        return .{ .width = self.config.nodes[0].width, .height = self.config.nodes[0].height };
    }
};

const PanelTemplate = struct {
    template: abi.Template,
    rects: [abi.max_nodes]render.Rect,
};

/// Own the admitted templates, plans and optional callback VM.
pub const Generation = struct {
    allocator: std.mem.Allocator,
    lua: ?*abi.Lua,
    panels: []PanelTemplate,
    picker_plan: ?PickerLayout,
    notification_plan: ?NotificationPlan,

    /// Read and admit one bounded regular configuration file.
    pub fn load(init: std.process.Init, path: []const u8) !Generation {
        const storage = try init.gpa.alloc(u8, 65537);
        defer init.gpa.free(storage);
        const code = try @import("config_file.zig").read(init.io, path, storage);
        return fromSource(init.gpa, code);
    }

    /// Admit one complete shell atomically or release all staged resources.
    pub fn fromSource(allocator: std.mem.Allocator, code: []const u8) !Generation {
        var config: abi.ShellConfig = undefined;
        const lua = abi.shell_load(code.ptr, code.len, &config) orelse return error.ConfigRefused;
        errdefer abi.shell_close(lua);
        const panels = try allocator.alloc(PanelTemplate, config.count);
        errdefer allocator.free(panels);
        var needs_vm = false;
        for (config.templates[0..config.count], panels) |*t, *dst| {
            if (!std.unicode.utf8ValidateSlice(t.selector[0..t.selector_len])) return error.InvalidSelector;
            for (t.config.nodes[0..t.config.count]) |n| {
                if (n.kind > 4 or n.height > 120 or n.binding > 2 or n.wrap != 0) return error.UnsupportedPanelBinding;
                if (!std.unicode.utf8ValidateSlice(n.text[0..n.len])) return error.InvalidText;
                if (n.action == 1) needs_vm = true;
            }
            dst.* = .{ .template = t.*, .rects = try abi.layout(&t.config) };
        }
        const picker_plan = if (config.has_picker != 0) try picker.fromTemplate(&config.picker) else null;
        const notification_plan = if (config.has_notification != 0) try NotificationPlan.fromTemplate(&config.notification) else null;
        if (!needs_vm) abi.shell_close(lua);
        return .{ .allocator = allocator, .lua = if (needs_vm) lua else null, .panels = panels, .picker_plan = picker_plan, .notification_plan = notification_plan };
    }

    /// Release templates and the optional retained interpreter.
    pub fn close(self: *Generation) void {
        self.retireCallbacks();
        self.allocator.free(self.panels);
        self.* = undefined;
    }

    /// Release the VM permanently when panel ownership fails. Native role
    /// plans remain valid; no callback may be admitted after retirement.
    pub fn retireCallbacks(self: *Generation) void {
        if (self.lua) |vm| abi.shell_close(vm);
        self.lua = null;
    }

    /// Report interpreter allocation bytes, zero for a native-only generation.
    pub fn liveBytes(self: *const Generation) usize {
        return if (self.lua) |vm| abi.shell_bytes(vm) else 0;
    }

    /// Prefer exact output name over the wildcard template.
    pub fn select(self: *const Generation, name: []const u8) ?usize {
        var wildcard: ?usize = null;
        for (self.panels, 0..) |*p, i| {
            const t = &p.template;
            const key = t.selector[0..t.selector_len];
            if (std.mem.eql(u8, key, "*")) wildcard = i else if (std.mem.eql(u8, key, name)) return i;
        }
        return wildcard;
    }

    /// Copy a template into independent native per-output state.
    pub fn instantiate(self: *const Generation, i: usize) Composition {
        return .{ .config = self.panels[i].template.config, .rects = self.panels[i].rects };
    }
};

test "unified static plans share one admission and retire interpreter" {
    const source = "local picker=(function() " ++ @embedFile("picker/picker.lua") ++ " end)()\nlocal notification=(function() " ++ @embedFile("notifications/notification.lua") ++ " end)()\nreturn Shell{picker=picker,notification=notification,panels={}}";
    var g = try Generation.fromSource(std.testing.allocator, source);
    defer g.close();
    try std.testing.expect(g.picker_plan != null and g.notification_plan != null and g.panels.len == 0 and g.lua == null and g.liveBytes() == 0);
    try std.testing.expectEqualDeep(@as(PickerLayout, .{}), g.picker_plan.?);
    try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, "return Shell{notifications={}}"));
    try std.testing.expectError(error.PickerRoleExtent, Generation.fromSource(std.testing.allocator, "return Shell{picker=Panel{id=1,width=420,height=120,padding=0,gap=0,color=0,children={Label{id=2,width=24,height=20,color=0,text='x'}}}}"));
}

test "unified native-capability-only panel keeps no interpreter" {
    const source = "return Shell{panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Button{id=2,width=100,height=30,color=0,text='Picker',action='picker'}}}}}";
    var g = try Generation.fromSource(std.testing.allocator, source);
    defer g.close();
    try std.testing.expect(g.panels.len == 1 and g.lua == null and g.liveBytes() == 0);
    try std.testing.expectEqual(@as(?usize, 0), g.select("any-output"));
}

test "shell admits only dense well-formed role definitions and restricted Lua" {
    const invalid = [_][]const u8{
        "return Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Label{id=2,width=30,height=20,color=0,text='x'}}}",
        "return Shell{panels={[2]=Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Label{id=2,width=30,height=20,color=0,text='x'}}}}}",
        "return Shell{panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Label{id=2,width=30,height=20,color=0,text='x',colour=1}}}}}",
        "return Shell{panels={[1]=Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Label{id=2,width=30,height=20,color=0,text='x'}}},extra=true}}",
        "return Shell{['panels\\0']=true}",
        "setmetatable({}, {__gc=function() while true do end end}); return Shell{}",
        "while true do end",
    };
    for (invalid) |source| try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, source));
}

test "shipped example admits all three roles with no retained interpreter" {
    var generation = try Generation.fromSource(std.testing.allocator, @embedFile("shell-example.lua"));
    defer generation.close();
    try std.testing.expect(generation.panels.len == 1 and generation.picker_plan != null and generation.notification_plan != null);
    try std.testing.expectEqual(@as(usize, 0), generation.liveBytes());
}

test "retiring failed panels releases callbacks without invalidating native plans" {
    const source = "local picker=(function() " ++ @embedFile("picker/picker.lua") ++ " end)()\nreturn Shell{picker=picker,panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Button{id=2,width=100,height=30,color=0,text='Count',on_click=function(n)return {text=tostring(n),color=0} end}}}}}";
    var generation = try Generation.fromSource(std.testing.allocator, source);
    defer generation.close();
    try std.testing.expect(generation.liveBytes() != 0);
    generation.retireCallbacks();
    try std.testing.expectEqual(@as(usize, 0), generation.liveBytes());
    try std.testing.expectEqualDeep(@as(PickerLayout, .{}), generation.picker_plan.?);
}

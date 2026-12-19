//! One admitted generation; compiled plans are values, Lua survives only for actual callbacks.
const std = @import("std");
const abi = @import("composition.zig");
const admission = @import("admission.zig");
const render = @import("wattle_render");
const shm = @import("surface.zig");
const picker = @import("../picker/composition.zig");
const PickerLayout = @import("../picker/geometry.zig").Layout;
const NotificationPlan = @import("../notifications/composition.zig").Plan;

/// Per-output instance of the admitted presentation and callback counters.
pub const Composition = struct {
    config: abi.Config,
    rects: [abi.max_nodes]render.Rect,
    counts: [abi.max_nodes]u32 = @splat(0),
    visible: [abi.max_nodes]bool = @splat(true),
    window_count: usize = 0,
    workspace_count: usize = 0,
    tray_count: usize = 0,
    /// Return whether a currently visible node consumes a label binding.
    pub fn binds(self: *const Composition, binding: u32) bool {
        for (self.config.nodes[0..self.config.count], self.visible[0..self.config.count]) |n, visible| if (visible and n.binding == binding) return true;
        return false;
    }

    /// Structural dependencies remain subscribed even while an item is hidden.
    pub fn watches(self: *const Composition, binding: u32) bool {
        for (self.config.nodes[0..self.config.count]) |n| if (n.when_binding == binding) return true;
        return false;
    }

    /// Evaluate the already-admitted predicates, then reflow once only if a
    /// visible membership changes. Stable node slots retain local action state.
    pub fn refresh(self: *Composition, properties: *const Properties) !bool {
        var next: [abi.max_nodes]bool = @splat(true);
        for (self.config.nodes[1..self.config.count], 1..) |n, i| {
            next[i] = next[n.parent] and (n.record_slot == 0 or n.record_slot <= switch (n.action) {
                abi.workspace_focus_action => self.workspace_count,
                abi.tray_activate_action => self.tray_count,
                else => self.window_count,
            }) and switch (n.when_op) {
                0 => true,
                abi.when_equals => try properties.value(n.when_binding) == n.when_value,
                abi.when_at_least => try properties.value(n.when_binding) >= n.when_value,
                else => return error.InvalidCondition,
            };
        }
        if (std.mem.eql(bool, self.visible[0..self.config.count], next[0..self.config.count])) return false;
        self.rects = try abi.layoutVisible(&self.config, &next);
        self.visible = next;
        return true;
    }
    /// Logical panel extent from the admitted root.
    pub fn extent(self: *const Composition) shm.Extent {
        return .{ .width = self.config.nodes[0].width, .height = self.config.nodes[0].height };
    }
};

const Value = struct {
    value: i32,
    min: i32,
    max: i32,
    bytes: [12]u8 = undefined,
    len: usize = 0,

    fn format(self: *Value) !void {
        self.len = (try std.fmt.bufPrint(&self.bytes, "{d}", .{self.value})).len;
    }
};

/// Zig shared state is generation-scoped, not owned by an output or VM.
/// Format only on a changed value; labels read the cached text without allocation.
pub const Properties = struct {
    slots: [abi.max_properties]Value = undefined,
    count: usize = 0,

    /// Copy the validated property bounds and initial values into state.
    pub fn init(definitions: []const abi.Property) !Properties {
        if (definitions.len > abi.max_properties) return error.PropertyBounds;
        var self: Properties = .{ .count = definitions.len };
        for (definitions, self.slots[0..self.count]) |p, *slot| {
            if (p.min > p.max or p.initial < p.min or p.initial > p.max) return error.PropertyBounds;
            slot.* = .{ .value = p.initial, .min = p.min, .max = p.max };
            try slot.format();
        }
        return self;
    }

    fn index(self: *const Properties, binding: u32) !usize {
        if (binding < abi.property_base or binding - abi.property_base >= self.count) return error.InvalidPropertyBinding;
        return binding - abi.property_base;
    }

    /// Zig bounded adjustment. Saturate at limits; identical values create no damage.
    pub fn adjust(self: *Properties, binding: u32, delta: i32) !bool {
        const slot = &self.slots[try self.index(binding)];
        const next: i32 = @intCast(std.math.clamp(@as(i64, slot.value) + delta, slot.min, slot.max));
        if (next == slot.value) return false;
        slot.value = next;
        try slot.format();
        return true;
    }

    /// Read a signed property for an admitted structural predicate.
    pub fn value(self: *const Properties, binding: u32) !i32 {
        return self.slots[try self.index(binding)].value;
    }

    /// Borrow already formatted text for a label.
    pub fn text(self: *const Properties, binding: u32) ![]const u8 {
        const slot = &self.slots[try self.index(binding)];
        return slot.bytes[0..slot.len];
    }
};

const PanelTemplate = struct {
    template: abi.Template,
    rects: [abi.max_nodes]render.Rect,
};

/// Own the admitted templates, plans and optional callback VM.
pub const Generation = struct {
    allocator: std.mem.Allocator,
    lua: ?*admission.Owner,
    panels: []PanelTemplate,
    properties: []abi.Property,
    window_limit: usize,
    workspace_limit: usize,
    tray_limit: usize,
    picker_plan: ?PickerLayout,
    notification_plan: ?NotificationPlan,
    clipboard_plan: ?abi.ClipboardPlan,

    /// Read and admit one bounded regular configuration file.
    pub fn load(init: std.process.Init, path: []const u8) !Generation {
        const storage = try init.gpa.alloc(u8, 65537);
        defer init.gpa.free(storage);
        const code = try @import("../config_file.zig").read(init.io, path, storage);
        return fromSource(init.gpa, code);
    }

    /// Admit one complete shell atomically or release all staged resources.
    pub fn fromSource(allocator: std.mem.Allocator, code: []const u8) !Generation {
        var config: abi.ShellConfig = undefined;
        const lua = admission.load(allocator, code, &config) catch |err| {
            std.log.warn("shell admission refused: {t}", .{err});
            return error.ConfigRefused;
        };
        errdefer admission.close(allocator, lua);
        const panels = try allocator.alloc(PanelTemplate, config.count);
        errdefer allocator.free(panels);
        const properties = try allocator.dupe(abi.Property, config.properties[0..config.property_count]);
        errdefer allocator.free(properties);
        var needs_vm = false;
        var window_limit: usize = 0;
        var workspace_limit: usize = 0;
        var tray_limit: usize = 0;
        for (config.templates[0..config.count], panels) |*t, *dst| {
            if (!std.unicode.utf8ValidateSlice(t.selector[0..t.selector_len])) return error.InvalidSelector;
            for (t.config.nodes[0..t.config.count]) |n| {
                if (n.kind > 4 or n.height > 120 or n.binding == 3 or n.binding == 4 or n.binding >= abi.property_base + properties.len or n.wrap != 0) return error.UnsupportedPanelBinding;
                if (n.action == abi.adjust_action and (n.adjust_binding < abi.property_base or n.adjust_binding >= abi.property_base + properties.len or n.delta == 0)) return error.UnsupportedPanelBinding;
                if (n.when_op != 0 and (n.when_op > abi.when_at_least or n.when_binding < abi.property_base or n.when_binding >= abi.property_base + properties.len)) return error.InvalidCondition;
                if (!std.unicode.utf8ValidateSlice(n.text[0..n.len])) return error.InvalidText;
                if (n.action == abi.window_focus_action or n.action == abi.workspace_focus_action or n.action == abi.tray_activate_action) {
                    if (n.kind != 2 or n.record_slot == 0 or n.record_slot > abi.max_nodes or n.when_op != 0) return error.InvalidRecordItem;
                    switch (n.action) {
                        abi.window_focus_action => window_limit = @max(window_limit, n.record_slot),
                        abi.workspace_focus_action => workspace_limit = @max(workspace_limit, n.record_slot),
                        abi.tray_activate_action => {
                            if (n.record_slot > @import("../tray/watcher.zig").max_items or n.fitsText()) return error.InvalidRecordItem;
                            tray_limit = @max(tray_limit, n.record_slot);
                        },
                        else => return error.InvalidRecordItem,
                    }
                } else if (n.record_slot != 0) return error.InvalidRecordItem;
                if (n.action == 1) needs_vm = true;
            }
            dst.* = .{ .template = t.*, .rects = try abi.layout(&t.config) };
        }
        const picker_plan = if (config.has_picker != 0) try picker.fromTemplate(&config.picker) else null;
        const notification_plan = if (config.has_notification != 0) try NotificationPlan.fromTemplate(&config.notification) else null;
        if (!needs_vm) admission.close(allocator, lua);
        return .{ .allocator = allocator, .lua = if (needs_vm) lua else null, .panels = panels, .properties = properties, .window_limit = window_limit, .workspace_limit = workspace_limit, .tray_limit = tray_limit, .picker_plan = picker_plan, .notification_plan = notification_plan, .clipboard_plan = config.clipboard };
    }

    /// Release templates and the optional retained interpreter.
    pub fn close(self: *Generation) void {
        self.retireCallbacks();
        self.allocator.free(self.panels);
        self.allocator.free(self.properties);
        self.* = undefined;
    }

    /// Release the VM permanently when panel ownership fails. Surface role
    /// plans remain valid; no callback may be admitted after retirement.
    pub fn retireCallbacks(self: *Generation) void {
        if (self.lua) |vm| admission.close(self.allocator, vm);
        self.lua = null;
    }

    /// Report interpreter allocation bytes, zero for a callback-free generation.
    pub fn liveBytes(self: *const Generation) usize {
        return if (self.lua) |vm| vm.liveBytes() else 0;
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

    /// Copy a template into independent per-output state.
    pub fn instantiate(self: *const Generation, i: usize) Composition {
        return .{ .config = self.panels[i].template.config, .rects = self.panels[i].rects };
    }
};

test "unified static plans share one admission and retire interpreter" {
    const source = "local picker=(function() " ++ @embedFile("../picker/picker.lua") ++ " end)()\nlocal notification=(function() " ++ @embedFile("../notifications/notification.lua") ++ " end)()\nreturn Shell{picker=picker,notification=notification,panels={}}";
    var g = try Generation.fromSource(std.testing.allocator, source);
    defer g.close();
    try std.testing.expect(g.picker_plan != null and g.notification_plan != null and g.panels.len == 0 and g.lua == null and g.liveBytes() == 0);
    try std.testing.expectEqualDeep(@as(PickerLayout, .{}), g.picker_plan.?);
    try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, "return Shell{notifications={}}"));
    try std.testing.expectError(error.PickerRoleExtent, Generation.fromSource(std.testing.allocator, "return Shell{picker=Panel{id=1,width=420,height=120,padding=0,gap=0,color=0,children={Label{id=2,width=24,height=20,color=0,text='x'}}}}"));
}

test "unified built-in-action-only panel keeps no interpreter" {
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

test "retiring failed panels releases callbacks without invalidating compiled plans" {
    const source = "local picker=(function() " ++ @embedFile("../picker/picker.lua") ++ " end)()\nreturn Shell{picker=picker,panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Button{id=2,width=100,height=30,color=0,text='Count',on_click=function(n)return {text=tostring(n),color=0} end}}}}}";
    var generation = try Generation.fromSource(std.testing.allocator, source);
    defer generation.close();
    try std.testing.expect(generation.liveBytes() != 0);
    generation.retireCallbacks();
    try std.testing.expectEqual(@as(usize, 0), generation.liveBytes());
    try std.testing.expectEqualDeep(@as(PickerLayout, .{}), generation.picker_plan.?);
}

test "named properties resolve dense shared slots without a retained Lua VM" {
    const source =
        \\return Shell{
        \\ properties={{name='shared',initial=0,min=-4,max=2},{name='level',initial=7,min=0,max=9}},
        \\ panels={
        \\  Panel{id=1,output='one',width=320,height=40,padding=2,gap=2,color=0,children={
        \\   Label{id=2,width=60,height=30,color=0,bind='shared'},
        \\   Label{id=3,width=60,height=30,color=0,bind='picker_visible'},
        \\   Button{id=4,width=100,height=30,color=0,text='Plus',adjust={property='shared',delta=1}}}},
        \\  Panel{id=1,output='*',width=320,height=40,padding=2,gap=2,color=0,children={
        \\   Label{id=2,width=60,height=30,color=0,bind='shared'},
        \\   Button{id=3,width=100,height=30,color=0,text='Level',adjust={property='level',delta=-2}}}}
        \\ }}
    ;
    var g = try Generation.fromSource(std.testing.allocator, source);
    defer g.close();
    try std.testing.expectEqual(@as(usize, 2), g.properties.len);
    try std.testing.expectEqual(@as(usize, 0), g.liveBytes());
    const a = g.instantiate(g.select("one").?);
    const b = g.instantiate(g.select("other").?);
    try std.testing.expect(a.binds(abi.property_base) and b.binds(abi.property_base));
    try std.testing.expect(a.binds(abi.picker_visible_binding) and !b.binds(abi.picker_visible_binding));
    try std.testing.expect(!a.binds(abi.property_base + 1) and !b.binds(abi.property_base + 1));
    try std.testing.expectEqual(@as(u32, abi.adjust_action), a.config.nodes[3].action);
    try std.testing.expectEqual(@as(i32, -2), b.config.nodes[2].delta);
    var state = try Properties.init(g.properties);
    try std.testing.expectEqualStrings("0", try state.text(abi.property_base));
    try std.testing.expect(try state.adjust(abi.property_base, 1));
    try std.testing.expectEqualStrings("1", try state.text(abi.property_base));
    try std.testing.expect(try state.adjust(abi.property_base, std.math.maxInt(i32)));
    try std.testing.expectEqualStrings("2", try state.text(abi.property_base));
    try std.testing.expect(!try state.adjust(abi.property_base, 1));
    try std.testing.expect(try state.adjust(abi.property_base, std.math.minInt(i32)));
    try std.testing.expectEqualStrings("-4", try state.text(abi.property_base));
    try std.testing.expectEqualStrings("7", try state.text(abi.property_base + 1));
    try std.testing.expect(try state.adjust(abi.property_base + 1, -2));
    try std.testing.expectEqualStrings("5", try state.text(abi.property_base + 1));
    try std.testing.expectError(error.InvalidPropertyBinding, state.text(abi.picker_visible_binding));
    try std.testing.expectError(error.InvalidPropertyBinding, state.adjust(abi.property_base + 2, 1));
    const fresh = try Properties.init(g.properties);
    try std.testing.expectEqualStrings("0", try fresh.text(abi.property_base));
}

test "property admission refuses malformed bounds, names, and ambiguous effects" {
    const invalid = [_][]const u8{
        "return Shell{properties={{name='clock',initial=0,min=0,max=1}}}",
        "return Shell{properties={{name='picker_visible',initial=0,min=0,max=1}}}",
        "return Shell{properties={{name='notification_body',initial=0,min=0,max=1}}}",
        "return Shell{properties={{name='a',initial=0,min=0,max=1},{name='a',initial=0,min=0,max=1}}}",
        "return Shell{properties={{name='a-b',initial=0,min=0,max=1}}}",
        "return Shell{properties={{name='1a',initial=0,min=0,max=1}}}",
        "return Shell{properties={{name='ab\\0',initial=0,min=0,max=1}}}",
        "return Shell{properties={{name='a',initial=2,min=0,max=1}}}",
        "return Shell{properties={{name='a',initial=0,min=1,max=0}}}",
        "return Shell{properties={{name='a',initial=0.5,min=0,max=1}}}",
        "return Shell{properties={{name='a',initial=2147483648,min=0,max=2147483648}}}",
        "return Shell{properties={{name='a',initial=0,min=0,max=1,extra=true}}}",
        "return Shell{properties={[2]={name='a',initial=0,min=0,max=1}}}",
        "local p={} for i=1,17 do p[i]={name='x'..i,initial=0,min=0,max=1} end return Shell{properties=p}",
        "return Shell{panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Label{id=2,width=60,height=30,color=0,bind='missing'}}}}}",
        "return Shell{panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Button{id=2,width=60,height=30,color=0,text='x',adjust={property='clock',delta=1}}}}}}",
        "return Shell{properties={{name='x',initial=0,min=0,max=1}},panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Button{id=2,width=60,height=30,color=0,text='x',adjust={property='x',delta=0}}}}}}",
        "return Shell{properties={{name='x',initial=0,min=0,max=1}},panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Button{id=2,width=60,height=30,color=0,text='x',adjust={property='x',delta=1},action='picker'}}}}}",
        "return Shell{properties={{name='x',initial=0,min=0,max=1}},panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Button{id=2,width=60,height=30,color=0,text='x',adjust={property='x',delta=1},on_click=function()end}}}}}",
    };
    for (invalid) |source| try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, source));
}

test "full signed property values format exactly and saturate without overflow" {
    const source = "return Shell{properties={{name='value',initial=-2147483648,min=-2147483648,max=2147483647}}}";
    var g = try Generation.fromSource(std.testing.allocator, source);
    defer g.close();
    var p = try Properties.init(g.properties);
    try std.testing.expectEqualStrings("-2147483648", try p.text(abi.property_base));
    try std.testing.expect(!try p.adjust(abi.property_base, -1));
    try std.testing.expect(try p.adjust(abi.property_base, std.math.maxInt(i32)));
    try std.testing.expectEqualStrings("-1", try p.text(abi.property_base));
    try std.testing.expect(try p.adjust(abi.property_base, std.math.maxInt(i32)));
    try std.testing.expect(try p.adjust(abi.property_base, std.math.maxInt(i32)));
    try std.testing.expectEqualStrings("2147483647", try p.text(abi.property_base));
    try std.testing.expect(!try p.adjust(abi.property_base, 1));
}

test "bounded repeated factory and conditional ancestors reflow only changed membership" {
    const source =
        \\local function item(i)
        \\ return Row{id=100+i,width=40,height=30,padding=0,gap=0,color=0,children={
        \\  Label{id=200+i,width=40,height=30,color=0,bind='value'}}}
        \\end
        \\return Shell{
        \\ properties={{name='count',initial=0,min=0,max=3},{name='gate',initial=0,min=0,max=2},{name='value',initial=4,min=0,max=10}},
        \\ panels={Panel{id=1,width=320,height=40,padding=2,gap=2,color=0,children={
        \\  Row{id=2,width=124,height=30,padding=0,gap=2,color=0,children=Repeat{property='count',limit=3,item=item}},
        \\  Clock{id=3,width=60,height=30,color=0,when={property='gate',equals=2}},
        \\  Button{id=4,width=60,height=30,color=0,text='Next',adjust={property='gate',delta=1}}
        \\ }}}}
    ;
    var g = try Generation.fromSource(std.testing.allocator, source);
    defer g.close();
    try std.testing.expectEqual(@as(usize, 0), g.liveBytes());
    var p = try Properties.init(g.properties);
    var c = g.instantiate(0);
    try std.testing.expect(try c.refresh(&p));
    try std.testing.expectEqual(@as(u32, 10), c.config.count);
    try std.testing.expect(c.visible[0] and c.visible[1] and c.visible[9]);
    for (c.visible[2..9]) |visible| try std.testing.expect(!visible);
    try std.testing.expectEqual(@as(i32, 128), c.rects[9].x);
    try std.testing.expect(!c.binds(abi.clock_binding) and !c.binds(abi.property_base + 2));
    try std.testing.expect(c.watches(abi.property_base) and c.watches(abi.property_base + 1));
    try std.testing.expect(!try c.refresh(&p));
    try std.testing.expect(try p.adjust(abi.property_base, 2));
    try std.testing.expect(try c.refresh(&p));
    try std.testing.expect(c.visible[2] and c.visible[3] and c.visible[4] and c.visible[5]);
    try std.testing.expect(!c.visible[6] and !c.visible[7] and !c.visible[8]);
    try std.testing.expectEqual(@as(i32, 2), c.rects[2].x);
    try std.testing.expectEqual(@as(i32, 44), c.rects[4].x);
    try std.testing.expect(c.binds(abi.property_base + 2));
    // Local state belongs to stable slots, not the current visible order.
    c.counts[4] = 9;
    try std.testing.expect(try p.adjust(abi.property_base, -2));
    try std.testing.expect(try c.refresh(&p));
    try std.testing.expect(!c.binds(abi.property_base + 2));
    try std.testing.expectEqual(@as(u32, 0), c.rects[4].width);
    try std.testing.expect(try p.adjust(abi.property_base, 3));
    try std.testing.expect(try c.refresh(&p));
    try std.testing.expectEqual(@as(u32, 9), c.counts[4]);
    try std.testing.expectEqual(@as(i32, 86), c.rects[6].x);
    try std.testing.expect(try p.adjust(abi.property_base + 1, 1));
    try std.testing.expect(!try c.refresh(&p));
    try std.testing.expect(try p.adjust(abi.property_base + 1, 1));
    try std.testing.expect(try c.refresh(&p));
    try std.testing.expect(c.visible[8] and c.binds(abi.clock_binding));
    try std.testing.expectEqual(@as(i32, 190), c.rects[9].x);
    try std.testing.expect(try p.adjust(abi.property_base + 1, -2));
    try std.testing.expect(try c.refresh(&p));
    try std.testing.expect(!c.binds(abi.clock_binding));
    try std.testing.expectEqual(@as(i32, 128), c.rects[9].x);
}

test "repeat and conditional admission refuses invalid range shape and role" {
    const head = "return Shell{properties={{name='n',initial=0,min=0,max=2}},panels={Panel{id=1,width=320,height=40,padding=0,gap=0,color=0,children=";
    const tails = [_][]const u8{
        "Repeat{property='n',limit=1,item=function(i)return Label{id=i+1,width=40,height=30,color=0,text='x'}end}}}}",
        "Repeat{property='n',limit=33,item=function(i)return {}end}}}}",
        "Repeat{property='n',limit=2,item=function(i)return nil end}}}}",
        "Repeat{property='n',limit=2,item=function(i)return Label{id=2,width=40,height=30,color=0,text='x'}end}}}}",
        "Repeat{property='n',limit=2,item=function(i)return Label{id=i+1,width=40,height=30,color=0,text='x',when={property='n',equals=0}}end}}}}",
        "Repeat{property='unknown',limit=2,item=function(i)return Label{id=i+1,width=40,height=30,color=0,text='x'}end}}}}",
        "{Label{id=2,width=40,height=30,color=0,text='x',when={property='n',equals=0,at_least=0}}}}}}",
        "{Label{id=2,width=40,height=30,color=0,text='x',when={property='n'}}}}}}",
        "{Label{id=2,width=40,height=30,color=0,text='x',when={property='clock',at_least=0}}}}}}",
        "{Label{id=2,width=40,height=30,color=0,text='x',when={property='n',equals=0.5}}}}}}",
    };
    for (tails) |tail| {
        const source = try std.mem.concat(std.testing.allocator, u8, &.{ head, tail });
        defer std.testing.allocator.free(source);
        try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, source));
    }
    const overflow = head ++ "Repeat{property='n',limit=2,item=function(i)return Label{id=i+1,width=200,height=30,color=0,text='x'}end}}}}";
    try std.testing.expectError(error.LayoutOverflow, Generation.fromSource(std.testing.allocator, overflow));
    const conditional_banner = "return Shell{properties={{name='n',initial=0,min=0,max=1}},notification=Banner{id=1,width=420,height=120,padding=0,gap=0,color=0,children={Label{id=2,width=40,height=30,color=0,bind='notification_summary',when={property='n',equals=1}},Label{id=3,width=40,height=30,color=0,bind='notification_body'}}}}";
    try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, conditional_banner));
}

test "window item slots admit one bounded factory and reflow without Lua" {
    const source =
        \\local calls=0
        \\local items=Windows{limit=2,item=function(i) calls=calls+1;return WindowItem{id=10+i,width=80,height=30,color=0} end}
        \\assert(calls==2)
        \\return Shell{panels={Panel{id=1,width=240,height=40,color=0,padding=0,gap=4,children={
        \\ Row{id=2,width=164,height=30,color=0,padding=0,gap=4,children=items},
        \\ Label{id=3,width=40,height=30,color=0,text='Tail'}
        \\}}}}
    ;
    var g = try Generation.fromSource(std.testing.allocator, source);
    defer g.close();
    try std.testing.expectEqual(@as(usize, 2), g.window_limit);
    try std.testing.expect(g.liveBytes() == 0);
    var c = g.instantiate(0);
    const properties = try Properties.init(g.properties);
    try std.testing.expect(try c.refresh(&properties));
    try std.testing.expect(!c.visible[2] and !c.visible[3] and c.visible[4]);
    c.window_count = 1;
    try std.testing.expect(try c.refresh(&properties));
    try std.testing.expect(c.visible[2] and !c.visible[3]);
    c.window_count = 2;
    try std.testing.expect(try c.refresh(&properties));
    try std.testing.expect(c.visible[2] and c.visible[3]);
    try std.testing.expectEqual(@as(i32, 84), c.rects[3].x);
    for ([_][]const u8{
        "return Shell{panels={Panel{id=1,width=240,height=40,padding=0,gap=0,color=0,children={WindowItem{id=2,width=80,height=30,color=0}}}}}",
        "return Shell{panels={Panel{id=1,width=240,height=40,padding=0,gap=0,color=0,children=Windows{limit=2,item=function(i) return Label{id=i+1,width=80,height=30,color=0,text='x'} end}}}}",
        "return Shell{panels={Panel{id=1,width=240,height=40,padding=0,gap=0,color=0,children=Windows{limit=0,item=function(i) return WindowItem{id=i+1,width=80,height=30,color=0} end}}}}",
    }) |bad| try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, bad));
}

test "mixed collections have independent slot counts and workspace styles" {
    const source =
        \\return Shell{panels={Panel{id=1,width=300,height=40,color=0,padding=0,gap=4,children={
        \\Row{id=2,width=124,height=30,color=0,padding=0,gap=4,children=Workspaces{limit=2,item=function(i)
        \\ return WorkspaceItem{id=i+10,width=60,height=30,color=0x123456,active_color=0x654321,occupied_color=0x111111}
        \\end}},
        \\Row{id=3,width=140,height=30,color=0,padding=0,gap=4,children=Windows{limit=1,item=function(i)
        \\ return WindowItem{id=i+20,width=140,height=30,color=0}
        \\end}}
        \\}}}}
    ;
    var g = try Generation.fromSource(std.testing.allocator, source);
    defer g.close();
    try std.testing.expectEqual(@as(usize, 2), g.workspace_limit);
    try std.testing.expectEqual(@as(usize, 1), g.window_limit);
    try std.testing.expectEqual(@as(usize, 0), g.liveBytes());
    var c = g.instantiate(0);
    const properties = try Properties.init(g.properties);
    try std.testing.expect(try c.refresh(&properties));
    c.workspace_count = 1;
    try std.testing.expect(try c.refresh(&properties));
    try std.testing.expect(c.visible[2] and !c.visible[3] and !c.visible[5]);
    try std.testing.expectEqual(@as(u32, 0x654321), c.config.nodes[2].active_color);
    c.window_count = 1;
    try std.testing.expect(try c.refresh(&properties));
    try std.testing.expect(c.visible[2] and !c.visible[3] and c.visible[5]);
    const wrong = "return Shell{panels={Panel{id=1,width=240,height=40,color=0,padding=0,gap=0,children=Workspaces{limit=1,item=function(i) return WindowItem{id=2,width=80,height=30,color=0} end}}}}";
    try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, wrong));
}

test "fit and fill allocate visible minima and deterministic remainder" {
    const source =
        \\return Shell{properties={{name='n',initial=0,min=0,max=3}},panels={
        \\Panel{id=1,width=321,height=80,padding=8,padding_y=4,gap=4,color=0,children={
        \\ Row{id=2,width='fit',height='fit',padding=2,padding_y=3,gap=2,color=0,
        \\     children=Repeat{property='n',limit=3,item=function(i)
        \\       return Label{id=10+i,width=40,height=30,color=0,text='x'} end}},
        \\ Row{id=20,width='fill',height='fill',padding=0,gap=2,color=0,children={
        \\     Button{id=21,width='fill',height='fill',color=0,text='A',action='picker'},
        \\     Label{id=22,width='fill',height='fill',color=0,text='B'}}},
        \\ Button{id=30,width=40,height='fill',color=0,text='+',adjust={property='n',delta=1}}
        \\}}}}
    ;
    var g = try Generation.fromSource(std.testing.allocator, source);
    defer g.close();
    try std.testing.expectEqual(@as(usize, 0), g.liveBytes());
    var c = g.instantiate(0);
    var p = try Properties.init(g.properties);
    // All possible children have been validated before any live state.
    try std.testing.expectEqualDeep(render.Rect{ .x = 8, .y = 4, .width = 128, .height = 36 }, c.rects[1]);
    try std.testing.expectEqualDeep(render.Rect{ .x = 140, .y = 4, .width = 64, .height = 72 }, c.rects[6]);
    try std.testing.expectEqualDeep(render.Rect{ .x = 206, .y = 4, .width = 63, .height = 72 }, c.rects[7]);
    try std.testing.expect(try c.refresh(&p));
    const widths = [_]u32{ 24, 44, 86, 128 };
    for (widths, 0..) |natural, n| {
        try std.testing.expectEqual(natural, c.rects[1].width);
        try std.testing.expectEqual(@as(u32, if (n == 0) 20 else 36), c.rects[1].height);
        const available = 305 - natural - 40 - 8 - 2;
        try std.testing.expectEqual((available + 1) / 2, c.rects[6].width);
        try std.testing.expectEqual(available / 2, c.rects[7].width);
        try std.testing.expectEqual(@as(i32, 273), c.rects[8].x);
        try std.testing.expectEqual(@as(u32, 72), c.rects[8].height);
        for (0..3) |slot| {
            try std.testing.expectEqual(slot < n, c.visible[2 + slot]);
            if (slot >= n) try std.testing.expectEqual(@as(u32, 0), c.rects[2 + slot].width);
        }
        try std.testing.expect(!try c.refresh(&p));
        if (n != 3) {
            try std.testing.expect(try p.adjust(abi.property_base, 1));
            try std.testing.expect(try c.refresh(&p));
        }
    }
    try std.testing.expect(try p.adjust(abi.property_base, -3));
    try std.testing.expect(try c.refresh(&p));
    try std.testing.expectEqual(@as(u32, 24), c.rects[1].width);
}

test "column fill reserves nested minimum and fit resolves fill without cycles" {
    const source =
        \\return Shell{panels={Panel{id=1,width=240,height=101,padding=4,gap=2,color=0,children={
        \\ Column{id=2,width='fill',height='fill',padding=2,gap=3,color=0,children={
        \\   Row{id=3,width='fill',height='fill',padding=1,gap=1,color=0,children={
        \\      Label{id=4,width=70,height=30,color=0,text='large'}}},
        \\   Row{id=5,width='fit',height='fill',padding=1,gap=1,color=0,children={
        \\      Label{id=6,width='fill',height='fill',color=0,text='min'}}}
        \\ }}
        \\}}}}
    ;
    var g = try Generation.fromSource(std.testing.allocator, source);
    defer g.close();
    const c = g.instantiate(0);
    // Inner height 89; child minima 32 and 22, gap 3, remainder 32.
    try std.testing.expectEqualDeep(render.Rect{ .x = 4, .y = 4, .width = 232, .height = 93 }, c.rects[1]);
    try std.testing.expectEqualDeep(render.Rect{ .x = 6, .y = 6, .width = 228, .height = 48 }, c.rects[2]);
    try std.testing.expectEqualDeep(render.Rect{ .x = 6, .y = 57, .width = 26, .height = 38 }, c.rects[4]);
    try std.testing.expectEqualDeep(render.Rect{ .x = 7, .y = 58, .width = 24, .height = 36 }, c.rects[5]);
}

test "flexible geometry refuses invalid modes and impossible maximum tree" {
    const rejected = [_][]const u8{
        "return Shell{panels={Panel{id=1,width='fill',height=40,padding=0,gap=0,color=0,children={Label{id=2,width=24,height=20,color=0,text='x'}}}}}",
        "return Shell{panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Label{id=2,width='fit',height=20,color=0,text='x'}}}}}",
        "return Shell{panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Label{id=2,width='fill\\0',height=20,color=0,text='x'}}}}}",
        "return Shell{notification=Banner{id=1,width=420,height=120,padding=0,gap=0,color=0,children={Label{id=2,width='fill',height=20,color=0,bind='notification_summary'},Label{id=3,width=100,height=20,color=0,bind='notification_body'}}}}",
    };
    for (rejected) |source| try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, source));
    const too_wide = "return Shell{properties={{name='n',initial=0,min=0,max=2}},panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Row{id=2,width='fit',height=30,padding=0,gap=2,color=0,children=Repeat{property='n',limit=2,item=function(i)return Label{id=i+10,width=100,height=30,color=0,text='x'}end}},Label{id=3,width='fill',height=30,color=0,text='x'}}}}}";
    try std.testing.expectError(error.LayoutOverflow, Generation.fromSource(std.testing.allocator, too_wide));
    const too_high = "return Shell{panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={Column{id=2,width='fit',height='fill',padding=0,gap=1,color=0,children={Label{id=3,width=30,height=20,color=0,text='A'},Label{id=4,width=30,height='fill',color=0,text='B'}}}}}}}";
    try std.testing.expectError(error.LayoutOverflow, Generation.fromSource(std.testing.allocator, too_high));
}

test "text fit reserves maximum and only reduces measured width" {
    const source =
        \\return Shell{panels={Panel{id=1,width=320,height=40,padding=4,gap=4,color=0,children={
        \\ Label{id=2,width='fit',max_width=120,height=30,color=0,text='Short'},
        \\ Button{id=3,width='fit',max_width=80,height=30,color=0,text='Picker',action='picker'},
        \\ Label{id=4,width='fill',height=30,color=0,text='Remaining'}
        \\}}}}
    ;
    var g = try Generation.fromSource(std.testing.allocator, source);
    defer g.close();
    try std.testing.expect(g.liveBytes() == 0);
    const c = g.instantiate(0);
    try std.testing.expectEqual(@as(u32, 120), c.rects[1].width);
    try std.testing.expectEqual(@as(i32, 128), c.rects[2].x);
    try std.testing.expectEqual(@as(u32, 104), c.rects[3].width);
    const n = &c.config.nodes[1];
    try std.testing.expect(n.fitsText());
    try std.testing.expectEqual(@as(u32, 24), try n.fittedWidth(0));
    try std.testing.expectEqual(@as(u32, 31), try n.fittedWidth(18.2));
    try std.testing.expectEqual(@as(u32, 120), try n.fittedWidth(10000));
    try std.testing.expectError(error.LayoutTextExtent, n.fittedWidth(std.math.nan(f32)));
    try std.testing.expectError(error.LayoutTextExtent, n.fittedWidth(-1));
    var widths: [abi.max_nodes]u32 = @splat(0);
    widths[1] = 30;
    widths[2] = 50;
    const r = try abi.layoutMeasured(&c.config, &c.visible, &widths);
    try std.testing.expectEqualDeep(render.Rect{ .x = 4, .y = 4, .width = 30, .height = 30 }, r[1]);
    try std.testing.expectEqualDeep(render.Rect{ .x = 38, .y = 4, .width = 50, .height = 30 }, r[2]);
    try std.testing.expectEqualDeep(render.Rect{ .x = 92, .y = 4, .width = 224, .height = 30 }, r[3]);
    widths[1] = 121;
    try std.testing.expectError(error.LayoutTextExtent, abi.layoutMeasured(&c.config, &c.visible, &widths));
    widths[1] = 0;
    try std.testing.expectError(error.LayoutTextExtent, abi.layoutMeasured(&c.config, &c.visible, &widths));
    var visible = c.visible;
    visible[1] = false;
    const hidden = try abi.layoutMeasured(&c.config, &visible, &widths);
    try std.testing.expectEqual(@as(u32, 0), hidden[1].width);
    try std.testing.expectEqual(@as(i32, 4), hidden[2].x);
}

test "text fit refuses missing and impossible caps or unsupported modes" {
    const prefix = "return Shell{panels={Panel{id=1,width=200,height=40,padding=0,gap=0,color=0,children={";
    const suffix = "}}}}";
    for ([_][]const u8{
        "Label{id=2,width='fit',height=24,color=0,text='x'}",
        "Label{id=2,width='fit',max_width=23,height=24,color=0,text='x'}",
        "Label{id=2,width='fit',max_width=24,inset_x=12,height=24,color=0,text='x'}",
        "Label{id=2,width='fit',max_width=1281,height=24,color=0,text='x'}",
        "Label{id=2,width=80,max_width=90,height=24,color=0,text='x'}",
        "Label{id=2,width='fill',max_width=90,height=24,color=0,text='x'}",
        "Label{id=2,width='fit',max_width=80,height='fit',color=0,text='x'}",
        "Row{id=2,width='fit',max_width=80,height=24,padding=0,gap=0,color=0,children={Label{id=3,width=24,height=20,color=0,text='x'}}}",
    }) |entry| {
        const source = try std.mem.concat(std.testing.allocator, u8, &.{ prefix, entry, suffix });
        defer std.testing.allocator.free(source);
        try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, source));
    }
    const too_wide = "return Shell{properties={{name='n',initial=0,min=0,max=2}},panels={Panel{id=1,width=200,height=40,padding=0,gap=1,color=0,children=Repeat{property='n',limit=2,item=function(i)return Label{id=i+1,width='fit',max_width=110,height=24,color=0,text='x'}end}}}}";
    try std.testing.expectError(error.LayoutOverflow, Generation.fromSource(std.testing.allocator, too_wide));
    const banner = "return Shell{notification=Banner{id=1,width=420,height=120,padding=0,gap=0,color=0,children={Label{id=2,width='fit',max_width=200,height=20,color=0,bind='notification_summary'},Label{id=3,width=100,height=20,color=0,bind='notification_body'}}}}";
    try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, banner));
}

test "tray collection is bounded and independent of the desktop watch" {
    const prefix = "return Shell{panels={Panel{id=1,width=640,height=40,padding=0,gap=0,color=0,children=";
    const suffix = "}}}";
    const item = "TrayItem{id=i+1,width=32,height=32,color=0}";
    var g = try Generation.fromSource(std.testing.allocator, prefix ++ "TrayItems{limit=12,item=function(i)return " ++ item ++ " end}" ++ suffix);
    defer g.close();
    try std.testing.expect(g.lua == null and g.tray_limit == 12 and g.window_limit == 0 and g.workspace_limit == 0);
    var c = g.instantiate(0);
    const props = try Properties.init(g.properties);
    c.tray_count = 2;
    try std.testing.expect(try c.refresh(&props));
    try std.testing.expect(c.visible[1] and c.visible[2] and !c.visible[3]);
    c.tray_count = 0;
    try std.testing.expect(try c.refresh(&props));
    try std.testing.expect(!c.visible[1]);
    try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, prefix ++ "TrayItems{limit=13,item=function(i)return " ++ item ++ " end}" ++ suffix));
    try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, prefix ++ "{TrayItem{id=2,width=32,height=32,color=0}}" ++ suffix));
    try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, prefix ++ "TrayItems{limit=1,item=function(i)return WindowItem{id=i+1,width=32,height=32,color=0} end}" ++ suffix));
    try std.testing.expectError(error.ConfigRefused, Generation.fromSource(std.testing.allocator, prefix ++ "TrayItems{limit=1,item=function(i)return TrayItem{id=i+1,width='fit',max_width=32,height=32,color=0} end}" ++ suffix));
}

test "clipboard is an optional value-only shell view with bounded geometry" {
    const t = std.testing;
    var generation = try Generation.fromSource(t.allocator, "return Shell { clipboard = Clipboard { width=840, height=440, list_width=300 } }");
    defer generation.close();
    try t.expectEqual(300, generation.clipboard_plan.?.list_width);
    try t.expectEqual(0, generation.liveBytes());
    try t.expectError(error.ConfigRefused, Generation.fromSource(t.allocator, "return Shell { clipboard = Clipboard { width=840, height=440, list_width=700 } }"));
    try t.expectError(error.ConfigRefused, Generation.fromSource(t.allocator, "return Shell { clipboard = Clipboard { width=840, height=440, list_width=300, on_restore=function()end } }"));
}

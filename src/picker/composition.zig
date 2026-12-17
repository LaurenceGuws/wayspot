//! Bounded picker composition; only presentation values cross Lua.
const std = @import("std");
const render = @import("wattle_render");
const wattle = @import("wattle_ui");
const shell = @import("../shell_composition.zig");
const admission = @import("../shell_admission.zig");
const geometry = @import("geometry.zig");
const default_source = @embedFile("picker.lua");

/// Compile a standalone role declaration for deterministic tests through the unified parser.
pub fn compile(source: []const u8) !geometry.Layout {
    var config: shell.ShellConfig = undefined;
    const wrapped = try std.fmt.allocPrint(std.testing.allocator, "local role=(function()\n{s}\nend)()\nreturn Shell{{picker=role}}", .{source});
    defer std.testing.allocator.free(wrapped);
    const vm = admission.load(std.testing.allocator, wrapped, &config) catch return error.PickerCompositionRefused;
    defer admission.close(std.testing.allocator, vm);
    if (config.count != 0 or config.has_picker == 0) return error.PickerTemplateCount;
    return fromTemplate(&config.picker);
}

/// Validate the four picker regions and produce the unchanged native widget contract.
pub fn fromTemplate(template: *const shell.Template) !geometry.Layout {
    if (template.selector_len != 1 or template.selector[0] != '*') return error.PickerOutputSelector;
    const tree = &template.config;
    if (tree.nodes[0].kind != 4 or tree.nodes[0].width != geometry.window_width or tree.nodes[0].height != geometry.window_height) return error.PickerRoleExtent;
    const rects = try shell.layout(tree);
    var plan: geometry.Layout = .{ .background = rgb(tree.nodes[0].color) };
    var seen: u8 = 0;
    for (tree.nodes[1..tree.count], 1..) |node, i| {
        if (node.kind == 3 or node.kind == 4) {
            if (node.color != 0) return error.PickerContainerStyle;
            continue;
        }
        if (node.kind < 5 or node.kind > 8) return error.PickerBinding;
        const bit: u8 = @as(u8, 1) << @intCast(node.kind - 5);
        if (seen & bit != 0) return error.PickerDuplicateSlot;
        seen |= bit;
        const rect = rects[i];
        // Retain exact concrete widget contracts. Placement, ordering and
        // container spacing may change without changing any owner semantics.
        switch (node.kind) {
            5 => {
                if (rect.width != 704 or rect.height != 30) return error.PickerToolbarExtent;
                plan.toolbar = rect;
                plan.toolbar_color = rgb(node.color);
            },
            6 => {
                if (rect.width != 704 or rect.height != 36 or node.color != 0) return error.PickerQueryExtent;
                plan.query = .{ .bounds = rect };
            },
            7 => {
                if (rect.width != 696 or rect.height != 420 or node.color != 0) return error.PickerResultsExtent;
                plan.results = try wattle.RowLayout.init(rect, 30, 2);
            },
            8 => {
                if (rect.width != 4 or rect.height != 420) return error.PickerScrollbarExtent;
                plan.scrollbar_track = rect;
                plan.track_color = rgb(node.color);
                plan.thumb_color = rgb(node.foreground);
            },
            else => return error.PickerBinding,
        }
    }
    if (seen != 15) return error.PickerMissingSlot;
    // The menu rolls out below the toolbar; leave its original minimum
    // vertical room and preserve scrollbar alignment with the result rows.
    if (plan.toolbar.y > 16 or plan.scrollbar_track.y != plan.results.bounds.y or
        plan.scrollbar_track.x != plan.results.bounds.x + @as(i32, @intCast(plan.results.bounds.width)) + 4)
        return error.PickerSlotAlignment;
    return plan;
}

fn rgb(color: u32) render.Rgb {
    return .{ .red = @truncate(color >> 16), .green = @truncate(color >> 8), .blue = @truncate(color) };
}

test "picker Lua default exactly matches native widget geometry and style" {
    const plan = try compile(default_source);
    try std.testing.expectEqualDeep(@as(geometry.Layout, .{}), plan);
}

test "picker composition rejects missing, duplicate, invalid extent and unrelated roles" {
    const invalid = [_][]const u8{
        "return Picker{id=1,width=720,height=520,padding=0,gap=0,color=0,children={Toolbar{id=2,width=704,height=30,color=0}}}",
        "return Picker{id=1,width=720,height=520,padding=0,gap=0,color=0,children={Toolbar{id=2,width=704,height=30,color=0},Toolbar{id=3,width=704,height=30,color=0}}}",
        "return Picker{id=1,width=720,height=520,padding=0,gap=0,color=0,children={Query{id=2,width=704,height=32,color=0}}}",
        "return Picker{id=1,width=720,height=520,padding=0,gap=0,color=0,children={Clock{id=2,width=704,height=30,color=0}}}",
    };
    for (invalid) |source| {
        if (compile(source)) |_| return error.UnexpectedAdmission else |_| {}
    }
}

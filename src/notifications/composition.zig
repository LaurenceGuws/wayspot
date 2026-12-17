//! Role admission: the native daemon retains all notification semantics.
//! Lua supplies a bounded presentation tree, then its interpreter is retired.
const std = @import("std");
const render = @import("wattle_render");
const native_ui = @import("wattle_ui");
const shell = @import("../shell_composition.zig");
const admission = @import("../shell_admission.zig");
const history = @import("history.zig");

/// Logical notification extent, shared by admission and rendering.
pub const width = 420;
/// Logical notification height.
pub const height = 120;
const Label = struct {
    binding: u32,
    rect: render.Rect,
    background: render.Rgb,
    foreground: render.Rgb,
    inset_x: u32,
    inset_y: u32,
    wrap: bool,
};
const default_source = @embedFile("notification.lua");
const background_default: render.Rgb = .{ .red = 18, .green = 18, .blue = 24 };

/// Native default; no VM is needed to obtain the original presentation.
pub const default_plan: Plan = .{
    .background = background_default,
    .labels = .{
        .{ .binding = 3, .rect = .{ .x = 16, .y = 12, .width = 388, .height = 24 }, .background = background_default, .foreground = .{ .red = 235, .green = 235, .blue = 240 }, .inset_x = 0, .inset_y = 2, .wrap = false },
        .{ .binding = 4, .rect = .{ .x = 16, .y = 42, .width = 388, .height = 60 }, .background = background_default, .foreground = .{ .red = 190, .green = 192, .blue = 202 }, .inset_x = 0, .inset_y = 2, .wrap = true },
    },
};

/// Immutable native notification presentation, independent of the notification owner.
pub const Plan = struct {
    background: render.Rgb,
    labels: [2]Label,

    /// Compile a standalone role declaration for deterministic tests through the unified parser.
    pub fn compile(source: []const u8) !Plan {
        var config: shell.ShellConfig = undefined;
        const wrapped = try std.fmt.allocPrint(std.testing.allocator, "local role=(function()\n{s}\nend)()\nreturn Shell{{notification=role}}", .{source});
        defer std.testing.allocator.free(wrapped);
        const vm = admission.load(std.testing.allocator, wrapped, &config) catch return error.NotificationCompositionRefused;
        defer admission.close(std.testing.allocator, vm);
        if (config.count != 0 or config.has_notification == 0) return error.NotificationTemplateCount;
        return fromTemplate(&config.notification);
    }

    /// Validate the notification role and copy its two bound labels into a plan.
    pub fn fromTemplate(template: *const shell.Template) !Plan {
        if (template.selector_len != 1 or template.selector[0] != '*') return error.NotificationOutputSelector;
        const tree = &template.config;
        if (tree.count != 3 or tree.nodes[0].kind != 4 or tree.nodes[0].width != width or tree.nodes[0].height != height) return error.NotificationRoleExtent;
        const rectangles = try shell.layout(tree);
        var plan: Plan = .{ .background = rgb(tree.nodes[0].color), .labels = undefined };
        var seen: u8 = 0;
        for (tree.nodes[1..3], 1..) |node, i| {
            if (node.kind != 1 or node.binding < 3 or node.binding > 4 or node.action != 0) return error.NotificationBinding;
            const bit: u8 = @as(u8, 1) << @intCast(node.binding - 3);
            if (seen & bit != 0) return error.NotificationBinding;
            seen |= bit;
            if (node.inset_x >= node.width or node.inset_y >= node.height) return error.NotificationTextInset;
            plan.labels[i - 1] = .{
                .binding = node.binding,
                .rect = rectangles[i],
                .background = rgb(node.color),
                .foreground = rgb(node.foreground),
                .inset_x = node.inset_x,
                .inset_y = node.inset_y,
                .wrap = node.wrap == 1,
            };
        }
        return plan;
    }

    /// Paint the admitted summary and body using the actual notification payload.
    pub fn draw(self: *const Plan, root: render.Canvas, painter: *native_ui.Painter, item: *const history.Presentation) !void {
        for (self.labels) |label| {
            const child = try root.child(label.rect);
            try child.fill(label.background);
            const text = if (label.binding == 3) item.summary else item.body;
            if (label.wrap) {
                try painter.drawWrapped(child, text, label.foreground, @floatFromInt(label.inset_x), @floatFromInt(label.inset_y), @intCast(label.rect.width - label.inset_x), @intCast(label.rect.height));
            } else {
                try painter.draw(child, text, label.foreground, @floatFromInt(label.inset_x), @floatFromInt(label.inset_y));
            }
        }
    }
};

fn rgb(color: u32) render.Rgb {
    return .{ .red = @truncate(color >> 16), .green = @truncate(color >> 8), .blue = @truncate(color) };
}

test "notification presentation admission rejects duplicates, invalid extent, and unrelated capabilities" {
    const plan = try Plan.compile(default_source);
    try std.testing.expectEqualDeep(default_plan, plan);
    try std.testing.expectEqual(@as(u32, 388), plan.labels[0].rect.width);
    try std.testing.expectEqual(@as(i32, 42), plan.labels[1].rect.y);
    const invalid = [_][]const u8{
        "return Banner{id=1,width=419,height=120,padding=0,gap=0,color=0,children={Label{id=2,width=24,height=20,color=0,bind='notification_summary'},Label{id=3,width=24,height=20,color=0,bind='notification_body'}}}",
        "return Banner{id=1,width=420,height=120,padding=0,gap=0,color=0,children={Label{id=2,width=24,height=20,color=0,bind='notification_summary'},Label{id=3,width=24,height=20,color=0,bind='notification_summary'}}}",
        "return Banner{id=1,width=420,height=120,padding=0,gap=0,color=0,children={Label{id=2,width=24,height=20,color=0,bind='clock'},Label{id=3,width=24,height=20,color=0,bind='notification_body'}}}",
        "while true do end",
    };
    for (invalid) |source| {
        if (Plan.compile(source)) |_| return error.UnexpectedAdmission else |_| {}
    }
}

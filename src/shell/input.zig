//! Wayspot interaction policy over Wattle's ordered input deliveries.
const std = @import("std");
const wattle = @import("wattle_ui_window");
const keys = wattle.keysyms;

/// Logical pointer coordinates consumed by hit testing.
pub const Point = struct { x: f64, y: f64 };

/// The input facts that the picker, banner and shell panels consume.
pub const Event = union(enum) {
    keyboard_enter,
    keyboard_leave,
    key: wattle.input.Key,
    ime_enter,
    ime_leave,
    ime: wattle.ime.Transaction,
    pointer_enter: Point,
    pointer_leave,
    motion: Point,
    button: struct { code: u32, pressed: bool, at: Point },
    scroll: i8,
};

fn point(at: wattle.input.Point) Point {
    return .{ .x = at.x.toDouble(), .y = at.y.toDouble() };
}

/// One surface's bounded wheel accumulator; one step is 120 wheel units.
pub const Scroll = struct {
    units: i64 = 0,
    distance: f64 = 0,
    steps: ?i64 = null,
    highres: ?i64 = null,

    /// Interpret a frame once, preferring high-resolution units to discrete
    /// ticks and both to continuous distance. A leave retires all residue.
    pub fn translate(self: *Scroll, delivery: wattle.input.Delivery) ?Event {
        return switch (delivery) {
            .ime => |ime| switch (ime) {
                .enter => .ime_enter,
                .leave => .ime_leave,
                .transaction => |edit| .{ .ime = edit },
            },
            .input => |event| switch (event.value) {
                .keyboard_enter => .keyboard_enter,
                .keyboard_leave => .keyboard_leave,
                .key => |key| .{ .key = key },
                .pointer_enter => |enter| .{ .pointer_enter = point(enter.at) },
                .pointer_leave => blk: {
                    self.* = .{};
                    break :blk .pointer_leave;
                },
                .motion => |motion| .{ .motion = point(motion.at) },
                .button => |button| .{ .button = .{ .code = button.code, .pressed = button.pressed, .at = point(button.at) } },
                .axis => |axis| blk: {
                    if (axis.axis == .vertical_scroll) self.distance += axis.value.toDouble();
                    break :blk null;
                },
                .axis_discrete => |axis| blk: {
                    if (axis.axis == .vertical_scroll) self.steps = (self.steps orelse 0) +| axis.steps;
                    break :blk null;
                },
                .axis_value120 => |axis| blk: {
                    if (axis.axis == .vertical_scroll) self.highres = (self.highres orelse 0) +| axis.units;
                    break :blk null;
                },
                .pointer_frame => blk: {
                    const units = self.highres orelse if (self.steps) |steps| steps *| 120 else @as(i64, @intFromFloat(std.math.clamp(self.distance * 12, -720.0, 720.0)));
                    self.units = std.math.clamp(self.units +| units, -720, 720);
                    const ticks = @divTrunc(self.units, 120);
                    self.units -= ticks * 120;
                    self.steps = null;
                    self.highres = null;
                    self.distance = 0;
                    break :blk if (ticks == 0) null else .{ .scroll = @intCast(ticks * 3) };
                },
                else => null,
            },
        };
    }
};

/// Only picker text, editing and navigation repeat. One-shot actions do not.
pub fn repeatEligible(key: wattle.input.Key) bool {
    if (!key.repeatable or key.compose_consumed or key.modifiers.control or key.modifiers.alt or key.modifiers.logo) return false;
    return key.text_len != 0 or switch (key.symbol) {
        keys.XKB_KEY_BackSpace, keys.XKB_KEY_Up, keys.XKB_KEY_Down, keys.XKB_KEY_Left, keys.XKB_KEY_Right, keys.XKB_KEY_Delete => true,
        else => false,
    };
}

test "wheel metadata is coalesced once per frame and leave drops residual" {
    const t = std.testing;
    var scroll: Scroll = .{};
    try t.expect(scroll.translate(.{ .input = .{ .surface = undefined, .value = .{ .axis = .{ .time = 0, .axis = .vertical_scroll, .value = .fromInt(40) } } } }) == null);
    try t.expect(scroll.translate(.{ .input = .{ .surface = undefined, .value = .{ .axis_discrete = .{ .axis = .vertical_scroll, .steps = 3 } } } }) == null);
    try t.expect(scroll.translate(.{ .input = .{ .surface = undefined, .value = .{ .axis_value120 = .{ .axis = .vertical_scroll, .units = 120 } } } }) == null);
    try t.expectEqual(@as(i8, 3), scroll.translate(.{ .input = .{ .surface = undefined, .value = .pointer_frame } }).?.scroll);
    scroll.units = 60;
    try t.expectEqual(Event.pointer_leave, scroll.translate(.{ .input = .{ .surface = undefined, .value = .pointer_leave } }).?);
    try t.expectEqual(@as(i64, 0), scroll.units);
}

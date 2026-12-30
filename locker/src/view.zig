//! Opaque lock presentation over the shared authored view and typed hit owner.
//! No input data, password material or authentication authority enters the VM.
const std = @import("std");
const Lua = @import("lua_mod");
const render = @import("wattle_render");
const shared = @import("wayspot_view");
const Layout = shared.layout;
const Intent = enum { submit };
const Authored = Layout.Frame(Intent, void);
const Paint = shared.presentation.Renderer(Intent, void);
const Self = @This();

/// Feedback for the only interactive control.
pub const State = enum { idle, hover, pressed };
/// Only coarse feedback crosses into the renderer.
pub const Feedback = enum { demo, start, ready, entered, checking, failed, invalid };
/// The one committed presentation intent, not an authentication outcome.
pub const Hit = Paint.Hit;

vm: Lua,
callback: Lua.Callback,
renderer: *render.Renderer,
painter: Paint,

/// Keep one private interpreter and renderer for the provider's lifetime.
pub fn init(self: *Self, allocator: std.mem.Allocator) !void {
    try self.vm.initWithLibraries(.{ .source_bytes = 64 * 1024, .callbacks = 4 }, .{
        .base = true,
        .string = true,
        .table = true,
        .math = true,
    });
    errdefer self.vm.deinit();
    self.callback = try self.vm.retain(try self.vm.run(Layout.source ++ "\n" ++ @embedFile("lock.lua")));
    self.renderer = try render.Renderer.init(allocator, .{ .limits = .{
        .max_textures = 64,
        .max_texture_bytes = 4 * 1024 * 1024,
        .max_total_texture_bytes = 16 * 1024 * 1024,
    } });
    self.painter = .{ .allocator = allocator, .renderer = self.renderer };
}

/// Retire private view objects; no provider or authentication state is owned here.
pub fn deinit(self: *Self) void {
    self.painter.resetPainters();
    self.renderer.deinit();
    self.vm.deinit();
}

/// Stage the exact logical authored frame and its native pixels.
pub fn paint(self: *Self, target: render.Target, logical: render.Extent, scale: u32, state: State, feedback: Feedback, window: bool, synthetic: bool) !void {
    var storage: [256]u8 = undefined;
    const source = try std.fmt.bufPrint(&storage, "return {{width={d},height={d},interaction='{t}',feedback='{t}',window={},synthetic={},node_limit={d}}}", .{
        logical.width, logical.height, state, feedback, window, synthetic, Layout.max_nodes,
    });
    // zig-audit: acknowledge discard
    // reason: The retained view consumes this protected result slot.
    _ = try self.vm.run(source);
    defer self.vm.discardResult();
    const value = try self.vm.callWithResult(self.callback, 100_000);
    var decoder: Decode = .{};
    const frame = try Authored.read(value, logical.width, logical.height, Decode, &decoder);
    try self.painter.paint(.{ .view = &frame }, .{ .target = target, .logical = logical, .scale = scale });
}

/// Only call after the provider accepts the exact buffer commit.
pub fn present(self: *Self) ?Hit {
    self.painter.present();
    if (self.painter.painted.count == 0) return null;
    std.debug.assert(self.painter.painted.count == 1);
    return self.painter.painted.items[0];
}

/// Test only the exact committed painted occurrence in logical coordinates.
pub fn contains(hit: Hit, x: f64, y: f64) bool {
    return Paint.hitContains(hit.bounds, x, y);
}

const Decode = struct {
    /// Decode only the one presentation request, with no destination or raw input.
    pub fn field(_: *Decode, node: *Layout.Node(Intent, void), key: []const u8, value: Lua.Value) !void {
        if (!Layout.eq(key, "action")) return error.UnknownField;
        var fields = try value.table();
        defer fields.deinit();
        while (fields.next()) |entry| {
            if (!Layout.eq(entry.key.string() orelse return error.ExpectedConfigKey, "kind")) return error.ViewAction;
            if (!Layout.eq(entry.value.string() orelse return error.ExpectedString, "submit")) return error.ViewAction;
            node.action = .submit;
        }
        if (node.action == null) return error.ViewAction;
    }

    /// The role has no additional action combinations.
    pub fn finish(_: *Decode, _: *Layout.Node(Intent, void)) !void {}
};

test "default authored presentation has one committed intent and an opaque view across densities" {
    const t = std.testing;
    var owner: Self = undefined;
    try owner.init(t.allocator);
    defer owner.deinit();
    for ([_]u32{ 120, 180, 240 }) |scale| {
        const width: u32 = 960;
        const height: u32 = 720;
        const pixels = try t.allocator.alloc(u32, width * height);
        defer t.allocator.free(pixels);
        const bytes = std.mem.sliceAsBytes(pixels);
        const target = try render.Target.init(bytes, .{ .width_px = width, .height_px = height, .stride_bytes = width * 4, .max_bytes = bytes.len });
        const logical: render.Extent = .{ .width = width * 120 / scale, .height = height * 120 / scale };
        for ([_]Feedback{ .ready, .checking, .failed }, [_]u32{ 0x92ecdc, 0xb1c1df, 0xffb79d }) |feedback, color| {
            try owner.paint(target, logical, scale, .idle, feedback, false, true);
            try t.expectEqual(@as(u32, 0x10131e), pixels[20 * width + 20] & 0xffffff);
            try t.expectEqual(color, pixels[(height / 2 + 60) * width + (width / 2 - 100)] & 0xffffff);
            if (owner.present()) |hit| {
                try t.expect(feedback != .checking);
                try t.expect(contains(hit, @floatFromInt(logical.width / 2), @floatFromInt(logical.height / 2 + 40)));
                try t.expect(!contains(hit, 16, 12));
            } else try t.expect(feedback == .checking);
        }
    }
}

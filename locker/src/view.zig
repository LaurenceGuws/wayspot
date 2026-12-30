//! Opaque lock presentation over the shared authored view and typed hit owner.
//! No input data, password material or authentication authority enters the VM.
const std = @import("std");
const Lua = @import("lua_mod");
const render = @import("wattle_render");
const shared = @import("wayspot_view");
const Layout = shared.layout;
const Profile = shared.profile;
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
vm_live: bool,
custom: bool,
modules: Profile.Modules,
present_ready: bool = false,
callback: Lua.Callback,
renderer: *render.Renderer,
painter: Paint,

/// Selected owner-controlled profile file; absent means the bundled default.
pub const ProfileInput = struct { io: std.Io, path: []const u8 };

/// Resolve only the same absolute XDG Wayspot configuration directory.
pub fn profilePath(process: std.process.Init) !?[]u8 {
    const directory = Profile.directory(process.gpa, process.environ_map.get("XDG_CONFIG_HOME"), process.environ_map.get("HOME")) catch |err| switch (err) {
        error.ResidentConfigHomeMissing => return null,
        else => return err,
    };
    defer process.gpa.free(directory);
    return try std.fs.path.join(process.gpa, &.{ directory, "lock.lua" });
}

/// Keep one private interpreter and renderer for the provider's lifetime.
pub fn init(self: *Self, allocator: std.mem.Allocator, profile: ?ProfileInput) !void {
    self.vm_live = false;
    self.custom = false;
    self.present_ready = false;
    if (profile) |input| {
        var storage: [16 * 1024 + 1]u8 = undefined;
        if (Profile.read(input.io, input.path, &storage)) |source| {
            self.start(source, profile) catch |err| {
                std.log.warn("lock profile refused ({t}); using bundled view", .{err});
                try self.start(@embedFile("lock.lua"), null);
            };
        } else |err| {
            if (err != error.FileNotFound) std.log.warn("lock profile unavailable ({t}); using bundled view", .{err});
            try self.start(@embedFile("lock.lua"), null);
        }
    } else try self.start(@embedFile("lock.lua"), null);
    errdefer self.stopVm();
    self.renderer = try render.Renderer.init(allocator, .{ .limits = .{
        .max_textures = 64,
        .max_texture_bytes = 4 * 1024 * 1024,
        .max_total_texture_bytes = 16 * 1024 * 1024,
    } });
    self.painter = .{ .allocator = allocator, .renderer = self.renderer };
}

fn start(self: *Self, source: []const u8, profile: ?ProfileInput) !void {
    std.debug.assert(!self.vm_live);
    self.custom = false;
    try self.vm.initWithLibraries(.{ .source_bytes = 64 * 1024, .callbacks = 4 }, .{
        .base = true,
        .string = true,
        .table = true,
        .math = true,
    });
    self.vm_live = true;
    errdefer self.stopVm();
    self.modules = .{};
    if (profile) |input| try self.modules.open(input.io, input.path);
    defer self.modules.close();
    const bootstrap = try self.vm.retain(try self.vm.run(Profile.lua_source ++ "\n" ++ Layout.source ++ "\n" ++ @embedFile("profile.lua")));
    const install_imports = try self.vm.retain(try self.vm.call(bootstrap, 1, 100_000));
    // zig-audit: acknowledge discard
    // reason: The trusted bootstrap retains only the private geometry function.
    _ = try self.vm.callWithIntegerFunction(bootstrap, 5, 3, Layout.geometry);
    self.vm.discardResult();
    const config = try Profile.configure(&self.vm, bootstrap, install_imports, &self.modules, source);
    var view = try config.field("view");
    defer view.deinit();
    self.callback = try self.vm.retain(view.value orelse return error.ExpectedView);
    self.custom = profile != null;
}

fn stopVm(self: *Self) void {
    if (self.vm_live) self.vm.deinit();
    self.vm_live = false;
}

/// Retire private view objects; no provider or authentication state is owned here.
pub fn deinit(self: *Self) void {
    self.painter.resetPainters();
    self.renderer.deinit();
    self.stopVm();
}

/// Stage the exact logical authored frame and its native pixels.
pub fn paint(self: *Self, target: render.Target, logical: render.Extent, scale: u32, state: State, feedback: Feedback, window: bool, synthetic: bool) !void {
    self.present_ready = false;
    self.paintFrame(target, logical, scale, state, feedback, window, synthetic) catch |err| {
        if (!self.custom) return err;
        std.log.warn("lock profile render refused ({t}); using bundled view", .{err});
        self.stopVm();
        try self.start(@embedFile("lock.lua"), null);
        try self.paintFrame(target, logical, scale, state, feedback, window, synthetic);
    };
    self.present_ready = true;
}

fn paintFrame(self: *Self, target: render.Target, logical: render.Extent, scale: u32, state: State, feedback: Feedback, window: bool, synthetic: bool) !void {
    var storage: [256]u8 = undefined;
    const source = try std.fmt.bufPrint(&storage, "return {{width={d},height={d},interaction='{t}',feedback='{t}',window={},synthetic={},node_limit={d}}}", .{
        logical.width, logical.height, state, feedback, window, synthetic, Layout.max_nodes,
    });
    // zig-audit: acknowledge discard
    // reason: The retained view consumes this protected result slot.
    _ = try self.vm.run(source);
    defer self.vm.discardResult();
    const value = try self.vm.callWithResult(self.callback, 100_000);
    var decoder: Decode = .{ .allow_submit = feedback != .checking };
    const frame = try Authored.read(value, logical.width, logical.height, Decode, &decoder);
    try self.painter.paint(.{ .view = &frame }, .{ .target = target, .logical = logical, .scale = scale });
}

/// Only call after the provider accepts the exact buffer commit.
pub fn present(self: *Self) ?Hit {
    if (!self.present_ready) return null;
    self.present_ready = false;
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
    allow_submit: bool,
    submit_count: usize = 0,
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

    /// Reject more than one presentation intent or one during checking.
    pub fn finish(self: *Decode, node: *Layout.Node(Intent, void)) !void {
        if (node.action != null) {
            if (!self.allow_submit or self.submit_count != 0) return error.ViewAction;
            self.submit_count += 1;
        }
    }
};

test "default authored presentation has one committed intent and an opaque view across densities" {
    const t = std.testing;
    var owner: Self = undefined;
    try owner.init(t.allocator, null);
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

test "compact authored presentation keeps a centered control and a full cover" {
    const t = std.testing;
    var owner: Self = undefined;
    try owner.init(t.allocator, null);
    defer owner.deinit();
    for ([_]render.Extent{
        .{ .width = 143, .height = 179 },
        .{ .width = 144, .height = 180 },
        .{ .width = 279, .height = 360 },
        .{ .width = 280, .height = 360 },
    }) |logical| {
        const width = logical.width;
        const height = logical.height;
        const pixels = try t.allocator.alloc(u32, width * height);
        defer t.allocator.free(pixels);
        const bytes = std.mem.sliceAsBytes(pixels);
        const target = try render.Target.init(bytes, .{ .width_px = width, .height_px = height, .stride_bytes = width * 4, .max_bytes = bytes.len });
        for (std.enums.values(Feedback)) |feedback| {
            try owner.paint(target, logical, 120, .idle, feedback, false, true);
            try t.expectEqual(@as(u32, 0x10131e), pixels[0] & 0xffffff);
            try t.expectEqual(@as(u32, 0x10131e), pixels[pixels.len - 1] & 0xffffff);
            const hit = owner.present();
            if (width < 144 or height < 180 or feedback == .checking) {
                try t.expect(hit == null);
            } else {
                const button = hit orelse return error.MissingCompactHit;
                try t.expect(contains(button, @floatFromInt(width / 2), @floatFromInt(height / 2 + 40)));
                try t.expect(!contains(button, 0, 0));
                try t.expectEqual(@as(u32, 44), button.bounds.height);
            }
        }
    }
}

test "owner lock profile uses the shared local imports and only adds a presentation intent" {
    const t = std.testing;
    var fixture = t.tmpDir(.{});
    defer fixture.cleanup();
    const io = t.io;
    try fixture.dir.writeFile(io, .{ .sub_path = "theme.lua", .data = "return {fill=0x345678}" });
    try fixture.dir.writeFile(io, .{ .sub_path = "lock.lua", .data =
        \\local lock=require("wayspot.lock")
        \\local button=require("wattle.button")
        \\local box=require("wattle.box")
        \\local theme=require("theme")
        \\assert(require("theme")==theme)
        \\return lock.new {view=function()
        \\  local w,h=lock.size()
        \\  local state=lock.state()
        \\  assert(state.password == nil and state.keys == nil and lock.unlock == nil)
        \\  if state.feedback=="checking" then return box.new{width=w,height=h,fill=theme.fill} end
        \\  return button.new{width=w,height=h,fill=theme.fill,action=lock.submit()}
        \\end}
    });
    var path_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_storage[0..try fixture.dir.realPath(io, &path_storage)];
    const path = try std.fs.path.join(t.allocator, &.{ root, "lock.lua" });
    defer t.allocator.free(path);
    var owner: Self = undefined;
    try owner.init(t.allocator, .{ .io = io, .path = path });
    defer owner.deinit();
    try t.expect(owner.custom);
    var pixels: [64 * 48]u32 = undefined;
    const bytes = std.mem.sliceAsBytes(&pixels);
    const target = try render.Target.init(bytes, .{ .width_px = 64, .height_px = 48, .stride_bytes = 64 * 4, .max_bytes = bytes.len });
    const logical: render.Extent = .{ .width = 64, .height = 48 };
    try owner.paint(target, logical, 120, .idle, .ready, false, false);
    try t.expectEqual(@as(u32, 0x345678), pixels[0] & 0xffffff);
    try t.expect(owner.present() != null);
    try owner.paint(target, logical, 120, .idle, .checking, false, false);
    try t.expect(owner.present() == null);
    try t.expect(owner.custom);
}

test "malformed or refused authored profiles use the same default and failed paint cannot publish a hit" {
    const t = std.testing;
    var fixture = t.tmpDir(.{});
    defer fixture.cleanup();
    const io = t.io;
    var path_storage: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_storage[0..try fixture.dir.realPath(io, &path_storage)];
    const path = try std.fs.path.join(t.allocator, &.{ root, "lock.lua" });
    defer t.allocator.free(path);
    const logical: render.Extent = .{ .width = 480, .height = 360 };
    const pixels = try t.allocator.alloc(u32, logical.width * logical.height);
    defer t.allocator.free(pixels);
    const bytes = std.mem.sliceAsBytes(pixels);
    const target = try render.Target.init(bytes, .{ .width_px = logical.width, .height_px = logical.height, .stride_bytes = logical.width * 4, .max_bytes = bytes.len });
    const prefix = "local lock=require('wayspot.lock'); return lock.new{view=function() ";
    for ([_][]const u8{
        "return require('wayspot.clipboard')",
        "return require('../outside')",
        "return os.getenv('HOME')",
        "return require('wayspot.lock').new{on_key=function() end,view=function() end}",
        prefix ++ "error('refused') end}",
        prefix ++ "local b=require('wattle.button'); return b.new{width=40,height=20,action={kind='submit'}} end}",
        prefix ++ "while true do end end}",
        prefix ++ "local b=require('wattle.button'); local l=require('wattle.layout'); return l.row{children={b.new{width=20,height=20,action=lock.submit()},b.new{width=20,height=20,action=lock.submit()}}} end}",
    }) |source| {
        try fixture.dir.writeFile(io, .{ .sub_path = "lock.lua", .data = source });
        var owner: Self = undefined;
        try owner.init(t.allocator, .{ .io = io, .path = path });
        defer owner.deinit();
        try owner.paint(target, logical, 120, .idle, .ready, false, false);
        try t.expect(!owner.custom);
        try t.expectEqual(@as(u32, 0x10131e), pixels[0] & 0xffffff);
        const hit = owner.present() orelse return error.MissingDefaultHit;
        try t.expect(contains(hit, 240, 220));
        // A staged occurrence cannot be published after an intervening failed
        // paint, including an invalid request to the bundled default itself.
        try owner.paint(target, logical, 120, .idle, .ready, false, false);
        try t.expectError(error.ScriptRejected, owner.paint(target, .{ .width = 0, .height = 360 }, 120, .idle, .ready, false, false));
        try t.expect(owner.present() == null);
    }
}

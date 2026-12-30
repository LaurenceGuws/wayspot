//! One opaque XRGB borrow per redraw. The illustration and the hit target
//! share the same output-local geometry. No assets from the login session.
const std = @import("std");
const render = @import("wattle_render");
const ui = @import("wattle_ui");

/// Feedback for the only interactive control.
pub const State = enum { idle, hover, pressed };

/// Only coarse feedback crosses into the renderer.
pub const Feedback = enum { demo, start, ready, entered, checking, failed, invalid };

/// Shared logical geometry for painting and pointer targeting.
pub const Layout = struct {
    scale: f32,
    x: f32,
    y: f32,

    /// Fit the action and labels into the available output.
    pub fn init(width: u32, height: u32) Layout {
        const w: f32 = @floatFromInt(width);
        const h: f32 = @floatFromInt(height);
        const scale = @min(w / 1000, h / 720);
        return .{ .scale = scale, .x = w * 0.085, .y = h * 0.50 + 48 * scale };
    }

    /// Reject the transparent corners of the rounded target.
    pub fn hit(self: Layout, x: f32, y: f32) bool {
        const dx = (x - self.x) / self.scale;
        const dy = (y - self.y) / self.scale - 28;
        const end = dx - std.math.clamp(dx, 28, 176);
        return end * end + dy * dy <= 28 * 28;
    }
};

fn mix(a: u32, b: u32, ratio: f32) u32 {
    const t: u32 = @intFromFloat(std.math.clamp(ratio, 0, 1) * 256);
    const rb = ((a & 0xff00ff) * (256 - t) + (b & 0xff00ff) * t) >> 8;
    const g = ((a & 0xff00) * (256 - t) + (b & 0xff00) * t) >> 8;
    return (rb & 0xff00ff) | (g & 0xff00);
}

fn hash(seed: u32) u32 {
    const n = (seed ^ (seed >> 16)) *% 0x7feb352d;
    const m = (n ^ (n >> 15)) *% 0x846ca68b;
    return m ^ (m >> 16);
}

fn noise(i: u32) f32 {
    return @as(f32, @floatFromInt(hash(i) & 65535)) / 65535;
}

// Piecewise linear silhouettes keep the snow ridges sharp at any density.
fn ridge(x: f32, heights: []const f32) f32 {
    const p = x * @as(f32, @floatFromInt(heights.len - 1));
    const i: usize = @intFromFloat(p);
    return heights[i] + (heights[i + 1] - heights[i]) * (p - @as(f32, @floatFromInt(i)));
}

fn landscape(target: render.Target, layout: Layout, state: State, feedback: Feedback) void {
    const w: f32 = @floatFromInt(target.width_px);
    const h: f32 = @floatFromInt(target.height_px);
    const s = layout.scale;
    const moon = 59 * s;
    const horizon: f32 = 0.715;
    for (0..target.width_px) |i| {
        const px = @as(f32, @floatFromInt(i)) + 0.5;
        const x = px / w;
        const dx = px - 0.759 * w;
        const shadow = std.math.clamp((0.63 - x) * 2.7, 0, 1);
        const rough = @sin(x * 129) * 0.003 + @sin(x * 417) * 0.0017 + noise(@intCast(i)) * 0.002;
        const far = ridge(x, &.{ 0.61, 0.48, 0.53, 0.45, 0.56, 0.59, 0.52, 0.56, 0.47, 0.52, 0.43, 0.49, 0.454, 0.52, 0.45, 0.49, 0.41, 0.48, 0.51, 0.46, 0.44 }) + rough;
        const summit = ridge(x, &.{ 0.53, 0.59, 0.54, 0.6, 0.63, 0.58, 0.67, 0.62, 0.65, 0.56, 0.575, 0.493, 0.455, 0.364, 0.438, 0.47, 0.53, 0.459, 0.491, 0.417, 0.37 }) + rough;
        const shore = ridge(x, &.{ 0.45, 0.53, 0.61, 0.59, 0.669, 0.64, 0.691, 0.68, 0.651, 0.627, 0.56, 0.49 }) + rough;
        const near = ridge(x, &.{ 0.65, 0.78, 0.79, 0.91, 0.946, 1.09, 1.11, 0.99, 0.94, 0.83, 0.73 }) + rough;
        const forest = ridge(x, &.{ 0.70, 0.8, 0.91, 0.98, 1.10, 1.15, 1.2, 1.25, 1.09, 0.96, 0.84 }) + rough;
        const cap = 0.49 + @sin(x * 94) * 0.027 + @sin(x * 268) * 0.017 + rough * 2;
        for (0..target.height_px) |j| {
            const py = @as(f32, @floatFromInt(j)) + 0.5;
            const y = py / h;
            const dy = py - 0.284 * h;
            const dist = (dx * dx + dy * dy) / (moon * moon);
            const glow = 1 / (1 + dist * 0.32);
            var color = mix(0x0b1634, 0x4b95aa, y * 1.78);
            color = mix(color, 0x99ebde, glow * 0.94);
            color = mix(color, 0xffc5a6, (y - 0.315) * 5.2);
            if (dist < 1.03) color = mix(color, 0xfff3ce, (1 - dist) * moon / 2 + 0.5);
            if (y >= far) color = mix(0x677d9b, 0xd6bac0, (y - far) * 5.7);
            if (y >= summit) {
                const flank = x + (y - 0.365) * 0.34 + rough;
                const light_edge = x - (y - 0.45) * 0.63 + rough;
                const lit = flank > 0.65 and light_edge < 0.725 or flank > 0.88 and light_edge < 0.90;
                color = mix(if (lit) 0x496c89 else 0x254568, 0x82a1b7, (y - 0.43) * 3.5);
                if (y < cap) {
                    const ice = if (lit) @as(u32, 0xffe2bf) else 0x9ec7d9;
                    const facet = @sin(flank * 111) + @sin(flank * 251) * 0.35 + @sin(light_edge * 59) * 0.7;
                    color = mix(ice, color, if (facet > 0.45) 0.50 else if (facet > -0.35) 0.18 else 0.03);
                }
            }
            if (y >= shore) color = mix(0x152f50, 0x335579, (y - shore) * 5);
            if (y >= horizon) {
                const ripple = noise(@intCast(j));
                const width = 0.01 + (y - horizon) * 0.43;
                const light = @max(0, 1 - @abs(x - 0.759 + (ripple - 0.5) * width) / width);
                color = mix(0x56899d, 0x0e2440, (y - horizon) * 3.7);
                color = mix(color, 0xffddb4, light * (0.12 + ripple * ripple * 0.79));
                color = mix(color, 0xaccbd4, ripple * 0.1);
            }
            if (y > near) color = 0x102841;
            if (y > forest) color = 0x09182d;
            color = mix(color, 0x08152b, shadow * 0.93);
            if (layout.hit(px, py)) color = switch (feedback) {
                .failed, .invalid => 0xffb79d,
                .start => if (state == .pressed) 0x55c7bd else if (state == .hover) 0xffe4ad else 0xffcf83,
                .checking => 0xb1c1df,
                .entered => if (state == .pressed) 0x55c7bd else 0x8ad8ff,
                else => switch (state) {
                    .idle => 0x92ecdc,
                    .hover => 0xc0fff0,
                    .pressed => 0x55c7bd,
                },
            };
            put(target, @intCast(i), @intCast(j), color);
        }
    }

    // Cold pinpoints, a few four-point glints and irregular fir boughs.
    for (0..142) |i| {
        const n: u32 = @intCast(i * 3);
        const x = noise(n + 1);
        const y = noise(n + 2) * 0.397;
        if (x < 0.25 and y < 0.13 or x < 0.46 and y > 0.2 or @abs(x - 0.759) < 0.075 and y > 0.18) continue;
        const radius = if (i % 19 == 0) 3.3 * s else s * (0.55 + noise(n + 3) * 0.86);
        line(target, x * w - radius, y * h, x * w + radius, y * h, @max(0.75, s), 0xc3eaee);
        line(target, x * w, y * h - radius, x * w, y * h + radius, @max(0.75, s), 0xc3eaee);
    }
    for (0..172) |i| {
        const n: u32 = @intCast(i * 2);
        const x = noise(n + 410);
        const base = ridge(x, &.{ 0.65, 0.78, 0.79, 0.91, 0.946, 1.09, 1.11, 0.99, 0.94, 0.83, 0.73 }) + 0.015;
        const height = (0.024 + noise(n + 411) * 0.153) * @abs(x - 0.5) * 2;
        if (base - height > 1 or x < 0.44 and base - height < 0.69) continue;
        const top: i32 = @intFromFloat((base - height) * h);
        const cx: i32 = @intFromFloat(x * w);
        const rows: u32 = @intFromFloat(height * h);
        for (0..rows) |j| {
            const level: f32 = @as(f32, @floatFromInt(j)) / @as(f32, @floatFromInt(rows));
            const half: i32 = @intFromFloat(height * h * (0.012 + level * (0.11 + 0.05 * @sin(level * 39) + 0.045 * noise(@intCast(j)))));
            const row = top + @as(i32, @intCast(j));
            var col = cx - half;
            while (col <= cx + half) : (col += 1) put(target, col, row, if (x < 0.4) 0x08152b else 0x102841);
        }
    }
}

fn put(target: render.Target, x: i32, y: i32, rgb: u32) void {
    if (x < 0 or y < 0 or x >= target.width_px or y >= target.height_px) return;
    const offset = @as(usize, @intCast(y)) * target.stride_bytes + @as(usize, @intCast(x)) * 4;
    std.mem.writeInt(u32, target.pixels[offset..][0..4], 0xff000000 | rgb, @import("builtin").cpu.arch.endian());
}

fn line(target: render.Target, ax: f32, ay: f32, bx: f32, by: f32, weight: f32, color: u32) void {
    const dx = bx - ax;
    const dy = by - ay;
    const length = dx * dx + dy * dy;
    const radius = weight * 0.5;
    const left: i32 = @intFromFloat(@min(ax, bx) - radius);
    const top: i32 = @intFromFloat(@min(ay, by) - radius);
    var y = top;
    while (@as(f32, @floatFromInt(y)) <= @max(ay, by) + radius + 1) : (y += 1) {
        var x = left;
        while (@as(f32, @floatFromInt(x)) <= @max(ax, bx) + radius + 1) : (x += 1) {
            const u = @as(f32, @floatFromInt(x)) + 0.5 - ax;
            const v = @as(f32, @floatFromInt(y)) + 0.5 - ay;
            const t = std.math.clamp((u * dx + v * dy) / length, 0, 1);
            if ((u - t * dx) * (u - t * dx) + (v - t * dy) * (v - t * dy) <= radius * radius) put(target, x, y, color);
        }
    }
}

fn label(a: std.mem.Allocator, renderer: *render.Renderer, canvas: render.Canvas, bytes: []const u8, size: f32, x: f32, y: f32, rgb: u32) !void {
    const painter = try ui.Painter.init(a, renderer, .{ .font_size = @intFromFloat(@round(size)), .scale = 1 });
    defer painter.deinit();
    try painter.draw(canvas, bytes, .{ .red = @truncate(rgb >> 16), .green = @truncate(rgb >> 8), .blue = @truncate(rgb) }, x, y);
}

/// Replace all pixels in one acquired XRGB buffer.
pub fn paint(a: std.mem.Allocator, target: render.Target, state: State, feedback: Feedback) !void {
    const layout = Layout.init(target.width_px, target.height_px);
    const s = layout.scale;
    const x = layout.x;
    const y = layout.y;
    landscape(target, layout, state, feedback);
    if (s < 0.3) return;
    const cx = x + 15 * s;
    const cy = 60 * s;
    for (0..6) |i| {
        const angle = @as(f32, @floatFromInt(i)) * std.math.pi / 3.0;
        const dx = @sin(angle) * s;
        const dy = @cos(angle) * s;
        line(target, cx, cy, cx + 15 * dx, cy + 15 * dy, 2.3 * s, 0x93ebdc);
        for ([_]f32{ -1, 1 }) |side|
            line(target, cx + 8 * dx, cy + 8 * dy, cx + 11 * dx + side * 4 * dy, cy + 11 * dy - side * 4 * dx, 2 * s, 0x93ebdc);
    }
    line(target, x + 157 * s, y + 28 * s, x + 177 * s, y + 28 * s, 2 * s, 0x0a2936);
    for ([_]f32{ -1, 1 }) |side| line(target, x + 170 * s, y + (28 + side * 7) * s, x + 177 * s, y + 28 * s, 2 * s, 0x0a2936);
    const renderer = try render.Renderer.init(a, .{ .limits = .{ .max_textures = ui.glyph_cache_capacity, .max_texture_bytes = 4 * 1024 * 1024, .max_total_texture_bytes = 8 * 1024 * 1024 } });
    defer renderer.deinit();
    const frame = try renderer.begin(target, try render.Viewport.fit(target, .{ .width = target.width_px, .height = target.height_px }));
    errdefer frame.abort() catch |err| std.log.err("preview frame retirement: {t}", .{err});
    const canvas = try frame.canvas();
    try label(a, renderer, canvas, "Snowman", 21 * s, x + 41 * s, cy - 15 * s, 0xeaf6fa);
    const synthetic = @hasDecl(@import("lock_options"), "test_service");
    if (@import("lock_options").window) {
        try label(a, renderer, canvas, if (synthetic) "Test input only" else "Sign-in check", 52 * s, x - 2 * s, y - 154 * s, 0xf6fbff);
        const message = switch (feedback) {
            .start => "Desktop unlocked. Click Begin to enter.",
            .ready => if (synthetic) "Use test input only." else "Type your login password. Input is hidden.",
            .entered => "Input hidden. Press Enter to check.",
            .checking => "Checking your account...",
            .invalid => "Input too long. Esc cancels.",
            else => return error.InvalidTrialFeedback,
        };
        try label(a, renderer, canvas, message, 18 * s, x, y - 74 * s, 0xbad0e0);
        try label(a, renderer, canvas, if (feedback == .start) "Begin" else if (feedback == .checking) "Checking" else "Check", 18 * s, x + 26 * s, y + 15 * s, 0x0a2936);
        try label(a, renderer, canvas, "Esc to cancel", 16 * s, x + 224 * s, y + 17 * s, 0xd3e0ec);
        return frame.end();
    }
    try label(a, renderer, canvas, if (synthetic) "Test session locked" else "Session locked", 52 * s, x - 2 * s, y - 154 * s, 0xf6fbff);
    const hint = switch (feedback) {
        .start => return error.InvalidTrialFeedback,
        .demo => "No password is needed for this preview.",
        .ready => if (synthetic) "Test input only. Use the trial controls." else "Type your password to unlock.",
        .entered => if (synthetic) "Test input entered." else "Password entered. Esc clears it.",
        .checking => "Checking password...",
        .failed => if (synthetic) "Test input rejected." else "Could not unlock. Type your password again.",
        .invalid => "Input too long. Press Esc to clear.",
    };
    try label(a, renderer, canvas, hint, 18 * s, x, y - 74 * s, 0xbad0e0);
    try label(a, renderer, canvas, if (feedback == .demo) "Unlock demo" else if (feedback == .checking) "Checking" else "Unlock", 18 * s, x + 26 * s, y + 15 * s, 0x0a2936);
    try label(a, renderer, canvas, if (synthetic) "Test session" else "or press Enter", 16 * s, x + 224 * s, y + 17 * s, 0xd3e0ec);
    try frame.end();
}

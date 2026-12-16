//! Owns the fixed picker's pixel rectangles and pointer hit testing.

const std = @import("std");
const wattle = @import("wattle_ui");
const render = @import("wattle_render");
const CanvasRect = render.Rect;
const TextField = wattle.TextField;
const RowLayout = wattle.RowLayout;

/// Picker logical width, independent of output density.
pub const window_width = 720;
/// Picker logical height, independent of output density.
pub const window_height = 520;
/// Maximum simultaneously displayed result rows.
pub const visible_rows = 14;
/// Logical side length of a result icon.
pub const icon_size = 22;

/// Slots preserve the original 30-pixel hit target and 28-pixel painted row.
pub const results = RowLayout.init(.{ .x = 8, .y = 90, .width = 696, .height = 30 * visible_rows }, 30, 2) catch @compileError("invalid fixed picker rows");

/// The toolbar is part of the existing picker window, not a desktop layer.
pub const toolbar = CanvasRect{ .x = 8, .y = 8, .width = 704, .height = 30 };
/// Search field and its shared IME/pointer geometry.
pub const query = TextField{ .bounds = .{ .x = 8, .y = 46, .width = 704, .height = 36 } };
/// Children are toolbar-local, never independent absolute hitboxes.
pub const clock_clip = CanvasRect{ .x = 507, .y = 1, .width = 189, .height = 28 };

/// Maximum toolbar tray slots before the clock.
pub const tray_capacity = 12;
const tray_size = 26;
const tray_right: i32 = 501;

/// Tray slots populate from right to left, immediately before the clock.
/// Zero items consume zero pixels; there are no placeholder application icons.
pub fn traySlot(index: usize) CanvasRect {
    std.debug.assert(index < tray_capacity);
    return .{
        .x = tray_right - tray_size * @as(i32, @intCast(index + 1)),
        .y = 2,
        .width = tray_size,
        .height = tray_size,
    };
}

fn contains(rect: CanvasRect, x: f32, y: f32) bool {
    return std.math.isFinite(x) and std.math.isFinite(y) and
        x >= @as(f32, @floatFromInt(rect.x)) and x < @as(f32, @floatFromInt(@as(i64, rect.x) + rect.width)) and
        y >= @as(f32, @floatFromInt(rect.y)) and y < @as(f32, @floatFromInt(@as(i64, rect.y) + rect.height));
}

const default_toolbar = toolbar;
const default_query = query;
const default_results = results;
const default_track = scrollbar_track;

/// Compiled spatial values; native widgets retain their own semantic policy.
pub const Layout = struct {
    background: render.Rgb = .{ .red = 18, .green = 18, .blue = 24 },
    toolbar_color: render.Rgb = .{ .red = 29, .green = 33, .blue = 43 },
    track_color: render.Rgb = .{ .red = 38, .green = 44, .blue = 52 },
    thumb_color: render.Rgb = .{ .red = 104, .green = 118, .blue = 136 },
    toolbar: CanvasRect = default_toolbar,
    query: TextField = default_query,
    results: RowLayout = default_results,
    scrollbar_track: CanvasRect = default_track,

    /// Resolve a tray slot relative to the admitted toolbar.
    pub fn trayAt(self: Layout, x: f32, y: f32, count: usize) ?usize {
        return trayAtRect(self.toolbar, x, y, count);
    }

    /// Compute the thumb relative to the admitted track.
    pub fn scrollbar(self: Layout, first: usize, shown: usize, total: usize) ?render.FractionalRect {
        return scrollbarRect(self.scrollbar_track, first, shown, total);
    }

    /// Check the admitted toolbar's half-open bounds.
    pub fn toolbarContains(self: Layout, x: f32, y: f32) bool {
        return contains(self.toolbar, x, y);
    }
};

/// Resolves a half-open toolbar slot to an admitted tray item.
pub fn trayAt(x: f32, y: f32, count: usize) ?usize {
    return trayAtRect(toolbar, x, y, count);
}

fn trayAtRect(bar: CanvasRect, x: f32, y: f32, count: usize) ?usize {
    if (count > tray_capacity or !contains(bar, x, y)) return null;
    const local_x = x - @as(f32, @floatFromInt(bar.x));
    const local_y = y - @as(f32, @floatFromInt(bar.y));
    for (0..count) |index| {
        if (contains(traySlot(index), local_x, local_y)) return index;
    }
    return null;
}
/// Result-list scrollbar clip in window coordinates.
pub const scrollbar_track = CanvasRect{
    .x = results.bounds.x + @as(i32, @intCast(results.bounds.width)) + 4,
    .y = results.bounds.y,
    .width = 4,
    .height = results.bounds.height,
};

/// Fractional thumb relative to its track; the track owns clipping.
pub fn scrollbar(first: usize, shown: usize, total: usize) ?render.FractionalRect {
    return scrollbarRect(scrollbar_track, first, shown, total);
}

fn scrollbarRect(track: CanvasRect, first: usize, shown: usize, total: usize) ?render.FractionalRect {
    if (total <= shown) return null;
    std.debug.assert(shown > 0);
    std.debug.assert(first <= total - shown);
    const shown_float: f64 = @floatFromInt(shown);
    const total_float: f64 = @floatFromInt(total);
    const track_height: f64 = @floatFromInt(track.height);
    const height = @max(16, track_height * shown_float / total_float);
    const offset = @as(f64, @floatFromInt(first)) / @as(f64, @floatFromInt(total - shown));
    return .{
        .x = 0,
        .y = (track_height - height) * offset,
        .width = @floatFromInt(track.width),
        .height = height,
    };
}

test "scrollbar maps first and last pages to track ends" {
    const first = scrollbar(0, visible_rows, 90).?;
    const last = scrollbar(90 - visible_rows, visible_rows, 90).?;
    try std.testing.expectEqual(@as(f64, 0), first.y);
    try std.testing.expectEqual(@as(f64, @floatFromInt(scrollbar_track.height)), last.y + last.height);
    try std.testing.expectEqual(null, scrollbar(0, visible_rows, visible_rows));
}

test "toolbar, search and all fourteen rows stay separate within the window" {
    try std.testing.expect(toolbar.y + @as(i32, @intCast(toolbar.height)) < query.bounds.y);
    try std.testing.expect(query.bounds.y + @as(i32, @intCast(query.bounds.height)) < results.bounds.y);
    try std.testing.expect(results.bounds.y + @as(i32, @intCast(results.bounds.height)) <= window_height);
    try std.testing.expectEqual(@as(usize, visible_rows), results.count());
    try std.testing.expectEqual(@as(?usize, null), results.at(20, @floatFromInt(toolbar.y + 5)));
    try std.testing.expectEqual(@as(?usize, null), results.at(20, @floatFromInt(query.bounds.y + 5)));
    try std.testing.expectEqual(@as(?usize, 0), results.at(20, 95));
    try std.testing.expectEqual(@as(?usize, visible_rows - 1), results.at(20, 485));
}

test "tray hitboxes stay within toolbar and never overlap the clock" {
    try std.testing.expectEqual(@as(?usize, null), trayAt(500, 20, 0));
    try std.testing.expectEqual(@as(?usize, 0), trayAt(495, 20, 1));
    try std.testing.expectEqual(@as(?usize, 1), trayAt(468, 20, 2));
    try std.testing.expectEqual(@as(?usize, null), trayAt(495, @floatFromInt(query.bounds.y), 2));
    try std.testing.expectEqual(@as(?usize, null), trayAt(std.math.nan(f32), 20, 1));
    try std.testing.expectEqual(@as(?usize, null), trayAt(495, 20, tray_capacity + 1));
    for (0..tray_capacity) |index| {
        const slot = traySlot(index);
        try std.testing.expect(slot.y >= 0);
        try std.testing.expect(slot.y + @as(i32, @intCast(slot.height)) <= toolbar.height);
        try std.testing.expect(slot.x + @as(i32, @intCast(slot.width)) <= clock_clip.x);
        try std.testing.expect(slot.x >= 0);
        const left: f32 = @floatFromInt(toolbar.x + slot.x);
        const top: f32 = @floatFromInt(toolbar.y + slot.y);
        const right = left + @as(f32, @floatFromInt(slot.width));
        const bottom = top + @as(f32, @floatFromInt(slot.height));
        try std.testing.expectEqual(@as(?usize, index), trayAt(left, top, tray_capacity));
        try std.testing.expectEqual(@as(?usize, index), trayAt(right - 0.25, bottom - 0.25, tray_capacity));
        try std.testing.expectEqual(@as(?usize, null), trayAt(left, bottom, tray_capacity));
        try std.testing.expect(trayAt(right, top, tray_capacity) != index);
        try std.testing.expect(trayAt(left - 0.25, top, tray_capacity) != index);
    }
}

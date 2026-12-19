//! Dedicated clipboard overlay. Lua chooses the layout at admission; this
//! transient view only borrows the history browser's bounded display data.
const std = @import("std");
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const editor = @import("wattle_ui_editor").Editor;
const grapheme = @import("wattle_ui_grapheme_editor");
const time = @import("time_c");
const Browser = @import("../clipboard/browser.zig");
const Restore = @import("../clipboard/restore.zig");
const Surfaces = @import("surfaces.zig");
const shm = @import("surface.zig");
const Plan = @import("composition.zig").ClipboardPlan;
const keys = shm.keysyms;
const Self = @This();

const inset = 12;
const rows_top = 70;
const row_height = 30;
const footer = 40;
const text_color: render.Rgb = .{ .red = 235, .green = 235, .blue = 240 };
const muted: render.Rgb = .{ .red = 163, .green = 178, .blue = 197 };

process: std.process.Init,
surfaces: *Surfaces,
plan: Plan,
browser: Browser,
query: [192]u8 = undefined,
len: usize = 0,
selected: usize = 0,
first: usize = 0,
requested: ?Browser.Key = null,
presented: ?Browser.Key = null,
restore_after_draw: ?Browser.Key = null,
painted_detail: ?Browser.Key = null,
first_frame: bool = true,
renderer: *render.Renderer,
painter: ?*ui.Painter = null,
scale: f32 = 0,

/// Open on the shared display without querying applications or starting a VM.
pub fn open(init: std.process.Init, surfaces: *Surfaces, plan: Plan, directory: []const u8) !*Self {
    const address = try Restore.endpoint(init, directory);
    const self = try init.gpa.create(Self);
    errdefer init.gpa.destroy(self);
    const renderer = try render.Renderer.init(init.gpa, .{ .limits = .{
        .max_textures = ui.glyph_cache_capacity,
        .max_texture_bytes = 16 * 1024 * 1024,
        .max_total_texture_bytes = 16 * 1024 * 1024,
    } });
    errdefer renderer.deinit();
    try surfaces.acquireTransient(.clipboard, init.gpa, init.io);
    errdefer surfaces.releaseTransient(.clipboard);
    // zig-audit: acknowledge discard
    // reason: The shell slot owns the surface; each turn borrows it from that slot.
    _ = try surfaces.createTransient(.clipboard, .{ .width = plan.width, .height = plan.height });
    self.* = .{
        .process = init,
        .surfaces = surfaces,
        .plan = plan,
        .browser = .{ .directory = directory, .target = .{ .address = address, .io = init.io } },
        .renderer = renderer,
    };
    self.browser.submitRequest(.list);
    return self;
}

/// Drop this exact surface and all preview borrows without waiting for disk.
pub fn close(self: *Self) void {
    self.surfaces.releaseTransient(.clipboard);
    self.browser.deinit();
    std.crypto.secureZero(u8, self.query[0..self.len]);
    if (self.painter) |painter| painter.deinit();
    self.renderer.deinit();
    self.process.gpa.destroy(self);
}

/// The resident polls the browser worker or restore receipt only while open.
pub fn fd(self: *const Self) i32 {
    return self.browser.fd();
}

/// Native expiry, Wattle repeat, and restore deadline, without idle polling.
pub fn waitTimeout(self: *const Self, tick: u64) ?u64 {
    const surface = self.surfaces.surface(.clipboard) orelse return 0;
    if (surface.hasEvents() or surface.canDraw() or self.browser.ready()) return 0;
    var wait: ?u64 = self.browser.expiryWait();
    if (self.browser.receipt >= 0) {
        const remaining = self.browser.deadline -| tick;
        wait = @min(wait orelse remaining, remaining);
    }
    if (surface.display.repeatDeadline()) |deadline| {
        const delay = deadline -| (shm.inputNow() catch return wait);
        const ms = (delay +| (std.time.ns_per_ms - 1)) / std.time.ns_per_ms;
        wait = @min(wait orelse ms, ms);
    }
    return wait;
}

fn visibleRows(self: *const Self) usize {
    return (self.plan.height - rows_top - footer) / row_height;
}

fn select(self: *Self, index: usize) void {
    const selected = @min(index, self.browser.count -| 1);
    if (selected != self.selected) self.restore_after_draw = null;
    self.selected = selected;
    const rows = self.visibleRows();
    if (self.selected < self.first) self.first = self.selected;
    if (self.selected >= self.first + rows) self.first = self.selected - rows + 1;
    self.first = @min(self.first, self.browser.count -| rows);
}

fn move(self: *Self, amount: i32) void {
    const at: i32 = @intCast(self.selected);
    self.select(@intCast(@max(0, at + amount)));
}

fn refreshFilter(self: *Self) void {
    self.restore_after_draw = null;
    self.browser.filter(self.query[0..self.len]);
    self.first = 0;
    self.select(0);
}

fn edit(self: *Self, before: usize, after: usize, text: []const u8) !bool {
    if (after != 0 or before > self.len or !std.unicode.utf8ValidateSlice(text)) return false;
    for (text) |byte| if (byte < 32 or byte == 127) return false;
    const at = self.len - before;
    if (at < self.len and self.query[at] & 0xc0 == 0x80) return false;
    if (text.len > self.query.len - at or (before == 0 and text.len == 0)) return false;
    var state = try editor.init(self.query[0..self.len], self.len, null);
    try state.replaceRange(&self.query, &self.len, .{ .start = at, .end = self.len }, text, null);
    self.refreshFilter();
    return true;
}

fn key(self: *const Self) ?Browser.Key {
    const row = self.browser.row(self.selected) orelse return null;
    return row.entry.key;
}

fn match(expected: ?Browser.Key, actual: ?Browser.Key) bool {
    if (expected) |a| return if (actual) |b| a.same(b) else false;
    return actual == null;
}

/// Returns false after receipt-confirmed restore, Escape, or surface loss.
pub fn turn(self: *Self) !bool {
    const surface = self.surfaces.surface(.clipboard) orelse return false;
    if (surface.closed() or surface.display.failed) return false;
    try surface.display.advanceRepeat();
    var dirty = self.browser.retireExpired();
    if (dirty) self.restore_after_draw = null;
    if (self.browser.ready()) {
        if (self.browser.receive(self.query[0..self.len])) {
            self.restore_after_draw = null;
            self.requested = null;
            self.select(self.selected);
        }
        if (self.browser.status == .restored) {
            std.log.info("clipboard restore accepted", .{});
            return false;
        }
        dirty = true;
    }
    for (0..64) |_| {
        const event = (try surface.nextEvent()) orelse break;
        switch (event) {
            .key => |pressed| {
                if (!pressed.pressed) continue;
                if (pressed.symbol == keys.XKB_KEY_Escape) return false;
                if (self.browser.status == .restoring) continue;
                if (pressed.text_len != 0) {
                    dirty = try self.edit(0, 0, pressed.utf8()) or dirty;
                    continue;
                }
                if (pressed.compose_consumed) continue;
                switch (pressed.symbol) {
                    keys.XKB_KEY_Up => self.move(-1),
                    keys.XKB_KEY_Down => self.move(1),
                    keys.XKB_KEY_Page_Up => self.move(-@as(i32, @intCast(self.visibleRows()))),
                    keys.XKB_KEY_Page_Down => self.move(@intCast(self.visibleRows())),
                    keys.XKB_KEY_BackSpace => {
                        var state = try editor.init(self.query[0..self.len], self.len, null);
                        try grapheme.erase(&state, &self.query, &self.len, .previous, null);
                        self.refreshFilter();
                    },
                    keys.XKB_KEY_Return, keys.XKB_KEY_KP_Enter => {
                        const id = self.key() orelse continue;
                        if (pressed.repeated or self.browser.status != .ready) continue;
                        if (match(self.presented, id)) {
                            self.restore_after_draw = null;
                            self.browser.restore(id);
                        } else {
                            // Input can outrun repaint. Bind Enter to this exact clip,
                            // not its row index, and wait for the matching commit.
                            self.restore_after_draw = id;
                        }
                    },
                    keys.XKB_KEY_F2 => {
                        const id = self.key() orelse continue;
                        if (pressed.repeated) continue;
                        self.restore_after_draw = null;
                        if (match(self.presented, id) and self.browser.status == .ready)
                            self.browser.submitRequest(.{ .pin = id });
                    },
                    keys.XKB_KEY_F5 => {
                        if (pressed.repeated) continue;
                        self.restore_after_draw = null;
                        self.browser.submitRequest(.list);
                    },
                    else => continue,
                }
                dirty = true;
            },
            .ime => |transaction| {
                if (self.browser.status == .restoring) continue;
                dirty = try self.edit(transaction.batch.before, transaction.batch.after, transaction.batch.commit.utf8()) or dirty;
            },
            .keyboard_enter, .ime_enter => dirty = true,
            .scroll => |rows| {
                if (self.browser.status != .ready) continue;
                self.move(rows);
                dirty = true;
            },
            .button => |button| {
                if (self.browser.status != .ready or button.code != 272 or button.pressed) continue;
                const extent = surface.configured() orelse continue;
                const xscale = @as(f64, @floatFromInt(extent.width)) / @as(f64, @floatFromInt(self.plan.width));
                const yscale = @as(f64, @floatFromInt(extent.height)) / @as(f64, @floatFromInt(self.plan.height));
                const scale = @min(xscale, yscale);
                const x = (button.at.x - (@as(f64, @floatFromInt(extent.width)) - @as(f64, @floatFromInt(self.plan.width)) * scale) / 2) / scale;
                const y = (button.at.y - (@as(f64, @floatFromInt(extent.height)) - @as(f64, @floatFromInt(self.plan.height)) * scale) / 2) / scale;
                if (x < inset or x >= @as(f64, @floatFromInt(inset + self.plan.list_width)) or y < rows_top or
                    y >= @as(f64, @floatFromInt(rows_top + row_height * self.visibleRows()))) continue;
                const index = self.first + @as(usize, @intFromFloat((y - rows_top) / row_height));
                if (index >= self.browser.count) continue;
                self.select(index);
                dirty = true;
            },
            else => {},
        }
    }
    const selected = self.key();
    if (self.restore_after_draw != null and !match(self.restore_after_draw, selected)) self.restore_after_draw = null;
    if (!match(self.requested, selected) and self.browser.status == .ready and self.restore_after_draw == null) {
        self.requested = selected;
        if (selected) |id| self.browser.preview(id);
    }
    if (dirty) surface.invalidate();
    switch (try surface.draw(self, paint)) {
        .closed => return false,
        .presented => {
            self.presented = selected;
            try surface.setImeContext(self.query[0..self.len], .{ inset + 8, 36, 1, 23 }, false);
            if (self.first_frame) {
                self.first_frame = false;
                std.log.info("clipboard view first attach", .{});
            }
            if (selected) |id| {
                if (!match(self.painted_detail, id) and self.browser.selectedDetail(id) != null) {
                    self.painted_detail = id;
                    // The receipt contains no clipboard text or image data.
                    std.log.debug("clipboard preview presented id={d}", .{id.id});
                }
            }
            if (self.restore_after_draw) |id| {
                self.restore_after_draw = null;
                self.browser.restore(id);
                surface.invalidate();
            }
        },
        else => {},
    }
    return true;
}

fn rgb(v: u32) render.Rgb {
    return .{ .red = @truncate(v >> 16), .green = @truncate(v >> 8), .blue = @truncate(v) };
}

fn paint(self: *Self, frame: shm.Frame) !void {
    const p = self.plan;
    const target = try render.Target.init(frame.pixels, .{
        .width_px = frame.extent.width,
        .height_px = frame.extent.height,
        .stride_bytes = frame.stride,
        .max_bytes = frame.pixels.len,
    });
    const viewport = try render.Viewport.fit(target, .{ .width = p.width, .height = p.height });
    const scale = @min(@as(f32, @floatFromInt(frame.extent.width)) / @as(f32, @floatFromInt(p.width)), @as(f32, @floatFromInt(frame.extent.height)) / @as(f32, @floatFromInt(p.height)));
    if (self.painter == null or self.scale != scale) {
        if (self.painter) |old| old.deinit();
        self.painter = null;
        self.painter = try ui.Painter.init(self.process.gpa, self.renderer, .{ .font_size = 16, .scale = scale });
        self.scale = scale;
    }
    const painter = self.painter.?;
    const pass = try self.renderer.begin(target, viewport);
    errdefer pass.abort() catch |err| std.log.warn("clipboard frame abort: {t}", .{err});
    try pass.clear(rgb(p.background));
    const root = try pass.canvas();
    const query = try root.child(.{ .x = inset, .y = 32, .width = p.width - 2 * inset, .height = 30 });
    try query.fill(rgb(p.pane));
    try painter.draw(root, "Clipboard history", text_color, inset, 9);
    try painter.draw(query, if (self.len == 0) "Search copied text" else self.query[0..self.len], if (self.len == 0) muted else text_color, 8, 5);

    const history = try root.child(.{ .x = inset, .y = rows_top, .width = p.list_width, .height = p.height - rows_top - footer });
    try history.fill(rgb(p.pane));
    for (self.first..@min(self.first + self.visibleRows(), self.browser.count)) |i| {
        const item = self.browser.row(i).?.entry;
        const row = try history.child(.{ .x = 0, .y = @intCast((i - self.first) * row_height), .width = p.list_width, .height = row_height });
        if (i == self.selected) try row.fill(rgb(p.selected));
        try painter.draw(row, if (item.key.pinned) "Pin" else if (item.image) "PNG" else "Txt", muted, 6, 6);
        const title = try row.child(.{ .x = 46, .y = 0, .width = p.list_width - 52, .height = row_height });
        try painter.draw(title, item.title(), text_color, 0, 6);
    }

    const preview_width = p.width - p.list_width - 3 * inset;
    const preview_height = p.height - rows_top - footer;
    const preview = try root.child(.{ .x = @intCast(p.list_width + 2 * inset), .y = rows_top, .width = preview_width, .height = preview_height });
    try preview.fill(rgb(p.pane));
    if (self.browser.row(self.selected)) |row| {
        const entry = row.entry;
        var metadata: [120]u8 = undefined;
        var age: [32]u8 = undefined;
        try painter.draw(preview, try std.fmt.bufPrint(&metadata, "{s}  /  {d} bytes  /  {s}{s}", .{
            if (entry.image) "PNG" else "Text", entry.bytes, try Browser.age(entry, &age), if (entry.key.pinned) "  /  Pinned" else "",
        }), muted, 12, 10);
        if (self.browser.selectedDetail(entry.key)) |detail| {
            if (detail.thumbnail) |thumb| {
                const src = try render.PixelView.init(&thumb.pixels, .{
                    .extent = .{ .width = thumb.width, .height = thumb.height },
                    .stride_bytes = thumb.width * 4,
                    .max_bytes = thumb.pixels.len,
                    .format = .rgba8,
                });
                const width: f32 = @floatFromInt(thumb.width * 3);
                const height: f32 = @floatFromInt(thumb.height * 3);
                try preview.drawImage(src, .{ .destination = .{ .x = 12, .y = 42, .width = width, .height = height }, .filter = .linear });
            } else if (detail.failed or entry.image or detail.text.len == 0) {
                try painter.draw(preview, if (detail.failed) "Preview unavailable" else entry.title(), text_color, 12, 42);
            } else {
                try painter.drawWrapped(preview, detail.text, text_color, 12, 42, @intCast(preview_width - 24), @intCast(preview_height - 52));
            }
        } else try painter.draw(preview, entry.title(), text_color, 12, 42);
    } else try painter.draw(preview, switch (self.browser.status) {
        .loading => "Loading history…",
        .restoring => "Restoring…",
        .unavailable => "History unavailable",
        .changed => "Clip changed. F5 to refresh.",
        .refused => "Restore refused. F5 to refresh.",
        else => if (self.len == 0) "No clips yet" else "No matches",
    }, muted, 12, 12);
    try painter.draw(root, "Enter restore  ·  F2 pin or unpin  ·  F5 refresh  ·  Esc close", muted, inset, @floatFromInt(p.height - 28));
    try pass.end();
}

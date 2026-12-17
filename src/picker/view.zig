//! Native layer-shell picker with retained Wattle CPU drawing resources.

const std = @import("std");
const apps = @import("../apps/catalog.zig");
const clock = @import("clock.zig");
const icon_path = @import("icon.zig");
const image = @import("image.zig");
const navigator = @import("navigator.zig");
const Clipboard = @import("../clipboard/browser.zig");
const picker = @import("root.zig");
const pixels = @import("geometry.zig");
const render = @import("wattle_render");
const wattle = @import("wattle_ui");
const text_engine = @import("wattle_text");
const visual = @import("wattle_text_visual");
const composition = @import("wattle_ui_composition");
const editor = @import("wattle_ui_editor");
const tray_icon = @import("../tray/icon.zig");
const Canvas = render.Canvas;
const Menu = wattle.Menu;
const UiOwner = @import("../ui/owner.zig");
const tray = @import("../tray/host.zig");
const tray_menu = @import("../tray/menu.zig");
// SNI activation uses button numbers 1/2/3.
const button_left: u8 = 1;
const button_middle: u8 = 2;
const button_right: u8 = 3;
const time = @import("time_c");
const shm = @import("../ui/surface.zig");
const Input = shm.Input;
const xkb = @import("xkb_c");

/// Native owns one layer and its CPU canvas for the picker lifetime.
pub const Native = struct {
    const font_size = 16;
    const max_icon_side = 8 * pixels.icon_size;
    const max_icon_bytes = max_icon_side * max_icon_side * 4;
    const glyph_bytes = 16 * 1024 * 1024;
    const icon_slots = picker.visible_row_capacity + tray.capacity;

    fn createRenderer(allocator: std.mem.Allocator) !*render.Renderer {
        return render.Renderer.init(allocator, .{ .limits = .{
            .max_textures = wattle.glyph_cache_capacity + icon_slots,
            .max_texture_bytes = glyph_bytes,
            .max_total_texture_bytes = glyph_bytes + icon_slots * max_icon_bytes,
        } });
    }

    const Icon = struct {
        const Rejection = enum {
            invalid_path,
            malformed_png,
            encoded_too_large,
            dimensions_too_large,
            decoder_budget,
        };

        const Texture = union(enum) {
            missing,
            rejected: Rejection,
            loaded: render.Texture,
        };

        app_index: u16,
        texture: Texture,
    };

    ui_owner: *UiOwner,
    layout: pixels.Layout = .{},
    model: ?*picker.State = null,
    clip_mode: bool = false,
    clip_rows: [picker.visible_row_capacity]?Clipboard.Key = @splat(null),
    drawn_confirm: ?Clipboard.Key = null,
    drawn_selection: ?Clipboard.Key = null,
    pressed_control: ?picker.Event = null,
    native_display: ?*shm.Display = null,
    native_surface: ?*shm.Surface = null,
    canvas: ?render.Target = null,
    canvas_scale: f32 = 1,
    first_attach: bool = false,
    stop_fd: std.posix.fd_t = -1,
    applications: []const apps.App,
    allocator: std.mem.Allocator,
    io: std.Io,
    home: []const u8,
    renderer: ?*render.Renderer = null,
    text: ?*wattle.Painter = null,
    query_presentation: ?*QueryPresentation = null,
    icons: [picker.visible_row_capacity]Icon = undefined,
    icon_count: usize = 0,
    clock_deadline: u64 = 0,
    initialized: bool = false,
    tray_enabled: bool = true,
    tray_wake_fd: std.posix.fd_t = -1,
    tray_threads_initialized: bool = false,
    tray_worker: ?std.Thread = null,
    tray_worker_ready: std.atomic.Value(bool) = .init(false),
    tray_stop: std.atomic.Value(bool) = .init(false),
    tray_next_refresh: ?u64 = null,
    tray_worker_snapshot: ?tray.Snapshot = null,
    tray_snapshot: tray.Snapshot = .{},
    tray_textures: [tray.capacity]?render.Texture = @splat(null),
    menu: ?OpenMenu = null,
    menu_watch: ?tray_menu.Watch = null,
    menu_repaint_pending: bool = false,
    pressed_row: ?usize = null,

    /// Acquires the shared display and a tray completion eventfd.
    pub fn init(native: *Native) !void {
        std.debug.assert(!native.initialized);
        std.debug.assert(native.tray_wake_fd < 0);
        native.native_display = try native.ui_owner.acquireNative(native.allocator, native.io);
        errdefer {
            native.ui_owner.releaseNative();
            native.native_display = null;
        }
        if (native.tray_enabled) {
            const wake_fd = std.os.linux.eventfd(0, std.os.linux.EFD.CLOEXEC | std.os.linux.EFD.NONBLOCK);
            if (std.os.linux.errno(wake_fd) != .SUCCESS) return error.TrayWakeOpenFailed;
            native.tray_wake_fd = @intCast(wake_fd);
        }
        native.initialized = true;
    }

    /// Create and configure the native overlay before its first pixels.
    pub fn create(native: *Native) !void {
        std.debug.assert(native.initialized);
        std.debug.assert(native.renderer == null);
        comptime std.debug.assert(picker.visible_row_capacity == pixels.visible_rows);
        const display = native.native_display.?;
        const start = std.Io.Clock.awake.now(native.io);
        while (display.status() == .discovering) try native.readUntil(start);
        if (display.status() != .ready) return error.NativeDisplayNotReady;
        native.native_surface = try shm.Surface.create(display, .picker, .{ .width = pixels.window_width, .height = pixels.window_height }, null);
        errdefer native.retireSurface();
        while (native.native_surface.?.extent == null and !native.native_surface.?.closed) try native.readUntil(start);
        if (native.native_surface.?.closed) return error.NativePickerClosed;
    }

    /// Waits on native readiness and bounded visible deadlines.
    pub fn read(native: *Native) !picker.Events {
        std.debug.assert(native.native_surface != null);
        return native.readShm();
    }

    fn keyAction(native: *Native, key: u32) picker.Event {
        native.pressed_row = null;
        native.pressed_control = null;
        if (native.clip_mode and native.menu == null) switch (key) {
            xkb.XKB_KEY_F2 => return .clipboard_pin,
            xkb.XKB_KEY_F5 => return .clipboard_refresh,
            xkb.XKB_KEY_Delete => return .clipboard_delete,
            xkb.XKB_KEY_Return, xkb.XKB_KEY_KP_Enter => {
                if (native.drawn_confirm) |id| return .{ .clipboard_button = .{ .key = id, .action = .confirm } };
                if (native.drawn_selection) |id| return .{ .clipboard_button = .{ .key = id, .action = .restore } };
            },
            else => {},
        };
        return switch (key) {
            xkb.XKB_KEY_Escape => if (native.menu != null) blk: {
                native.closeMenu();
                break :blk .redraw;
            } else .escape,
            xkb.XKB_KEY_BackSpace => if (native.menu != null) blk: {
                native.closeMenu();
                break :blk .redraw;
            } else .backspace,
            xkb.XKB_KEY_Tab, xkb.XKB_KEY_ISO_Left_Tab => blk: {
                native.closeMenu();
                break :blk .tab;
            },
            xkb.XKB_KEY_Up => if (native.menu) |*menu| (if (menu.move(.up)) .redraw else .ignored) else .up,
            xkb.XKB_KEY_Down => if (native.menu) |*menu| (if (menu.move(.down)) .redraw else .ignored) else .down,
            xkb.XKB_KEY_Return, xkb.XKB_KEY_KP_Enter => if (native.menu) |*menu| (if (menu.widget.selected()) |index| native.clickMenu(menu.offset + index) else .ignored) else .enter,
            else => .ignored,
        };
    }
    fn closeMenu(native: *Native) void {
        if (native.menu_watch) |*watch| watch.deinit();
        native.menu_watch = null;
        native.menu_repaint_pending = false;
        if (native.menu == null) return;
        native.menu = null;
        // Menu pixels are view-owned, even when the model refuses an edit.
        if (native.native_surface) |surface| surface.invalidate();
    }

    fn textAction(native: *Native, bytes: []const u8) !picker.Event {
        const text = try picker.Text.init(bytes);
        native.closeMenu();
        native.pressed_row = null;
        native.pressed_control = null;
        return .{ .text = text };
    }
    fn motionAction(native: *Native, x: f32, y: f32) picker.Event {
        if (native.menu) |*menu| return if (menu.widget.hover(x, y)) .redraw else .ignored;
        return if (native.layout.results.at(x, y)) |row| .{ .hover = row } else .ignored;
    }
    fn clipControl(native: *const Native, x: f32, y: f32) ?picker.Event {
        if (native.layout.toolbarContains(x, y)) {
            const local_x = x - @as(f32, @floatFromInt(native.layout.toolbar.x));
            if (native.clip_mode) {
                if (local_x < 76) return .clipboard_back;
                if (local_x >= 80 and local_x < 178) return .clipboard_refresh;
            } else if (native.model != null and native.model.?.clipboard_dir != null and local_x < 124) return .clipboard_open;
        }
        if (!native.clip_mode) return null;
        const row = native.layout.results.at(x, y) orelse return null;
        const key = native.clip_rows[row] orelse return null;
        const local_x = x - @as(f32, @floatFromInt(native.layout.results.bounds.x));
        if (local_x >= 476 and local_x < 552 and native.drawn_confirm == null) return .{ .clipboard_button = .{ .key = key, .action = .restore } };
        if (local_x >= 554 and local_x < 614) return .{ .clipboard_button = .{ .key = key, .action = .pin } };
        if (local_x >= 616 and local_x < 696) {
            const confirm = if (native.drawn_confirm) |id| key.same(id) else false;
            return .{ .clipboard_button = .{ .key = key, .action = if (confirm) .confirm else .remove } };
        }
        return null;
    }

    fn buttonDown(native: *Native, button: u8, x: f32, y: f32) picker.Event {
        return blk: {
            native.pressed_row = null;
            native.pressed_control = null;
            if (native.menu) |*menu| {
                if (menu.widget.at(x, y)) |index| {
                    if (button == button_left)
                        break :blk native.clickMenu(menu.offset + index);
                }
                native.closeMenu();
                break :blk .redraw;
            }
            if (native.layout.trayAt(x, y, native.tray_snapshot.count)) |index| {
                break :blk native.openTray(index, button, x, y);
            }
            if (button == button_left) {
                native.pressed_control = native.clipControl(x, y);
                native.pressed_row = native.layout.results.at(x, y);
                if (native.pressed_row) |row| break :blk .{ .hover = row };
            }
            break :blk .ignored;
        };
    }
    fn buttonUp(native: *Native, button: u8, x: f32, y: f32) picker.Event {
        return blk: {
            // Retire the originating Wayland button grab before asking a
            // different window to receive focus. Only a matching row
            // release selects; tray/menu actions retain their own path.
            if (button != button_left) break :blk .ignored;
            const pressed = native.pressed_row;
            const control = native.pressed_control;
            native.pressed_row = null;
            native.pressed_control = null;
            if (control) |target| {
                const released = native.clipControl(x, y) orelse break :blk .ignored;
                if (native.menu != null or !std.meta.eql(target, released)) break :blk .ignored;
                break :blk target;
            }
            if (native.clipControl(x, y) != null) break :blk .ignored;
            if (pressed == null or native.menu != null or native.layout.results.at(x, y) != pressed) break :blk .ignored;
            break :blk .{ .click = pressed.? };
        };
    }
    fn scrollAction(native: *Native, rows: i8) picker.Event {
        native.pressed_row = null;
        native.pressed_control = null;
        if (native.menu) |*menu| return if (menu.scroll(rows)) .redraw else .ignored;
        return .{ .scroll = rows };
    }

    /// Replaces the frame with the current terminated query.
    pub fn draw(native: *Native, frame: *const picker.Frame) !void {
        const surface = native.native_surface.?;
        surface.invalidate();
        const result = try surface.draw(PaintContext{ .view = native, .frame = frame }, paintShm);
        if (result == .presented) {
            native.menu_repaint_pending = false;
            if (!native.first_attach) {
                native.first_attach = true;
                std.log.info("native picker first attach", .{});
            }
            try native.afterDraw(frame);
        }
    }

    const QueryPresentation = struct {
        source: [2 * picker.query_capacity]u8 = undefined,
        projected: [2 * picker.query_capacity]u8 = undefined,
        cache_source: [2 * picker.query_capacity]u8 = undefined,
        cache_len: usize = 0,
        edges: [visual.max_boundaries]wattle.display.Edge = undefined,
        bytes: [2 * picker.query_capacity]u8 = undefined,
        glyphs: [visual.max_glyphs]text_engine.Glyph = undefined,
        runs: [visual.max_runs]visual.Run = undefined,
        stops: [visual.max_stops]visual.Stop = undefined,
        boundaries: [visual.max_boundaries]visual.Boundary = undefined,
        storage: visual.Storage = undefined,
        scratch: visual.Scratch = .{},
        value: ?visual.Line = null,
        projection: ?wattle.display.Projection = null,
        scroll: f32 = 0,

        fn init(self: *QueryPresentation) !void {
            self.* = .{};
            self.storage = try visual.Storage.init(&self.bytes, &self.glyphs, &self.runs, &self.stops, &self.boundaries);
        }

        fn prepare(self: *QueryPresentation, painter: *wattle.Painter, bytes: []const u8) !visual.Line {
            const options: visual.Options = .{ .missing_carets = .interpolate };
            if (self.value) |prior| {
                if (std.mem.eql(u8, self.cache_source[0..self.cache_len], bytes)) {
                    const display_bytes = if (self.projection) |p| p.bytes else bytes;
                    if (try painter.matchesVisual(prior, display_bytes, options)) return prior;
                }
            }
            self.value = null;
            self.projection = null;
            const value = painter.prepareVisual(&self.storage, &self.scratch, bytes, options) catch |err| switch (err) {
                error.MissingGlyph => blk: {
                    const projected = try painter.projectMissing(bytes, &self.projected, &self.edges);
                    self.projection = projected;
                    break :blk try painter.prepareVisual(&self.storage, &self.scratch, projected.bytes, options);
                },
                else => return err,
            };
            if (!try value.complete()) return error.UnavailableCaret;
            @memcpy(self.cache_source[0..bytes.len], bytes);
            self.cache_len = bytes.len;
            self.value = value;
            return value;
        }

        fn offset(self: *const QueryPresentation, source: usize) !u32 {
            if (self.projection) |p| return p.displayOffset(@intCast(source));
            return @intCast(source);
        }
    };

    fn drawQuery(native: *Native, root: Canvas, frame: *const picker.Frame, placeholder: []const u8) !render.FractionalRect {
        const painter = native.text orelse return error.TextNotInitialized;
        const diagnostic = frame.table == .windows and frame.window_error != null and frame.window_status == .unavailable;
        // Preserve the explicit backend error while no composition is
        // active, even if the logical query is nonempty. Do not anchor
        // the candidate to a hidden query's measured prefix.
        if ((frame.query.len == 0 or diagnostic) and frame.preedit.len == 0) {
            if (native.query_presentation) |work| {
                work.value = null;
                work.scroll = 0;
            }
            try native.layout.query.draw(root, painter, .{ .committed = frame.query, .display = placeholder });
            return native.layout.query.caret(painter, "");
        }
        const work = native.query_presentation orelse blk: {
            const created = try native.allocator.create(QueryPresentation);
            errdefer native.allocator.destroy(created);
            try created.init();
            native.query_presentation = created;
            break :blk created;
        };
        var bytes: []const u8 = frame.query;
        var cursor: usize = frame.query.len;
        var selected: ?editor.Range = null;
        var underlined: ?editor.Range = null;
        var show = false;
        if (frame.preedit.len != 0) {
            const edit = try editor.Editor.init(frame.query, frame.query.len, null);
            const ime = frame.preedit_cursor;
            const range: ?editor.Range = if (ime[0] == -1 and ime[1] == -1) null else blk: {
                if (ime[0] < 0 or ime[1] < 0) return error.InvalidPreeditCursor;
                break :blk .{ .start = @intCast(@min(ime[0], ime[1])), .end = @intCast(@max(ime[0], ime[1])) };
            };
            const p = try composition.project(frame.query, edit, .{ .bytes = frame.preedit, .cursor = range }, &work.source);
            bytes = p.bytes;
            underlined = p.highlight;
            if (p.cursor) |selection| {
                cursor = if (ime[0] > ime[1]) selection.start else selection.end;
                if (selection.start != selection.end) selected = selection else show = true;
            } else cursor = p.highlight.end;
        }
        const value = work.prepare(painter, bytes) catch |err| switch (err) {
            // Explicit presentation refusal: never send these diagnostic
            // bytes to matching, IME surrounding text or committed query.
            error.UnsupportedFormatting, error.UnknownScript, error.ConflictingScripts, error.AmbiguousScript, error.UnattachedControl, error.SplitGraphemeLevel, error.NonContiguousItem, error.BracketLimit, error.SubstitutionBoundary, error.MissingGlyph, error.UnsupportedGeometry, error.UnavailableCaret => {
                try native.layout.query.draw(root, painter, .{ .committed = "", .display = "Search text cannot be displayed" });
                work.scroll = 0;
                return native.layout.query.caret(painter, "");
            },
            else => return err,
        };
        return native.layout.query.drawVisual(root, painter, .{
            .line = value,
            .anchor = .{ .byte = try work.offset(cursor) },
            .show_caret = show,
            .selection = if (selected) |range| .{ try work.offset(range.start), try work.offset(range.end) } else null,
            .composition = if (underlined) |range| .{ try work.offset(range.start), try work.offset(range.end) } else null,
        }, &work.scroll);
    }

    fn drawContents(native: *Native, root: Canvas, frame: *const picker.Frame) !render.FractionalRect {
        native.evict(frame);
        native.clip_mode = frame.table == .clipboard;
        native.clip_rows = @splat(null);
        native.drawn_confirm = null;
        native.drawn_selection = null;

        var clock_bytes: [32]u8 = undefined;
        try native.drawToolbar(root, localClock(&clock_bytes) catch "--:--");

        var failure_text: [768]u8 = undefined;
        const query: []const u8 = if (frame.table == .windows and frame.window_error != null and
            frame.window_status == .unavailable)
        blk: {
            const code = if (frame.window_diagnostic) |details| details.code.slice() else frame.window_error.?;
            const message = if (frame.window_diagnostic) |details| details.message.slice() else "";
            const text = std.fmt.bufPrint(&failure_text, "Windows unavailable: {s}{s}{s}  ·  Tab: applications", .{
                code, if (message.len > 0) ": " else "", message,
            }) catch return error.PickerTextFormatFailed;
            // The structured log retains quoted controls; the query placeholder is single-line.
            for (text) |*byte| {
                if (std.ascii.isControl(byte.*)) byte.* = ' ';
            }
            break :blk text;
        } else if (frame.query.len == 0) switch (frame.table) {
            .root => "Choose a mode",
            .apps => "Search applications   ·   Tab: windows",
            .windows => switch (frame.window_status) {
                .dormant, .ready => "Search windows   ·   Tab: applications",
                .empty => "No windows   ·   Tab: applications",
                .unavailable => "Windows unavailable   ·   Tab: applications",
            },
            .notifications => "Notification history",
            .clipboard => "Search clipboard",
        } else frame.query;
        const query_caret = try native.drawQuery(root, frame, query);
        const results = try root.child(native.layout.results.bounds);
        if (frame.clipboard) |browser| {
            native.drawn_confirm = browser.confirm;
            try native.drawClipboardStatus(root, frame, browser);
        }
        for (frame.rowSlice(), 0..) |row, index| {
            const cell = try results.child(native.layout.results.row(index) orelse return error.PickerRowOutOfBounds);
            if (row == .clipboard) {
                native.clip_rows[index] = row.clipboard.entry.key;
                if (index == frame.selected_row) native.drawn_selection = row.clipboard.entry.key;
            }
            try native.drawRow(cell, row, index == frame.selected_row);
        }
        try drawScrollbar(root, frame, native.layout);
        try native.drawMenu(root);
        return query_caret;
    }

    fn afterDraw(native: *Native, frame: *const picker.Frame) !void {
        native.clock_deadline = native.ticks() +| clockTimeout();
        if (try native.firstMissing(frame)) |app_index| {
            try native.load(app_index);
            // The frame callback and buffer release drive the next icon.
            native.native_surface.?.invalidate();
        }
        // Give application icons priority over tray setup. Both follow the
        // first useful frame; a slow D-Bus item never delays picker results.
        if (native.tray_enabled and native.tray_next_refresh == null) native.startTrayFetch();
    }

    // Row semantics (application lookup, title and workspace metadata,
    // history fields) remain here. Only spatial composition is shared.
    fn drawRow(native: *Native, cell: Canvas, row: picker.Row, selected: bool) !void {
        const painter = native.text orelse return error.TextNotInitialized;
        const color: render.Rgb = if (selected) .{ .red = 130, .green = 190, .blue = 255 } else .{ .red = 210, .green = 210, .blue = 215 };
        try cell.fill(if (selected) .{ .red = 48, .green = 55, .blue = 72 } else .{ .red = 24, .green = 24, .blue = 30 });
        switch (row) {
            .table => |table| try painter.draw(cell, picker.tableName(table), color, 12, 5),
            .app => |app_index| {
                const app = try native.application(app_index);
                try native.drawAppIcon(cell, app_index);
                try painter.draw(cell, app.name, color, 36, 5);
            },
            .window => |window_row| {
                if (window_row.app_index) |app_index| try native.drawAppIcon(cell, app_index);
                const title = try cell.child(.{ .x = 36, .y = 0, .width = 510, .height = cell.bounds.height });
                try painter.draw(title, try native.windowTitle(window_row), color, 0, 5);
                const secondary: render.Rgb = if (selected) .{ .red = 185, .green = 200, .blue = 220 } else .{ .red = 145, .green = 150, .blue = 160 };
                var meta_buffer: [128]u8 = undefined;
                const metadata = try cell.child(.{ .x = 562, .y = 0, .width = 126, .height = cell.bounds.height });
                try painter.draw(metadata, try formatWindowMetadata(window_row, &meta_buffer), secondary, 0, 5);
            },
            .clipboard => |item| try native.drawClip(cell, item, selected, color),
            .notification => |record| {
                const secondary: render.Rgb = if (selected) .{ .red = 180, .green = 190, .blue = 205 } else .{ .red = 135, .green = 140, .blue = 150 };
                const fields = [_][]const u8{ record.app_name, record.summary, record.body };
                const x = [_]i32{ 6, 162, 422 };
                const width = [_]u32{ 150, 250, 270 };
                for (fields, x, width, 0..) |text, left, field_width, field| {
                    const column = try cell.child(.{ .x = left, .y = 0, .width = field_width, .height = cell.bounds.height });
                    try painter.draw(column, displayText(text), if (field == 1) color else secondary, 0, 5);
                }
            },
        }
    }

    fn drawClipboardStatus(native: *Native, root: Canvas, frame: *const picker.Frame, browser: *const Clipboard) !void {
        const painter = native.text orelse return error.TextNotInitialized;
        const muted: render.Rgb = .{ .red = 162, .green = 177, .blue = 201 };
        if (frame.row_count == 0) {
            const message: []const u8 = switch (browser.status) {
                .disabled => "Set WAYSPOT_CLIPBOARD_DIR to your private history directory.",
                .loading, .busy => "Loading clipboard history…",
                .restoring => "Restoring selection…",
                .restored => "Restored",
                .refused => "Restore unconfirmed. Check the watcher and refresh history.",
                .changed => "This copy changed. Refresh to see the latest history.",
                .unavailable => "History unavailable. Check the watcher or refresh to retry.",
                .ready => if (frame.query.len > "/clipboard ".len) "No matching previews" else "No copies in history yet",
            };
            try painter.draw(root, message, muted, @floatFromInt(native.layout.results.bounds.x + 14), @floatFromInt(native.layout.results.bounds.y + 24));
        }
        if (frame.query.len <= "/clipboard ".len and frame.preedit.len == 0) {
            var buf: [72]u8 = undefined;
            const hint: []const u8 = if (browser.confirm != null) "Enter to delete   ·   Esc to cancel" else if (browser.status == .busy) "Saving…" else if (browser.status == .loading) "Loading…" else if (browser.status == .ready)
                try std.fmt.bufPrint(&buf, "{d}{s}   ·   Enter restore   ·   F2 pin   ·   Del remove", .{ frame.total_count, if (browser.truncated()) "+" else "" })
            else
                "";
            try painter.draw(root, hint, muted, @floatFromInt(native.layout.query.bounds.x + 278), @floatFromInt(native.layout.query.bounds.y + 8));
        }
    }

    fn drawClip(native: *Native, cell: Canvas, item: Clipboard.Row, selected: bool, color: render.Rgb) !void {
        const painter = native.text orelse return error.TextNotInitialized;
        const entry = item.entry;
        const secondary: render.Rgb = if (selected) .{ .red = 188, .green = 203, .blue = 224 } else .{ .red = 143, .green = 157, .blue = 178 };
        const gold: render.Rgb = .{ .red = 244, .green = 197, .blue = 120 };
        if (entry.key.pinned) try cell.fillRect(.{ .x = 0, .y = 2, .width = 3, .height = 24 }, gold);
        if (item.thumbnail != null and item.thumbnail.?.width != 0) {
            const thumb = item.thumbnail.?;
            const source = try render.PixelView.init(&thumb.pixels, .{
                .extent = .{ .width = thumb.width, .height = thumb.height },
                .stride_bytes = thumb.width * 4,
                .max_bytes = thumb.pixels.len,
                .format = .rgba8,
            });
            const w = @as(f32, @floatFromInt(thumb.width)) / 2;
            const h = @as(f32, @floatFromInt(thumb.height)) / 2;
            try cell.drawImage(source, .{ .destination = .{ .x = 21 - w / 2, .y = 14 - h / 2, .width = w, .height = h }, .filter = .linear });
        } else {
            try cell.fillRect(.{ .x = 10, .y = 3, .width = 22, .height = 22 }, .{ .red = 46, .green = 63, .blue = 80 });
            try painter.draw(cell, if (entry.image) "P" else "T", .{ .red = 142, .green = 202, .blue = 232 }, 16, 4);
        }
        const title = try cell.child(.{ .x = 42, .y = 0, .width = 288, .height = 28 });
        try painter.draw(title, displayText(entry.title()), color, 0, 5);
        var size_buf: [32]u8 = undefined;
        const size = if (entry.bytes >= 1024 * 1024)
            try std.fmt.bufPrint(&size_buf, "{d} MiB", .{@divTrunc(entry.bytes, 1024 * 1024)})
        else if (entry.bytes >= 1024)
            try std.fmt.bufPrint(&size_buf, "{d} KiB", .{@divTrunc(entry.bytes, 1024)})
        else
            try std.fmt.bufPrint(&size_buf, "{d} B", .{entry.bytes});
        var age_buf: [32]u8 = undefined;
        try painter.draw(try cell.child(.{ .x = 340, .y = 0, .width = 82, .height = 28 }), size, secondary, 0, 5);
        try painter.draw(try cell.child(.{ .x = 424, .y = 0, .width = 50, .height = 28 }), try Clipboard.age(entry, &age_buf), secondary, 0, 5);
        if (native.drawn_confirm == null and !item.confirm) try painter.draw(cell, "Restore", if (selected) .{ .red = 148, .green = 202, .blue = 247 } else secondary, 480, 5);
        try painter.draw(cell, if (entry.key.pinned) "Unpin" else "Pin", if (entry.key.pinned) gold else secondary, 560, 5);
        if (item.confirm) try cell.fillRect(.{ .x = 616, .y = 1, .width = 80, .height = 26 }, .{ .red = 130, .green = 48, .blue = 64 });
        try painter.draw(cell, if (item.confirm) "Confirm" else "Delete", if (selected) .{ .red = 255, .green = 194, .blue = 194 } else secondary, 623, 5);
    }

    /// Retires the tray worker, renderer and surface, including its input focus.
    pub fn destroy(native: *Native) void {
        if (native.tray_worker) |worker| {
            native.tray_stop.store(true, .release);
            worker.join();
            native.tray_worker = null;
            if (native.tray_worker_snapshot) |*snapshot| snapshot.deinit(std.heap.page_allocator);
            native.tray_worker_snapshot = null;
            native.tray_worker_ready.store(false, .release);
        }
        native.clearTray();
        native.dropCanvas();
        native.retireSurface();
    }

    fn retireSurface(native: *Native) void {
        const surface = native.native_surface orelse return;
        native.native_surface = null;
        surface.destroy() catch |err| {
            native.native_display.?.failed = true;
            std.log.warn("native picker retirement failed: {s}", .{@errorName(err)});
        };
        std.log.info("native picker retired", .{});
    }

    /// Fence exclusive-layer retirement on the original connection before
    /// dispatching a compositor-native focus command.
    pub fn destroyForFocus(native: *Native) !void {
        native.destroy();
        const display = native.native_display.?;
        try display.requestSync();
        const start = std.Io.Clock.awake.now(native.io);
        while (display.sync_pending) try native.readUntil(start);
        std.log.info("native picker dismissal sync", .{});
    }

    /// Releases the display after destroying the role and its CPU canvas.
    pub fn quit(native: *Native) void {
        std.debug.assert(native.initialized);
        std.debug.assert(native.renderer == null);
        // The tray worker is joined before its wake descriptor is retired.
        std.debug.assert(native.native_surface == null);
        native.ui_owner.releaseNative();
        native.native_display = null;
        if (native.tray_wake_fd >= 0) {
            const wake_fd = native.tray_wake_fd;
            native.tray_wake_fd = -1;
            const linux = std.os.linux;
            // Linux retires the descriptor even on EINTR.
            switch (linux.errno(linux.close(wake_fd))) {
                .SUCCESS, .INTR => {},
                else => |err| std.log.err("picker tray wake close failed: {s}", .{@tagName(err)}),
            }
        }
        native.initialized = false;
    }

    fn ticks(native: *const Native) u64 {
        return @intCast(std.Io.Clock.awake.now(native.io).toMilliseconds());
    }

    fn readUntil(native: *Native, start: std.Io.Timestamp) !void {
        try UiOwner.readBefore(native.native_display.?, native.io, start);
    }

    // A running worker owns the eventfd wake. Reconsider the refresh time as
    // soon as it finishes, including when no new snapshot was available.
    fn timerDeadline(native: *const Native) u64 {
        if (native.tray_worker == null and native.menu == null) {
            if (native.tray_next_refresh) |next| return @min(native.clock_deadline, next);
        }
        return native.clock_deadline;
    }

    /// Borrow the current worker fd for the standalone poll set.
    fn clipboardFd(native: *const Native) i32 {
        return if (native.model) |model| model.clipboardFd() else -1;
    }

    /// Milliseconds until the next useful turn, shared by both event loops.
    pub fn waitTimeout(native: *const Native) u64 {
        if (native.native_surface.?.drawBlocker() == null) return 0;
        const now = std.Io.Clock.awake.now(native.io);
        const restore = if (native.model) |model| model.restoreDeadline() else std.math.maxInt(u64);
        const timer = @min(native.timerDeadline(), restore) -| @as(u64, @intCast(now.toMilliseconds()));
        const deadline = native.native_display.?.input.repeatDeadline() orelse return timer;
        const delta = @max(0, now.durationTo(deadline).toNanoseconds());
        const repeat: u64 = @intCast(@divTrunc(delta + std.time.ns_per_ms - 1, std.time.ns_per_ms));
        return @min(timer, repeat);
    }

    /// Consume one bounded batch without waiting. A dirty surface retains
    /// redraw work when the batch is full or presentation is still fenced.
    pub fn nativeEvents(native: *Native, batch: *picker.Events) !void {
        std.debug.assert(batch.count == 0 and !batch.more);
        const display = native.native_display.?;
        const surface = native.native_surface.?;
        if (surface.closed or display.failed) {
            batch.items[0] = .quit;
            batch.count = 1;
            return;
        }
        native.refreshOpenMenu();
        if (display.input.count == 0) {
            const repeated = try display.input.advanceRepeat(std.Io.Clock.awake.now(native.io));
            std.debug.assert(!repeated or display.input.count == 1);
        }
        while (batch.count < batch.items.len) {
            const event = display.input.popFor(surface.surface.?.id) orelse break;
            batch.items[batch.count] = try native.translateShm(event);
            batch.count += 1;
        }
        batch.more = display.input.hasFor(surface.surface.?.id);
        if (try native.trayReady()) surface.invalidate();
        if (native.model) |model| {
            if (model.clipboardReady() and batch.count < batch.items.len) {
                batch.items[batch.count] = .redraw;
                batch.count += 1;
            }
        }
        const now = native.ticks();
        if (now >= native.clock_deadline) {
            native.clock_deadline = now +| clockTimeout();
            surface.invalidate();
        }
        if (native.tray_worker == null and native.menu == null) {
            if (native.tray_next_refresh) |next| {
                if (now >= next) native.startTrayFetch();
            }
        }
        if (batch.count < batch.items.len and surface.drawBlocker() == null) {
            batch.items[batch.count] = .redraw;
            batch.count += 1;
        }
    }

    fn readShm(native: *Native) !picker.Events {
        while (true) {
            var batch: picker.Events = .{};
            try native.nativeEvents(&batch);
            if (batch.count != 0 or batch.more) return batch;
            var fds = [_]std.posix.pollfd{
                .{ .fd = native.ui_owner.nativeFd(), .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = native.tray_wake_fd, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = native.stop_fd, .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = native.clipboardFd(), .events = std.posix.POLL.IN, .revents = 0 },
                .{ .fd = native.menuFd(), .events = std.posix.POLL.IN, .revents = 0 },
            };
            const ready = try std.posix.poll(&fds, @intCast(native.waitTimeout()));
            if (ready == 0) continue;
            if (fds[2].revents != 0) {
                try @import("../stop.zig").consume(native.io, native.stop_fd);
                batch.items[0] = .quit;
                batch.count = 1;
                return batch;
            }
            try native.ui_owner.readNative(fds[0].revents);
        }
    }

    // Join before draining the eventfd. The worker publishes its ready flag
    // just before writing, so reading first could leave a stale wake behind.
    fn trayReady(native: *Native) !bool {
        if (native.tray_worker == null or !native.tray_worker_ready.load(.acquire)) return false;
        const changed = native.receiveTray();
        var value: u64 = undefined;
        const bytes = std.mem.asBytes(&value);
        const len = std.posix.read(native.tray_wake_fd, bytes) catch |err| switch (err) {
            error.WouldBlock => return changed, // Worker logged a failed signal.
            else => return error.TrayWakeReadFailed,
        };
        if (len != bytes.len) return error.TrayWakeReadFailed;
        return changed;
    }

    fn coordinates(native: *const Native, point: Input.Point) struct { x: f32, y: f32 } {
        const extent = native.native_surface.?.extent.?;
        const w: f64 = @floatFromInt(extent.width);
        const h: f64 = @floatFromInt(extent.height);
        const scale = @min(w / pixels.window_width, h / pixels.window_height);
        return .{ .x = @floatCast((point.x - (w - pixels.window_width * scale) / 2) / scale), .y = @floatCast((point.y - (h - pixels.window_height * scale) / 2) / scale) };
    }

    fn translateShm(native: *Native, event: Input.Event) !picker.Event {
        return switch (event.value) {
            .keyboard_enter => .redraw,
            .keyboard_leave, .ime_cancel => blk: {
                native.pressed_row = null;
                native.pressed_control = null;
                break :blk .cancel_preedit;
            },
            .key => |key| blk: {
                if (!key.pressed) break :blk .ignored;
                if (key.repeated and key.symbol == xkb.XKB_KEY_Delete) break :blk .ignored;
                native.pressed_control = null;
                native.pressed_row = null;
                if (key.text_len != 0) break :blk try native.textAction(key.utf8());
                if (key.compose_consumed) break :blk .ignored;
                break :blk native.keyAction(key.symbol);
            },
            .ime => |edit| blk: {
                const commit = try picker.Text.init(edit.commit.slice());
                const preedit = try picker.Text.init(edit.preedit.slice());
                native.closeMenu();
                native.pressed_row = null;
                native.pressed_control = null;
                break :blk .{ .edit = .{ .commit = commit, .preedit = preedit, .delete_before = edit.delete_before, .delete_after = edit.delete_after, .cursor_begin = edit.cursor_begin, .cursor_end = edit.cursor_end } };
            },
            .pointer_enter, .motion => |point| blk: {
                const at = native.coordinates(point);
                break :blk native.motionAction(at.x, at.y);
            },
            .pointer_leave => blk: {
                native.pressed_row = null;
                native.pressed_control = null;
                break :blk .ignored;
            },
            .button => |button| blk: {
                const at = native.coordinates(button.at);
                const code: u8 = switch (button.code) {
                    272 => button_left,
                    273 => button_right,
                    274 => button_middle,
                    else => break :blk .ignored,
                };
                break :blk if (button.pressed) native.buttonDown(code, at.x, at.y) else native.buttonUp(code, at.x, at.y);
            },
            .scroll => |rows| native.scrollAction(rows),
        };
    }

    fn dropCanvas(native: *Native) void {
        native.destroyTrayTextures();
        native.clearIcons();
        native.clearText();
        if (native.renderer) |renderer| renderer.deinit();
        if (native.canvas) |canvas| native.allocator.free(canvas.pixels);
        native.renderer = null;
        native.canvas = null;
    }

    const PaintContext = struct { view: *Native, frame: *const picker.Frame };

    fn ensureCanvas(native: *Native, extent: shm.Extent) !void {
        try extent.validate();
        if (native.canvas) |canvas| {
            if (canvas.width_px == extent.width and canvas.height_px == extent.height) return;
        }
        native.dropCanvas();
        const stride = @as(usize, extent.width) * 4;
        const storage = try native.allocator.alloc(u8, stride * extent.height);
        native.canvas = render.Target.init(storage, .{ .width_px = extent.width, .height_px = extent.height, .stride_bytes = stride, .max_bytes = storage.len }) catch |err| {
            native.allocator.free(storage);
            return err;
        };
        errdefer native.dropCanvas();
        native.renderer = try createRenderer(native.allocator);
        const scale: f32 = @min(@as(f32, @floatFromInt(extent.width)) / pixels.window_width, @as(f32, @floatFromInt(extent.height)) / pixels.window_height);
        native.text = try wattle.Painter.init(native.allocator, native.renderer.?, .{ .font_size = font_size, .scale = scale });
        native.canvas_scale = scale;
        native.createTrayTextures();
    }

    fn paintShm(context: PaintContext, frame: shm.Frame) !void {
        const native = context.view;
        try native.ensureCanvas(frame.extent);
        const target = native.canvas.?;
        const viewport = try render.Viewport.fit(target, .{ .width = pixels.window_width, .height = pixels.window_height });
        const caret = blk: {
            const drawing = try native.renderer.?.begin(target, viewport);
            errdefer drawing.abort() catch |err| std.log.err("picker frame retirement failed: {t}", .{err});
            try drawing.clear(native.layout.background);
            const anchor = try native.drawContents(try drawing.canvas(), context.frame);
            try drawing.end();
            break :blk anchor;
        };
        const display = native.native_display.?;
        if (display.input.ime_manager != null) {
            try display.input.setImeContext(&display.conn, context.frame.query, imeCursorRect(frame.logical_extent, caret), context.frame.query_from_ime);
        }
        try copyCanvas(target, frame);
    }

    fn copyCanvas(canvas: render.Target, frame: shm.Frame) !void {
        try canvas.validate();
        try frame.extent.validate();
        if (canvas.width_px != frame.extent.width or canvas.height_px != frame.extent.height) return error.NativeCanvasExtent;
        const row_bytes = @as(usize, frame.extent.width) * 4;
        if (frame.stride < row_bytes) return error.NativeCanvasStride;
        const rows = @as(usize, frame.extent.height);
        const target_len = try std.math.mul(usize, frame.stride, rows);
        if (frame.pixels.len < target_len) return error.NativeCanvasStride;
        if (render.spansOverlap(canvas.pixels, frame.pixels)) return error.AliasedStorage;
        for (0..rows) |y| @memcpy(frame.pixels[y * frame.stride ..][0..row_bytes], canvas.pixels[y * canvas.stride_bytes ..][0..row_bytes]);
    }

    fn drawAppIcon(native: *Native, cell: Canvas, app_index: u16) !void {
        if (native.icon(app_index)) |item| switch (item.texture) {
            .missing, .rejected => {},
            .loaded => |texture| {
                const icon_region = try cell.child(.{ .x = 6, .y = 3, .width = pixels.icon_size, .height = pixels.icon_size });
                try icon_region.drawTexture(texture, .{ .destination = .{ .x = 0, .y = 0, .width = pixels.icon_size, .height = pixels.icon_size }, .filter = .linear });
            },
        };
    }

    fn windowTitle(native: *const Native, row: picker.WindowRow) ![]const u8 {
        const title = row.window.title.slice();
        const app_id = row.window.app_id.slice();
        if (title.len > 0 and !std.ascii.eqlIgnoreCase(title, app_id)) return title;
        if (row.app_index) |app_index| return (try native.application(app_index)).name;
        if (app_id.len > 0) return app_id;
        return row.window.stable_id.slice();
    }

    fn application(native: *const Native, app_index: u16) !*const apps.App {
        if (app_index >= native.applications.len) return error.ApplicationIndexInvalid;
        return &native.applications[app_index];
    }

    fn icon(native: *const Native, app_index: u16) ?Icon {
        for (native.icons[0..native.icon_count]) |item| {
            if (item.app_index == app_index) return item;
        }
        return null;
    }

    fn clearIcons(native: *Native) void {
        while (native.icon_count > 0) {
            native.icon_count -= 1;
            native.destroyIcon(native.icons[native.icon_count]);
        }
    }

    fn clearText(native: *Native) void {
        if (native.query_presentation) |work| native.allocator.destroy(work);
        native.query_presentation = null;

        if (native.text) |painter| painter.deinit();
        native.text = null;
    }

    fn receiveTray(native: *Native) bool {
        native.tray_worker.?.join();
        native.tray_worker = null;
        native.tray_worker_ready.store(false, .release);
        // A failed fetch is not evidence of an empty tray. Adopt only a
        // complete result after joining the sole worker.
        const snapshot = native.tray_worker_snapshot orelse return false;
        native.tray_worker_snapshot = null;
        native.clearTray();
        native.tray_snapshot = snapshot;
        if (native.renderer != null) native.createTrayTextures();
        return true;
    }

    fn createTrayTextures(native: *Native) void {
        for (native.tray_snapshot.entries[0..native.tray_snapshot.count], 0..) |*entry, index| {
            native.tray_textures[index] = native.makeTrayTexture(entry) catch |err| blk: {
                std.log.warn("tray icon preparation failed: {t}", .{err});
                break :blk null;
            };
        }
    }

    fn startTrayFetch(native: *Native) void {
        std.debug.assert(native.tray_worker == null);
        std.debug.assert(native.tray_worker_snapshot == null);
        if (native.tray_wake_fd < 0) {
            std.log.warn("tray completion descriptor unavailable", .{});
            native.tray_next_refresh = native.ticks() +| 30_000;
            return;
        }
        // Do not load/initialize libdbus in the fresh picker's critical path.
        // The very first application frame has been presented before this
        // worker setup. Subsequent refreshes reuse the initialized library.
        if (!native.tray_threads_initialized) {
            if (@import("dbus_c").dbus_threads_init_default() == 0) {
                std.log.warn("libdbus thread initialization failed; tray unavailable", .{});
                native.tray_next_refresh = native.ticks() +| 30_000;
                return;
            }
            native.tray_threads_initialized = true;
        }
        native.tray_stop.store(false, .release);
        std.debug.assert(!native.tray_worker_ready.load(.acquire));
        native.tray_next_refresh = native.ticks() +| 7000;
        native.tray_worker = std.Thread.spawn(.{}, trayFetch, .{native}) catch |err| {
            std.log.warn("tray fetch thread unavailable: {s}", .{@errorName(err)});
            return;
        };
    }

    fn destroyTrayTextures(native: *Native) void {
        for (&native.tray_textures) |*value| {
            if (value.*) |texture| native.destroyTexture(texture);
            value.* = null;
        }
    }

    fn clearTray(native: *Native) void {
        native.closeMenu();
        native.destroyTrayTextures();
        native.tray_snapshot.deinit(std.heap.page_allocator);
    }

    fn destroyTexture(native: *Native, texture: render.Texture) void {
        // zig-audit: acknowledge catch_unreachable
        // reason: Only this owner creates or retires its unique icon handles, before renderer retirement.
        native.renderer.?.destroyTexture(texture) catch unreachable;
    }

    fn destroyIcon(native: *Native, icon_value: Icon) void {
        switch (icon_value.texture) {
            .missing, .rejected => {},
            .loaded => |texture| native.destroyTexture(texture),
        }
    }

    fn iconContext(native: *Native) tray_icon.Context {
        return .{
            .allocator = native.allocator,
            .renderer = native.renderer.?,
            .io = native.io,
            .home = native.home,
            .side = @max(1, @as(u32, @intFromFloat(@round(pixels.icon_size * native.canvas_scale)))),
        };
    }

    fn preparePng(native: *Native, bytes: []const u8) !render.Texture {
        const ctx = native.iconContext();
        if (ctx.side > max_icon_side) return error.IconScaleTooLarge;
        return ctx.preparePng(bytes);
    }

    fn makeTrayTexture(native: *Native, entry: *const tray.Entry) !?render.Texture {
        const ctx = native.iconContext();
        if (ctx.side > max_icon_side) return error.IconScaleTooLarge;
        return ctx.makeTrayTexture(entry);
    }

    /// The clock and tray borrow one toolbar-local drawing region. Their
    /// data, resource lifetimes and input actions still belong to the picker.
    fn drawToolbar(native: *Native, root: Canvas, label: []const u8) !void {
        const bar = try root.child(native.layout.toolbar);
        try bar.fill(native.layout.toolbar_color);
        const painter = native.text orelse return error.TextNotInitialized;
        const accent: render.Rgb = .{ .red = 148, .green = 202, .blue = 247 };
        if (native.clip_mode) {
            try painter.draw(bar, "‹ Apps", accent, 10, 4);
            try painter.draw(bar, "Refresh", accent, 87, 4);
        } else if (native.model != null and native.model.?.clipboard_dir != null) {
            try painter.draw(bar, "Clipboard", accent, 10, 4);
        }
        const clock_region = try bar.child(pixels.clock_clip);
        try painter.draw(clock_region, label, .{ .red = 164, .green = 178, .blue = 198 }, 11, 3);
        for (native.tray_snapshot.entries[0..native.tray_snapshot.count], 0..) |*entry, index| {
            const cell = try bar.child(pixels.traySlot(index));
            if (native.tray_textures[index]) |image_texture| {
                const icon_region = try cell.child(.{ .x = 2, .y = 2, .width = cell.bounds.width - 4, .height = cell.bounds.height - 4 });
                try icon_region.drawTexture(image_texture, .{ .destination = .{ .x = 0, .y = 0, .width = @floatFromInt(icon_region.bounds.width), .height = @floatFromInt(icon_region.bounds.height) }, .filter = .linear });
            } else {
                // Missing icons remain clickable, identified by their actual
                // application title, not a fabricated placeholder service.
                try cell.fill(.{ .red = 48, .green = 55, .blue = 70 });
                const title = entry.titleText();
                if (title.len > 0 and title[0] >= 'A' and title[0] <= 'z')
                    try painter.draw(cell, title[0..1], .{ .red = 220, .green = 230, .blue = 245 }, 7, 3);
            }
        }
    }

    fn trayClick(native: *Native, index: usize, button: u8, x: f32, y: f32) void {
        native.tray_snapshot.activate(index, @intFromFloat(x), @intFromFloat(y), button) catch |err| {
            std.log.warn("tray activation failed: {s}", .{@errorName(err)});
        };
    }

    // The picker owns the exact SNI item and parsed protocol rows. A
    // replacement of either closes the menu and its navigation together.
    const OpenMenu = @import("../tray/viewport.zig").Viewport;

    /// Borrow the menu signal descriptor while the popup is open.
    pub fn menuFd(native: *const Native) i32 {
        return if (native.menu_watch) |watch| watch.fd else -1;
    }

    fn refreshOpenMenu(native: *Native) void {
        const watch = if (native.menu_watch) |*w| w else return;
        switch (watch.advance()) {
            .none => {},
            .lost => native.closeMenu(),
            .refresh => {
                const menu = if (native.menu) |*m| m else return;
                const item = &native.tray_snapshot.entries[menu.item];
                const next = tray_menu.refresh(watch.destination(), item.menuPath(), menu.data.parent) catch |err| blk: {
                    std.log.warn("menu refresh failed: {t}", .{err});
                    break :blk null;
                };
                if (next) |data| {
                    if (!menu.data.same(&data)) {
                        native.menu = OpenMenu.init(menu.item, data, native.layout.toolbar);
                        native.menu_repaint_pending = true;
                        if (native.native_surface) |surface| surface.invalidate();
                    }
                } else native.closeMenu();
            },
        }
    }

    /// Prefer a real DBusMenu on right click or menu-only items; otherwise
    /// call the SNI item's own ContextMenu/Activate method.
    fn openTray(native: *Native, index: usize, button: u8, x: f32, y: f32) picker.Event {
        const item = &native.tray_snapshot.entries[index];
        if ((button == button_right or item.item_is_menu) and item.menu_len > 0) {
            if (tray_menu.Watch.init(item.serviceName(), item.menuPath())) |value| {
                var watch = value;
                if (tray_menu.fetch(watch.destination(), item.menuPath(), 0) catch |err| blk: {
                    std.log.warn("tray menu fetch failed: {t}", .{err});
                    break :blk null;
                }) |menu| {
                    native.menu_watch = watch;
                    native.menu = OpenMenu.init(index, menu, native.layout.toolbar);
                    return .redraw;
                }
                watch.deinit();
            } else |err| std.log.warn("tray menu subscription failed: {t}", .{err});
        }
        native.trayClick(index, button, x, y);
        return .ignored;
    }

    fn clickMenu(native: *Native, index: usize) picker.Event {
        const menu = if (native.menu) |*value| value else return .ignored;
        // The widget chooses a row; only the protocol owner authorizes an
        // enabled action and knows its stable external menu ID.
        if (native.menu_repaint_pending or index >= menu.data.count or !menu.data.rows[index].enabled) return .ignored;
        const row = &menu.data.rows[index];
        const item = &native.tray_snapshot.entries[menu.item];
        const watch = if (native.menu_watch) |*w| w else return .ignored;
        const current = tray_menu.refresh(watch.destination(), item.menuPath(), menu.data.parent) catch |err| blk: {
            std.log.warn("tray menu revalidation failed: {t}", .{err});
            break :blk null;
        } orelse {
            native.closeMenu();
            return .redraw;
        };
        if (!menu.data.same(&current)) {
            native.menu = OpenMenu.init(menu.item, current, native.layout.toolbar);
            native.menu_repaint_pending = true;
            return .redraw;
        }
        if (row.submenu) {
            // Navigation failure cannot authorize the parent's Event action.
            // Keep the current parent available for retry or dismissal.
            const submenu = tray_menu.fetch(watch.destination(), item.menuPath(), row.id) catch |err| {
                std.log.warn("tray submenu fetch failed: {s}", .{@errorName(err)});
                return .ignored;
            } orelse return .ignored;
            native.menu = OpenMenu.init(menu.item, submenu, native.layout.toolbar);
            return .redraw;
        }
        tray_menu.click(watch.destination(), item.menuPath(), row.id) catch |err| {
            std.log.warn("tray menu action failed: {s}", .{@errorName(err)});
        };
        native.closeMenu();
        return .redraw;
    }

    fn drawMenu(native: *Native, root: Canvas) !void {
        const menu = if (native.menu) |*value| value else return;
        const panel = try root.child(menu.widget.layout.bounds);
        const painter = native.text orelse return error.TextNotInitialized;
        for (menu.data.rows[menu.offset..][0..menu.widget.layout.count()], 0..) |*row, index| {
            try menu.widget.drawRow(panel, painter, index, .{ .label = if (row.separator) "────────" else row.text(), .enabled = row.enabled, .submenu = row.submenu });
        }
    }

    fn firstMissing(native: *const Native, frame: *const picker.Frame) !?u16 {
        for (frame.rowSlice()) |row| {
            const app_index = rowApp(row) orelse continue;
            const name = (try native.application(app_index)).icon orelse continue;
            if (name.len > 0 and native.icon(app_index) == null) return app_index;
        }
        return null;
    }

    fn evict(native: *Native, frame: *const picker.Frame) void {
        var index: usize = 0;
        while (index < native.icon_count) {
            var visible = false;
            for (frame.rowSlice()) |row| {
                const app_index = rowApp(row) orelse continue;
                if (app_index == native.icons[index].app_index) visible = true;
            }
            if (visible) {
                index += 1;
            } else {
                native.destroyIcon(native.icons[index]);
                native.icon_count -= 1;
                native.icons[index] = native.icons[native.icon_count];
            }
        }
    }

    fn load(native: *Native, app_index: u16) !void {
        std.debug.assert(native.icon_count < native.icons.len);
        const name = (try native.application(app_index)).icon orelse return;
        var paths: icon_path.Paths = .{ .home = native.home, .icon = name };
        var rejected: ?Icon.Rejection = null;
        while (paths.next() catch {
            native.remember(app_index, .{ .rejected = .invalid_path });
            return;
        }) |path| {
            const bytes = image.readRegular(
                native.io,
                native.allocator,
                path,
                image.encoded_capacity,
            ) catch |failure| switch (failure) {
                error.FileNotFound, error.NotDir => continue,
                error.IconNotRegularFile, error.InvalidIconPath => {
                    rejected = .invalid_path;
                    continue;
                },
                error.IconFileChanged => {
                    rejected = .malformed_png;
                    continue;
                },
                error.StreamTooLong => {
                    rejected = .encoded_too_large;
                    continue;
                },
                else => return failure,
            };
            defer native.allocator.free(bytes);
            if (image.inspect(bytes)) |rejection| {
                rejected = switch (rejection) {
                    .encoded_too_large => .encoded_too_large,
                    .malformed => .malformed_png,
                    .dimensions_too_large => .dimensions_too_large,
                };
                continue;
            }
            const created = native.preparePng(bytes) catch |err| switch (err) {
                error.InvalidImage, error.UnsupportedFormat => {
                    rejected = .malformed_png;
                    continue;
                },
                error.LimitExceeded => {
                    rejected = .decoder_budget;
                    continue;
                },
                else => return err,
            };
            native.remember(app_index, .{ .loaded = created });
            return;
        }
        native.remember(app_index, if (rejected) |reason| .{ .rejected = reason } else .missing);
    }

    fn remember(native: *Native, app_index: u16, texture: Icon.Texture) void {
        std.debug.assert(native.icon_count < native.icons.len);
        native.icons[native.icon_count] = .{ .app_index = app_index, .texture = texture };
        native.icon_count += 1;
    }
};

// The eventfd is the sole cross-thread UI completion boundary. The worker
// never touches renderer or Wayland state.
fn trayFetch(native: *Native) void {
    native.tray_worker_snapshot = tray.Snapshot.read(std.heap.page_allocator, &native.tray_stop) catch |err| blk: {
        std.log.warn("tray snapshot fetch failed: {s}", .{@errorName(err)});
        break :blk null;
    };
    native.tray_worker_ready.store(true, .release);
    signalTrayCompletion(native.tray_wake_fd);
}

fn signalTrayCompletion(wake_fd: std.posix.fd_t) void {
    const linux = std.os.linux;
    const value: u64 = 1;
    const bytes = std.mem.asBytes(&value);
    for (0..4) |_| {
        const result = linux.write(wake_fd, bytes.ptr, bytes.len);
        switch (linux.errno(result)) {
            .SUCCESS => {
                if (result != bytes.len) std.log.warn("short tray completion wake", .{});
                return;
            },
            .AGAIN => return, // An unread eventfd counter already provides readiness.
            .INTR => continue,
            else => |err| {
                std.log.warn("tray completion wake failed: {s}", .{@tagName(err)});
                return;
            },
        }
    }
    std.log.warn("tray completion wake interrupted repeatedly", .{});
}

fn clockTimeout() u64 {
    const epoch = time.time(null);
    if (epoch < 0) return 60_000;
    return @intCast(clock.nextMinuteMilliseconds(@intCast(epoch)));
}

fn localClock(bytes: *[32]u8) ![]const u8 {
    const epoch = time.time(null);
    if (epoch < 0) return error.ClockTimeUnavailable;
    var local: time.struct_tm = undefined;
    if (time.localtime_r(&epoch, &local) == null) return error.ClockLocalTimeUnavailable;
    return clock.format(.{
        .weekday = std.math.cast(u8, local.tm_wday) orelse return error.ClockDateInvalid,
        .month = std.math.cast(u8, local.tm_mon) orelse return error.ClockDateInvalid,
        .day = std.math.cast(u8, local.tm_mday) orelse return error.ClockDateInvalid,
        .hour = std.math.cast(u8, local.tm_hour) orelse return error.ClockDateInvalid,
        .minute = std.math.cast(u8, local.tm_min) orelse return error.ClockDateInvalid,
    }, bytes);
}

test "picker clock reads local time without any Wayland connection" {
    var bytes: [32]u8 = undefined;
    const label = try localClock(&bytes);
    try std.testing.expect(label.len > 8 and label.len <= bytes.len);
    try std.testing.expect(std.mem.indexOfScalar(u8, label, ':') != null);
    try std.testing.expectEqual(@as(i32, 1_000), clock.nextMinuteMilliseconds(119));
}

/// Map UI geometry into the configured surface's logical coordinate space.
/// Buffer density is deliberately absent from this protocol conversion.
fn imeCursorRect(extent: shm.Extent, caret: render.FractionalRect) [4]i32 {
    const width: f64 = @floatFromInt(extent.width);
    const height: f64 = @floatFromInt(extent.height);
    const scale = @min(width / pixels.window_width, height / pixels.window_height);
    return .{
        @intFromFloat((width - pixels.window_width * scale) / 2 + @as(f64, caret.x) * scale),
        @intFromFloat((height - pixels.window_height * scale) / 2 + @as(f64, caret.y) * scale),
        @intFromFloat(@max(1, @as(f64, caret.width) * scale)),
        @intFromFloat(@max(1, @as(f64, caret.height) * scale)),
    };
}

fn drawScrollbar(root: Canvas, frame: *const picker.Frame, layout: pixels.Layout) !void {
    const thumb = layout.scrollbar(frame.first, frame.row_count, frame.total_count) orelse return;
    const track = try root.child(layout.scrollbar_track);
    try track.fill(layout.track_color);
    try track.fillFractionalRect(thumb, layout.thumb_color);
}

fn formatWindowMetadata(row: picker.WindowRow, output: []u8) ![]const u8 {
    var writer: std.Io.Writer = .fixed(output);
    if (row.window.workspace_id) |workspace_id| {
        try writer.print("WS {s}", .{workspace_id.slice()});
    } else {
        try writer.writeAll("WS ?");
    }
    if (row.workspace_position) |position| {
        if (position.total > 1) {
            try writer.print(" · {d}/{d}", .{ position.ordinal, position.total });
        }
    }
    const direction = viewportDirection(row.window);
    if (direction.len > 0) try writer.print(" {s}", .{direction});
    return writer.buffered();
}

fn viewportDirection(window: *const navigator.Window) []const u8 {
    return switch (window.viewport) {
        .visible, .unknown => "",
        .partial => if (window.edges.left)
            "<|"
        else if (window.edges.right)
            "|>"
        else if (window.edges.top)
            "^|"
        else if (window.edges.bottom)
            "|v"
        else
            "",
        .offscreen => if (window.edges.left)
            "<"
        else if (window.edges.right)
            ">"
        else if (window.edges.top)
            "^"
        else if (window.edges.bottom)
            "v"
        else
            "",
    };
}

fn rowApp(row: picker.Row) ?u16 {
    return switch (row) {
        .app => |index| index,
        .window => |window| window.app_index,
        .table, .notification, .clipboard => null,
    };
}

fn displayText(text: []const u8) []const u8 {
    const line_end = std.mem.indexOfAny(u8, text, "\r\n") orelse text.len;
    var end = @min(line_end, 256);
    while (end < text.len and end > 0 and text[end] & 0b1100_0000 == 0b1000_0000) end -= 1;
    return text[0..end];
}

test "window metadata combines workspace spatial identity and viewport direction" {
    var window = navigator.Window{
        .stable_id = try navigator.StableId.exact("kitty-a"),
        .app_id = try navigator.AppId.display("kitty"),
        .title = try navigator.Title.display("~"),
        .workspace_id = try navigator.WorkspaceId.exact("2"),
        .monitor_id = null,
        .geometry = .{ .x = -100, .y = 0, .width = 100, .height = 100 },
        .viewport = .offscreen,
        .edges = .{ .left = true },
        .presentation = .occluded,
        .focus_rank = 1,
        .active = false,
        .floating = false,
        .fullscreen = false,
    };
    var output: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "WS 2 · 2/5 <",
        try formatWindowMetadata(.{
            .window = &window,
            .app_index = null,
            .workspace_position = .{ .ordinal = 2, .total = 5 },
        }, &output),
    );
    window.viewport = .partial;
    window.edges = .{ .right = true };
    try std.testing.expectEqualStrings(
        "WS 2 · 2/5 |>",
        try formatWindowMetadata(.{
            .window = &window,
            .app_index = null,
            .workspace_position = .{ .ordinal = 2, .total = 5 },
        }, &output),
    );
}

test "single window metadata stays quiet" {
    var window = navigator.Window{
        .stable_id = try navigator.StableId.exact("only"),
        .app_id = try navigator.AppId.display("kitty"),
        .title = try navigator.Title.display("~"),
        .workspace_id = try navigator.WorkspaceId.exact("9"),
        .monitor_id = null,
        .geometry = .{ .x = 0, .y = 0, .width = 100, .height = 100 },
        .viewport = .visible,
        .edges = .{},
        .presentation = .presented,
        .focus_rank = 0,
        .active = true,
        .floating = false,
        .fullscreen = false,
    };
    var output: [64]u8 = undefined;
    try std.testing.expectEqualStrings(
        "WS 9",
        try formatWindowMetadata(.{
            .window = &window,
            .app_index = null,
            .workspace_position = .{ .ordinal = 1, .total = 1 },
        }, &output),
    );
}

test "native key events expose the window finder mode toggle" {
    var native: Native = undefined;
    native.menu = null;
    native.menu_watch = null;
    native.native_surface = null;
    const event: Input.Event = .{ .surface = .display, .value = .{ .key = .{ .code = 15, .symbol = xkb.XKB_KEY_Tab, .pressed = true, .repeatable = false, .modifiers = .{} } } };
    try std.testing.expectEqual(picker.Event.tab, try native.translateShm(event));
}

test "native app and icon lookup preserve the exact checked row index" {
    const applications = [_]apps.App{
        testApp("Zero"),
        testApp("One"),
    };
    var native: Native = undefined;
    native.applications = &applications;
    native.icon_count = 0;
    try std.testing.expect((try native.application(1)) == &applications[1]);
    try std.testing.expectError(error.ApplicationIndexInvalid, native.application(2));

    var with_icon = applications;
    with_icon[1].icon = "one";
    native.applications = &with_icon;
    var frame = picker.Frame{ .query = "" };
    frame.rows[0] = .{ .app = 1 };
    frame.row_count = 1;
    try std.testing.expectEqual(@as(?u16, 1), try native.firstMissing(&frame));
    frame.rows[0] = .{ .app = 2 };
    try std.testing.expectError(error.ApplicationIndexInvalid, native.firstMissing(&frame));
}

test "notification display is one bounded complete UTF-8 line" {
    try std.testing.expectEqualStrings("line", displayText("line\nprivate"));
    const long: [300]u8 = @splat('x');
    try std.testing.expectEqual(@as(usize, 256), displayText(&long).len);
    const x: [255]u8 = @splat('x');
    const prefix = x ++ "λtail";
    try std.testing.expectEqual(@as(usize, 255), displayText(prefix).len);
}

fn testApp(name: []const u8) apps.App {
    return .{
        .storage = &.{},
        .id = "test.desktop",
        .name = name,
        .generic_name = null,
        .keywords = null,
        .icon = null,
        .exec = "test",
        .try_exec = null,
        .only_show_in = null,
        .not_show_in = null,
        .path = null,
        .terminal = false,
        .issues = .empty,
    };
}

fn testTarget(frame: shm.Frame) !render.Target {
    return render.Target.init(frame.pixels, .{ .width_px = frame.extent.width, .height_px = frame.extent.height, .stride_bytes = frame.stride, .max_bytes = frame.pixels.len });
}

fn testFrame(renderer: *render.Renderer, target: render.Target) !render.Frame {
    // Independent absolute viewport fit, including nonmatching aspect.
    const width = @min(target.width_px, target.height_px * pixels.window_width / pixels.window_height);
    const height = @min(target.height_px, target.width_px * pixels.window_height / pixels.window_width);
    return renderer.begin(target, .{
        .logical = .{ .width = pixels.window_width, .height = pixels.window_height },
        .physical = .{ .x = @intCast((target.width_px - width) / 2), .y = @intCast((target.height_px - height) / 2), .width = width, .height = height },
    });
}

test "tray menu overlays only its bounded picker rectangle and remains navigable" {
    const storage = try std.testing.allocator.alloc(u8, pixels.window_width * pixels.window_height * 4);
    defer std.testing.allocator.free(storage);
    const target = try render.Target.init(storage, .{ .width_px = pixels.window_width, .height_px = pixels.window_height, .stride_bytes = pixels.window_width * 4, .max_bytes = storage.len });
    const renderer = try Native.createRenderer(std.testing.allocator);
    defer renderer.deinit();
    var ui_owner: UiOwner = .{};
    var native = Native{ .ui_owner = &ui_owner, .applications = &.{}, .allocator = std.testing.allocator, .io = undefined, .home = "/home/test", .renderer = renderer };
    native.text = try wattle.Painter.init(std.testing.allocator, renderer, .{ .font_size = 16 });
    defer native.clearText();
    var menu: tray_menu.Menu = .{};
    menu.rows[0] = .{ .id = 7, .length = 13 };
    @memcpy(menu.rows[0].label[0..13], "Open settings");
    menu.rows[1] = .{ .id = 8, .length = 8, .enabled = false };
    @memcpy(menu.rows[1].label[0..8], "Disabled");
    menu.count = 2;
    native.menu = Native.OpenMenu.init(0, menu, pixels.toolbar);
    try std.testing.expectEqual(@as(?usize, 0), native.menu.?.widget.at(420, 45));
    try std.testing.expectEqual(@as(?usize, 1), native.menu.?.widget.at(420, 74));
    try std.testing.expectEqual(@as(?usize, null), native.menu.?.widget.at(300, 45));
    try std.testing.expectEqual(@as(?usize, null), native.menu.?.widget.at(420, 120));
    try std.testing.expectEqual(picker.Event.redraw, native.motionAction(420, 45));
    try std.testing.expectEqual(@as(?usize, 0), native.menu.?.widget.hovered);
    try std.testing.expectEqual(picker.Event.ignored, native.motionAction(420, 45));
    try std.testing.expectEqual(picker.Event.redraw, native.keyAction(xkb.XKB_KEY_Down));
    try std.testing.expectEqual(@as(?usize, 1), native.menu.?.widget.hovered);
    // Disabled selections never reach external I/O, by either route.
    try std.testing.expectEqual(picker.Event.ignored, native.keyAction(xkb.XKB_KEY_Return));
    try std.testing.expectEqual(picker.Event.ignored, native.buttonDown(button_left, 420, 74));
    try std.testing.expect(native.menu != null);
    const drawing = try testFrame(renderer, target);
    errdefer drawing.abort() catch |err| std.log.err("test frame abort: {t}", .{err});
    try drawing.clear(.{ .red = 18, .green = 18, .blue = 24 });
    try native.drawMenu(try drawing.canvas());
    try drawing.end();
    const offset = (50 * pixels.window_width + 420) * 4;
    try std.testing.expect(std.mem.readInt(u32, storage[offset..][0..4], @import("builtin").cpu.arch.endian()) != 0x00121218);
}

test "Tab, Backspace, and Escape dismiss tray menus without stealing picker controls" {
    var ui_owner: UiOwner = .{};
    var native = Native{ .ui_owner = &ui_owner, .applications = &.{}, .allocator = std.testing.allocator, .io = undefined, .home = "" };
    native.menu = Native.OpenMenu.init(0, .{}, pixels.toolbar);
    try std.testing.expectEqual(picker.Event.tab, native.keyAction(xkb.XKB_KEY_Tab));
    try std.testing.expect(native.menu == null);
    native.menu = Native.OpenMenu.init(0, .{}, pixels.toolbar);
    try std.testing.expectEqual(picker.Event.redraw, native.keyAction(xkb.XKB_KEY_BackSpace));
    try std.testing.expect(native.menu == null);
    try std.testing.expectEqual(picker.Event.backspace, native.keyAction(xkb.XKB_KEY_BackSpace));
    native.menu = Native.OpenMenu.init(0, .{}, pixels.toolbar);
    try std.testing.expectEqual(picker.Event.redraw, native.keyAction(xkb.XKB_KEY_Escape));
    try std.testing.expect(native.menu == null);
    try std.testing.expectEqual(picker.Event.escape, native.keyAction(xkb.XKB_KEY_Escape));
}

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

test "private-bus picker pointer events open the real tray menu and send its action" {
    // This explicit integration probe runs only under an isolated D-Bus
    // session hosting one known mock item. Regular CI never touches the user's
    // production StatusNotifierWatcher or graphical seat.
    const enabled = getenv("WAYSPOT_TRAY_PRIVATE_TEST") orelse return;
    if (!std.mem.eql(u8, std.mem.span(enabled), "1")) return;
    var ui_owner: UiOwner = .{};
    var native = Native{
        .ui_owner = &ui_owner,
        .applications = &.{},
        .allocator = std.testing.allocator,
        .io = undefined,
        .home = "/home/test",
    };
    native.tray_snapshot = try tray.Snapshot.read(std.testing.allocator, null);
    defer native.tray_snapshot.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 1), native.tray_snapshot.count);

    try std.testing.expectEqual(picker.Event.redraw, native.buttonDown(button_right, 495, 23));
    try std.testing.expect(native.menu != null);
    try std.testing.expectEqualStrings("Open Mock Settings", native.menu.?.data.rows[0].text());
    // The actual action adapter is exercised against the private mock menu.
    try std.testing.expectEqual(picker.Event.redraw, native.buttonDown(button_left, 420, 50));
    try std.testing.expect(native.menu == null);
}

test "row selection waits for its matching left-button release" {
    var ui_owner: UiOwner = .{};
    var native = Native{ .ui_owner = &ui_owner, .applications = &.{}, .allocator = std.testing.allocator, .io = undefined, .home = "" };
    try std.testing.expectEqual(picker.Event{ .hover = 0 }, native.buttonDown(button_left, 20, 100));
    try std.testing.expectEqual(picker.Event{ .click = 0 }, native.buttonUp(button_left, 20, 100));
    try std.testing.expectEqual(picker.Event.ignored, native.buttonUp(button_left, 20, 100));
    try std.testing.expectEqual(picker.Event{ .hover = 0 }, native.buttonDown(button_left, 20, 100));
    try std.testing.expectEqual(picker.Event.ignored, native.buttonUp(button_left, 20, 140));
    // A slot owns its trailing two-pixel gap, but never the next slot.
    try std.testing.expectEqual(picker.Event{ .hover = 0 }, native.buttonDown(button_left, 20, 119.75));
    try std.testing.expectEqual(picker.Event{ .click = 0 }, native.buttonUp(button_left, 20, 118));
    try std.testing.expectEqual(picker.Event{ .hover = 0 }, native.buttonDown(button_left, 20, 119.75));
    try std.testing.expectEqual(picker.Event.ignored, native.buttonUp(button_left, 20, 120));
    try std.testing.expectEqual(picker.Event{ .hover = 0 }, native.buttonDown(button_left, 20, 100));
    try std.testing.expectEqual(picker.Event{ .scroll = 1 }, native.scrollAction(1));
    try std.testing.expectEqual(picker.Event.ignored, native.buttonUp(button_left, 20, 100));
    try std.testing.expectEqual(picker.Event.ignored, native.motionAction(20, std.math.nan(f32)));
    try std.testing.expectEqual(picker.Event.ignored, native.buttonDown(button_left, 704, 100));
}

test "borrowed toolbar preserves exact direct pixels for zero and full tray at mixed densities" {
    const Reference = struct {
        fn paint(frame: shm.Frame, count: usize, direct: bool) !void {
            const allocator = std.testing.allocator;
            const target = try testTarget(frame);
            const renderer = try Native.createRenderer(std.testing.allocator);
            defer renderer.deinit();
            const scale: f32 = @min(@as(f32, @floatFromInt(frame.extent.width)) / pixels.window_width, @as(f32, @floatFromInt(frame.extent.height)) / pixels.window_height);
            var owner: UiOwner = .{};
            var native = Native{ .ui_owner = &owner, .applications = &.{}, .allocator = allocator, .io = undefined, .home = "", .renderer = renderer, .canvas_scale = scale };
            native.text = try wattle.Painter.init(allocator, renderer, .{ .font_size = Native.font_size, .scale = scale });
            defer native.clearText();
            const icon_pixels = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 128, 31, 66, 224, 255, 208, 218, 224, 255, 35, 210, 115, 255, 0, 0, 0, 0 };
            const image_texture = try renderer.createTexture(try render.PixelView.init(&icon_pixels, .{ .extent = .{ .width = 3, .height = 2 }, .stride_bytes = 12, .max_bytes = 24, .format = .rgba8 }));
            native.tray_snapshot.count = count;
            for (0..count) |index| {
                native.tray_snapshot.entries[index] = .{};
                native.tray_snapshot.entries[index].title[0] = if (index % 3 == 0) 'W' else 'A';
                native.tray_snapshot.entries[index].title_len = if (index % 3 == 2) 0 else 1;
                if (index % 3 == 0) native.tray_textures[index] = image_texture;
            }
            const label = "Thu 26 Nov 19:09";
            const drawing = try testFrame(renderer, target);
            errdefer drawing.abort() catch |err| std.log.err("test frame abort: {t}", .{err});
            try drawing.clear(.{ .red = 18, .green = 18, .blue = 24 });
            const root = try drawing.canvas();
            if (direct) {
                try root.fillRect(.{ .x = 8, .y = 8, .width = 704, .height = 30 }, .{ .red = 29, .green = 33, .blue = 43 });
                const clip = try root.child(.{ .x = 515, .y = 9, .width = 189, .height = 28 });
                try native.text.?.draw(clip, label, .{ .red = 164, .green = 178, .blue = 198 }, 11, 3);
                for (0..count) |index| {
                    const x: i32 = 509 - 26 * @as(i32, @intCast(index + 1));
                    if (native.tray_textures[index]) |value| {
                        try root.drawTexture(value, .{ .destination = .{ .x = @floatFromInt(x + 2), .y = 12, .width = 22, .height = 22 }, .filter = .linear });
                    } else {
                        const cell = try root.child(.{ .x = x, .y = 10, .width = 26, .height = 26 });
                        try cell.fill(.{ .red = 48, .green = 55, .blue = 70 });
                        const title = native.tray_snapshot.entries[index].titleText();
                        if (title.len != 0) try native.text.?.draw(cell, title[0..1], .{ .red = 220, .green = 230, .blue = 245 }, 7, 3);
                    }
                }
            } else try native.drawToolbar(root, label);
            try drawing.end();
        }
    };
    const logical: shm.Extent = .{ .width = pixels.window_width, .height = pixels.window_height };
    for ([_]u32{ 120, 150, 180, 192, 210, 240 }) |scale| {
        const scaled = try logical.scaled(scale);
        const extent: shm.Extent = .{ .width = scaled.width, .height = scaled.height + @as(u32, if (scale == 192) 7 else 0) };
        const stride = extent.width * 4;
        const expected = try std.testing.allocator.alloc(u8, stride * extent.height);
        defer std.testing.allocator.free(expected);
        const actual = try std.testing.allocator.alloc(u8, expected.len);
        defer std.testing.allocator.free(actual);
        for ([_]usize{ 0, pixels.tray_capacity }) |count| {
            @memset(expected, 0x5a);
            @memset(actual, 0x5a);
            var frame: shm.Frame = .{ .logical_extent = logical, .scale_120 = scale, .extent = extent, .stride = stride, .pixels = expected };
            try Reference.paint(frame, count, true);
            frame.pixels = actual;
            try Reference.paint(frame, count, false);
            try std.testing.expectEqualSlices(u8, expected, actual);
        }
    }
}

test "canvas menu matches direct drawing for root, disabled and nested rows at mixed densities" {
    const Reference = struct {
        fn paint(frame: shm.Frame, data: tray_menu.Menu, hovered: ?usize, direct: bool) !void {
            const target = try testTarget(frame);
            const renderer = try Native.createRenderer(std.testing.allocator);
            defer renderer.deinit();
            const scale: f32 = @min(@as(f32, @floatFromInt(frame.extent.width)) / pixels.window_width, @as(f32, @floatFromInt(frame.extent.height)) / pixels.window_height);
            var owner: UiOwner = .{};
            var native = Native{ .ui_owner = &owner, .applications = &.{}, .allocator = std.testing.allocator, .io = undefined, .home = "", .renderer = renderer, .canvas_scale = scale };
            native.text = try wattle.Painter.init(std.testing.allocator, renderer, .{ .font_size = Native.font_size, .scale = scale });
            defer native.clearText();
            const drawing = try testFrame(renderer, target);
            errdefer drawing.abort() catch |err| std.log.err("test frame abort: {t}", .{err});
            try drawing.clear(.{ .red = 18, .green = 18, .blue = 24 });
            const root = try drawing.canvas();
            if (direct) {
                for (data.rows[0..data.count], 0..) |*row, index| {
                    const top: i32 = 42 + 27 * @as(i32, @intCast(index));
                    const bounds: render.Rect = .{ .x = 398, .y = top, .width = 306, .height = 27 };
                    try root.fillRect(bounds, if (hovered == index and row.enabled) .{ .red = 56, .green = 66, .blue = 83 } else .{ .red = 30, .green = 34, .blue = 44 });
                    const clip = try root.child(.{ .x = 406, .y = top, .width = 278, .height = 27 });
                    try native.text.?.draw(clip, row.text(), if (row.enabled) .{ .red = 226, .green = 231, .blue = 241 } else .{ .red = 122, .green = 129, .blue = 145 }, 2, 4);
                    if (row.submenu) try native.text.?.draw(try root.child(bounds), ">", .{ .red = 185, .green = 195, .blue = 215 }, 286, 4);
                }
            } else {
                native.menu = Native.OpenMenu.init(0, data, pixels.toolbar);
                native.menu.?.widget.hovered = hovered;
                try native.drawMenu(root);
            }
            try drawing.end();
        }
    };
    var data: tray_menu.Menu = .{};
    const labels = [_][]const u8{ "Open Canary", "Disabled λ", "A long submenu label WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW", "Nested action" };
    for (0..tray_menu.capacity) |index| {
        const label = labels[index % labels.len];
        data.rows[index] = .{ .id = @intCast(index + 1), .length = label.len, .enabled = index % 4 != 1, .submenu = index % 4 == 2 };
        @memcpy(data.rows[index].label[0..label.len], label);
    }
    const cases = [_]struct { count: usize, hovered: ?usize }{
        .{ .count = 0, .hovered = null },
        .{ .count = 1, .hovered = 0 },
        .{ .count = 3, .hovered = 1 },
        .{ .count = Native.OpenMenu.viewport_rows, .hovered = 10 },
    };
    const logical: shm.Extent = .{ .width = pixels.window_width, .height = pixels.window_height };
    for ([_]u32{ 120, 150, 180, 192, 210, 240 }) |scale| {
        const scaled = try logical.scaled(scale);
        const extent: shm.Extent = .{ .width = scaled.width, .height = scaled.height + @as(u32, if (scale == 192) 7 else 0) };
        const stride = extent.width * 4;
        const expected = try std.testing.allocator.alloc(u8, stride * extent.height);
        defer std.testing.allocator.free(expected);
        const actual = try std.testing.allocator.alloc(u8, expected.len);
        defer std.testing.allocator.free(actual);
        for (cases) |case| {
            data.count = case.count;
            @memset(expected, 0x5a);
            @memset(actual, 0x5a);
            var frame: shm.Frame = .{ .logical_extent = logical, .scale_120 = scale, .extent = extent, .stride = stride, .pixels = expected };
            try Reference.paint(frame, data, case.hovered, true);
            frame.pixels = actual;
            try Reference.paint(frame, data, case.hovered, false);
            try std.testing.expectEqualSlices(u8, expected, actual);
        }
    }
}

test "open menu owns its exact tray identity and clears navigation on replacement" {
    var owner: UiOwner = .{};
    var native = Native{ .ui_owner = &owner, .applications = &.{}, .allocator = std.testing.allocator, .io = undefined, .home = "" };
    var rows: tray_menu.Menu = .{ .count = 2 };
    rows.rows[0] = .{ .id = 7 };
    rows.rows[1] = .{ .id = 8, .enabled = false };
    native.menu = Native.OpenMenu.init(1, rows, pixels.toolbar);
    try std.testing.expectEqual(picker.Event.redraw, native.motionAction(420, 77));
    try std.testing.expectEqual(@as(?usize, 1), native.menu.?.widget.hovered);
    try std.testing.expectEqual(picker.Event.ignored, native.scrollAction(1));
    try std.testing.expectEqual(picker.Event.redraw, native.buttonDown(button_left, 300, 100));
    try std.testing.expect(native.menu == null);
    try std.testing.expectEqual(picker.Event.ignored, native.buttonUp(button_left, 300, 100));
    rows.count = 1;
    rows.rows[0].id = 10;
    native.menu = Native.OpenMenu.init(2, rows, pixels.toolbar);
    try std.testing.expectEqual(@as(usize, 2), native.menu.?.item);
    try std.testing.expectEqual(@as(?usize, null), native.menu.?.widget.hovered);
    try std.testing.expectEqual(@as(?usize, 0), native.menu.?.widget.selected());
    try std.testing.expectEqual(@as(?usize, null), native.menu.?.widget.at(420, 77));
    native.clearTray();
    try std.testing.expect(native.menu == null);
}

test "result canvas preserves all four row forms and contains overflowing app labels" {
    const Reference = struct {
        fn text(root: Canvas, painter: *wattle.Painter, label: []const u8, color: render.Rgb, x: i32, top: i32, width: ?u32) !void {
            // The full-row labels retain their original row-local pen
            // advance (f32), rather than shift the shaping pen to zero
            // and add the row offset after rounding individual glyphs.
            if (width) |w| {
                const clip = try root.child(.{ .x = x, .y = top, .width = w, .height = 28 });
                try painter.draw(clip, label, color, 0, 5);
            } else {
                const clip = try root.child(.{ .x = 8, .y = top, .width = 696, .height = 28 });
                try painter.draw(clip, label, color, @floatFromInt(x - 8), 5);
            }
        }

        fn draw(native: *Native, root: Canvas, value: picker.Row, index: usize, selected: bool) !void {
            // Independent absolute-coordinate renderer. App label containment
            // is the sole intended visual change; row 8 explicitly witnesses
            // its new right edge while the other rows use the old expressions.
            const painter = native.text.?;
            const top: i32 = 90 + 30 * @as(i32, @intCast(index));
            const color: render.Rgb = if (selected) .{ .red = 130, .green = 190, .blue = 255 } else .{ .red = 210, .green = 210, .blue = 215 };
            const background: render.Rgb = if (selected) .{ .red = 48, .green = 55, .blue = 72 } else .{ .red = 24, .green = 24, .blue = 30 };
            try root.fillRect(.{ .x = 8, .y = top, .width = 696, .height = 28 }, background);
            if (rowApp(value)) |app_index| {
                if (native.icon(app_index)) |entry| switch (entry.texture) {
                    .loaded => |texture| {
                        try root.drawTexture(texture, .{ .destination = .{ .x = 14, .y = @floatFromInt(top + 3), .width = 22, .height = 22 }, .filter = .linear });
                    },
                    else => {},
                };
            }
            switch (value) {
                .table => |table| try text(root, painter, picker.tableName(table), color, 20, top, null),
                .app => |app_index| try text(root, painter, (try native.application(app_index)).name, color, 44, top, null),
                .window => |window_row| {
                    try text(root, painter, try native.windowTitle(window_row), color, 44, top, 510);
                    const secondary: render.Rgb = if (selected) .{ .red = 185, .green = 200, .blue = 220 } else .{ .red = 145, .green = 150, .blue = 160 };
                    var buffer: [128]u8 = undefined;
                    try text(root, painter, try formatWindowMetadata(window_row, &buffer), secondary, 570, top, 126);
                },
                .clipboard => return error.UnexpectedFixtureRow,
                .notification => |record| {
                    const secondary: render.Rgb = if (selected) .{ .red = 180, .green = 190, .blue = 205 } else .{ .red = 135, .green = 140, .blue = 150 };
                    try text(root, painter, displayText(record.app_name), secondary, 14, top, 150);
                    try text(root, painter, displayText(record.summary), color, 170, top, 250);
                    try text(root, painter, displayText(record.body), secondary, 430, top, 270);
                },
            }
        }

        fn paint(frame: shm.Frame, applications: []const apps.App, rows: []const picker.Row, direct: bool) !void {
            const allocator = std.testing.allocator;
            const target = try testTarget(frame);
            const renderer = try Native.createRenderer(std.testing.allocator);
            defer renderer.deinit();
            const scale: f32 = @min(@as(f32, @floatFromInt(frame.extent.width)) / pixels.window_width, @as(f32, @floatFromInt(frame.extent.height)) / pixels.window_height);
            var owner: UiOwner = .{};
            var native = Native{ .ui_owner = &owner, .applications = applications, .allocator = allocator, .io = undefined, .home = "", .renderer = renderer, .canvas_scale = scale };
            native.text = try wattle.Painter.init(allocator, renderer, .{ .font_size = Native.font_size, .scale = scale });
            defer native.clearText();
            const icon_pixels = [_]u8{ 255, 0, 0, 255, 0, 255, 0, 128, 31, 66, 224, 255, 0, 0, 0, 0 };
            const texture = try renderer.createTexture(try render.PixelView.init(&icon_pixels, .{ .extent = .{ .width = 2, .height = 2 }, .stride_bytes = 8, .max_bytes = 16, .format = .rgba8 }));
            native.icons[0] = .{ .app_index = 0, .texture = .{ .loaded = texture } };
            native.icon_count = 1;
            const drawing = try testFrame(renderer, target);
            errdefer drawing.abort() catch |err| std.log.err("test frame abort: {t}", .{err});
            try drawing.clear(.{ .red = 18, .green = 18, .blue = 24 });
            const root = try drawing.canvas();
            const list = try root.child(pixels.results.bounds);
            for (rows, 0..) |value, index| {
                const selected = index < 4;
                if (direct) {
                    try draw(&native, root, value, index, selected);
                } else {
                    const cell = try list.child(pixels.results.row(index).?);
                    try native.drawRow(cell, value, selected);
                }
            }
            try drawing.end();
        }
    };
    const long: [180]u8 = @splat('W');
    const applications = [_]apps.App{ testApp("Native λ application"), testApp(&long) };
    const window: navigator.Window = .{
        .stable_id = try navigator.StableId.exact("fixture"),
        .app_id = try navigator.AppId.display("kitty"),
        .title = try navigator.Title.display("Window with long title WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW"),
        .workspace_id = try navigator.WorkspaceId.exact("9"),
        .monitor_id = null,
        .geometry = .{ .x = 0, .y = 0, .width = 100, .height = 100 },
        .viewport = .partial,
        .edges = .{ .right = true },
        .presentation = .presented,
        .focus_rank = 1,
        .active = false,
        .floating = false,
        .fullscreen = false,
    };
    var app_name = "Canary notification".*;
    var summary = "Long summary λ WWWWWWWWWWWWWWWWWWWWWWWWWWWW".*;
    var body = "Body line WWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWWW\nnot painted".*;
    const record: @import("../notifications/history.zig").Record = .{ .received_unix_seconds = 1, .history_id = 1, .storage = &.{}, .app_name = &app_name, .summary = &summary, .body = &body, .line_bytes = 0 };
    const window_row: picker.Row = .{ .window = .{ .window = &window, .app_index = 0, .workspace_position = .{ .ordinal = 2, .total = 5 } } };
    const row_set = [_]picker.Row{ .{ .table = .apps }, .{ .app = 0 }, window_row, .{ .notification = &record } };
    const rows = row_set ++ row_set ++ [_]picker.Row{ .{ .app = 1 }, .{ .table = .notifications } };
    const logical: shm.Extent = .{ .width = pixels.window_width, .height = pixels.window_height };
    for ([_]u32{ 120, 150, 180, 192, 210, 240 }) |scale| {
        const scaled = try logical.scaled(scale);
        const extent: shm.Extent = .{ .width = scaled.width, .height = scaled.height + @as(u32, if (scale == 192) 7 else 0) };
        const stride = extent.width * 4;
        const expected = try std.testing.allocator.alloc(u8, stride * extent.height);
        defer std.testing.allocator.free(expected);
        const actual = try std.testing.allocator.alloc(u8, expected.len);
        defer std.testing.allocator.free(actual);
        @memset(expected, 0x5a);
        @memset(actual, 0x5a);
        var frame: shm.Frame = .{ .logical_extent = logical, .scale_120 = scale, .extent = extent, .stride = stride, .pixels = expected };
        try Reference.paint(frame, &applications, &rows, true);
        frame.pixels = actual;
        try Reference.paint(frame, &applications, &rows, false);
        try std.testing.expectEqualSlices(u8, expected, actual);
        if (scale == 120) {
            // The long label reaches the row's right edge, but cannot paint
            // into the adjacent gutter or the scrollbar track.
            for (330..358) |y| {
                for (704..720) |x| {
                    const offset = y * stride + x * 4;
                    try std.testing.expectEqualSlices(u8, &.{ 24, 18, 18 }, actual[offset..][0..3]);
                }
            }
        }
    }
}

test "fractional scrollbar canvas preserves independent absolute thumb geometry" {
    const Reference = struct {
        fn paint(frame: shm.Frame, first: usize, total: usize, direct: bool) !void {
            const target = try testTarget(frame);
            const renderer = try Native.createRenderer(std.testing.allocator);
            defer renderer.deinit();
            const drawing = try testFrame(renderer, target);
            errdefer drawing.abort() catch |err| std.log.err("test frame abort: {t}", .{err});
            try drawing.clear(.{ .red = 18, .green = 18, .blue = 24 });
            const root = try drawing.canvas();
            const shown = @min(total, 14);
            if (direct) {
                if (total > shown) {
                    const height = @max(16, 420 * @as(f64, @floatFromInt(shown)) / @as(f64, @floatFromInt(total)));
                    const offset = @as(f64, @floatFromInt(first)) / @as(f64, @floatFromInt(total - shown));
                    try root.fillRect(.{ .x = 708, .y = 90, .width = 4, .height = 420 }, .{ .red = 38, .green = 44, .blue = 52 });
                    try root.fillFractionalRect(.{ .x = 708, .y = 90 + (420 - height) * offset, .width = 4, .height = height }, .{ .red = 104, .green = 118, .blue = 136 });
                }
            } else try drawScrollbar(root, &.{ .query = "", .first = first, .row_count = shown, .total_count = total }, .{});
            try drawing.end();
        }
    };
    const logical: shm.Extent = .{ .width = 720, .height = 520 };
    for ([_]u32{ 120, 150, 180, 192, 210, 240 }) |scale| {
        const extent = try logical.scaled(scale);
        const stride = extent.width * 4;
        const expected = try std.testing.allocator.alloc(u8, stride * extent.height);
        defer std.testing.allocator.free(expected);
        const actual = try std.testing.allocator.alloc(u8, expected.len);
        defer std.testing.allocator.free(actual);
        for ([_][2]usize{ .{ 0, 0 }, .{ 0, 14 }, .{ 0, 90 }, .{ 23, 90 }, .{ 76, 90 }, .{ 411, 500 } }) |position| {
            @memset(expected, 0x5a);
            @memset(actual, 0x5a);
            var frame: shm.Frame = .{ .logical_extent = logical, .scale_120 = scale, .extent = extent, .stride = stride, .pixels = expected };
            try Reference.paint(frame, position[0], position[1], true);
            frame.pixels = actual;
            try Reference.paint(frame, position[0], position[1], false);
            try std.testing.expectEqualSlices(u8, expected, actual);
        }
    }
}

test "IME cursor conversion uses logical surface letterboxing and not buffer density" {
    const caret: render.FractionalRect = .{ .x = 700, .y = 52, .width = 1, .height = 20 };
    try std.testing.expectEqual([4]i32{ 700, 52, 1, 20 }, imeCursorRect(.{ .width = 720, .height = 520 }, caret));
    try std.testing.expectEqual([4]i32{ 1400, 104, 2, 40 }, imeCursorRect(.{ .width = 1440, .height = 1040 }, caret));
    try std.testing.expectEqual([4]i32{ 800, 52, 1, 20 }, imeCursorRect(.{ .width = 920, .height = 520 }, caret));
    try std.testing.expectEqual([4]i32{ 350, 76, 1, 10 }, imeCursorRect(.{ .width = 360, .height = 360 }, caret));
}

test "failed submenu navigation never activates its parent row" {
    var owner: UiOwner = .{};
    var native: Native = .{ .ui_owner = &owner, .applications = &.{}, .allocator = std.testing.allocator, .io = std.testing.io, .home = "" };
    // An invalid destination refuses before either native bus acquisition.
    native.tray_snapshot.entries[0] = .{};
    native.tray_snapshot.count = 1;
    var menu: tray_menu.Menu = .{ .count = 1 };
    menu.rows[0] = .{ .id = 9, .submenu = true };
    native.menu = Native.OpenMenu.init(0, menu, pixels.toolbar);
    try std.testing.expectEqual(picker.Event.ignored, native.clickMenu(0));
    try std.testing.expect(native.menu != null);
    try std.testing.expectEqual(@as(i32, 9), native.menu.?.data.rows[0].id);
}

test "text closes a menu and invalidates pixels independently of query admission" {
    var owner: UiOwner = .{};
    var surface: shm.Surface = .{
        .display = undefined,
        .role = .picker,
        .slot = 0,
        .requested = .{ .width = pixels.window_width, .height = pixels.window_height },
        .dirty = false,
    };
    var native: Native = .{ .ui_owner = &owner, .native_surface = &surface, .applications = &.{}, .allocator = std.testing.allocator, .io = std.testing.io, .home = "" };
    native.menu = Native.OpenMenu.init(0, .{}, pixels.toolbar);
    const event = try native.textAction("a");
    try std.testing.expectEqualStrings("a", event.text.slice());
    try std.testing.expect(native.menu == null);
    try std.testing.expect(surface.dirty);
}

fn failedTrayFixture(native: *Native) void {
    native.tray_worker_snapshot = null;
    native.tray_worker_ready.store(true, .release);
    signalTrayCompletion(native.tray_wake_fd);
}

fn emptyTrayFixture(native: *Native) void {
    native.tray_worker_snapshot = .{};
    native.tray_worker_ready.store(true, .release);
    signalTrayCompletion(native.tray_wake_fd);
}

test "tray fetch failure retains the prior snapshot but successful empty fetch retires it" {
    const linux = std.os.linux;
    var owner: UiOwner = .{};
    var native: Native = .{ .ui_owner = &owner, .applications = &.{}, .allocator = std.testing.allocator, .io = std.testing.io, .home = "" };
    const wake = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(wake));
    native.tray_wake_fd = @intCast(wake);
    defer {
        if (native.tray_worker) |worker| worker.join();
        native.clearTray();
        const result = linux.errno(linux.close(native.tray_wake_fd));
        std.testing.expectEqual(linux.E.SUCCESS, result) catch |err| {
            std.log.err("tray wake fixture close: {s}", .{@errorName(err)});
        };
    }
    native.tray_snapshot.entries[0] = .{};
    native.tray_snapshot.count = 1;
    native.menu = Native.OpenMenu.init(0, .{}, pixels.toolbar);
    native.clock_deadline = 60_000;
    native.tray_next_refresh = 7_000;
    native.tray_worker = try std.Thread.spawn(.{}, failedTrayFixture, .{&native});
    try std.testing.expectEqual(@as(u64, 60_000), native.timerDeadline());
    // The actual eventfd supplies completion readiness. No polling delay.
    var fds = [_]std.posix.pollfd{.{ .fd = native.tray_wake_fd, .events = std.posix.POLL.IN, .revents = 0 }};
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 2000));
    try std.testing.expect(!try native.trayReady());
    try std.testing.expect(native.tray_worker == null and native.tray_worker_snapshot == null);
    try std.testing.expectEqual(@as(usize, 1), native.tray_snapshot.count);
    try std.testing.expect(native.menu != null);
    // An open menu owns its own signal descriptor; periodic tray fetch must not dismiss it.
    try std.testing.expectEqual(@as(u64, 60_000), native.timerDeadline());
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds, 0));
    native.clock_deadline = 5_000;
    try std.testing.expectEqual(@as(u64, 5_000), native.timerDeadline());
    native.tray_worker = try std.Thread.spawn(.{}, emptyTrayFixture, .{&native});
    try std.testing.expectEqual(@as(usize, 1), try std.posix.poll(&fds, 2000));
    try std.testing.expect(try native.trayReady());
    try std.testing.expectEqual(@as(usize, 0), try std.posix.poll(&fds, 0));
    try std.testing.expect(native.tray_worker == null and native.tray_worker_snapshot == null);
    try std.testing.expectEqual(@as(usize, 0), native.tray_snapshot.count);
    try std.testing.expect(native.menu == null);
    try std.testing.expect(!try native.trayReady());
}

test "canvas copy refuses short destination and preserves padded rows" {
    var source: [32]u8 = @splat(0xa5);
    const surface = try render.Target.init(&source, .{ .width_px = 3, .height_px = 2, .stride_bytes = 16, .max_bytes = 32 });
    var dst: [32]u8 = @splat(0xaa);
    const extent: shm.Extent = .{ .width = 3, .height = 2 };
    var frame: shm.Frame = .{ .logical_extent = extent, .extent = extent, .scale_120 = 120, .stride = 16, .pixels = dst[0..31] };
    try std.testing.expectError(error.NativeCanvasStride, Native.copyCanvas(surface, frame));
    try std.testing.expectEqualSlices(u8, &(@as([32]u8, @splat(0xaa))), &dst);
    frame.pixels = &dst;
    frame.stride = 11;
    try std.testing.expectError(error.NativeCanvasStride, Native.copyCanvas(surface, frame));
    frame.stride = 16;
    try surface.clear(.{ .red = 17, .green = 34, .blue = 51 });
    try Native.copyCanvas(surface, frame);
    for (0..2) |y| {
        for (0..3) |x| try std.testing.expectEqual(@as(u32, 0x00112233), std.mem.readInt(u32, dst[y * 16 + x * 4 ..][0..4], @import("builtin").cpu.arch.endian()));
        try std.testing.expectEqualSlices(u8, &.{ 0xaa, 0xaa, 0xaa, 0xaa }, dst[y * 16 + 12 ..][0..4]);
    }
}

test "picker canvas owner creation rolls back at every allocation failure" {
    const Proof = struct {
        fn create(allocator: std.mem.Allocator) !void {
            var owner: UiOwner = .{};
            var native: Native = .{ .ui_owner = &owner, .applications = &.{}, .allocator = allocator, .io = std.testing.io, .home = "" };
            defer native.dropCanvas();
            try native.ensureCanvas(.{ .width = 720, .height = 520 });
            try std.testing.expect(native.canvas != null and native.renderer != null and native.text != null);
            const pixels_before = native.canvas.?.pixels.ptr;
            const renderer_before = native.renderer.?;
            try native.ensureCanvas(.{ .width = 720, .height = 520 });
            try std.testing.expect(native.canvas.?.pixels.ptr == pixels_before and native.renderer.? == renderer_before);
            try std.testing.expectEqual(@as(u32, 0), native.renderer.?.usage().textures);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Proof.create, .{});
}

test "PNG and SNI ARGB preparation retain exact small straight-alpha textures" {
    const png =
        "\x89PNG\r\n\x1a\n" ++
        "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
        "\x00\x00\x00\x0dIDAT\x78\x9c\x63\xf8\xcf\xc0\xd0\x00\x00\x04\x81\x01\x80\x2c\x55\xce\xb0" ++
        "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    const Proof = struct {
        fn run(allocator: std.mem.Allocator) !void {
            var owner: UiOwner = .{};
            var native: Native = .{ .ui_owner = &owner, .applications = &.{}, .allocator = allocator, .io = std.testing.io, .home = "" };
            defer native.dropCanvas();
            try native.ensureCanvas(.{ .width = 720, .height = 520 });
            const texture = try native.preparePng(png);
            native.remember(0, .{ .loaded = texture });
            var raw = [_]u32{0x80ff0000};
            const entry: tray.Entry = .{ .pixels = &raw, .width = 1, .height = 1 };
            native.tray_textures[0] = (try native.makeTrayTexture(&entry)).?;
            try std.testing.expectEqual(@as(u32, 0x80ff0000), raw[0]);
            try std.testing.expectEqual(@as(usize, 2 * 22 * 22 * 4), native.renderer.?.usage().texture_bytes);
            var pixels_out: [22 * 22 * 4]u8 = undefined;
            const target = try render.Target.init(&pixels_out, .{ .width_px = 22, .height_px = 22, .stride_bytes = 88, .max_bytes = pixels_out.len });
            for ([_]render.Texture{ texture, native.tray_textures[0].? }) |handle| {
                const drawing = try native.renderer.?.begin(target, null);
                errdefer drawing.abort() catch |err| std.log.err("icon test abort: {t}", .{err});
                try drawing.clear(.{ .red = 0, .green = 0, .blue = 0 });
                try (try drawing.canvas()).drawTexture(handle, .{ .destination = .{ .x = 0, .y = 0, .width = 22, .height = 22 }, .filter = .linear });
                try drawing.end();
                for (0..22 * 22) |i| try std.testing.expectEqual(@as(u32, 0x00800000), std.mem.readInt(u32, pixels_out[i * 4 ..][0..4], @import("builtin").cpu.arch.endian()));
            }
            try native.ensureCanvas(.{ .width = 1080, .height = 780 });
            try std.testing.expectEqual(@as(usize, 0), native.icon_count);
            try std.testing.expect(native.tray_textures[0] == null);
            try std.testing.expectEqual(@as(usize, 0), native.renderer.?.usage().texture_bytes);
            {
                const drawing = try native.renderer.?.begin(target, null);
                errdefer drawing.abort() catch |err| std.log.err("icon test abort: {t}", .{err});
                try std.testing.expectError(error.WrongOwner, (try drawing.canvas()).drawTexture(texture, .{ .destination = .{ .x = 0, .y = 0, .width = 22, .height = 22 }, .filter = .linear }));
                try drawing.end();
            }
            const larger = try native.preparePng(png);
            native.remember(0, .{ .loaded = larger });
            try std.testing.expectEqual(@as(usize, 33 * 33 * 4), native.renderer.?.usage().texture_bytes);
            try std.testing.expectError(error.InvalidImage, native.preparePng(png[0 .. png.len - 1]));
            const malformed: tray.Entry = .{ .pixels = &raw, .width = 2, .height = 1 };
            try std.testing.expectError(error.InvalidTrayPixels, native.makeTrayTexture(&malformed));
            native.evict(&.{ .query = "" });
            try std.testing.expectEqual(@as(usize, 0), native.renderer.?.usage().texture_bytes);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Proof.run, .{});
}

test "real picker presentation retains IME geometry and exact original query" {
    var owner: UiOwner = .{};
    const renderer = try Native.createRenderer(std.testing.allocator);
    defer renderer.deinit();
    var native: Native = .{ .ui_owner = &owner, .applications = &.{}, .allocator = std.testing.allocator, .io = undefined, .home = "", .renderer = renderer };
    native.text = try wattle.Painter.init(std.testing.allocator, renderer, .{ .font_size = 16 });
    defer native.clearText();
    const allocation = try std.testing.allocator.alloc(u8, 720 * 520 * 4);
    defer std.testing.allocator.free(allocation);
    const target = try render.Target.init(allocation, .{ .width_px = 720, .height_px = 520, .stride_bytes = 720 * 4, .max_bytes = allocation.len });
    const first = try renderer.begin(target, null);
    try first.clear(.{ .red = 18, .green = 18, .blue = 24 });
    const empty = try native.drawQuery(try first.canvas(), &.{ .query = "" }, "Search applications");
    try first.end();
    try std.testing.expect(native.query_presentation == null);
    try std.testing.expectEqual(@as(f64, 20), empty.x);
    const input: picker.Frame = .{ .query = "a", .preedit = "漢", .preedit_cursor = .{ 3, 3 } };
    const second = try renderer.begin(target, null);
    try second.clear(.{ .red = 18, .green = 18, .blue = 24 });
    const caret = try native.drawQuery(try second.canvas(), &input, "");
    try second.end();
    const work = native.query_presentation.?;
    try std.testing.expectEqualStrings("a?", work.projection.?.bytes);
    try std.testing.expectEqual(@as(u32, 1), work.projection.?.replaced);
    try std.testing.expectEqualStrings("a", input.query);
    try std.testing.expectEqualStrings("漢", input.preedit);
    try std.testing.expectApproxEqAbs(@as(f64, 20) + try native.text.?.width("a?"), caret.x, 0.0001);
    const generation = work.value.?.generation;
    const usage = renderer.usage();
    const third = try renderer.begin(target, null);
    try third.clear(.{ .red = 18, .green = 18, .blue = 24 });
    const hidden = try native.drawQuery(try third.canvas(), &.{ .query = "a", .preedit = "漢" }, "");
    try third.end();
    try std.testing.expectEqual(caret, hidden);
    try std.testing.expectEqual(generation, work.value.?.generation);
    try std.testing.expectEqualDeep(usage, renderer.usage());
    const fourth = try renderer.begin(target, null);
    try fourth.clear(.{ .red = 18, .green = 18, .blue = 24 });
    const refused = try native.drawQuery(try fourth.canvas(), &.{ .query = "a\xe2\x80\xae" }, "");
    try fourth.end();
    try std.testing.expectEqual(empty, refused);
    try std.testing.expect(work.value == null);

    // Backend discovery failure keeps its diagnostic even when an
    // existing logical query would otherwise acquire visual geometry.
    const diagnostic: picker.Frame = .{ .table = .windows, .query = "abc", .window_status = .unavailable, .window_error = "BackendUnavailable" };
    const fifth = try renderer.begin(target, null);
    try fifth.clear(.{ .red = 18, .green = 18, .blue = 24 });
    const error_anchor = try native.drawQuery(try fifth.canvas(), &diagnostic, "Windows unavailable: BackendUnavailable");
    try fifth.end();
    try std.testing.expectEqual(empty, error_anchor);
    try std.testing.expect(work.value == null);
    try std.testing.expectEqualStrings("abc", diagnostic.query);
}

test "clipboard controls require a matching rendered key and a separate confirm" {
    var owner: UiOwner = .{};
    var view = Native{ .ui_owner = &owner, .applications = &.{}, .allocator = std.testing.allocator, .io = undefined, .home = "", .clip_mode = true };
    const key: Clipboard.Key = .{ .id = 5, .token = @splat(1), .pinned = true };
    view.clip_rows[0] = key;
    try std.testing.expectEqual(picker.Event.clipboard_pin, view.keyAction(xkb.XKB_KEY_F2));
    try std.testing.expectEqual(picker.Event.clipboard_delete, view.keyAction(xkb.XKB_KEY_Delete));
    try std.testing.expectEqual(picker.Event.enter, view.keyAction(xkb.XKB_KEY_Return));
    try std.testing.expectEqual(picker.Event{ .hover = 0 }, view.buttonDown(button_left, 650, 100));
    try std.testing.expectEqual(picker.Event{ .clipboard_button = .{ .key = key, .action = .remove } }, view.buttonUp(button_left, 650, 100));
    view.drawn_selection = key;
    const restore_event = picker.Event{ .clipboard_button = .{ .key = key, .action = .restore } };
    try std.testing.expectEqual(restore_event, view.keyAction(xkb.XKB_KEY_Return));
    try std.testing.expectEqual(picker.Event{ .hover = 0 }, view.buttonDown(button_left, 511, 100));
    try std.testing.expectEqual(restore_event, view.buttonUp(button_left, 511, 100));
    view.drawn_confirm = key;
    try std.testing.expectEqual(picker.Event{ .clipboard_button = .{ .key = key, .action = .confirm } }, view.keyAction(xkb.XKB_KEY_Return));
    try std.testing.expectEqual(picker.Event{ .hover = 0 }, view.buttonDown(button_left, 650, 100));
    view.clip_rows[0].?.token = @splat(2);
    try std.testing.expectEqual(picker.Event.ignored, view.buttonUp(button_left, 650, 100));
}

test "compiled picker geometry moves row, tray, clipboard and query anchor together" {
    const layout = try @import("composition.zig").compile(@embedFile("picker-variant.lua"));
    var owner: UiOwner = .{};
    var native = Native{ .ui_owner = &owner, .layout = layout, .applications = &.{}, .allocator = std.testing.allocator, .io = undefined, .home = "" };
    try std.testing.expectEqual(@as(i32, 82), layout.results.bounds.y);
    // Same root coordinate would have belonged to row zero before composition.
    try std.testing.expectEqual(picker.Event{ .hover = 1 }, native.buttonDown(button_left, 20, 116));
    try std.testing.expectEqual(picker.Event{ .click = 1 }, native.buttonUp(button_left, 20, 116));
    try std.testing.expectEqual(picker.Event{ .hover = 0 }, native.buttonDown(button_left, 20, 111.75));
    try std.testing.expectEqual(picker.Event.ignored, native.buttonUp(button_left, 20, 112));
    try std.testing.expectEqual(@as(?usize, 0), layout.trayAt(491, 4, 1));
    try std.testing.expectEqual(@as(?usize, null), layout.trayAt(495, 31, 1));
    native.clip_mode = true;
    var key: Clipboard.Key = .{ .id = 5, .token = @splat(1), .pinned = true };
    native.clip_rows[1] = key;
    try std.testing.expectEqual(picker.Event{ .hover = 1 }, native.buttonDown(button_left, 646, 116));
    try std.testing.expectEqual(picker.Event{ .clipboard_button = .{ .key = key, .action = .remove } }, native.buttonUp(button_left, 646, 116));
    key.token = @splat(2);
    try std.testing.expectEqual(picker.Event{ .hover = 1 }, native.buttonDown(button_left, 646, 116));
    native.clip_rows[1] = key;
    try std.testing.expectEqual(picker.Event.ignored, native.buttonUp(button_left, 646, 116));
    const renderer = try Native.createRenderer(std.testing.allocator);
    defer renderer.deinit();
    const painter = try wattle.Painter.init(std.testing.allocator, renderer, .{ .font_size = 16, .scale = 1 });
    defer painter.deinit();
    const original = try pixels.query.caret(painter, "abc");
    const shifted = try layout.query.caret(painter, "abc");
    try std.testing.expectEqual(original.x - 4, shifted.x);
    try std.testing.expectEqual(original.y - 8, shifted.y);
}

test "bounded tray viewport reaches every late row by keyboard and scroll" {
    var data: tray_menu.Menu = .{ .count = 30 };
    for (data.rows[0..data.count], 0..) |*row, i| row.* = .{ .id = @intCast(i + 1) };
    var view = Native.OpenMenu.init(0, data, pixels.toolbar);
    try std.testing.expectEqual(@as(usize, 12), view.widget.layout.count());
    for (0..30) |_| try std.testing.expect(view.move(.down));
    try std.testing.expectEqual(@as(usize, 18), view.offset);
    try std.testing.expectEqual(@as(usize, 29), view.offset + view.widget.selected().?);
    for (0..29) |_| try std.testing.expect(view.move(.up));
    try std.testing.expectEqual(@as(usize, 0), view.offset);
    try std.testing.expectEqual(@as(usize, 0), view.widget.selected().?);
    try std.testing.expect(view.scroll(127));
    try std.testing.expectEqual(@as(usize, 18), view.offset);
    try std.testing.expect(view.scroll(-128));
    try std.testing.expectEqual(@as(usize, 0), view.offset);
    try std.testing.expect(!view.scroll(-1));
}

//! Owns deterministic picker state and control flow.

const std = @import("std");
const shared_editor = @import("wattle_ui_editor");
const grapheme_editor = @import("wattle_ui_grapheme_editor");
const builtin = @import("builtin");
const apps = @import("../apps/catalog.zig");
const notification = @import("../notifications/history.zig");
const Clipboard = @import("../clipboard/browser.zig");
const navigator = @import("navigator.zig");

/// Maximum committed query bytes, excluding the terminating zero.
pub const query_capacity = apps.query_capacity;
/// Maximum result rows borrowed by one visible frame.
pub const visible_row_capacity = 14;
/// Maximum events admitted to one input turn.
pub const event_capacity = 64;
const events_before_draw_capacity = 1024;

/// Rows owns one GUI table; Row borrows from it.
pub const Table = enum {
    root,
    apps,
    windows,
    notifications,
    clipboard,
};

/// Borrows one window and its independently established desktop application identity.
pub const WindowRow = struct {
    window: *const navigator.Window,
    app_index: ?u16,
    workspace_position: ?navigator.WorkspacePosition,
};

/// One borrowed row from the current table owner.
pub const Row = union(enum) {
    table: Table,
    app: u16,
    window: WindowRow,
    notification: *const notification.Record,
    clipboard: Clipboard.Row,
};

const Rows = union(Table) {
    root: u3,
    apps: struct {
        applications: []const apps.App,
        matches: apps.Matches,
    },
    windows: struct {
        applications: []const apps.App,
        snapshot: *const navigator.Snapshot,
        matches: navigator.Matches,
    },
    // Keep the 4096-record history out of every application search and window switch.
    notifications: *notification.History,
    clipboard: *Clipboard,

    fn initApps(applications: []const apps.App, query: []const u8) !Rows {
        if (applications.len > apps.app_capacity) return error.TooManyApplications;
        if (query.len > query_capacity) return error.QueryTooLong;
        if (!std.unicode.utf8ValidateSlice(query)) return error.InvalidText;
        const matches = apps.Matches.init(applications, query);
        for (matches.slice()) |index| {
            if (index >= applications.len) return error.ApplicationIndexInvalid;
        }
        return .{ .apps = .{ .applications = applications, .matches = matches } };
    }

    fn initWindows(
        applications: []const apps.App,
        snapshot: *const navigator.Snapshot,
        query: []const u8,
    ) !Rows {
        return .{ .windows = .{
            .applications = applications,
            .snapshot = snapshot,
            .matches = try navigator.Matches.init(snapshot, query),
        } };
    }

    // Keep the history result buffer off the stack of ordinary query edits.
    // zig-audit: acknowledge anytype
    // reason: Live operations and simulated reads both transfer an owned history on success.
    noinline fn initNotifications(allocator: std.mem.Allocator, reader: anytype) !Rows {
        const history = try allocator.create(notification.History);
        errdefer allocator.destroy(history);
        history.* = try reader.readHistory();
        return .{ .notifications = history };
    }

    fn deinit(rows: *Rows, allocator: std.mem.Allocator) void {
        switch (rows.*) {
            .root, .apps, .windows => {},
            .clipboard => |browser| {
                browser.deinit();
                allocator.destroy(browser);
            },
            .notifications => |history| {
                history.deinit(allocator);
                allocator.destroy(history);
            },
        }
    }

    fn initRoot(prefix: []const u8) Rows {
        var matched: u3 = 0;
        for (root_rows, 0..) |root_row, index| {
            const name = tableName(root_row.table);
            if (prefix.len <= name.len and std.ascii.eqlIgnoreCase(name[0..prefix.len], prefix)) {
                matched |= @as(u3, 1) << @intCast(index);
            }
        }
        return .{ .root = matched };
    }

    fn count(rows: *const Rows) usize {
        return switch (rows.*) {
            .root => |matched| @popCount(matched),
            .apps => |app_rows| app_rows.matches.count,
            .windows => |window_rows| window_rows.matches.count,
            .notifications => |history| history.count,
            .clipboard => |browser| browser.count,
        };
    }

    fn row(rows: *const Rows, index: usize) ?Row {
        return switch (rows.*) {
            .root => |matched| {
                var found: usize = 0;
                for (root_rows, 0..) |root_row, root_index| {
                    if (matched & (@as(u3, 1) << @intCast(root_index)) == 0) continue;
                    if (found == index) return root_row;
                    found += 1;
                }
                return null;
            },
            .apps => |app_rows| {
                if (index >= app_rows.matches.count) return null;
                const app_index = app_rows.matches.indexes[index];
                if (app_index >= app_rows.applications.len) return null;
                return .{ .app = @intCast(app_index) };
            },
            .windows => |window_rows| {
                if (index >= window_rows.matches.count) return null;
                const window_index = window_rows.matches.indexes[index];
                if (window_index >= window_rows.snapshot.count) return null;
                const window = &window_rows.snapshot.windows[window_index];
                return .{ .window = .{
                    .window = window,
                    .app_index = if (window.app_id_truncated) null else windowApplication(window_rows.applications, window.app_id.slice()),
                    .workspace_position = window_rows.snapshot.workspacePosition(window_index),
                } };
            },
            .clipboard => |browser| .{ .clipboard = browser.row(index) orelse return null },
            .notifications => |history| {
                if (index >= history.count) return null;
                return .{ .notification = &history.records[history.count - 1 - index].? };
            },
        };
    }
};

const root_rows = [3]Row{
    .{ .table = .apps },
    .{ .table = .notifications },
    .{ .table = .clipboard },
};

/// Returns the stable label and slash-route name for a table.
pub fn tableName(table: Table) [:0]const u8 {
    return switch (table) {
        .root => "/",
        .apps => "apps",
        .windows => "windows",
        .notifications => "notifications",
        .clipboard => "clipboard",
    };
}

fn windowApplication(applications: []const apps.App, app_id: []const u8) ?u16 {
    var found: ?u16 = null;
    for (applications, 0..) |app, index| {
        if (!desktopIdMatchesAppId(app.id, app_id)) continue;
        if (found != null) return null;
        found = @intCast(index);
    }
    return found;
}

fn desktopIdMatchesAppId(desktop_id: []const u8, app_id: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(desktop_id, app_id)) return true;
    const suffix = ".desktop";
    if (desktop_id.len != app_id.len + suffix.len) return false;
    return std.ascii.eqlIgnoreCase(desktop_id[0..app_id.len], app_id) and
        std.mem.eql(u8, desktop_id[app_id.len..], suffix);
}

comptime {
    std.debug.assert(std.meta.fieldNames(Table).len == 5);
    std.debug.assert(std.meta.fieldNames(Row).len == 5);
    std.debug.assert(std.meta.fieldNames(Rows).len == 5);
    std.debug.assert(apps.app_capacity <= std.math.maxInt(u16) + 1);
    std.debug.assert(root_rows.len == 3);
    std.debug.assert(root_rows[0].table == .apps);
    std.debug.assert(root_rows[1].table == .notifications);
    std.debug.assert(root_rows[2].table == .clipboard);
}

/// Text owns bounded event bytes; the query owner validates their contents.
pub const Text = struct {
    bytes: [query_capacity]u8 = undefined,
    len: usize,

    /// Copies one bounded input payload without borrowing the producer.
    pub fn init(input: []const u8) !Text {
        if (input.len > query_capacity) return error.TextTooLong;
        var text: Text = .{ .len = input.len };
        @memcpy(text.bytes[0..input.len], input);
        return text;
    }

    /// Borrows the owned input payload.
    pub fn slice(text: *const Text) []const u8 {
        return text.bytes[0..text.len];
    }
};

/// Event is the Wayland input and readiness vocabulary understood by the picker.
pub const Event = union(enum) {
    quit,
    escape,
    backspace,
    tab,
    up,
    down,
    enter,
    clipboard_open,
    clipboard_back,
    clipboard_refresh,
    clipboard_pin,
    clipboard_delete,
    clipboard_button: struct { key: Clipboard.Key, action: enum { pin, remove, confirm, restore } },
    text: Text,
    edit: struct { commit: Text, preedit: Text, delete_before: u32, delete_after: u32, cursor_begin: i32 = -1, cursor_end: i32 = -1 },
    cancel_preedit,
    hover: usize,
    click: usize,
    scroll: i8,
    redraw,
    ignored,
};

/// Bounded input batch with an explicit remaining-work flag.
pub const Events = struct {
    items: [event_capacity]Event = undefined,
    count: usize = 0,
    more: bool = false,

    /// Borrows only the admitted events.
    pub fn slice(events: *const Events) []const Event {
        return events.items[0..events.count];
    }
};

/// Current application or window search authority.
pub const Finder = enum {
    applications,
    windows,
};

/// Availability of the last explicit window discovery.
pub const WindowStatus = enum {
    dormant,
    ready,
    empty,
    unavailable,
};

/// Borrows the current model until the next successful state mutation.
pub const Frame = struct {
    table: Table = .apps,
    clipboard: ?*const Clipboard = null,
    query: [:0]const u8,
    preedit: []const u8 = "",
    preedit_cursor: [2]i32 = .{ -1, -1 },
    query_from_ime: bool = false,
    rows: [visible_row_capacity]Row = undefined,
    row_count: usize = 0,
    selected_row: usize = 0,
    first: usize = 0,
    total_count: usize = 0,
    window_status: WindowStatus = .dormant,
    /// Specific backend error, retained while the window finder is unavailable.
    window_error: ?[]const u8 = null,
    window_diagnostic: ?*const navigator.FailureDiagnostic = null,

    /// Borrows the populated visible rows.
    pub fn rowSlice(frame: *const Frame) []const Row {
        return frame.rows[0..frame.row_count];
    }
};

const Query = struct {
    bytes: [query_capacity:0]u8 = @splat(0),
    len: usize = 0,

    fn append(query: *Query, input: []const u8) !void {
        try query.replace(query.len, input);
    }

    fn replace(query: *Query, start: usize, input: []const u8) !void {
        // The product retains append-only cursor and NUL policy.
        if (!validText(input)) return error.InvalidText;
        var editor = try shared_editor.Editor.init(query.text(), query.len, null);
        editor.replaceRange(query.bytes[0..query_capacity], &query.len, .{ .start = start, .end = query.len }, input, null) catch |err| switch (err) {
            error.TextLimit => return error.QueryTooLong,
            else => return err,
        };
        query.bytes[query.len] = 0;
    }

    fn delete(query: *Query) !void {
        var editor = try shared_editor.Editor.init(query.text(), query.len, null);
        try grapheme_editor.erase(&editor, query.bytes[0..query_capacity], &query.len, .previous, null);
        query.bytes[query.len] = 0;
    }

    fn text(query: *const Query) [:0]const u8 {
        return query.bytes[0..query.len :0];
    }
};

fn validText(bytes: []const u8) bool {
    return std.unicode.utf8ValidateSlice(bytes) and std.mem.indexOfScalar(u8, bytes, 0) == null;
}

fn textContinuation(byte: u8) bool {
    return byte & 0b1100_0000 == 0b1000_0000;
}

/// Owns the blocking wait for a standalone picker. Residents supply batches from their poll loop.
pub fn run(
    state: *State,
    // zig-audit: acknowledge anytype
    // reason: Zig views and deterministic transcripts implement the same lifetime operations.
    operations: anytype,
    // zig-audit: acknowledge anytype
    // reason: Zig history loading and deterministic history owners use the same scoped read contract.
    history_reader: anytype,
    // zig-audit: acknowledge anytype
    // reason: Zig compositor calls and the strict transcript share the exact command boundary.
    navigator_operations: anytype,
) !?usize {
    try open(state, operations);
    const selected = blk: {
        errdefer {
            operations.destroy();
            operations.quit();
        }
        while (true) {
            const events = try operations.read();
            const action = try turn(state, operations, history_reader, navigator_operations, &events);
            switch (action) {
                .wait, .draw => {},
                .dismiss, .launch, .focus => break :blk action,
            }
        }
    };
    return finish(state, operations, navigator_operations, selected);
}

/// Acquires the display and role through the first successful draw.
pub fn open(
    state: *State,
    // zig-audit: acknowledge anytype
    // reason: Zig views and deterministic transcripts implement the same lifetime operations.
    operations: anytype,
) !void {
    try operations.init();
    errdefer operations.quit();
    try operations.create();
    errdefer operations.destroy();
    try state.begin();
    try operations.draw(&(try state.frame()));
}

/// Processes one batch and presents only requested changes.
pub fn turn(
    state: *State,
    // zig-audit: acknowledge anytype
    // reason: Zig views and deterministic transcripts implement the same lifetime operations.
    operations: anytype,
    // zig-audit: acknowledge anytype
    // reason: Zig history loading and deterministic history owners use the same scoped read contract.
    history_reader: anytype,
    // zig-audit: acknowledge anytype
    // reason: Zig compositor calls and the strict transcript share the exact command boundary.
    navigator_operations: anytype,
    events: *const Events,
) !Action {
    const action = try state.advance(history_reader, navigator_operations, events);
    if (action == .draw) try operations.draw(&(try state.frame()));
    return action;
}

/// Retires the role before handing off focus or returning a checked launch index.
pub fn finish(
    state: *const State,
    // zig-audit: acknowledge anytype
    // reason: Zig views and deterministic transcripts implement the same lifetime operations.
    operations: anytype,
    // zig-audit: acknowledge anytype
    // reason: Zig compositor calls and the strict transcript share the exact command boundary.
    navigator_operations: anytype,
    selected: Action,
) !?usize {
    {
        defer operations.quit();
        if (selected == .focus) try operations.destroyForFocus() else operations.destroy();
    }
    switch (selected) {
        .dismiss => return null,
        .launch => |index| {
            if (index >= state.applications.len) return error.ApplicationIndexInvalid;
            return index;
        },
        .focus => |id| {
            try navigator.focus(navigator_operations, state.allocator, state.window_backend, id.slice(), state.window_snapshot.snowman_incarnation);
            return null;
        },
        .wait, .draw => return error.PickerActionNotTerminal,
    }
}

/// A bounded turn requests a draw, waits for another batch, or finishes the
/// picker. The caller owns the wait and presentation; no nested GUI loop.
pub const Action = union(enum) {
    wait,
    draw,
    dismiss,
    launch: usize,
    focus: navigator.StableId,
};

/// Keep this owner at a stable address while rows borrow its window snapshot.
pub const State = struct {
    allocator: std.mem.Allocator,
    self_pid: i64 = -1,
    clipboard_dir: ?[]const u8 = null,
    restore_target: ?Clipboard.Target = null,
    window_backend: ?navigator.Backend = null,
    applications: []const apps.App,
    query: Query = .{},
    preedit: Text = .{ .len = 0 },
    preedit_cursor: [2]i32 = .{ -1, -1 },
    query_from_ime: bool = false,
    rows: Rows = .{ .apps = .{ .applications = &.{}, .matches = .{} } },
    selected: usize = 0,
    first: usize = 0,
    finder: Finder = .applications,
    window_status: WindowStatus = .dormant,
    window_error: ?[]const u8 = null,
    window_diagnostic: ?navigator.FailureDiagnostic = null,
    window_snapshot: navigator.Snapshot = .{},
    events_since_draw: usize = 0,
    changed_since_draw: bool = false,

    /// Both picker loops wake only when the current background job completes.
    pub fn clipboardFd(state: *const State) i32 {
        return if (state.rows == .clipboard) state.rows.clipboard.fd() else -1;
    }

    /// Bound waits even when a watcher is suspended mid-request.
    pub fn restoreDeadline(state: *const State) u64 {
        return if (state.rows == .clipboard and state.rows.clipboard.receipt >= 0) state.rows.clipboard.deadline else std.math.maxInt(u64);
    }

    /// A completed fetch is adopted by advance, after queued input is handled.
    pub fn clipboardReady(state: *const State) bool {
        return state.rows == .clipboard and state.rows.clipboard.ready();
    }

    /// Initializes the application table before the first frame.
    pub fn begin(state: *State) !void {
        try state.enterApplications();
    }

    /// Retires the current table and invalidates the model owner.
    pub fn deinit(state: *State) void {
        state.rows.deinit(state.allocator);
        state.* = undefined;
    }

    /// Projects checked visible rows without transferring ownership.
    pub fn frame(state: *const State) !Frame {
        return makeFrame(state);
    }

    /// Process a bounded portion of the input stream, without waiting or
    /// drawing. Coalesce queued input but force publication at the draw bound.
    pub fn advance(
        state: *State,
        // zig-audit: acknowledge anytype
        // reason: A concrete history owner is called only on a requested route transition.
        history_reader: anytype,
        // zig-audit: acknowledge anytype
        // reason: Live operations and deterministic command owners share on-demand window discovery.
        navigator_operations: anytype,
        events: *const Events,
    ) !Action {
        if (events.count > events.items.len) return error.PickerEventLimit;
        for (events.slice()) |event| {
            switch (event) {
                .quit => return .dismiss,
                .escape => {
                    if (state.rows != .clipboard or state.rows.clipboard.confirm == null) return .dismiss;
                    state.rows.clipboard.confirm = null;
                },
                .clipboard_open => {
                    if (state.finder == .windows) try state.enterApplications();
                    var query: Query = .{};
                    try query.append("/clipboard ");
                    try state.setQuery(history_reader, query);
                },
                .clipboard_back => try state.enterApplications(),
                .clipboard_refresh => {
                    if (state.rows != .clipboard) continue;
                    state.rows.clipboard.submitRequest(.list);
                },
                .clipboard_pin, .clipboard_delete, .clipboard_button => {
                    if (state.rows != .clipboard) continue;
                    const browser = state.rows.clipboard;
                    if (browser.status != .ready) continue;
                    const target = browser.row(state.selected) orelse continue;
                    const key = target.entry.key;
                    if (event == .clipboard_button and !key.same(event.clipboard_button.key)) continue;
                    if (event == .clipboard_button and event.clipboard_button.action == .restore) {
                        browser.restore(key);
                        state.first = 0;
                        state.selected = 0;
                    } else if (event == .clipboard_pin or (event == .clipboard_button and event.clipboard_button.action == .pin)) {
                        browser.submitRequest(.{ .pin = key });
                    } else if (event == .clipboard_button and event.clipboard_button.action == .confirm) {
                        if (target.confirm) browser.submitRequest(.{ .remove = key });
                    } else {
                        browser.confirm = key;
                    }
                },
                .tab => {
                    if (state.finder == .windows) {
                        try state.enterApplications();
                    } else {
                        try state.enterWindows(navigator_operations);
                    }
                },
                .backspace => {
                    var query = state.query;
                    try query.delete();
                    try state.setQuery(history_reader, query);
                },
                .up => {
                    state.selected -|= 1;
                    keepSelectedVisible(state);
                },
                .down => {
                    if (state.selected + 1 < state.rows.count()) state.selected += 1;
                    keepSelectedVisible(state);
                },
                .enter => {
                    if (try state.acceptSelection(history_reader)) |action| return action;
                },
                .text => |text| {
                    if (text.len > text.bytes.len) return error.TextTooLong;
                    var query = state.query;
                    query.append(text.slice()) catch |err| switch (err) {
                        error.QueryTooLong => continue,
                        else => return err,
                    };
                    try state.setQuery(history_reader, query);
                },
                .edit => |edit| {
                    // Query is append-only, with the cursor at the end.
                    // Reject invalid deletion/overflow as one edit.
                    if (edit.delete_after != 0 or edit.delete_before > state.query.len) continue;
                    if (edit.commit.len > edit.commit.bytes.len or edit.preedit.len > edit.preedit.bytes.len) continue;
                    var query = state.query;
                    const end = query.len - edit.delete_before;
                    if (end < query.len and textContinuation(query.bytes[end])) continue;
                    if (edit.commit.len > query_capacity - end or edit.preedit.len > edit.preedit.bytes.len) continue;
                    if (!validText(edit.commit.slice()) or !validText(edit.preedit.slice())) continue;
                    if (!(edit.cursor_begin == -1 and edit.cursor_end == -1)) {
                        const valid = for ([_]i32{ edit.cursor_begin, edit.cursor_end }) |offset| {
                            if (offset < 0 or offset > edit.preedit.len or (offset < edit.preedit.len and textContinuation(edit.preedit.bytes[@intCast(offset)]))) break false;
                        } else true;
                        if (!valid) continue;
                    }
                    // Explicit IME deletion remains a scalar byte splice;
                    // ordinary Backspace uses the separate grapheme policy.
                    try query.replace(end, edit.commit.slice());
                    if (!std.mem.eql(u8, query.text(), state.query.text())) try state.setQuery(history_reader, query);
                    state.preedit = edit.preedit;
                    state.preedit_cursor = .{ edit.cursor_begin, edit.cursor_end };
                    state.query_from_ime = true;
                },
                .cancel_preedit => state.clearPreedit(),
                .hover => |row| {
                    if (visibleSelection(state, row, state.rows.count())) |selected| {
                        state.selected = selected;
                    }
                },
                .click => |row| {
                    const selected = visibleSelection(state, row, state.rows.count()) orelse continue;
                    const previous = state.selected;
                    state.selected = selected;
                    errdefer state.selected = previous;
                    if (try state.acceptSelection(history_reader)) |action| return action;
                },
                .scroll => |rows| scroll(state, state.rows.count(), rows),
                .redraw => {},
                .ignored => continue,
            }
            if (state.rows == .clipboard) {
                const browser = state.rows.clipboard;
                if (browser.confirm) |key| {
                    const current = browser.row(state.selected);
                    if (current == null or !key.same(current.?.entry.key)) browser.confirm = null;
                }
            }
            state.changed_since_draw = true;
        }
        if (state.rows == .clipboard) {
            const browser = state.rows.clipboard;
            if (browser.ready()) {
                if (browser.receive(clipTerm(state.query.text()))) {
                    if (browser.status == .restored) return .dismiss;
                    state.selected = 0;
                    state.first = 0;
                }
                state.changed_since_draw = true;
            }
            if (browser.retireExpired()) {
                state.selected = 0;
                state.first = 0;
                state.changed_since_draw = true;
            }
            browser.thumbnails(state.first, visible_row_capacity);
        }
        state.events_since_draw += events.count;
        if (events.more and state.events_since_draw < events_before_draw_capacity) return .wait;
        state.events_since_draw = 0;
        if (!state.changed_since_draw) return .wait;
        state.changed_since_draw = false;
        return .draw;
    }

    // zig-audit: acknowledge anytype
    // reason: Selection may open history through the caller's concrete history owner.
    fn acceptSelection(state: *State, history_reader: anytype) !?Action {
        if (state.finder == .windows) {
            // Zig layers exclusively own keyboard focus on both
            // compositors. Retire that role and fence its destruction
            // before requesting a physical toplevel focus transfer.
            const row = state.rows.row(state.selected) orelse return null;
            if (row != .window) return error.WindowRowExpected;
            return .{ .focus = row.window.window.stable_id };
        } else if (try state.selectApplicationRow(history_reader)) |index| {
            return .{ .launch = index };
        }
        return null;
    }

    // zig-audit: acknowledge anytype
    // reason: Only the notification route invokes the concrete notification reader.
    fn setQuery(state: *State, history_reader: anytype, query: Query) !void {
        const text = query.text();
        if (state.finder == .applications and (std.mem.eql(u8, text, "/clipboard") or std.mem.startsWith(u8, text, "/clipboard "))) {
            if (state.rows != .clipboard) {
                const browser = try state.allocator.create(Clipboard);
                browser.* = .{ .directory = state.clipboard_dir, .target = state.restore_target };
                state.publishRows(.{ .clipboard = browser }, query);
                browser.submitRequest(.list);
            } else {
                state.query = query;
                state.clearPreedit();
                state.query_from_ime = false;
                state.selected = 0;
                state.first = 0;
            }
            state.rows.clipboard.filter(clipTerm(text));
            return;
        }
        const rows = if (state.finder == .windows)
            try Rows.initWindows(state.applications, &state.window_snapshot, text)
        else if (text.len == 0 or text[0] != '/')
            try Rows.initApps(state.applications, text)
        else if (std.mem.eql(u8, text, "/apps"))
            try Rows.initApps(state.applications, "")
        else if (std.mem.startsWith(u8, text, "/apps "))
            try Rows.initApps(state.applications, text["/apps ".len..])
        else if (std.mem.eql(u8, text, "/notifications"))
            try Rows.initNotifications(state.allocator, history_reader)
        else
            Rows.initRoot(text[1..]);
        state.publishRows(rows, query);
    }

    fn clearPreedit(state: *State) void {
        state.preedit.len = 0;
        state.preedit_cursor = .{ -1, -1 };
    }

    fn publishRows(state: *State, rows: Rows, query: Query) void {
        state.rows.deinit(state.allocator);
        state.query = query;
        state.clearPreedit();
        state.query_from_ime = false;
        state.rows = rows;
        state.selected = 0;
        state.first = 0;
    }

    // zig-audit: acknowledge anytype
    // reason: Selecting a slash route reuses the caller's history contract.
    fn selectApplicationRow(state: *State, history_reader: anytype) !?usize {
        const selected = state.rows.row(state.selected) orelse return null;
        return switch (selected) {
            .table => |table| {
                var query: Query = .{};
                std.debug.assert(table != .root and table != .windows);
                try query.append("/");
                try query.append(tableName(table));
                if (table == .clipboard) try query.append(" ");
                try state.setQuery(history_reader, query);
                return null;
            },
            .app => |index| @intCast(index),
            .window => error.WindowRowUnexpected,
            .notification, .clipboard => null,
        };
    }

    fn enterApplications(state: *State) !void {
        const rows = try Rows.initApps(state.applications, "");
        state.publishRows(rows, .{});
        state.finder = .applications;
        // Retain the last discovery status for the existing frame contract;
        // only entering window mode performs a new observation.
        state.window_error = null;
        state.window_diagnostic = null;
    }

    // Only a switch into the window finder needs the full discovery snapshot on the stack.
    // zig-audit: acknowledge anytype
    // reason: The concrete discovery owner is the live backend or the deterministic transcript.
    noinline fn enterWindows(state: *State, operations: anytype) !void {
        var failure_name: ?[]const u8 = null;
        var diagnostic: ?navigator.FailureDiagnostic = null;
        const snapshot = navigator.load(
            operations,
            state.allocator,
            state.window_backend,
            state.self_pid,
            &diagnostic,
        ) catch |failure| blk: {
            if (failure == error.OutOfMemory or failure == error.Canceled) return failure;
            failure_name = @errorName(failure);
            break :blk navigator.Snapshot{};
        };
        const matches = try navigator.Matches.init(&snapshot, "");
        state.publishRows(.{ .windows = .{
            .applications = state.applications,
            .snapshot = &state.window_snapshot,
            .matches = matches,
        } }, .{});
        state.window_snapshot = snapshot;
        state.finder = .windows;
        state.window_error = failure_name;
        state.window_diagnostic = diagnostic;
        state.window_status = if (failure_name != null) .unavailable else if (snapshot.count == 0) .empty else .ready;
        if (!builtin.is_test) {
            if (failure_name) |name| {
                std.log.warn("wayspot window discovery failed: {s}", .{name});
            } else {
                std.log.info("window finder discovered {d} windows", .{snapshot.count});
            }
        }
    }
};

fn clipTerm(text: []const u8) []const u8 {
    return std.mem.trim(u8, text["/clipboard".len..], " ");
}

fn makeFrame(state: *const State) !Frame {
    const total = state.rows.count();
    var frame = Frame{
        .table = std.meta.activeTag(state.rows),
        .clipboard = if (state.rows == .clipboard) state.rows.clipboard else null,
        .query = state.query.text(),
        .preedit = state.preedit.slice(),
        .preedit_cursor = state.preedit_cursor,
        .query_from_ime = state.query_from_ime,
        .first = @min(state.first, total),
        .total_count = total,
        .window_status = state.window_status,
        .window_error = state.window_error,
        .window_diagnostic = if (state.window_diagnostic) |*details| details else null,
    };
    while (frame.first + frame.row_count < frame.total_count) {
        if (frame.row_count == visible_row_capacity) break;
        frame.rows[frame.row_count] = state.rows.row(frame.first + frame.row_count) orelse return error.PickerRowInvalid;
        frame.row_count += 1;
    }
    if (frame.row_count > 0) {
        if (state.selected < frame.first or state.selected - frame.first >= frame.row_count)
            return error.PickerSelectionInvalid;
        frame.selected_row = state.selected - frame.first;
    }
    return frame;
}

fn keepSelectedVisible(state: *State) void {
    if (state.selected < state.first) state.first = state.selected;
    if (state.selected >= state.first + visible_row_capacity) {
        state.first = state.selected - visible_row_capacity + 1;
    }
}

fn visibleSelection(state: *const State, row: usize, total: usize) ?usize {
    if (row >= visible_row_capacity or state.first + row >= total) return null;
    return state.first + row;
}

fn scroll(state: *State, total: usize, rows: i8) void {
    const max_first = total -| visible_row_capacity;
    state.first = if (rows < 0)
        state.first -| @as(usize, @intCast(-@as(i16, rows)))
    else
        @min(max_first, state.first +| @as(usize, @intCast(rows)));
    if (total == 0) {
        state.selected = 0;
    } else {
        const last_visible = @min(total - 1, state.first + visible_row_capacity - 1);
        state.selected = std.math.clamp(state.selected, state.first, last_visible);
    }
}

test "window rows expose workspace-local geometry identity without changing finder order" {
    var snapshot: navigator.Snapshot = .{};
    const workspace_two = try navigator.WorkspaceId.exact("2");
    const workspace_three = try navigator.WorkspaceId.exact("3");
    const base = navigator.Window{
        .stable_id = try navigator.StableId.exact("right"),
        .app_id = try navigator.AppId.display("kitty"),
        .title = try navigator.Title.display("~"),
        .workspace_id = workspace_two,
        .monitor_id = null,
        .geometry = .{ .x = 200, .y = 0, .width = 100, .height = 100 },
        .viewport = .visible,
        .edges = .{},
        .presentation = .presented,
        .focus_rank = 0,
        .active = true,
        .floating = false,
        .fullscreen = false,
    };
    snapshot.windows[0] = base;
    snapshot.windows[1] = base;
    snapshot.windows[1].stable_id = try navigator.StableId.exact("left");
    snapshot.windows[1].geometry.x = 0;
    snapshot.windows[1].focus_rank = 1;
    snapshot.windows[1].active = false;
    snapshot.windows[2] = base;
    snapshot.windows[2].stable_id = try navigator.StableId.exact("other");
    snapshot.windows[2].workspace_id = workspace_three;
    snapshot.windows[2].geometry.x = 50;
    snapshot.windows[2].focus_rank = 2;
    snapshot.windows[2].active = false;
    snapshot.count = 3;

    const applications = [_]apps.App{testAppId("kitty.desktop", "kitty")};
    const rows = try Rows.initWindows(&applications, &snapshot, "");
    try std.testing.expectEqualStrings("right", rows.row(0).?.window.window.stable_id.slice());
    try std.testing.expectEqual(
        navigator.WorkspacePosition{ .ordinal = 2, .total = 2 },
        rows.row(0).?.window.workspace_position.?,
    );
    try std.testing.expectEqualStrings("left", rows.row(1).?.window.window.stable_id.slice());
    try std.testing.expectEqual(
        navigator.WorkspacePosition{ .ordinal = 1, .total = 2 },
        rows.row(1).?.window.workspace_position.?,
    );
    try std.testing.expectEqual(
        navigator.WorkspacePosition{ .ordinal = 1, .total = 1 },
        rows.row(2).?.window.workspace_position.?,
    );
}

test "window app identity reuses only one exact desktop id" {
    const applications = [_]apps.App{
        testAppId("kitty.desktop", "kitty"),
        testAppId("zen.desktop", "Zen Browser"),
        testAppId("org.kde.dolphin.desktop", "Dolphin"),
    };
    try std.testing.expectEqual(@as(?u16, 0), windowApplication(&applications, "kitty"));
    try std.testing.expectEqual(@as(?u16, 1), windowApplication(&applications, "ZEN"));
    try std.testing.expectEqual(@as(?u16, 2), windowApplication(&applications, "org.kde.dolphin"));
    try std.testing.expectEqual(@as(?u16, null), windowApplication(&applications, "dolphin"));
}

test "ambiguous window app identity refuses to guess an icon" {
    const applications = [_]apps.App{
        testAppId("kitty", "Kitty One"),
        testAppId("kitty.desktop", "Kitty Two"),
    };
    try std.testing.expectEqual(@as(?u16, null), windowApplication(&applications, "kitty"));
}

test "query accepts its exact bound and rejects the next byte without mutation" {
    var query: Query = .{};
    const input: [query_capacity]u8 = @splat('a');
    try query.append(&input);
    try std.testing.expectError(error.QueryTooLong, query.append("b"));
    try std.testing.expectEqual(query_capacity, query.len);
    try std.testing.expectEqual(@as(u8, 0), query.bytes[query_capacity]);
}

test "query rejects invalid UTF-8 without mutation" {
    var query: Query = .{};
    try query.append("valid");
    try std.testing.expectError(error.InvalidText, query.append("\xff"));
    try std.testing.expectEqualStrings("valid", query.text());
}

test "text event owns its exact bound" {
    const input: [query_capacity]u8 = @splat('a');
    const text = try Text.init(&input);
    try std.testing.expectEqualSlices(u8, &input, text.slice());
    try std.testing.expectError(error.TextTooLong, Text.init(&(input ++ [_]u8{'b'})));
}

test "backspace removes one extended grapheme and maintains termination" {
    var query: Query = .{};
    try query.append("aλe\xcc\x81👩🏽‍💻");
    try query.delete();
    try std.testing.expectEqualStrings("aλe\xcc\x81", query.text());
    try query.delete();
    try std.testing.expectEqualStrings("aλ", query.text());
    try query.delete();
    try std.testing.expectEqualStrings("a", query.text());
    try query.delete();
    try query.delete();
    try std.testing.expectEqualStrings("", query.text());
}

test "viewport follows keys and wheel without exceeding results" {
    var state: State = .{
        .allocator = std.testing.allocator,
        .applications = &.{},
    };
    state.selected = visible_row_capacity;
    keepSelectedVisible(&state);
    try std.testing.expectEqual(@as(usize, 1), state.first);
    scroll(&state, 40, 3);
    try std.testing.expectEqual(@as(usize, 4), state.first);
    try std.testing.expectEqual(@as(usize, visible_row_capacity), state.selected);
    scroll(&state, 2, 3);
    try std.testing.expectEqual(@as(usize, 0), state.first);
    try std.testing.expectEqual(@as(usize, 1), state.selected);
}

test "apps rows borrow one app slice and return only checked indexes" {
    const applications = [_]apps.App{
        testApp("Zulu", null, null),
        testApp("Alpha", null, null),
    };
    const rows = try Rows.initApps(&applications, "");
    try std.testing.expect(rows == .apps);
    try std.testing.expect(rows.apps.applications.ptr == &applications);
    try std.testing.expectEqual(@as(usize, 2), rows.count());
    try std.testing.expectEqual(Row{ .app = 1 }, rows.row(0).?);
    try std.testing.expectEqual(Row{ .app = 0 }, rows.row(1).?);
    try std.testing.expectEqual(@as(?Row, null), rows.row(2));
    try std.testing.expectEqual(@sizeOf(u16), @sizeOf(@FieldType(Row, "app")));
}

test "failed rows transition preserves query rows and selection" {
    const applications = [_]apps.App{testApp("Alpha", null, null)};
    var state: State = .{
        .allocator = std.testing.allocator,
        .applications = &applications,
        .rows = try Rows.initApps(&applications, ""),
        .selected = 0,
        .first = 0,
    };
    const before_rows = state.rows;
    var invalid: Query = .{};
    invalid.bytes[0] = 0xff;
    invalid.len = 1;
    var history_reader: TestHistoryReader = .{};
    try std.testing.expectError(
        error.InvalidText,
        state.setQuery(&history_reader, invalid),
    );
    try std.testing.expectEqualStrings("", state.query.text());
    try std.testing.expectEqual(before_rows.apps.applications.ptr, state.rows.apps.applications.ptr);
    try std.testing.expectEqual(before_rows.apps.matches.count, state.rows.apps.matches.count);
    try std.testing.expectEqual(@as(usize, 0), state.selected);
    try std.testing.expectEqual(@as(usize, 0), state.first);
}

test "root rows are static ordered and prefix filtered" {
    const root = Rows.initRoot("");
    try std.testing.expectEqual(@as(usize, 3), root.count());
    try std.testing.expectEqual(Row{ .table = .clipboard }, root.row(2).?);
    try std.testing.expectEqual(Row{ .table = .apps }, root.row(0).?);
    try std.testing.expectEqual(Row{ .table = .notifications }, root.row(1).?);
    const apps_root = Rows.initRoot("AP");
    try std.testing.expectEqual(@as(usize, 1), apps_root.count());
    try std.testing.expectEqual(Row{ .table = .apps }, apps_root.row(0).?);
    try std.testing.expectEqual(@as(usize, 0), Rows.initRoot("unknown").count());
    try std.testing.expectEqualStrings("apps", tableName(.apps));
    try std.testing.expectEqualStrings("notifications", tableName(.notifications));
    try std.testing.expectEqual(@as(usize, 0), Rows.initRoot("apps/extra").count());
}

test "notification rows borrow retained records newest first" {
    const history = try std.testing.allocator.create(notification.History);
    history.* = notification.parse(
        std.testing.allocator,
        "{\"received_unix_seconds\":1,\"history_id\":1,\"app_name\":\"old\",\"summary\":\"one\",\"body\":\"a\"}\n" ++
            "{\"received_unix_seconds\":2,\"history_id\":2,\"app_name\":\"new\",\"summary\":\"two\",\"body\":\"b\"}\n",
        2,
    ) catch |err| {
        std.testing.allocator.destroy(history);
        return err;
    };
    var rows = Rows{ .notifications = history };
    defer rows.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(usize, 2), rows.count());
    const newest = rows.row(0).?.notification;
    const oldest = rows.row(1).?.notification;
    try std.testing.expectEqualStrings("new", newest.app_name);
    try std.testing.expectEqualStrings("old", oldest.app_name);
    try std.testing.expect(newest == &rows.notifications.records[1].?);
}

test "route construction is lazy and history failure is atomic" {
    const applications = [_]apps.App{testApp("Alpha", null, null)};
    var state: State = .{
        .allocator = std.testing.allocator,
        .applications = &applications,
        .rows = try Rows.initApps(&applications, ""),
    };
    defer state.rows.deinit(std.testing.allocator);
    var history_reader: TestHistoryReader = .{};

    var query: Query = .{};
    try query.append("/");
    try state.setQuery(&history_reader, query);
    try std.testing.expect(state.rows == .root);
    try std.testing.expectEqual(@as(usize, 0), history_reader.reads);

    query = .{};
    try query.append("/apps alp");
    try state.setQuery(&history_reader, query);
    try std.testing.expect(state.rows == .apps);
    try std.testing.expectEqual(@as(usize, 1), state.rows.count());
    try std.testing.expectEqual(Row{ .app = 0 }, state.rows.row(0).?);
    try std.testing.expectEqual(@as(usize, 0), history_reader.reads);

    query = .{};
    try query.append("/notifications");
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    state.allocator = failing.allocator();
    try std.testing.expectError(error.OutOfMemory, state.setQuery(&history_reader, query));
    try std.testing.expectEqual(0, history_reader.reads);
    try std.testing.expect(state.rows == .apps);
    try std.testing.expectEqualStrings("/apps alp", state.query.text());

    state.allocator = std.testing.allocator;
    history_reader.failure = error.HistoryOpenFailed;
    try std.testing.expectError(
        error.HistoryOpenFailed,
        state.setQuery(&history_reader, query),
    );
    try std.testing.expect(state.rows == .apps);
    try std.testing.expectEqualStrings("/apps alp", state.query.text());
    try std.testing.expectEqual(@as(usize, 1), history_reader.reads);
}

test "generated route edits remain bounded and own one rows value" {
    if (builtin.fuzz) {
        try std.testing.fuzz({}, fuzzRoutes, .{});
        return;
    }
    var baseline = std.testing.Smith{ .in = "" };
    try fuzzRoutes({}, &baseline);
}

fn fuzzRoutes(_: void, smith: *std.testing.Smith) !void {
    const applications = [_]apps.App{testApp("Alpha", null, null)};
    var state: State = .{
        .allocator = std.testing.allocator,
        .applications = &applications,
        .rows = try Rows.initApps(&applications, ""),
    };
    defer state.rows.deinit(std.testing.allocator);
    var history_reader: TestHistoryReader = .{};
    const edits = [_][]const u8{
        "", "/", "/a", "/apps", "/apps alpha", "/n", "/notifications", "/c", "/clipboard", "/clipboard test", "/unknown", "alpha",
    };
    const count = smith.valueRangeAtMost(u8, 1, 32);
    for (0..count) |_| {
        const text = edits[smith.valueRangeLessThan(u8, 0, edits.len)];
        var query: Query = .{};
        try query.append(text);
        try state.setQuery(&history_reader, query);
        const total = state.rows.count();
        try std.testing.expect(total <= notification.record_capacity);
        if (total == 0) continue;

        state.selected = smith.valueRangeLessThan(u16, 0, @intCast(total));
        const selected = state.rows.row(state.selected).?;
        const before = std.meta.activeTag(state.rows);
        const result = try state.selectApplicationRow(&history_reader);
        switch (selected) {
            .table => |table| {
                try std.testing.expectEqual(@as(?usize, null), result);
                try std.testing.expectEqual(table, std.meta.activeTag(state.rows));
            },
            .app => |index| try std.testing.expectEqual(@as(?usize, index), result),
            .window => return error.UnexpectedWindowRow,
            .notification, .clipboard => {
                try std.testing.expectEqual(@as(?usize, null), result);
                try std.testing.expectEqual(before, std.meta.activeTag(state.rows));
            },
        }
    }
}

test "generated query bytes are accepted or rejected without mutation" {
    if (builtin.fuzz) {
        try std.testing.fuzz({}, fuzzQuery, .{});
        return;
    }
    var baseline = std.testing.Smith{ .in = "" };
    try fuzzQuery({}, &baseline);
}

fn fuzzQuery(_: void, smith: *std.testing.Smith) !void {
    var input: [query_capacity + 1]u8 = undefined;
    const bytes = input[0..smith.slice(&input)];
    var query: Query = .{};
    query.append(bytes) catch {
        try std.testing.expectEqual(@as(usize, 0), query.len);
        try std.testing.expectEqual(@as(u8, 0), query.bytes[0]);
        return;
    };
    try std.testing.expect(bytes.len <= query_capacity);
    try std.testing.expect(std.unicode.utf8ValidateSlice(bytes));
    try std.testing.expectEqualSlices(u8, bytes, query.text());
}

const TestHistoryReader = struct {
    reads: usize = 0,
    failure: ?notification.Error = null,

    fn readHistory(reader: *TestHistoryReader) !notification.History {
        reader.reads += 1;
        if (reader.failure) |failure| return failure;
        return .{};
    }
};

fn testApp(name: []const u8, generic_name: ?[]const u8, keywords: ?[]const u8) apps.App {
    var app = testAppId("test.desktop", name);
    app.generic_name = generic_name;
    app.keywords = keywords;
    return app;
}

fn testAppId(id: []const u8, name: []const u8) apps.App {
    return .{
        .storage = &.{},
        .id = id,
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

test "IME edits update the append-only query atomically and keep preedit out of matching" {
    const History = struct {
        /// Supplies an empty history to this editor-only fixture.
        pub fn readHistory(_: @This()) !notification.History {
            return .{};
        }
    };
    var state: State = .{ .allocator = std.testing.allocator, .applications = &.{} };
    defer state.deinit();
    try state.begin();
    const nav = navigator.CommandRunner{ .io = std.testing.io, .environ_map = null };
    var events: Events = .{};
    events.count = 1;
    events.items[0] = .{ .text = try Text.init("aé") };
    try std.testing.expectEqual(Action.draw, try state.advance(History{}, nav, &events));
    events.items[0] = .{ .edit = .{ .commit = try Text.init("漢"), .preedit = try Text.init("字"), .delete_before = 1, .delete_after = 0 } };
    try std.testing.expectEqual(Action.wait, try state.advance(History{}, nav, &events));
    try std.testing.expectEqualStrings("aé", (try state.frame()).query);
    events.items[0].edit.delete_before = 2;
    events.items[0].edit.cursor_begin = 3;
    events.items[0].edit.cursor_end = 3;
    try std.testing.expectEqual(Action.draw, try state.advance(History{}, nav, &events));
    const frame = try state.frame();
    try std.testing.expectEqualStrings("a漢", frame.query);
    try std.testing.expectEqualStrings("字", frame.preedit);
    try std.testing.expectEqual([2]i32{ 3, 3 }, frame.preedit_cursor);
    try std.testing.expect(frame.query_from_ime);
    events.items[0] = .cancel_preedit;
    try std.testing.expectEqual(Action.draw, try state.advance(History{}, nav, &events));
    try std.testing.expectEqualStrings("a漢", (try state.frame()).query);
    try std.testing.expectEqualStrings("", (try state.frame()).preedit);
    try std.testing.expectEqual([2]i32{ -1, -1 }, (try state.frame()).preedit_cursor);
}

test "picker query overflow refuses only the excess edit" {
    const applications = [_]apps.App{testApp("Alpha", null, null)};
    var state: State = .{ .allocator = std.testing.allocator, .applications = &applications };
    defer state.deinit();
    try state.begin();
    var history: TestHistoryReader = .{};
    const nav = navigator.CommandRunner{ .io = std.testing.io, .environ_map = null };
    const full: [query_capacity]u8 = @splat('a');
    var events: Events = .{ .count = 1 };
    events.items[0] = .{ .text = try Text.init(&full) };
    try std.testing.expectEqual(Action.draw, try state.advance(&history, nav, &events));
    events.items[0] = .{ .text = try Text.init("b") };
    try std.testing.expectEqual(Action.wait, try state.advance(&history, nav, &events));
    try std.testing.expectEqualStrings(&full, state.query.text());
    events.items[0] = .backspace;
    try std.testing.expectEqual(Action.draw, try state.advance(&history, nav, &events));
    try std.testing.expectEqualStrings(full[0 .. full.len - 1], state.query.text());
    try std.testing.expectEqual(@as(usize, 0), history.reads);
}

const DiscoveryFailure = struct {
    failure: error{ OutOfMemory, Canceled },
    calls: usize = 0,

    /// Refuses the exact discovery request without spawning a process.
    pub fn run(self: *DiscoveryFailure, _: std.mem.Allocator, argv: []const []const u8, max_stdout: usize) !navigator.ProcessResult {
        self.calls += 1;
        try std.testing.expectEqual(@as(usize, 3), argv.len);
        try std.testing.expectEqualStrings("hyprctl", argv[0]);
        try std.testing.expectEqualStrings("-j", argv[1]);
        try std.testing.expectEqualStrings("clients", argv[2]);
        try std.testing.expectEqual(@as(usize, 256 * 1024), max_stdout);
        return self.failure;
    }
};

fn failedFinderTransition(failure: error{ OutOfMemory, Canceled }) !void {
    const applications = [_]apps.App{ testApp("Alpha", null, null), testApp("Alpine", null, null) };
    var state: State = .{
        .allocator = std.testing.allocator,
        .applications = &applications,
        .window_backend = .hyprland,
    };
    defer state.deinit();
    try state.begin();
    var history: TestHistoryReader = .{};
    var query: Query = .{};
    try query.append("Al");
    try state.setQuery(&history, query);
    state.selected = 1;
    state.preedit = try Text.init("λ");
    state.preedit_cursor = .{ 2, 2 };
    var nav: DiscoveryFailure = .{ .failure = failure };
    var events: Events = .{ .count = 1 };
    events.items[0] = .tab;
    try std.testing.expectError(failure, state.advance(&history, &nav, &events));
    try std.testing.expectEqual(Finder.applications, state.finder);
    try std.testing.expectEqual(Table.apps, std.meta.activeTag(state.rows));
    try std.testing.expectEqualStrings("Al", state.query.text());
    try std.testing.expectEqualStrings("λ", state.preedit.slice());
    try std.testing.expectEqual([2]i32{ 2, 2 }, state.preedit_cursor);
    try std.testing.expectEqual(@as(usize, 1), state.selected);
    try std.testing.expectEqual(@as(usize, 2), state.rows.count());
    try std.testing.expectEqual(@as(usize, 1), nav.calls);
    try std.testing.expectEqual(@as(usize, 0), history.reads);
}

test "finder allocation failure preserves the previous complete model" {
    try failedFinderTransition(error.OutOfMemory);
}

test "finder cancellation does not publish an unavailable window table" {
    try failedFinderTransition(error.Canceled);
}

test "truncated window application identity cannot borrow a different desktop icon" {
    const a = std.testing.allocator;
    const original: [193]u8 = @splat('a');
    const prefix: [189]u8 = @splat('a');
    const label = prefix ++ "…";
    const desktop_id = label ++ ".desktop";
    const payload = try std.fmt.allocPrint(a, "[{{\"address\":\"0x1\",\"class\":\"{s}\",\"title\":\"Example\",\"mapped\":true,\"at\":[0,0],\"size\":[100,100],\"workspace\":{{\"id\":1}},\"monitor\":0,\"floating\":false,\"fullscreen\":0}}]", .{&original});
    defer a.free(payload);
    const snapshot = try navigator.parseDesktop(a, payload, 99);
    const applications = [_]apps.App{testAppId(desktop_id, "Wrong application")};
    const rows = try Rows.initWindows(&applications, &snapshot, "");
    const row = rows.row(0).?.window;
    try std.testing.expectEqualStrings(label, row.window.app_id.slice());
    try std.testing.expectEqual(@as(?u16, null), row.app_index);
}

test "failed history click preserves the previous route and selection" {
    const applications = [_]apps.App{testApp("Alpha", null, null)};
    var state: State = .{ .allocator = std.testing.allocator, .applications = &applications };
    defer state.deinit();
    try state.begin();
    var history: TestHistoryReader = .{};
    const nav = navigator.CommandRunner{ .io = std.testing.io, .environ_map = null };
    var events: Events = .{ .count = 1 };
    events.items[0] = .{ .text = try Text.init("/") };
    try std.testing.expectEqual(Action.draw, try state.advance(&history, nav, &events));
    history.failure = error.HistoryOpenFailed;
    state.preedit = try Text.init("λ");
    state.preedit_cursor = .{ 2, 2 };
    events.items[0] = .{ .click = 1 };
    try std.testing.expectError(error.HistoryOpenFailed, state.advance(&history, nav, &events));
    const frame = try state.frame();
    try std.testing.expectEqual(Table.root, frame.table);
    try std.testing.expectEqualStrings("/", frame.query);
    try std.testing.expectEqualStrings("λ", frame.preedit);
    try std.testing.expectEqual(@as(usize, 0), frame.selected_row);
    try std.testing.expectEqual(root_rows.len, frame.row_count);
    try std.testing.expectEqual(@as(usize, 1), history.reads);
}

test "picker query and IME refuse embedded NUL without changing the prior text" {
    var state: State = .{ .allocator = std.testing.allocator, .applications = &.{} };
    defer state.deinit();
    try state.begin();
    var history: TestHistoryReader = .{};
    const nav = navigator.CommandRunner{ .io = std.testing.io, .environ_map = null };
    var events: Events = .{ .count = 1 };
    events.items[0] = .{ .text = try Text.init("a") };
    try std.testing.expectEqual(Action.draw, try state.advance(&history, nav, &events));
    events.items[0] = .{ .text = try Text.init("b\x00c") };
    try std.testing.expectError(error.InvalidText, state.advance(&history, nav, &events));
    try std.testing.expectEqualStrings("a", state.query.text());
    events.items[0] = .{ .edit = .{
        .commit = try Text.init("b\x00c"),
        .preedit = try Text.init(""),
        .delete_before = 0,
        .delete_after = 0,
    } };
    try std.testing.expectEqual(Action.wait, try state.advance(&history, nav, &events));
    try std.testing.expectEqualStrings("a", state.query.text());
    try std.testing.expectEqual(@as(usize, 0), history.reads);
}

test "picker frame refuses invalid row or selection before publication" {
    const applications = [_]apps.App{testApp("Alpha", null, null)};
    var state: State = .{ .allocator = std.testing.allocator, .applications = &applications };
    defer state.deinit();
    try state.begin();
    state.selected = 1;
    try std.testing.expectError(error.PickerSelectionInvalid, state.frame());
    state.selected = 0;
    state.rows.apps.matches.indexes[0] = 1;
    try std.testing.expectError(error.PickerRowInvalid, state.frame());
    state.rows.apps.matches.indexes[0] = 0;
    const frame = try state.frame();
    try std.testing.expectEqual(Row{ .app = 0 }, frame.rows[0]);
    var history: TestHistoryReader = .{};
    const nav = navigator.CommandRunner{ .io = std.testing.io, .environ_map = null };
    const events: Events = .{ .count = event_capacity + 1 };
    try std.testing.expectError(error.PickerEventLimit, state.advance(&history, nav, &events));
}

test "actual query keeps grapheme backspace and IME scalar transaction distinct" {
    var state: State = .{ .allocator = std.testing.allocator, .applications = &.{} };
    defer state.deinit();
    try state.begin();
    var history: TestHistoryReader = .{};
    const nav = navigator.CommandRunner{ .io = std.testing.io, .environ_map = null };
    var events: Events = .{ .count = 1 };
    events.items[0] = .{ .text = try Text.init("ae\xcc\x81👩‍💻") };
    try std.testing.expectEqual(Action.draw, try state.advance(&history, nav, &events));
    events.items[0] = .backspace;
    try std.testing.expectEqual(Action.draw, try state.advance(&history, nav, &events));
    try std.testing.expectEqualStrings("ae\xcc\x81", (try state.frame()).query);
    events.items[0] = .{ .edit = .{ .commit = try Text.init(""), .preedit = try Text.init("漢"), .delete_before = 2, .delete_after = 0, .cursor_begin = 3, .cursor_end = 3 } };
    try std.testing.expectEqual(Action.draw, try state.advance(&history, nav, &events));
    const frame = try state.frame();
    try std.testing.expectEqualStrings("ae", frame.query);
    try std.testing.expectEqualStrings("漢", frame.preedit);
    try std.testing.expectEqual(@as(usize, 0), history.reads);
}

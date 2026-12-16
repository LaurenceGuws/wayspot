//! Strict native operation transcript and deterministic picker simulations.

const std = @import("std");
const builtin = @import("builtin");
const apps = @import("../apps/catalog.zig");
const notification = @import("../notifications/history.zig");
const navigator = @import("navigator.zig");
const picker = @import("root.zig");

const step_capacity = 32;

const Result = enum { ok, fail };

const Wait = union(enum) {
    event: picker.Event,
    events: struct {
        items: []const picker.Event,
        more: bool = false,
    },
    fail,
};

const ExpectedWindowRow = struct {
    stable_id: []const u8,
    app_index: ?u16 = null,
};

const Draw = struct {
    table: picker.Table = .apps,
    query: []const u8,
    rows: ExpectedRows = .none,
    selected_row: usize = 0,
    first: usize = 0,
    total_count: ?usize = null,
    preedit: []const u8 = "",
    preedit_cursor: [2]i32 = .{ -1, -1 },
    query_from_ime: bool = false,
    window_status: picker.WindowStatus = .dormant,
    window_error: ?[]const u8 = null,
    window_diagnostic: ?struct { code: []const u8, message: []const u8 } = null,
    result: Result = .ok,
};

const ExpectedRows = union(enum) {
    none,
    root: []const picker.Table,
    apps: []const u16,
    windows: []const ExpectedWindowRow,
    notifications: []const NotificationRow,

    fn count(rows: ExpectedRows) usize {
        return switch (rows) {
            .none => 0,
            inline else => |items| items.len,
        };
    }
};

const NotificationRow = struct {
    app_name: []const u8,
    summary: []const u8,
    body: []const u8,
};

const HistoryRead = enum {
    empty,
    stored,
    corrupt,
    permission,
    allocation,
};

const NavigatorDiscovery = struct {
    bytes: []const u8 = navigator_desktop_fixture,
    result: Result = .ok,
};

const NavigatorFocus = struct {
    stable_id: []const u8,
    bytes: []const u8 = "ok\n",
    result: Result = .ok,
};

const NavigatorFocusObservation = struct {
    bytes: []const u8 = "{\"address\":\"0x3\"}",
    result: Result = .ok,
};

const Step = union(enum) {
    init: Result,
    create: Result,
    wait: Wait,
    draw: Draw,
    read_history: HistoryRead,
    navigator_discovery: NavigatorDiscovery,
    navigator_focus: NavigatorFocus,
    navigator_focus_observation: NavigatorFocusObservation,
    destroy,
    sync: Result,
    quit,
};

const Transcript = struct {
    steps: []const Step,
    applications: []const apps.App,
    backend: ?navigator.Backend = .hyprland,
    retained: ?notification.History = null,
    history_reads: usize = 0,
    index: usize = 0,
    mismatch: bool = false,

    /// Consumes exactly one display acquisition result.
    pub fn init(transcript: *Transcript) !void {
        const result = switch (transcript.next() orelse return transcript.reject()) {
            .init => |result| result,
            else => return transcript.reject(),
        };
        if (result == .fail) return error.SimInitFailed;
    }

    /// Consumes exactly one surface acquisition result.
    pub fn create(transcript: *Transcript) !void {
        const result = switch (transcript.next() orelse return transcript.reject()) {
            .create => |result| result,
            else => return transcript.reject(),
        };
        if (result == .fail) return error.SimCreateFailed;
    }

    /// Consumes the next bounded event batch or expected read error.
    pub fn read(transcript: *Transcript) !picker.Events {
        const result = switch (transcript.next() orelse return transcript.reject()) {
            .wait => |wait_result| switch (wait_result) {
                .event => |event| {
                    var events: picker.Events = .{};
                    events.items[0] = event;
                    events.count = 1;
                    return events;
                },
                .events => |events| events,
                .fail => return error.SimWaitFailed,
            },
            else => return transcript.reject(),
        };
        if (result.items.len == 0 or result.items.len > picker.event_capacity) {
            return transcript.reject();
        }
        var events: picker.Events = .{};
        @memcpy(events.items[0..result.items.len], result.items);
        events.count = result.items.len;
        events.more = result.more;
        return events;
    }

    /// Checks the full declared frame projection before returning its expected result.
    pub fn draw(transcript: *Transcript, frame: *const picker.Frame) !void {
        const expected = switch (transcript.next() orelse return transcript.reject()) {
            .draw => |expected_draw| expected_draw,
            else => return transcript.reject(),
        };
        if (expected.table != frame.table) return transcript.reject();
        if (!std.mem.eql(u8, expected.query, frame.query)) return transcript.reject();
        if (!std.mem.eql(u8, expected.preedit, frame.preedit) or
            !std.mem.eql(i32, &expected.preedit_cursor, &frame.preedit_cursor) or
            expected.query_from_ime != frame.query_from_ime) return transcript.reject();
        if (frame.row_count > frame.rows.len or
            frame.first != expected.first or
            frame.total_count != (expected.total_count orelse expected.rows.count()) or
            frame.first > frame.total_count or frame.row_count > frame.total_count - frame.first)
            return transcript.reject();
        switch (expected.rows) {
            .none => if (frame.row_count != 0) return transcript.reject(),
            .root => |tables| try transcript.expectTables(frame, tables),
            .apps => |indexes| try transcript.expectApps(frame, indexes),
            .windows => |windows| try transcript.expectWindows(frame, windows),
            .notifications => |records| expectNotifications(frame, records) catch return transcript.reject(),
        }
        if (expected.selected_row != frame.selected_row) {
            return transcript.reject();
        }
        if (frame.window_status != expected.window_status or
            (frame.window_error == null) != (expected.window_error == null)) return transcript.reject();
        if (frame.window_error) |reason| {
            if (!std.mem.eql(u8, reason, expected.window_error.?)) return transcript.reject();
        }
        if ((frame.window_diagnostic == null) != (expected.window_diagnostic == null)) return transcript.reject();
        if (frame.window_diagnostic) |details| {
            const wanted = expected.window_diagnostic.?;
            if (!std.mem.eql(u8, details.code.slice(), wanted.code) or
                !std.mem.eql(u8, details.message.slice(), wanted.message)) return transcript.reject();
        }
        if (expected.result == .fail) return error.SimDrawFailed;
    }

    fn expectTables(transcript: *Transcript, frame: *const picker.Frame, tables: []const picker.Table) !void {
        if (tables.len != frame.row_count) return transcript.reject();
        for (frame.rowSlice(), tables) |row, table| switch (row) {
            .table => |actual| if (actual != table) return transcript.reject(),
            else => return transcript.reject(),
        };
    }

    fn expectApps(transcript: *Transcript, frame: *const picker.Frame, indexes: []const u16) !void {
        if (indexes.len != frame.row_count) return transcript.reject();
        for (frame.rowSlice(), indexes) |row, expected| switch (row) {
            .app => |actual| {
                if (actual != expected) return transcript.reject();
                if (actual >= transcript.applications.len) return transcript.reject();
            },
            else => return transcript.reject(),
        };
    }

    fn expectWindows(
        transcript: *Transcript,
        frame: *const picker.Frame,
        windows: []const ExpectedWindowRow,
    ) !void {
        if (windows.len != frame.row_count) return transcript.reject();
        for (frame.rowSlice(), windows) |row, expected| switch (row) {
            .window => |actual| {
                if (!std.mem.eql(u8, actual.window.stable_id.slice(), expected.stable_id)) {
                    return transcript.reject();
                }
                if (actual.app_index != expected.app_index) return transcript.reject();
                if (actual.app_index) |index| {
                    if (index >= transcript.applications.len) return transcript.reject();
                }
            },
            else => return transcript.reject(),
        };
    }

    /// Checks exact compositor command arguments and returns the declared subprocess result.
    pub fn run(
        transcript: *Transcript,
        allocator: std.mem.Allocator,
        argv: []const []const u8,
        max_stdout: usize,
    ) !navigator.ProcessResult {
        if (argv.len < 3) return transcript.reject();
        if (transcript.backend == .snowman) return transcript.snowmanRun(allocator, argv, max_stdout);
        if (!std.mem.eql(u8, argv[0], "hyprctl") or transcript.backend != .hyprland) return transcript.reject();
        const step = transcript.next() orelse return transcript.reject();
        const Selected = struct { bytes: []const u8, result: Result };
        const selected: Selected = if (argv.len == 3 and std.mem.eql(u8, argv[1], "-j") and
            std.mem.eql(u8, argv[2], "clients") and max_stdout == 256 * 1024)
            switch (step) {
                .navigator_discovery => |discovery| .{ .bytes = discovery.bytes, .result = discovery.result },
                else => return transcript.reject(),
            }
        else if (argv.len == 3 and std.mem.eql(u8, argv[1], "dispatch") and max_stdout == 64 * 1024)
            switch (step) {
                .navigator_focus => |focus| blk: {
                    var expected_buffer: [136]u8 = undefined;
                    const expected = try std.fmt.bufPrint(&expected_buffer, "hl.dsp.focus({{ window = \"address:{s}\" }})", .{focus.stable_id});
                    if (!std.mem.eql(u8, argv[2], expected)) return transcript.reject();
                    break :blk .{ .bytes = focus.bytes, .result = focus.result };
                },
                else => return transcript.reject(),
            }
        else if (argv.len == 3 and std.mem.eql(u8, argv[1], "-j") and
            std.mem.eql(u8, argv[2], "activewindow") and max_stdout == 64 * 1024)
            switch (step) {
                .navigator_focus_observation => |observation| .{ .bytes = observation.bytes, .result = observation.result },
                else => return transcript.reject(),
            }
        else
            return transcript.reject();
        const stdout = try allocator.dupe(u8, selected.bytes);
        errdefer allocator.free(stdout);
        return .{
            .stdout = stdout,
            .stderr = try allocator.dupe(u8, ""),
            .succeeded = selected.result == .ok,
        };
    }

    fn snowmanRun(transcript: *Transcript, allocator: std.mem.Allocator, argv: []const []const u8, max_stdout: usize) !navigator.ProcessResult {
        if (!std.mem.eql(u8, argv[0], "snowman") or max_stdout != 64 * 1024) return transcript.reject();
        const step = transcript.next() orelse return transcript.reject();
        const reply = switch (step) {
            .navigator_discovery => |value| blk: {
                if (argv.len != 4 or !std.mem.eql(u8, argv[1], "desktop") or !std.mem.eql(u8, argv[2], "get") or !std.mem.eql(u8, argv[3], "--mapped")) return transcript.reject();
                break :blk value;
            },
            .navigator_focus => |value| blk: {
                if (argv.len != 6 or !std.mem.eql(u8, argv[1], "window") or !std.mem.eql(u8, argv[2], "focus") or !std.mem.eql(u8, argv[3], value.stable_id) or
                    !std.mem.eql(u8, argv[4], "--expect-incarnation") or !std.mem.eql(u8, argv[5], snowman_incarnation)) return transcript.reject();
                break :blk NavigatorDiscovery{ .bytes = value.bytes, .result = value.result };
            },
            else => return transcript.reject(),
        };
        const stdout = try allocator.dupe(u8, if (reply.result == .ok) reply.bytes else "");
        errdefer allocator.free(stdout);
        return .{ .stdout = stdout, .stderr = try allocator.dupe(u8, if (reply.result == .ok) "" else reply.bytes), .succeeded = reply.result == .ok };
    }

    /// Transfers retained history once, or returns the declared read result.
    pub fn readHistory(transcript: *Transcript) !notification.History {
        transcript.history_reads += 1;
        return switch (transcript.next() orelse return transcript.reject()) {
            .read_history => |result| switch (result) {
                .empty => .{},
                .stored => blk: {
                    const retained = transcript.retained orelse return transcript.reject();
                    transcript.retained = null;
                    break :blk retained;
                },
                .corrupt => error.HistoryCorrupt,
                .permission => error.HistoryOpenFailed,
                .allocation => error.OutOfMemory,
            },
            else => transcript.reject(),
        };
    }

    /// Records surface retirement even if an earlier operation failed.
    pub fn destroy(transcript: *Transcript) void {
        transcript.consume(.destroy);
    }

    /// Consumes retirement and the subsequent synchronization result.
    pub fn destroyForFocus(transcript: *Transcript) !void {
        transcript.destroy();
        const step = transcript.next() orelse return transcript.reject();
        if (step != .sync) return transcript.reject();
        if (step.sync == .fail) return error.PickerDismissalSyncFailed;
    }

    /// Records final display release.
    pub fn quit(transcript: *Transcript) void {
        transcript.consume(.quit);
    }

    fn reject(transcript: *Transcript) error{TranscriptMismatch} {
        transcript.mismatch = true;
        return error.TranscriptMismatch;
    }

    fn next(transcript: *Transcript) ?Step {
        if (transcript.index == transcript.steps.len) {
            transcript.mismatch = true;
            return null;
        }
        defer transcript.index += 1;
        return transcript.steps[transcript.index];
    }

    fn consume(transcript: *Transcript, expected: std.meta.Tag(Step)) void {
        const step = transcript.next() orelse return;
        if (std.meta.activeTag(step) != expected) transcript.mismatch = true;
    }

    fn done(transcript: *const Transcript) !void {
        var expected_history_reads: usize = 0;
        for (transcript.steps) |step| {
            expected_history_reads += @intFromBool(step == .read_history);
        }
        if (transcript.mismatch or transcript.index != transcript.steps.len) {
            return error.TranscriptMismatch;
        }
        if (transcript.history_reads != expected_history_reads) return error.TranscriptMismatch;
    }
};

fn expectNotifications(frame: *const picker.Frame, records: []const NotificationRow) !void {
    if (records.len != frame.row_count) return error.TranscriptMismatch;
    for (frame.rowSlice(), records) |row, expected| switch (row) {
        .notification => |actual| {
            if (!std.mem.eql(u8, expected.app_name, actual.app_name)) return error.TranscriptMismatch;
            if (!std.mem.eql(u8, expected.summary, actual.summary)) return error.TranscriptMismatch;
            if (!std.mem.eql(u8, expected.body, actual.body)) return error.TranscriptMismatch;
        },
        else => return error.TranscriptMismatch,
    };
}

fn simulate(steps: []const Step) !void {
    const selected = try simulateApps(steps, &.{});
    if (selected != null) return error.UnexpectedSelection;
}

fn simulateApps(steps: []const Step, applications: []const apps.App) !?usize {
    return simulateHistory(steps, applications, null);
}

fn simulateHistory(
    steps: []const Step,
    applications: []const apps.App,
    retained: ?notification.History,
) !?usize {
    return simulateHistoryBackend(steps, applications, retained, .hyprland);
}

fn simulateHistoryBackend(
    steps: []const Step,
    applications: []const apps.App,
    retained: ?notification.History,
    backend: navigator.Backend,
) !?usize {
    var transcript = Transcript{
        .steps = steps,
        .applications = applications,
        .backend = backend,
        .retained = retained,
    };
    defer if (transcript.retained) |*history| history.deinit(std.testing.allocator);
    if (steps.len > step_capacity) return error.TranscriptTooLong;
    var state: picker.State = .{
        .allocator = std.testing.allocator,
        .self_pid = 999,
        .window_backend = transcript.backend,
        .applications = applications,
    };
    defer state.deinit();
    const result = picker.run(&state, &transcript, &transcript, &transcript);
    try transcript.done();
    return result;
}

const navigator_desktop_fixture =
    \\[
    \\ {"address":"0x2","class":"zen","title":"Browser","pid":20,"mapped":true,"hidden":false,"at":[6,4],"size":[1910,1072],"workspace":{"id":1},"monitor":0,"floating":false,"fullscreen":0,"focusHistoryID":1},
    \\ {"address":"0x3","class":"kitty","title":"Terminal","pid":10,"mapped":true,"hidden":false,"at":[-1910,4],"size":[1910,1072],"workspace":{"id":1},"monitor":0,"floating":false,"fullscreen":0,"focusHistoryID":2},
    \\ {"address":"0x4","class":"org.kde.dolphin","title":"Downloads","pid":30,"mapped":true,"hidden":true,"at":[1920,0],"size":[960,1080],"workspace":{"id":2},"monitor":1,"floating":false,"fullscreen":0,"focusHistoryID":3},
    \\ {"address":"0x5","class":"wayspot","title":"wayspot","pid":999,"mapped":true,"hidden":false,"at":[600,300],"size":[720,480],"workspace":{"id":1},"monitor":0,"floating":true,"fullscreen":0,"focusHistoryID":0}
    \\]
;

test "first frame precedes wait and cleanup is exact" {
    try simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .{ .text = try picker.Text.init("abc") } } },
        .{ .draw = .{ .query = "abc" } },
        .{ .wait = .{ .event = .quit } },
        .destroy,
        .quit,
    });
}

test "Tab lazily opens a global MRU window finder and exact Enter focuses selection" {
    const prefix = [_]Step{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .tab } },
        .{ .navigator_discovery = .{} },
        .{ .draw = .{
            .table = .windows,
            .query = "",
            .rows = .{ .windows = &.{
                .{ .stable_id = "0x2" },
                .{ .stable_id = "0x3" },
                .{ .stable_id = "0x4" },
            } },
            .window_status = .ready,
        } },
        .{ .wait = .{ .event = .down } },
        .{ .draw = .{
            .table = .windows,
            .query = "",
            .rows = .{ .windows = &.{
                .{ .stable_id = "0x2" },
                .{ .stable_id = "0x3" },
                .{ .stable_id = "0x4" },
            } },
            .selected_row = 1,
            .window_status = .ready,
        } },
        .{ .wait = .{ .event = .enter } },
    };
    const focus = [_]Step{ .{ .navigator_focus = .{ .stable_id = "0x3" } }, .{ .navigator_focus_observation = .{} } };
    const steps = prefix ++ [_]Step{ .destroy, .{ .sync = .ok }, .quit } ++ focus;
    try simulate(&steps);
}

test "typing in window finder filters windows instead of returning to applications" {
    const prefix = [_]Step{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .tab } },
        .{ .navigator_discovery = .{} },
        .{ .draw = .{
            .table = .windows,
            .query = "",
            .rows = .{ .windows = &.{
                .{ .stable_id = "0x2" },
                .{ .stable_id = "0x3" },
                .{ .stable_id = "0x4" },
            } },
            .window_status = .ready,
        } },
        .{ .wait = .{ .event = .{ .text = try picker.Text.init("term") } } },
        .{ .draw = .{
            .table = .windows,
            .query = "term",
            .rows = .{ .windows = &.{.{ .stable_id = "0x3" }} },
            .window_status = .ready,
        } },
        .{ .wait = .{ .event = .enter } },
    };
    const focus = [_]Step{ .{ .navigator_focus = .{ .stable_id = "0x3" } }, .{ .navigator_focus_observation = .{} } };
    const steps = prefix ++ [_]Step{ .destroy, .{ .sync = .ok }, .quit } ++ focus;
    try simulate(&steps);
}

test "Tab toggles window finder back to a fresh application finder" {
    const applications = [_]apps.App{testApp("Alpha")};
    try std.testing.expectEqual(@as(?usize, null), try simulateApps(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "", .rows = .{ .apps = &.{0} } } },
        .{ .wait = .{ .event = .tab } },
        .{ .navigator_discovery = .{} },
        .{ .draw = .{
            .table = .windows,
            .query = "",
            .rows = .{ .windows = &.{
                .{ .stable_id = "0x2" },
                .{ .stable_id = "0x3" },
                .{ .stable_id = "0x4" },
            } },
            .window_status = .ready,
        } },
        .{ .wait = .{ .event = .tab } },
        .{ .draw = .{
            .query = "",
            .rows = .{ .apps = &.{0} },
            .window_status = .ready,
        } },
        .{ .wait = .{ .event = .escape } },
        .destroy,
        .quit,
    }, &applications));
}

test "Hyprland discovery failure leaves a bounded window mode and Tab recovers apps" {
    const applications = [_]apps.App{testApp("Alpha")};
    try std.testing.expectEqual(@as(?usize, null), try simulateApps(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "", .rows = .{ .apps = &.{0} } } },
        .{ .wait = .{ .event = .tab } },
        .{ .navigator_discovery = .{ .result = .fail } },
        .{ .draw = .{
            .table = .windows,
            .query = "",
            .window_status = .unavailable,
            .window_error = "CompositorCliRejected",
        } },
        .{ .wait = .{ .event = .tab } },
        .{ .draw = .{
            .query = "",
            .rows = .{ .apps = &.{0} },
            .window_status = .unavailable,
        } },
        .{ .wait = .{ .event = .escape } },
        .destroy,
        .quit,
    }, &applications));
}

test "malformed Hyprland client response is visible and recoverable" {
    const applications = [_]apps.App{testApp("Alpha")};
    try std.testing.expectEqual(@as(?usize, null), try simulateApps(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "", .rows = .{ .apps = &.{0} } } },
        .{ .wait = .{ .event = .tab } },
        .{ .navigator_discovery = .{ .bytes = "{}" } },
        .{ .draw = .{
            .table = .windows,
            .query = "",
            .window_status = .unavailable,
            .window_error = "CompositorReplyMalformed",
        } },
        .{ .wait = .{ .event = .tab } },
        .{ .draw = .{ .query = "", .rows = .{ .apps = &.{0} }, .window_status = .unavailable } },
        .{ .wait = .{ .event = .escape } },
        .destroy,
        .quit,
    }, &applications));
}

test "stale exact window focus never activates another target" {
    const prefix = [_]Step{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .tab } },
        .{ .navigator_discovery = .{} },
        .{ .draw = .{
            .table = .windows,
            .query = "",
            .rows = .{ .windows = &.{
                .{ .stable_id = "0x2" },
                .{ .stable_id = "0x3" },
                .{ .stable_id = "0x4" },
            } },
            .window_status = .ready,
        } },
        .{ .wait = .{ .event = .down } },
        .{ .draw = .{
            .table = .windows,
            .query = "",
            .rows = .{ .windows = &.{
                .{ .stable_id = "0x2" },
                .{ .stable_id = "0x3" },
                .{ .stable_id = "0x4" },
            } },
            .selected_row = 1,
            .window_status = .ready,
        } },
        .{ .wait = .{ .event = .enter } },
    };
    const focus = [_]Step{ .{ .navigator_focus = .{ .stable_id = "0x3" } }, .{ .navigator_focus_observation = .{ .bytes = "{\"address\":\"0x2\"}" } } };
    const steps = prefix ++ [_]Step{ .destroy, .{ .sync = .ok }, .quit } ++ focus;
    try std.testing.expectError(error.CompositorFocusMismatch, simulate(&steps));
    const failed_sync = prefix ++ [_]Step{ .destroy, .{ .sync = .fail }, .quit };
    try std.testing.expectError(error.PickerDismissalSyncFailed, simulate(&failed_sync));
}

const snowman_incarnation = "fedcba9876543210fedcba9876543210";
const snowman_desktop = "{\"schema\":\"snowman-command/v1\",\"ok\":true,\"operation\":\"desktop_get\",\"serial\":5,\"data\":{\"incarnation_id\":\"" ++ snowman_incarnation ++ "\",\"windows_mapped_filter\":true,\"windows\":[{\"id\":42,\"workspace_id\":2,\"output_id\":null,\"mapped\":true,\"app_id\":\"kitty\",\"title\":\"Terminal\",\"geometry\":{\"x\":0,\"y\":0,\"width\":800,\"height\":600},\"mode\":\"tiled\",\"fullscreen\":false,\"scene\":{\"status\":\"workspace_unpresented\"}}],\"human\":{\"focused_window\":null,\"recent_window_count\":1,\"recent_window_ids\":[42]}}}";
test "Snowman structured refusal is visible until Tab and recovers without stale diagnostics" {
    const empty = "{\"schema\":\"snowman-command/v1\",\"ok\":true,\"operation\":\"desktop_get\",\"serial\":1,\"data\":{\"incarnation_id\":\"" ++ snowman_incarnation ++ "\",\"windows_mapped_filter\":true,\"windows\":[],\"human\":{\"focused_window\":null,\"recent_window_count\":0,\"recent_window_ids\":[]}}}";
    const refusal = "{\"schema\":\"snowman-cli/v1\",\"ok\":false,\"error\":{\"code\":\"invalid_arguments\",\"message\":\"Invalid command; see snowman --help\"}}";
    const applications = [_]apps.App{testApp("Alpha")};
    try std.testing.expectEqual(@as(?usize, null), try simulateHistoryBackend(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "", .rows = .{ .apps = &.{0} } } },
        .{ .wait = .{ .event = .tab } },
        .{ .navigator_discovery = .{ .bytes = refusal, .result = .fail } },
        .{ .draw = .{ .table = .windows, .query = "", .window_status = .unavailable, .window_error = "CompositorCliRejected", .window_diagnostic = .{ .code = "invalid_arguments", .message = "Invalid command; see snowman --help" } } },
        .{ .wait = .{ .event = .tab } },
        .{ .draw = .{ .query = "", .rows = .{ .apps = &.{0} }, .window_status = .unavailable } },
        .{ .wait = .{ .event = .tab } },
        .{ .navigator_discovery = .{ .bytes = empty } },
        .{ .draw = .{ .table = .windows, .query = "", .window_status = .empty } },
        .{ .wait = .{ .event = .enter } },
        .{ .draw = .{ .table = .windows, .query = "", .window_status = .empty } },
        .{ .wait = .{ .event = .tab } },
        .{ .draw = .{ .query = "", .rows = .{ .apps = &.{0} }, .window_status = .empty } },
        .{ .wait = .{ .event = .escape } },
        .destroy,
        .quit,
    }, &applications, null, .snowman));
}

const snowman_applied = "{\"schema\":\"snowman-command/v1\",\"ok\":true,\"operation\":\"window_focus\",\"serial\":6,\"data\":{\"window_id\":42,\"policy\":\"greedy\",\"keyboard_focused\":true,\"pointer_focused\":true,\"status\":\"applied\"}}";
const snowman_selection_prefix = [_]Step{
    .{ .init = .ok },
    .{ .create = .ok },
    .{ .draw = .{ .query = "" } },
    .{ .wait = .{ .event = .tab } },
    .{ .navigator_discovery = .{ .bytes = snowman_desktop } },
    .{ .draw = .{ .table = .windows, .query = "", .rows = .{ .windows = &.{.{ .stable_id = "42" }} }, .window_status = .ready } },
    .{ .wait = .{ .event = .enter } },
    .destroy,
};

test "Snowman selects the exact window only after destruction, sync and display release" {
    const steps = snowman_selection_prefix ++ [_]Step{ .{ .sync = .ok }, .quit, .{ .navigator_focus = .{ .stable_id = "42", .bytes = snowman_applied } } };
    try std.testing.expectEqual(@as(?usize, null), try simulateHistoryBackend(&steps, &.{}, null, .snowman));
}

test "Snowman never attempts focus if dismissal synchronization fails" {
    const steps = snowman_selection_prefix ++ [_]Step{ .{ .sync = .fail }, .quit };
    try std.testing.expectError(error.PickerDismissalSyncFailed, simulateHistoryBackend(&steps, &.{}, null, .snowman));
}

test "Snowman stale selection refuses once after cleanup without retry" {
    const steps = snowman_selection_prefix ++ [_]Step{ .{ .sync = .ok }, .quit, .{ .navigator_focus = .{ .stable_id = "42", .bytes = "{\"schema\":\"snowman-command/v1\",\"ok\":false,\"error\":{\"code\":\"not_found\"}}", .result = .fail } } };
    try std.testing.expectError(error.SnowmanWindowGone, simulateHistoryBackend(&steps, &.{}, null, .snowman));
}

test "Snowman restarted desktop refuses retained selection without retry" {
    const steps = snowman_selection_prefix ++ [_]Step{ .{ .sync = .ok }, .quit, .{ .navigator_focus = .{ .stable_id = "42", .bytes = "{\"schema\":\"snowman-command/v1\",\"ok\":false,\"error\":{\"code\":\"incarnation_mismatch\"}}", .result = .fail } } };
    try std.testing.expectError(error.SnowmanIncarnationChanged, simulateHistoryBackend(&steps, &.{}, null, .snowman));
}

test "one pending event burst produces one final draw" {
    const first = picker.Event{ .text = try picker.Text.init("a") };
    const second = picker.Event{ .text = try picker.Text.init("b") };
    try simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .events = .{ .items = &.{ first, second } } } },
        .{ .draw = .{ .query = "ab" } },
        .{ .wait = .{ .event = .quit } },
        .destroy,
        .quit,
    });
}

test "each startup failure cleans only completed acquisitions" {
    try std.testing.expectError(error.SimInitFailed, simulate(&.{
        .{ .init = .fail },
    }));
    try std.testing.expectError(error.SimCreateFailed, simulate(&.{
        .{ .init = .ok },
        .{ .create = .fail },
        .quit,
    }));
}

test "wait and first draw failures retire the surface and display" {
    try std.testing.expectError(error.SimWaitFailed, simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .fail },
        .destroy,
        .quit,
    }));
    try std.testing.expectError(error.SimDrawFailed, simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "", .result = .fail } },
        .destroy,
        .quit,
    }));
}

test "query failure publishes no draw and still cleans every acquisition" {
    try std.testing.expectError(error.InvalidText, simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .{ .text = try picker.Text.init("\xff") } } },
        .destroy,
        .quit,
    }));
}

test "quit does not draw or wait again" {
    try simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .quit } },
        .destroy,
        .quit,
    });
}

test "ignored input does not draw and backspace removes one codepoint" {
    try simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .ignored } },
        .{ .wait = .{ .event = .{ .text = try picker.Text.init("aλ") } } },
        .{ .draw = .{ .query = "aλ" } },
        .{ .wait = .{ .event = .backspace } },
        .{ .draw = .{ .query = "a" } },
        .{ .wait = .{ .event = .quit } },
        .destroy,
        .quit,
    });
}

test "filtering resets selection and enter returns the displayed app" {
    const applications = [_]apps.App{
        testApp("Firefox"),
        testApp("Kitty"),
    };
    const selected = try simulateApps(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{
            .query = "",
            .rows = .{ .apps = &.{ 0, 1 } },
        } },
        .{ .wait = .{ .event = .down } },
        .{ .draw = .{
            .query = "",
            .rows = .{ .apps = &.{ 0, 1 } },
            .selected_row = 1,
        } },
        .{ .wait = .{ .event = .{ .text = try picker.Text.init("fire") } } },
        .{ .draw = .{
            .query = "fire",
            .rows = .{ .apps = &.{0} },
        } },
        .{ .wait = .{ .event = .enter } },
        .destroy,
        .quit,
    }, &applications);
    try std.testing.expectEqual(@as(?usize, 0), selected);
}

test "scroll hover and click preserve exact row and application identity" {
    const applications = [_]apps.App{
        testApp("App 00"),
        testApp("App 01"),
        testApp("App 02"),
        testApp("App 03"),
        testApp("App 04"),
        testApp("App 05"),
        testApp("App 06"),
        testApp("App 07"),
        testApp("App 08"),
        testApp("App 09"),
        testApp("App 10"),
        testApp("App 11"),
        testApp("App 12"),
        testApp("App 13"),
        testApp("App 14"),
        testApp("App 15"),
    };
    const initial_indexes = [_]u16{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13 };
    const scrolled_indexes = [_]u16{ 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };
    const selected = try simulateApps(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{
            .query = "",
            .rows = .{ .apps = &initial_indexes },
            .total_count = 16,
        } },
        .{ .wait = .{ .event = .{ .scroll = 2 } } },
        .{ .draw = .{
            .query = "",
            .rows = .{ .apps = &scrolled_indexes },
            .first = 2,
            .total_count = 16,
        } },
        .{ .wait = .{ .event = .{ .hover = 5 } } },
        .{ .draw = .{
            .query = "",
            .rows = .{ .apps = &scrolled_indexes },
            .first = 2,
            .total_count = 16,
            .selected_row = 5,
        } },
        .{ .wait = .{ .event = .{ .click = 5 } } },
        .destroy,
        .quit,
    }, &applications);
    try std.testing.expectEqual(@as(?usize, 7), selected);
}

test "slash root transitions to apps without reading history" {
    const applications = [_]apps.App{testApp("Alpha")};
    const selected = try simulateApps(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{
            .query = "",
            .rows = .{ .apps = &.{0} },
        } },
        .{ .wait = .{ .event = .{ .text = try picker.Text.init("/") } } },
        .{ .draw = .{
            .table = .root,
            .query = "/",
            .rows = .{ .root = &.{ .apps, .notifications, .clipboard } },
        } },
        .{ .wait = .{ .event = .{ .click = 0 } } },
        .{ .draw = .{
            .query = "/apps",
            .rows = .{ .apps = &.{0} },
        } },
        .{ .wait = .{ .event = .enter } },
        .destroy,
        .quit,
    }, &applications);
    try std.testing.expectEqual(@as(?usize, 0), selected);
}

test "empty slash prefix remains open on Enter" {
    try simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .{ .text = try picker.Text.init("/unknown") } } },
        .{ .draw = .{ .table = .root, .query = "/unknown" } },
        .{ .wait = .{ .event = .enter } },
        .{ .draw = .{ .table = .root, .query = "/unknown" } },
        .{ .wait = .{ .event = .quit } },
        .destroy,
        .quit,
    });
}

test "notification rows are newest first and never close or launch" {
    const retained = try retainedHistory();
    const expected = [_]NotificationRow{
        .{ .app_name = "new", .summary = "second", .body = "new body" },
        .{ .app_name = "old", .summary = "first", .body = "old body" },
    };
    const selected = try simulateHistory(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .{ .text = try picker.Text.init("/notifications") } } },
        .{ .read_history = .stored },
        .{ .draw = .{
            .table = .notifications,
            .query = "/notifications",
            .rows = .{ .notifications = &expected },
        } },
        .{ .wait = .{ .event = .down } },
        .{ .draw = .{
            .table = .notifications,
            .query = "/notifications",
            .rows = .{ .notifications = &expected },
            .selected_row = 1,
        } },
        .{ .wait = .{ .event = .enter } },
        .{ .draw = .{
            .table = .notifications,
            .query = "/notifications",
            .rows = .{ .notifications = &expected },
            .selected_row = 1,
        } },
        .{ .wait = .{ .event = .{ .click = 0 } } },
        .{ .draw = .{
            .table = .notifications,
            .query = "/notifications",
            .rows = .{ .notifications = &expected },
        } },
        .{ .wait = .{ .event = .backspace } },
        .{ .draw = .{
            .table = .root,
            .query = "/notification",
            .rows = .{ .root = &.{.notifications} },
        } },
        .{ .wait = .{ .event = .quit } },
        .destroy,
        .quit,
    }, &.{}, retained);
    try std.testing.expectEqual(@as(?usize, null), selected);
}

test "missing history is empty and read failures clean display exactly" {
    try simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .{ .text = try picker.Text.init("/notifications") } } },
        .{ .read_history = .empty },
        .{ .draw = .{ .table = .notifications, .query = "/notifications" } },
        .{ .wait = .{ .event = .quit } },
        .destroy,
        .quit,
    });

    const failures = [_]struct { HistoryRead, error{ HistoryCorrupt, HistoryOpenFailed, OutOfMemory } }{
        .{ .corrupt, error.HistoryCorrupt },
        .{ .permission, error.HistoryOpenFailed },
        .{ .allocation, error.OutOfMemory },
    };
    for (failures) |failure| {
        try std.testing.expectError(failure[1], simulate(&.{
            .{ .init = .ok },
            .{ .create = .ok },
            .{ .draw = .{ .query = "" } },
            .{ .wait = .{ .event = .{ .text = try picker.Text.init("/notifications") } } },
            .{ .read_history = failure[0] },
            .destroy,
            .quit,
        }));
    }
}

fn retainedHistory() !notification.History {
    return notification.parse(
        std.testing.allocator,
        "{\"received_unix_seconds\":1,\"history_id\":1,\"app_name\":\"old\"," ++
            "\"summary\":\"first\",\"body\":\"old body\"}\n" ++
            "{\"received_unix_seconds\":2,\"history_id\":2,\"app_name\":\"new\"," ++
            "\"summary\":\"second\",\"body\":\"new body\"}\n",
        2,
    );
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

test "redraw failure after an edit retires the role once" {
    try std.testing.expectError(error.SimDrawFailed, simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .{ .text = try picker.Text.init("a") } } },
        .{ .draw = .{ .query = "a", .result = .fail } },
        .destroy,
        .quit,
    }));
}

test "transcript rejects unconsumed and unexpected operations" {
    try std.testing.expectError(error.TranscriptMismatch, simulate(&.{
        .{ .init = .ok },
        .quit,
        .destroy,
    }));
    try std.testing.expectError(error.TranscriptMismatch, simulate(&.{
        .{ .create = .ok },
    }));
}

test "transcript rejects its first over-bound history" {
    const steps: [step_capacity + 1]Step = @splat(.{ .init = .fail });
    try std.testing.expectError(error.TranscriptTooLong, simulate(&steps));
}

test "structured picker histories preserve cleanup" {
    if (builtin.fuzz) {
        try std.testing.fuzz({}, fuzzHistory, .{});
        return;
    }
    var baseline = std.testing.Smith{ .in = "" };
    try fuzzHistory({}, &baseline);
}

fn fuzzHistory(_: void, smith: *std.testing.Smith) !void {
    const fail_at = smith.valueRangeAtMost(u8, 0, 4);
    const inputs = [_][]const u8{ "", "a", "λ", "abc", "\xff" };
    const input = inputs[smith.valueRangeLessThan(u8, 0, inputs.len)];
    const text = try picker.Text.init(input);

    var steps: [16]Step = undefined;
    var count: usize = 0;
    append(&steps, &count, .{ .init = if (fail_at == 0) .fail else .ok });
    if (fail_at == 0) return expectFailure(error.SimInitFailed, steps[0..count]);
    append(&steps, &count, .{ .create = if (fail_at == 1) .fail else .ok });
    if (fail_at == 1) {
        append(&steps, &count, .quit);
        return expectFailure(error.SimCreateFailed, steps[0..count]);
    }
    append(&steps, &count, .{ .draw = .{
        .query = "",
        .result = if (fail_at == 2) .fail else .ok,
    } });
    if (fail_at == 2) {
        appendCleanup(&steps, &count);
        return expectFailure(error.SimDrawFailed, steps[0..count]);
    }
    append(&steps, &count, .{ .wait = if (fail_at == 3) .fail else .{ .event = .{ .text = text } } });
    if (fail_at == 3) {
        appendCleanup(&steps, &count);
        return expectFailure(error.SimWaitFailed, steps[0..count]);
    }
    if (!std.unicode.utf8ValidateSlice(input)) {
        appendCleanup(&steps, &count);
        return expectFailure(error.InvalidText, steps[0..count]);
    }
    append(&steps, &count, .{ .draw = .{ .query = input } });
    append(&steps, &count, .{ .wait = .{ .event = .quit } });
    appendCleanup(&steps, &count);
    try simulate(steps[0..count]);
}

fn append(steps: []Step, count: *usize, step: Step) void {
    std.debug.assert(count.* < steps.len);
    steps[count.*] = step;
    count.* += 1;
}

fn appendCleanup(steps: []Step, count: *usize) void {
    append(steps, count, .destroy);
    append(steps, count, .quit);
}

const GeneratedFailure = error{
    SimInitFailed,
    SimCreateFailed,
    SimDrawFailed,
    SimWaitFailed,
    InvalidText,
};

fn expectFailure(expected: GeneratedFailure, steps: []const Step) !void {
    try std.testing.expectError(expected, simulate(steps));
}

test "transcript mismatch cannot masquerade as compositor discovery failure" {
    // The model intentionally recovers from native discovery errors. A
    // malformed test script must not be accepted as one of those errors.
    for ([_]navigator.Backend{ .hyprland, .snowman }) |backend| {
        try std.testing.expectError(error.TranscriptMismatch, simulateHistoryBackend(&.{
            .{ .init = .ok },
            .{ .create = .ok },
            .{ .draw = .{ .query = "" } },
            .{ .wait = .{ .event = .tab } },
            .{ .navigator_focus_observation = .{} },
            .{ .draw = .{
                .table = .windows,
                .query = "",
                .window_status = .unavailable,
                .window_error = "TranscriptMismatch",
            } },
            .{ .wait = .{ .event = .quit } },
            .destroy,
            .quit,
        }, &.{}, null, backend));
    }
}

test "draw mismatch is reported after cleanup" {
    try std.testing.expectError(error.TranscriptMismatch, simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "wrong expected query" } },
        .destroy,
        .quit,
    }));
}

test "over-bound transcript retires its transferred history" {
    const steps: [step_capacity + 1]Step = @splat(.{ .init = .fail });
    try std.testing.expectError(error.TranscriptTooLong, simulateHistory(&steps, &.{}, try retainedHistory()));
}

test "transcript verifies IME composition separately from committed query" {
    try simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .{ .text = try picker.Text.init("a") } } },
        .{ .draw = .{ .query = "a" } },
        .{ .wait = .{ .event = .{ .edit = .{
            .commit = try picker.Text.init("λ"),
            .preedit = try picker.Text.init("漢"),
            .delete_before = 1,
            .delete_after = 0,
            .cursor_begin = 3,
            .cursor_end = 3,
        } } } },
        .{ .draw = .{ .query = "λ", .preedit = "漢", .preedit_cursor = .{ 3, 3 }, .query_from_ime = true } },
        .{ .wait = .{ .event = .cancel_preedit } },
        .{ .draw = .{ .query = "λ", .query_from_ime = true } },
        .{ .wait = .{ .event = .escape } },
        .destroy,
        .quit,
    });
}

test "transcript refuses each incorrect viewport and editor witness" {
    const expected = [_]Step{.{ .draw = .{ .query = "" } }};
    const frames = [_]picker.Frame{
        .{ .query = "", .first = 1 },
        .{ .query = "", .total_count = 1 },
        .{ .query = "", .selected_row = 1 },
        .{ .query = "", .preedit = "λ" },
        .{ .query = "", .preedit_cursor = .{ 0, 0 } },
        .{ .query = "", .query_from_ime = true },
        .{ .query = "", .row_count = picker.visible_row_capacity + 1 },
    };
    for (&frames) |*frame| {
        var transcript: Transcript = .{ .steps = &expected, .applications = &.{} };
        try std.testing.expectError(error.TranscriptMismatch, transcript.draw(frame));
        try std.testing.expectEqual(expected.len, transcript.index);
        try std.testing.expectError(error.TranscriptMismatch, transcript.done());
    }
}

test "clipboard slash route stays open on Enter and returns to apps without capture" {
    try simulate(&.{
        .{ .init = .ok },
        .{ .create = .ok },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .{ .text = try picker.Text.init("/c") } } },
        .{ .draw = .{ .table = .root, .query = "/c", .rows = .{ .root = &.{.clipboard} } } },
        .{ .wait = .{ .event = .enter } },
        .{ .draw = .{ .table = .clipboard, .query = "/clipboard " } },
        .{ .wait = .{ .event = .enter } },
        .{ .draw = .{ .table = .clipboard, .query = "/clipboard " } },
        .{ .wait = .{ .event = .clipboard_back } },
        .{ .draw = .{ .query = "" } },
        .{ .wait = .{ .event = .quit } },
        .destroy,
        .quit,
    });
}

//! Read Snowman's joined view and send exact-ID requests on the same session.
const std = @import("std");
const linux = std.os.linux;

const client = @import("snowman_client");
const wire = client.protocol;
const desktop = client.desktop;

const max_records = 32;
/// Capacity required to receive any joined desktop reply.
pub const max_reply = wire.max_reply;
/// Borrow one complete socket packet without blocking the resident.
pub const receive = client.receiveNow;

/// Exact human workspace or mapped window identity.
pub const Target = struct {
    kind: enum { workspace, window },
    id: u64,
};

const Rect = desktop.Rect;

const Plan = struct {
    width: u32,
    height: u32,
    retained: bool,
    tiles: [3]Rect,
};

/// Draw only complete small plans. A hidden workspace has no current output;
/// its own last-reported window bounds are the only reference frame.
fn workspacePlan(data: desktop.Snapshot, workspace: desktop.Workspace) ?Plan {
    var tiles: [3]Rect = @splat(.{ .x = 0, .y = 0, .width = 0, .height = 0 });
    const count = workspace.mapped_window_count;
    if (count == 0 or count > tiles.len) return null;

    var used: usize = 0;
    for (data.windows) |window| {
        if (!window.mapped or window.workspace_id != workspace.id) continue;
        if (window.id == 0 or used == count or window.output_id != workspace.presented_output_id) return null;
        if (window.scene) |scene| if (scene.layout_shown == false) return null;
        const rect = window.geometry orelse return null;
        if (rect.width == 0 or rect.height == 0) return null;
        tiles[used] = rect;
        used += 1;
    }
    if (used != count) return null;

    const retained = workspace.presented_output_id == null;
    const area = if (workspace.presented_output_id) |id| for (data.outputs) |output| {
        if (output.id == id) break output.work_area;
    } else return null else tiles[0];
    var left: i64 = area.x;
    var top: i64 = area.y;
    var right: i64 = left + area.width;
    var bottom: i64 = top + area.height;
    if (retained) for (tiles[1..count]) |rect| {
        left = @min(left, rect.x);
        top = @min(top, rect.y);
        right = @max(right, @as(i64, rect.x) + rect.width);
        bottom = @max(bottom, @as(i64, rect.y) + rect.height);
    };

    const width = std.math.cast(u32, right - left) orelse return null;
    const height = std.math.cast(u32, bottom - top) orelse return null;
    for (tiles[0..count]) |*rect| {
        const x = @as(i64, rect.x) - left;
        const y = @as(i64, rect.y) - top;
        if (x < 0 or y < 0 or x + rect.width > width or y + rect.height > height) return null;
        rect.x = std.math.cast(i32, x) orelse return null;
        rect.y = std.math.cast(i32, y) orelse return null;
    }
    return .{ .width = width, .height = height, .retained = retained, .tiles = tiles };
}

/// Exact active logical screens for the consent picker; not Wayland registry IDs.
pub const CaptureScreens = struct {
    /// One advertised connector label and its exact capture ID.
    pub const Entry = struct {
        id: u64,
        label: [64]u8 = @splat(0),
        len: u8 = 0,

        /// Borrow the admitted connector name.
        pub fn name(self: *const Entry) []const u8 {
            return self.label[0..self.len];
        }
    };

    entries: [16]Entry = undefined,
    count: usize = 0,

    /// Borrow the current selectable screens.
    pub fn rows(self: *const CaptureScreens) []const Entry {
        return self.entries[0..self.count];
    }

    /// Reject a stale ID, including a disconnected or disabled monitor.
    pub fn contains(self: *const CaptureScreens, id: u64) bool {
        for (self.rows()) |entry| if (entry.id == id) return true;
        return false;
    }
};

/// One complete monitor inventory at a single display revision. Names borrow
/// the decoded report. A powered-off connector has no active output.
pub const Displays = struct {
    revision: u64,
    entries: [32]Entry = undefined,
    count: usize = 0,

    const Entry = struct {
        id: u64,
        name: []const u8,
        modes: ?[]const desktop.Mode = null,
        modes_truncated: bool = false,
        output: ?struct {
            id: u64,
            gap: ?u8 = null,
            bounds: Rect,
            scale: desktop.Scale,
            width_px: i32,
            height_px: i32,
            refresh_mhz: i32,
        } = null,
    };

    /// Spacing edits advance the desktop serial without changing the mode inventory.
    pub fn changed(previous: ?*const Displays, current: ?*const Displays) bool {
        const before = previous orelse return current != null;
        const after = current orelse return true;
        if (before.revision != after.revision or before.count != after.count) return true;
        for (before.rows(), after.rows()) |a, b| {
            if (!std.meta.eql(a.output, b.output)) return true;
        }
        return false;
    }

    /// All connected monitors in reported order, including disabled ones.
    pub fn rows(self: *const Displays) []const Entry {
        return self.entries[0..self.count];
    }
};

/// One bounded projection of the current output's desktop state.
pub const Snapshot = struct {
    incarnation: [32]u8 = undefined,
    workspace: ?u64 = null,
    focused: ?u64 = null,
    workspaces: [max_records]WorkspaceEntry = undefined,
    workspace_count: usize = 0,
    workspaces_truncated: bool = false,
    windows: [max_records]Caption = undefined,
    window_count: usize = 0,
    windows_truncated: bool = false,

    const WorkspaceEntry = struct {
        id: u64,
        occupied: bool,
        window_count: usize = 0,
        plan: ?Plan = null,
    };
    const Caption = struct {
        id: u64,
        bytes: [128]u8 = @splat(0),
        len: usize = 0,
        app_id: [256]u8 = @splat(0),
        app_id_len: u16 = 0,

        /// Borrow the exact application identifier, if admitted.
        pub fn appId(self: *const Caption) []const u8 {
            return self.app_id[0..self.app_id_len];
        }

        /// Borrow the sanitized display caption.
        pub fn text(self: *const Caption) []const u8 {
            return self.bytes[0..self.len];
        }
    };

    /// Check that a previously painted target is still addressable.
    pub fn contains(self: *const Snapshot, target: Target) bool {
        switch (target.kind) {
            .workspace => for (self.workspaces[0..self.workspace_count]) |record| {
                if (record.id == target.id) return true;
            },
            .window => for (self.windows[0..self.window_count]) |record| {
                if (record.id == target.id) return true;
            },
        }
        return false;
    }
};

/// Resolved Snowman command endpoint tied to the Wayland peer.
pub const Endpoint = struct {
    path: [@sizeOf(@FieldType(linux.sockaddr.un, "path")) - 1]u8,
    path_len: usize,
    peer: client.Peer,

    /// Select exactly the current display's endpoint and witness its Unix peer.
    pub fn init(env: *const std.process.Environ.Map, display_fd: i32) !Endpoint {
        const runtime = env.get("XDG_RUNTIME_DIR") orelse return error.DesktopEndpoint;
        const display = env.get("WAYLAND_DISPLAY") orelse return error.DesktopEndpoint;
        const peer = try client.peerIdentity(display_fd);
        if (peer.uid != linux.geteuid()) return error.DesktopPeer;
        var result: Endpoint = .{ .path = undefined, .path_len = 0, .peer = peer };
        var buffer = std.heap.FixedBufferAllocator.init(&result.path);
        const path = try client.sessionPath(buffer.allocator(), .command, runtime, display);
        result.path_len = path.len;
        return result;
    }

    /// Keep connects nonblocking: this caller also owns the Wayland event loop.
    fn send(self: *const Endpoint, allocator: std.mem.Allocator, request: wire.Request) !i32 {
        return client.connect(allocator, .{
            .request = request,
            .path = self.path[0..self.path_len],
            .expected_peer = self.peer,
        }, 0);
    }

    /// Open one joined desktop watch, returning its owned descriptor.
    pub fn subscribe(self: *const Endpoint, allocator: std.mem.Allocator, include_modes: bool) !i32 {
        return self.send(allocator, watchRequest(include_modes));
    }

    /// Obtain current local seat context before a shortcut can take focus.
    pub fn currentDesktop(self: *const Endpoint, allocator: std.mem.Allocator) !i32 {
        return self.send(allocator, .{ .schema = wire.schema, .operation = .desktop_get, .mapped = true });
    }

    /// Submit only the typed request selected on this session.
    pub fn submit(self: *const Endpoint, allocator: std.mem.Allocator, incarnation: [32]u8, command: Command) !i32 {
        return self.send(allocator, .{
            .schema = wire.schema,
            .operation = command.operation(),
            .id = switch (command) {
                .focus => |target| target.id,
                .output_gap => |change| change.output_id,
            },
            .expect_incarnation = &incarnation,
            .policy = if (command == .focus) .sticky else null,
            .gap = if (command == .output_gap) command.output_gap.gap else null,
        });
    }
};

fn watchRequest(include_modes: bool) wire.Request {
    return .{ .schema = wire.schema, .operation = .desktop_get, .mapped = true, .follow = true, .include_modes = if (include_modes) true else null };
}

test "compact watch is compatible with servers predating the optional mode inventory" {
    const t = std.testing;
    const compact = try std.json.Stringify.valueAlloc(t.allocator, watchRequest(false), .{ .emit_null_optional_fields = false });
    defer t.allocator.free(compact);
    try t.expect(std.mem.indexOf(u8, compact, "include_modes") == null);
    const detailed = try std.json.Stringify.valueAlloc(t.allocator, watchRequest(true), .{ .emit_null_optional_fields = false });
    defer t.allocator.free(detailed);
    try t.expect(std.mem.indexOf(u8, detailed, "\"include_modes\":true") != null);
}

/// A logical output, not a connector or a Wayland registry name.
pub const Gap = struct { output_id: u64, gap: u8 };

/// Resident commands share one nonblocking receipt slot.
pub const Command = union(enum) {
    focus: Target,
    output_gap: Gap,

    fn operation(self: Command) wire.Operation {
        return switch (self) {
            .focus => |target| switch (target.kind) {
                .workspace => .workspace_focus,
                .window => .window_focus,
            },
            .output_gap => .output_gap,
        };
    }

    /// Check admission only. The joined watch owns the displayed state.
    pub fn check(self: Command, allocator: std.mem.Allocator, receipt: []const u8) !void {
        if (!try wire.inspectReply(allocator, receipt, self.operation())) return error.DesktopCommandRefused;
    }
};

/// Retire an owned command descriptor; negative means absent.
pub fn close(fd: i32) void {
    if (fd < 0) return;
    const result = linux.errno(linux.close(fd));
    switch (result) {
        .SUCCESS, .INTR => {},
        else => std.log.warn("desktop descriptor retirement: {t}", .{result}),
    }
}

/// Parsed once per watch receipt and projected separately for each layer.
pub const Report = struct {
    parsed: std.json.Parsed(desktop.Receipt),

    /// Validate the receipt and normalize focus-independent window order.
    pub fn init(allocator: std.mem.Allocator, bytes: []const u8) !Report {
        const parsed = try desktop.decode(allocator, bytes);
        errdefer parsed.deinit();
        const data = parsed.value.data;
        if (data.windows_mapped_filter != true) return error.DesktopReceipt;
        std.mem.sort(desktop.Window, data.windows, {}, struct {
            fn less(_: void, a: desktop.Window, b: desktop.Window) bool {
                return a.id < b.id;
            }
        }.less);
        return .{ .parsed = parsed };
    }

    /// Release the receipt after all live views have been projected.
    pub fn deinit(self: Report) void {
        self.parsed.deinit();
    }

    /// Pick a monitor from this receipt alone; a stale remembered focused
    /// window must not override the selected output on an empty workspace.
    pub fn keyboardMonitor(self: Report) ?[]const u8 {
        const data = self.parsed.value.data;
        const human = data.human orelse return null;
        if (human.interaction) |interaction| if (interaction.keyboard_focus) |focus| {
            if (focus.mapped) if (focus.window_id) |id| {
                for (data.windows) |window| {
                    if (window.id != id or !window.mapped) continue;
                    if (monitorName(data, window.output_id)) |name| return name;
                    break;
                }
            };
        };
        return monitorName(data, human.target_output_id);
    }

    fn monitorName(data: desktop.Snapshot, output: ?u64) ?[]const u8 {
        const id = output orelse return null;
        for (data.monitors orelse &.{}) |monitor| {
            if (monitor.enabled and monitor.logical_output_id == id and monitor.name.len != 0)
                return monitor.name;
        }
        return null;
    }

    /// Copy the exact enabled logical outputs from the captured desktop receipt.
    pub fn captureScreens(self: Report) CaptureScreens {
        var result: CaptureScreens = .{};
        const data = self.parsed.value.data;
        for (data.monitors orelse &.{}) |monitor| {
            if (!monitor.enabled or monitor.name.len == 0 or monitor.name.len > 64 or
                !std.unicode.utf8ValidateSlice(monitor.name) or
                std.mem.indexOfAny(u8, monitor.name, "\x00\r\n") != null) continue;
            const id = monitor.logical_output_id orelse continue;
            if (id == 0 or result.contains(id) or result.count == result.entries.len) continue;
            if (!for (data.outputs) |output| {
                if (output.id == id) break true;
            } else false) continue;
            var row: CaptureScreens.Entry = .{ .id = id, .len = @intCast(monitor.name.len) };
            @memcpy(row.label[0..monitor.name.len], monitor.name);
            result.entries[result.count] = row;
            result.count += 1;
        }
        return result;
    }

    /// The session identity belongs to the whole report, not a panel.
    pub fn incarnation(self: Report) [32]u8 {
        return self.parsed.value.data.incarnation_id[0..32].*;
    }

    /// Borrow the entire layout or nothing. Older reports can lack mode or
    /// bounds; a taskbar's work area is never a substitute for output bounds.
    pub fn displays(self: Report) ?Displays {
        const data = self.parsed.value.data;
        const monitors = data.monitors orelse return null;
        var result: Displays = .{ .revision = data.display_revision orelse return null };
        if (monitors.len > result.entries.len or data.outputs.len > monitors.len) return null;
        var active: usize = 0;
        for (monitors) |monitor| {
            const id = monitor.id orelse return null;
            if (id == 0 or monitor.name.len == 0 or monitor.name.len > 96 or !std.unicode.utf8ValidateSlice(monitor.name)) return null;
            for (monitor.name) |byte| if (byte < 32 or byte == 127) return null;
            for (result.rows()) |entry| {
                if (entry.id == id) return null;
                if (entry.output) |other| if (monitor.enabled and other.id == monitor.logical_output_id) return null;
            }
            var entry: Displays.Entry = .{
                .id = id,
                .name = monitor.name,
                .modes = monitor.modes,
                .modes_truncated = monitor.modes_truncated orelse false,
            };
            if (monitor.enabled) {
                const output = for (data.outputs) |output| {
                    if (output.id == monitor.logical_output_id) break output;
                } else return null;
                const bounds = output.bounds orelse return null;
                if (output.id == 0 or bounds.width == 0 or bounds.height == 0) return null;
                entry.output = .{
                    .id = output.id,
                    .gap = output.gap,
                    .bounds = bounds,
                    .scale = output.scale orelse return null,
                    .width_px = monitor.width_px orelse return null,
                    .height_px = monitor.height_px orelse return null,
                    .refresh_mhz = monitor.refresh_mhz orelse return null,
                };
                if (entry.output.?.width_px <= 0 or entry.output.?.height_px <= 0 or entry.output.?.refresh_mhz < 0) return null;
                active += 1;
            }
            result.entries[result.count] = entry;
            result.count += 1;
        }
        return if (active == data.outputs.len) result else null;
    }

    /// Copy this output's workspace and windows for its view.
    pub fn project(self: Report, output: []const u8) Snapshot {
        const report = self.parsed.value;
        var result: Snapshot = .{ .incarnation = self.incarnation() };
        result.focused = if (report.data.human) |human| human.focused_window else null;
        const output_id: ?u64 = for (report.data.monitors orelse &.{}) |m| {
            if (m.enabled and std.mem.eql(u8, output, m.name)) break m.logical_output_id;
        } else null;
        for (report.data.workspaces) |item| {
            if (item.owner != null or item.id == 0) continue;
            if (output_id != null and item.presented_output_id == output_id) result.workspace = item.id;
            if (result.workspace_count == max_records) {
                result.workspaces_truncated = true;
                continue;
            }
            result.workspaces[result.workspace_count] = .{
                .id = item.id,
                .occupied = item.mapped_window_count != 0,
                .window_count = item.mapped_window_count,
                .plan = workspacePlan(report.data, item),
            };
            result.workspace_count += 1;
        }
        for (report.data.windows) |item| {
            if (!item.mapped or item.id == 0) continue;
            if (result.workspace != item.workspace_id) continue;
            if (result.window_count == max_records) {
                result.windows_truncated = true;
                break;
            }
            var record: Snapshot.Caption = .{ .id = item.id };
            if (item.app_id.len <= record.app_id.len and std.unicode.utf8ValidateSlice(item.app_id) and
                std.mem.indexOfScalar(u8, item.app_id, 0) == null)
            {
                @memcpy(record.app_id[0..item.app_id.len], item.app_id);
                record.app_id_len = @intCast(item.app_id.len);
            }
            var label = if (item.title.len != 0) item.title else item.app_id;
            if (label.len == 0 or !std.unicode.utf8ValidateSlice(label)) label = "Untitled";
            var len = @min(label.len, record.bytes.len);
            while (len < label.len and (label[len] & 0xc0) == 0x80) len -= 1;
            for (label[0..len], record.bytes[0..len]) |ch, *dest| dest.* = if (ch < 32 or ch == 127) ' ' else ch;
            record.len = len;
            result.windows[result.window_count] = record;
            result.window_count += 1;
        }
        return result;
    }
};

fn parse(allocator: std.mem.Allocator, bytes: []const u8, output: []const u8) !Snapshot {
    const report = try Report.init(allocator, bytes);
    defer report.deinit();
    return report.project(output);
}

test "keyboard output precedes the selected output, but remembered focus does not" {
    const start =
        \\{"schema":"snowman-command/v1","ok":true,"operation":"desktop_get","serial":1,"data":{
        \\"incarnation_id":"0123456789abcdef0123456789abcdef","windows_mapped_filter":true,
        \\"monitors":[{"name":"DP-1","enabled":true,"logical_output_id":1},
        \\{"name":"HDMI-A-1","enabled":true,"logical_output_id":2}],
        \\"workspaces":[],"windows":[{"id":7,"workspace_id":2,"mapped":true,"output_id":2,"title":"Editor","app_id":"edit"}],
    ;
    const inputs = [_]struct { human: []const u8, want: []const u8 }{
        .{ .human = "\"human\":{\"target_output_id\":1,\"interaction\":{\"keyboard_focus\":{\"window_id\":7,\"mapped\":true}}}}}\n", .want = "HDMI-A-1" },
        .{ .human = "\"human\":{\"target_output_id\":1,\"focused_window\":7,\"interaction\":{\"keyboard_focus\":null}}}}\n", .want = "DP-1" },
        .{ .human = "\"human\":{\"target_output_id\":2,\"interaction\":{\"keyboard_focus\":{\"window_id\":999,\"mapped\":true}}}}}\n", .want = "HDMI-A-1" },
    };
    for (inputs) |case| {
        const bytes = try std.mem.concat(std.testing.allocator, u8, &.{ start, case.human });
        defer std.testing.allocator.free(bytes);
        const report = try Report.init(std.testing.allocator, bytes);
        defer report.deinit();
        try std.testing.expectEqualStrings(case.want, report.keyboardMonitor().?);
    }
}

test "desktop task projection uses exact output and human-owned workspaces" {
    const bytes =
        \\{"schema":"snowman-command/v1","ok":true,"operation":"desktop_get","serial":1,"data":{
        \\"incarnation_id":"0123456789abcdef0123456789abcdef","windows_mapped_filter":true,
        \\"human":{"focused_window":7},
        \\"monitors":[{"name":"left","enabled":true,"logical_output_id":4}],
        \\"workspaces":[{"id":1,"owner":null,"mapped_window_count":1,"presented_output_id":4},
        \\{"id":2,"owner":{"registration_id":3},"mapped_window_count":1,"presented_output_id":null}],
        \\"windows":[{"id":7,"workspace_id":1,"mapped":true,"title":"Editor","app_id":"edit"},
        \\{"id":8,"workspace_id":2,"mapped":true,"title":"Other","app_id":"other"}]}}
    ;
    const snapshot = try parse(std.testing.allocator, bytes ++ "\n", "left");
    try std.testing.expectEqual(@as(?u64, 1), snapshot.workspace);
    try std.testing.expectEqual(@as(?u64, 7), snapshot.focused);
    try std.testing.expect(snapshot.contains(.{ .kind = .window, .id = 7 }));
    try std.testing.expect(!snapshot.contains(.{ .kind = .workspace, .id = 2 }));
    try std.testing.expect(!snapshot.contains(.{ .kind = .window, .id = 8 }));
    try std.testing.expectEqualStrings("Editor", snapshot.windows[0].text());
}

test "taskbar overflow still locates the presented workspace beyond the visible rows" {
    const bytes =
        \\{"schema":"snowman-command/v1","ok":true,"operation":"desktop_get","serial":1,"data":{
        \\"incarnation_id":"0123456789abcdef0123456789abcdef","windows_mapped_filter":true,
        \\"monitors":[{"name":"left","enabled":true,"logical_output_id":4}],"workspaces":[],"windows":[]}}
    ;
    var report = try Report.init(std.testing.allocator, bytes ++ "\n");
    defer report.deinit();
    var workspaces: [max_records + 1]desktop.Workspace = undefined;
    var windows: [max_records + 1]desktop.Window = undefined;
    for (&workspaces, &windows, 1..) |*space, *window, id| {
        space.* = .{ .id = id, .owner = null, .mapped_window_count = 0, .presented_output_id = null };
        window.* = .{ .id = id, .workspace_id = workspaces.len, .mapped = true, .title = "Window", .app_id = "app" };
    }
    workspaces[max_records].presented_output_id = 4;
    workspaces[max_records].mapped_window_count = windows.len;
    report.parsed.value.data.workspaces = &workspaces;
    report.parsed.value.data.windows = &windows;
    const snapshot = report.project("left");
    try std.testing.expect(snapshot.workspaces_truncated and snapshot.windows_truncated);
    try std.testing.expectEqual(workspaces.len, snapshot.workspace.?);
    try std.testing.expectEqual(max_records, snapshot.window_count);
}

test "workspace plans use live work areas or the union of last-reported rectangles" {
    const bytes =
        \\{"schema":"snowman-command/v1","ok":true,"operation":"desktop_get","serial":1,"data":{
        \\"incarnation_id":"0123456789abcdef0123456789abcdef","windows_mapped_filter":true,
        \\"human":null,"monitors":[{"name":"right","enabled":true,"logical_output_id":4}],
        \\"outputs":[{"id":4,"work_area":{"x":-800,"y":16,"width":800,"height":500}}],
        \\"workspaces":[{"id":1,"owner":null,"mapped_window_count":2,"presented_output_id":4},
        \\{"id":9,"owner":null,"mapped_window_count":1,"presented_output_id":null},
        \\{"id":10,"owner":null,"mapped_window_count":20,"presented_output_id":5},
        \\{"id":11,"owner":null,"mapped_window_count":2,"presented_output_id":null},
        \\{"id":12,"owner":null,"mapped_window_count":2,"presented_output_id":null},
        \\{"id":13,"owner":null,"mapped_window_count":1,"presented_output_id":4}],
        \\"windows":[{"id":1,"workspace_id":1,"mapped":true,"title":"One","app_id":"a","output_id":4,"geometry":{"x":-800,"y":16,"width":400,"height":500}},
        \\{"id":2,"workspace_id":1,"mapped":true,"title":"Two","app_id":"b","output_id":4,"geometry":{"x":-400,"y":16,"width":400,"height":500}},
        \\{"id":3,"workspace_id":9,"mapped":true,"title":"Hidden","app_id":"c","output_id":4,"geometry":{"x":-800,"y":16,"width":800,"height":500}},
        \\{"id":4,"workspace_id":11,"mapped":true,"title":"Offscreen left","app_id":"a","output_id":null,"geometry":{"x":4300,"y":-500,"width":960,"height":1018}},
        \\{"id":5,"workspace_id":11,"mapped":true,"title":"Offscreen right","app_id":"b","output_id":null,"geometry":{"x":5260,"y":-500,"width":960,"height":1018}},
        \\{"id":6,"workspace_id":12,"mapped":true,"title":"Incomplete","app_id":"a","output_id":null,"geometry":{"x":0,"y":0,"width":960,"height":1018}},
        \\{"id":7,"workspace_id":13,"mapped":true,"title":"Outside work area","app_id":"a","output_id":4,"geometry":{"x":0,"y":16,"width":100,"height":500}}]}}
    ;
    const snapshot = try parse(std.testing.allocator, bytes ++ "\n", "right");
    const live = snapshot.workspaces[0].plan.?;
    try std.testing.expect(!live.retained);
    try std.testing.expectEqual(@as(u32, 800), live.width);
    try std.testing.expectEqual(Rect{ .x = 400, .y = 0, .width = 400, .height = 500 }, live.tiles[1]);
    try std.testing.expectEqual(@as(?Plan, null), snapshot.workspaces[1].plan);
    try std.testing.expectEqual(@as(usize, 20), snapshot.workspaces[2].window_count);
    try std.testing.expectEqual(@as(?Plan, null), snapshot.workspaces[2].plan);
    const retained = snapshot.workspaces[3].plan.?;
    try std.testing.expect(retained.retained);
    try std.testing.expectEqual(@as(u32, 1920), retained.width);
    try std.testing.expectEqual(@as(u32, 1018), retained.height);
    try std.testing.expectEqual(Rect{ .x = 0, .y = 0, .width = 960, .height = 1018 }, retained.tiles[0]);
    try std.testing.expectEqual(Rect{ .x = 960, .y = 0, .width = 960, .height = 1018 }, retained.tiles[1]);
    try std.testing.expectEqual(@as(?Plan, null), snapshot.workspaces[4].plan);
    try std.testing.expectEqual(@as(?Plan, null), snapshot.workspaces[5].plan);
}

test "focus receipts must match the exact request operation" {
    const testing = std.testing;
    const reply = try wire.reply(testing.allocator, 1, .workspace_focus, .{});
    defer testing.allocator.free(reply);
    const workspace: Command = .{ .focus = .{ .kind = .workspace, .id = 2 } };
    const window: Command = .{ .focus = .{ .kind = .window, .id = 2 } };
    const gap: Command = .{ .output_gap = .{ .output_id = 2, .gap = 0 } };
    try workspace.check(testing.allocator, reply);
    try testing.expectError(error.InvalidReply, window.check(testing.allocator, reply));
    try testing.expectError(error.InvalidReply, gap.check(testing.allocator, reply));
}

//! Read Snowman's joined view and send exact-ID focus requests on the same session.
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

/// One bounded projection of the current output's desktop state.
pub const Snapshot = struct {
    incarnation: [32]u8 = undefined,
    workspace: ?u64 = null,
    focused: ?u64 = null,
    workspaces: [max_records]WorkspaceEntry = undefined,
    workspace_count: usize = 0,
    windows: [max_records]Caption = undefined,
    window_count: usize = 0,

    const WorkspaceEntry = struct {
        id: u64,
        occupied: bool,
        window_count: usize = 0,
        origin: ?Rect = null,
        regions: [3]Rect = undefined,
        region_count: usize = 0,
        output_id: ?u64 = null,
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
        if (!std.fs.path.isAbsolute(runtime) or display.len == 0 or
            std.mem.indexOfScalar(u8, runtime, 0) != null or std.mem.indexOfAny(u8, display, "/\\\x00") != null)
            return error.DesktopEndpoint;
        const peer = try client.peerIdentity(display_fd);
        if (peer.uid != linux.geteuid()) return error.DesktopPeer;
        var result: Endpoint = .{ .path = undefined, .path_len = 0, .peer = peer };
        const path = try std.fmt.bufPrint(&result.path, "{s}/snowman-command-{s}.sock", .{ runtime, display });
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
    pub fn subscribe(self: *const Endpoint, allocator: std.mem.Allocator) !i32 {
        return self.send(allocator, .{ .schema = wire.schema, .operation = .desktop_get, .mapped = true, .follow = true });
    }

    /// Send one sticky focus request for the exact incarnation.
    pub fn focus(self: *const Endpoint, allocator: std.mem.Allocator, incarnation: [32]u8, target: Target) !i32 {
        return self.send(allocator, .{
            .schema = wire.schema,
            .operation = focusOperation(target),
            .id = target.id,
            .expect_incarnation = &incarnation,
            .policy = .sticky,
        });
    }
};

fn focusOperation(target: Target) wire.Operation {
    return switch (target.kind) {
        .workspace => .workspace_focus,
        .window => .window_focus,
    };
}

/// A focus reply must match the operation actually sent.
pub fn checkFocus(allocator: std.mem.Allocator, receipt: []const u8, target: Target) !void {
    if (!try wire.inspectReply(allocator, receipt, focusOperation(target))) return error.PanelFocusRefused;
}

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

    /// Copy this output's workspace and windows for its view.
    pub fn project(self: Report, output: []const u8) Snapshot {
        const report = self.parsed.value;
        var result: Snapshot = .{ .incarnation = report.data.incarnation_id[0..32].* };
        result.focused = if (report.data.human) |human| human.focused_window else null;
        const output_id: ?u64 = for (report.data.monitors orelse &.{}) |m| {
            if (m.enabled and std.mem.eql(u8, output, m.name)) break m.logical_output_id;
        } else null;
        for (report.data.workspaces) |item| {
            if (item.owner != null or item.id == 0) continue;
            if (output_id != null and item.presented_output_id == output_id) result.workspace = item.id;
            if (result.workspace_count == max_records) continue;
            const work_area: ?Rect = if (item.presented_output_id) |presented| for (report.data.outputs) |entry| {
                if (entry.id == presented) break entry.work_area;
            } else null else null;
            result.workspaces[result.workspace_count] = .{
                .id = item.id,
                .occupied = item.mapped_window_count != 0,
                .window_count = item.mapped_window_count,
                .origin = work_area,
                .output_id = item.presented_output_id,
            };
            result.workspace_count += 1;
        }
        for (report.data.windows) |item| {
            if (!item.mapped or item.id == 0) continue;
            // Never reconstruct an unpresented workspace from stale window positions.
            if (item.output_id != null and item.geometry != null and
                (item.scene == null or item.scene.?.layout_shown != false))
            {
                for (result.workspaces[0..result.workspace_count]) |*workspace| {
                    if (workspace.id != item.workspace_id or workspace.output_id != item.output_id) continue;
                    const area = workspace.origin orelse break;
                    if (workspace.window_count > workspace.regions.len or workspace.region_count >= workspace.window_count) break;
                    const rect = item.geometry.?;
                    const x = @as(i64, rect.x) - area.x;
                    const y = @as(i64, rect.y) - area.y;
                    if (x < 0 or y < 0 or x > std.math.maxInt(i32) or y > std.math.maxInt(i32) or rect.width == 0 or rect.height == 0 or
                        x + rect.width > area.width or y + rect.height > area.height) break;
                    workspace.regions[workspace.region_count] = .{
                        .x = @intCast(x),
                        .y = @intCast(y),
                        .width = rect.width,
                        .height = rect.height,
                    };
                    workspace.region_count += 1;
                    break;
                }
            }
            if (result.workspace != item.workspace_id or result.window_count == max_records) continue;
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

test "floor plans project only current output geometry and preserve exact dense counts" {
    const bytes =
        \\{"schema":"snowman-command/v1","ok":true,"operation":"desktop_get","serial":1,"data":{
        \\"incarnation_id":"0123456789abcdef0123456789abcdef","windows_mapped_filter":true,
        \\"human":null,"monitors":[{"name":"right","enabled":true,"logical_output_id":4}],
        \\"outputs":[{"id":4,"work_area":{"x":-800,"y":16,"width":800,"height":500}}],
        \\"workspaces":[{"id":1,"owner":null,"mapped_window_count":2,"presented_output_id":4},
        \\{"id":9,"owner":null,"mapped_window_count":1,"presented_output_id":null},
        \\{"id":10,"owner":null,"mapped_window_count":20,"presented_output_id":5}],
        \\"windows":[{"id":1,"workspace_id":1,"mapped":true,"title":"One","app_id":"a","output_id":4,"geometry":{"x":-800,"y":16,"width":400,"height":500}},
        \\{"id":2,"workspace_id":1,"mapped":true,"title":"Two","app_id":"b","output_id":4,"geometry":{"x":-400,"y":16,"width":400,"height":500}},
        \\{"id":3,"workspace_id":9,"mapped":true,"title":"Hidden","app_id":"c","output_id":4,"geometry":{"x":-800,"y":16,"width":800,"height":500}}]}}
    ;
    const snapshot = try parse(std.testing.allocator, bytes ++ "\n", "right");
    try std.testing.expectEqual(@as(usize, 2), snapshot.workspaces[0].region_count);
    try std.testing.expectEqual(Rect{ .x = 400, .y = 0, .width = 400, .height = 500 }, snapshot.workspaces[0].regions[1]);
    try std.testing.expectEqual(@as(usize, 0), snapshot.workspaces[1].region_count);
    try std.testing.expectEqual(@as(usize, 20), snapshot.workspaces[2].window_count);
}

test "focus receipts must match the exact request operation" {
    const testing = std.testing;
    const reply = try wire.reply(testing.allocator, 1, .workspace_focus, .{});
    defer testing.allocator.free(reply);
    try checkFocus(testing.allocator, reply, .{ .kind = .workspace, .id = 2 });
    try testing.expectError(error.InvalidReply, checkFocus(testing.allocator, reply, .{ .kind = .window, .id = 2 }));
}

//! Read Snowman's joined view and send exact-ID focus requests on the same session.
const std = @import("std");
const linux = std.os.linux;

const schema = "snowman-command/v1";
const Peer = extern struct { pid: i32, uid: u32, gid: u32 };
const max_records = 32;

/// Exact human workspace or mapped window identity.
pub const Target = struct {
    kind: enum { workspace, window },
    id: u64,
};

const Rect = struct { x: i32, y: i32, width: u32, height: u32 };
const Workspace = struct {
    id: u64,
    owner: ?struct {},
    mapped_window_count: usize,
    presented_output_id: ?u64,
};
const Output = struct { id: u64, work_area: Rect };

const Window = struct {
    id: u64,
    workspace_id: u64,
    mapped: bool,
    title: []const u8,
    app_id: []const u8,
    output_id: ?u64 = null,
    geometry: ?Rect = null,
    scene: ?struct { layout_shown: ?bool = null } = null,
};

const Joined = struct {
    schema: []const u8,
    ok: bool,
    operation: []const u8,
    data: struct {
        incarnation_id: []const u8,
        windows_mapped_filter: bool,
        windows: []Window,
        workspaces: []const Workspace,
        outputs: []const Output = &.{},
        monitors: []const struct { name: []const u8, enabled: bool, logical_output_id: ?u64 },
        human: ?struct { focused_window: ?u64 },
    },
};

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
    address: linux.sockaddr.un,
    pid: i32,

    /// Derive the endpoint without searching other sessions.
    pub fn init(env: *const std.process.Environ.Map, display_fd: i32) !Endpoint {
        const runtime = env.get("XDG_RUNTIME_DIR") orelse return error.DesktopEndpoint;
        const display = env.get("WAYLAND_DISPLAY") orelse return error.DesktopEndpoint;
        if (!std.fs.path.isAbsolute(runtime) or display.len == 0 or
            std.mem.indexOfScalar(u8, runtime, 0) != null or std.mem.indexOfAny(u8, display, "/\\\x00") != null)
            return error.DesktopEndpoint;
        var address: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
        var bytes: [@sizeOf(@FieldType(linux.sockaddr.un, "path")) - 1]u8 = undefined;
        const path = try std.fmt.bufPrint(&bytes, "{s}/snowman-command-{s}.sock", .{ runtime, display });
        @memcpy(address.path[0..path.len], path);
        return .{ .address = address, .pid = try peer(display_fd) };
    }

    fn send(self: *const Endpoint, packet: []const u8) !i32 {
        const raw = linux.socket(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.CLOEXEC | linux.SOCK.NONBLOCK, 0);
        if (linux.errno(raw) != .SUCCESS) return error.DesktopSocket;
        const fd: i32 = @intCast(raw);
        errdefer close(fd);
        if (linux.errno(linux.connect(fd, &self.address, @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.DesktopConnect;
        if (try peer(fd) != self.pid) return error.DesktopPeer;
        const count = linux.sendto(fd, packet.ptr, packet.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
        if (linux.errno(count) != .SUCCESS or count != packet.len) return error.DesktopSend;
        return fd;
    }

    /// Open one joined desktop watch, returning its owned descriptor.
    pub fn subscribe(self: *const Endpoint) !i32 {
        return self.send("{\"schema\":\"snowman-command/v1\",\"operation\":\"desktop_get\",\"mapped\":true,\"follow\":true}");
    }

    /// Send one sticky focus request for the exact incarnation.
    pub fn focus(self: *const Endpoint, incarnation: [32]u8, target: Target) !i32 {
        var packet: [256]u8 = undefined;
        return self.send(try std.fmt.bufPrint(
            &packet,
            "{{\"schema\":\"{s}\",\"operation\":\"{s}\",\"id\":{d},\"expect_incarnation\":\"{s}\",\"policy\":\"sticky\"}}",
            .{ schema, if (target.kind == .workspace) "workspace_focus" else "window_focus", target.id, &incarnation },
        ));
    }
};

fn peer(fd: i32) !i32 {
    var facts: Peer = undefined;
    var len: linux.socklen_t = @sizeOf(Peer);
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&facts), &len)) != .SUCCESS or
        len != @sizeOf(Peer) or facts.uid != linux.geteuid() or facts.pid <= 0) return error.DesktopPeer;
    return facts.pid;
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

/// Borrow one complete response or report that it is not ready.
pub fn receive(fd: i32, buffer: []u8) !?[]const u8 {
    const n = linux.recvfrom(fd, buffer.ptr, buffer.len, linux.MSG.DONTWAIT | linux.MSG.TRUNC, null, null);
    switch (linux.errno(n)) {
        .AGAIN, .INTR => return null,
        .SUCCESS => {},
        else => return error.DesktopReceive,
    }
    if (n == 0) return error.DesktopDisconnected;
    if (n > buffer.len) return error.DesktopFrameTooLarge;
    return buffer[0..n];
}

/// Parsed once per watch receipt and projected separately for each layer.
pub const Report = struct {
    parsed: std.json.Parsed(Joined),

    /// Validate the receipt and normalize focus-independent window order.
    pub fn init(allocator: std.mem.Allocator, bytes: []const u8) !Report {
        const parsed = try std.json.parseFromSlice(Joined, allocator, bytes, .{ .ignore_unknown_fields = true });
        errdefer parsed.deinit();
        const report = parsed.value;
        if (!report.ok or !std.mem.eql(u8, schema, report.schema) or !std.mem.eql(u8, "desktop_get", report.operation) or
            !report.data.windows_mapped_filter or report.data.incarnation_id.len != 32) return error.DesktopReceipt;
        for (report.data.incarnation_id) |ch| if (!std.ascii.isDigit(ch) and (ch < 'a' or ch > 'f')) return error.DesktopReceipt;
        std.mem.sort(Window, report.data.windows, {}, struct {
            fn less(_: void, a: Window, b: Window) bool {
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
        const output_id: ?u64 = for (report.data.monitors) |m| {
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
        \\{"schema":"snowman-command/v1","ok":true,"operation":"desktop_get","data":{
        \\"incarnation_id":"0123456789abcdef0123456789abcdef","windows_mapped_filter":true,
        \\"human":{"focused_window":7},
        \\"monitors":[{"name":"left","enabled":true,"logical_output_id":4}],
        \\"workspaces":[{"id":1,"owner":null,"mapped_window_count":1,"presented_output_id":4},
        \\{"id":2,"owner":{"registration_id":3},"mapped_window_count":1,"presented_output_id":null}],
        \\"windows":[{"id":7,"workspace_id":1,"mapped":true,"title":"Editor","app_id":"edit"},
        \\{"id":8,"workspace_id":2,"mapped":true,"title":"Other","app_id":"other"}]}}
    ;
    const snapshot = try parse(std.testing.allocator, bytes, "left");
    try std.testing.expectEqual(@as(?u64, 1), snapshot.workspace);
    try std.testing.expectEqual(@as(?u64, 7), snapshot.focused);
    try std.testing.expect(snapshot.contains(.{ .kind = .window, .id = 7 }));
    try std.testing.expect(!snapshot.contains(.{ .kind = .workspace, .id = 2 }));
    try std.testing.expect(!snapshot.contains(.{ .kind = .window, .id = 8 }));
    try std.testing.expectEqualStrings("Editor", snapshot.windows[0].text());
}

test "floor plans project only current output geometry and preserve exact dense counts" {
    const bytes =
        \\{"schema":"snowman-command/v1","ok":true,"operation":"desktop_get","data":{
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
    const snapshot = try parse(std.testing.allocator, bytes, "right");
    try std.testing.expectEqual(@as(usize, 2), snapshot.workspaces[0].region_count);
    try std.testing.expectEqual(Rect{ .x = 400, .y = 0, .width = 400, .height = 500 }, snapshot.workspaces[0].regions[1]);
    try std.testing.expectEqual(@as(usize, 0), snapshot.workspaces[1].region_count);
    try std.testing.expectEqual(@as(usize, 20), snapshot.workspaces[2].window_count);
}

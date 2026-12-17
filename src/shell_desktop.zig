//! The optional shell desktop collections follow Snowman's existing same-session
//! command watch. One nonblocking seqpacket, no helper, poll timer or index.
const std = @import("std");
const linux = std.os.linux;
const nav = @import("picker/navigator.zig");
const abi = @import("shell_composition.zig");
const request = "{\"schema\":\"snowman-command/v1\",\"operation\":\"desktop_get\",\"mapped\":true,\"follow\":true}";
const max_frame = 64 * 1024;
const Peer = extern struct { pid: i32, uid: u32, gid: u32 };

/// Exact source identity and bounded display text, never keyed by caption or position.
pub const Record = struct {
    id: nav.StableId,
    title: nav.Title,
};

/// One admitted ordered projection of native observations. Whole snapshots replace
/// the prior projection atomically; identities survive reordering by value.
pub const Collection = struct {
    records: [abi.max_nodes]Record = undefined,
    count: usize = 0,
    incarnation: ?[32]u8 = null,

    /// Project the existing navigator's focus-sorted, validated records.
    pub fn fromSnapshot(snapshot: *const nav.Snapshot, limit: usize) !Collection {
        if (limit == 0 or limit > abi.max_nodes) return error.WindowLimit;
        var result: Collection = .{ .count = @min(limit, snapshot.count), .incarnation = snapshot.snowman_incarnation };
        for (snapshot.slice()[0..result.count], result.records[0..result.count]) |*window, *record| {
            record.* = .{ .id = window.stable_id, .title = if (window.title.len != 0) window.title else try nav.Title.display(if (window.app_id.len != 0) window.app_id.slice() else "Window") };
        }
        return result;
    }

    /// One-based template slot; zero and rows beyond the projection have no record.
    pub fn at(self: *const Collection, slot: u32) ?*const Record {
        if (slot == 0 or slot > self.count) return null;
        return &self.records[slot - 1];
    }

    /// Compare the visible identity and text, not incidental compositor geometry.
    pub fn sameAt(self: *const Collection, other: *const Collection, slot: u32) bool {
        const a = self.at(slot) orelse return other.at(slot) == null;
        const b = other.at(slot) orelse return false;
        return std.meta.eql(self.incarnation, other.incarnation) and
            std.mem.eql(u8, a.id.slice(), b.id.slice()) and std.mem.eql(u8, a.title.slice(), b.title.slice());
    }
};

/// Both native record projections share one exact incarnation and watch packet.
pub const Desktop = struct {
    // The incarnation is carried even when no window rows are requested.
    windows: Collection = .{},
    workspaces: nav.WorkspaceSnapshot = .{},

    /// Effective workspace fill, resolved per output from the same snapshot.
    pub fn workspaceColor(self: *const Desktop, n: *const abi.Node, name: []const u8) u32 {
        const record = self.workspaces.at(n.record_slot) orelse return n.color;
        return if (self.workspaces.activeOn(record, name)) n.active_color else if (record.occupied) n.occupied_color else n.color;
    }

    /// Compare only visible identity and effective style, not unrelated state.
    pub fn sameWorkspaceAt(self: *const Desktop, other: *const Desktop, n: *const abi.Node, name: []const u8) bool {
        const a = self.workspaces.at(n.record_slot) orelse return other.workspaces.at(n.record_slot) == null;
        const b = other.workspaces.at(n.record_slot) orelse return false;
        return std.meta.eql(self.windows.incarnation, other.windows.incarnation) and a.id == b.id and
            self.workspaceColor(n, name) == other.workspaceColor(n, name);
    }
};

fn peer(fd: i32) !Peer {
    var result: Peer = undefined;
    var len: linux.socklen_t = @sizeOf(Peer);
    if (linux.errno(linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&result), &len)) != .SUCCESS or
        len != @sizeOf(Peer) or result.uid != linux.geteuid() or result.pid <= 0) return error.WindowPeer;
    return result;
}

fn closeFd(fd: i32) void {
    switch (linux.errno(linux.close(fd))) {
        .SUCCESS, .INTR => {},
        else => |err| std.log.warn("window watch close failed: {t}", .{err}),
    }
}

/// The adopted descriptor belongs exclusively to the resident's named poll slot.
pub const Watch = struct {
    fd: i32,
    limit: usize,
    workspace_limit: usize = 0,
    deadline: ?u64,
    current: Desktop = .{},

    /// Select the same Snowman endpoint as its CLI and prove the command and
    /// Wayland sockets are served by the same local process. Never route-hunt.
    pub fn open(init: std.process.Init, display_fd: i32, limit: usize, workspace_limit: usize, now: u64) !Watch {
        if (limit > abi.max_nodes or workspace_limit > abi.max_nodes or (limit == 0 and workspace_limit == 0)) return error.DesktopCollectionLimit;
        if (nav.backendForSession(init.environ_map.get("XDG_SESSION_DESKTOP")) != .snowman) return error.UnsupportedWindowProvider;
        const runtime = init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.WindowEndpoint;
        const display = init.environ_map.get("WAYLAND_DISPLAY") orelse return error.WindowEndpoint;
        if (!std.fs.path.isAbsolute(runtime) or display.len == 0 or std.mem.indexOfAny(u8, display, "/\\\x00") != null) return error.WindowEndpoint;
        var address: linux.sockaddr.un = .{ .family = linux.AF.UNIX, .path = @splat(0) };
        var path: [@sizeOf(@FieldType(linux.sockaddr.un, "path")) - 1]u8 = undefined;
        const name = try std.fmt.bufPrint(&path, "{s}/snowman-command-{s}.sock", .{ runtime, display });
        if (std.mem.indexOfScalar(u8, name, 0) != null) return error.WindowEndpoint;
        @memcpy(address.path[0..name.len], name);
        const raw = linux.socket(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(raw) != .SUCCESS) return error.WindowSocket;
        const fd: i32 = @intCast(raw);
        errdefer closeFd(fd);
        // The local endpoint is either immediately available or refused; no blocking
        // connect/retry while owning the UI loop.
        if (linux.errno(linux.connect(fd, &address, @sizeOf(linux.sockaddr.un))) != .SUCCESS) return error.WindowConnect;
        if ((try peer(fd)).pid != (try peer(display_fd)).pid) return error.WindowPeerMismatch;
        const sent = linux.sendto(fd, request.ptr, request.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
        if (linux.errno(sent) != .SUCCESS or sent != request.len) return error.WindowSubscribe;
        return .{ .fd = fd, .limit = limit, .workspace_limit = workspace_limit, .deadline = now + 2000 };
    }

    /// Retire the descriptor exactly once; kernels also close it on process death.
    pub fn close(self: *Watch) void {
        closeFd(self.fd);
        self.fd = -1;
    }

    /// Consume one complete bounded packet per ready turn. No partial or oversized
    /// snapshot can enter composition; a new incarnation on this fd is refused.
    pub fn receive(self: *const Watch, allocator: std.mem.Allocator) !?Desktop {
        var bytes: [max_frame]u8 = undefined;
        const n = linux.recvfrom(self.fd, &bytes, bytes.len, linux.MSG.DONTWAIT | linux.MSG.TRUNC, null, null);
        switch (linux.errno(n)) {
            .AGAIN, .INTR => return null,
            .SUCCESS => {},
            else => return error.WindowReceive,
        }
        if (n == 0) return error.WindowWatchClosed;
        if (n > bytes.len) return error.WindowPacketTooLong;
        const frame = bytes[0..n];
        var next: Desktop = .{};
        const snapshot = (if (self.workspace_limit != 0)
            nav.parseSnowmanJoined(allocator, frame, &next.workspaces)
        else
            nav.parseSnowman(allocator, frame)) catch |err| {
            if (try nav.snowmanFailure(allocator, frame)) |failure| {
                failure.log(allocator, "desktop_watch");
                return error.WindowWatchRejected;
            }
            return err;
        };
        if (self.current.windows.incarnation != null and !std.meta.eql(self.current.windows.incarnation, snapshot.snowman_incarnation)) return error.WindowIncarnationChanged;
        next.windows = if (self.limit != 0) try Collection.fromSnapshot(&snapshot, self.limit) else .{ .incarnation = snapshot.snowman_incarnation };
        next.workspaces.count = @min(next.workspaces.count, self.workspace_limit);
        return next;
    }
};

test "keyed projection distinguishes duplicate labels and reordering, ignores geometry" {
    const t = std.testing;
    const inc = "0123456789abcdef0123456789abcdef";
    var a: Collection = .{ .count = 2, .incarnation = inc.* };
    a.records[0] = .{ .id = try nav.StableId.exact("1"), .title = try nav.Title.exact("Same") };
    a.records[1] = .{ .id = try nav.StableId.exact("2"), .title = try nav.Title.exact("Same") };
    var b = a;
    try t.expect(a.sameAt(&b, 1) and a.sameAt(&b, 2) and a.sameAt(&b, 3));
    std.mem.swap(Record, &b.records[0], &b.records[1]);
    try t.expect(!a.sameAt(&b, 1) and !a.sameAt(&b, 2) and a.sameAt(&b, 3));
    b = a;
    b.records[1].title = try nav.Title.exact("Renamed");
    try t.expect(a.sameAt(&b, 1) and !a.sameAt(&b, 2));
    b = a;
    b.incarnation = "fedcba9876543210fedcba9876543210".*;
    try t.expect(!a.sameAt(&b, 1));
    b.count = 0;
    try t.expect(!a.sameAt(&b, 1) and a.sameAt(&b, 3));
}

test "watch receives a complete snapshot or refuses an oversized or malformed packet" {
    const t = std.testing;
    var pair: [2]i32 = undefined;
    try t.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.SEQPACKET | linux.SOCK.NONBLOCK | linux.SOCK.CLOEXEC, 0, &pair)));
    defer closeFd(pair[1]);
    var watch: Watch = .{ .fd = pair[0], .limit = 2, .deadline = 2000 };
    defer watch.close();
    try t.expect((try watch.receive(t.allocator)) == null);
    const empty = "{\"schema\":\"snowman-command/v1\",\"ok\":true,\"operation\":\"desktop_get\",\"serial\":1,\"data\":{\"incarnation_id\":\"0123456789abcdef0123456789abcdef\",\"windows_mapped_filter\":true,\"windows\":[],\"human\":{\"focused_window\":null,\"recent_window_count\":0,\"recent_window_ids\":[]}}}";
    try t.expectEqual(empty.len, linux.sendto(pair[1], empty.ptr, empty.len, linux.MSG.NOSIGNAL, null, 0));
    watch.current = (try watch.receive(t.allocator)).?;
    try t.expectEqual(@as(usize, 0), watch.current.windows.count);
    try t.expect(watch.current.windows.incarnation != null);
    const bad = "{}";
    try t.expectEqual(bad.len, linux.sendto(pair[1], bad.ptr, bad.len, linux.MSG.NOSIGNAL, null, 0));
    try t.expectError(error.CompositorReplyMalformed, watch.receive(t.allocator));
    const large: [max_frame + 1]u8 = @splat('x');
    try t.expectEqual(large.len, linux.sendto(pair[1], &large, large.len, linux.MSG.NOSIGNAL, null, 0));
    try t.expectError(error.WindowPacketTooLong, watch.receive(t.allocator));
}

//! Resident-only event-driven projection of authenticated SNI registrations.
const std = @import("std");
const linux = std.os.linux;
const watcher = @import("watcher.zig");
const host = @import("host.zig");

/// One stable heap owner, one bounded worker at a time, no periodic wake.
pub const Feed = struct {
    fd: i32,
    limit: usize,
    snapshot: host.Snapshot = .{},
    revision: u64 = 0,
    current: bool = false,
    seen_revision: ?u64 = null,
    seen_membership: ?u64 = null,
    state: []const u8 = "waiting",
    items: [watcher.max_items]watcher.Item = undefined,
    item_count: usize = 0,
    job_revision: u64 = 0,
    worker: ?std.Thread = null,
    canceled: std.atomic.Value(bool) = .init(false),
    ready: std.atomic.Value(bool) = .init(false),
    result: ?host.Snapshot = null,

    /// Own the completion descriptor only for a declared tray collection.
    pub fn init(limit: usize) !Feed {
        const fd = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
        if (linux.errno(fd) != .SUCCESS) return error.TrayCompletionUnavailable;
        return .{ .fd = @intCast(fd), .limit = limit };
    }

    /// Stop and join the bounded fetch before retiring its descriptor and data.
    pub fn deinit(self: *Feed) void {
        self.canceled.store(true, .release);
        if (self.worker) |worker| worker.join();
        if (self.result) |*result| result.deinit(std.heap.page_allocator);
        self.snapshot.deinit(std.heap.page_allocator);
        if (linux.errno(linux.close(self.fd)) != .SUCCESS) std.log.warn("panel tray completion close failed", .{});
    }

    /// Main-thread reconciliation: membership changes blank old targets immediately;
    /// metadata changes keep the last pixels but disarm input until a fresh result.
    pub fn advance(self: *Feed, service: *const watcher.Watcher) bool {
        const before = self.revision;
        if (self.seen_revision != service.revision) {
            self.seen_revision = service.revision;
            self.current = false;
            self.state = "waiting";
            self.canceled.store(true, .release);
            if (self.seen_membership != service.membership) {
                self.seen_membership = service.membership;
                if (self.snapshot.count != 0) {
                    self.snapshot.deinit(std.heap.page_allocator);
                    self.revision +%= 1;
                }
            }
        }
        if (self.worker != null and self.ready.load(.acquire)) {
            self.worker.?.join();
            self.worker = null;
            self.ready.store(false, .release);
            var counter: u64 = 0;
            const read = linux.read(self.fd, std.mem.asBytes(&counter).ptr, @sizeOf(u64));
            if (linux.errno(read) != .SUCCESS or read != @sizeOf(u64)) std.log.warn("panel tray completion read failed", .{});
            if (self.result) |*next| {
                if (self.job_revision == service.revision) {
                    var changed = self.snapshot.count != next.count;
                    for (0..next.count) |i| if (!self.snapshot.sameAt(next, i)) {
                        changed = true;
                        break;
                    };
                    self.snapshot.deinit(std.heap.page_allocator);
                    self.snapshot = next.*;
                    self.result = null;
                    if (changed) self.revision +%= 1;
                    self.current = true;
                    self.state = "active";
                } else {
                    next.deinit(std.heap.page_allocator);
                    self.result = null;
                }
            } else if (self.job_revision == service.revision) {
                self.state = "failed";
            }
        }
        if (self.worker == null and !self.current and !std.mem.eql(u8, self.state, "failed")) {
            const items = service.registrations();
            if (items.len == 0) {
                self.current = true;
                self.state = "active";
            } else {
                self.item_count = items.len;
                @memcpy(self.items[0..items.len], items);
                self.job_revision = service.revision;
                self.canceled.store(false, .release);
                self.worker = std.Thread.spawn(.{}, fetch, .{self}) catch |err| blk: {
                    std.log.warn("panel tray worker unavailable: {t}", .{err});
                    self.state = "failed";
                    break :blk null;
                };
            }
        }
        return self.revision != before;
    }

    /// Dispatch without consulting a position or a well-known bus name.
    /// A pending refresh intentionally disarms the previous visual snapshot.
    pub fn activate(self: *const Feed, service: *watcher.Watcher, id: u32) !void {
        if (!self.current or self.seen_revision != service.revision) return error.TraySnapshotStale;
        const item = self.snapshot.find(id) orelse return error.TrayItemRetired;
        if (item.item_is_menu) return error.TrayMenuUnavailable;
        try service.activate(id, item.freedesktop());
    }

    fn fetch(self: *Feed) void {
        self.result = host.Snapshot.readRegistered(std.heap.page_allocator, self.items[0..self.item_count], self.limit, &self.canceled) catch |err| blk: {
            std.log.warn("panel tray fetch failed: {t}", .{err});
            break :blk null;
        };
        self.ready.store(true, .release);
        const counter: u64 = 1;
        const bytes = std.mem.asBytes(&counter);
        for (0..4) |_| {
            const result = linux.write(self.fd, bytes.ptr, bytes.len);
            switch (linux.errno(result)) {
                .SUCCESS, .AGAIN => return,
                .INTR => continue,
                else => break,
            }
        }
        std.log.warn("panel tray completion wake failed", .{});
    }
};

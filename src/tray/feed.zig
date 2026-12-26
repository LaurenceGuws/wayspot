//! Resident-only event-driven projection of authenticated SNI registrations.
const std = @import("std");
const linux = std.os.linux;
const watcher = @import("watcher.zig");
const host = @import("host.zig");
const dbus_menu = @import("menu.zig");

/// One deliberately opened menu; the generation is local, not a D-Bus revision.
pub const MenuSnapshot = struct {
    item_id: u32,
    generation: u64,
    depth: u8 = 0,
    layout: dbus_menu.Menu,
};

const MenuTarget = struct {
    item: watcher.Item,
    path: [160:0]u8,
    path_len: usize,

    fn menuPath(self: *const MenuTarget) [:0]const u8 {
        return self.path[0..self.path_len :0];
    }

    fn registered(self: *const MenuTarget, service: *const watcher.Watcher) bool {
        for (service.registrations()) |*item| {
            if (std.meta.eql(item.*, self.item)) return true;
        }
        return false;
    }
};

/// Maximum simultaneously visible tray menu levels, including the root.
pub const menu_levels = 8;

/// A menu navigation request; Back is not an application-supplied row ID.
pub const Direction = union(enum) { child: i32, back };

const OpenMenu = struct {
    target: MenuTarget,
    watch: ?dbus_menu.Watch = null,
    snapshot: ?MenuSnapshot = null,
    parents: [menu_levels]i32 = @splat(0),
    depth: usize = 0,
};

const MenuJob = struct {
    target: MenuTarget,
    generation: u64,
    operation: union(enum) {
        open,
        refresh: i32,
        navigate: struct { layout: dbus_menu.Menu, parent: i32, depth: usize },
        click: struct { layout: dbus_menu.Menu, id: i32 },
    },
};

const MenuResult = struct {
    watch: ?dbus_menu.Watch = null,
    layout: dbus_menu.Menu,

    fn deinit(self: *MenuResult) void {
        if (self.watch) |*watch| watch.deinit();
    }
};

/// One stable heap owner, one bounded worker at a time, no periodic wake.
pub const Feed = struct {
    fd: i32,
    limit: usize,
    icons: ?host.IconSource = null,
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
    open_menu: ?OpenMenu = null,
    menu_generation: u64 = 0,
    menu_job: ?MenuJob = null,
    menu_result: ?MenuResult = null,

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
        if (self.menu_result) |*result| result.deinit();
        self.closeMenu();
        self.snapshot.deinit(std.heap.page_allocator);
        if (linux.errno(linux.close(self.fd)) != .SUCCESS) std.log.warn("panel tray completion close failed", .{});
    }

    /// Main-thread reconciliation: membership changes blank old targets immediately;
    /// metadata changes keep the last pixels but disarm input until a fresh result.
    pub fn advance(self: *Feed, service: *const watcher.Watcher) bool {
        const before = self.revision;
        if (self.open_menu) |*open| {
            if (!open.target.registered(service)) self.closeMenu();
        }
        self.observeMenu();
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
            if (self.menu_job) |*job| {
                self.completeMenu(service, job);
                self.menu_job = null;
            } else if (self.result) |*next| {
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
        if (self.current) self.scheduleOpenMenu();
        return self.revision != before;
    }

    /// Dispatch without consulting a position or a well-known bus name.
    /// A pending refresh intentionally disarms the previous visual snapshot.
    pub fn activate(self: *const Feed, service: *watcher.Watcher, id: u32) !void {
        if (!self.current or self.seen_revision != service.revision) return error.TraySnapshotStale;
        const item = self.snapshot.find(id) orelse return error.TrayItemRetired;
        if (!item.canActivate()) return error.TrayMenuUnavailable;
        try service.activate(id, item.freedesktop());
    }

    /// Borrow only the ready menu. Layout signals withdraw the prior generation immediately.
    pub fn menu(self: *const Feed) ?*const MenuSnapshot {
        const open = if (self.open_menu) |*value| value else return null;
        return if (open.snapshot) |*snapshot| snapshot else null;
    }

    /// Poll the selected application's exact signals while its menu is open.
    pub fn menuFd(self: *const Feed) i32 {
        const open = if (self.open_menu) |*value| value else return -1;
        return if (open.watch) |watch| watch.fd else -1;
    }

    /// Identify the active registration even before its first layout arrives.
    pub fn menuItem(self: *const Feed) ?u32 {
        return if (self.open_menu) |open| open.target.item.id else null;
    }

    /// Retire this exact menu when its visual owner disappears.
    pub fn dismissMenu(self: *Feed, item: u32) void {
        if (self.menuItem() == item) self.closeMenu();
    }

    /// Toggle a top-level menu by exact current tray registration.
    pub fn openMenu(self: *Feed, service: *const watcher.Watcher, id: u32) !void {
        if (!self.current or self.seen_revision != service.revision) return error.TraySnapshotStale;
        const entry = self.snapshot.find(id) orelse return error.TrayItemRetired;
        if (entry.menuPath().len == 0) return error.TrayMenuUnavailable;
        for (service.registrations()) |item| {
            if (item.id != id) continue;
            if (self.open_menu) |*open| {
                const same_item = open.target.item.id == id;
                self.closeMenu();
                if (same_item) return;
            }
            if (self.menu_generation == std.math.maxInt(i64)) return error.TrayMenuGenerationExhausted;
            self.menu_generation += 1;
            self.open_menu = .{ .target = .{ .item = item, .path = entry.menu_path, .path_len = entry.menu_len } };
            self.scheduleOpenMenu();
            return;
        }
        return error.TrayItemRetired;
    }

    /// Accept only one still-enabled row from the exact painted menu generation.
    pub fn invokeMenu(self: *Feed, service: *const watcher.Watcher, item_id: u32, generation: u64, row_id: i32) !void {
        self.observeMenu();
        if (!self.current or self.seen_revision != service.revision) return error.TraySnapshotStale;
        self.scheduleOpenMenu();
        const open = if (self.open_menu) |*value| value else return error.TrayMenuUnavailable;
        if (!open.target.registered(service) or !self.menuPathMatches(&open.target)) return error.TrayMenuStale;
        const visible = if (open.snapshot) |*value| value else return error.TrayMenuStale;
        if (visible.item_id != item_id or visible.generation != generation or generation != self.menu_generation) return error.TrayMenuStale;
        if (!admittedRow(&visible.layout, row_id)) return error.TrayMenuSelectionInvalid;
        if (self.worker != null) return error.TrayMenuBusy;
        const job: MenuJob = .{
            .target = open.target,
            .generation = generation,
            .operation = .{ .click = .{ .layout = visible.layout, .id = row_id } },
        };
        try self.startMenuJob(job);
        self.closeMenu();
    }

    /// Resolve a submenu or its parent without emitting a clicked event.
    /// The worker rechecks the painted layout before querying the new parent.
    pub fn navigateMenu(self: *Feed, service: *const watcher.Watcher, item: u32, generation: u64, direction: Direction) !void {
        self.observeMenu();
        if (!self.current or self.seen_revision != service.revision or self.worker != null) return error.TrayMenuStale;
        const open = if (self.open_menu) |*value| value else return error.TrayMenuUnavailable;
        if (!open.target.registered(service) or !self.menuPathMatches(&open.target)) return error.TrayMenuStale;
        const shown = if (open.snapshot) |*value| value else return error.TrayMenuStale;
        if (shown.item_id != item or shown.generation != generation) return error.TrayMenuStale;
        var depth = open.depth;
        const parent = switch (direction) {
            .back => back: {
                if (depth == 0) return error.TrayMenuSelectionInvalid;
                depth -= 1;
                break :back open.parents[depth];
            },
            .child => |row_id| child: {
                if (row_id <= 0 or depth + 1 >= menu_levels or std.mem.indexOfScalar(i32, open.parents[0 .. depth + 1], row_id) != null)
                    return error.TrayMenuSelectionInvalid;
                for (shown.layout.rows[0..shown.layout.count]) |row| {
                    if (row.id != row_id or !row.enabled or !row.visible or row.separator or !row.submenu) continue;
                    depth += 1;
                    break :child row_id;
                }
                return error.TrayMenuSelectionInvalid;
            },
        };
        if (self.menu_generation == std.math.maxInt(i64)) return error.TrayMenuGenerationExhausted;
        const next = self.menu_generation + 1;
        try self.startMenuJob(.{ .target = open.target, .generation = next, .operation = .{
            .navigate = .{ .layout = shown.layout, .parent = parent, .depth = depth },
        } });
        self.menu_generation = next;
        // Keep the old page painted until the replacement is ready. It is
        // already inert: the worker is active and the generation advanced.
    }

    fn admittedRow(layout: *const dbus_menu.Menu, id: i32) bool {
        for (layout.rows[0..layout.count]) |*row| {
            if (row.id == id) return row.enabled and row.visible and !row.separator and !row.submenu;
        }
        return false;
    }

    fn menuPathMatches(self: *const Feed, target: *const MenuTarget) bool {
        const entry = self.snapshot.find(target.item.id) orelse return false;
        return std.mem.eql(u8, target.menuPath(), entry.menuPath());
    }

    fn closeMenu(self: *Feed) void {
        if (self.open_menu) |*open| {
            if (open.watch) |*watch| watch.deinit();
            if (open.snapshot != null) self.revision +%= 1;
        }
        self.open_menu = null;
    }

    fn observeMenu(self: *Feed) void {
        const open = if (self.open_menu) |*value| value else return;
        const watch = if (open.watch) |*value| value else return;
        switch (watch.advance()) {
            .none => {},
            .lost => self.closeMenu(),
            .refresh => {
                if (self.menu_generation == std.math.maxInt(i64)) {
                    self.closeMenu();
                    return;
                }
                self.menu_generation += 1;
                if (open.snapshot != null) {
                    open.snapshot = null;
                    self.revision +%= 1;
                }
            },
        }
    }

    fn scheduleOpenMenu(self: *Feed) void {
        if (self.worker != null) return;
        const open = if (self.open_menu) |*value| value else return;
        if (!self.menuPathMatches(&open.target)) {
            self.closeMenu();
            return;
        }
        if (open.snapshot != null) return;
        self.startMenuJob(.{
            .target = open.target,
            .generation = self.menu_generation,
            .operation = if (open.watch == null) .open else .{ .refresh = open.parents[open.depth] },
        }) catch |err| {
            self.closeMenu();
            std.log.warn("tray menu worker unavailable: {t}", .{err});
        };
    }

    fn startMenuJob(self: *Feed, job: MenuJob) !void {
        std.debug.assert(self.worker == null and self.menu_job == null and self.menu_result == null);
        self.menu_job = job;
        errdefer self.menu_job = null;
        self.worker = try std.Thread.spawn(.{}, fetch, .{self});
    }

    fn completeMenu(self: *Feed, service: *const watcher.Watcher, job: *const MenuJob) void {
        defer if (self.menu_result) |*result| {
            result.deinit();
            self.menu_result = null;
        };
        if (job.operation == .click) return;
        const open = if (self.open_menu) |*value| value else return;
        if (job.generation != self.menu_generation or open.target.item.id != job.target.item.id) return;
        if (!open.target.registered(service)) {
            self.closeMenu();
            return;
        }
        const result = if (self.menu_result) |*value| value else {
            if (job.operation == .navigate) {
                // A vanished or empty submenu is not permission to act on
                // the old rows. Reload the previously active level.
                open.snapshot = null;
                self.revision +%= 1;
            } else self.closeMenu();
            return;
        };
        if (job.operation == .navigate) {
            const next = job.operation.navigate;
            open.depth = next.depth;
            open.parents[next.depth] = next.parent;
        }
        if (result.watch) |watch| {
            open.watch = watch;
            result.watch = null;
        }
        open.snapshot = .{ .item_id = job.target.item.id, .generation = job.generation, .depth = @intCast(open.depth), .layout = result.layout };
        self.revision +%= 1;
        // Signals may already have arrived during the bounded fetch's round trips.
        self.observeMenu();
    }

    fn fetchMenu(job: *const MenuJob) !?MenuResult {
        const name = job.target.item.senderName();
        const path = job.target.menuPath();
        switch (job.operation) {
            .open => {
                var watch = try dbus_menu.Watch.init(name, path);
                var transferred = false;
                defer if (!transferred) watch.deinit();
                if (!std.mem.eql(u8, name, watch.destination())) return error.TrayMenuOwnerChanged;
                const layout = try dbus_menu.fetch(name, path, 0) orelse return null;
                transferred = true;
                return .{ .watch = watch, .layout = layout };
            },
            .refresh => |parent| {
                const layout = try dbus_menu.refresh(name, path, parent) orelse return null;
                return .{ .layout = layout };
            },
            .navigate => |request| {
                const prior = try dbus_menu.refresh(name, path, request.layout.parent) orelse return error.TrayMenuStale;
                if (!prior.same(&request.layout)) return error.TrayMenuStale;
                const layout = try dbus_menu.fetch(name, path, request.parent) orelse return null;
                return .{ .layout = layout };
            },
            .click => |request| {
                // Re-read the live layout before sending the event, refusing stale
                // IDs or properties. Only the registration's unique owner can receive it.
                const layout = try dbus_menu.refresh(name, path, request.layout.parent) orelse return error.TrayMenuStale;
                if (!layout.same(&request.layout)) return error.TrayMenuStale;
                try dbus_menu.click(name, path, request.id);
                return null;
            },
        }
    }

    fn fetch(self: *Feed) void {
        if (self.menu_job) |*job| {
            self.menu_result = fetchMenu(job) catch |err| blk: {
                std.log.info("tray menu request not completed: {t}", .{err});
                break :blk null;
            };
        } else self.result = host.Snapshot.readRegistered(std.heap.page_allocator, self.items[0..self.item_count], self.limit, &self.canceled, self.icons) catch |err| blk: {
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

test "top-level menu action admits exactly a live enabled leaf from its generation" {
    var collection = try Feed.init(1);
    defer collection.deinit();
    var item: watcher.Item = .{ .id = 3, .owner_length = 4 };
    @memcpy(item.owner[0..4], ":1.2");
    var service: watcher.Watcher = .{};
    service.state.items[0] = item;
    service.state.count = 1;
    collection.current = true;
    collection.seen_revision = service.revision;
    collection.snapshot.entries[0] = .{ .id = item.id, .menu_len = 2 };
    @memcpy(collection.snapshot.entries[0].menu_path[0..2], "/M");
    collection.snapshot.count = 1;
    var layout: dbus_menu.Menu = .{ .count = 4 };
    layout.rows[0] = .{ .id = 1 };
    layout.rows[1] = .{ .id = 2, .enabled = false };
    layout.rows[2] = .{ .id = 3, .submenu = true };
    layout.rows[3] = .{ .id = 4, .separator = true };
    collection.open_menu = .{
        .target = .{ .item = item, .path = collection.snapshot.entries[0].menu_path, .path_len = 2 },
        .snapshot = .{ .item_id = item.id, .generation = 7, .layout = layout },
    };
    collection.menu_generation = 7;
    try std.testing.expect(Feed.admittedRow(&layout, 1));
    try std.testing.expectError(error.TrayMenuStale, collection.invokeMenu(&service, item.id, 6, 1));
    try std.testing.expectError(error.TrayMenuStale, collection.invokeMenu(&service, item.id + 1, 7, 1));
    for (2..6) |id| try std.testing.expectError(error.TrayMenuSelectionInvalid, collection.invokeMenu(&service, item.id, 7, @intCast(id)));
    service.state.count = 0;
    try std.testing.expectError(error.TrayMenuStale, collection.invokeMenu(&service, item.id, 7, 1));
}

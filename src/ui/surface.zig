//! Native Wayland layer lifetimes and release-fenced CPU presentation.
//! No renderer, toolkit, compositor CLI, timer or thread belongs here.
//! One native connection can own a picker, a banner, per-output panels and one panel popup.
//! Its caller drives the fd and retires it when all leases close.
const std = @import("std");
const linux = std.os.linux;
const Connection = @import("wayland-client").Connection;
const ObjectId = @import("wayland-wire").ObjectId;
const present = @import("wayland-present");
const wl = @import("wayland-protocols").wl;
const zwlr = @import("wayland-protocols").zwlr;
const xdg = @import("wayland-protocols").xdg;
const wp = @import("wayland-protocols").wp;
const Allocator = std.mem.Allocator;
/// Input owner shared by native graphical roles.
pub const Input = @import("input.zig");

/// Native layer role determines slot and input policy.
pub const Role = enum { picker, notification, tray_popup, panel };
/// Maximum total buffers per role, including busy stale shapes.
pub const max_buffers: usize = 3;
/// Independent picker and notification leases; panel popup borrows its parent lease.
pub const max_legacy_roles: usize = 2;
const panel_popup_slots: usize = 1;
/// One panel per admitted output and three transient roles.
pub const max_surfaces: usize = max_outputs + max_legacy_roles + panel_popup_slots;
comptime {
    std.debug.assert(max_surfaces == Input.max_targets);
}
const max_buffer_bytes: usize = 16 * 1024 * 1024;
/// Maximum registry output occurrences tracked by the native connection.
pub const max_outputs = 32;
/// Wayland fractional scale denominator.
pub const scale_unit: u32 = 120;
const max_scale: u32 = 8 * scale_unit;

fn validateScale(scale: u32) !void {
    if (scale == 0 or scale > max_scale) return error.InvalidSurfaceScale;
}

fn integerScale(factor: i32) !u32 {
    if (factor <= 0 or factor > max_scale / scale_unit) return error.InvalidSurfaceScale;
    return @as(u32, @intCast(factor)) * scale_unit;
}

/// Positive Wayland fractional-scale rounding, halfway away from zero.
/// Use integer arithmetic; the protocol's 120ths are the authority.
pub fn scaledPixels(logical: u32, scale: u32) !u32 {
    try validateScale(scale);
    const value = (@as(u64, logical) * scale + scale_unit / 2) / scale_unit;
    return std.math.cast(u32, value) orelse error.InvalidSurfaceExtent;
}

/// Positive logical or physical extent, bounded by the surface byte budget.
pub const Extent = struct {
    width: u32,
    height: u32,

    /// Validates positive dimensions and the exact XRGB8888 byte bound.
    pub fn validate(size: Extent) !void {
        if (size.width == 0 or size.height == 0 or size.width > 4096 or size.height > 4096) return error.InvalidSurfaceExtent;
        if (@as(u64, size.width) * size.height * 4 > max_buffer_bytes) return error.InvalidSurfaceExtent;
    }
    /// Converts a validated logical extent to bounded physical pixels.
    pub fn scaled(size: Extent, scale: u32) !Extent {
        try size.validate();
        const pixels: Extent = .{
            .width = try scaledPixels(size.width, scale),
            .height = try scaledPixels(size.height, scale),
        };
        try pixels.validate();
        return pixels;
    }
};

/// Committed output identity, scale and optional stable name.
pub const Output = struct {
    global: u32,
    object: wl.Output,
    scale: u32 = scale_unit,
    pending_scale: u32 = scale_unit,
    ready: bool = false,
    mode: Extent = .{ .width = 0, .height = 0 },
    pending_mode: Extent = .{ .width = 0, .height = 0 },
    transform: wl.Output.Transform = .normal,
    pending_transform: wl.Output.Transform = .normal,
    name_bytes: [96]u8 = undefined,
    name_len: usize = 0,
    /// Borrow the committed output name for exact selector matching.
    pub fn name(self: *const Output) []const u8 {
        return self.name_bytes[0..self.name_len];
    }
};

/// A caller-owned event loop uses fd(), readReady() and flush(). Creation and
/// barriers are asynchronous: an unresponsive compositor never requires a
/// blocking roundtrip. The pinned transport's blocking send has a finite
/// socket timeout; failure poisons the connection rather than replaying bytes.
pub const Display = struct {
    allocator: Allocator,
    conn: Connection,
    compositor: ?wl.Compositor = null,
    wm_base: ?xdg.WmBase = null,
    popup_reposition: bool = false,
    manager: ?zwlr.LayerShellV1 = null,
    shm: ?*present.Shm = null,
    viewporter: ?wp.Viewporter = null,
    fractional_manager: ?wp.FractionalScaleManagerV1 = null,
    globals: [6]?u32 = @splat(null),
    outputs: [max_outputs]?Output = @splat(null),
    input: Input = .{},
    discovery_done: bool = false,
    sync_pending: bool = false,
    failed: bool = false,
    surfaces: u8 = 0,
    occupied: [max_surfaces]?*Surface = @splat(null),

    /// Registry discovery and connection usability, independent of surface configure.
    pub const Status = enum { discovering, ready, unavailable, failed };

    /// Connects to the selected environment and starts asynchronous registry discovery.
    pub fn open(allocator: Allocator, io: std.Io, env: *const std.process.Environ.Map) !*Display {
        const display = try adopt(allocator, try Connection.connect(allocator, io, env));
        errdefer display.destroy();
        display.input.selectSessionSeat(env.get("XDG_SESSION_DESKTOP"));
        try display.input.rememberComposeLocale(allocator, env);
        return display;
    }

    /// Takes the connection even on failure. Also used by deterministic
    /// socketpair tests; no special testing transport in product code.
    pub fn adopt(allocator: Allocator, conn: Connection) !*Display {
        var owned = conn;
        const self = allocator.create(Display) catch |err| {
            owned.deinit();
            return err;
        };
        self.* = .{ .allocator = allocator, .conn = owned };
        errdefer self.destroy();
        const timeout: linux.timeval = .{ .sec = 2, .usec = 0 };
        if (linux.errno(linux.setsockopt(self.conn.fd, linux.SOL.SOCKET, linux.SO.SNDTIMEO, std.mem.asBytes(&timeout), @sizeOf(linux.timeval))) != .SUCCESS) return error.NativeSendTimeoutSetup;
        const registry = try (wl.Display{ .id = .display }).getRegistry(&self.conn.session);
        try self.conn.setListener(registry, self, onRegistry);
        try self.requestSync();
        return self;
    }

    /// Retires the input, SHM and connection owners after all surfaces are destroyed.
    pub fn destroy(self: *Display) void {
        std.debug.assert(self.surfaces == 0);
        self.input.deinit(&self.conn);
        if (self.shm) |shm| shm.destroy();
        self.conn.deinit();
        self.allocator.destroy(self);
    }

    /// Reports discovery completion and the required bound globals.
    pub fn status(self: *const Display) Status {
        if (self.failed) return .failed;
        if (!self.discovery_done) return .discovering;
        if (self.compositor == null or self.manager == null or self.shm == null) return .unavailable;
        return .ready;
    }

    /// Borrows the native connection descriptor for the caller's event loop.
    pub fn fd(self: *const Display) std.posix.fd_t {
        return self.conn.fd;
    }

    /// Call only for a readable/hung-up socket, on the single owner thread.
    pub fn readReady(self: *Display) !void {
        if (self.failed) return error.NativeConnectionFailed;
        errdefer self.failed = true;
        try self.conn.read();
        // zig-audit: acknowledge discard
        // reason: Listeners own event effects; the count does not control the required flush.
        _ = try self.conn.dispatchPending();
        try self.flush();
    }

    /// Flushes queued protocol requests; failure makes the connection unusable.
    pub fn flush(self: *Display) !void {
        if (self.failed) return error.NativeConnectionFailed;
        errdefer self.failed = true;
        try self.conn.flush();
    }

    /// One explicit sync fence. Following role destruction, wait for its
    /// reply in the event loop before requesting physical window focus.
    pub fn requestSync(self: *Display) !void {
        if (self.failed) return error.NativeConnectionFailed;
        if (self.sync_pending) return error.NativeSyncPending;
        errdefer self.failed = true;
        const callback = try (wl.Display{ .id = .display }).sync(&self.conn.session);
        try self.conn.setListener(callback, self, onSync);
        self.sync_pending = true;
        try self.flush();
    }

    fn onSync(self: *Display, _: *Connection, _: wl.Callback, _: wl.Callback.Event) void {
        self.discovery_done = true;
        self.sync_pending = false;
    }

    fn onRegistry(self: *Display, conn: *Connection, registry: wl.Registry, event: wl.Registry.Event) !void {
        const global = switch (event) {
            .global => |g| g,
            .global_remove => |r| {
                // A removed bound manager invalidates this display owner;
                // ordinary output hotplug does not.
                for (self.globals) |name| if (name == r.name) return error.NativeGlobalRemoved;
                try self.input.cursor.removeManager(r.name);
                try self.input.removeSeat(conn, r.name);
                for (&self.outputs, 0..) |*slot, i| {
                    const output = slot.* orelse continue;
                    if (output.global != r.name) continue;
                    try conn.clearListener(output.object);
                    try output.object.release(&conn.session);
                    slot.* = null;
                    for (self.occupied) |item| if (item) |surface| {
                        surface.entered_outputs.unset(i);
                        if (surface.target_global == output.global) {
                            surface.closed = true;
                            try self.input.forget(conn, surface.slot);
                        } else try surface.refreshScale();
                    };
                    break;
                }
                return;
            },
        };
        const session = &conn.session;
        if (std.mem.eql(u8, global.interface, "wl_compositor") and self.compositor == null) {
            if (global.version < 4) return error.NativeCompositorVersion;
            self.compositor = try registry.bind(session, global.name, wl.Compositor, @min(global.version, 6));
            self.globals[0] = global.name;
            self.input.cursor.compositor = self.compositor;
        } else if (std.mem.eql(u8, global.interface, "xdg_wm_base") and self.wm_base == null) {
            self.wm_base = try registry.bind(session, global.name, xdg.WmBase, @min(global.version, 3));
            self.globals[5] = global.name;
            self.popup_reposition = global.version >= 3;
            try conn.setListener(self.wm_base.?, self, onWmBase);
        } else if (std.mem.eql(u8, global.interface, "wl_shm") and self.shm == null) {
            const object = try registry.bind(session, global.name, wl.Shm, 1);
            self.shm = try .create(self.allocator, conn, object);
            self.globals[1] = global.name;
            self.input.cursor.shm = self.shm;
        } else if (std.mem.eql(u8, global.interface, "zwlr_layer_shell_v1") and self.manager == null) {
            self.manager = try registry.bind(session, global.name, zwlr.LayerShellV1, 1);
            self.globals[2] = global.name;
        } else if (std.mem.eql(u8, global.interface, "wp_viewporter") and self.viewporter == null) {
            self.viewporter = try registry.bind(session, global.name, wp.Viewporter, 1);
            self.globals[3] = global.name;
        } else if (std.mem.eql(u8, global.interface, "wp_fractional_scale_manager_v1") and self.fractional_manager == null) {
            self.fractional_manager = try registry.bind(session, global.name, wp.FractionalScaleManagerV1, 1);
            self.globals[4] = global.name;
        } else if (std.mem.eql(u8, global.interface, "zwp_text_input_manager_v3")) {
            try self.input.bindImeManager(conn, registry, global.name);
        } else if (std.mem.eql(u8, global.interface, "wp_cursor_shape_manager_v1")) {
            try self.input.cursor.bindManager(conn, registry, global.name, self.input.pointer);
        } else if (std.mem.eql(u8, global.interface, "wl_seat")) {
            try self.input.bindSeat(conn, registry, global.name, global.version);
        } else if (std.mem.eql(u8, global.interface, "wl_output") and global.version >= 3) {
            for (self.outputs) |slot| {
                if (slot) |output| {
                    if (output.global == global.name) return error.NativeOutputDuplicate;
                }
            }
            // Version 3 provides release on hot-unplug. Older outputs are
            // not needed by the supported compositors; absent hints mean 1x.
            for (&self.outputs) |*slot| {
                if (slot.* != null) continue;
                const object = try registry.bind(session, global.name, wl.Output, @min(global.version, 4));
                slot.* = .{ .global = global.name, .object = object };
                try conn.setListener(object, self, onOutput);
                return;
            }
            return error.NativeOutputLimit;
        }
    }

    fn onWmBase(_: *Display, conn: *Connection, base: xdg.WmBase, event: xdg.WmBase.Event) !void {
        switch (event) {
            .ping => |ping| try base.pong(&conn.session, ping.serial),
        }
    }

    fn outputIndex(self: *const Display, object: wl.Output) ?usize {
        for (self.outputs, 0..) |slot, i| {
            if (slot) |output| if (output.object.id == object.id) return i;
        }
        return null;
    }

    fn onOutput(self: *Display, _: *Connection, object: wl.Output, event: wl.Output.Event) !void {
        const i = self.outputIndex(object) orelse return;
        const output = &self.outputs[i].?;
        switch (event) {
            .geometry => |hint| output.pending_transform = hint.transform,
            .mode => |hint| if (hint.flags.current and hint.width > 0 and hint.height > 0) {
                output.pending_mode = .{ .width = @intCast(hint.width), .height = @intCast(hint.height) };
            },
            .scale => |hint| output.pending_scale = try integerScale(hint.factor),
            .name => |hint| {
                if (hint.name.len == 0 or hint.name.len > output.name_bytes.len or !std.unicode.utf8ValidateSlice(hint.name)) return error.NativeOutputName;
                @memcpy(output.name_bytes[0..hint.name.len], hint.name);
                output.name_len = hint.name.len;
            },
            .done => {
                output.ready = true;
                output.mode = output.pending_mode;
                output.transform = output.pending_transform;
                if (output.scale == output.pending_scale) return;
                output.scale = output.pending_scale;
                for (self.occupied) |item| if (item) |surface| {
                    try surface.refreshScale();
                };
            },
            else => {},
        }
    }
};

/// The only writable borrow of a SHM buffer. The callback may not dispatch
/// Wayland, retain pixels or return a live renderer borrow of them.
pub const Frame = struct {
    /// Logical geometry stays fixed as pixel density changes.
    logical_extent: Extent,
    scale_120: u32,
    /// Physical buffer extent and stride, not logical coordinates.
    extent: Extent,
    stride: u32,
    pixels: []u8,
};
/// Result of one admitted drawing attempt, including independent readiness fences.
pub const Draw = enum { not_configured, clean, frame_pending, buffers_busy, presented, closed };

/// Stable owner of one layer role, its protocol listeners and release-fenced SHM pool.
pub const Surface = struct {
    display: *Display,
    role: Role,
    slot: usize,
    target_global: ?u32 = null,
    requested: Extent,
    extent: ?Extent = null,
    scale_120: u32 = scale_unit,
    fractional_preferred: ?u32 = null,
    integer_preferred: ?u32 = null,
    entered_outputs: std.StaticBitSet(max_outputs) = .empty,
    viewport: ?wp.Viewport = null,
    fractional: ?wp.FractionalScaleV1 = null,
    surface: ?wl.Surface = null,
    layer: ?zwlr.LayerSurfaceV1 = null,
    xdg_surface: ?xdg.Surface = null,
    popup: ?xdg.Popup = null,
    pending_popup_extent: ?Extent = null,
    popup_token: u32 = 0,
    pool: ?*present.BufferPool = null,
    presenter: ?*present.Presenter = null,
    dirty: bool = true,
    closed: bool = false,
    painting: bool = false,

    /// Queue an empty initial commit; no buffer exists until configure.
    /// Null output leaves placement to the compositor; a supplied output
    /// must be a currently bound object on this connection. The heap address
    /// stays stable for protocol callback lifetime.
    pub fn create(display: *Display, role: Role, requested: Extent, output: ?wl.Output) !*Surface {
        if (role == .tray_popup) return error.NativePopupParentRequired;
        return createRole(display, role, requested, output, null);
    }

    /// Make an XDG popup parented to an exact existing layer surface.
    pub fn createPopup(parent: *Surface, requested: Extent, anchor: [4]i32) !*Surface {
        if (parent.role != .panel or parent.closed or parent.display.wm_base == null) return error.NativePopupUnavailable;
        return createRole(parent.display, .tray_popup, requested, null, .{ .parent = parent, .anchor = anchor });
    }

    const PopupParent = struct { parent: *Surface, anchor: [4]i32 };
    fn createRole(display: *Display, role: Role, requested: Extent, output: ?wl.Output, popup_parent: ?PopupParent) !*Surface {
        try requested.validate();
        if (display.status() != .ready) return error.NativeDisplayNotReady;
        const target_index = if (output) |target| display.outputIndex(target) orelse return error.NativeOutputUnknown else null;
        if (display.surfaces >= max_surfaces) return error.NativeSurfaceLimit;
        // Preserve the singleton pair's original admission limit independent of panels.
        if (role != .panel and role != .tray_popup and display.occupied[0] != null and display.occupied[1] != null) return error.NativeSurfaceLimit;
        const slot = if (role == .panel) max_legacy_roles + panel_popup_slots + (target_index orelse return error.NativeOutputRequired) else @backingInt(role);
        if (display.occupied[slot] != null) return error.NativeRoleAlreadyOwned;
        const self = try display.allocator.create(Surface);
        self.* = .{ .display = display, .role = role, .slot = slot, .target_global = if (role == .panel) display.outputs[target_index.?].?.global else if (popup_parent) |p| p.parent.target_global else null, .requested = requested };
        display.surfaces += 1;
        display.occupied[slot] = self;
        errdefer {
            display.failed = true;
            self.destroy() catch |err| {
                std.log.debug("native surface construction cleanup: {s}", .{@errorName(err)});
            };
        }
        const conn = &display.conn;
        const session = &conn.session;
        const surface = try display.compositor.?.createSurface(session);
        self.surface = surface;
        // A non-grabbing panel popup is pointer-only. Do not claim the
        // picker's keyboard or text-input state merely by mapping it.
        display.input.register(slot, surface, role == .picker);
        try conn.setListener(surface, self, onSurface);
        // Fractional scaling is a pair: never request fractional hints when
        // the compositor cannot accept a logical-size viewport destination.
        if (display.viewporter != null and display.fractional_manager != null) {
            self.viewport = try display.viewporter.?.getViewport(session, surface);
            self.fractional = try display.fractional_manager.?.getFractionalScale(session, surface);
            try conn.setListener(self.fractional.?, self, onFractional);
        }
        self.pool = try .create(display.allocator, conn, display.shm.?, .{ .max_buffers = max_buffers });
        self.presenter = try .create(display.allocator, conn, surface);
        if (popup_parent) |p| {
            const base = display.wm_base.?;
            const positioner = try popupPositioner(display, requested, p.anchor);
            const xs = try base.getXdgSurface(session, surface);
            self.xdg_surface = xs;
            try conn.setListener(xs, self, onXdgSurface);
            const popup = try xs.getPopup(session, null, positioner);
            self.popup = popup;
            try conn.setListener(popup, self, onPopup);
            try p.parent.layer.?.getPopup(session, popup);
            try positioner.destroy(session);
            try surface.commit(session);
            try display.flush();
            return self;
        }
        const layer = try display.manager.?.getLayerSurface(session, surface, output, if (role == .picker) .overlay else .top, switch (role) {
            .picker => "wayspot-picker",
            .notification => "wayspot-notification",
            .panel => "wayspot-shell-panel",
            .tray_popup => return error.NativePopupParentRequired,
        });
        self.layer = layer;
        try conn.setListener(layer, self, onLayer);
        try layer.setSize(session, requested.width, requested.height);
        try layer.setAnchor(session, switch (role) {
            .picker => .{},
            .notification => .{ .top = true, .right = true },
            .panel => .{ .top = true },
            .tray_popup => return error.NativePopupParentRequired,
        });
        try layer.setExclusiveZone(session, if (role == .panel) @intCast(requested.height) else -1);
        try layer.setKeyboardInteractivity(session, if (role == .picker) .exclusive else .none);
        if (role == .notification) try layer.setMargin(session, 16, 16, 0, 0);
        try surface.commit(session);
        try display.flush();
        return self;
    }

    /// Available logical height below the top panel, bounded by the popup
    /// SHM allocation policy. The compositor still owns final popup placement.
    pub fn popupHeightLimit(self: *const Surface) ?u32 {
        const global = self.target_global orelse return null;
        for (self.display.outputs) |slot| {
            const out = slot orelse continue;
            if (out.global != global) continue;
            const physical = switch (out.transform) {
                .@"90", .@"270", .flipped_90, .flipped_270 => out.mode.width,
                else => out.mode.height,
            };
            const logical = @as(u64, physical) * scale_unit / self.scale_120;
            const available = logical -| (self.extent orelse self.requested).height;
            const width_px = scaledPixels(306, self.scale_120) catch return null;
            if (width_px > 4096) return null;
            const max_px = @min(4096, max_buffer_bytes / (4 * width_px));
            const max_logical = @as(u64, max_px) * scale_unit / self.scale_120;
            const limit: u32 = @intCast(@min(available, @min(max_logical, 4096)));
            return if (limit >= 27) limit else null;
        }
        return null;
    }

    fn popupPositioner(display: *Display, requested: Extent, anchor: [4]i32) !xdg.Positioner {
        const session = &display.conn.session;
        const positioner = try display.wm_base.?.createPositioner(session);
        errdefer positioner.destroy(session) catch {
            display.failed = true;
        };
        try positioner.setSize(session, @intCast(requested.width), @intCast(requested.height));
        try positioner.setAnchorRect(session, anchor[0], anchor[1], anchor[2], anchor[3]);
        try positioner.setAnchor(session, .bottom);
        try positioner.setGravity(session, .bottom);
        try positioner.setConstraintAdjustment(session, .{ .slide_x = true, .flip_y = true, .slide_y = true });
        return positioner;
    }

    /// Resize an existing compositor-positioned popup; gate input until the new configure is painted.
    pub fn resizePopup(self: *Surface, requested: Extent, anchor: [4]i32) !void {
        try requested.validate();
        if (!self.display.popup_reposition or self.closed) return error.NativePopupRepositionUnavailable;
        const popup = self.popup orelse return error.NativePopupParentRequired;
        const session = &self.display.conn.session;
        errdefer self.display.failed = true;
        const positioner = try popupPositioner(self.display, requested, anchor);
        self.popup_token +%= 1;
        try popup.reposition(session, positioner, self.popup_token);
        try positioner.destroy(session);
        self.extent = null;
        self.pending_popup_extent = null;
        self.dirty = true;
        self.requested = requested;
        try self.display.flush();
    }

    fn onPopup(self: *Surface, conn: *Connection, _: xdg.Popup, event: xdg.Popup.Event) !void {
        switch (event) {
            .configure => |cfg| {
                const size: Extent = .{ .width = std.math.cast(u32, cfg.width) orelse return error.InvalidSurfaceExtent, .height = std.math.cast(u32, cfg.height) orelse return error.InvalidSurfaceExtent };
                try size.validate();
                self.pending_popup_extent = size;
            },
            .popup_done => {
                self.closed = true;
                try self.display.input.forget(conn, self.slot);
            },
            else => {},
        }
    }

    fn onXdgSurface(self: *Surface, conn: *Connection, xs: xdg.Surface, event: xdg.Surface.Event) !void {
        switch (event) {
            .configure => |cfg| {
                try xs.ackConfigure(&conn.session, cfg.serial);
                if (self.pending_popup_extent) |size| {
                    if (!std.meta.eql(size, self.requested)) return;
                    if (self.extent == null or !std.meta.eql(self.extent.?, size)) self.dirty = true;
                    self.extent = size;
                }
            },
        }
    }

    fn onLayer(self: *Surface, conn: *Connection, layer: zwlr.LayerSurfaceV1, event: zwlr.LayerSurfaceV1.Event) !void {
        switch (event) {
            .configure => |config| {
                if (self.closed) return;
                const extent: Extent = .{
                    .width = if (config.width == 0) self.requested.width else config.width,
                    .height = if (config.height == 0) self.requested.height else config.height,
                };
                // zig-audit: acknowledge discard
                // reason: Check the same physical extent used by draw before acknowledging configure.
                _ = try extent.scaled(self.scale_120);
                try layer.ackConfigure(&conn.session, config.serial);
                if (self.extent == null or !std.meta.eql(self.extent.?, extent)) {
                    self.extent = extent;
                    self.dirty = true;
                }
            },
            .closed => {
                self.closed = true;
                try self.display.input.forget(conn, self.slot);
            },
        }
    }

    fn refreshScale(self: *Surface) !void {
        var fallback: u32 = scale_unit;
        for (self.display.outputs, 0..) |slot, i| {
            if (slot) |output| if (self.entered_outputs.isSet(i)) {
                fallback = @max(fallback, output.scale);
            };
        }
        const wanted = self.fractional_preferred orelse self.integer_preferred orelse fallback;
        if (wanted == self.scale_120 or self.closed) return;
        if (self.extent) |extent| {
            // zig-audit: acknowledge discard
            // reason: Admit the physical extent before publishing its new scale.
            _ = try extent.scaled(wanted);
        }
        self.scale_120 = wanted;
        self.dirty = true;
    }

    fn onSurface(self: *Surface, _: *Connection, _: wl.Surface, event: wl.Surface.Event) !void {
        switch (event) {
            .enter => |value| if (self.display.outputIndex(value.output)) |i| {
                self.entered_outputs.set(i);
            },
            .leave => |value| if (self.display.outputIndex(value.output)) |i| {
                self.entered_outputs.unset(i);
            },
            .preferred_buffer_scale => |hint| self.integer_preferred = try integerScale(hint.factor),
            .preferred_buffer_transform => return, // Rasterize in normal orientation.
        }
        try self.refreshScale();
    }

    fn onFractional(self: *Surface, _: *Connection, _: wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event) !void {
        switch (event) {
            .preferred_scale => |hint| {
                try validateScale(hint.scale);
                self.fractional_preferred = hint.scale;
                try self.refreshScale();
            },
        }
    }

    /// Marks content dirty without painting or borrowing a buffer.
    pub fn invalidate(self: *Surface) void {
        self.dirty = true;
    }

    /// The event loop and draw path must agree on which fence still blocks a frame.
    /// Call outside paint on a live display. Null means a dirty frame can proceed.
    pub fn drawBlocker(self: *const Surface) ?Draw {
        std.debug.assert(!self.painting);
        if (self.closed) return .closed;
        if (self.extent == null) return .not_configured;
        if (!self.dirty) return .clean;
        if (!self.presenter.?.ready()) return .frame_pending;
        const pool = self.pool.?;
        var held: usize = 0;
        for (pool.buffers.items) |buffer| {
            std.debug.assert(buffer.state != .acquired);
            if (buffer.state == .busy) held += 1;
        }
        if (held >= max_buffers) return .buffers_busy;
        return null;
    }

    /// One paint and commit at most. Frame readiness and buffer release are
    /// distinct fences; neither substitutes for the other. The upstream
    /// pool bounds *current-shape* buffers only, so count all held shapes
    /// here before acquire. Rapid resizes cannot grow a stale-buffer tail.
    pub fn draw(
        self: *Surface,
        // zig-audit: acknowledge anytype
        // reason: Picker, notification and deterministic paint contexts remain statically typed.
        context: anytype,
        // zig-audit: acknowledge anytype
        // reason: The synchronous painter consumes the matching concrete context and Frame.
        comptime paint: anytype,
    ) !Draw {
        if (self.painting) return error.NativePaintInProgress;
        if (self.display.failed) return error.NativeConnectionFailed;
        if (self.drawBlocker()) |reason| return reason;
        const extent = self.extent.?;
        const pool = self.pool.?;
        const pixels = try extent.scaled(self.scale_120);
        const buffer = (pool.acquire(pixels.width, pixels.height, .xrgb8888) catch |err| {
            self.display.failed = true;
            return err;
        }) orelse return .buffers_busy;
        std.debug.assert(pool.count() <= max_buffers and buffer.state == .acquired);
        self.painting = true;
        defer self.painting = false;
        paint(context, Frame{
            .logical_extent = extent,
            .scale_120 = self.scale_120,
            .extent = pixels,
            .stride = buffer.stride,
            .pixels = buffer.pixels(),
        }) catch |err| {
            pool.cancel(buffer);
            return err;
        };
        const buffer_scale: i32 = if (self.viewport) |viewport| blk: {
            viewport.setDestination(&self.display.conn.session, @intCast(extent.width), @intCast(extent.height)) catch |err| {
                self.display.failed = true;
                return err;
            };
            break :blk 1;
        } else blk: {
            std.debug.assert(self.scale_120 % scale_unit == 0);
            break :blk @intCast(self.scale_120 / scale_unit);
        };
        self.presenter.?.present(buffer, .{ .scale = buffer_scale }) catch |err| {
            // A partial request/commit is not safe to retry. No further
            // dispatch or writes on this connection until it is retired.
            self.display.failed = true;
            return err;
        };
        self.dirty = false;
        return .presented;
    }

    /// Consumes the surface even on retirement failure, except a recursive
    /// call during its active paint borrow, which is refused without consuming.
    /// Never wait for release: all
    /// retired SHM mappings are abandoned, not reused or modified. Remove
    /// callback contexts before freeing the pool and keep sibling surfaces
    /// alive on a healthy connection. A caller may request a sync fence.
    pub fn destroy(self: *Surface) !void {
        if (self.painting) return error.NativePaintInProgress;
        const display = self.display;
        const conn = &display.conn;
        defer {
            display.surfaces -= 1;
            display.occupied[self.slot] = null;
            display.allocator.destroy(self);
        }
        display.input.forget(conn, self.slot) catch {
            display.failed = true;
        };
        if (self.presenter) |presenter| presenter.destroy();
        if (self.popup) |popup| {
            retireListener(conn, popup.id);
            popup.destroy(&conn.session) catch {
                display.failed = true;
            };
        }
        if (self.xdg_surface) |xs| {
            retireListener(conn, xs.id);
            xs.destroy(&conn.session) catch {
                display.failed = true;
            };
        }
        if (self.layer) |layer| {
            retireListener(conn, layer.id);
            layer.destroy(&conn.session) catch {
                display.failed = true;
            };
        }
        if (self.fractional) |fractional| {
            retireListener(conn, fractional.id);
            fractional.destroy(&conn.session) catch {
                display.failed = true;
            };
        }
        if (self.viewport) |viewport| viewport.destroy(&conn.session) catch {
            display.failed = true;
        };
        if (self.surface) |surface| {
            retireListener(conn, surface.id);
            surface.destroy(&conn.session) catch {
                display.failed = true;
            };
        }
        if (self.pool) |pool| {
            for (pool.buffers.items) |buffer| retireListener(conn, buffer.wl_buffer.id);
            pool.destroy();
        }
        try display.flush();
    }
};

// A dead object cannot retain a live listener. setUserData can fail only
// when the object is no longer live; that is already the desired state.
fn retireListener(conn: *Connection, id: ObjectId) void {
    conn.session.setUserData(id, null, null) catch |err| switch (err) {
        error.InvalidObject => return,
    };
}

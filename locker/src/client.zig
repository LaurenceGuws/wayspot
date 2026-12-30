//! Private providers use only the inherited socket. The separately built
//! one-shot check uses an XDG toplevel and never binds the lock manager.
const options = @import("lock_options");
extern fn snow_auth_init(directory: ?[*:0]const u8) bool;
extern fn snow_auth_finish() void;
extern fn snow_auth_clear() void;
extern fn snow_auth_keymap(fd: c_int, size: u32) bool;
extern fn snow_auth_modifiers(depressed: u32, latched: u32, locked: u32, group: u32) void;
extern fn snow_auth_key(code: u32) c_int;
extern fn snow_auth_start() bool;
extern fn snow_auth_wait(fd: c_int) c_int;
const std = @import("std");
const Connection = @import("wayland-client").Connection;
const present = @import("wayland-present");
const protocol = @import("wayland-protocols");
const wl = protocol.wl;
const ext = protocol.ext;
const xdg = protocol.xdg;
const window = options.window;
const synthetic = @hasDecl(options, "test_service");
const wp = protocol.wp;
const art = @import("view.zig");
const render = @import("wattle_render");
// Retain the exact independently qualified three-output slot capacity.
const max_heads = 3;
const peerIdentity = @import("peer.zig").identity;

// A locked desktop may remain idle indefinitely. The native connection's
// finite diagnostic dispatch wait is not an appropriate lock lifetime.
fn waitEvents(conn: *Connection) !void {
    const linux = std.os.linux;
    while (true) {
        if (try conn.dispatchPending() != 0) return;
        var fds = [_]linux.pollfd{try conn.pollInterest()};
        switch (linux.errno(linux.poll(&fds, 1, -1))) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.LockPoll,
        }
        const turn = try conn.advance(fds[0].revents);
        if (turn.events != 0) return;
    }
}

const Head = struct {
    global: u32 = 0,
    output: wl.Output = undefined,
    surface: wl.Surface = undefined,
    role: if (window) xdg.Surface else ext.SessionLockSurfaceV1 = undefined,
    viewport: wp.Viewport = undefined,
    fractional: wp.FractionalScaleV1 = undefined,
    scale: u32 = 120,
    painted_scale: u32 = 0,
    pool: ?*present.BufferPool = null,
    presenter: ?*present.Presenter = null,
    serial: ?u32 = null,
    width: u32 = 0,
    height: u32 = 0,
    hover: bool = false,
    pressed: bool = false,
    enter_down: bool = false,
    painted: ?art.State = null,
    hit: ?art.Hit = null,
    feedback: ?art.Feedback = null,
    client: *Client = undefined,

    fn open(self: *Head, conn: *Connection, client: *Client) !void {
        const session = conn.requests();
        self.client = client;
        self.surface = try client.compositor.?.createSurface(session);
        self.viewport = try client.viewporter.?.getViewport(session, self.surface);
        self.fractional = try client.fractional.?.getFractionalScale(session, self.surface);
        try conn.setListener(self.fractional, self, preference);
        if (window) {
            self.width = 960;
            self.height = 640;
            self.role = try client.shell.?.getXdgSurface(session, self.surface);
            try conn.setListener(self.role, self, windowConfigure);
            const top = try self.role.getToplevel(session);
            try conn.setListener(top, self, toplevel);
            try top.setTitle(session, if (synthetic) "Snowman test input only" else "Snowman sign-in check");
            try top.setAppId(session, "snowman.pam-trial");
            try self.surface.commit(session);
        } else {
            self.role = try client.lock.?.getLockSurface(session, self.surface, self.output);
            try conn.setListener(self.role, self, configure);
        }
        self.pool = try present.BufferPool.create(client.gpa, conn, client.shm.?, .{ .max_buffers = 2 });
        self.presenter = try present.Presenter.create(client.gpa, conn, self.surface);
    }

    fn deinit(self: *Head) void {
        if (self.presenter) |presenter| presenter.destroy();
        if (self.pool) |pool| pool.destroy();
        self.* = .{};
    }

    fn toplevel(self: *Head, _: *Connection, _: xdg.Toplevel, event: xdg.Toplevel.Event) !void {
        switch (event) {
            .close => self.client.finished = true,
            .configure => |size| {
                if (size.width < 0 or size.height < 0 or size.width > 8192 or size.height > 8192)
                    return error.InvalidLockExtent;
                const w = if (size.width == 0) self.width else @as(u32, @intCast(size.width));
                const h = if (size.height == 0) self.height else @as(u32, @intCast(size.height));
                if (self.width != w or self.height != h) {
                    self.client.cancel();
                    self.hover = false;
                    self.hit = null;
                    self.width = w;
                    self.height = h;
                }
            },
            else => {},
        }
    }

    fn windowConfigure(self: *Head, _: *Connection, _: xdg.Surface, event: xdg.Surface.Event) void {
        self.serial = event.configure.serial;
    }

    fn preference(self: *Head, _: *Connection, object: wp.FractionalScaleV1, event: wp.FractionalScaleV1.Event) !void {
        const scale = event.preferred_scale.scale;
        if (object.id != self.fractional.id or scale == 0 or scale > 480) return error.InvalidLockScale;
        if (window and self.scale != scale) self.client.cancel();
        self.scale = scale;
    }

    fn configure(self: *Head, _: *Connection, role: ext.SessionLockSurfaceV1, event: ext.SessionLockSurfaceV1.Event) !void {
        const size = event.configure;
        if (self.role.id != role.id or size.width == 0 or size.height == 0 or
            size.width > 8192 or size.height > 8192 or size.width * size.height > 4096 * 2160)
            return error.InvalidLockExtent;
        if (self.width != 0) self.client.cancel();
        self.width = size.width;
        self.height = size.height;
        self.serial = size.serial;
        self.hit = null;
        self.hover = false;
        self.pressed = false;
        self.enter_down = false;
    }

    fn draw(self: *Head, conn: *Connection) !void {
        const presenter = self.presenter orelse return;
        const state: art.State = if (self.enter_down or (self.hover and self.pressed)) .pressed else if (self.hover) .hover else .idle;
        // A resize can invalidate the old frame before a callback.
        // Coalesce ordinary hover updates behind the frame clock.
        if (self.width == 0 or (window and self.serial == null and self.painted == null)) return;
        const feedback = self.client.feedback;
        if (self.serial == null and self.painted_scale == self.scale and ((self.painted == state and self.feedback == feedback) or !presenter.ready())) return;
        // The lock configure and pointer both stay in surface coordinates.
        // Round each physical edge once in units of 1/120.
        const width = (self.width * self.scale + 60) / 120;
        const height = (self.height * self.scale + 60) / 120;
        if (width == 0 or height == 0 or width > 8192 or height > 8192 or width * height > 4096 * 2160)
            return error.InvalidLockExtent;
        if (window and (width < 360 or height < 260)) return error.TrialWindowTooSmall;
        const buffer = try self.pool.?.acquire(width, height, .xrgb8888) orelse return;
        const bytes = buffer.pixels();
        const target = try render.Target.init(bytes, .{ .width_px = width, .height_px = height, .stride_bytes = buffer.stride, .max_bytes = bytes.len });
        try self.client.view.paint(target, .{ .width = self.width, .height = self.height }, self.scale, state, feedback, window, synthetic);
        if (self.serial != null) try self.viewport.setDestination(conn.requests(), @intCast(self.width), @intCast(self.height));
        if (self.serial) |serial| try self.role.ackConfigure(conn.requests(), serial);
        try presenter.present(buffer, .{});
        self.hit = self.client.view.present();
        self.serial = null;
        self.painted_scale = self.scale;
        self.painted = state;
        self.feedback = feedback;
    }

    fn motion(self: *Head, x: i32, y: i32) void {
        if (self.serial != null or self.painted == null) return;
        self.hover = if (self.hit) |hit| art.contains(hit, @as(f64, @floatFromInt(x)) / 256, @as(f64, @floatFromInt(y)) / 256) else false;
        if (!self.hover) self.pressed = false;
    }
};

const Client = struct {
    gpa: std.mem.Allocator,
    view: *art,
    compositor: ?wl.Compositor = null,
    shm: ?*present.Shm = null,
    viewporter: ?wp.Viewporter = null,
    fractional: ?wp.FractionalScaleManagerV1 = null,
    shell: ?xdg.WmBase = null,
    manager: ?ext.SessionLockManagerV1 = null,
    lock: ?ext.SessionLockV1 = null,
    heads: [max_heads]Head = @splat(.{}),
    seat_name: ?u32 = null,
    pointer: ?wl.Pointer = null,
    keyboard: ?wl.Keyboard = null,
    pointer_head: ?*Head = null,
    keyboard_head: ?*Head = null,
    active: bool = false,
    finished: bool = false,
    unlock: bool = false,
    feedback: art.Feedback = if (window) .start else if (options.pam) .ready else .demo,
    cancelled: bool = false,

    fn cancel(self: *Client) void {
        if (!options.pam) return;
        for (&self.heads) |*head| {
            head.enter_down = false;
            head.pressed = false;
        }
        if (self.feedback == .checking) {
            self.cancelled = true;
        } else {
            snow_auth_clear();
            self.feedback = if (window) .start else .ready;
        }
    }

    fn submit(self: *Client, head: *Head) void {
        if (!options.pam) {
            self.unlock = true;
            return;
        }
        if (self.feedback == .checking or self.keyboard_head != head or head.serial != null) return;
        if (window and (self.feedback != .entered or self.cancelled or self.finished)) return;
        self.cancelled = false;
        self.feedback = if (snow_auth_start()) .checking else .failed;
    }

    fn dispatch(self: *Client, conn: *Connection) !void {
        if (options.pam and self.feedback == .checking) {
            try conn.flush();
            switch (snow_auth_wait((try conn.pollInterest()).fd)) {
                0 => {},
                1 => {
                    // Process focus loss and configuration changes ordered
                    // before completion. No result survives cancellation.
                    try conn.roundtrip();
                    if (!self.cancelled and !self.finished and self.keyboard_head != null)
                        self.unlock = true;
                    self.feedback = .ready;
                    return;
                },
                2 => {
                    self.feedback = if (self.cancelled) .ready else .failed;
                    return;
                },
                else => return error.AuthenticationWorker,
            }
        }
        try waitEvents(conn);
    }

    fn ping(_: void, conn: *Connection, shell: xdg.WmBase, event: xdg.WmBase.Event) !void {
        try shell.pong(conn.requests(), event.ping.serial);
    }

    fn registry(self: *Client, conn: *Connection, reg: wl.Registry, event: wl.Registry.Event) !void {
        const s = conn.requests();
        const g = switch (event) {
            .global => |global| global,
            .global_remove => |removed| {
                if (removed.name == self.seat_name) return error.SeatRemoved;
                if (window) return;
                for (&self.heads) |*head| {
                    if (head.global != removed.name) continue;
                    self.cancel();
                    if (self.keyboard_head == head) self.keyboard_head = null;
                    if (self.pointer_head == head) self.pointer_head = null;
                    if (head.presenter != null) {
                        try conn.clearListener(head.role);
                        try conn.clearListener(head.fractional);
                        try head.role.destroy(s);
                        try head.fractional.destroy(s);
                        try head.viewport.destroy(s);
                        try head.surface.destroy(s);
                    }
                    try head.output.release(s);
                    head.deinit();
                    break;
                }
                return;
            },
        };
        if (std.mem.eql(u8, g.interface, wl.Compositor.interface.name)) {
            self.compositor = try reg.bind(s, g.name, wl.Compositor, 4);
        } else if (std.mem.eql(u8, g.interface, wl.Shm.interface.name)) {
            if (self.shm != null) return error.DuplicateShm;
            self.shm = try present.Shm.create(self.gpa, conn, try reg.bind(s, g.name, wl.Shm, 1));
        } else if (std.mem.eql(u8, g.interface, wp.Viewporter.interface.name)) {
            self.viewporter = try reg.bind(s, g.name, wp.Viewporter, 1);
        } else if (std.mem.eql(u8, g.interface, wp.FractionalScaleManagerV1.interface.name)) {
            self.fractional = try reg.bind(s, g.name, wp.FractionalScaleManagerV1, 1);
        } else if (window and std.mem.eql(u8, g.interface, xdg.WmBase.interface.name)) {
            self.shell = try reg.bind(s, g.name, xdg.WmBase, 1);
            try conn.setListener(self.shell.?, {}, ping);
        } else if (!window and std.mem.eql(u8, g.interface, ext.SessionLockManagerV1.interface.name)) {
            self.manager = try reg.bind(s, g.name, ext.SessionLockManagerV1, 1);
        } else if (!window and std.mem.eql(u8, g.interface, wl.Output.interface.name)) {
            const head = for (&self.heads) |*entry| {
                if (entry.global == 0) break entry;
            } else return error.TooManyOutputs;
            if (self.active) self.cancel();
            head.* = .{ .global = g.name, .output = try reg.bind(s, g.name, wl.Output, 3) };
            if (self.active and self.lock != null and !self.finished) try head.open(conn, self);
        } else if (std.mem.eql(u8, g.interface, wl.Seat.interface.name) and self.seat_name == null) {
            self.seat_name = g.name;
            try conn.setListener(try reg.bind(s, g.name, wl.Seat, 5), self, onSeat);
        }
    }

    fn onSeat(self: *Client, conn: *Connection, seat: wl.Seat, event: wl.Seat.Event) !void {
        if (event != .capabilities) return;
        const caps = event.capabilities.capabilities;
        if (caps.keyboard and self.keyboard == null) {
            self.keyboard = try seat.getKeyboard(conn.requests());
            try conn.setListener(self.keyboard.?, self, onKey);
        } else if (!caps.keyboard and self.keyboard != null) {
            self.leaveKey();
            try self.keyboard.?.release(conn.requests());
            self.keyboard = null;
        }
        if (caps.pointer and self.pointer == null) {
            self.pointer = try seat.getPointer(conn.requests());
            try conn.setListener(self.pointer.?, self, onPointer);
        } else if (!caps.pointer and self.pointer != null) {
            self.leavePointer();
            try self.pointer.?.release(conn.requests());
            self.pointer = null;
        }
    }

    fn find(self: *Client, surface: wl.Surface) ?*Head {
        for (&self.heads) |*head| {
            if (head.presenter != null and head.surface.id == surface.id) return head;
        }
        return null;
    }

    fn leavePointer(self: *Client) void {
        if (self.pointer_head) |head| {
            head.pressed = false;
            head.hover = false;
        }
        self.pointer_head = null;
    }

    fn onPointer(self: *Client, _: *Connection, _: wl.Pointer, event: wl.Pointer.Event) void {
        if (!self.active or self.finished) return;
        switch (event) {
            .enter => |enter| {
                self.leavePointer();
                self.pointer_head = self.find(enter.surface);
                if (self.pointer_head) |head| head.motion(@backingInt(enter.surface_x), @backingInt(enter.surface_y));
            },
            .motion => |move| if (self.pointer_head) |head| head.motion(@backingInt(move.surface_x), @backingInt(move.surface_y)),
            .leave => self.leavePointer(),
            .button => |button| {
                const head = self.pointer_head orelse return;
                if (button.button != 272 or self.feedback == .checking) return;
                if (button.state == .released and head.pressed and head.hover) {
                    if (window and self.feedback == .start) {
                        if (head.feedback == .start and head == self.keyboard_head and head.serial == null)
                            self.feedback = .ready;
                    } else self.submit(head);
                }
                head.pressed = button.state == .pressed and head.hover;
            },
            else => {},
        }
    }

    fn leaveKey(self: *Client) void {
        self.cancel();
        if (self.keyboard_head) |head| head.enter_down = false;
        self.keyboard_head = null;
    }

    fn onKey(self: *Client, _: *Connection, _: wl.Keyboard, event: wl.Keyboard.Event) !void {
        switch (event) {
            .keymap => |map| {
                // zig-audit: acknowledge discard
                // reason: Retire the descriptor after parsing or rejecting the map.
                defer _ = std.os.linux.close(map.fd);
                if (options.pam) {
                    self.cancel();
                    if (map.format != .xkb_v1 or !snow_auth_keymap(map.fd, map.size)) return error.LockKeymap;
                }
            },
            .modifiers => |mods| if (options.pam) snow_auth_modifiers(mods.mods_depressed, mods.mods_latched, mods.mods_locked, mods.group),
            .enter => |enter| {
                self.leaveKey();
                self.keyboard_head = self.find(enter.surface);
            },
            .leave => self.leaveKey(),
            .key => |key| {
                const head = self.keyboard_head orelse return;
                if (!self.active or self.finished) return;
                if (options.pam and key.key == 1 and key.state == .pressed) {
                    self.cancel();
                    if (window) self.finished = true;
                    return;
                }
                if (head.serial != null or head.painted == null or self.feedback == .checking) return;
                if (window and (self.feedback == .start or self.cancelled)) return;
                if (key.key == 28 or (options.pam and key.key == 96)) {
                    if (key.state == .released and head.enter_down) self.submit(head);
                    head.enter_down = key.state == .pressed;
                } else if (options.pam and key.state == .pressed) {
                    head.enter_down = false;
                    self.feedback = switch (snow_auth_key(key.key)) {
                        0 => .ready,
                        1 => .entered,
                        else => .invalid,
                    };
                }
            },
            else => {},
        }
    }

    fn onLock(self: *Client, _: *Connection, _: ext.SessionLockV1, event: ext.SessionLockV1.Event) void {
        switch (event) {
            .locked => self.active = true,
            .finished => self.finished = true,
        }
    }
};

fn connect(init: std.process.Init, owner: *@import("wayland-client").Owner, domain: *@import("wayland-client").Domain) !*Connection {
    if (!window) {
        var fd = try providerFd(init);
        defer if (fd >= 0) {
            // zig-audit: acknowledge discard
            // reason: Until admission consumes fd the provider owns this exact descriptor.
            _ = std.os.linux.close(fd);
        };
        return owner.adopt(domain, init.gpa, &fd, .{});
    }
    if (synthetic) {
        const text = init.environ_map.get("WAYLAND_SOCKET") orelse return error.TestSocketRequired;
        if (try std.fmt.parseInt(c_int, text, 10) < 3) return error.TestSocketRequired;
    } else {
        if (!@import("pam-trial.zig").foreground()) return error.ForegroundTerminalRequired;
        const dir = init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.NoDisplay;
        const name = init.environ_map.get("WAYLAND_DISPLAY") orelse return error.NoDisplay;
        if (!std.fs.path.isAbsolute(dir) or name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null or
            init.environ_map.get("WAYLAND_SOCKET") != null) return error.NoDisplay;
    }
    const conn = try owner.connect(domain, init.gpa, init.environ_map, .{});
    if ((try peerIdentity((try conn.pollInterest()).fd)).uid != std.os.linux.getuid()) return error.DisplayOwner;
    return conn;
}

fn providerFd(init: std.process.Init) !c_int {
    const linux = std.os.linux;
    if (!std.mem.eql(u8, init.environ_map.get("WAYLAND_SOCKET") orelse "", "3")) return error.ProviderSocketRequired;
    // Validate the inherited socket before opening anything that could reuse fd 3.
    const peer = peerIdentity(3) catch return error.ProviderSocketRequired;
    if (peer.pid != linux.getppid() or peer.uid != linux.getuid()) return error.ProviderSocketRequired;
    inline for (.{ linux.SO.TYPE, linux.SO.DOMAIN }, .{ linux.SOCK.STREAM, linux.AF.UNIX }) |option, expected| {
        var value: u32 = 0;
        var size: linux.socklen_t = @sizeOf(u32);
        if (linux.errno(linux.getsockopt(3, linux.SOL.SOCKET, option, std.mem.asBytes(&value), &size)) != .SUCCESS or
            size != @sizeOf(u32) or value != expected) return error.ProviderSocketRequired;
    }
    if (linux.errno(linux.fcntl(3, linux.F.SETFD, @as(u32, linux.FD_CLOEXEC))) != .SUCCESS) return error.ProviderSocketRequired;
    return 3;
}

/// The trial finishes after one result. It owns no session lock.
fn runWindow(client: *Client, conn: *Connection) !u8 {
    if (client.shell == null or client.keyboard == null or client.pointer == null) return error.TrialUnavailable;
    client.active = true;
    const head = &client.heads[0];
    try head.open(conn, client);
    while (!client.finished and !client.unlock and !client.cancelled and client.feedback != .failed) {
        try head.draw(conn);
        try client.dispatch(conn);
    }
    if (client.finished or client.cancelled) {
        std.debug.print("CANCELLED  No result accepted.\n", .{});
        return 2;
    }
    if (!client.unlock) {
        std.debug.print("DENIED  No retry.\n", .{});
        return 1;
    }
    std.debug.print("PASS  Graphical PAM authentication and account check succeeded.\n", .{});
    return 0;
}

/// Run the single purpose selected at build time.
pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len == 0) return error.InvalidArguments;
    return run(init, args[1..]);
}

/// Run the selected locker role with arguments after its command name.
pub fn run(init: std.process.Init, args: []const []const u8) !u8 {
    // A fixture-only identity receipt precedes every display or PAM action.
    // This declaration is absent in both real application artifacts.
    if (@hasDecl(options, "fixture_kind") and args.len == 1 and std.mem.eql(u8, args[0], "--fixture-kind")) {
        std.debug.print("snowman-lock-fixture/v1 {s}\n", .{options.fixture_kind});
        return 0;
    }
    if (options.pam) {
        if (args.len != 0) return error.InvalidArguments;
    } else if (args.len != 1 or !std.mem.eql(u8, args[0], "--simulate-unlock")) return error.PrivatePreviewOnly;
    var domain = @import("wayland-client").Domain.init(1);
    // zig-audit: acknowledge catch_unreachable
    // reason: The sole connection owner has already closed before the domain retires.
    defer domain.deinit() catch unreachable;
    var owner: @import("wayland-client").Owner = .{};
    // zig-audit: acknowledge catch_unreachable
    // reason: This address-stable owner is closed outside dispatch by its sole owner.
    defer owner.close() catch unreachable;
    const conn = try connect(init, &owner, &domain);
    if (options.pam) {
        const directory: ?[:0]const u8 = if (@hasDecl(options, "test_service"))
            try std.Io.Dir.cwd().realPathFileAlloc(init.io, std.fs.path.dirname(options.test_service) orelse return error.TestPolicy, init.arena.allocator())
        else
            null;
        if (!snow_auth_init(if (directory) |dir| dir.ptr else null)) return error.LockInputProtection;
    }
    defer if (options.pam) snow_auth_finish();
    var view: art = undefined;
    const profile = if (options.pam and !synthetic and !window) try art.profilePath(init) else null;
    defer if (profile) |path| init.gpa.free(path);
    try view.init(init.gpa, if (profile) |path| .{ .io = init.io, .path = path } else null);
    defer view.deinit();
    var client: Client = .{ .gpa = init.gpa, .view = &view };
    defer {
        for (&client.heads) |*head| head.deinit();
        if (client.shm) |shm| shm.destroy();
    }
    const s = conn.requests();
    const reg = try (wl.Display{ .id = .display, .stamp = s.display().stamp }).getRegistry(s);
    try conn.setListener(reg, &client, Client.registry);
    try conn.roundtrip();
    try conn.roundtrip();
    if (client.shm == null or client.compositor == null or client.viewporter == null or client.fractional == null) return error.PreviewUnavailable;
    if (window) return runWindow(&client, conn);
    if (client.manager == null or client.heads[0].global == 0 or (options.pam and client.keyboard == null) or (client.keyboard == null and client.pointer == null))
        return error.PreviewUnavailable;
    const lock = try client.manager.?.lock(s);
    client.lock = lock;
    try conn.setListener(lock, &client, Client.onLock);
    // Wait for the compositor's opaque cover before asking for roles.
    while (!client.active and !client.finished) {
        try waitEvents(conn);
    }
    if (!client.active) {
        try lock.destroy(s);
        try conn.roundtrip();
        return error.LockRefused;
    }
    for (&client.heads) |*head| {
        if (head.global != 0 and head.presenter == null) try head.open(conn, &client);
    }
    while (!client.finished and !client.unlock) {
        try client.dispatch(conn);
        if (!client.finished and !client.unlock) {
            for (&client.heads) |*head| try head.draw(conn);
        }
    }
    if (client.finished or !client.unlock) return error.ProviderFinished;
    client.lock = null;
    try lock.unlockAndDestroy(s);
    try conn.roundtrip();
    for (&client.heads) |*head| {
        if (head.presenter == null) continue;
        try head.role.destroy(s);
        try head.fractional.destroy(s);
        try head.viewport.destroy(s);
        try head.surface.destroy(s);
    }
    try conn.flush();
    return 0;
}

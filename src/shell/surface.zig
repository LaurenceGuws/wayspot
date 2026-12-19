//! Wayspot surface policy. Wattle owns connection, protocol, input and buffers.
const std = @import("std");
const wattle = @import("wattle_ui_window");
const Window = wattle.Window;

/// Input facts translated into Wayspot interaction events.
pub const Input = @import("input.zig");
/// Keysym constants used only for product shortcuts.
pub const keysyms = wattle.keysyms;
/// Number of available output slots, not the number of connected monitors.
pub const max_outputs = Window.output_capacity;
// One keyboard overlay (picker or clipboard) plus the notification banner.
const transient_surface_capacity = 2;
/// Wattle's fractional-scale units.
pub const scale_unit = wattle.geometry.scale_unit;

const max_side = 4096;
const max_buffer_bytes = 16 * 1024 * 1024;

/// A frame size; budgeting and rounding use Wattle's geometry contracts.
pub const Extent = struct {
    width: u32,
    height: u32,

    fn upstream(size: Extent) wattle.geometry.Extent {
        return .{ .width = size.width, .height = size.height };
    }

    fn convert(size: wattle.geometry.Extent) Extent {
        return .{ .width = size.width, .height = size.height };
    }

    /// Validate dimensions and backing extent against the product budget.
    pub fn validate(size: Extent) !void {
        // zig-audit: acknowledge discard
        // reason: Use the same budget check as Wattle drawing without allocating pixels here.
        _ = try size.upstream().layout(max_side, max_buffer_bytes);
    }

    /// Convert to physical pixels without bypassing either size bound.
    pub fn scaled(size: Extent, scale: u32) !Extent {
        try size.validate();
        const result = convert(try size.upstream().pixels(scale, max_side));
        try result.validate();
        return result;
    }
};

/// Product paint callback view; no exposure of the underlying buffer owner.
pub const Frame = struct {
    logical_extent: Extent,
    scale_120: u32,
    extent: Extent,
    stride: u32,
    pixels: []u8,
};

/// The independent readiness fences that can postpone a paint.
pub const Draw = Window.Draw;
/// The product chooses a role, anchor, layer and interactivity; Wattle enforces it.
pub const Role = enum { picker, clipboard, notification, panel };
/// Borrowed output facts from a Wattle display turn.
pub const Output = Window.OutputInfo;

/// Stable Wattle display owner with Wayspot's event-loop and seat policy.
pub const Display = struct {
    allocator: std.mem.Allocator,
    domain: wattle.Domain,
    window: *Window.Display = undefined,
    failed: bool = false,
    sync_pending: bool = false,

    /// Discovery and layer availability are separate from surface configure.
    pub const Status = enum { discovering, ready, unavailable, failed };

    /// Open one explicit Zig Window transport. The caller drives discovery.
    pub fn open(allocator: std.mem.Allocator, env: *std.process.Environ.Map) !*Display {
        const display = try allocator.create(Display);
        errdefer allocator.destroy(display);
        display.* = .{ .allocator = allocator, .domain = wattle.Domain.init(1) };
        const locale = for ([_][]const u8{ "LC_ALL", "LC_CTYPE", "LANG" }) |name| {
            if (env.get(name)) |value| if (value.len != 0) break value;
        } else "C.UTF-8";
        const seat = if (std.mem.eql(u8, env.get("XDG_SESSION_DESKTOP") orelse "", "Hyprland")) "Hyprland" else "seat0";
        display.window = try Window.Display.open(allocator, &display.domain, env, .{
            .surfaces = max_outputs + transient_surface_capacity + 1,
            .buffers_per_surface = 3,
            .max_side = max_side,
            .max_buffer_bytes = max_buffer_bytes,
            .mapped_bytes = 3 * max_buffer_bytes * (max_outputs + transient_surface_capacity + 1),
            .seat_name = seat,
            .compose_locale = locale,
            .cursor_mode = .prefer_shape,
            .ime = true,
        });
        errdefer {
            display.window.destroy() catch |err| std.debug.panic("Wayspot UI startup retirement: {t}", .{err});
            display.domain.deinit() catch |err| std.debug.panic("Wayspot UI startup domain retirement: {t}", .{err});
        }
        try display.flush();
        return display;
    }

    /// Retire the display after all caller surface leases are gone.
    pub fn destroy(d: *Display) void {
        d.window.destroy() catch |err| std.debug.panic("Wayspot UI display retirement: {t}", .{err});
        d.domain.deinit() catch |err| std.debug.panic("Wayspot UI domain retirement: {t}", .{err});
        d.allocator.destroy(d);
    }

    /// Report discovery state and the required layer-shell capability.
    pub fn status(d: *const Display) Status {
        if (d.failed or d.window.conn.failure() != null) return .failed;
        if (!d.window.ready()) return .discovering;
        return if (d.window.layers == null) .unavailable else .ready;
    }

    /// Borrow readiness for the one selected Zig connection.
    pub fn pollFd(d: *Display) std.posix.pollfd {
        const invalid: std.posix.pollfd = .{ .fd = -1, .events = 0, .revents = 0 };
        if (d.failed) return invalid;
        const token = d.window.interest() catch {
            d.failed = true;
            return invalid;
        };
        // Zig interests have no prepared read or retained external lease.
        d.window.cancel(token) catch {
            d.failed = true;
            return invalid;
        };
        return token.poll;
    }

    /// Borrow only the descriptor identity, not permission to read it.
    pub fn fd(d: *Display) std.posix.fd_t {
        return d.pollFd().fd;
    }

    /// Consume exactly the readiness supplied by the product loop, including
    /// writes when a bounded flush left requests pending.
    pub fn advance(d: *Display, events: i16) !void {
        if (d.failed) return error.WaylandConnectionFailed;
        errdefer d.failed = true;
        var token = try d.window.interest();
        token.poll.revents = events;
        try d.window.advance(token);
        d.sync_pending = d.window.sync != null;
        try d.flush();
    }

    /// Drain output until idle or yield to writable readiness.
    pub fn flush(d: *Display) !void {
        if (d.failed) return error.WaylandConnectionFailed;
        errdefer d.failed = true;
        while (true) switch (try d.window.flushSome()) {
            .transferred => continue,
            .idle, .blocked, .interrupted => return,
        };
    }

    /// Queue one compositor fence before an out-of-band focus request.
    pub fn requestSync(d: *Display) !void {
        try d.window.barrier();
        d.sync_pending = true;
        try d.flush();
    }

    /// Snapshot of committed output occurrences. Borrow names until dispatch.
    pub fn outputs(d: *const Display) [max_outputs]?Output {
        return d.window.outputSnapshot();
    }

    /// Whether the compositor announced an XDG popup factory.
    pub fn supportsPopup(d: *const Display) bool {
        return d.window.wm != null;
    }

    /// Time in nanoseconds of the next consumer-admitted keyboard repeat.
    pub fn repeatDeadline(d: *const Display) ?u64 {
        return d.window.repeatDeadline();
    }

    /// Emit at most one synthetic picker repeat, behind queued real input.
    pub fn advanceRepeat(d: *Display) !void {
        // zig-audit: acknowledge discard
        // reason: The same event turn drains the resulting repeat, if any.
        _ = try d.window.advanceRepeat(try wattle.wait.nowNs(), Input.repeatEligible);
    }
};

/// Product-owned visible surface and its transient interaction state.
pub const Surface = struct {
    display: *Display,
    window: *Window.Surface,
    output: ?Window.OutputId = null,
    scroll: Input.Scroll = .{},
    field: ?wattle.ime.Field = null,
    text_input: bool = false,

    /// Create the selected Wayspot layer using Wattle's buffer and input owners.
    pub fn create(d: *Display, role: Role, requested: Extent, output: ?Window.OutputId) !*Surface {
        try requested.validate();
        const target = if (output) |output_id| d.window.outputObject(output_id) orelse return error.InvalidOutput else null;
        const layer = Window.Role{ .layer = .{
            .output = target,
            .namespace = switch (role) {
                .picker => "wayspot-picker",
                .clipboard => "wayspot-clipboard",
                .notification => "wayspot-notification",
                .panel => "wayspot-shell-panel",
            },
            .level = if (role == .picker or role == .clipboard) .overlay else .top,
            .anchor = switch (role) {
                .picker, .clipboard => .{},
                .notification => .{ .top = true, .right = true },
                .panel => .{ .top = true },
            },
            .exclusive_zone = if (role == .panel) @intCast(requested.height) else -1,
            .keyboard = if (role == .picker or role == .clipboard) .exclusive else .none,
            .margin = if (role == .notification) .{ 16, 16, 0, 0 } else .{ 0, 0, 0, 0 },
        } };
        const s = try d.allocator.create(Surface);
        errdefer d.allocator.destroy(s);
        s.* = .{ .display = d, .window = try Window.Surface.create(d.window, requested.upstream(), layer), .output = output, .text_input = role == .picker or role == .clipboard };
        errdefer s.window.destroy() catch |err| std.log.warn("Wayspot failed surface retirement: {t}", .{err});
        try d.flush();
        return s;
    }

    fn placement(anchor: [4]i32) !Window.PopupPlacement {
        if (anchor[2] <= 0 or anchor[3] <= 0) return error.InvalidPopupAnchor;
        return .{ .x = anchor[0], .y = anchor[1], .width = @intCast(anchor[2]), .height = @intCast(anchor[3]) };
    }

    /// Create a pointer-only popup under an existing product panel.
    pub fn createPopup(parent: *Surface, requested: Extent, anchor: [4]i32) !*Surface {
        const d = parent.display;
        const s = try d.allocator.create(Surface);
        errdefer d.allocator.destroy(s);
        try requested.validate();
        s.* = .{
            .display = d,
            .window = try Window.Surface.create(d.window, requested.upstream(), .{ .layer_popup = .{ .parent = parent.window, .placement = try placement(anchor) } }),
            .output = parent.output,
        };
        errdefer s.window.destroy() catch |err| std.log.warn("Wayspot failed popup retirement: {t}", .{err});
        try d.flush();
        return s;
    }

    /// Reposition and await current compositor geometry before repaint.
    pub fn resizePopup(s: *Surface, requested: Extent, anchor: [4]i32) !void {
        try requested.validate();
        try s.window.repositionPopup(requested.upstream(), try placement(anchor));
        try s.display.flush();
    }

    /// Limit the product menu to the remaining output and storage budget.
    pub fn popupHeightLimit(s: *const Surface) ?u32 {
        const output_id = s.output orelse return null;
        for (s.display.outputs()) |slot| {
            const target = slot orelse continue;
            if (target.id != output_id) continue;
            const pixels = target.pixels orelse return null;
            const available = @as(u64, pixels.height) * scale_unit / s.scale() -| (s.configured() orelse Extent.convert(s.window.requested)).height;
            const width = (wattle.geometry.Extent{ .width = 306, .height = 1 }).pixels(s.scale(), max_side) catch return null;
            const max_px = @min(max_side, max_buffer_bytes / (4 * width.width));
            const limit: u32 = @intCast(@min(available, @min(@as(u64, max_px) * scale_unit / s.scale(), max_side)));
            return if (limit >= 27) limit else null;
        }
        return null;
    }

    /// Current compositor-admitted logical geometry.
    pub fn configured(s: *const Surface) ?Extent {
        return if (s.window.logical) |extent| Extent.convert(extent) else null;
    }

    /// Current backing scale, in Wattle scale units.
    pub fn scale(s: *const Surface) u32 {
        return s.window.scale;
    }

    /// Compositor dismissed this role; no more buffer publication.
    pub fn closed(s: *const Surface) bool {
        return s.window.closed;
    }

    /// Bounded diagnostic ID of this surface occurrence.
    pub fn id(s: *const Surface) u32 {
        return @backingInt(s.window.surface.id);
    }

    /// Whether the selected pointer currently targets this exact surface.
    pub fn hasPointer(s: *const Surface) bool {
        const focus = s.display.window.input.pointer_focus orelse return false;
        return focus.stamp == s.window.surface.stamp;
    }

    /// Consume the next ordered event that has a product interpretation.
    pub fn nextEvent(s: *Surface) !?Input.Event {
        const d = s.display.window;
        while (d.input.popDeliveryFor(s.window.surface)) |delivery| {
            if (s.text_input and delivery == .input and delivery.input.value == .key) {
                const key = delivery.input.value.key;
                if (key.pressed and !key.repeated and Input.repeatEligible(key)) {
                    // zig-audit: acknowledge discard
                    // reason: A physical release may supersede the ticket before delivery; only the armed deadline matters.
                    _ = try d.armRepeat(delivery.input, try wattle.wait.nowNs(), 60);
                }
            }
            if (delivery == .ime and delivery.ime == .leave) s.field = null;
            if (s.scroll.translate(delivery)) |event| return event;
        }
        return null;
    }

    /// Check whether ordered Wattle facts remain for this surface.
    pub fn hasEvents(s: *const Surface) bool {
        return s.display.window.input.hasFor(s.window.surface);
    }

    /// Publish the product's caret and surrounding text outside the paint borrow.
    pub fn setImeContext(s: *Surface, text: []const u8, rect: [4]i32, from_ime: bool) !void {
        const d = s.display.window;
        const focus = d.input.imeFocus() orelse return;
        if (focus.surface.stamp != s.window.surface.stamp) return;
        var storage: [256:0]u8 = @splat(0);
        if (text.len > storage.len) return error.ImeText;
        @memcpy(storage[0..text.len], text);
        const size: i32 = @intCast(text.len);
        const context: wattle.ime.Context = .{
            .surrounding = .{ .text = storage[0..text.len :0], .cursor = size, .anchor = size },
            .rectangle = .{ .x = rect[0], .y = rect[1], .width = rect[2], .height = rect[3] },
            .cause = if (from_ime) .input_method else .other,
        };
        if (s.field) |field| {
            if (std.meta.eql(field.focus, focus)) {
                // zig-audit: acknowledge discard
                // reason: Stale serial or identical context means there was nothing new to send.
                _ = try d.updateIme(field, context);
                return s.display.flush();
            }
        }
        s.field = try d.enableIme(focus, context);
        try s.display.flush();
    }

    /// Mark content dirty without taking a rendering or transport lease.
    pub fn invalidate(s: *Surface) void {
        s.window.invalidate();
    }

    /// True only when there is a dirty frame and every Wattle fence admits it.
    pub fn canDraw(s: *const Surface) bool {
        return s.window.dirty and s.window.canDraw();
    }

    /// Draw through Wattle's release-fenced CPU buffer; no pixels are copied by this adapter.
    pub fn draw(
        s: *Surface,
        // zig-audit: acknowledge anytype
        // reason: Product painter contexts stay concrete and synchronous.
        context: anytype,
        // zig-audit: acknowledge anytype
        // reason: The selected product painter consumes the matching typed context.
        comptime paint: anytype,
    ) !Draw {
        const Adapter = struct {
            fn drawFrame(ctx: @TypeOf(context), frame: Window.Frame) !void {
                try paint(ctx, .{
                    .logical_extent = Extent.convert(frame.logical),
                    .scale_120 = frame.scale,
                    .extent = Extent.convert(frame.layout.extent),
                    .stride = frame.layout.stride,
                    .pixels = std.mem.sliceAsBytes(frame.pixels),
                });
            }
        };
        const result = try s.window.draw(context, Adapter.drawFrame);
        if (result == .presented) try s.display.flush();
        return result;
    }

    /// Caller must retire the popup before its panel; plain draws borrow no surface.
    pub fn destroy(s: *Surface) !void {
        const d = s.display;
        defer d.allocator.destroy(s);
        try s.window.destroy();
        if (!d.failed) try d.flush();
    }
};

/// Read the shared monotonic clock used for Wattle repeat deadlines.
pub fn inputNow() !u64 {
    return wattle.wait.nowNs();
}

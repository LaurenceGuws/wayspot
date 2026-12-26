//! Loads the Wayspot Lua modules and copies a validated frame across the VM boundary.
const std = @import("std");
const Lua = @import("lua_mod");
const Render = @import("wattle_render");
const Icons = @import("wattle_icons");
/// Static control icons admitted by the shell’s Lua module.
pub const ControlIcons = Icons.Catalog(&.{
    .lucide_layout_grid, .lucide_clipboard, .lucide_bell,      .lucide_x,
    .wattle_video,       .wattle_stop,      .wattle_hourglass,
});
/// Exact raster sizes available to the shell’s CPU painter.
pub const control_icon_sizes = Icons.sizes;
const Semantics = @import("wattle_ui").semantics;
const RowLayout = @import("wattle_ui").RowLayout;
const RowRange = @import("wattle_ui").RowRange;
const Snowman = @import("../snowman.zig");
const Tray = @import("../tray/host.zig");
const TrayFeed = @import("../tray/feed.zig").Feed;
const ClipboardList = @import("../clipboard/list.zig");
const ClipboardDraft = @import("../clipboard/draft.zig");
const ClipboardEditor = @import("../clipboard/editor.zig");
const Preview = @import("../clipboard/preview.zig");
const Region = @import("../portal/region.zig");
const Portal = @import("../portal/request.zig");
const Recording = @import("../portal/record_job.zig");
const Notice = @import("../notifications/history.zig").Presentation;

const Applications = @import("../apps/desktop_files.zig");
const AppIcons = @import("../apps/icons.zig").Cache;

// Text is escaped byte by byte; leave room for all admitted collections at once.
const snapshot_bytes = 128 * 1024;

/// One application record borrowed from the resident catalogue.
pub const App = Applications.SearchResults.Row;
/// Exact desktop ID copied through the Lua and painted-action boundary.
pub const AppId = struct {
    bytes: [Applications.id_capacity]u8 = @splat(0),
    len: u16 = 0,

    /// Borrows the active bytes without copying.
    pub fn text(self: *const AppId) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// Name of an opt-in keyboard capture, supplied by the authored view.
pub const Capture = struct {
    bytes: [24]u8 = @splat(0),
    len: u8 = 0,

    /// Borrow the active name for the view's keyboard state.
    pub fn text(self: *const Capture) []const u8 {
        return self.bytes[0..self.len];
    }
};

/// One validated application search string, owned independently of Lua.
pub const AppQuery = struct {
    bytes: [256]u8 = @splat(0),
    len: u16 = 0,

    /// Borrow the query for the existing native ranker.
    pub fn text(self: *const AppQuery) []const u8 {
        return self.bytes[0..self.len];
    }
};

const SurfaceName = @import("../surface_name.zig");
const MenuTarget = struct { item: u32, generation: u64, row: i32 };
const MenuNavigation = struct { item: u32, generation: u64, direction: @import("../tray/feed.zig").Direction };

/// Opt-in repeat policy for authored navigation and text fields.
pub const Repeat = enum {
    off,
    navigation,
    text,

    fn parse(value: Lua.Value) !Repeat {
        return std.meta.stringToEnum(Repeat, value.string() orelse return error.ExpectedString) orelse error.LayerConfig;
    }
};

/// Authored anchored surface with bounded dimensions and its own key policy.
pub const Popup = struct {
    width: u32,
    height: u32,
    gap: ?u8 = null,
    radius: u32 = 0,
    corner_style: Render.CornerStyle = .circular,
    border: ?Layer.Border = null,
    height_for_rows: ?Lua.Callback,
    view: Lua.Callback,
    on_key: Lua.Callback,
    on_scroll: ?Lua.Callback,
    key_repeat: Repeat = .off,

    fn parse(vm: *Lua, value: Lua.Value) !Popup {
        var width: ?u32 = null;
        var height: ?u32 = null;
        var gap: ?u8 = null;
        var radius: u32 = 0;
        var corner_style: Render.CornerStyle = .circular;
        var border: ?Layer.Border = null;
        var height_for_rows: ?Lua.Callback = null;
        var view: ?Lua.Callback = null;
        var on_key: ?Lua.Callback = null;
        var on_scroll: ?Lua.Callback = null;
        var key_repeat: Repeat = .off;
        errdefer {
            releaseCallback(vm, view);
            releaseCallback(vm, on_key);
            releaseCallback(vm, on_scroll);
            releaseCallback(vm, height_for_rows);
        }
        var fields = try value.table();
        defer fields.deinit();
        while (fields.next()) |entry| {
            const key = entry.key.string() orelse return error.ExpectedConfigKey;
            if (eq(key, "width")) {
                width = try number(entry.value, 2048);
            } else if (eq(key, "height")) {
                height = try number(entry.value, 2048);
            } else if (eq(key, "gap")) {
                gap = @intCast(try number(entry.value, 64));
            } else if (eq(key, "radius")) {
                radius = try number(entry.value, 64);
            } else if (eq(key, "corner_style")) {
                corner_style = std.meta.stringToEnum(Render.CornerStyle, entry.value.string() orelse return error.ExpectedString) orelse return error.CornerStyle;
            } else if (eq(key, "border")) {
                border = try Layer.Border.parse(entry.value);
            } else if (eq(key, "height_for_rows")) {
                height_for_rows = try vm.retain(entry.value);
            } else if (eq(key, "view")) {
                view = try vm.retain(entry.value);
            } else if (eq(key, "on_key")) {
                on_key = try vm.retain(entry.value);
            } else if (eq(key, "on_scroll")) {
                on_scroll = try vm.retain(entry.value);
            } else if (eq(key, "key_repeat")) {
                key_repeat = try Repeat.parse(entry.value);
            } else return error.UnknownField;
        }
        const w = width orelse return error.PopupConfig;
        const h = height orelse return error.PopupConfig;
        if (w == 0 or h == 0 or @as(u64, w) * h > 512 * 1024) return error.PopupConfig;
        return .{ .width = w, .height = h, .gap = gap, .radius = radius, .corner_style = corner_style, .border = border, .height_for_rows = height_for_rows, .view = view orelse return error.PopupConfig, .on_key = on_key orelse return error.PopupConfig, .on_scroll = on_scroll, .key_repeat = key_repeat };
    }

    fn release(self: Popup, vm: *Lua) void {
        releaseCallback(vm, self.view);
        releaseCallback(vm, self.on_key);
        releaseCallback(vm, self.on_scroll);
        releaseCallback(vm, self.height_for_rows);
    }

    /// Root and nested menus keep the same paint options on every resize.
    pub fn layer(self: Popup, height: u32) Layer {
        return .{
            .width = self.width,
            .height = height,
            .radius = self.radius,
            .corner_style = self.corner_style,
            .border = self.border,
            .view = self.view,
            .on_key = self.on_key,
            .on_scroll = self.on_scroll,
            .key_repeat = self.key_repeat,
        };
    }

    /// Measure a ready menu from its visible row count; the authored height is the maximum.
    pub fn menuHeight(spec: Popup, runtime: *Runtime, rows: usize) !u32 {
        const measure = spec.height_for_rows orelse return spec.height;
        const vm = &runtime.vm;
        var source: [32]u8 = undefined;
        // zig-audit: acknowledge discard
        // reason: The protected callback consumes the bounded visible-row argument.
        _ = try vm.run(try std.fmt.bufPrint(&source, "return {d}", .{rows}));
        defer vm.discardResult();
        const height = try number(try vm.callWithResult(measure, 10_000), spec.height);
        return if (height != 0) height else error.PopupConfig;
    }
};

/// Deliver a vertical pointer delta in logical units. Only true requests redraw.
pub fn onScroll(runtime: *Runtime, callback: Lua.Callback, delta: f64) !bool {
    const vm = &runtime.vm;
    var source: [80]u8 = undefined;
    // zig-audit: acknowledge discard
    // reason: The protected callback consumes the finite Wayland fixed-point delta.
    _ = try vm.run(try std.fmt.bufPrint(&source, "return {d}", .{delta}));
    defer vm.discardResult();
    return (try vm.callWithResult(callback, 10_000)).boolean() orelse error.InvalidScrollResult;
}

/// A profile-owned surface that may be opened without a parent window.
pub const NamedSurface = struct {
    name: SurfaceName,
    role: union(enum) { layer: Layer, window: Toplevel },
};

/// Maximum authored standalone surfaces per resident.
pub const max_surfaces = 8;

/// Placement and reservation policy for one authored surface.
pub const Layer = struct {
    output: ?[]const u8 = null,
    monospace_font: ?[]const u8 = null,
    edge: ?Edge = .bottom,
    cover_output: bool = false,
    transparent: bool = false,
    level: enum { background, bottom, top, overlay } = .top,
    alignment: enum { start, center, end } = .center,
    width: u32 = 928,
    height: u32 = 52,
    fill_width: bool = false,
    fill_height: bool = false,
    margin: u32 = 0,
    reserve: bool = false,
    reserve_gap: u32 = 0,
    radius: u32 = 0,
    corner_style: Render.CornerStyle = .circular,
    border: ?Border = null,
    view: Lua.Callback,
    on_key: ?Lua.Callback = null,
    on_scroll: ?Lua.Callback = null,
    key_repeat: Repeat = .off,
    popup: ?Popup = null,

    /// An anchored layer edge. A null edge centers a fixed-size layer.
    pub const Edge = enum { top, bottom, left, right };

    /// Caller-authored inset border shared by layer and popup roles.
    pub const Border = struct {
        width: u32,
        color: u32,

        fn parse(value: Lua.Value) !Border {
            var width: ?u32 = null;
            var color: ?u32 = null;
            var fields = try value.table();
            defer fields.deinit();
            while (fields.next()) |entry| {
                const key = entry.key.string() orelse return error.LayerBorder;
                if (eq(key, "width")) {
                    width = try number(entry.value, 64);
                } else if (eq(key, "color")) {
                    color = try number(entry.value, 0xffffff);
                } else return error.LayerBorder;
            }
            const thickness = width orelse return error.LayerBorder;
            if (thickness == 0) return error.LayerBorder;
            return .{ .width = thickness, .color = color orelse return error.LayerBorder };
        }
    };

    /// Whether the role needs alpha buffers and a whole-viewport finish.
    pub fn hasFrameFinish(self: Layer) bool {
        return self.radius != 0 or self.border != null;
    }

    /// Decode one explicit layer declaration, independent of its lifecycle host.
    pub fn parse(allocator: std.mem.Allocator, vm: *Lua, value: Lua.Value) !Layer {
        var config: Layer = .{ .view = undefined };
        var has_render = false;
        errdefer {
            if (has_render) releaseCallback(vm, config.view);
            config.releaseFields(allocator, vm);
        }
        var fields = try value.table();
        defer fields.deinit();
        while (fields.next()) |entry| {
            const key = entry.key.string() orelse return error.ExpectedConfigKey;
            if (eq(key, "view")) {
                config.view = try vm.retain(entry.value);
                has_render = true;
            } else if (eq(key, "on_key")) {
                config.on_key = try vm.retain(entry.value);
            } else if (eq(key, "on_scroll")) {
                config.on_scroll = try vm.retain(entry.value);
            } else if (eq(key, "key_repeat")) {
                config.key_repeat = try Repeat.parse(entry.value);
            } else if (eq(key, "popup")) {
                config.popup = try Popup.parse(vm, entry.value);
            } else if (eq(key, "output")) {
                config.output = try allocator.dupe(u8, try checkedText(entry.value, 96));
            } else if (eq(key, "monospace_font")) {
                const path = try checkedText(entry.value, 1024);
                if (!std.fs.path.isAbsolute(path) or std.mem.indexOfScalar(u8, path, 0) != null) return error.ViewFontPath;
                config.monospace_font = try allocator.dupe(u8, path);
            } else if (eq(key, "edge")) {
                const edge = entry.value.string() orelse return error.ExpectedString;
                config.edge = if (eq(edge, "center")) null else std.meta.stringToEnum(Edge, edge) orelse return error.LayerEdge;
            } else if (eq(key, "level")) {
                config.level = std.meta.stringToEnum(@FieldType(Layer, "level"), entry.value.string() orelse return error.ExpectedString) orelse return error.LayerConfig;
            } else if (eq(key, "align")) {
                config.alignment = std.meta.stringToEnum(@FieldType(Layer, "alignment"), entry.value.string() orelse return error.ExpectedString) orelse return error.LayerConfig;
            } else if (eq(key, "cover_output")) {
                config.cover_output = entry.value.boolean() orelse return error.ExpectedBoolean;
            } else if (eq(key, "transparent")) {
                config.transparent = entry.value.boolean() orelse return error.ExpectedBoolean;
            } else if (eq(key, "reserve")) {
                config.reserve = entry.value.boolean() orelse return error.ExpectedBoolean;
            } else if (eq(key, "reserve_gap")) {
                config.reserve_gap = try number(entry.value, 64);
            } else if (eq(key, "radius")) {
                config.radius = try number(entry.value, 64);
            } else if (eq(key, "border")) {
                config.border = try Border.parse(entry.value);
            } else if (eq(key, "corner_style")) {
                config.corner_style = std.meta.stringToEnum(Render.CornerStyle, entry.value.string() orelse return error.ExpectedString) orelse return error.CornerStyle;
            } else if (eq(key, "width") or eq(key, "height")) {
                const fill = if (entry.value.string()) |text| eq(text, "fill") else false;
                if (eq(key, "width")) {
                    config.fill_width = fill;
                    if (!fill) config.width = try number(entry.value, 8192);
                } else {
                    config.fill_height = fill;
                    if (!fill) config.height = try number(entry.value, 8192);
                }
            } else if (eq(key, "margin")) {
                config.margin = try number(entry.value, 64);
            } else return error.UnknownField;
        }
        if (config.cover_output and config.edge != null) return error.LayerConfig;
        if (config.transparent and config.hasFrameFinish()) return error.LayerConfig;
        const horizontal = config.edge == .top or config.edge == .bottom;
        if (config.edge == null and (config.reserve or config.margin != 0 or config.alignment != .center or
            config.fill_width or config.fill_height or config.popup != null)) return error.LayerConfig;
        if ((config.fill_width or config.fill_height or config.reserve) and config.alignment != .center) return error.LayerConfig;
        if (!has_render or (!config.reserve and config.reserve_gap != 0) or (config.key_repeat != .off and config.on_key == null) or config.width == 0 or config.height == 0 or
            @as(u64, config.width) * config.height > 4 * 1024 * 1024 or
            (config.fill_width and !horizontal) or (config.fill_height and horizontal))
            return error.LayerConfig;
        return config;
    }

    fn releaseFields(self: Layer, allocator: std.mem.Allocator, vm: *Lua) void {
        if (self.output) |name| allocator.free(name);
        if (self.monospace_font) |font| allocator.free(font);
        releaseCallback(vm, self.on_key);
        releaseCallback(vm, self.on_scroll);
        if (self.popup) |popup| popup.release(vm);
    }

    /// Release a factory result after all surfaces borrowing it have retired.
    pub fn release(self: Layer, allocator: std.mem.Allocator, vm: *Lua) void {
        self.releaseFields(allocator, vm);
        releaseCallback(vm, self.view);
    }
};

/// A normal compositor-managed window, without layer placement or a keyboard lease.
pub const Toplevel = struct {
    title: [:0]const u8,
    app_id: [:0]const u8,
    width: u32,
    height: u32,
    view: Lua.Callback,
    on_key: ?Lua.Callback,
    on_scroll: ?Lua.Callback,

    /// Decode one declaration without accepting layer-only fields.
    pub fn parse(allocator: std.mem.Allocator, vm: *Lua, value: Lua.Value) !Toplevel {
        var title: ?[:0]const u8 = null;
        var app_id: ?[:0]const u8 = null;
        var width: u32 = 640;
        var height: u32 = 480;
        var view: ?Lua.Callback = null;
        var on_key: ?Lua.Callback = null;
        var on_scroll: ?Lua.Callback = null;
        var fields = try value.table();
        defer fields.deinit();
        while (fields.next()) |entry| {
            const key = entry.key.string() orelse return error.ExpectedConfigKey;
            if (eq(key, "title") or eq(key, "app_id")) {
                const label = try checkedText(entry.value, 128);
                if (label.len == 0 or std.mem.indexOfScalar(u8, label, 0) != null) return error.WindowConfig;
                const text = try allocator.dupeSentinel(u8, label, 0);
                if (eq(key, "title")) title = text else app_id = text;
            } else if (eq(key, "width")) {
                width = try number(entry.value, 4096);
            } else if (eq(key, "height")) {
                height = try number(entry.value, 4096);
            } else if (eq(key, "view")) {
                view = try vm.retain(entry.value);
            } else if (eq(key, "on_key")) {
                on_key = try vm.retain(entry.value);
            } else if (eq(key, "on_scroll")) {
                on_scroll = try vm.retain(entry.value);
            } else return error.UnknownField;
        }
        if (width == 0 or height == 0 or @as(u64, width) * height > 4 * 1024 * 1024) return error.WindowConfig;
        return .{
            .title = title orelse return error.WindowConfig,
            .app_id = app_id orelse return error.WindowConfig,
            .width = width,
            .height = height,
            .view = view orelse return error.WindowConfig,
            .on_key = on_key,
            .on_scroll = on_scroll,
        };
    }
};

/// A shared typed resize direction, independent of transport input.
pub const Resize = enum { top, bottom, left, right, top_left, top_right, bottom_left, bottom_right };

/// A named surface and optional launcher placement relative to its bar.
pub const SurfaceAction = struct {
    name: SurfaceName,
    launcher_gap: ?u8 = null,
    launcher_align: enum { button, start, end } = .button,
};

/// An action from a built-in module, never a raw destination or method.
pub const Action = union(enum) {
    focus: Snowman.Target,
    tray_activate: u32,
    tray_menu: u32,
    tray_invoke: MenuTarget,
    tray_navigate: MenuNavigation,
    notification_dismiss: u64,
    recording: Recording.Intent,
    screencast_stop: u64,
    portal_approve: struct { ticket: Portal.Ticket, window: u64 },
    portal_screen: struct { ticket: Portal.Ticket, output: u64 },
    portal_region: struct { ticket: Portal.Ticket, output: u64 },
    portal_region_capture: Portal.Ticket,
    portal_cancel: Portal.Ticket,
    app_launch: AppId,
    keyboard_capture: Capture,
    popup_toggle,
    window_close,
    window_move,
    window_resize: Resize,
    surface_toggle: SurfaceAction,
    clipboard_restore: u64,
    clipboard_pin: u64,
    clipboard_unpin: u64,
    clipboard_remove: u64,
    clipboard_edit: u64,
    clipboard_save: u64,
    clipboard_cancel: u64,
    clipboard_caret: u64,
    search_caret,
};

/// The shell's two font roles. Renderers own their actual painter instances.
pub const Font = enum { ui, monospace };

/// Maximum UTF-8 bytes for one authored caption before presentation overflow.
pub const text_capacity = 128;

/// One copied rectangle with optional paint, text, and click action.
pub const Node = struct {
    x: u32 = 0,
    y: u32 = 0,
    width: u32 = 0,
    height: u32 = 0,
    /// Explicit logical top, right, bottom, left; null preserves legacy text inset.
    padding: ?[4]u32 = null,
    radius: u32 = 0,
    corner_style: Render.CornerStyle = .circular,
    fill: ?u32 = null,
    fill_opacity: u8 = 255,
    hover: ?u32 = null,
    expanded_fill: ?u32 = null,
    selection_fill: ?u32 = null,
    color: u32 = 0xffffff,
    text_align: enum { left, center, right } = .center,
    overflow: enum { clip, ellipsis } = .clip,
    font: Font = .ui,
    bytes: [text_capacity]u8 = undefined,
    len: usize = 0,
    action: ?Action = null,
    semantic: ?Semantics.Control = null,
    secondary_menu: ?u32 = null,
    image: ?union(enum) { tray: u32, app: u32, clipboard: u64, screenshot, control: Icons.Name } = null,
};

/// Bounded, validated geometry shared by painting and hit testing.
pub const Frame = struct {
    /// Capacity shared with the Lua frame compiler.
    pub const max_nodes = 64;
    nodes: [max_nodes]Node = undefined,
    count: usize = 0,
    snowman: bool = false,
    notifications: bool = false,
    active_notification: bool = false,
    notification_icon_requested: bool = false,
    apps: bool = false,
    apps_query: ?AppQuery = null,
    apps_offset: ?usize = null,
    icon_requests: [24]AppId = undefined,
    icon_count: usize = 0,
    tray: bool = false,
    clipboard: bool = false,
    clipboard_preview: ?u64 = null,
    clipboard_query: ?ClipboardList.Query = null,
    clipboard_offset: ?u32 = null,
    search_field: bool = false,

    fn read(value: Lua.Value, width: u32, height: u32) !Frame {
        var frame: Frame = .{};
        {
            var use = try value.field("snowman");
            defer use.deinit();
            frame.snowman = (use.value orelse return error.ExpectedBoolean).boolean() orelse return error.ExpectedBoolean;
        }
        {
            var use = try value.field("notifications");
            defer use.deinit();
            frame.notifications = (use.value orelse return error.ExpectedBoolean).boolean() orelse return error.ExpectedBoolean;
        }
        inline for (.{ "active_notification", "notification_icon_requested", "apps" }) |name| {
            var use = try value.field(name);
            defer use.deinit();
            @field(frame, name) = (use.value orelse return error.ExpectedBoolean).boolean() orelse return error.ExpectedBoolean;
        }
        {
            var use = try value.field("tray");
            defer use.deinit();
            frame.tray = (use.value orelse return error.ExpectedBoolean).boolean() orelse return error.ExpectedBoolean;
        }
        {
            var use = try value.field("clipboard");
            defer use.deinit();
            if (use.value) |field| frame.clipboard = field.boolean() orelse return error.ExpectedBoolean;
        }
        {
            var field = try value.field("clipboard_query");
            defer field.deinit();
            if (field.value) |raw| frame.clipboard_query = try ClipboardList.Query.parse(raw.string() orelse return error.ExpectedString);
        }
        {
            var field = try value.field("clipboard_offset");
            defer field.deinit();
            if (field.value) |raw| frame.clipboard_offset = try number(raw, std.math.maxInt(u32));
        }
        {
            var field = try value.field("clipboard_preview");
            defer field.deinit();
            if (field.value) |n| frame.clipboard_preview = std.math.cast(u64, n.integer() orelse return error.ExpectedInteger) orelse return error.ViewValueBounds;
        }
        {
            var field = try value.field("apps_query");
            defer field.deinit();
            if (field.value) |raw| {
                var query: AppQuery = .{};
                const bytes = raw.string() orelse return error.ExpectedString;
                if (bytes.len > query.bytes.len or !std.unicode.utf8ValidateSlice(bytes)) return error.ViewTextBounds;
                @memcpy(query.bytes[0..bytes.len], bytes);
                query.len = @intCast(bytes.len);
                frame.apps_query = query;
            }
        }
        {
            var field = try value.field("apps_offset");
            defer field.deinit();
            if (field.value) |raw| frame.apps_offset = try number(raw, @import("../apps/catalog.zig").app_capacity);
        }
        {
            var field = try value.field("icon_requests");
            defer field.deinit();
            var requests = try (field.value orelse return error.ExpectedTable).array(frame.icon_requests.len);
            defer requests.deinit();
            while (requests.next()) |id| {
                frame.icon_requests[frame.icon_count] = try appId(id);
                frame.icon_count += 1;
            }
        }
        var nodes = try value.field("nodes");
        defer nodes.deinit();
        var items = try (nodes.value orelse return error.ExpectedTable).array(frame.nodes.len);
        defer items.deinit();
        while (items.next()) |value_node| {
            var node: Node = .{};
            var search_field = false;
            var fields = try value_node.table();
            defer fields.deinit();
            while (fields.next()) |entry| {
                const key = entry.key.string() orelse return error.ExpectedConfigKey;
                if (eq(key, "text")) {
                    const label = try checkedText(entry.value, node.bytes.len);
                    @memcpy(node.bytes[0..label.len], label);
                    node.len = label.len;
                } else if (eq(key, "semantic_name")) {
                    const name = try Semantics.Name.init(entry.value.string() orelse return error.ExpectedString);
                    node.semantic = .{ .name = name, .role = .button };
                } else if (eq(key, "search_field")) {
                    search_field = entry.value.boolean() orelse return error.ExpectedBoolean;
                } else if (eq(key, "padding")) {
                    var sides = try entry.value.array(4);
                    defer sides.deinit();
                    var inset: [4]u32 = undefined;
                    for (&inset) |*side| side.* = try number(sides.next() orelse return error.ViewPadding, 8192);
                    node.padding = inset;
                } else if (eq(key, "font")) {
                    node.font = std.meta.stringToEnum(Font, entry.value.string() orelse return error.ExpectedString) orelse return error.ViewFont;
                } else if (eq(key, "overflow")) {
                    node.overflow = std.meta.stringToEnum(@FieldType(Node, "overflow"), entry.value.string() orelse return error.ExpectedString) orelse return error.TextOverflow;
                } else if (eq(key, "text_align")) {
                    const alignment = entry.value.string() orelse return error.ExpectedString;
                    node.text_align = std.meta.stringToEnum(@FieldType(Node, "text_align"), alignment) orelse return error.TextAlignment;
                } else if (eq(key, "action")) {
                    node.action = try action(entry.value);
                } else if (eq(key, "secondary")) {
                    const secondary = try action(entry.value);
                    if (secondary != .tray_menu) return error.ViewAction;
                    node.secondary_menu = secondary.tray_menu;
                } else if (eq(key, "image")) {
                    if (node.image != null) return error.MultipleImageSources;
                    node.image = .{ .tray = try number(entry.value, std.math.maxInt(u32)) };
                } else if (eq(key, "clipboard_image")) {
                    if (node.image != null) return error.MultipleImageSources;
                    node.image = .{ .clipboard = std.math.cast(u64, entry.value.integer() orelse return error.ExpectedInteger) orelse return error.ViewValueBounds };
                } else if (eq(key, "screenshot_image")) {
                    if (node.image != null) return error.MultipleImageSources;
                    if (!(entry.value.boolean() orelse return error.ExpectedBoolean)) return error.ViewValueBounds;
                    node.image = .screenshot;
                } else if (eq(key, "app_image")) {
                    if (node.image != null) return error.MultipleImageSources;
                    node.image = .{ .app = try number(entry.value, std.math.maxInt(u32)) };
                } else if (eq(key, "control_icon")) {
                    if (node.image != null) return error.MultipleImageSources;
                    node.image = .{ .control = try ControlIcons.lookup(entry.value.string() orelse return error.ExpectedString) };
                } else if (eq(key, "fill_opacity")) {
                    node.fill_opacity = @intCast(try number(entry.value, 255));
                } else if (eq(key, "corner_style")) {
                    const style = entry.value.string() orelse return error.ExpectedString;
                    node.corner_style = std.meta.stringToEnum(Render.CornerStyle, style) orelse return error.CornerStyle;
                } else {
                    matched: {
                        inline for (.{ "x", "y", "width", "height", "radius", "fill", "hover", "expanded_fill", "color", "selection_fill" }) |field| {
                            if (eq(key, field)) {
                                const color_field = eq(field, "fill") or eq(field, "hover") or eq(field, "expanded_fill") or eq(field, "color") or eq(field, "selection_fill");
                                @field(node, field) = try number(entry.value, if (color_field) 0xffffff else 8192);
                                break :matched;
                            }
                        }
                        return error.UnknownField;
                    }
                }
            }
            if (node.width == 0 or node.height == 0 or node.x + node.width > width or node.y + node.height > height)
                return error.NodeOutOfBounds;
            if (node.padding) |pad| {
                if (pad[1] + pad[3] >= node.width or pad[0] + pad[2] >= node.height) return error.ViewPadding;
            }
            if (node.secondary_menu) |item| {
                const primary = node.action orelse return error.ViewAction;
                const same_item = switch (primary) {
                    .tray_activate => |id| id == item,
                    .tray_menu => |id| id == item,
                    else => false,
                };
                if (!same_item) return error.ViewAction;
            }
            if (search_field) {
                if (frame.search_field or node.action != null or node.image != null) return error.ViewAction;
                frame.search_field = true;
                node.action = .search_caret;
            }
            if (node.semantic != null and (node.action == null or search_field)) return error.ViewAction;
            frame.nodes[frame.count] = node;
            frame.count += 1;
        }
        return frame;
    }
};

// No trailing gap is required after the last painted row. Wattle supplies
// the same slot capacity and paint rectangle, whether or not the list fills it.
fn rowGeometry(args: [4]i64) ?[3]i64 {
    const height = std.math.cast(u16, args[0]) orelse return null;
    const row_height = std.math.cast(u16, args[1]) orelse return null;
    const gap = std.math.cast(u16, args[2]) orelse return null;
    if (height > 8192 or row_height == 0 or row_height > 8192 or gap > 8192) return null;
    const pitch = row_height + gap;
    const complete = (@as(u32, height) + gap) / pitch * pitch;
    const rows = RowLayout.init(.{ .x = 0, .y = 0, .width = 1, .height = complete }, pitch, gap) catch return null;
    const index = std.math.cast(usize, args[3]) orelse return null;
    if (index == 0) return .{ @intCast(rows.count()), 0, 0 };
    const row = rows.row(index - 1) orelse return null;
    return .{ @intCast(rows.count()), row.y, row.height };
}

// The private VM adapter uses Lua's one-based rows. State and policy remain authored.
fn layoutGeometry(args: [5]i64) ?[3]i64 {
    switch (args[0]) {
        0 => return rowGeometry(args[1..5].*),
        1 => {
            const total = std.math.cast(usize, args[1]) orelse return null;
            const slots = std.math.cast(usize, args[2]) orelse return null;
            const first = std.math.cast(usize, @max(args[3], 1) - 1) orelse return null;
            const range = RowRange.fit(total, slots, first);
            return .{ @intCast(range.first + 1), @intCast(range.len), @intCast(range.last_start + 1) };
        },
        else => return null,
    }
}

/// Private interpreter and bootstrap, owned by one resident.
pub const Runtime = struct {
    vm: Lua,
    bootstrap: Lua.Callback,
    install_imports: Lua.Callback,
    modules: @import("../config_file.zig").Modules = .{},

    /// Keep the runtime at a stable address for its VM and callback lifetime.
    pub fn init(self: *Runtime) !void {
        // A topology turn can own old and candidate layer declarations together.
        // One open popup may also borrow its parent's previous declaration.
        const callback_limit = (2 * max_layers + 1) * 7 + max_surfaces * 3 + 3;
        try self.vm.initWithLibraries(.{ .source_bytes = snapshot_bytes, .callbacks = callback_limit }, .{
            .base = true,
            .string = true,
            .table = true,
            .math = true,
        });
        errdefer self.vm.deinit();
        self.modules = .{};
        self.bootstrap = try self.vm.retain(try self.vm.run(@embedFile("shell.lua")));
        self.install_imports = try self.vm.retain(try self.vm.call(self.bootstrap, 1, 100_000));
        // zig-audit: acknowledge discard
        // reason: The trusted bootstrap only retains the private geometry function.
        _ = try self.vm.callWithIntegerFunction(self.bootstrap, 5, 3, layoutGeometry);
        self.vm.discardResult();
    }

    /// Retire all borrowed values and private callbacks with the interpreter.
    pub fn deinit(self: *Runtime) void {
        self.vm.deinit();
    }

    /// Load the user's text as its own chunk, not as text in the trusted bootstrap.
    pub fn configure(self: *Runtime, source: []const u8) !Lua.Value {
        if (self.modules.root != null) {
            // zig-audit: acknowledge discard
            // reason: A private bootstrap installs the compiler adapter without returning a value.
            _ = try self.vm.callWithSourceProvider(self.install_imports, &self.modules.provider);
        }
        // zig-audit: acknowledge discard
        // reason: runWithEnvironment consumes the retained factory's result slot.
        _ = try self.vm.call(self.bootstrap, 0, 100_000);
        const config = try self.vm.runWithEnvironment(source);
        var fields = try config.table();
        fields.deinit();
        return self.vm.callWithResult(self.bootstrap, 100_000);
    }
};

/// Bounded number of simultaneously mounted Lua layers.
pub const max_layers = 8;

fn releaseCallback(vm: *Lua, callback: ?Lua.Callback) void {
    if (callback) |owned| vm.release(owned) catch |err| std.log.warn("Lua callback retirement: {t}", .{err});
}

/// Startup surface declaration, either one layer or a Lua output factory.
pub const Plan = union(enum) {
    one: Layer,
    outputs: Lua.Callback,
};

/// Output metadata offered by Wattle discovery. Logical geometry is absent
/// when the compositor does not advertise it, never inferred from mode pixels.
pub const Output = struct {
    name: []const u8,
    logical: ?struct { x: i32, y: i32, width: u32, height: u32 } = null,
    pixels: ?struct { width: u32, height: u32 } = null,
};

/// Owned layer declarations for one startup topology.
pub const Layers = struct {
    items: [max_layers]Layer = undefined,
    count: usize = 0,
};

/// Evaluate the output factory and retain one private view per returned layer.
pub fn plan(runtime: *Runtime, allocator: std.mem.Allocator, factory: Lua.Callback, outputs: []const Output) !Layers {
    var storage: [20 * 1024]u8 = undefined;
    var out: std.Io.Writer = .fixed(&storage);
    try out.writeAll("return {");
    for (outputs) |output| {
        try out.writeAll("{name=");
        try literal(&out, output.name);
        if (output.logical) |logical| try out.print(",logical={{x={d},y={d},width={d},height={d}}}", .{
            logical.x, logical.y, logical.width, logical.height,
        });
        if (output.pixels) |pixels| try out.print(",pixels={{width={d},height={d}}}", .{ pixels.width, pixels.height });
        try out.writeAll("},");
    }
    try out.writeAll("}");
    const vm = &runtime.vm;
    // zig-audit: acknowledge discard
    // reason: The output factory consumes this protected argument result.
    _ = try vm.run(out.buffered());
    defer vm.discardResult();
    const value = try vm.callWithResult(factory, 100_000);
    var layers: Layers = .{};
    errdefer for (layers.items[0..layers.count]) |spec| spec.release(allocator, vm);
    var entries = try value.array(max_layers);
    defer entries.deinit();
    while (entries.next()) |entry| {
        const spec = try Layer.parse(allocator, vm, entry);
        errdefer spec.release(allocator, vm);
        const name = spec.output orelse return error.LayerOutputRequired;
        for (layers.items[0..layers.count]) |earlier| {
            if (eq(name, earlier.output.?)) return error.DuplicateLayerOutput;
        }
        layers.items[layers.count] = spec;
        layers.count += 1;
    }
    return layers;
}

// This is a display projection, never a launcher name or a wire identity.
fn displayLabel(storage: []u8, source: []const u8) []const u8 {
    const prefix = utf8Prefix(source, storage.len);
    for (prefix, 0..) |byte, i| storage[i] = if (byte < 32 or byte == 127) ' ' else byte;
    return storage[0..prefix.len];
}

fn trimmedLabel(storage: []u8, source: []const u8) []const u8 {
    return std.mem.trim(u8, displayLabel(storage, source), " ");
}

fn utf8Prefix(bytes: []const u8, cap: usize) []const u8 {
    var end = @min(bytes.len, cap);
    if (end < bytes.len) while (end > 0 and bytes[end] & 0xc0 == 0x80) {
        end -= 1;
    };
    return bytes[0..end];
}

/// Captions are always quoted data. Escape every byte, not just quotes, so
/// compositor-provided text cannot contribute syntax to the bootstrap call.
fn literal(out: *std.Io.Writer, bytes: []const u8) !void {
    try out.writeByte('"');
    for (bytes) |byte| try out.print("\\{d:0>3}", .{byte});
    try out.writeByte('"');
}

/// Rebuild the view from the latest desktop state, not from a paint callback.
pub fn renderFrame(runtime: *Runtime, layer: Layer, snapshot: ?*const Snowman.Snapshot) !Frame {
    return renderSized(runtime, layer, layer.width, layer.height, snapshot);
}

/// Pass the actual logical dimensions from Wattle's layer configure.
pub fn renderSized(runtime: *Runtime, layer: Layer, width: u32, height: u32, snapshot: ?*const Snowman.Snapshot) !Frame {
    return render(runtime, layer, .{ .width = width, .height = height, .desktop = snapshot });
}

/// Host inputs for one render. Lua reads capabilities through their imports.
pub const ViewState = struct {
    width: u32,
    height: u32,
    desktop: ?*const Snowman.Snapshot = null,
    keyboard_focused: bool = false,
    keyboard_mode: ?[]const u8 = null,
    popup_visible: bool = false,
    active_surface: ?SurfaceName = null,
    visible_windows: []const SurfaceName = &.{},
    screenshot_size: ?Render.Extent = null,
    transient: bool = false,
    notification_count: ?u8 = null,
    recording: ?Recording.View = null,
    screencast: ?u64 = null,
    portal_request: ?*const Portal.View = null,
    portal_screens: []const Snowman.CaptureScreens.Entry = &.{},
    portal_region: ?*const Region.Drag = null,
    active_notification: ?*const Notice = null,
    notification_icon: ?u32 = null,
    tray: ?*const Tray.Snapshot = null,
    tray_feed: ?*const TrayFeed = null,
    apps: ?[]const App = null,
    field_text: []const u8 = "",
    apps_query: []const u8 = "",
    apps_matches: []const App = &.{},
    apps_window: ?Applications.SearchResults = null,
    catalogue: ?*const Applications.Discovery = null,
    app_icons: ?*const AppIcons = null,
    clipboard: ?ClipboardView = null,
};

/// Borrow clipboard rows and at most one selected multiline preview for this view.
pub const ClipboardView = struct {
    /// Presentation state of the one live watcher request.
    pub const Status = enum {
        loading,
        ready,
        restoring,
        refused,
        unavailable,
        updating,
        edit_refused,
        draft_loading,
        draft_ready,
        draft_saving,
        draft_unconfirmed,
        draft_unavailable,
        draft_saved,
        draft_unchanged,
    };
    /// A recoverable draft refusal, independent of the stored text.
    pub const DraftNotice = enum { limit, empty, full, changed, refused };
    status: Status,
    base: u64,
    time_seconds: i64,
    entries: []const ClipboardList.Entry,
    preferred: usize = 0,
    session: u64 = 0,
    first: u32 = 0,
    total: ?u32 = null,
    reset_selection: bool = false,
    listed_offset: u32 = 0,
    listed_query: []const u8 = "",
    preview: ?*const Preview.Result = null,
    preview_image: ?@import("wattle_render").Extent = null,
    draft: ?*const ClipboardEditor.View = null,
    draft_notice: ?DraftNotice = null,
};

/// Render from the current Wayland and resident-owned facts.
pub fn render(runtime: *Runtime, layer: Layer, state: ViewState) !Frame {
    return renderView(runtime, layer.view, state);
}

/// Compose the same view tree for a layer, popup, or normal window.
pub fn renderView(runtime: *Runtime, view: Lua.Callback, state: ViewState) !Frame {
    const vm = &runtime.vm;
    var storage: [snapshot_bytes]u8 = undefined;
    var out: std.Io.Writer = .fixed(&storage);
    try out.print("return {{width={d},height={d},keyboard_focused={},popup_visible={},transient={},node_limit={d}", .{ state.width, state.height, state.keyboard_focused, state.popup_visible, state.transient, Frame.max_nodes });
    try out.writeAll(",field_text=");
    try literal(&out, state.field_text);
    if (state.active_surface) |*name| {
        try out.writeAll(",active_surface=");
        try literal(&out, name.slice());
    }
    if (state.visible_windows.len != 0) {
        try out.writeAll(",visible_windows={");
        for (state.visible_windows) |*name| {
            try out.writeByte('[');
            try literal(&out, name.slice());
            try out.writeAll("]=true,");
        }
        try out.writeByte('}');
    }
    if (state.screenshot_size) |size| try out.print(",screenshot_size={{width={d},height={d}}}", .{ size.width, size.height });
    if (state.keyboard_mode) |mode| {
        try out.writeAll(",keyboard_mode=");
        try literal(&out, mode);
    }
    if (state.screencast) |ticket| try out.print(",screencast={d}", .{ticket});
    if (state.recording) |recording| try out.print(",recording={{phase='{t}',generation={d},seconds={d}}}", .{ recording.phase, recording.generation, recording.seconds });
    if (state.portal_region) |drag| {
        if (drag.box()) |box| try out.print(",portal_region={{x={d},y={d},width={d},height={d},ready={}}}", .{
            box.x, box.y, box.width, box.height, drag.crop() != null,
        });
    }
    if (state.portal_request) |request| {
        try out.print(",portal_request={{ticket={d},target='{t}',phase='{t}',purpose='{t}',area_enabled={},app_id=", .{ request.ticket, request.target, request.phase, request.purpose, request.area_enabled });
        try literal(&out, request.appId());
        var app_label: [80]u8 = undefined;
        try out.writeAll(",app_label=");
        try literal(&out, trimmedLabel(&app_label, request.appId()));
        try out.writeByte('}');
        try out.writeAll(",portal_screens={");
        for (state.portal_screens) |*screen| {
            try out.print("{{id={d},name=", .{screen.id});
            try literal(&out, screen.name());
            try out.writeAll("},");
        }
        try out.writeByte('}');
    }
    if (state.notification_count) |count| try out.print(",notification_count={d}", .{count});
    if (state.active_notification) |notice| {
        try out.print(",active_notification={{generation={d},received_at={d},summary=", .{ notice.generation, notice.received_at });
        try literal(&out, utf8Prefix(notice.summary, 512));
        try out.writeAll(",body=");
        try literal(&out, utf8Prefix(notice.body, 1024));
        var label: [text_capacity]u8 = undefined;
        try out.writeAll(",label=");
        try literal(&out, trimmedLabel(&label, notice.summary));
        try out.writeAll(",app=");
        try literal(&out, trimmedLabel(label[0..80], notice.app_name));
        if (state.notification_icon) |id| try out.print(",icon={d}", .{id});
        try out.writeAll(",body_label=");
        try literal(&out, trimmedLabel(&label, notice.body));
        try out.writeByte('}');
    }
    if (state.clipboard) |clip| {
        try out.writeAll(",clipboard_listed_query=");
        try literal(&out, clip.listed_query);
        try out.print(",clipboard_status='{s}',clipboard_preferred={d},clipboard_entries={{", .{ @tagName(clip.status), clip.preferred + 1 });
        for (clip.entries, 0..) |*entry, index| {
            try out.print(
                "{{handle={d},age={d},bytes={d},image={},pinned={},editable={},excerpt=",
                .{ clip.base + index, @max(0, clip.time_seconds -| entry.created), entry.bytes, entry.image, entry.key.pinned, !entry.image and entry.bytes <= ClipboardDraft.capacity },
            );
            try literal(&out, entry.excerpt());
            try out.writeAll("},");
        }
        try out.writeByte('}');
        try out.print(",clipboard_first={d},clipboard_total={d},clipboard_session={d},clipboard_page={d}" ++
            ",clipboard_reset={},clipboard_listed_offset={d}", .{
            @as(u64, clip.first) + 1, clip.total orelse @as(u32, @intCast(clip.entries.len)),
            clip.session,             clip.base,
            clip.reset_selection,     clip.listed_offset,
        });
        if (clip.draft_notice) |notice| try out.print(",clipboard_draft_notice='{s}'", .{@tagName(notice)});
        if (clip.draft) |draft| {
            try out.print(",clipboard_draft={{empty={},lines={{", .{draft.empty});
            for (draft.lines[0..draft.len]) |*row| {
                try out.print("{{number={d},active={},text=", .{ row.number, row.active });
                try literal(&out, row.slice());
                try out.writeAll("},");
            }
            try out.writeAll("}}");
        }
        if (clip.preview) |preview| {
            try out.print(",clipboard_preview_handle={d}", .{preview.handle});
            if (clip.preview_image) |size| try out.print(",clipboard_preview_image={{clipboard={d},width={d},height={d}}}", .{ preview.handle, size.width, size.height });
            if (preview.text) |*text| {
                try out.print(",clipboard_preview_truncated={},clipboard_preview_text=", .{text.truncated});
                try literal(&out, text.slice());
                try out.writeAll(",clipboard_preview_lines={");
                var lines = std.mem.splitScalar(u8, text.slice(), '\n');
                var label: [text_capacity]u8 = undefined;
                while (lines.next()) |line| {
                    try out.writeAll("{text=");
                    try literal(&out, try Preview.displayLine(line, &label));
                    if (line.len > label.len) try out.writeAll(",shortened=true");
                    try out.writeAll("},");
                }
                try out.writeByte('}');
            }
        }
    }
    if (state.apps) |apps| {
        try out.writeAll(",apps_query=");
        try literal(&out, state.apps_query);
        try out.writeAll(",apps=");
        try writeApps(&out, apps, state.app_icons);
        if (state.apps_window) |page| {
            try out.print(",apps_first={d},apps_total={d},apps_matches=", .{ page.offset + 1, page.total });
            try writeApps(&out, page.slice(), state.app_icons);
        } else {
            try out.print(",apps_first=1,apps_total={d}", .{if (state.catalogue) |owner| owner.list.count else apps.len});
            if (state.apps_query.len != 0) {
                try out.writeAll(",apps_matches=");
                try writeApps(&out, state.apps_matches, state.app_icons);
            }
        }
    }
    if (state.tray) |data| {
        var label: [text_capacity]u8 = undefined;
        try out.writeAll(",tray_items={");
        for (data.entries[0..data.count]) |*entry| {
            try out.print("{{id={d},can_activate={},can_menu={},title=", .{ entry.id, entry.canActivate(), entry.menuPath().len != 0 });
            try literal(&out, trimmedLabel(&label, entry.titleText()));
            if (entry.pixels != null) try out.print(",icon={d}", .{entry.id});
            try out.writeAll("},");
        }
        try out.writeByte('}');
    }
    if (state.tray_feed) |feed| if (feed.menu()) |menu| {
        try out.print(",tray_menu={{item={d},generation={d},parent={d},depth={d},title=", .{ menu.item_id, menu.generation, menu.layout.parent, menu.depth });
        var label: [text_capacity]u8 = undefined;
        try literal(&out, if (feed.snapshot.find(menu.item_id)) |entry| trimmedLabel(&label, entry.titleText()) else "");
        try out.writeAll(",rows={");
        for (menu.layout.rows[0..menu.layout.count]) |*row| {
            try out.print("{{id={d},enabled={},separator={},submenu={},label=", .{ row.id, row.enabled, row.separator, row.submenu });
            try literal(&out, displayLabel(&label, row.text()));
            if (row.checked) |checked| try out.print(",checked={}", .{checked});
            try out.writeAll("},");
        }
        try out.writeAll("}}");
    };
    if (state.desktop) |data| {
        try out.writeAll(",desktop={ workspaces = {");
        for (data.workspaces[0..data.workspace_count]) |workspace| {
            try out.print("{{id={d},active={},occupied={},window_count={d}", .{
                workspace.id, workspace.id == data.workspace, workspace.occupied, workspace.window_count,
            });
            if (workspace.plan) |preview| {
                try out.print(",plan={{width={d},height={d},retained={},tiles={{", .{ preview.width, preview.height, preview.retained });
                for (preview.tiles[0..workspace.window_count]) |rect| try out.print(
                    "{{x={d},y={d},width={d},height={d}}},",
                    .{ rect.x, rect.y, rect.width, rect.height },
                );
                try out.writeAll("}}");
            }
            try out.writeAll("},");
        }
        try out.writeAll("}, windows = {");
        var label: [text_capacity]u8 = undefined;
        for (data.windows[0..data.window_count]) |window| {
            try out.print("{{id={d},active={},title=", .{ window.id, window.id == data.focused });
            try literal(&out, displayLabel(&label, window.text()));
            if (state.catalogue) |catalogue| if (catalogue.windowApp(window.appId())) |app| {
                try out.writeAll(",desktop_id=");
                try literal(&out, app.id);
                try writeAppIcon(&out, app.icon, state.app_icons);
            };
            try out.writeAll("},");
        }
        try out.writeAll("} }");
    }
    try out.writeByte('}');
    // zig-audit: acknowledge discard
    // reason: The retained callback consumes this protected chunk's result slot.
    _ = try vm.run(out.buffered());
    defer vm.discardResult();
    const value = try vm.callWithResult(view, 100_000);
    return Frame.read(value, state.width, state.height);
}

fn writeApps(out: *std.Io.Writer, apps: []const App, cache: ?*const AppIcons) !void {
    try out.writeByte('{');
    var label: [96]u8 = undefined;
    for (apps[0..@min(apps.len, Applications.SearchResults.capacity)]) |app| {
        if (app.id.len == 0 or app.id.len > Applications.id_capacity) continue;
        try out.writeAll("{id=");
        try literal(out, app.id);
        try out.writeAll(",name=");
        try literal(out, displayLabel(&label, app.name));
        try writeAppIcon(out, app.icon, cache);
        try out.writeAll("},");
    }
    try out.writeByte('}');
}

fn writeAppIcon(out: *std.Io.Writer, name: ?[]const u8, cache: ?*const AppIcons) !void {
    const icon_name = name orelse return;
    const icons = cache orelse return;
    const handle = icons.lookup(icon_name) orelse return;
    try out.print(",icon={d}", .{handle});
}

/// The authored key callback can redraw, leave, or return a normal focus action.
pub const KeyEffect = union(enum) { none, redraw, clear_field, leave, activate: Action };

/// Stable Lua key data for a physical transition or admitted repeat.
pub const Key = struct {
    name: []const u8,
    text: []const u8 = "",
    pressed: bool = false,
    repeated: bool = false,
    shift: bool = false,
    control: bool = false,
    alt: bool = false,
    logo: bool = false,
};

/// Dispatch a key to the private callback, without lending out host state.
pub fn onKey(runtime: *Runtime, callback: Lua.Callback, key: Key) !KeyEffect {
    const vm = &runtime.vm;
    var storage: [640]u8 = undefined;
    var out: std.Io.Writer = .fixed(&storage);
    try out.writeAll("return {name=");
    try literal(&out, key.name);
    if (key.text.len != 0) {
        try out.writeAll(",text=");
        try literal(&out, key.text);
    }
    try out.print(",pressed={},repeated={},shift={},control={},alt={},logo={}}}", .{ key.pressed, key.repeated, key.shift, key.control, key.alt, key.logo });
    // zig-audit: acknowledge discard
    // reason: The bounded callback consumes this protected chunk's result.
    _ = try vm.run(out.buffered());
    defer vm.discardResult();
    const value = try vm.callWithResult(callback, 100_000);
    var fields = try value.table();
    defer fields.deinit();
    var effect: KeyEffect = .none;
    while (fields.next()) |entry| {
        if (effect != .none) return error.InvalidKeyEffect;
        const name = entry.key.string() orelse return error.ExpectedConfigKey;
        if (eq(name, "action")) {
            effect = .{ .activate = try action(entry.value) };
        } else if (entry.value.boolean() == true) {
            effect = if (eq(name, "redraw")) .redraw else if (eq(name, "leave")) .leave else if (eq(name, "clear_field")) .clear_field else return error.UnknownField;
        } else return error.InvalidKeyEffect;
    }
    return if (key.repeated and effect != .redraw) .none else effect;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn number(value: Lua.Value, max: u32) !u32 {
    const n = value.integer() orelse return error.ExpectedInteger;
    if (n < 0 or n > max) return error.ViewValueBounds;
    return @intCast(n);
}

fn checkedText(value: Lua.Value, max: usize) ![]const u8 {
    const bytes = value.string() orelse return error.ExpectedString;
    if (bytes.len == 0 or bytes.len > max or !std.unicode.utf8ValidateSlice(bytes)) return error.ViewTextBounds;
    for (bytes) |b| if (b < 32 or b == 127) return error.ViewTextBounds;
    return bytes;
}

fn appId(value: Lua.Value) !AppId {
    var result: AppId = .{};
    const bytes = value.string() orelse return error.ExpectedString;
    if (bytes.len == 0 or bytes.len > result.bytes.len or std.mem.indexOfScalar(u8, bytes, 0) != null) return error.ViewAction;
    @memcpy(result.bytes[0..bytes.len], bytes);
    result.len = @intCast(bytes.len);
    return result;
}

fn menuRow(value: ?i32) !i32 {
    const row = value orelse return error.ViewAction;
    if (row <= 0) return error.ViewAction;
    return row;
}

fn action(value: Lua.Value) !Action {
    var fields = try value.table();
    defer fields.deinit();
    const Kind = enum { workspace, window, tray_activate, tray_menu, tray_invoke, tray_navigate, tray_back, notification_dismiss, recording_start, recording_cancel, recording_stop, screencast_stop, portal_approve, portal_screen, portal_region, portal_region_capture, portal_cancel, app_launch, keyboard_capture, popup_toggle, surface_toggle, window_close, window_move, window_resize, clipboard_restore, clipboard_pin, clipboard_unpin, clipboard_remove, clipboard_edit, clipboard_save, clipboard_cancel, clipboard_caret };
    var kind: ?Kind = null;
    var id: ?u64 = null;
    var generation: ?u64 = null;
    var row: ?i32 = null;
    var desktop_id: ?AppId = null;
    var mode: ?Capture = null;
    var surface_name: ?SurfaceName = null;
    var resize: ?Resize = null;
    var launcher_gap: ?u8 = null;
    var launcher_align: ?@FieldType(SurfaceAction, "launcher_align") = null;
    while (fields.next()) |entry| {
        const key = entry.key.string() orelse return error.ExpectedConfigKey;
        if (eq(key, "kind")) {
            kind = std.meta.stringToEnum(Kind, entry.value.string() orelse return error.ExpectedString);
        } else if (eq(key, "id")) {
            const n = entry.value.integer() orelse return error.ExpectedInteger;
            if (n < 0) return error.ViewAction;
            id = @intCast(n);
        } else if (eq(key, "generation")) {
            const n = entry.value.integer() orelse return error.ExpectedInteger;
            if (n <= 0) return error.ViewAction;
            generation = @intCast(n);
        } else if (eq(key, "row")) {
            row = std.math.cast(i32, entry.value.integer() orelse return error.ExpectedInteger) orelse return error.ViewAction;
        } else if (eq(key, "desktop_id")) {
            desktop_id = try appId(entry.value);
        } else if (eq(key, "surface_name")) {
            surface_name = try SurfaceName.parse(entry.value.string() orelse return error.ExpectedString);
        } else if (eq(key, "resize_edge")) {
            resize = std.meta.stringToEnum(Resize, entry.value.string() orelse return error.ExpectedString) orelse return error.ViewAction;
        } else if (eq(key, "launcher_gap")) {
            launcher_gap = @intCast(try number(entry.value, 64));
        } else if (eq(key, "launcher_align")) {
            launcher_align = std.meta.stringToEnum(@FieldType(SurfaceAction, "launcher_align"), entry.value.string() orelse return error.ExpectedString) orelse return error.ViewAction;
        } else if (eq(key, "mode")) {
            var capture: Capture = .{};
            const bytes = try checkedText(entry.value, capture.bytes.len);
            @memcpy(capture.bytes[0..bytes.len], bytes);
            capture.len = @intCast(bytes.len);
            mode = capture;
        } else return error.UnknownField;
    }
    const tag = kind orelse return error.ViewAction;
    if (tag != .app_launch and tag != .keyboard_capture and tag != .popup_toggle and tag != .surface_toggle and tag != .window_close and tag != .window_move and tag != .window_resize and id == null) return error.ViewAction;
    if (launcher_gap != null and tag != .surface_toggle or launcher_align != null and launcher_gap == null) return error.ViewAction;
    if ((resize != null) != (tag == .window_resize)) return error.ViewAction;
    const target = id orelse 0;
    return switch (tag) {
        .workspace => .{ .focus = .{ .kind = .workspace, .id = target } },
        .window => .{ .focus = .{ .kind = .window, .id = target } },
        .tray_activate => .{ .tray_activate = std.math.cast(u32, target) orelse return error.ViewAction },
        .tray_menu => .{ .tray_menu = std.math.cast(u32, target) orelse return error.ViewAction },
        .tray_invoke => .{ .tray_invoke = .{
            .item = std.math.cast(u32, target) orelse return error.ViewAction,
            .generation = generation orelse return error.ViewAction,
            .row = try menuRow(row),
        } },
        .tray_navigate, .tray_back => .{ .tray_navigate = .{
            .item = std.math.cast(u32, target) orelse return error.ViewAction,
            .generation = generation orelse return error.ViewAction,
            .direction = if (tag == .tray_navigate) .{ .child = try menuRow(row) } else .back,
        } },
        .notification_dismiss => .{ .notification_dismiss = target },
        .recording_start => .{ .recording = .{ .start = std.math.cast(u32, target) orelse return error.ViewAction } },
        .recording_cancel => .{ .recording = .{ .cancel = std.math.cast(u32, target) orelse return error.ViewAction } },
        .screencast_stop => .{ .screencast_stop = target },
        .recording_stop => .{ .recording = .{ .stop = std.math.cast(u32, target) orelse return error.ViewAction } },
        .portal_approve => .{ .portal_approve = .{ .ticket = generation orelse return error.ViewAction, .window = target } },
        .portal_screen => .{ .portal_screen = .{ .ticket = generation orelse return error.ViewAction, .output = target } },
        .portal_region => .{ .portal_region = .{ .ticket = generation orelse return error.ViewAction, .output = target } },
        .portal_region_capture => .{ .portal_region_capture = generation orelse return error.ViewAction },
        .portal_cancel => .{ .portal_cancel = generation orelse return error.ViewAction },
        .app_launch => .{ .app_launch = desktop_id orelse return error.ViewAction },
        .keyboard_capture => .{ .keyboard_capture = mode orelse return error.ViewAction },
        .popup_toggle => .popup_toggle,
        .window_close => .window_close,
        .window_move => .window_move,
        .window_resize => .{ .window_resize = resize orelse return error.ViewAction },
        .surface_toggle => .{ .surface_toggle = .{ .name = surface_name orelse return error.ViewAction, .launcher_gap = launcher_gap, .launcher_align = launcher_align orelse .button } },
        .clipboard_restore => .{ .clipboard_restore = target },
        .clipboard_pin => .{ .clipboard_pin = target },
        .clipboard_unpin => .{ .clipboard_unpin = target },
        .clipboard_remove => .{ .clipboard_remove = target },
        .clipboard_edit => .{ .clipboard_edit = target },
        .clipboard_save => .{ .clipboard_save = target },
        .clipboard_cancel => .{ .clipboard_cancel = target },
        .clipboard_caret => .{ .clipboard_caret = target },
    };
}

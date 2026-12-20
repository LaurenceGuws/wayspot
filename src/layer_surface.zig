//! Presents authored layers over one display and dispatches actions from painted hit targets. The display owns buffers and input; Snowman owns focus.
const std = @import("std");
const wattle = @import("wattle_panel_window");
const Window = wattle.Window;
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const visual = @import("wattle_text_visual");
const grapheme = @import("wattle_unicode");
const mono_font = @embedFile("JetBrainsMonoNL-Regular.ttf");
const Control = @import("control.zig");
const Draft = @import("clipboard/draft.zig");
const ClipboardEditor = @import("clipboard/editor.zig");
const Edit = @import("clipboard/edit.zig");
const History = @import("clipboard/history.zig");
const ClipboardList = @import("clipboard/list.zig");
const Preview = @import("clipboard/preview.zig");
const ImagePreview = @import("clipboard/image_preview.zig");
const Restore = @import("clipboard/restore.zig");
const Snowman = @import("snowman.zig");
const Tray = @import("tray/host.zig");
const Applications = @import("apps/desktop_files.zig");
const AppIcons = @import("apps/icons.zig").Cache;
const Notification = @import("notifications/root.zig").Service;
const TrayFeedModule = @import("tray/feed.zig");
const TrayFeed = TrayFeedModule.Feed;
const TrayWatcher = @import("tray/watcher.zig").Watcher;
const posix = std.posix;
const Self = @This();

const Shell = @import("shell.zig");
const Portal = @import("portal/request.zig");
const PortalCapture = @import("portal/capture.zig");
const SearchField = @import("search_field.zig");
const SearchPaste = @import("search_paste.zig");
const SurfaceName = @import("surface_name.zig");

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const EditableLineCache = ui.field_line.Cache(Shell.text_capacity);
const FieldHit = struct { revision: u64, origin: f32, font: Shell.Font, scale: u32 };
const Hit = struct {
    bounds: render.Rect,
    target: Shell.Action,
    field: ?FieldHit = null,
    secondary_menu: ?u32 = null,

    fn trayMenu(hit: Hit) ?u32 {
        return hit.secondary_menu orelse if (hit.target == .tray_menu) hit.target.tray_menu else null;
    }
};
fn hitContains(b: render.Rect, x: f64, y: f64) bool {
    return x >= @as(f64, @floatFromInt(b.x)) and x < @as(f64, @floatFromInt(@as(i64, b.x) + b.width)) and
        y >= @as(f64, @floatFromInt(b.y)) and y < @as(f64, @floatFromInt(@as(i64, b.y) + b.height));
}

const Hits = struct {
    items: [64]Hit = undefined,
    count: usize = 0,

    fn hitAt(self: *const Hits, x: f64, y: f64) ?Hit {
        for (self.items[0..self.count]) |hit| {
            if (hitContains(hit.bounds, x, y)) return hit;
        }
        return null;
    }

    fn at(self: *const Hits, x: f64, y: f64) ?Shell.Action {
        return if (self.hitAt(x, y)) |hit| hit.target else null;
    }

    fn contains(self: *const Hits, target: Shell.Action) bool {
        for (self.items[0..self.count]) |hit| if (std.meta.eql(target, hit.target)) return true;
        return false;
    }

    fn add(self: *Hits, bounds: render.Rect, target: ?Shell.Action) void {
        const id = target orelse return;
        self.append(.{ .bounds = bounds, .target = id });
    }

    fn append(self: *Hits, hit: Hit) void {
        if (self.count == self.items.len) return;
        self.items[self.count] = hit;
        self.count += 1;
    }
};

const PaintedAction = struct { action: Shell.Action, at: u64 };
const PreviewImage = struct { handle: u64, raster: ImagePreview.Raster };

// XDG popups must touch their parent. Keep that relation on the
// surface and exclude the transparent visual gutter from the input region.
const PopupGutter = struct {
    edge: @FieldType(Shell.Layer, "edge"),
    size: u8,

    fn surface(self: PopupGutter, width: u32, height: u32) Window.Extent {
        return switch (self.edge) {
            .top, .bottom => .{ .width = width, .height = height + self.size },
            .left, .right => .{ .width = width + self.size, .height = height },
        };
    }

    fn content(self: PopupGutter, extent: Window.Extent) render.Rect {
        return switch (self.edge) {
            .top => .{ .x = 0, .y = self.size, .width = extent.width, .height = extent.height -| self.size },
            .bottom => .{ .x = 0, .y = 0, .width = extent.width, .height = extent.height -| self.size },
            .left => .{ .x = self.size, .y = 0, .width = extent.width -| self.size, .height = extent.height },
            .right => .{ .x = 0, .y = 0, .width = extent.width -| self.size, .height = extent.height },
        };
    }

    fn finish(frame: Window.Frame, body: render.Rect, mark_opaque: bool) void {
        const width = frame.layout.extent.width;
        const height = frame.layout.extent.height;
        const left: usize = @intCast(body.x);
        const top: usize = @intCast(body.y);
        const right = left + body.width;
        const bottom = top + body.height;
        const stride = frame.layout.stride / @sizeOf(u32);
        for (0..height) |row| {
            const pixels = frame.pixels[row * stride ..][0..width];
            if (row < top or row >= bottom) {
                @memset(pixels, 0);
            } else {
                @memset(pixels[0..left], 0);
                if (mark_opaque) for (pixels[left..right]) |*pixel| {
                    pixel.* |= 0xff000000;
                };
                @memset(pixels[right..], 0);
            }
        }
    }
};

const Panel = struct {
    allocator: std.mem.Allocator,
    config: Shell.Layer,
    output: [96]u8 = undefined,
    output_len: usize,
    surface: *Window.Surface,
    renderer: *render.Renderer,
    painters: [@typeInfo(Shell.Font).@"enum".field_names.len]?*ui.Painter = @splat(null),
    scale: u32 = 0,
    field_cache: ?*EditableLineCache = null,
    field_scroll: f32 = 0,
    field_start: ?usize = null,
    search: SearchField = .{},
    search_frame: SearchField = .{},
    search_active: bool = false,
    search_focused: bool = false,
    search_scroll: f32 = 0,
    extent: ?Window.Extent = null,
    view: Shell.Frame = .{},
    snapshot: ?Snowman.Snapshot = null,
    notifications: ?*const Notification = null,
    notification_icon: ?u32 = null,
    apps: ?[]const Shell.App = null,
    catalogue: ?*const Applications.Discovery = null,
    app_icons: ?*AppIcons = null,
    apps_query: Shell.AppQuery = .{},
    apps_ranking: ?@import("apps/catalog.zig").Matches = null,
    apps_window: ?Applications.SearchResults = null,
    apps_requested_offset: usize = 0,
    tray_feed: ?*const TrayFeed = null,
    tray_level: i32 = 0,
    open_submenu: ?i32 = null,
    tray_placement: ?Window.PopupPlacement = null,
    tray_rows: ?usize = null,
    popup_gutter: ?PopupGutter = null,
    tray_snapshot: ?*const Tray.Snapshot = null,
    staged: Hits = .{},
    painted: Hits = .{},
    pressed: ?Hit = null,
    viewport_unpainted: bool = false,
    right_pressed: bool = false,
    secondary_pressed: ?Hit = null,
    clipboard: ?struct {
        page: ClipboardList.Page = .{},
        status: Shell.ClipboardView.Status = .loading,
        base: u64,
        session: u64,
        time_seconds: i64 = 0,
        requested: bool = false,
        wanted_query: ClipboardList.Query = .{},
        listed_query: ClipboardList.Query = .{},
        wanted_offset: u32 = 0,
        listed_offset: u32 = 0,
        reset_selection: bool = false,
        preview: ?Preview.Result = null,
        image: ?PreviewImage = null,
        preferred: usize = 0,
        after_preview: ?union(enum) { restore: [32]u8, edit: ClipboardEdit, draft: History.Key } = null,
        draft: ?*ClipboardEditor = null,
        draft_notice: ?Shell.ClipboardView.DraftNotice = null,
    } = null,
    visible_image: ?PreviewImage = null,
    popup_visible: bool = false,
    active_surface: ?SurfaceName = null,
    portal_request: ?Portal.View = null,
    portal_screens: Snowman.CaptureScreens = .{},
    standalone: bool = false,
    keyboard: enum { idle, requesting, focused, releasing } = .idle,
    keyboard_deadline: ?u64 = null,
    keyboard_mode: ?Shell.Capture = null,
    after_leave: ?Shell.Action = null,
    after_paint: ?PaintedAction = null,
    desired_preview: ?u64 = null,
    painted_preview: ?u64 = null,
    view_extent: ?Window.Extent = null,
    pointer: ?[2]f64 = null,

    fn refresh(panel: *Panel, vm: *Shell.Runtime) void {
        if (panel.compose(vm)) panel.surface.invalidate();
    }

    fn compose(panel: *Panel, vm: *Shell.Runtime) bool {
        const outer = panel.extent orelse return false;
        const body = if (panel.popup_gutter) |gutter| gutter.content(outer) else render.Rect{
            .x = 0,
            .y = 0,
            .width = outer.width,
            .height = outer.height,
        };
        if (body.width == 0 or body.height == 0) return false;
        const extent: Window.Extent = .{ .width = body.width, .height = body.height };
        const snapshot = if (panel.snapshot) |*value| value else null;
        for (0..2) |_| {
            const focused = panel.keyboard == .focused;
            const draft_view = if (panel.clipboard) |clip|
                if (clip.draft) |draft| draft.view(extent.width, extent.height) else null
            else
                null;
            const frame = Shell.render(vm, panel.config, .{
                .width = extent.width,
                .height = extent.height,
                .desktop = snapshot,
                .keyboard_focused = focused,
                .popup_visible = panel.popup_visible,
                .active_surface = panel.active_surface,
                .portal_request = if (panel.portal_request) |*request| request else null,
                .portal_screens = panel.portal_screens.rows(),
                .transient = panel.standalone or panel.popup_visible and panel.clipboard != null,
                .keyboard_mode = if (focused) if (panel.keyboard_mode) |*mode| mode.text() else null else null,
                .notification_count = if (panel.notifications) |service| service.activeCount() else null,
                .active_notification = if (panel.notifications) |service| service.active() else null,
                .notification_icon = panel.notification_icon,
                .apps = panel.apps,
                .field_text = panel.search.text(),
                .apps_query = panel.apps_query.text(),
                .apps_window = panel.apps_window,
                .catalogue = panel.catalogue,
                .app_icons = panel.app_icons,
                .tray = panel.tray_snapshot,
                .tray_feed = panel.tray_feed,
                .clipboard = if (panel.clipboard) |*clip| .{
                    .status = clip.status,
                    .base = clip.base,
                    .session = clip.session,
                    .first = clip.page.offset,
                    .total = clip.page.total,
                    .reset_selection = clip.reset_selection,
                    .listed_offset = clip.listed_offset,
                    .time_seconds = clip.time_seconds,
                    .entries = clip.page.slice(),
                    .preferred = clip.preferred,
                    .listed_query = clip.listed_query.text(),
                    .preview = if (clip.preview) |*preview| preview else null,
                    .preview_image = if (clip.preview) |preview| panel.previewImageSize(preview.handle) else null,
                    .draft = if (draft_view) |*draft| draft else null,
                    .draft_notice = clip.draft_notice,
                } else null,
            }) catch |err| {
                std.log.warn("Lua layer view rejected: {t} {s}", .{ err, vm.vm.lastDiagnostic() });
                return false;
            };
            if (panel.catalogue) |catalogue| if (frame.apps_query) |query| {
                const changed = !same(panel.apps_query.text(), query.text());
                if (changed) panel.apps_ranking = catalogue.rank(query.text()) catch |err| {
                    std.log.warn("application search rejected: {t}", .{err});
                    return false;
                };
                if (changed or (frame.apps_offset != null and panel.apps_requested_offset != frame.apps_offset.?)) {
                    if (panel.apps_ranking == null) panel.apps_ranking = catalogue.rank(query.text()) catch return false;
                    const offset = frame.apps_offset orelse 0;
                    panel.apps_query = query;
                    panel.apps_requested_offset = offset;
                    panel.apps_window = catalogue.window(&panel.apps_ranking.?, offset, Applications.SearchResults.capacity);
                    continue;
                }
            };
            panel.search_active = frame.search_field;
            // Record intent before deciding whether to publish. The watcher
            // must see the latest query even while the previous frame stays up.
            var page_pending = false;
            if (panel.clipboard) |*clip| if (frame.clipboard_query) |query| {
                const offset = frame.clipboard_offset orelse 0;
                if (!same(query.text(), clip.wanted_query.text()) or offset != clip.wanted_offset) {
                    clip.wanted_query = query;
                    clip.wanted_offset = offset;
                    clip.requested = false;
                    if (clipboardReady(clip.status) or clip.status == .unavailable)
                        clip.status = .loading; // Old painted actions are now inert.
                }
                page_pending = clip.status == .loading;
            };
            panel.desired_preview = frame.clipboard_preview;
            const preview_pending = if (panel.desired_preview) |handle| !panel.previewReady(handle) else false;
            // Query, rows, highlight and preview are one visual generation.
            // Initial mapping and a changed surface size still need a frame.
            if ((page_pending or preview_pending) and panel.surface.presents != 0 and
                std.meta.eql(panel.view_extent, @as(?Window.Extent, extent))) return false;
            if (panel.visible_image) |visible| if (frame.clipboard_preview != visible.handle) {
                visible.raster.deinit();
                panel.visible_image = null;
                if (panel.clipboard) |*clip| if (clip.preview) |preview| {
                    if (preview.handle == visible.handle) clip.preview = null;
                };
            };
            if (panel.clipboard) |*clip| if (clip.image) |candidate| {
                if (frame.clipboard_preview == candidate.handle) {
                    if (panel.visible_image) |prior| prior.raster.deinit();
                    panel.visible_image = candidate;
                    clip.image = null;
                } else panel.clearPendingPreview();
            };
            panel.search_frame = panel.search;
            panel.search_focused = focused;
            panel.view_extent = extent;
            panel.view = frame;
            if (panel.app_icons) |icons| if (panel.catalogue) |catalogue| {
                for (frame.icon_requests[0..frame.icon_count]) |*desktop_id| {
                    if (catalogue.iconName(desktop_id.text())) |name| {
                        // zig-audit: acknowledge discard
                        // reason: Resolve on the worker; the next view observes its cached handle.
                        _ = icons.request(name);
                    }
                }
            };
            return true;
        }
        std.log.warn("application query changed again during one view render", .{});
        return false;
    }

    fn previewImageSize(panel: *const Panel, handle: u64) ?render.Extent {
        if (panel.clipboard) |*clip| if (clip.image) |*pending| {
            if (pending.handle == handle) return pending.raster.original;
        };
        if (panel.visible_image) |*current| if (current.handle == handle) return current.raster.original;
        return null;
    }

    fn clearPendingPreview(panel: *Panel) void {
        const clip = if (panel.clipboard) |*value| value else return;
        if (clip.image) |pending| pending.raster.deinit();
        clip.image = null;
        clip.preview = null;
    }

    fn previewReady(panel: *const Panel, handle: u64) bool {
        const clip = if (panel.clipboard) |*value| value else return false;
        const preview = if (clip.preview) |*result| result else return false;
        return preview.handle == handle;
    }

    fn awaitsPaintedPreview(panel: *const Panel, action: Shell.Action) bool {
        if (action != .clipboard_restore or panel.desired_preview != action.clipboard_restore) return false;
        return panel.painted_preview != action.clipboard_restore or !panel.previewReady(action.clipboard_restore);
    }

    fn movePointer(panel: *Panel, point: ?[2]f64) void {
        const before = if (panel.pointer) |at| panel.painted.at(at[0], at[1]) else null;
        const after = if (point) |at| panel.painted.at(at[0], at[1]) else null;
        panel.pointer = point;
        if (!std.meta.eql(before, after)) panel.surface.invalidate();
    }

    fn clearFieldCache(panel: *Panel) void {
        if (panel.field_cache) |cache| {
            std.crypto.secureZero(u8, std.mem.asBytes(cache));
            panel.allocator.destroy(cache);
            for (panel.painters) |slot| if (slot) |painter| painter.releaseVisualScratch();
            panel.field_cache = null;
        }
        panel.field_scroll = 0;
        panel.field_start = null;
    }

    fn editableCache(panel: *Panel) !*EditableLineCache {
        if (panel.field_cache) |cache| return cache;
        const cache = try panel.allocator.create(EditableLineCache);
        errdefer panel.allocator.destroy(cache);
        try cache.init();
        panel.field_cache = cache;
        return cache;
    }

    fn resetPainters(panel: *Panel) void {
        panel.clearFieldCache();
        for (&panel.painters) |*slot| {
            if (slot.*) |painter| painter.deinit();
            slot.* = null;
        }
    }

    fn clearDraft(panel: *Panel) void {
        panel.clearFieldCache();
        const clip = if (panel.clipboard) |*state| state else return;
        if (clip.draft) |draft| {
            std.crypto.secureZero(u8, &draft.buffer);
            panel.allocator.destroy(draft);
            clip.draft = null;
        }
        clip.draft_notice = null;
    }

    fn close(panel: *Panel) void {
        panel.clearDraft();
        panel.search.clear();
        panel.search_frame.clear();
        panel.clearPendingPreview();
        if (panel.visible_image) |visible| visible.raster.deinit();
        panel.visible_image = null;
        panel.surface.destroy() catch |err| std.log.warn("layer surface retirement: {t}", .{err});
        panel.resetPainters();
    }
};

const Popup = struct {
    parent: *Panel,
    panel: Panel,
    tray_item: ?u32 = null,
    anchor: render.Rect,
    children: [TrayFeedModule.menu_levels - 1]*Panel = undefined,
    depth: usize = 0,
    pending: ?struct { level: i32, generation: u64, row: render.Rect } = null,

    fn active(live: *Popup) *Panel {
        return if (live.depth == 0) &live.panel else live.children[live.depth - 1];
    }

    fn closeChild(live: *Popup, allocator: std.mem.Allocator) void {
        live.depth -= 1;
        const child = live.children[live.depth];
        child.close();
        allocator.destroy(child);
        const parent = live.active();
        parent.open_submenu = null;
        parent.surface.invalidate();
        live.pending = null;
    }

    fn close(live: *Popup, allocator: std.mem.Allocator) void {
        while (live.depth != 0) live.closeChild(allocator);
        live.panel.close();
    }
};

const TrayPopupIntent = struct { surface: u64, item: u32 };

const Launcher = struct {
    output: Window.OutputId,
    expected_extent: ?Window.Extent = null,
    offset: ?struct { x: i32, y: i32 } = null,
};

const Invocation = struct {
    name: SurfaceName,
    launcher: ?Launcher = null,
    follow_keyboard: bool = false,
};

const Placement = struct { fd: i32, name: SurfaceName, deadline: u64 };

const Overlay = struct {
    name: SurfaceName,
    panel: Panel,
    ready_by: u64,
    retire: bool = false,
};

allocator: std.mem.Allocator,
arena: std.mem.Allocator,
plan: ?Shell.Plan,
surfaces: []const Shell.NamedSurface,
overlay: ?Overlay = null,
portal_prompt: ?struct { name: SurfaceName, request: Portal.View } = null,
portal_intent: ?union(enum) { approve: PortalCapture.Selection, cancel: Portal.Ticket } = null,
next_surface: ?Invocation = null,
placement: ?Placement = null,
environment: *const std.process.Environ.Map,
vm: *Shell.Runtime,
domain: wattle.Domain,
display: *Window.Display = undefined,
renderer: *render.Renderer,
panels: [Shell.max_layers]?Panel = @splat(null),
popup: ?Popup = null,
next_tray_popup: ?TrayPopupIntent = null,
mounted: bool = false,
staging: bool = false,
notifications: ?*const Notification = null,
notification_count: ?u8 = null,
notification_generation: ?u64 = null,
banner_spec: ?Shell.Layer,
banner: ?*Panel = null,
banner_generation: ?u64 = null,
banner_deadline: ?u64 = null,
dismiss_generation: ?u64 = null,
launch_app: ?Shell.AppId = null,
apps: ?[]const Shell.App = null,
catalogue: ?*const Applications.Discovery = null,
app_icons: ?*AppIcons = null,
tray_snapshot: ?*const Tray.Snapshot = null,
tray_revision: ?u64 = null,
tray_feed: ?*TrayFeed = null,
tray_watcher: ?*TrayWatcher = null,
endpoint: ?Snowman.Endpoint = null,
watch: i32 = -1,
watch_attempted: bool = false,
receipt: i32 = -1,
receipt_target: Snowman.Target = undefined,
paste: ?SearchPaste = null,
clipboard_endpoint: ?[32]u8 = null,
clipboard_images: ?*ImagePreview.Slot = null,
clipboard_image_ticket: u64 = 0,
clipboard_fd: i32 = -1,
clipboard_request: ?ClipboardRequest = null,
clipboard_deadline: ?u64 = null,
clipboard_base: u64 = 1,
deadline: ?u64 = null,
startup_deadline: ?u64,

/// Open one Wattle connection for all Lua layers.
pub fn open(init: std.process.Init, arena: std.mem.Allocator, vm: *Shell.Runtime, plan: ?Shell.Plan, surfaces: []const Shell.NamedSurface, banner: ?Shell.Layer, now: u64) !*Self {
    const self = try init.gpa.create(Self);
    errdefer init.gpa.destroy(self);
    const surface_limit: u32 = Shell.max_layers + TrayFeedModule.menu_levels + @as(u32, @intFromBool(banner != null));
    const renderer = try render.Renderer.init(init.gpa, .{ .limits = .{
        .max_textures = ui.glyph_cache_capacity * surface_limit,
        .max_texture_bytes = 16 * 1024 * 1024,
        .max_total_texture_bytes = 32 * 1024 * 1024,
    } });
    errdefer renderer.deinit();
    self.* = .{ .allocator = init.gpa, .arena = arena, .environment = init.environ_map, .plan = plan, .surfaces = surfaces, .banner_spec = banner, .vm = vm, .domain = wattle.Domain.init(1), .renderer = renderer, .startup_deadline = now + 3000 };
    self.display = try Window.Display.open(init.gpa, &self.domain, init.environ_map, .{
        .surfaces = surface_limit,
        .buffers_per_surface = 3,
        .max_side = 8192,
        .max_buffer_bytes = 16 * 1024 * 1024,
        .mapped_bytes = 96 * 1024 * 1024,
        .seat_name = "seat0",
        .compose_locale = "C.UTF-8",
        .clipboard = true,
    });
    return self;
}

/// Retire each surface before closing their shared display and feed.
pub fn close(self: *Self) void {
    Snowman.close(self.watch);
    Snowman.close(self.receipt);
    self.cancelPlacement();
    self.closeClipboardRequest();
    self.closeBanner();
    if (self.paste) |*paste| paste.close();
    if (self.popup) |*live| live.close(self.allocator);
    if (self.overlay) |*live| live.panel.close();
    for (&self.panels) |*slot| if (slot.*) |*panel| panel.close();
    self.display.destroy() catch |err| std.log.warn("layer display retirement: {t}", .{err});
    self.domain.deinit() catch |err| std.log.warn("layer domain retirement: {t}", .{err});
    self.renderer.deinit();
    self.allocator.destroy(self);
}

/// Whether any of the Lua layers has submitted a frame.
pub fn hasPresented(self: *const Self) bool {
    if (self.plan == null and self.mounted) return true;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.surface.presents != 0) return true;
    };
    return false;
}

/// Refuse a swap while it would interrupt keyboard ownership or a clipboard draft.
pub fn canReload(self: *const Self) bool {
    if (self.receipt >= 0 or self.overlay != null or self.popup != null or self.next_surface != null or self.placement != null or self.next_tray_popup != null) return false;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.keyboard != .idle or panel.after_leave != null or panel.after_paint != null) return false;
    };
    return true;
}

/// A candidate may replace the active shell only after every configured bar draws.
pub fn reloadReady(self: *const Self) bool {
    if (!self.mounted) return false;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.surface.presents == 0) return false;
    };
    return true;
}

fn sameRole(before: Shell.Layer, after: Shell.Layer) bool {
    return before.edge == after.edge and before.alignment == after.alignment and
        before.width == after.width and before.height == after.height and
        before.fill_width == after.fill_width and before.fill_height == after.fill_height and
        before.margin == after.margin and before.reserve == after.reserve and
        before.reserve_gap == after.reserve_gap and before.hasFrameFinish() == after.hasFrameFinish() and
        (before.on_key != null or before.popup != null) == (after.on_key != null or after.popup != null);
}

/// A view-only reload keeps the mapped roles and their exclusive zones. Compose
/// all replacements against current output data before publishing any of them.
pub fn reloadViews(self: *Self, arena: std.mem.Allocator, vm: *Shell.Runtime, plan: ?Shell.Plan, surfaces: []const Shell.NamedSurface, banner: ?Shell.Layer) !bool {
    if (!self.mounted or (banner != null) != (self.banner_spec != null)) return false;
    const layers = (try self.resolveLayers(plan, arena, vm)) orelse return false;
    const Change = struct { panel: *Panel, spec: Shell.Layer, frame: Shell.Frame };
    const changes = try self.allocator.alloc(Change, layers.count + @as(usize, @intFromBool(self.banner != null)));
    defer self.allocator.free(changes);
    var count: usize = 0;
    for (&self.panels, 0..) |*slot, i| {
        if (i >= layers.count) {
            if (slot.* != null) return false;
            continue;
        }
        const panel = if (slot.*) |*value| value else return false;
        const spec = layers.items[i];
        if (panel.surface.closed or panel.surface.presents == 0 or
            !sameRole(panel.config, spec) or !same(panel.output[0..panel.output_len], spec.output orelse
            self.firstOutput() orelse return false)) return false;
        changes[count].panel = panel;
        changes[count].spec = spec;
        count += 1;
    }
    if (self.banner) |panel| {
        const spec = banner orelse return false;
        if (panel.surface.closed or panel.surface.presents == 0 or !sameRole(panel.config, spec)) return false;
        const name = self.selectOutput(spec) orelse return false;
        if (!same(name, panel.output[0..panel.output_len])) return false;
        changes[count].panel = panel;
        changes[count].spec = spec;
        count += 1;
    }

    if (count != 0) {
        const probe = try self.allocator.create(Panel);
        defer self.allocator.destroy(probe);
        for (changes[0..count]) |*change| {
            const panel = change.panel;
            probe.* = .{
                .allocator = panel.allocator,
                .config = change.spec,
                .surface = panel.surface,
                .renderer = panel.renderer,
                .output_len = panel.output_len,
                .extent = panel.extent,
                .snapshot = panel.snapshot,
                .notifications = panel.notifications,
                .notification_icon = panel.notification_icon,
                .apps = panel.apps,
                .catalogue = panel.catalogue,
                .app_icons = panel.app_icons,
                .tray_feed = panel.tray_feed,
                .tray_snapshot = panel.tray_snapshot,
            };
            if (!probe.compose(vm)) return error.ReloadViewRejected;
            change.frame = probe.view;
        }
    }
    for (changes[0..count]) |*change| {
        const panel = change.panel;
        if (!optionalTextEqual(panel.config.monospace_font, change.spec.monospace_font)) panel.resetPainters();
        panel.config = change.spec;
        panel.view = change.frame;
        panel.search_active = change.frame.search_field;
        panel.pressed = null;
        panel.secondary_pressed = null;
        panel.right_pressed = false;
        if (panel != self.banner) panel.viewport_unpainted = true;
        panel.surface.invalidate();
    }
    self.vm = vm;
    self.arena = arena;
    self.plan = plan;
    self.surfaces = surfaces;
    self.banner_spec = banner;
    return true;
}

fn optionalTextEqual(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |left| if (b) |right| same(left, right) else false else b == null;
}

/// The independently hosted surface whose first frame has been submitted.
pub fn visibleSurface(self: *const Self) ?[]const u8 {
    const live = if (self.overlay) |*value| value else return null;
    return if (live.panel.surface.presents != 0) live.name.slice() else null;
}

fn selectOutput(self: *Self, spec: Shell.Layer) ?[]const u8 {
    if (spec.output) |output| return output;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.snapshot) |*snap| if (snap.focused) |id| {
            if (snap.contains(.{ .kind = .window, .id = id })) return panel.output[0..panel.output_len];
        };
    };
    for (self.display.outputSnapshot()) |entry| if (entry) |output| {
        if (output.name.len != 0 and output.name.len <= 96) return output.name;
    };
    return null;
}

fn namedLayer(self: *const Self, name: SurfaceName) ?Shell.Layer {
    for (self.surfaces) |spec| if (std.meta.eql(spec.name, name)) return spec.layer;
    return null;
}

// One launch snapshots the painted geometry, not a pointer to a parent.
fn fromLauncher(self: *Self, panel: *const Panel, hit: Hit) ?Launcher {
    const action = hit.target.surface_toggle;
    const gap = action.launcher_gap orelse return null;
    const spec = self.namedLayer(action.name) orelse return null;
    const output_name = panel.output[0..panel.output_len];
    if (spec.output) |requested| if (!same(requested, output_name)) return null;
    for (self.display.outputSnapshot()) |entry| {
        const output = entry orelse continue;
        if (!same(output.name, output_name)) continue;
        var launcher: Launcher = .{ .output = output.id };
        const logical = output.logical orelse return launcher;
        const extent: Window.Extent = .{ .width = logical.width, .height = logical.height };
        launcher.expected_extent = extent;
        launcher.offset = launcherOffset(panel.config, panel.extent orelse return launcher, hit.bounds, spec, extent, gap, action.launcher_align);
        return launcher;
    }
    return null;
}

fn launcherOffset(bar: Shell.Layer, panel: Window.Extent, button: render.Rect, spec: Shell.Layer, extent: Window.Extent, gap: u8, alignment: @FieldType(Shell.SurfaceAction, "launcher_align")) @FieldType(Launcher, "offset") {
    const w: i64 = extent.width;
    const h: i64 = extent.height;
    const bw: i64 = panel.width;
    const bh: i64 = panel.height;
    const m: i64 = bar.margin;
    if (bw > w or bh > h or spec.width > w or spec.height > h) return null;
    // A filled bar configured smaller than its output indicates an inset we
    // cannot invert from layer-shell's width/height-only configure event.
    if (bar.fill_width and bw + 2 * m != w or bar.fill_height and bh + 2 * m != h) return null;
    const x0: i64 = switch (bar.edge) {
        .left => m,
        .right => w - bw - m,
        .top, .bottom => if (bar.fill_width) m else @divTrunc(w, 2) - @divTrunc(bw, 2),
    };
    const y0: i64 = switch (bar.edge) {
        .top => m,
        .bottom => h - bh - m,
        .left, .right => if (bar.fill_height) m else @divTrunc(h, 2) - @divTrunc(bh, 2),
    };
    if (x0 < 0 or y0 < 0 or x0 + bw > w or y0 + bh > h) return null;
    // On the parallel axis, an authored edge follows the bar's outer
    // bounds, not the launcher inset or the unclipped output rectangle.
    const x = switch (alignment) {
        .button => x0 + button.x,
        .start => x0,
        .end => x0 + bw - spec.width,
    };
    const y = switch (alignment) {
        .button => y0 + button.y,
        .start => y0,
        .end => y0 + bh - spec.height,
    };
    const along_x = switch (bar.edge) {
        .left => x0 + bw + gap,
        .right => x0 - spec.width - gap,
        .top, .bottom => x,
    };
    const along_y = switch (bar.edge) {
        .top => y0 + bh + gap,
        .bottom => y0 - spec.height - gap,
        .left, .right => y,
    };
    return .{
        .x = std.math.cast(i32, std.math.clamp(along_x, 0, w - spec.width)) orelse return null,
        .y = std.math.cast(i32, std.math.clamp(along_y, 0, h - spec.height)) orelse return null,
    };
}

/// Only this explicit surface invocation receives a portal ticket.
pub fn openPortalPrompt(self: *Self, name: SurfaceName, request: Portal.View, now: u64) !void {
    if (!self.mounted or self.portal_prompt != null or self.overlay != null or
        self.placement != null or self.next_surface != null or self.popup != null or self.receipt >= 0)
        return error.PortalSurfaceBusy;
    const spec = self.namedLayer(name) orelse return error.SurfaceUnavailable;
    self.portal_prompt = .{ .name = name, .request = request };
    errdefer self.portal_prompt = null;
    const endpoint = self.endpoint orelse try Snowman.Endpoint.init(self.environment, (try self.displayPoll()).fd);
    const watch = try endpoint.subscribe(self.allocator);
    errdefer Snowman.close(watch);
    try self.openOverlay(.{ .name = name }, spec, now);
    // Get a fresh inventory even when no taskbar exists or no window changed.
    Snowman.close(self.watch);
    self.watch = watch;
    self.endpoint = endpoint;
    self.watch_attempted = true;
}

/// Withdraw the exact consent overlay without toggling other surfaces.
pub fn closePortalPrompt(self: *Self) void {
    self.portal_prompt = null;
    self.portal_intent = null;
    if (self.overlay) |*overlay| {
        if (overlay.panel.portal_request == null) return;
        overlay.panel.portal_request = null;
        overlay.retire = true;
    }
}

/// Fence overlay destruction before a separate screenshot connection can submit Capture.
pub fn screenCaptureBarrier(self: *Self) !?u64 {
    if (self.overlay != null) return null;
    const next = self.display.syncs + 1;
    try self.display.barrier();
    try self.flush();
    return next;
}

/// The compositor has processed the capture picker's queued destruction.
pub fn screenCaptureReady(self: *const Self, barrier: u64) bool {
    return self.display.syncs >= barrier and self.overlay == null;
}

/// Open or close one Lua-authored overlay without a launcher reference.
pub fn toggleSurface(self: *Self, name: SurfaceName, now: u64) !void {
    try self.toggleInvocation(.{ .name = name, .follow_keyboard = true }, now);
}

fn toggleInvocation(self: *Self, invocation: Invocation, now: u64) !void {
    const spec = self.namedLayer(invocation.name) orelse return error.SurfaceUnavailable;
    if (!self.mounted) return error.LayerNotReady;
    if (self.popup != null or self.receipt >= 0) return error.SurfaceKeyboardBusy;
    if (self.placement) |pending| {
        self.cancelPlacement();
        if (std.meta.eql(pending.name, invocation.name)) return;
    }
    if (self.overlay) |*live| {
        if (clipboardBusy(&live.panel)) return error.ClipboardActionPending;
        try self.leaveKeyboard(&live.panel, null, now);
        if (live.panel.keyboard == .idle) live.retire = true;
        self.next_surface = if (std.meta.eql(live.name, invocation.name)) null else invocation;
        return;
    }
    try self.beginOverlay(invocation, spec, now);
}

fn beginOverlay(self: *Self, invocation: Invocation, spec: Shell.Layer, now: u64) !void {
    if (invocation.follow_keyboard and invocation.launcher == null and spec.output == null) {
        if (self.requestPlacement(invocation.name, now)) |_| return else |err| {
            // On other compositors the command endpoint is not present.
            if (err != error.CommandSocketUnavailable) std.log.info("keyboard output unavailable: {t}", .{err});
        }
    }
    try self.openOverlay(invocation, spec, now);
}

fn requestPlacement(self: *Self, name: SurfaceName, now: u64) !void {
    const endpoint = self.endpoint orelse try Snowman.Endpoint.init(self.environment, (try self.displayPoll()).fd);
    const fd = try endpoint.currentDesktop(self.allocator);
    self.placement = .{ .fd = fd, .name = name, .deadline = now +| 300 };
}

fn cancelPlacement(self: *Self) void {
    if (self.placement) |pending| Snowman.close(pending.fd);
    self.placement = null;
}

/// Only an admitted standalone shortcut owns this one-shot observation.
pub fn placementFd(self: *const Self) i32 {
    return if (self.placement) |pending| pending.fd else -1;
}

/// Resolve the monitor before allocating a surface or asking for keyboard focus.
pub fn receivePlacement(self: *Self, now: u64) void {
    const pending = self.placement orelse return;
    var buffer: [Snowman.max_reply]u8 = undefined;
    var launcher: ?Launcher = null;
    if (now < pending.deadline) {
        const bytes = Snowman.receive(pending.fd, &buffer) catch |err| blk: {
            std.log.info("keyboard output observation failed: {t}", .{err});
            break :blk buffer[0..0];
        };
        const frame = bytes orelse return;
        if (frame.len != 0) {
            if (Snowman.Report.init(self.allocator, frame)) |report| {
                defer report.deinit();
                if (report.keyboardMonitor()) |name| {
                    for (self.display.outputSnapshot()) |slot| {
                        const output = slot orelse continue;
                        if (!same(output.name, name)) continue;
                        launcher = .{ .output = output.id };
                        break;
                    }
                }
            } else |err| std.log.info("keyboard output observation rejected: {t}", .{err});
        }
    }
    self.cancelPlacement();
    if (self.overlay != null or self.popup != null or self.receipt >= 0) return;
    const spec = self.namedLayer(pending.name) orelse return;
    self.openOverlay(.{ .name = pending.name, .launcher = launcher }, spec, now) catch |err|
        std.log.warn("surface could not open on keyboard output: {t}", .{err});
}

fn openOverlay(self: *Self, invocation: Invocation, spec: Shell.Layer, now: u64) !void {
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.keyboard != .idle) return error.SurfaceKeyboardBusy;
    };
    var output_name: ?[]const u8 = null;
    var placed: @FieldType(Launcher, "offset") = null;
    if (invocation.launcher) |launcher| {
        for (self.display.outputSnapshot()) |entry| {
            const output = entry orelse continue;
            if (output.id != launcher.output) continue;
            output_name = output.name;
            if (output.logical) |logical| {
                const extent: Window.Extent = .{ .width = logical.width, .height = logical.height };
                if (std.meta.eql(@as(?Window.Extent, extent), launcher.expected_extent)) placed = launcher.offset;
            }
            break;
        }
    }
    const target = output_name orelse self.selectOutput(spec) orelse return error.LayerOutputMissing;
    const output = self.display.outputNamed(target) orelse return error.LayerOutputMissing;
    const name = invocation.name;
    const surface = try Window.Surface.create(self.display, .{ .width = spec.width, .height = spec.height }, .{
        .layer = .{
            .output = output,
            .namespace = "wayspot-surface",
            .level = .overlay,
            .anchor = if (placed != null) .{ .top = true, .left = true } else .{},
            // A positioned overlay uses full-output coordinates and does not reserve any space.
            .exclusive_zone = if (placed != null) -1 else 0,
            .alpha = spec.hasFrameFinish(),
            .margin = if (placed) |at| .{ at.y, 0, 0, at.x } else @splat(0),
            .keyboard = .none,
            .keyboard_mutable = true,
        },
    });
    self.overlay = .{ .name = name, .ready_by = now + 3000, .panel = .{
        .allocator = self.allocator,
        .config = spec,
        .surface = surface,
        .renderer = self.renderer,
        .output_len = target.len,
        .standalone = true,
        .active_surface = name,
        .portal_request = if (self.portal_prompt) |prompt| if (std.meta.eql(prompt.name, name)) prompt.request else null else null,
        .clipboard = .{ .base = self.clipboard_base, .session = self.clipboard_base },
    } };
    @memcpy(self.overlay.?.panel.output[0..target.len], target);
    self.clipboard_base += ClipboardList.capacity;
    self.updateOpenSurface(name);
}

fn updateOpenSurface(self: *Self, name: ?SurfaceName) void {
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        panel.active_surface = name;
        panel.refresh(self.vm);
    };
}

fn turnOverlay(self: *Self, now: u64) !void {
    if (self.overlay) |*live| {
        const panel = &live.panel;
        if (!live.retire and !panel.surface.closed) {
            if (panel.surface.logical) |extent| {
                if (!std.meta.eql(panel.extent, @as(?Window.Extent, extent))) {
                    panel.extent = extent;
                    self.refreshTransient(panel);
                }
            }
            self.turnPanel(panel, now) catch |err| switch (err) {
                error.LayerClosed => live.retire = true,
                else => return err,
            };
            if (!live.retire and panel.keyboard == .idle and panel.surface.presents != 0) {
                try self.requestKeyboard(panel, null, now);
            }
        }
        if (panel.surface.closed or live.retire or (panel.surface.presents == 0 and now >= live.ready_by)) {
            self.closeClipboardRequest();
            panel.close();
            self.overlay = null;
            self.portal_prompt = null;
            self.updateOpenSurface(null);
        }
    }
    if (self.overlay == null) if (self.next_surface) |pending| {
        self.next_surface = null;
        if (self.namedLayer(pending.name)) |spec| self.beginOverlay(pending, spec, now) catch |err|
            std.log.warn("surface switch refused: {t}", .{err});
    };
}

/// Borrow a poll descriptor without retaining a prepared read.
pub fn displayPoll(self: *Self) !posix.pollfd {
    const interest = try self.display.interest();
    try self.display.cancel(interest);
    return interest.poll;
}

/// Pass the resident's exact readiness to Wattle.
pub fn advanceDisplay(self: *Self, revents: i16) !void {
    var interest = try self.display.interest();
    interest.poll.revents = revents;
    try self.display.advance(interest);
}

/// Read one receipt; each subscribed view gets only its own output's projection.
pub fn observe(self: *Self) !void {
    var buffer: [Snowman.max_reply]u8 = undefined;
    const bytes = (try Snowman.receive(self.watch, &buffer)) orelse return;
    const report = try Snowman.Report.init(self.allocator, bytes);
    defer report.deinit();
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        const current = report.project(panel.output[0..panel.output_len]);
        if (panel.snapshot) |*previous| {
            const prior: *const Snowman.Snapshot = previous;
            if (!same(&prior.incarnation, &current.incarnation)) return error.DesktopIncarnationChanged;
            if (prior.workspace == current.workspace and prior.focused == current.focused and
                std.meta.eql(prior.workspaces[0..prior.workspace_count], current.workspaces[0..current.workspace_count]) and
                std.meta.eql(prior.windows[0..prior.window_count], current.windows[0..current.window_count])) continue;
        }
        panel.snapshot = current;
        if (panel.view.snowman) panel.refresh(self.vm);
    };
    if (self.overlay) |*live| if (live.panel.portal_request != null) {
        const panel = &live.panel;
        const current = report.project(panel.output[0..panel.output_len]);
        if (panel.snapshot) |*prior| {
            if (!same(&prior.incarnation, &current.incarnation)) return error.DesktopIncarnationChanged;
        }
        panel.snapshot = current;
        panel.portal_screens = report.captureScreens();
        self.refreshTransient(panel);
    };
    if (self.popup) |*live| if (live.active().view.snowman) self.refreshPopup();
}

fn popupPanel(self: *Self, parent: *Panel) ?*Panel {
    const live = if (self.popup) |*value| value else return null;
    return if (live.parent == parent) live.active() else null;
}

fn refreshPopup(self: *Self) void {
    const live = if (self.popup) |*value| value else return;
    const panel = live.active();
    if (live.tray_item != null) if (self.tray_feed) |feed| if (feed.menu()) |menu| {
        // A ready child must not replace the parent's frame while it is mapping.
        if (menu.layout.parent != panel.tray_level) return;
    };
    panel.snapshot = live.parent.snapshot;
    panel.keyboard = live.parent.keyboard;
    panel.notifications = self.notifications;
    panel.apps = self.apps;
    panel.catalogue = self.catalogue;
    panel.app_icons = self.app_icons;
    panel.tray_snapshot = self.tray_snapshot;
    panel.tray_feed = if (self.tray_snapshot != null) self.tray_feed else null;
    panel.refresh(self.vm);
}

fn closePopup(self: *Self) void {
    if (self.popup) |*live| {
        const parent = live.parent;
        self.display.input.cancelActiveRepeat();
        self.closeClipboardRequest();
        if (live.tray_item) |item| if (self.tray_feed) |feed| feed.dismissMenu(item);
        live.close(self.allocator);
        self.popup = null;
        parent.popup_visible = false;
        if (!parent.surface.closed) parent.refresh(self.vm);
    }
}

/// Refresh count consumers on count changes and detail consumers on replacements.
pub fn setNotifications(self: *Self, service: ?*const Notification) void {
    self.notifications = service;
    const count = if (service) |owner| owner.activeCount() else null;
    const active = if (service) |owner| owner.active() else null;
    const generation = if (active) |item| item.generation else null;
    const count_changed = self.notification_count != count;
    const active_changed = self.notification_generation != generation or count_changed;
    self.notification_count = count;
    self.notification_generation = generation;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        panel.notifications = service;
        if ((count_changed and panel.view.notifications) or (active_changed and panel.view.active_notification))
            panel.refresh(self.vm);
    };
    if (self.popup) |*live| {
        if ((count_changed and live.active().view.notifications) or (active_changed and live.active().view.active_notification))
            self.refreshPopup();
    }
}

fn closeBanner(self: *Self) void {
    if (self.banner) |panel| {
        panel.close();
        self.allocator.destroy(panel);
    }
    self.banner = null;
    self.banner_deadline = null;
}

fn turnBanner(self: *Self, now: u64) !void {
    const spec = self.banner_spec orelse return;
    if (!self.mounted or self.staging) return;
    const generation = self.notification_generation orelse {
        self.closeBanner();
        self.banner_generation = null;
        return;
    };
    const changed = self.banner_generation != generation;
    if (changed) {
        self.banner_generation = generation;
        if (self.banner == null) {
            const name = self.selectOutput(spec) orelse return error.LayerOutputMissing;
            const output = self.display.outputNamed(name) orelse return error.LayerOutputMissing;
            const panel = try self.allocator.create(Panel);
            errdefer self.allocator.destroy(panel);
            const top = spec.edge == .top;
            const margin: i32 = @intCast(spec.margin);
            const surface = try Window.Surface.create(self.display, .{ .width = spec.width, .height = spec.height }, .{
                .layer = .{
                    .output = output,
                    .namespace = "wayspot-notification",
                    .level = .overlay,
                    .anchor = .{ .top = top, .bottom = !top, .left = spec.alignment == .start, .right = spec.alignment == .end },
                    .exclusive_zone = 0,
                    .margin = .{ if (top) margin else 0, if (spec.alignment == .end) margin else 0, if (!top) margin else 0, if (spec.alignment == .start) margin else 0 },
                    .keyboard = .none,
                    .alpha = spec.hasFrameFinish(),
                },
            });
            panel.* = .{
                .allocator = self.allocator,
                .config = spec,
                .surface = surface,
                .renderer = self.renderer,
                .output_len = name.len,
                .notifications = self.notifications,
                .app_icons = self.app_icons,
            };
            @memcpy(panel.output[0..name.len], name);
            self.banner = panel;
            self.banner_deadline = now +| 3000;
        }
    }
    const panel = self.banner orelse return;
    if (panel.surface.closed) {
        self.closeBanner();
        return;
    }
    if (self.banner_deadline) |deadline| if (now >= deadline) return error.NotificationBannerNotReady;
    const extent = panel.surface.logical orelse return;
    if (changed or !std.meta.eql(panel.extent, @as(?Window.Extent, extent))) {
        panel.extent = extent;
        panel.view_extent = null;
        panel.pressed = null;
        if (changed) panel.notification_icon = null;
        panel.refresh(self.vm);
        if (panel.view_extent == null) return error.NotificationBannerView;
    }
    if (panel.view.notification_icon_requested) {
        const notice = self.notifications.?.active().?;
        const icon = if (panel.app_icons) |cache| cache.notification(notice.image_path, notice.app_icon, notice.desktop_entry) else null;
        if (panel.notification_icon != icon) {
            panel.notification_icon = icon;
            panel.refresh(self.vm);
        }
    }
    for (0..64) |_| {
        const event = self.display.input.popDeliveryFor(panel.surface.surface) orelse break;
        if (event != .input) continue;
        switch (event.input.value) {
            .pointer_enter => |entry| panel.movePointer(.{ entry.at.x.toDouble(), entry.at.y.toDouble() }),
            .motion => |motion| panel.movePointer(.{ motion.at.x.toDouble(), motion.at.y.toDouble() }),
            .pointer_leave => {
                panel.pressed = null;
                panel.movePointer(null);
            },
            .button => |button| {
                if (button.code != 272) continue;
                const hit = panel.painted.hitAt(button.at.x.toDouble(), button.at.y.toDouble());
                const action = if (hit) |value| value.target else null;
                // A press can span a replacement or a compositor resize. Both
                // ends must refer to the exact active, painted dismiss target.
                if (button.pressed) {
                    panel.pressed = if (action != null and action.? == .notification_dismiss and
                        action.?.notification_dismiss == generation and currentAction(&panel.view, action.?)) hit else null;
                } else {
                    const pressed = panel.pressed;
                    panel.pressed = null;
                    if (pressed != null and std.meta.eql(pressed, hit) and action != null and
                        action.? == .notification_dismiss and action.?.notification_dismiss == generation and
                        currentAction(&panel.view, action.?))
                        self.dismiss_generation = generation;
                }
            },
            else => {},
        }
    }
    switch (try panel.surface.draw(panel, paint)) {
        .closed => self.closeBanner(),
        .presented => {
            panel.painted = panel.staged;
            self.banner_deadline = null;
        },
        else => {},
    }
}

/// Whether a mounted view has asked for the catalogue.
pub fn wantsApps(self: *const Self) bool {
    if (self.popup) |*live| if (live.panel.view.apps) return true;
    if (self.overlay) |*live| if (live.panel.view.apps) return true;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.view.apps) return true;
    };
    return false;
}

/// Publish stable borrowed catalogue rows and refresh its consumers.
pub fn setApps(self: *Self, catalogue: *const Applications.Discovery, apps: []const Shell.App) void {
    self.catalogue = catalogue;
    self.apps = apps;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        panel.apps = apps;
        panel.catalogue = catalogue;
        if (panel.view.apps) panel.refresh(self.vm);
    };
    if (self.popup) |*live| if (live.active().view.apps) self.refreshPopup();
    if (self.overlay) |*live| if (live.panel.view.apps) self.refreshTransient(&live.panel);
}

/// Republish only views that requested a catalogue icon after a worker result.
pub fn refreshAppIcons(self: *Self) void {
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.view.icon_count != 0) panel.refresh(self.vm);
    };
    if (self.popup) |*live| if (live.active().view.icon_count != 0) self.refreshPopup();
    if (self.overlay) |*live| if (live.panel.view.icon_count != 0) self.refreshTransient(&live.panel);
}

/// Whether any mounted Lua view asked to observe live tray items.
pub fn wantsTray(self: *const Self) bool {
    if (self.popup) |*live| if (live.panel.view.tray) return true;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.view.tray) return true;
    };
    return false;
}

/// Borrow the resident-owned immutable icon snapshot for synchronous draws.
pub fn setTray(self: *Self, watcher: ?*TrayWatcher, feed: ?*TrayFeed) void {
    self.tray_watcher = watcher;
    self.tray_feed = feed;
    const snapshot: ?*const Tray.Snapshot = if (feed) |collection| blk: {
        if (watcher == null or watcher.?.connection == null) break :blk null;
        break :blk if (collection.current or collection.snapshot.count != 0) &collection.snapshot else null;
    } else null;
    const revision: ?u64 = if (snapshot != null) feed.?.revision else null;
    if (self.tray_snapshot == snapshot and self.tray_revision == revision) return;
    self.tray_snapshot = snapshot;
    self.tray_revision = revision;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        panel.tray_snapshot = snapshot;
        panel.tray_feed = if (snapshot != null) feed else null;
        if (panel.view.tray) panel.refresh(self.vm);
    };
    if (self.popup) |*live| if (live.active().view.tray) self.refreshPopup();
}

/// Lose the optional feed without losing any Wattle surfaces.
pub fn snowmanUnavailable(self: *Self) void {
    Snowman.close(self.watch);
    Snowman.close(self.receipt);
    self.watch = -1;
    self.receipt = -1;
    self.endpoint = null;
    self.closePortalPrompt();
    self.deadline = null;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        panel.snapshot = null;
        panel.pressed = null;
        if (panel.view.snowman) panel.refresh(self.vm);
    };
    if (self.popup) |*live| if (live.active().view.snowman) self.refreshPopup();
}

fn subscribe(self: *Self, env: *const std.process.Environ.Map) !void {
    const endpoint = try Snowman.Endpoint.init(env, (try self.displayPoll()).fd);
    self.watch = try endpoint.subscribe(self.allocator);
    self.endpoint = endpoint;
}

/// Retire one focus receipt; only the watch changes highlights.
pub fn receiveFocus(self: *Self) !void {
    var bytes: [2048]u8 = undefined;
    const receipt = (Snowman.receive(self.receipt, &bytes) catch |err| {
        Snowman.close(self.receipt);
        self.receipt = -1;
        self.deadline = null;
        return err;
    }) orelse return;
    Snowman.close(self.receipt);
    self.receipt = -1;
    self.deadline = null;
    try Snowman.checkFocus(self.allocator, receipt, self.receipt_target);
}

const Transient = struct { view: *Panel, keyboard: *Panel };

fn activeTransient(self: *Self) ?Transient {
    if (self.overlay) |*live| return .{ .view = &live.panel, .keyboard = &live.panel };
    if (self.popup) |*live| return .{ .view = live.active(), .keyboard = live.parent };
    return null;
}

fn refreshTransient(self: *Self, panel: *Panel) void {
    if (!panel.standalone) return self.refreshPopup();
    panel.notifications = self.notifications;
    panel.apps = self.apps;
    panel.catalogue = self.catalogue;
    panel.app_icons = self.app_icons;
    panel.tray_snapshot = self.tray_snapshot;
    panel.tray_feed = if (self.tray_snapshot != null) self.tray_feed else null;
    panel.refresh(self.vm);
}

const ClipboardEdit = struct { kind: Edit.Kind, key: History.Key, index: usize };
const ClipboardRequest = union(enum) { list: struct { query: ClipboardList.Query, offset: u32 }, preview: u64, image_preview: u64, restore, edit: ClipboardEdit, draft_read: History.Key, draft_save: History.Key };
const draft_idle_ms = 300_000;

fn closeClipboardRequest(self: *Self) void {
    if (self.clipboard_request) |request| if (request == .image_preview) {
        if (self.clipboard_images.?.replace(null)) |pixels| pixels.deinit();
    };
    if (self.clipboard_fd >= 0) Restore.closeFd(self.clipboard_fd);
    self.clipboard_fd = -1;
    self.clipboard_deadline = null;
    self.clipboard_request = null;
}

fn beginClipboardRequest(self: *Self, request: ClipboardRequest, bytes: []const u8, deadline: u64) bool {
    const endpoint = if (self.clipboard_endpoint) |*value| value else return false;
    std.debug.assert(self.clipboard_fd < 0);
    self.clipboard_fd = Control.beginCall(endpoint, bytes) catch return false;
    self.clipboard_request = request;
    self.clipboard_deadline = deadline;
    return true;
}

fn requestClipboardList(self: *Self, panel: *Panel, now: u64) void {
    const clip = if (panel.clipboard) |*value| value else return;
    if (!panel.view.clipboard or self.clipboard_fd >= 0 or clipboardBusy(panel) or clip.draft != null) return;
    const query = clip.wanted_query;
    const offset = clip.wanted_offset;
    if (clip.requested and same(query.text(), clip.listed_query.text()) and offset == clip.listed_offset) return;
    clip.requested = true;
    clip.status = .loading;
    panel.clearPendingPreview();
    const header = ClipboardList.window_tag.len + ClipboardList.offset_bytes;
    var packet: [header + query.bytes.len]u8 = undefined;
    defer std.crypto.secureZero(u8, &packet);
    @memcpy(packet[0..ClipboardList.window_tag.len], ClipboardList.window_tag);
    std.mem.writeInt(u32, packet[ClipboardList.window_tag.len..header], offset, .little);
    @memcpy(packet[header..][0..query.len], query.text());
    if (!self.beginClipboardRequest(.{ .list = .{ .query = query, .offset = offset } }, packet[0 .. header + query.len], now + 2000)) {
        clip.page = .{};
        clip.listed_query = query;
        clip.listed_offset = offset;
        clip.status = .unavailable;
        self.refreshTransient(panel);
    }
}

fn requestClipboardPreview(self: *Self, now: u64) void {
    if (self.clipboard_fd >= 0) return;
    const live = self.activeTransient() orelse return;
    const panel = live.view;
    const clip = if (panel.clipboard) |*value| value else return;
    if (!clipboardReady(clip.status)) return;
    const handle = panel.desired_preview orelse return;
    if (handle < clip.base or handle - clip.base >= clip.page.len) return;
    if (clip.preview) |preview| if (preview.handle == handle) return;
    const entry = clip.page.items[handle - clip.base];
    if (entry.image) {
        if (self.clipboard_images) |slot| {
            self.clipboard_image_ticket += 1;
            const bytes = ImagePreview.packet(entry.key, self.clipboard_image_ticket);
            if (slot.replace(bytes)) |prior| prior.deinit();
            if (self.beginClipboardRequest(.{ .image_preview = handle }, &bytes, now + 1000)) return;
            if (slot.replace(null)) |prior| prior.deinit();
        }
    } else if (self.beginClipboardRequest(.{ .preview = handle }, &Preview.packet(entry.key), now + 1000)) return;
    panel.clearPendingPreview();
    clip.preview = .{ .handle = handle };
    self.refreshTransient(panel);
}

fn restoreClipboard(self: *Self, panel: *Panel, parent: *Panel, handle: u64, at: u64, now: u64) void {
    const clip = if (panel.clipboard) |*value| value else return;
    if (handle < clip.base) return;
    const index = handle - clip.base;
    if (index >= clip.page.len or !clipboardReady(clip.status)) return;
    self.display.input.cancelActiveRepeat();
    const packet = Restore.packet(clip.page.items[index].key, at);
    if (self.clipboard_request) |request| {
        if (request != .preview and request != .image_preview) return;
        // Preserve the selected key and the original action time. Do not
        // bypass the watcher's selection fence while a preview drains.
        clip.after_preview = .{ .restore = packet };
        clip.status = .restoring;
        parent.keyboard_deadline = now + 31_000;
    } else if (self.beginClipboardRequest(.restore, &packet, now + 30_000)) {
        clip.status = .restoring;
        parent.keyboard_deadline = now + 31_000;
    } else clip.status = .refused;
    self.refreshTransient(panel);
}

fn clipboardReady(status: Shell.ClipboardView.Status) bool {
    return switch (status) {
        .ready, .refused, .edit_refused, .draft_saved, .draft_unchanged, .draft_unavailable => true,
        else => false,
    };
}

fn clipboardBusy(panel: *const Panel) bool {
    const clip = if (panel.clipboard) |*value| value else return false;
    return switch (clip.status) {
        .restoring, .updating, .draft_loading, .draft_saving => true,
        else => false,
    };
}

fn beginClipboardEdit(self: *Self, edit: ClipboardEdit, now: u64) bool {
    return self.beginClipboardRequest(.{ .edit = edit }, &Edit.packet(edit.kind, edit.key), now + 2000);
}

fn beginDraftRead(self: *Self, key: History.Key, now: u64) bool {
    return self.beginClipboardRequest(.{ .draft_read = key }, &Draft.request(Draft.read_tag, key), now + 2000);
}

fn saveDraft(self: *Self, view: *Panel, now: u64) void {
    const clip = if (view.clipboard) |*state| state else return;
    const draft = clip.draft orelse return;
    if (clip.status != .draft_ready or self.clipboard_fd >= 0) return;
    self.display.input.cancelActiveRepeat();
    if (draft.len == 0) {
        clip.draft_notice = .empty;
    } else {
        var packet: [Draft.request_capacity]u8 = undefined;
        const header = Draft.request(Draft.save_tag, draft.key);
        packet[0..header.len].* = header;
        @memcpy(packet[header.len..][0..draft.len], draft.slice());
        defer std.crypto.secureZero(u8, &packet);
        if (self.beginClipboardRequest(.{ .draft_save = draft.key }, packet[0 .. header.len + draft.len], now + 2000)) {
            clip.draft_notice = null;
            clip.status = .draft_saving;
        } else clip.draft_notice = .refused;
    }
    self.refreshTransient(view);
}

fn cancelDraft(self: *Self, view: *Panel, owner: *Panel, now: u64) void {
    const clip = if (view.clipboard) |*state| state else return;
    if (clip.draft == null or clipboardBusy(view)) return;
    self.display.input.cancelActiveRepeat();
    const reload = clip.status == .draft_unconfirmed;
    view.clearDraft();
    clip.status = .ready;
    // If a save may have committed, reload on this same lease instead of
    // offering a retry or showing a page whose ordering is no longer known.
    if (reload) {
        view.clearPendingPreview();
        clip.requested = false;
        clip.base = self.clipboard_base;
        self.clipboard_base += ClipboardList.capacity;
        clip.page = .{};
        clip.preferred = 0;
        clip.status = .loading;
    }
    owner.keyboard_deadline = now + 15_000;
    self.refreshTransient(view);
}

fn draftKey(self: *Self, view: *Panel, panel: *Panel, key: Shell.Key, now: u64) void {
    const clip = if (view.clipboard) |*state| state else return;
    const draft = clip.draft orelse return;
    if (!view.painted.contains(.{ .clipboard_cancel = 0 })) return;
    panel.keyboard_deadline = now + draft_idle_ms;
    if (key.alt or key.logo) return;
    if (same(key.name, "Escape") and !key.pressed) {
        self.cancelDraft(view, panel, now);
        return;
    }
    if (clip.status != .draft_ready) return;
    if (key.control and (same(key.name, "s") or same(key.name, "S"))) {
        if (!key.pressed and view.painted.contains(.{ .clipboard_save = 0 })) self.saveDraft(view, now);
        return;
    }
    if (!key.pressed) return;
    if (key.control and (same(key.name, "a") or same(key.name, "A"))) {
        draft.selectAll() catch return;
        clip.draft_notice = null;
        self.refreshTransient(view);
        return;
    }
    if (draft.input(key.name, key.text, key.control)) |changed| {
        if (!changed) return;
        clip.draft_notice = null;
    } else |err| {
        clip.draft_notice = if (err == error.TextLimit) .limit else .refused;
    }
    self.refreshTransient(view);
}

// Called only for exact actions in the current painted transient. A history
// edit keeps the keyboard lease; only an explicit restore can leave to paste.
fn activateClipboard(self: *Self, view: *Panel, owner: *Panel, action: Shell.Action, at: u64, now: u64) bool {
    const kind: Edit.Kind, const handle = switch (action) {
        .clipboard_restore => |id| {
            self.restoreClipboard(view, owner, id, at, now);
            return true;
        },
        .clipboard_edit => |id| {
            const clip = if (view.clipboard) |*state| state else return true;
            if (!clipboardReady(clip.status) or id < clip.base or id - clip.base >= clip.page.len) return true;
            const entry = clip.page.items[id - clip.base];
            if (entry.image or entry.bytes > Draft.capacity) return true;
            self.display.input.cancelActiveRepeat();
            if (self.clipboard_request) |request| {
                if (request != .preview and request != .image_preview) return true;
                clip.after_preview = .{ .draft = entry.key };
                clip.status = .draft_loading;
            } else {
                clip.status = if (self.beginDraftRead(entry.key, now)) .draft_loading else .draft_unavailable;
            }
            owner.keyboard_deadline = now + draft_idle_ms;
            self.refreshTransient(view);
            return true;
        },
        .clipboard_save => {
            self.saveDraft(view, now);
            return true;
        },
        .clipboard_cancel => {
            self.cancelDraft(view, owner, now);
            return true;
        },
        .clipboard_caret => return true, // Only a painted pointer occurrence can place it.
        .clipboard_pin => |id| .{ .pin, id },
        .clipboard_unpin => |id| .{ .unpin, id },
        .clipboard_remove => |id| .{ .remove, id },
        else => return false,
    };
    const clip = if (view.clipboard) |*value| value else return true;
    if (!clipboardReady(clip.status) or handle < clip.base or handle - clip.base >= clip.page.len) return true;
    const index = handle - clip.base;
    const key = clip.page.items[index].key;
    if ((kind == .pin and key.pinned) or (kind == .unpin and !key.pinned)) return true;
    self.display.input.cancelActiveRepeat();
    const edit: ClipboardEdit = .{ .kind = kind, .key = key, .index = clip.page.offset + index };
    if (self.clipboard_request) |request| {
        if (request != .preview and request != .image_preview) return true;
        clip.after_preview = .{ .edit = edit };
        clip.status = .updating;
    } else {
        clip.status = if (self.beginClipboardEdit(edit, now)) .updating else .edit_refused;
    }
    owner.keyboard_deadline = now + 15_000;
    self.refreshTransient(view);
    return true;
}

/// Read the serialized watcher receipt before relinquishing its request.
pub fn receiveClipboard(self: *Self, io: std.Io, now: u64) !void {
    var bytes: [Draft.receipt_capacity]u8 = undefined;
    const wipe = if (self.clipboard_request) |request| request == .draft_read or request == .draft_save else false;
    defer if (wipe) std.crypto.secureZero(u8, &bytes);
    const result = Control.receive(self.clipboard_fd, &bytes) catch &.{};
    const packet = result orelse return;
    try self.finishClipboard(packet, std.Io.Clock.real.now(io).toSeconds(), now);
}

fn finishClipboard(self: *Self, packet: []const u8, wall_time: i64, now: u64) !void {
    const request = self.clipboard_request orelse return;
    var raster = if (request == .image_preview) self.clipboard_images.?.replace(null) else null;
    defer if (raster) |pixels| pixels.deinit();
    self.closeClipboardRequest();
    const live = self.activeTransient() orelse return;
    const clip = if (live.view.clipboard) |*value| value else return;
    switch (request) {
        .restore => {
            if (same(packet, "ok\n")) {
                try self.leaveKeyboard(live.keyboard, null, now);
                return;
            }
            clip.status = .refused;
            live.keyboard.keyboard_deadline = now + 15_000;
        },
        .list => |wanted| {
            if (!same(wanted.query.text(), clip.wanted_query.text()) or wanted.offset != clip.wanted_offset) {
                clip.requested = false;
                live.view.pressed = null;
                return;
            }
            clip.listed_query = wanted.query;
            clip.listed_offset = wanted.offset;
            if (ClipboardList.decode(packet)) |page| {
                clip.page = page;
                clip.time_seconds = wall_time;
                clip.status = .ready;
                clip.requested = true;
                clip.reset_selection = false;
                clip.preferred = 0;
                // Requests can finish between input events. Old handles must
                // never alias entries in another window.
                clip.base = self.clipboard_base;
                self.clipboard_base += ClipboardList.capacity;
            } else |_| {
                clip.page = .{};
                clip.status = .unavailable;
            }
        },
        .edit => |edit| if (ClipboardList.decode(packet)) |page| {
            if (edit.kind == .remove and clip.page.offset != 0) {
                // Refill the same neighborhood after a deep removal.
                clip.requested = false;
                clip.status = .loading;
                live.view.clearPendingPreview();
                self.refreshTransient(live.view);
                return;
            }
            clip.page = page;
            clip.wanted_offset = 0;
            clip.listed_offset = 0;
            clip.reset_selection = true;
            clip.time_seconds = wall_time;
            clip.status = .ready;
            // Never reuse a painted handle for a different row after reordering.
            clip.base = self.clipboard_base;
            self.clipboard_base += ClipboardList.capacity;
            live.view.clearPendingPreview();
            clip.preferred = @min(edit.index, page.len -| 1);
            if (edit.kind != .remove) for (page.slice(), 0..) |entry, index| {
                if (entry.key.id != edit.key.id) continue;
                clip.preferred = index;
                break;
            };
        } else |_| {
            clip.status = .edit_refused;
        },
        .draft_read => |key| {
            clip.status = .draft_unavailable;
            live.keyboard.keyboard_deadline = now + 15_000;
            if (packet.len > 1 and packet[0] == Draft.read_tag) initialized: {
                const draft = live.view.allocator.create(ClipboardEditor) catch break :initialized;
                draft.init(key, packet[1..]) catch {
                    live.view.allocator.destroy(draft);
                    break :initialized;
                };
                clip.draft = draft;
                clip.status = .draft_ready;
                live.keyboard.keyboard_deadline = now + draft_idle_ms;
            }
        },
        .draft_save => |key| {
            // A lost receipt may mean the commit succeeded. Keep the draft
            // visible, but require a fresh page before another save.
            clip.status = .draft_unconfirmed;
            if (packet.len > 9 and packet[0] == Draft.save_tag) saved: {
                const page = ClipboardList.decode(packet[9..]) catch break :saved;
                const id = std.mem.readInt(i64, packet[1..9], .little);
                if (id <= 0) break :saved;
                live.view.clearDraft();
                clip.page = page;
                clip.wanted_offset = 0;
                clip.listed_offset = 0;
                clip.reset_selection = true;
                clip.time_seconds = wall_time;
                clip.status = if (id == key.id) .draft_unchanged else .draft_saved;
                clip.base = self.clipboard_base;
                self.clipboard_base += ClipboardList.capacity;
                live.view.clearPendingPreview();
                clip.preferred = 0;
                for (page.slice(), 0..) |entry, index| {
                    if (entry.key.id != id) continue;
                    clip.preferred = index;
                    break;
                }
                live.keyboard.keyboard_deadline = now + 15_000;
            } else if (std.mem.startsWith(u8, packet, "error:") and !same(packet, "error:ControlTimedOut\n")) {
                clip.status = .draft_ready;
                clip.draft_notice = if (same(packet, "error:ClipboardDraftNoRoom\n")) .full else if (same(packet, "error:ClipboardEntryChanged\n")) .changed else .refused;
            }
        },
        .preview, .image_preview => |handle| {
            if (live.view.desired_preview == handle) {
                live.view.clearPendingPreview();
                clip.preview = .{ .handle = handle };
                if (request == .preview) {
                    clip.preview.?.text = Preview.decode(packet) catch null;
                } else if (same(packet, &.{ImagePreview.operation})) {
                    if (raster) |pixels| {
                        clip.image = .{ .handle = handle, .raster = pixels };
                        raster = null;
                    }
                }
            }
            if (clip.after_preview) |pending| {
                clip.after_preview = null;
                switch (pending) {
                    .restore => |restore| {
                        if (self.beginClipboardRequest(.restore, &restore, now + 30_000)) return;
                        clip.status = .refused;
                        live.keyboard.keyboard_deadline = now + 15_000;
                    },
                    .draft => |key| {
                        if (self.beginDraftRead(key, now)) return;
                        clip.status = .draft_unavailable;
                        live.keyboard.keyboard_deadline = now + 15_000;
                    },
                    .edit => |edit| {
                        if (self.beginClipboardEdit(edit, now)) return;
                        clip.status = .edit_refused;
                    },
                }
            } else if (live.view.desired_preview != handle) return;
        },
    }
    if (clip.listed_query.len != 0 and (request == .edit and clip.status == .ready or
        request == .draft_save and (clip.status == .draft_saved or clip.status == .draft_unchanged)))
    {
        // Mutation receipts contain the ordinary page. Never publish it in
        // place of filtered matches, even for one paint.
        clip.requested = false;
        clip.page = .{};
        clip.status = .loading;
    }
    self.refreshTransient(live.view);
}

fn admitsRepeat(policy: Shell.Repeat, key: wattle.input.Key) bool {
    if (policy == .off or key.modifiers.control or key.modifiers.alt or key.modifiers.logo or key.compose_consumed) return false;
    const xkb = wattle.keysyms;
    return switch (key.symbol) {
        xkb.XKB_KEY_Left, xkb.XKB_KEY_Right, xkb.XKB_KEY_Up, xkb.XKB_KEY_Down, xkb.XKB_KEY_Home, xkb.XKB_KEY_End => true,
        xkb.XKB_KEY_BackSpace, xkb.XKB_KEY_Delete => policy == .text,
        else => policy == .text and key.utf8().len != 0 and key.utf8()[0] >= 32 and key.utf8()[0] != 127,
    };
}

fn repeatAllowed(key: wattle.input.Key) bool {
    return admitsRepeat(.text, key);
}

/// Admit a due repeat only after the resident has serviced real descriptor readiness.
pub fn advanceRepeat(self: *Self, io: std.Io) !void {
    if (self.display.repeatDeadline() == null) return;
    // zig-audit: acknowledge discard
    // reason: An admitted repeat is delivered by the normal next panel turn.
    _ = try self.display.advanceRepeat(@intCast(std.Io.Clock.awake.now(io).nanoseconds), repeatAllowed);
}

fn armRepeat(self: *Self, event: wattle.input.Event, now: u64) !void {
    // zig-audit: acknowledge discard
    // reason: A released, superseded, or compositor-disabled press is not repeatable.
    _ = try self.display.armRepeat(event, now *| std.time.ns_per_ms, 60);
}

/// Next bounded startup or action wait, or immediate queued input.
pub fn wait(self: *const Self, now: u64) ?u64 {
    var timeout: ?u64 = self.startup_deadline orelse self.deadline;
    if (self.clipboard_deadline) |end| timeout = @min(timeout orelse end, end);
    if (self.placement) |pending| timeout = @min(timeout orelse pending.deadline, pending.deadline);
    if (self.paste) |*paste| if (paste.interest()) |interest| {
        const end = (interest.deadline_ns +| (std.time.ns_per_ms - 1)) / std.time.ns_per_ms;
        timeout = @min(timeout orelse end, end);
    };
    if (self.display.repeatDeadline()) |ns| {
        const end = (ns +| (std.time.ns_per_ms - 1)) / std.time.ns_per_ms;
        timeout = @min(timeout orelse end, end);
    }
    if (!self.staging and self.mounted and self.banner_spec != null and self.banner_generation != self.notification_generation) return 0;
    if (self.banner_deadline) |end| timeout = @min(timeout orelse end, end);
    if (self.banner) |panel| if (self.display.input.hasFor(panel.surface.surface)) return 0;
    if (self.overlay) |*live| {
        if (live.retire or self.display.input.hasFor(live.panel.surface.surface)) return 0;
        if (live.panel.surface.presents == 0) timeout = @min(timeout orelse live.ready_by, live.ready_by);
        if (live.panel.keyboard_deadline) |end| timeout = @min(timeout orelse end, end);
    }
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (self.display.input.hasFor(panel.surface.surface)) return 0;
        if (panel.keyboard_deadline) |end| timeout = @min(timeout orelse end, end);
    };
    return if (timeout) |end| end -| now else null;
}

fn resolveLayers(self: *Self, plan: ?Shell.Plan, arena: std.mem.Allocator, vm: *Shell.Runtime) !?Shell.Layers {
    var outputs: [Window.output_capacity]Shell.Output = undefined;
    var count: usize = 0;
    for (self.display.outputSnapshot()) |slot| {
        const output = slot orelse continue;
        if (output.name.len == 0 or output.name.len > 96) continue;
        outputs[count] = .{
            .name = output.name,
            .logical = if (output.logical) |logical| .{
                .x = logical.x,
                .y = logical.y,
                .width = logical.width,
                .height = logical.height,
            } else null,
            .pixels = if (output.pixels) |pixels| .{ .width = pixels.width, .height = pixels.height } else null,
        };
        count += 1;
    }
    if (count == 0) return null;
    return switch (plan orelse return .{ .count = 0 }) {
        .one => |spec| blk: {
            if (spec.output) |name| if (self.display.outputNamed(name) == null) return null;
            var layers: Shell.Layers = .{ .count = 1 };
            layers.items[0] = spec;
            break :blk layers;
        },
        .outputs => |factory| try Shell.plan(vm, arena, factory, outputs[0..count]),
    };
}

fn firstOutput(self: *const Self) ?[]const u8 {
    for (self.display.outputSnapshot()) |slot| {
        const output = slot orelse continue;
        if (output.name.len != 0 and output.name.len <= 96) return output.name;
    }
    return null;
}

fn mount(self: *Self) !bool {
    const layers = (try self.resolveLayers(self.plan, self.arena, self.vm)) orelse return false;
    const default_output = self.firstOutput() orelse return false;
    for (layers.items[0..layers.count], 0..) |spec, i| {
        const name = spec.output orelse default_output;
        const output = self.display.outputNamed(name) orelse return error.LayerOutputMissing;
        const margin: i32 = @intCast(spec.margin);
        const surface = try Window.Surface.create(self.display, .{ .width = spec.width, .height = spec.height }, .{
            .layer = .{
                .output = output,
                .namespace = "wayspot-shell",
                .level = .top,
                .anchor = .{
                    .top = spec.edge == .top or spec.fill_height,
                    .bottom = spec.edge == .bottom or spec.fill_height,
                    .left = spec.edge == .left or spec.fill_width,
                    .right = spec.edge == .right or spec.fill_width,
                },
                // Layer-shell adds the anchored outer margin to the zone itself.
                .exclusive_zone = if (!spec.reserve) 0 else @intCast(spec.reserve_gap + switch (spec.edge) {
                    .top, .bottom => spec.height,
                    .left, .right => spec.width,
                }),
                .alpha = spec.hasFrameFinish(),
                .keyboard = .none,
                .keyboard_mutable = spec.on_key != null or spec.popup != null,
                .margin = .{
                    if (spec.edge == .top or spec.fill_height) margin else 0,
                    if (spec.edge == .right or spec.fill_width) margin else 0,
                    if (spec.edge == .bottom or spec.fill_height) margin else 0,
                    if (spec.edge == .left or spec.fill_width) margin else 0,
                },
                .fill_width = spec.fill_width,
                .fill_height = spec.fill_height,
            },
        });
        var panel: Panel = .{
            .allocator = self.allocator,
            .config = spec,
            .surface = surface,
            .renderer = self.renderer,
            .output_len = name.len,
            .notifications = self.notifications,
            .apps = self.apps,
            .catalogue = self.catalogue,
            .app_icons = self.app_icons,
            .tray_snapshot = self.tray_snapshot,
            .tray_feed = if (self.tray_snapshot != null) self.tray_feed else null,
        };
        @memcpy(panel.output[0..name.len], name);
        self.panels[i] = panel;
    }
    return true;
}

/// Reconcile configured dimensions, route input, and publish each layer.
pub fn turn(self: *Self, env: *const std.process.Environ.Map, now: u64) !void {
    if (self.placement) |pending| if (now >= pending.deadline) self.receivePlacement(now);
    if (self.deadline) |end| if (now >= end) {
        Snowman.close(self.receipt);
        self.receipt = -1;
        self.deadline = null;
        std.log.warn("layer focus receipt timed out", .{});
    };
    if (self.clipboard_deadline) |end| {
        if (now >= end) try self.finishClipboard(&.{}, 0, now);
    }
    if (!self.mounted and self.display.ready()) {
        self.mounted = try self.mount();
        if (self.mounted) self.paste = SearchPaste.open(self.allocator, self.display) catch |err| blk: {
            std.log.info("search paste unavailable: {t}", .{err});
            break :blk null;
        };
    }
    if (self.startup_deadline) |end| {
        if (self.mounted) self.startup_deadline = null else if (now >= end) return error.LayerNotReady;
    }
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.surface.logical) |extent| {
            if (!std.meta.eql(panel.extent, @as(?Window.Extent, extent))) {
                panel.extent = extent;
                if (self.popupPanel(panel) != null) {
                    panel.after_leave = null;
                    self.closePopup();
                    try self.leaveKeyboard(panel, null, now);
                }
                panel.refresh(self.vm);
            }
        }
        if (!self.watch_attempted and panel.view.snowman) {
            self.watch_attempted = true;
            self.subscribe(env) catch |err| std.log.info("layer Snowman data unavailable: {t}", .{err});
        }
    };
    if (self.staging) {
        var ready = self.mounted;
        for (&self.panels) |*slot| if (slot.*) |*panel| {
            if (panel.surface.closed) return error.LayerClosed;
            if (panel.extent != null and panel.view_extent == null) return error.ReloadViewRejected;
            if (panel.extent == null) ready = false;
        };
        if (!ready) {
            try self.flush();
            return;
        }
    }
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        self.turnPanel(panel, now) catch |err| switch (err) {
            error.LayerClosed => {
                if (self.staging) return err;
                if (self.popupPanel(panel) != null) self.closePopup();
                panel.close();
                slot.* = null;
            },
            else => return err,
        };
    };
    self.turnBanner(now) catch |err| {
        std.log.warn("notification banner unavailable: {t}", .{err});
        self.closeBanner();
    };
    try self.turnPopup(now);
    self.openNextTrayPopup(now);
    try self.turnOverlay(now);
    if (self.activeTransient() == null) if (self.paste) |*paste| paste.cancel();
    // Input may change the query without invalidating the surface. Launch
    // that request in this turn, before the event loop can sleep.
    if (self.activeTransient()) |live| self.requestClipboardList(live.view, now);
    self.requestClipboardPreview(now);
    try self.flush();
}

fn flush(self: *Self) !void {
    for (0..16) |_| switch (try self.display.flushSome()) {
        .transferred => continue,
        .idle, .blocked, .interrupted => break,
    };
}

fn eligibleFocus(painted: *const Hits, snapshot: *const Snowman.Snapshot, target: Snowman.Target) bool {
    return painted.contains(.{ .focus = target }) and snapshot.contains(target);
}

fn sendFocus(self: *Self, panel: *const Panel, target: Snowman.Target, now: u64) void {
    if (self.receipt >= 0) return;
    const endpoint = self.endpoint orelse return;
    const snapshot = if (panel.snapshot) |*value| value else return;
    if (!eligibleFocus(&panel.painted, snapshot, target)) return;
    self.receipt = endpoint.focus(self.allocator, snapshot.incarnation, target) catch |err| {
        std.log.warn("layer focus not sent: {t}", .{err});
        return;
    };
    self.receipt_target = target;
    self.deadline = now + 1000;
}

fn sendAction(self: *Self, panel: *const Panel, intent: Shell.Action, now: u64) void {
    if (!panel.painted.contains(intent)) return;
    switch (intent) {
        .focus => |target| self.sendFocus(panel, target, now),
        .tray_activate => |id| {
            const feed = self.tray_feed orelse return;
            const watcher = self.tray_watcher orelse return;
            feed.activate(watcher, id) catch |err| std.log.info("tray activation not sent: {t}", .{err});
        },
        .tray_menu => |id| {
            const feed = self.tray_feed orelse return;
            const watcher = self.tray_watcher orelse return;
            feed.openMenu(watcher, id) catch |err| std.log.info("tray menu not opened: {t}", .{err});
        },
        .tray_navigate => |target| {
            const feed = self.tray_feed orelse return;
            const watcher = self.tray_watcher orelse return;
            const live = if (self.popup) |*value| value else return;
            if (live.tray_item != target.item or live.active() != panel) return;
            var anchor: ?render.Rect = null;
            if (target.direction == .child) {
                for (panel.painted.items[0..panel.painted.count]) |hit| {
                    if (std.meta.eql(hit.target, intent)) {
                        anchor = hit.bounds;
                        break;
                    }
                }
                if (anchor == null or live.depth == live.children.len) return;
            }
            feed.navigateMenu(watcher, target.item, target.generation, target.direction) catch |err| {
                std.log.info("tray menu level unchanged: {t}", .{err});
                return;
            };
            live.pending = if (anchor) |row| .{ .level = target.direction.child, .generation = target.generation, .row = row } else null;
            self.display.input.cancelActiveRepeat();
        },
        .tray_invoke => |target| {
            const feed = self.tray_feed orelse return;
            const watcher = self.tray_watcher orelse return;
            feed.invokeMenu(watcher, target.item, target.generation, target.row) catch |err| std.log.info("tray menu action not sent: {t}", .{err});
        },
        .notification_dismiss => |generation| {
            if (self.dismiss_generation == null) self.dismiss_generation = generation;
        },
        .app_launch => |id| {
            if (self.launch_app == null) self.launch_app = id;
        },
        .portal_approve => |choice| {
            const request = panel.portal_request orelse return;
            if (request.ticket != choice.ticket or !Portal.permits(request.target, .window) or self.portal_intent != null) return;
            const snapshot = if (panel.snapshot) |*value| value else return;
            if (!snapshot.contains(.{ .kind = .window, .id = choice.window })) return;
            self.portal_intent = .{ .approve = .{ .ticket = choice.ticket, .source = .{ .window = choice.window }, .incarnation = snapshot.incarnation } };
        },
        .portal_screen => |choice| {
            const request = panel.portal_request orelse return;
            if (request.ticket != choice.ticket or !Portal.permits(request.target, .screen) or self.portal_intent != null) return;
            const snapshot = if (panel.snapshot) |*value| value else return;
            if (!panel.portal_screens.contains(choice.output)) return;
            self.portal_intent = .{ .approve = .{ .ticket = choice.ticket, .source = .{ .output = choice.output }, .incarnation = snapshot.incarnation } };
        },
        .portal_cancel => |ticket| {
            const request = panel.portal_request orelse return;
            if (request.ticket == ticket and self.portal_intent == null) self.portal_intent = .{ .cancel = ticket };
        },
        .keyboard_capture, .popup_toggle, .surface_toggle, .clipboard_restore, .clipboard_pin, .clipboard_unpin, .clipboard_remove, .clipboard_edit, .clipboard_save, .clipboard_cancel, .clipboard_caret, .search_caret => {}, // Surface actions are handled by their parent.

    }
}

fn currentAction(frame: *const Shell.Frame, action: Shell.Action) bool {
    for (frame.nodes[0..frame.count]) |*node| {
        if (node.action) |candidate| if (std.meta.eql(candidate, action)) return true;
    }
    return false;
}

fn requestKeyboard(self: *Self, panel: *Panel, mode: ?Shell.Capture, now: u64) !void {
    if (self.overlay != null and !panel.standalone) return;
    for (&self.panels) |*slot| if (slot.*) |*other| {
        if (other.keyboard != .idle) return;
    };
    if (panel.surface.presents == 0 or self.receipt >= 0) return;
    try panel.surface.setLayerKeyboard(true);
    panel.keyboard = .requesting;
    panel.keyboard_mode = mode;
    panel.keyboard_deadline = now + 1000;
}

fn leaveKeyboard(self: *Self, panel: *Panel, target: ?Shell.Action, now: u64) !void {
    if (panel.keyboard == .idle or panel.keyboard == .releasing) return;
    self.display.input.cancelActiveRepeat();
    try panel.surface.setLayerKeyboard(false);
    panel.after_leave = if (panel.keyboard == .focused) target else null;
    panel.after_paint = null;
    panel.keyboard = .releasing;
    panel.keyboard_deadline = now + 1000;
}

/// Toggle the popup from the same-user session command, using the same
/// painted anchor as a click. Prefer the bar showing the focused window.
pub fn togglePopup(self: *Self, now: u64) !void {
    if (self.overlay != null) return error.SurfaceKeyboardBusy;
    if (self.popup) |*live| {
        if (clipboardBusy(live.active())) return error.ClipboardActionPending;
        return self.leaveKeyboard(live.parent, null, now);
    }
    const Anchor = struct { panel: *Panel, bounds: render.Rect };
    var best: ?Anchor = null;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.config.popup == null or panel.keyboard != .idle or !currentAction(&panel.view, .popup_toggle)) continue;
        for (panel.painted.items[0..panel.painted.count]) |hit| {
            if (hit.target != .popup_toggle) continue;
            const anchor: Anchor = .{ .panel = panel, .bounds = hit.bounds };
            if (best == null) best = anchor;
            if (panel.snapshot) |*desktop| if (desktop.focused) |id| {
                if (desktop.contains(.{ .kind = .window, .id = id })) {
                    try self.openPopup(anchor.panel, anchor.bounds, now);
                    if (self.popup == null) return error.PopupKeyboardBusy;
                    return;
                }
            };
            break;
        }
    };
    const anchor = best orelse return error.PopupUnavailable;
    try self.openPopup(anchor.panel, anchor.bounds, now);
    if (self.popup == null) return error.PopupKeyboardBusy;
}

fn popupPlacement(edge: @FieldType(Shell.Layer, "edge"), panel: Window.Extent, anchor: render.Rect, tray: bool, at_edge: bool) Window.PopupPlacement {
    var placement: Window.PopupPlacement = .{ .x = anchor.x, .y = anchor.y, .width = anchor.width, .height = anchor.height };
    // Keep the perpendicular edge adjacent to the bar. The anchor stays
    // along the button; the visible gap belongs inside the popup buffer.
    switch (edge) {
        .bottom => {
            placement.anchor = if (tray) .top_right else .top_left;
            placement.gravity = if (tray) .top_left else .top_right;
            if (at_edge) {
                placement.height += @intCast(placement.y);
                placement.y = 0;
            }
        },
        .top => {
            placement.anchor = if (tray) .bottom_right else .bottom_left;
            placement.gravity = if (tray) .bottom_left else .bottom_right;
            if (at_edge) {
                placement.height = panel.height - @as(u32, @intCast(placement.y));
            }
        },
        .left => {
            placement.anchor = .top_right;
            placement.gravity = .bottom_right;
            if (at_edge) {
                placement.width = panel.width - @as(u32, @intCast(placement.x));
            }
        },
        .right => {
            placement.anchor = .top_left;
            placement.gravity = .bottom_left;
            if (at_edge) {
                placement.width += @intCast(placement.x);
                placement.x = 0;
            }
        },
    }
    return placement;
}

fn openPopup(self: *Self, parent: *Panel, anchor: render.Rect, now: u64) !void {
    try self.openAnchoredPopup(parent, anchor, null, now);
}

fn openAnchoredPopup(self: *Self, parent: *Panel, anchor: render.Rect, tray_item: ?u32, now: u64) !void {
    if (self.popup != null or self.overlay != null or parent.keyboard != .idle) return;
    const spec = parent.config.popup orelse return;
    const extent = parent.extent orelse return error.LayerNotReady;
    const gutter: PopupGutter = .{ .edge = parent.config.edge, .size = spec.gap orelse 0 };
    const placement = popupPlacement(parent.config.edge, extent, anchor, tray_item != null, spec.gap != null);
    const height = if (tray_item != null) self.trayPopupHeight(parent, spec, 0) else spec.height;
    const config = spec.layer(height);
    const surface = try Window.Surface.create(self.display, gutter.surface(spec.width, height), .{ .layer_popup = .{
        .parent = parent.surface,
        .placement = placement,
        .keyboard = .parent,
        .alpha = gutter.size != 0 or config.hasFrameFinish(),
    } });
    self.requestKeyboard(parent, null, now) catch |err| {
        surface.destroy() catch |close_err| std.log.warn("popup retirement: {t}", .{close_err});
        return err;
    };
    if (parent.keyboard != .requesting) {
        try surface.destroy();
        return;
    }
    self.popup = .{ .parent = parent, .tray_item = tray_item, .anchor = anchor, .panel = .{
        .allocator = self.allocator,
        .config = config,
        .output_len = parent.output_len,
        .tray_rows = if (tray_item != null) 0 else null,
        .popup_gutter = if (gutter.size != 0) gutter else null,
        .surface = surface,
        .renderer = self.renderer,
        .popup_visible = true,
        .clipboard = .{ .base = self.clipboard_base, .session = self.clipboard_base },
    } };
    self.clipboard_base += ClipboardList.capacity;
    parent.popup_visible = true;
    parent.refresh(self.vm);
}

fn paintedTrayAnchor(parent: *const Panel, item: u32) ?render.Rect {
    for (parent.painted.items[0..parent.painted.count]) |hit| {
        if (hit.trayMenu() == item) return hit.bounds;
    }
    return null;
}

fn chooseTrayPopup(self: *Self, parent: *Panel, item: u32, now: u64) !void {
    if (self.popup) |*live| {
        if (live.tray_item == null) return;
        if (live.parent != parent or live.tray_item != item)
            self.next_tray_popup = .{ .surface = parent.surface.surface.stamp, .item = item };
        try self.leaveKeyboard(live.parent, null, now);
        return;
    }
    if (self.overlay != null or parent.keyboard != .idle) return;
    const anchor = paintedTrayAnchor(parent, item) orelse return;
    const feed = self.tray_feed orelse return;
    const watcher = self.tray_watcher orelse return;
    try feed.openMenu(watcher, item);
    errdefer feed.dismissMenu(item);
    if (feed.menuItem() != item) return;
    try self.openAnchoredPopup(parent, anchor, item, now);
    if (self.popup == null) feed.dismissMenu(item);
}

fn openNextTrayPopup(self: *Self, now: u64) void {
    if (self.popup != null or self.overlay != null) return;
    const pending = self.next_tray_popup orelse return;
    self.next_tray_popup = null;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.surface.surface.stamp != pending.surface) continue;
        self.chooseTrayPopup(panel, pending.item, now) catch |err| std.log.info("tray menu not opened: {t}", .{err});
        return;
    };
}

// Measure logical rows once per count change and leave room for the bar itself.
fn trayPopupHeight(self: *Self, parent: *const Panel, spec: Shell.Popup, rows: usize) u32 {
    const requested = spec.menuHeight(self.vm, rows) catch |err| blk: {
        std.log.warn("tray menu height ignored: {t}", .{err});
        break :blk spec.height;
    };
    for (self.display.outputSnapshot()) |entry| {
        const output = entry orelse continue;
        if (!same(output.name, parent.output[0..parent.output_len])) continue;
        const logical = output.logical orelse break;
        const bar = parent.extent orelse break;
        const available = switch (parent.config.edge) {
            .top, .bottom => logical.height -| bar.height -| parent.config.margin -| (spec.gap orelse 0),
            .left, .right => logical.height,
        };
        return @max(1, @min(requested, available));
    }
    return requested;
}

fn turnTrayMenu(self: *Self, live: *Popup) !void {
    const item = live.tray_item orelse return;
    const feed = self.tray_feed orelse return error.TrayMenuUnavailable;
    const parent = live.parent;
    const anchor = paintedTrayAnchor(parent, item) orelse return error.TrayMenuUnavailable;
    if (feed.menuItem() != item or live.panel.surface.closed) return error.TrayMenuUnavailable;
    if (live.depth != 0 and !std.meta.eql(anchor, live.anchor)) return error.TrayMenuUnavailable;
    const spec = parent.config.popup.?;
    var panel = live.active();
    if (panel.surface.closed) return error.TrayMenuUnavailable;
    if (feed.menu()) |menu| {
        if (menu.layout.parent != panel.tray_level) {
            if (live.pending) |pending| {
                if (pending.level != menu.layout.parent or pending.generation >= menu.generation) return error.TrayMenuStale;
                const extent = panel.surface.logical orelse return error.TrayMenuUnavailable;
                if (panel.surface.presents == 0) return error.TrayMenuUnavailable;
                const row = pending.row;
                // Span both parent edges so flipping never stacks the child on
                // top of the row. Grow inward from the tray's side of its bar.
                const bar_width = (parent.extent orelse return error.TrayMenuUnavailable).width;
                const grow_left = 2 * @as(i64, live.anchor.x) + live.anchor.width >= bar_width;
                const placement: Window.PopupPlacement = .{
                    .x = 0,
                    .y = row.y,
                    .width = extent.width,
                    .height = row.height,
                    .anchor = if (grow_left) .top_left else .top_right,
                    .gravity = if (grow_left) .bottom_left else .bottom_right,
                    .constraints = .{ .flip_x = true, .slide_x = true, .slide_y = true },
                };
                const height = self.trayPopupHeight(parent, spec, menu.layout.count);
                const config = spec.layer(height);
                const child = try self.allocator.create(Panel);
                errdefer self.allocator.destroy(child);
                child.* = .{
                    .allocator = self.allocator,
                    .config = config,
                    .output_len = parent.output_len,
                    .surface = try Window.Surface.create(self.display, .{ .width = spec.width, .height = height }, .{
                        .nested_popup = .{ .parent = panel.surface, .placement = placement, .alpha = config.hasFrameFinish() },
                    }),
                    .renderer = self.renderer,
                    .popup_visible = true,
                    .tray_level = menu.layout.parent,
                    .tray_placement = placement,
                    .tray_rows = menu.layout.count,
                };
                panel.pressed = null;
                panel.pointer = null;
                panel.open_submenu = menu.layout.parent;
                panel.surface.invalidate();
                live.children[live.depth] = child;
                live.depth += 1;
                live.pending = null;
                return;
            }
            // Back resolves the previous generation before retiring the child.
            if (live.depth == 0) return error.TrayMenuStale;
            const previous = if (live.depth == 1) &live.panel else live.children[live.depth - 2];
            if (previous.tray_level != menu.layout.parent) return error.TrayMenuStale;
            live.closeChild(self.allocator);
            panel = previous;
            self.refreshPopup();
        } else if (live.pending) |pending| {
            if (menu.generation > pending.generation) live.pending = null;
        }
        const height = if (panel.tray_rows != menu.layout.count)
            self.trayPopupHeight(parent, spec, menu.layout.count)
        else
            panel.config.height;
        if (panel.surface.presents != 0 and panel.surface.logical != null and
            (height != panel.config.height or !std.meta.eql(anchor, live.anchor)))
        {
            const placement = if (live.depth == 0)
                popupPlacement(parent.config.edge, parent.extent orelse return error.LayerNotReady, anchor, true, spec.gap != null)
            else
                panel.tray_placement.?;
            const extent = if (panel.popup_gutter) |gutter| gutter.surface(panel.config.width, height) else Window.Extent{ .width = panel.config.width, .height = height };
            try panel.surface.repositionPopup(extent, placement);
            live.anchor = anchor;
            panel.config.height = height;
            panel.tray_rows = menu.layout.count;
            panel.pressed = null;
        }
    }
}

// An authored scroll changes the viewport, not the authority of its previous hits.
fn scrollViewport(self: *Self, panel: *Panel, keyboard: *Panel, delta: f64, now: u64) void {
    if (keyboard.keyboard != .focused or delta == 0 or clipboardBusy(panel)) return;
    const callback = panel.config.on_scroll orelse return;
    const moved = Shell.onScroll(self.vm, callback, delta) catch |err| {
        std.log.info("surface wheel ignored: {t}", .{err});
        return;
    };
    if (!moved) return;
    panel.pressed = null;
    panel.movePointer(null);
    panel.viewport_unpainted = true;
    keyboard.after_paint = null;
    keyboard.keyboard_deadline = now + 15_000;
    if (panel == keyboard) panel.refresh(self.vm) else self.refreshPopup();
}

fn turnPopup(self: *Self, now: u64) !void {
    const live = if (self.popup) |*value| value else return;
    const parent = live.parent;
    self.turnTrayMenu(live) catch |err| {
        std.log.info("tray menu retired: {t}", .{err});
        self.closePopup();
        parent.after_leave = null;
        try self.leaveKeyboard(parent, null, now);
        return;
    };
    const panel = live.active();
    const surface = panel.surface;
    if (surface.closed) {
        self.closePopup();
        parent.after_leave = null;
        try self.leaveKeyboard(parent, null, now);
        return;
    }
    // Suspended parents retain their frames and only repaint the open-row cue.
    // Discard input so no queued pointer press can replay on return.
    if (live.depth != 0) {
        var suspended = &live.panel;
        for (live.children[0..live.depth]) |child| {
            for (0..64) |_| if (self.display.input.popDeliveryFor(suspended.surface.surface) == null) break;
            switch (try suspended.surface.draw(suspended, paint)) {
                .closed => {
                    self.closePopup();
                    parent.after_leave = null;
                    try self.leaveKeyboard(parent, null, now);
                    return;
                },
                else => {},
            }
            suspended = child;
        }
    }
    if (surface.logical == null and surface.presents != 0) return;
    if (surface.logical) |extent| {
        if (!std.meta.eql(panel.extent, @as(?Window.Extent, extent))) {
            if (panel.popup_gutter) |gutter| {
                const body = gutter.content(extent);
                try surface.setInputRect(@intCast(body.x), @intCast(body.y), .{ .width = body.width, .height = body.height });
            }
            panel.extent = extent;
            self.refreshPopup();
        }
    }
    for (0..64) |_| {
        const event = self.display.input.popDeliveryFor(surface.surface) orelse break;
        if (event != .input) continue;
        switch (event.input.value) {
            .pointer_enter => |ent| panel.movePointer(.{ ent.at.x.toDouble(), ent.at.y.toDouble() }),
            .motion => |motion| panel.movePointer(.{ motion.at.x.toDouble(), motion.at.y.toDouble() }),
            .pointer_leave => {
                panel.pressed = null;
                panel.movePointer(null);
            },
            .axis => |axis| if (axis.axis == .vertical_scroll) self.scrollViewport(panel, parent, axis.value.toDouble(), now),
            .button => |button| {
                if (button.code != 272 or parent.keyboard != .focused or panel.viewport_unpainted or clipboardBusy(panel)) continue;
                const hit = panel.painted.hitAt(button.at.x.toDouble(), button.at.y.toDouble());
                if (button.pressed) {
                    panel.pressed = hit;
                    continue;
                }
                const prior = panel.pressed;
                panel.pressed = null;
                if (hit == null or prior == null or !std.meta.eql(hit.?, prior.?)) continue;
                const target = hit.?.target;
                if (!currentAction(&panel.view, target) or target == .keyboard_capture) continue;
                if (target == .search_caret) {
                    self.placeSearchCaret(panel, parent, hit.?, button.at.x.toDouble(), now);
                    continue;
                }
                if (target == .clipboard_caret) {
                    self.placeDraftCaret(panel, parent, hit.?, button.at.x.toDouble(), now);
                    continue;
                }
                if (target == .tray_navigate) {
                    self.sendAction(panel, target, now);
                    parent.keyboard_deadline = now + 15_000;
                } else if (!self.activateClipboard(panel, parent, target, now, now))
                    try self.leaveKeyboard(parent, if (target == .popup_toggle) null else target, now);
            },
            else => {},
        }
    }
    self.advanceSearchPaste(now);
    switch (try surface.draw(panel, paint)) {
        .closed => {
            self.closePopup();
            parent.after_leave = null;
            try self.leaveKeyboard(parent, null, now);
        },
        .presented => {
            try self.afterPresent(panel, parent, now);
        },
        else => {},
    }
}

fn placeDraftCaret(self: *Self, panel: *Panel, owner: *Panel, hit: Hit, x: f64, now: u64) void {
    const field = hit.field orelse return;
    const clip = if (panel.clipboard) |*state| state else return;
    const draft = clip.draft orelse return;
    if (clip.status != .draft_ready or field.revision != draft.revision or field.scale != panel.scale) return;
    const dimensions = panel.extent orelse return;
    const inspected = draft.view(dimensions.width, dimensions.height);
    const line = for (inspected.lines[0..inspected.len]) |*candidate| {
        if (candidate.number == hit.target.clipboard_caret) break candidate;
    } else return;
    const painter = panel.painters[@backingInt(field.font)] orelse return;
    const cache = panel.field_cache orelse return;
    // zig-audit: acknowledge discard
    // reason: Hit uses the exact line just prepared in the shared cache.
    _ = cache.prepare(painter, line.slice()) catch return;
    const scale = @as(f32, @floatFromInt(field.scale)) / 120;
    const position = @as(f32, @floatCast(x - @as(f64, @floatFromInt(hit.bounds.x)))) - field.origin;
    const stop = cache.hit(position * scale) catch return;
    const source = line.source(stop.byte) orelse return;
    draft.click(source) catch return;
    self.display.input.cancelActiveRepeat();
    owner.keyboard_deadline = now + draft_idle_ms;
    self.refreshTransient(panel);
}

fn searchDestination(view: *const Panel) SearchPaste.Destination {
    return .{ .surface = view.surface.surface.stamp, .revision = view.search.revision };
}

/// Wake the resident only while the bounded clipboard reader is live.
pub fn searchPasteFd(self: *const Self) i32 {
    const paste = if (self.paste) |*value| value else return -1;
    const interest = paste.interest() orelse return -1;
    return interest.poll.fd;
}

fn advanceSearchPaste(self: *Self, now: u64) void {
    const paste = if (self.paste) |*value| value else return;
    const live = self.activeTransient() orelse {
        paste.cancel();
        return;
    };
    if (live.keyboard.keyboard != .focused or !live.view.search_active or clipboardBusy(live.view)) {
        paste.cancel();
        return;
    }
    if (paste.advance(searchDestination(live.view), &live.view.search, now) catch |err| failed: {
        std.log.info("search paste refused: {t}", .{err});
        break :failed false;
    }) self.refreshTransient(live.view);
}

fn placeSearchCaret(self: *Self, view: *Panel, owner: *Panel, hit: Hit, x: f64, now: u64) void {
    const field = hit.field orelse return;
    if (!view.search_active or view.search.revision != field.revision or view.scale != field.scale) return;
    const painter = view.painters[@backingInt(field.font)] orelse return;
    const cache = view.field_cache orelse return;
    // zig-audit: acknowledge discard
    // reason: Hit tests the exact painted source at the checked revision.
    _ = cache.prepare(painter, view.search.text()) catch return;
    const scale = @as(f32, @floatFromInt(field.scale)) / 120;
    const position = @as(f32, @floatCast(x - @as(f64, @floatFromInt(hit.bounds.x)))) - field.origin;
    const stop = cache.hit(position * scale) catch return;
    view.search.jump(stop.byte, false) catch return;
    owner.after_paint = null;
    owner.keyboard_deadline = now + 15_000;
    self.display.input.cancelActiveRepeat();
    self.refreshTransient(view);
}

fn afterPresent(self: *Self, view: *Panel, keyboard: *Panel, now: u64) !void {
    view.painted = view.staged;
    view.viewport_unpainted = false;
    view.painted_preview = view.view.clipboard_preview;
    const pending = keyboard.after_paint orelse return;
    if (view.awaitsPaintedPreview(pending.action)) return;
    keyboard.after_paint = null;
    if (keyboard.keyboard != .focused or !view.painted.contains(pending.action) or
        !currentAction(&view.view, pending.action)) return;
    if (!self.activateClipboard(view, keyboard, pending.action, pending.at, now))
        try self.leaveKeyboard(keyboard, pending.action, now);
}

fn keyboardLeft(self: *Self, panel: *Panel, now: u64) !void {
    const target = if (panel.keyboard == .releasing) panel.after_leave else null;
    if (panel.keyboard == .focused or panel.keyboard == .requesting) try panel.surface.setLayerKeyboard(false);
    panel.keyboard = .idle;
    panel.keyboard_mode = null;
    panel.after_leave = null;
    panel.after_paint = null;
    panel.keyboard_deadline = null;
    if (self.popupPanel(panel)) |child| {
        if (!child.surface.closed) if (target) |action| self.sendAction(child, action, now);
        self.closePopup();
        return;
    }
    if (panel.standalone) {
        if (target) |action| self.sendAction(panel, action, now);
        self.overlay.?.retire = true;
        return;
    }
    panel.refresh(self.vm);
    // Delivery after the compositor's actual leave keeps focus IPC out of
    // the exclusive-layer interval, and checks the latest desktop snapshot.
    if (target) |action| {
        // Launch was validated against the painted search result before requesting
        // leave. That view can disappear during handoff; the catalogue still verifies the ID.
        if (action == .app_launch) {
            if (self.launch_app == null) self.launch_app = action.app_launch;
        } else self.sendAction(panel, action, now);
    }
}

fn turnPanel(self: *Self, panel: *Panel, now: u64) !void {
    const surface = panel.surface;
    if (surface.closed) return error.LayerClosed;
    if (panel.keyboard_deadline) |end| if (now >= end) {
        if (panel.keyboard == .releasing) {
            panel.keyboard = .idle;
            panel.keyboard_mode = null;
            panel.after_leave = null;
            panel.after_paint = null;
            panel.keyboard_deadline = null;
            if (panel.standalone) {
                self.overlay.?.retire = true;
                return;
            }
            if (self.popupPanel(panel) != null) self.closePopup() else panel.refresh(self.vm);
        } else try self.leaveKeyboard(panel, null, now);
    };
    for (0..64) |_| {
        const event = self.display.input.popDeliveryFor(surface.surface) orelse break;
        if (event != .input or self.staging) continue;
        switch (event.input.value) {
            .keyboard_enter => if (panel.keyboard == .requesting) {
                panel.keyboard = .focused;
                panel.keyboard_deadline = now + 15000;
                if (self.popupPanel(panel) != null) self.refreshPopup() else panel.refresh(self.vm);
            },
            .keyboard_leave => if (panel.keyboard != .idle) {
                try self.keyboardLeft(panel, now);
                if (panel.standalone) return;
            },
            .key => |key| {
                if (panel.keyboard != .focused) continue;
                const view = self.popupPanel(panel) orelse panel;
                if (key.pressed and !key.repeated) self.display.input.cancelActiveRepeat();
                if (clipboardBusy(view)) {
                    self.display.input.cancelActiveRepeat();
                    continue;
                }
                const in_draft = if (view.clipboard) |clip| clip.draft != null else false;
                const policy: Shell.Repeat = if (in_draft) .text else view.config.key_repeat;
                const repeatable = admitsRepeat(policy, key);
                if (key.repeated and !repeatable) {
                    self.display.input.cancelActiveRepeat();
                    continue;
                }
                const input = if (key.pressed and (panel.keyboard_mode != null or view != panel or panel.standalone or policy == .text)) key.utf8() else "";
                // A popup may recognize a modifier chord on press, but decide
                // to release its lease only after the chord's key has gone up.
                const shortcut_press = key.pressed and (view != panel or panel.standalone) and key.modifiers.logo;
                if (view.clipboard) |clip| if (clip.draft != null) {
                    if (key.compose_consumed and input.len == 0) continue;
                    var key_name: [64]u8 = undefined;
                    self.draftKey(view, panel, .{
                        .name = @TypeOf(self.display.input).keyName(key.symbol, &key_name) orelse "",
                        .text = input,
                        .pressed = key.pressed,
                        .shift = key.modifiers.shift,
                        .control = key.modifiers.control,
                        .alt = key.modifiers.alt,
                        .logo = key.modifiers.logo,
                    }, now);
                    if (key.pressed and !key.repeated and repeatable and clip.status == .draft_ready)
                        try self.armRepeat(event.input, now);
                    continue;
                };
                var storage: [64]u8 = undefined;
                const name = @TypeOf(self.display.input).keyName(key.symbol, &storage) orelse if (input.len != 0) "" else continue;
                const authored: Shell.Key = .{
                    .name = name,
                    .text = input,
                    .pressed = key.pressed,
                    .repeated = key.repeated,
                    .shift = key.modifiers.shift,
                    .control = key.modifiers.control,
                    .alt = key.modifiers.alt,
                    .logo = key.modifiers.logo,
                };
                if (view.search_active and (!key.compose_consumed or input.len != 0)) {
                    const edit = view.search.input(authored);
                    if (edit == .handled) {
                        self.display.input.cancelActiveRepeat();
                        continue;
                    }
                    if (edit != .none) {
                        panel.after_paint = null;
                        panel.keyboard_deadline = now + 15_000;
                        if (edit == .paste) {
                            if (self.paste) |*paste| paste.begin(searchDestination(view), panel.surface.surface.stamp, now) catch |err|
                                std.log.info("search paste refused: {t}", .{err});
                        } else {
                            view.refresh(self.vm);
                            if (!key.repeated and repeatable) try self.armRepeat(event.input, now);
                        }
                        continue;
                    }
                }
                if ((key.pressed or key.compose_consumed) and !repeatable and input.len == 0 and !shortcut_press) continue;
                const handler = view.config.on_key orelse continue;
                panel.keyboard_deadline = now + 15000;
                const effect = Shell.onKey(self.vm, handler, authored) catch |err| {
                    std.log.warn("Lua layer key rejected: {t} {s}", .{ err, self.vm.vm.lastDiagnostic() });
                    try self.leaveKeyboard(panel, null, now);
                    continue;
                };
                if (key.repeated and effect == .none) {
                    // Stop repeating once the authored view has no more work.
                    self.display.input.cancelActiveRepeat();
                    continue;
                }
                switch (effect) {
                    .none => {},
                    .redraw, .clear_field => {
                        if (effect == .clear_field) view.search.clear();
                        if (panel.after_paint) |pending| if (pending.action == .clipboard_restore) {
                            panel.after_paint = null;
                        };
                        view.refresh(self.vm);
                        if (key.pressed and !key.repeated and repeatable)
                            try self.armRepeat(event.input, now);
                    },
                    .leave => try self.leaveKeyboard(panel, null, now),
                    .activate => |target| {
                        if (view.viewport_unpainted) continue;
                        if (target == .keyboard_capture or target == .popup_toggle or target == .surface_toggle or !currentAction(&view.view, target)) continue;
                        if (view.painted.contains(target) and !view.awaitsPaintedPreview(target)) {
                            if (target == .tray_navigate) {
                                self.sendAction(view, target, now);
                                continue;
                            }
                            if (!self.activateClipboard(view, panel, target, now, now))
                                try self.leaveKeyboard(panel, target, now);
                        } else if (target == .app_launch or target == .clipboard_restore) {
                            // Fast Enter waits for the matching result to actually be presented.
                            panel.after_paint = .{ .action = target, .at = now };
                        }
                    },
                }
            },
            .pointer_enter => |ent| panel.movePointer(.{ ent.at.x.toDouble(), ent.at.y.toDouble() }),
            .motion => |motion| panel.movePointer(.{ motion.at.x.toDouble(), motion.at.y.toDouble() }),
            .pointer_leave => {
                panel.pressed = null;
                panel.right_pressed = false;
                panel.secondary_pressed = null;
                panel.movePointer(null);
            },
            .axis => |axis| if (axis.axis == .vertical_scroll) self.scrollViewport(panel, panel, axis.value.toDouble(), now),
            .button => |button| {
                if (panel.viewport_unpainted) continue;
                if (button.code == 273 and (panel.config.on_key != null or panel.config.popup != null)) {
                    const hit = panel.painted.hitAt(button.at.x.toDouble(), button.at.y.toDouble());
                    if (button.pressed) {
                        panel.secondary_pressed = if (hit) |target| if (target.trayMenu() != null) target else null else null;
                        if (panel.secondary_pressed != null) continue;
                    } else if (panel.secondary_pressed) |prior| {
                        panel.secondary_pressed = null;
                        if (hit != null and std.meta.eql(prior, hit.?)) {
                            self.chooseTrayPopup(panel, prior.trayMenu().?, now) catch |err|
                                std.log.info("tray menu not opened: {t}", .{err});
                        }
                        continue;
                    }
                    const inside = if (panel.extent) |extent| hitContains(
                        .{ .x = 0, .y = 0, .width = extent.width, .height = extent.height },
                        button.at.x.toDouble(),
                        button.at.y.toDouble(),
                    ) else false;
                    if (button.pressed) {
                        panel.right_pressed = inside;
                    } else {
                        const pressed_inside = panel.right_pressed;
                        panel.right_pressed = false;
                        if (inside and pressed_inside) {
                            if (panel.keyboard == .idle) try self.requestKeyboard(panel, null, now) else try self.leaveKeyboard(panel, null, now);
                        }
                    }
                    continue;
                }
                if (button.code != 272) continue;
                const hit = panel.painted.hitAt(button.at.x.toDouble(), button.at.y.toDouble());
                if (button.pressed) {
                    panel.pressed = hit;
                    continue;
                }
                const pressed = panel.pressed;
                panel.pressed = null;
                if (self.popup) |*live| if (live.tray_item != null) {
                    if (hit == null or hit.?.target != .tray_menu or !std.meta.eql(hit, pressed)) {
                        try self.leaveKeyboard(live.parent, null, now);
                        continue;
                    }
                };
                if (hit == null or pressed == null or !std.meta.eql(hit.?, pressed.?)) continue;
                const target = hit.?.target;
                if (!currentAction(&panel.view, target)) continue;
                if (clipboardBusy(panel)) continue;
                if (self.popupPanel(panel)) |child| if (clipboardBusy(child)) continue;
                if (target == .tray_menu and panel.config.popup != null) {
                    self.chooseTrayPopup(panel, target.tray_menu, now) catch |err|
                        std.log.info("tray menu not opened: {t}", .{err});
                } else if (target == .surface_toggle) {
                    self.toggleInvocation(.{
                        .name = target.surface_toggle.name,
                        .launcher = self.fromLauncher(panel, hit.?),
                    }, now) catch |err| std.log.warn("surface toggle refused: {t}", .{err});
                } else if (target == .search_caret) {
                    if (panel.standalone and panel.keyboard == .focused)
                        self.placeSearchCaret(panel, panel, hit.?, button.at.x.toDouble(), now);
                } else if (target == .clipboard_caret) {
                    if (panel.standalone and panel.keyboard == .focused)
                        self.placeDraftCaret(panel, panel, hit.?, button.at.x.toDouble(), now);
                } else if (panel.standalone and panel.keyboard == .focused and self.activateClipboard(panel, panel, target, now, now)) {
                    continue;
                } else if (target == .popup_toggle) {
                    if (self.popupPanel(panel) != null) {
                        try self.leaveKeyboard(panel, null, now);
                    } else self.openPopup(panel, hit.?.bounds, now) catch |err| {
                        std.log.warn("anchored popup unavailable: {t}", .{err});
                    };
                } else if (target == .keyboard_capture) {
                    if (panel.config.on_key != null and panel.keyboard == .idle) {
                        try self.requestKeyboard(panel, target.keyboard_capture, now);
                    }
                } else if (panel.keyboard == .focused) {
                    if (self.popupPanel(panel) != null) {
                        try self.leaveKeyboard(panel, null, now);
                    } else try self.leaveKeyboard(panel, target, now);
                } else if (panel.keyboard == .idle) self.sendAction(panel, target, now);
            },
            else => {},
        }
    }
    // Deliver completed reads after input has invalidated stale destinations,
    // but before drawing. Otherwise no display event may wake the next paint.
    if (panel.standalone) self.advanceSearchPaste(now);
    switch (try surface.draw(panel, paint)) {
        .closed => return error.LayerClosed,
        .presented => {
            if (self.popupPanel(panel) == null) {
                try self.afterPresent(panel, panel, now);
            } else panel.painted = panel.staged;
        },
        else => {},
    }
}

fn rgb(value: u32) render.Rgb {
    return .{ .red = @truncate(value >> 16), .green = @truncate(value >> 8), .blue = @truncate(value) };
}

const Pixels = struct { bytes: []const u8, width: u32, height: u32 };

fn drawIcon(canvas: render.Canvas, content: render.Rect, icon: Pixels) !void {
    const source = try render.PixelView.init(icon.bytes, .{
        .extent = .{ .width = icon.width, .height = icon.height },
        .stride_bytes = @as(usize, icon.width) * 4,
        .max_bytes = icon.bytes.len,
        .format = .rgba8,
    });
    const box_width: f64 = @floatFromInt(content.width);
    const box_height: f64 = @floatFromInt(content.height);
    const image_width: f64 = @floatFromInt(icon.width);
    const image_height: f64 = @floatFromInt(icon.height);
    const scale = @min(box_width / image_width, box_height / image_height);
    const width = image_width * scale;
    const height = image_height * scale;
    try canvas.drawImage(source, .{
        .destination = .{ .x = (box_width - width) / 2, .y = (box_height - height) / 2, .width = width, .height = height },
        .filter = .linear,
    });
}

const ellipsis = "…";

fn ellipsize(painter: *ui.Painter, text: []const u8, available: f32, out: []u8) ![]const u8 {
    if (try painter.width(text) <= available) return text;
    if (try painter.width(ellipsis) > available) return "";
    var ends: [Shell.text_capacity]usize = undefined;
    var count: usize = 0;
    var clusters = try grapheme.Iterator.init(text);
    while (clusters.next()) |cluster| {
        if (cluster.end >= text.len) break;
        ends[count] = cluster.end;
        count += 1;
    }
    // Bound shaping work even for unbroken captions. Measure the candidate
    // with the suffix included: joining/kerning can change when it is appended.
    var left: usize = 0;
    var right = count;
    while (left < right) {
        const mid = left + (right - left + 1) / 2;
        const end = ends[mid - 1];
        @memcpy(out[0..end], text[0..end]);
        @memcpy(out[end..][0..ellipsis.len], ellipsis);
        if (try painter.width(out[0 .. end + ellipsis.len]) <= available) left = mid else right = mid - 1;
    }
    const end = if (left == 0) 0 else ends[left - 1];
    @memcpy(out[0..end], text[0..end]);
    @memcpy(out[end..][0..ellipsis.len], ellipsis);
    return out[0 .. end + ellipsis.len];
}

const EditableLine = struct {
    bytes: []const u8,
    caret_byte: ?u32,
    selection: ?[2]u32,
    selected_break: bool = false,
    placeholder: []const u8 = "",
};

fn paintEditableLine(panel: *Panel, inner: render.Canvas, painter: *ui.Painter, line: EditableLine, node: Shell.Node, y: f32, scroll: *f32) !?f32 {
    const cache = try panel.editableCache();
    const prepared = cache.prepare(painter, line.bytes) catch |err| {
        if (!ui.field_line.isLayoutRefusal(err)) return err;
        // Unsupported visual layout remains display-only; don't guess a click offset.
        try painter.drawPixelAligned(inner, line.bytes, rgb(node.color), 0, y);
        return null;
    };
    const width: f32 = @floatFromInt(inner.bounds.width);
    const height: f32 = @floatFromInt(inner.bounds.height);
    var origin: f32 = 0;
    var caret_x: ?f32 = null;
    if (line.caret_byte) |at| {
        const stop = try prepared.caret(try cache.displayOffset(at), .downstream);
        const caret = painter.logicalPosition(stop.x);
        scroll.* = ui.field_line.reveal(painter.logicalPosition(try prepared.width()), caret, @max(0, width - 1), scroll.*);
        origin = -scroll.*;
        caret_x = @min(@max(0, width - 1), caret + origin);
    }
    const line_height = @min(height - y, painter.lineHeight());
    const selection_fill = rgb(node.selection_fill orelse 0x344d72);
    if (line.selection) |span| {
        // Wattle resolves potentially disjoint visual spans from the shaped
        // line, not from logical byte widths or the click target.
        var intervals: [Shell.text_capacity]visual.Interval = undefined;
        for (try prepared.selection(try cache.displayOffset(span[0]), try cache.displayOffset(span[1]), &intervals)) |piece| {
            const left = painter.logicalPosition(piece.left);
            const right = painter.logicalPosition(piece.right);
            try inner.fillFractionalRect(.{ .x = origin + left, .y = y, .width = right - left, .height = line_height }, selection_fill);
        }
    }
    if (line.selected_break) {
        const advance = painter.logicalPosition(try prepared.width());
        try inner.fillFractionalRect(.{ .x = origin + advance, .y = y, .width = try painter.width(" "), .height = line_height }, selection_fill);
    }
    if (line.bytes.len == 0 and line.placeholder.len != 0) {
        const inset: f32 = if (caret_x != null) 3 else 0;
        try painter.drawPixelAligned(inner, line.placeholder, rgb(node.color), inset, y);
    } else try painter.drawVisualPixelAligned(inner, prepared, rgb(node.color), origin, y);
    if (caret_x) |x| {
        try inner.fillFractionalRect(.{ .x = x, .y = y, .width = 1, .height = line_height }, rgb(0x82beff));
    }
    return origin;
}

fn paintDraftLine(panel: *Panel, inner: render.Canvas, painter: *ui.Painter, line: *const ClipboardEditor.View.Line, node: Shell.Node, y: f32, revision: u64) !void {
    if (line.caret_byte != null) {
        const start = line.source(0);
        if (panel.field_start != start) panel.field_scroll = 0;
        panel.field_start = start;
    }
    const origin = (try paintEditableLine(panel, inner, painter, .{
        .bytes = line.slice(),
        .caret_byte = line.caret_byte,
        .selection = line.selection,
        .selected_break = line.selected_break,
    }, node, y, &panel.field_scroll)) orelse return;
    panel.staged.append(.{
        .bounds = inner.bounds,
        .target = .{ .clipboard_caret = line.number },
        .field = .{ .revision = revision, .origin = origin, .font = node.font, .scale = panel.scale },
    });
}

fn paint(self: *Panel, frame: Window.Frame) !void {
    if (self.scale != frame.scale) {
        self.resetPainters();
        self.scale = frame.scale;
    }
    const pixels = std.mem.sliceAsBytes(frame.pixels);
    const target = try render.Target.init(pixels, .{ .width_px = frame.layout.extent.width, .height_px = frame.layout.extent.height, .stride_bytes = frame.layout.stride, .max_bytes = pixels.len });
    const logical: render.Extent = .{ .width = frame.logical.width, .height = frame.logical.height };
    // An alpha surface owns the whole configured viewport, including the
    // last fractional-scale pixel. This also covers square bordered layers.
    const finish_frame = self.config.hasFrameFinish();
    const viewport: render.Viewport = if (finish_frame or self.popup_gutter != null) .{
        .logical = logical,
        .physical = .{ .x = 0, .y = 0, .width = target.width_px, .height = target.height_px },
    } else try render.Viewport.fit(target, logical);
    const pass = try self.renderer.begin(target, viewport);
    var painting = true;
    errdefer if (painting) pass.abort() catch |err| std.log.warn("layer paint retirement: {t}", .{err});
    try pass.clear(rgb(0x10131e));
    const canvas = try pass.canvas();
    self.staged.count = 0;
    const draft = if (self.clipboard) |clip| clip.draft else null;
    const projected = if (draft) |editor| editor.view(frame.logical.width, frame.logical.height) else null;
    const content_rect = if (self.popup_gutter) |gutter| gutter.content(frame.logical) else render.Rect{
        .x = 0,
        .y = 0,
        .width = frame.logical.width,
        .height = frame.logical.height,
    };
    for (self.view.nodes[0..self.view.count]) |node| {
        if (node.x + node.width > content_rect.width or node.y + node.height > content_rect.height) continue;
        const rect: render.Rect = .{
            .x = content_rect.x + @as(i32, @intCast(node.x)),
            .y = content_rect.y + @as(i32, @intCast(node.y)),
            .width = node.width,
            .height = node.height,
        };
        const child = try canvas.child(rect);
        const hovered = node.action != null and if (self.pointer) |at| hitContains(rect, at[0], at[1]) else false;
        const expanded = if (node.action) |action| action == .tray_navigate and
            action.tray_navigate.direction == .child and self.open_submenu == action.tray_navigate.direction.child else false;
        const background = if (expanded) node.expanded_fill orelse node.fill else if (hovered) node.hover orelse node.fill else node.fill;
        if (background) |fill| try child.roundedRect(
            render.FractionalRect.fromRect(.{ .x = 0, .y = 0, .width = node.width, .height = node.height }),
            .{ .radius = @floatFromInt(@min(node.radius, @min(node.width, node.height) / 2)), .corner_style = node.corner_style, .color = rgb(fill), .opacity = node.fill_opacity },
        );
        const content: render.Rect = if (node.padding) |pad| .{
            .x = @intCast(pad[3]),
            .y = @intCast(pad[0]),
            .width = node.width - pad[3] - pad[1],
            .height = node.height - pad[0] - pad[2],
        } else .{ .x = 0, .y = 0, .width = node.width, .height = node.height };
        // The inner canvas clips content, not the background or painted hit area.
        const field = if (node.action) |action| action == .clipboard_caret or action == .search_caret else false;
        const inner = if (node.padding != null and (node.image != null or node.len != 0 or field)) try child.child(content) else child;
        if (node.image) |handle| {
            const icon: ?Pixels = switch (handle) {
                .control => |name| control: {
                    const side = @min(content.width, content.height);
                    const wanted: i32 = @intCast((@as(u64, side) * frame.scale + 60) / 120);
                    var raster = Shell.control_icon_sizes[0];
                    for (Shell.control_icon_sizes[1..]) |size| {
                        if (@abs(@as(i32, size) - wanted) < @abs(@as(i32, raster) - wanted)) raster = size;
                    }
                    const pixels_ = try Shell.ControlIcons.view(name, raster);
                    try inner.drawMask(pixels_, .{
                        .destination = render.FractionalRect.fromRect(.{
                            .x = @intCast((content.width - side) / 2),
                            .y = @intCast((content.height - side) / 2),
                            .width = side,
                            .height = side,
                        }),
                        .filter = .linear,
                    }, rgb(node.color));
                    break :control null;
                },
                .tray => |id| tray_pixels: {
                    const snapshot = self.tray_snapshot orelse break :tray_pixels null;
                    const entry = snapshot.find(id) orelse break :tray_pixels null;
                    const bytes = entry.pixels orelse break :tray_pixels null;
                    break :tray_pixels .{ .bytes = bytes, .width = entry.width, .height = entry.height };
                },
                .clipboard => |id| clipboard_pixels: {
                    const current = if (self.visible_image) |*value| value else break :clipboard_pixels null;
                    if (current.handle != id) break :clipboard_pixels null;
                    break :clipboard_pixels .{ .bytes = current.raster.pixels, .width = current.raster.size.width, .height = current.raster.size.height };
                },
                .app => |id| app_pixels: {
                    const cache = self.app_icons orelse break :app_pixels null;
                    const image = cache.image(id) orelse break :app_pixels null;
                    break :app_pixels .{ .bytes = image.pixels, .width = image.width, .height = image.height };
                },
            };
            if (icon) |source| try drawIcon(inner, content, source);
        }
        if (node.len > 0 or field) {
            var label: []const u8 = node.bytes[0..node.len];
            const slot = &self.painters[@backingInt(node.font)];
            if (slot.* == null) {
                const scale = @as(f32, @floatFromInt(frame.scale)) / 120;
                const monospace = node.font == .monospace;
                const path = if (monospace) self.config.monospace_font else null;
                if (path) |file| {
                    slot.* = ui.Painter.initPath(self.allocator, self.renderer, .{
                        .font_size = 14,
                        .scale = scale,
                        .primary = file,
                    }) catch |err| blk: {
                        std.log.warn("shell monospace font unavailable; using bundled face: {t}", .{err});
                        break :blk null;
                    };
                }
                if (slot.* == null) slot.* = try ui.Painter.init(self.allocator, self.renderer, .{
                    .font_size = 14,
                    .scale = scale,
                    .primary = if (monospace) mono_font else null,
                });
            }
            const painter = slot.*.?;
            const legacy_inset: f32 = if (node.padding == null) 4 else 0;
            const width: f32 = @floatFromInt(content.width);
            const height: f32 = @floatFromInt(content.height);
            const y = @max(0, (height - painter.lineHeight()) / 2);
            if (field and node.action.? == .search_caret) {
                const search = &self.search_frame;
                const bytes = search.text();
                const selected = try search.editor.selected(bytes);
                if (try paintEditableLine(self, inner, painter, .{
                    .bytes = bytes,
                    .caret_byte = if (self.search_focused) @intCast(search.editor.cursor) else null,
                    .selection = if (self.search_focused) if (selected) |range| .{ @intCast(range.start), @intCast(range.end) } else null else null,
                    .placeholder = label,
                }, node, y, &self.search_scroll)) |origin| {
                    self.staged.append(.{
                        .bounds = rect,
                        .target = .search_caret,
                        .field = .{ .revision = search.revision, .origin = origin + @as(f32, @floatFromInt(inner.bounds.x - rect.x)), .font = node.font, .scale = self.scale },
                    });
                }
                continue;
            }
            if (field) {
                const view = if (projected) |*value| value else continue;
                const line = for (view.lines[0..view.len]) |*row| {
                    if (row.number == node.action.?.clipboard_caret and same(row.slice(), label)) break row;
                } else continue;
                try paintDraftLine(self, inner, painter, line, node, y, draft.?.revision);
                continue;
            }
            var shortened: [Shell.text_capacity + ellipsis.len]u8 = undefined;
            if (node.overflow == .ellipsis)
                label = try ellipsize(painter, label, width - 2 * legacy_inset, &shortened);
            const x: f32 = switch (node.text_align) {
                .left => legacy_inset,
                .center => @max(legacy_inset, (width - try painter.width(label)) / 2),
                .right => @max(legacy_inset, width - try painter.width(label) - legacy_inset),
            };
            try painter.drawPixelAligned(inner, label, rgb(node.color), x, y);
        }
        if (node.action) |intent| self.staged.append(.{ .bounds = rect, .target = intent, .secondary_menu = node.secondary_menu });
    }
    try pass.end();
    painting = false;
    const body_viewport: render.Viewport = if (self.popup_gutter != null) blk: {
        const extent: render.Extent = .{ .width = target.width_px, .height = target.height_px };
        const geometry = try render.Geometry.root(extent, viewport);
        const body = (try geometry.project(extent, render.FractionalRect.fromRect(content_rect))) orelse return error.InvalidGeometry;
        PopupGutter.finish(frame, body, !finish_frame);
        break :blk .{ .logical = .{ .width = content_rect.width, .height = content_rect.height }, .physical = body };
    } else viewport;
    if (finish_frame) try target.finishRoundedRegion(body_viewport, @floatFromInt(self.config.radius), self.config.corner_style, if (self.config.border) |border|
        .{ .width = @floatFromInt(border.width), .color = rgb(border.color) }
    else
        null);
}

test "painted task targets include only their actual logical geometry" {
    var hits: Hits = .{};
    hits.add(.{ .x = 10, .y = 4, .width = 16, .height = 10 }, .{ .focus = .{ .kind = .workspace, .id = 4 } });
    try std.testing.expectEqual(@as(?Shell.Action, .{ .focus = .{ .kind = .workspace, .id = 4 } }), hits.at(10, 4));
    try std.testing.expect(hits.at(26, 4) == null and hits.at(12, 14) == null);
}

test "a target removed before keyboard leave acknowledgement cannot be dispatched" {
    const t = std.testing;
    const selected: Snowman.Target = .{ .kind = .workspace, .id = 4 };
    var painted: Hits = .{};
    painted.add(.{ .x = 0, .y = 0, .width = 44, .height = 40 }, .{ .focus = selected });
    var desktop: Snowman.Snapshot = .{ .workspace_count = 1 };
    desktop.workspaces[0] = .{ .id = 4, .occupied = true };
    try t.expect(eligibleFocus(&painted, &desktop, selected));
    desktop.workspaces[0] = .{ .id = 5, .occupied = false };
    try t.expect(!eligibleFocus(&painted, &desktop, selected));
    try t.expect(!eligibleFocus(&painted, &desktop, .{ .kind = .workspace, .id = 5 }));
}

test "launcher placement uses logical geometry and clamps at the output edges" {
    const t = std.testing;
    const bar: Shell.Layer = .{ .edge = .bottom, .fill_width = true, .margin = 8, .view = undefined };
    const overlay: Shell.Layer = .{ .width = 360, .height = 302, .view = undefined };
    const panel: Window.Extent = .{ .width = 1264, .height = 45 };
    const output: Window.Extent = .{ .width = 1280, .height = 720 };
    const button: render.Rect = .{ .x = 8, .y = 8, .width = 104, .height = 28 };
    const left = launcherOffset(bar, panel, button, overlay, output, 8, .button).?;
    try t.expectEqual(16, left.x);
    try t.expectEqual(357, left.y);
    var right_button = button;
    right_button.x = 1150;
    try t.expectEqual(920, launcherOffset(bar, panel, right_button, overlay, output, 8, .button).?.x);
    const start = launcherOffset(bar, panel, button, overlay, output, 8, .start).?;
    const end = launcherOffset(bar, panel, right_button, overlay, output, 8, .end).?;
    try t.expectEqual(@as(i32, 8), start.x);
    try t.expectEqual(@as(i32, 912), end.x);
    try t.expectEqual(left.y, start.y);
    try t.expectEqual(left.y, end.y);
    try t.expect(launcherOffset(bar, .{ .width = 1000, .height = 45 }, button, overlay, output, 8, .start) == null);

    const side: Shell.Layer = .{ .edge = .left, .fill_height = true, .margin = 8, .view = undefined };
    const side_panel: Window.Extent = .{ .width = 45, .height = 704 };
    const bottom = launcherOffset(side, side_panel, .{ .x = 4, .y = 600, .width = 28, .height = 28 }, overlay, output, 8, .end).?;
    try t.expectEqual(@as(i32, 61), bottom.x);
    try t.expectEqual(@as(i32, 410), bottom.y);
}

test "view reload preserves only identical mounted roles" {
    const before: Shell.Layer = .{ .view = undefined, .fill_width = true, .margin = 3, .reserve_gap = 3, .radius = 14 };
    var after = before;
    after.radius = 12;
    after.corner_style = .continuous;
    try std.testing.expect(sameRole(before, after));

    after.reserve_gap += 1;
    try std.testing.expect(!sameRole(before, after));
    after = before;
    after.radius = 0;
    try std.testing.expect(!sameRole(before, after));
}

test "root popup touches the bar while its interactive content leaves a gap" {
    const t = std.testing;
    const panel: Window.Extent = .{ .width = 120, .height = 40 };
    const button: render.Rect = .{ .x = 12, .y = 8, .width = 24, .height = 22 };
    const bottom = popupPlacement(.bottom, panel, button, true, true);
    try t.expectEqual(@as(i32, 12), bottom.x);
    try t.expectEqual(@as(i32, 0), bottom.y);
    try t.expectEqual(@as(u32, 24), bottom.width);
    try t.expectEqual(@as(i32, 0), bottom.offset.y);

    const gutter: PopupGutter = .{ .edge = .bottom, .size = 4 };
    const surface = gutter.surface(260, 71);
    try t.expectEqual(Window.Extent{ .width = 260, .height = 75 }, surface);
    try t.expectEqual(render.Rect{ .x = 0, .y = 0, .width = 260, .height = 71 }, gutter.content(surface));

    const legacy = popupPlacement(.bottom, panel, button, true, false);
    try t.expectEqual(button.y, legacy.y);
}

test "the preview face advances one cell for letters, whitespace and punctuation" {
    const t = std.testing;
    const renderer = try render.Renderer.init(t.allocator, .{ .limits = .{
        .max_textures = 1,
        .max_texture_bytes = 8192,
        .max_total_texture_bytes = 8192,
    } });
    defer renderer.deinit();
    for ([_]f32{ 1, 1.5 }) |scale| {
        const painter = try ui.Painter.init(t.allocator, renderer, .{ .font_size = 14, .scale = scale, .primary = mono_font });
        defer painter.deinit();
        const cell = try painter.width("0");
        try t.expect(cell > 0);
        for ([_][]const u8{ "i", "W", " ", "+", "-", ">", "=", "[", "]", "(", ")", "{", "}" }) |glyph| {
            try t.expectApproxEqAbs(cell, try painter.width(glyph), 0.0001);
        }
        try t.expectApproxEqAbs(cell * 8, try painter.width("-> == []"), 0.0001);
    }
}

test "ellipsis is shaped as part of a fitting prefix and never splits a grapheme" {
    const t = std.testing;
    const renderer = try render.Renderer.init(t.allocator, .{ .limits = .{
        .max_textures = 1,
        .max_texture_bytes = 8192,
        .max_total_texture_bytes = 8192,
    } });
    defer renderer.deinit();
    for ([_]f32{ 1, 1.5 }) |scale| {
        const painter = try ui.Painter.init(t.allocator, renderer, .{ .font_size = 14, .scale = scale });
        defer painter.deinit();
        var scratch: [Shell.text_capacity + ellipsis.len]u8 = undefined;
        const cluster = "e\u{301}";
        const sample = cluster ++ "WWWWW";
        const budget = try painter.width(cluster ++ ellipsis);
        try t.expectEqualStrings(cluster ++ ellipsis, try ellipsize(painter, sample, budget, &scratch));
        try t.expectEqualStrings("", try ellipsize(painter, sample, 0, &scratch));
        try t.expectEqualStrings(sample, try ellipsize(painter, sample, try painter.width(sample), &scratch));
    }
}

test "repeat policy admits navigation and text without arming history mutation or shortcuts" {
    const t = std.testing;
    const xkb = wattle.keysyms;
    var key: wattle.input.Key = .{
        .code = 0,
        .symbol = xkb.XKB_KEY_Down,
        .serial = null,
        .time = null,
        .pressed = true,
        .repeatable = true,
        .modifiers = .{},
    };
    try t.expect(!admitsRepeat(.off, key) and admitsRepeat(.navigation, key));
    for ([_]u32{ xkb.XKB_KEY_BackSpace, xkb.XKB_KEY_Delete }) |symbol| {
        key.symbol = symbol;
        try t.expect(!admitsRepeat(.navigation, key) and admitsRepeat(.text, key));
    }
    for ([_]u32{ xkb.XKB_KEY_Return, xkb.XKB_KEY_Escape, xkb.XKB_KEY_Tab }) |symbol| {
        key.symbol = symbol;
        try t.expect(!admitsRepeat(.text, key));
    }
    key.symbol = xkb.XKB_KEY_s;
    key.text[0] = 's';
    key.text_len = 1;
    try t.expect(admitsRepeat(.text, key) and !admitsRepeat(.navigation, key));
    key.modifiers.control = true;
    try t.expect(!admitsRepeat(.text, key));
    key.modifiers.control = false;
    key.compose_consumed = true;
    try t.expect(!admitsRepeat(.text, key));
}

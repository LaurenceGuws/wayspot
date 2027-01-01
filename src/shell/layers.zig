//! Presents authored layers over one display and dispatches actions from painted hit targets. The display owns buffers and input; Snowman owns focus.
const std = @import("std");
const wattle = @import("wattle_panel_window");
const Window = wattle.Window;
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const Control = @import("../control.zig");
const Draft = @import("../clipboard/draft.zig");
const ClipboardEditor = @import("../clipboard/editor.zig");
const Edit = @import("../clipboard/edit.zig");
const History = @import("../clipboard/history.zig");
const ClipboardList = @import("../clipboard/list.zig");
const Preview = @import("../clipboard/preview.zig");
const ImagePreview = @import("../clipboard/image_preview.zig");
const Restore = @import("../clipboard/restore.zig");
const Snowman = @import("../snowman.zig");
const Tray = @import("../tray/host.zig");
const Applications = @import("../apps/desktop_files.zig");
const AppIcons = @import("../apps/icons.zig").Cache;
const Notification = @import("../notifications/root.zig").Service;
const TrayFeedModule = @import("../tray/feed.zig");
const TrayFeed = TrayFeedModule.Feed;
const TrayWatcher = @import("../tray/watcher.zig").Watcher;
const posix = std.posix;
const Self = @This();

const Shell = @import("runtime.zig");
const View = @import("wayspot_view").layout;
const Snapshot = @import("snapshot.zig");
const Region = @import("../portal/region.zig");
const Portal = @import("../portal/request.zig");
const PortalCapture = @import("../portal/capture.zig");
const Recording = @import("../portal/record_job.zig");
const ScreenshotPreview = @import("../portal/preview.zig");
const Toplevel = @import("toplevel.zig");
const Presentation = @import("wayspot_view").presentation.Renderer(Shell.Action, Shell.Image);
const Tooltip = @import("tooltip.zig");
const Hit = Presentation.Hit;
const Hits = Presentation.Hits;
const PopupGutter = Presentation.PopupGutter;
const PreviewImage = struct { handle: u64, raster: ImagePreview.Raster };
const SearchField = @import("search_field.zig");
const SearchPaste = @import("search_paste.zig");
const SurfaceName = @import("../surface_name.zig");

fn trayMenu(hit: Hit) ?u32 {
    return hit.secondary_id orelse if (hit.target == .tray_menu) hit.target.tray_menu else null;
}

fn same(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

const max_surface_side = 8192;
const max_surface_bytes = 40 * 1024 * 1024;

const PaintedAction = struct { action: Shell.Action, at: u64 };

/// Local state of the layer's keyboard lease. Transport requests must succeed
/// before recording their transitions; only the compositor's leave confirms an action.
const KeyboardLease = struct {
    phase: enum { idle, requesting, focused, releasing } = .idle,
    deadline: ?u64 = null,
    mode: ?Shell.Capture = null,
    after_leave: ?Shell.Action = null,
    after_paint: ?PaintedAction = null,

    fn requested(lease: *KeyboardLease, mode: ?Shell.Capture, now: u64) void {
        lease.phase = .requesting;
        lease.mode = mode;
        lease.deadline = now + 1000;
    }

    fn entered(lease: *KeyboardLease, region: bool, now: u64) bool {
        if (lease.phase != .requesting) return false;
        lease.phase = .focused;
        lease.renew(region, now);
        return true;
    }

    fn renew(lease: *KeyboardLease, region: bool, now: u64) void {
        lease.deadline = if (region) null else now +| 15_000;
    }

    fn beginRelease(lease: *KeyboardLease, target: ?Shell.Action, now: u64) void {
        lease.after_leave = if (lease.phase == .focused) target else null;
        lease.after_paint = null;
        lease.phase = .releasing;
        lease.deadline = now + 1000;
    }

    fn left(lease: *KeyboardLease) ?Shell.Action {
        const target = if (lease.phase == .releasing) lease.after_leave else null;
        lease.* = .{};
        return target;
    }

    fn expire(lease: *KeyboardLease, now: u64) enum { none, release, retire } {
        const end = lease.deadline orelse return .none;
        if (now < end) return .none;
        if (lease.phase != .releasing) return .release;
        lease.* = .{};
        return .retire;
    }
};

const Panel = struct {
    allocator: std.mem.Allocator,
    config: Shell.Layer,
    output: [96]u8 = undefined,
    output_len: usize,
    output_id: ?Window.OutputId = null,
    plan_vm: ?*Shell.Runtime = null,
    surface: *Window.Surface,
    presentation: Presentation,
    search: SearchField = .{},
    search_frame: SearchField = .{},
    search_active: bool = false,
    search_focused: bool = false,
    extent: ?Window.Extent = null,
    view: Shell.Frame = .{},
    snapshot: ?Snowman.Snapshot = null,
    displays: ?*const ?Snowman.Displays = null,
    notifications: ?*const Notification = null,
    notification_icon: ?u32 = null,
    apps: ?[]const Applications.SearchResults.Row = null,
    catalogue: ?*const Applications.Discovery = null,
    app_icons: ?*AppIcons = null,
    apps_query: Shell.AppQuery = .{},
    apps_ranking: ?@import("../apps/catalog.zig").Matches = null,
    apps_window: ?Applications.SearchResults = null,
    apps_requested_offset: usize = 0,
    apps_sampled: bool = false,
    tray_feed: ?*const TrayFeed = null,
    tray_level: i32 = 0,
    open_submenu: ?i32 = null,
    tray_placement: ?Window.PopupPlacement = null,
    tray_rows: ?usize = null,
    popup_gutter: ?PopupGutter = null,
    tray_snapshot: ?*const Tray.Snapshot = null,
    pressed: ?Hit = null,
    viewport_unpainted: bool = false,
    right_pressed: bool = false,
    secondary_pressed: ?Hit = null,
    clipboard: ?struct {
        page: ClipboardList.Page = .{},
        status: Snapshot.ClipboardView.Status = .loading,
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
        draft_notice: ?Snapshot.ClipboardView.DraftNotice = null,
    } = null,
    visible_image: ?PreviewImage = null,
    popup_visible: bool = false,
    active_surface: ?SurfaceName = null,
    windows: WindowNames = .{},
    portal_request: ?Portal.View = null,
    recording: ?Recording.View = null,
    screencast: ?u64 = null,
    portal_screens: Snowman.CaptureScreens = .{},
    region: ?Region.Drag = null,
    view_crop: ?Region.Crop = null,
    painted_crop: ?Region.Crop = null,
    standalone: bool = false,
    lease: KeyboardLease = .{},
    desired_preview: ?u64 = null,
    painted_preview: ?u64 = null,
    view_extent: ?Window.Extent = null,
    pointer: ?[2]f64 = null,

    fn refresh(panel: *Panel, vm: *Shell.Runtime) void {
        if (panel.compose(vm)) panel.surface.invalidate();
    }

    fn compose(panel: *Panel, vm: *Shell.Runtime) bool {
        const outer = panel.extent orelse return false;
        const body = if (panel.popup_gutter) |gutter| gutter.content(.{ .width = outer.width, .height = outer.height }) else render.Rect{
            .x = 0,
            .y = 0,
            .width = outer.width,
            .height = outer.height,
        };
        if (body.width == 0 or body.height == 0) return false;
        const extent: Window.Extent = .{ .width = body.width, .height = body.height };
        const snapshot = if (panel.snapshot) |*value| value else null;
        // A conditional view may start reading the map after mount. Recompose
        // once on first use, instead of encoding every monitor on every bar frame.
        const layout = if (panel.displays) |live| if (live.*) |*value| value else null else null;
        var include_layout = panel.view.displays or panel.view_extent == null;
        for (0..3) |_| {
            const focused = panel.lease.phase == .focused;
            const draft_view = if (panel.clipboard) |clip|
                if (clip.draft) |draft| draft.view(extent.width, extent.height) else null
            else
                null;
            const frame = Shell.render(vm, panel.config, .{
                .width = extent.width,
                .height = extent.height,
                .desktop = snapshot,
                .displays = if (include_layout) layout else null,
                .keyboard_focused = focused,
                .popup_visible = panel.popup_visible,
                .active_surface = panel.active_surface,
                .visible_windows = panel.windows.items[0..panel.windows.len],
                .recording = panel.recording,
                .screencast = panel.screencast,
                .portal_request = if (panel.portal_request) |*request| request else null,
                .portal_screens = panel.portal_screens.rows(),
                .portal_region = if (panel.region) |*drag| drag else null,
                .transient = panel.standalone or panel.popup_visible and panel.clipboard != null,
                .keyboard_mode = if (focused) if (panel.lease.mode) |*mode| mode.text() else null else null,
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
            if (frame.displays and !include_layout and layout != null) {
                include_layout = true;
                continue;
            }
            if (panel.catalogue) |catalogue| if (frame.apps_query) |query| {
                if (panel.updateAppWindow(catalogue, query, frame.apps_offset) catch |err| {
                    std.log.warn("application search rejected: {t}", .{err});
                    return false;
                }) continue;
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
            if (!frame.apps) panel.apps_sampled = false;
            panel.view_crop = if (panel.region) |*drag| drag.crop() else null;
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

    // Each mapped consumer requests one fresh discovery when it first needs
    // applications. Repeated render/query/scroll work borrows that snapshot.
    fn takeAppsRequest(panel: *Panel) bool {
        if (!panel.view.apps) {
            panel.apps_sampled = false;
            return false;
        }
        if (panel.apps_sampled) return false;
        panel.apps_sampled = true;
        return true;
    }

    fn replaceApps(panel: *Panel, catalogue: *const Applications.Discovery, apps: []const Applications.SearchResults.Row) void {
        if (panel.catalogue == catalogue) return;
        panel.catalogue = catalogue;
        panel.apps = apps;
        // Both the ranking indexes and the row slices belong to the retired
        // catalogue. Even an unchanged query must rank the new generation.
        panel.apps_ranking = null;
        panel.apps_window = null;
    }

    fn updateAppWindow(panel: *Panel, catalogue: *const Applications.Discovery, query: Shell.AppQuery, requested_offset: ?usize) !bool {
        const changed = !same(panel.apps_query.text(), query.text());
        if (changed or panel.apps_ranking == null) panel.apps_ranking = try catalogue.rank(query.text());
        if (changed or panel.apps_window == null or (requested_offset != null and panel.apps_requested_offset != requested_offset.?)) {
            const offset = requested_offset orelse if (changed) 0 else panel.apps_requested_offset;
            panel.apps_query = query;
            panel.apps_requested_offset = offset;
            panel.apps_window = catalogue.window(&panel.apps_ranking.?, offset, Applications.SearchResults.capacity);
            return true;
        }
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
        const before = if (panel.pointer) |at| panel.presentation.painted.at(at[0], at[1]) else null;
        const after = if (point) |at| panel.presentation.painted.at(at[0], at[1]) else null;
        panel.pointer = point;
        if (!std.meta.eql(before, after)) panel.surface.invalidate();
    }

    fn clearDraft(panel: *Panel) void {
        panel.presentation.clearFieldCache();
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
        panel.presentation.resetPainters();
        panel.releasePlan();
    }

    fn releasePlan(panel: *Panel) void {
        if (panel.plan_vm) |vm| panel.config.release(panel.allocator, &vm.vm);
        panel.plan_vm = null;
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
    previous_plan: ?struct { vm: *Shell.Runtime, spec: Shell.Layer } = null,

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
        if (live.previous_plan) |owned| owned.spec.release(allocator, &owned.vm.vm);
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

const max_windows = 4;
const WindowNames = struct {
    items: [max_windows]SurfaceName = undefined,
    len: usize = 0,

    fn eql(a: *const WindowNames, b: *const WindowNames) bool {
        if (a.len != b.len) return false;
        for (a.items[0..a.len], b.items[0..b.len]) |*left, *right|
            if (!same(left.slice(), right.slice())) return false;
        return true;
    }
};

allocator: std.mem.Allocator,
plan: ?Shell.Plan,
surfaces: []const Shell.NamedSurface,
windows: [max_windows]?Toplevel = @splat(null),
window_names: WindowNames = .{},
overlay: ?Overlay = null,
portal_region_name: ?SurfaceName = null,
recording: ?Recording.View = null,
recording_intent: ?Recording.Intent = null,
screencast: ?u64 = null,
screencast_stop: ?u64 = null,
portal_prompt: ?struct { name: SurfaceName, request: Portal.View } = null,
portal_intent: ?union(enum) { approve: PortalCapture.Selection, cancel: Portal.Ticket, begin_region: struct { ticket: Portal.Ticket, output: u64 } } = null,
next_surface: ?Invocation = null,
placement: ?Placement = null,
environment: *const std.process.Environ.Map,
vm: *Shell.Runtime,
domain: wattle.Domain,
display: *Window.Display = undefined,
renderer: *render.Renderer,
panels: [Shell.max_layers]?Panel = @splat(null),
popup: ?Popup = null,
hover_tip: ?Tooltip.Hover = null,
next_tray_popup: ?TrayPopupIntent = null,
mounted: bool = false,
output_ids: [Window.output_capacity]?Window.OutputId = @splat(null),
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
apps: ?[]const Applications.SearchResults.Row = null,
catalogue: ?*const Applications.Discovery = null,
app_icons: ?*AppIcons = null,
tray_snapshot: ?*const Tray.Snapshot = null,
tray_revision: ?u64 = null,
tray_feed: ?*TrayFeed = null,
tray_watcher: ?*TrayWatcher = null,
endpoint: ?Snowman.Endpoint = null,
watch: i32 = -1,
watch_attempted: bool = false,
watch_modes: bool = false,
watch_modes_requested: bool = false,
watch_modes_pending: bool = false,
latest_report: ?Snowman.Report = null,
// Borrowed from latest_report; panel references point at this stable slot.
displays: ?Snowman.Displays = null,
receipt: i32 = -1,
pending_command: Snowman.Command = undefined,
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
pub fn open(init: std.process.Init, vm: *Shell.Runtime, plan: ?Shell.Plan, surfaces: []const Shell.NamedSurface, banner: ?Shell.Layer, now: u64, output_capture: bool) !*Self {
    const self = try init.gpa.create(Self);
    errdefer init.gpa.destroy(self);
    const surface_limit: u32 = Shell.max_layers + max_windows + TrayFeedModule.menu_levels + 1 + @as(u32, @intFromBool(banner != null));
    const renderer = try render.Renderer.init(init.gpa, .{ .limits = .{
        .max_textures = ui.glyph_cache_capacity * surface_limit,
        .max_texture_bytes = 16 * 1024 * 1024,
        .max_total_texture_bytes = 32 * 1024 * 1024,
    } });
    errdefer renderer.deinit();
    self.* = .{ .allocator = init.gpa, .environment = init.environ_map, .plan = plan, .surfaces = surfaces, .banner_spec = banner, .vm = vm, .domain = wattle.Domain.init(1), .renderer = renderer, .startup_deadline = now + 3000 };
    self.display = try Window.Display.open(init.gpa, &self.domain, init.environ_map, .{
        .surfaces = surface_limit,
        .buffers_per_surface = 3,
        .max_side = max_surface_side,
        .max_buffer_bytes = max_surface_bytes,
        .mapped_bytes = 96 * 1024 * 1024,
        .output_capture = output_capture,
        .seat_name = init.environ_map.get("WAYSPOT_UI_SEAT") orelse "seat0",
        .compose_locale = "C.UTF-8",
        .clipboard = true,
    });
    return self;
}

/// Retire each surface before closing their shared display and feed.
pub fn close(self: *Self) void {
    self.dismissTooltip();
    Snowman.close(self.watch);
    if (self.latest_report) |report| report.deinit();
    Snowman.close(self.receipt);
    self.cancelPlacement();
    self.closeClipboardRequest();
    self.closeBanner();
    if (self.paste) |*paste| paste.close();
    if (self.popup) |*live| live.close(self.allocator);
    if (self.overlay) |*live| live.panel.close();
    for (&self.windows) |*slot| if (slot.*) |*window| window.close();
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
    if (self.window_names.len != 0) return false;
    for (&self.windows) |*slot| if (slot.* != null) return false;
    if (self.receipt >= 0 or self.overlay != null or self.popup != null or self.next_surface != null or self.placement != null or self.next_tray_popup != null) return false;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.lease.phase != .idle or panel.lease.after_leave != null or panel.lease.after_paint != null) return false;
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
    return before.edge == after.edge and before.level == after.level and before.alignment == after.alignment and
        before.cover_output == after.cover_output and before.transparent == after.transparent and
        before.width == after.width and before.height == after.height and
        before.fill_width == after.fill_width and before.fill_height == after.fill_height and
        before.margin == after.margin and before.follow_output_gap == after.follow_output_gap and before.reserve == after.reserve and
        before.reserve_gap == after.reserve_gap and before.hasFrameFinish() == after.hasFrameFinish() and
        (before.on_key != null or before.popup != null) == (after.on_key != null or after.popup != null);
}

/// A view-only reload keeps the mapped roles and their exclusive zones. Compose
/// all replacements against current output data before publishing any of them.
pub fn reloadViews(self: *Self, vm: *Shell.Runtime, plan: ?Shell.Plan, surfaces: []const Shell.NamedSurface, banner: ?Shell.Layer) !bool {
    if (!self.mounted or (banner != null) != (self.banner_spec != null)) return false;
    const layers = (try self.resolveLayers(plan, vm)) orelse return false;
    const owned = if (plan) |value| value == .outputs else false;
    var committed = false;
    defer if (owned and !committed) {
        for (layers.items[0..layers.count]) |spec| spec.release(self.allocator, &vm.vm);
    };
    const Change = struct { panel: *Panel, spec: Shell.Layer, frame: Shell.Frame };
    const changes = try self.allocator.alloc(Change, layers.count + @as(usize, @intFromBool(self.banner != null)));
    defer self.allocator.free(changes);
    var count: usize = 0;
    for (&self.panels) |*slot| {
        const panel = if (slot.*) |*value| value else continue;
        const spec = for (layers.items[0..layers.count]) |desired| {
            const name = desired.output orelse self.firstOutput() orelse return false;
            if (same(panel.output[0..panel.output_len], name)) break desired;
        } else return false;
        if (panel.surface.closed or panel.surface.presents == 0 or !sameRole(panel.config, spec)) return false;
        changes[count].panel = panel;
        changes[count].spec = spec;
        count += 1;
    }
    if (count != layers.count) return false;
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
                .presentation = .{ .allocator = panel.allocator, .renderer = panel.presentation.renderer },
                .output_len = panel.output_len,
                .extent = panel.extent,
                .snapshot = panel.snapshot,
                .displays = panel.displays,
                .notifications = panel.notifications,
                .recording = panel.recording,
                .screencast = panel.screencast,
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
    self.dismissTooltip();
    for (changes[0..count]) |*change| {
        const panel = change.panel;
        if (!optionalTextEqual(panel.config.monospace_font, change.spec.monospace_font)) panel.presentation.resetPainters();
        panel.releasePlan();
        panel.config = change.spec;
        if (owned and panel != self.banner) panel.plan_vm = vm;
        panel.view = change.frame;
        panel.search_active = change.frame.search_field;
        panel.pressed = null;
        panel.secondary_pressed = null;
        panel.right_pressed = false;
        if (panel != self.banner) panel.viewport_unpainted = true;
        panel.surface.invalidate();
    }
    self.vm = vm;
    committed = true;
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
    for (self.surfaces) |spec| if (std.meta.eql(spec.name, name)) return switch (spec.role) {
        .layer => |layer| layer,
        .window => null,
    };
    return null;
}

/// The private proof covers one named Clipboard launcher per painted panel.
pub const AccessibleLauncher = struct {
    surface: u64,
    hit: Hit,

    /// An in-place geometry or style change does not replace the button.
    pub fn sameOccurrence(a: AccessibleLauncher, b: AccessibleLauncher) bool {
        return a.surface == b.surface and same(a.hit.semantic.?.name.text(), b.hit.semantic.?.name.text());
    }
};
/// At most one private proof object per mounted panel.
pub const accessibility_slots = Shell.max_layers;

fn accessibleClipboard(self: *const Self, panel: *const Panel) ?AccessibleLauncher {
    if (panel.surface.closed or panel.viewport_unpainted) return null;
    var found: ?AccessibleLauncher = null;
    for (panel.presentation.painted.items[0..panel.presentation.painted.count]) |hit| {
        if (hit.semantic == null or hit.target != .surface_toggle or
            !same(hit.target.surface_toggle.name.slice(), "clipboard") or
            self.namedLayer(hit.target.surface_toggle.name) == null or !currentAction(&panel.view, hit.target)) continue;
        // Ambiguous authored duplicates are outside this proof.
        if (found != null) return null;
        found = .{ .surface = panel.surface.surface.stamp, .hit = hit };
    }
    return found;
}

/// Observe only mounted panels, in their stable slot order.
pub fn accessibleClipboardAt(self: *const Self, index: usize) ?AccessibleLauncher {
    if (self.staging or !self.mounted) return null;
    const panel = if (self.panels[index]) |*value| value else return null;
    return self.accessibleClipboard(panel);
}

/// Dispatch through the same named-surface invocation and painted anchor as a click.
pub fn activateAccessibleClipboard(self: *Self, index: usize, exact: AccessibleLauncher, now: u64) !bool {
    const current = self.accessibleClipboardAt(index) orelse return false;
    if (!std.meta.eql(exact, current) or self.portal_prompt != null or self.popup != null) return false;
    if (self.overlay) |*live| {
        if (!std.meta.eql(live.name, current.hit.target.surface_toggle.name) or clipboardBusy(&live.panel)) return false;
    }
    const panel = &self.panels[index].?;
    const launcher = self.fromLauncher(panel, current.hit) orelse return false;
    if (panel.output_id == null or !std.meta.eql(panel.output_id.?, launcher.output)) return false;
    try self.toggleInvocation(.{ .name = current.hit.target.surface_toggle.name, .launcher = launcher }, now);
    return true;
}

// One launch snapshots the painted geometry, not a pointer to a parent.
fn fromLauncher(self: *Self, panel: *const Panel, hit: Hit) ?Launcher {
    const action = hit.target.surface_toggle;
    const gap = action.launcher_gap orelse return null;
    const spec = self.namedLayer(action.name) orelse return null;
    if (spec.edge != null) return null;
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
    const edge = bar.edge orelse return null;
    const x0: i64 = switch (edge) {
        .left => m,
        .right => w - bw - m,
        .top, .bottom => if (bar.fill_width) m else switch (bar.alignment) {
            .start => m,
            .center => @divTrunc(w, 2) - @divTrunc(bw, 2),
            .end => w - bw - m,
        },
    };
    const y0: i64 = switch (edge) {
        .top => m,
        .bottom => h - bh - m,
        .left, .right => if (bar.fill_height) m else switch (bar.alignment) {
            .start => m,
            .center => @divTrunc(h, 2) - @divTrunc(bh, 2),
            .end => h - bh - m,
        },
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
    const along_x = switch (edge) {
        .left => x0 + bw + gap,
        .right => x0 - spec.width - gap,
        .top, .bottom => x,
    };
    const along_y = switch (edge) {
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
    const watch = try endpoint.subscribe(self.allocator, self.watch_modes);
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

/// Close only the effect owned by this portal route.
pub fn closePortalPromptFor(self: *Self, purpose: Portal.Purpose) void {
    if (self.portal_prompt) |prompt| if (prompt.request.purpose == purpose) self.closePortalPrompt();
}

/// Join an enabled Snowman output to its one live Wattle occurrence.
pub fn castTarget(self: *const Self, output: u64) ?@import("../portal/cast_session.zig").Output {
    if (self.watch < 0) return null;
    const report = self.latest_report orelse return null;
    const screens = report.captureScreens();
    const entry = for (screens.rows()) |row| {
        if (row.id == output) break row;
    } else return null;
    var result: ?@import("../portal/cast_session.zig").Output = null;
    for (self.display.outputSnapshot()) |slot| {
        const info = slot orelse continue;
        if (!same(info.name, entry.name())) continue;
        if (result != null) return null;
        const logical = info.logical orelse return null;
        const pixels = info.pixels orelse return null;
        result = .{ .incarnation = report.incarnation(), .target = .{
            .output = output,
            .occurrence = @backingInt(info.id),
            .origin = .{ logical.x, logical.y },
            .logical = .{ .width = logical.width, .height = logical.height },
            .pixels = .{ .width = pixels.width, .height = pixels.height },
            .scale = info.scale,
        } };
    }
    return result;
}

/// Replace the picker with a selector on the exact user-selected output.
pub fn openPortalRegion(self: *Self, name: SurfaceName, request: Portal.View, output: u64, now: u64) !void {
    const live = if (self.overlay) |*value| value else return error.SurfaceUnavailable;
    const active = self.portal_prompt orelse return error.SurfaceUnavailable;
    if (active.request.ticket != request.ticket or live.panel.region != null) return error.SurfaceUnavailable;
    const snapshot = live.panel.snapshot orelse return error.LayerOutputMissing;
    const entry = for (live.panel.portal_screens.rows()) |row| {
        if (row.id == output) break row;
    } else return error.LayerOutputMissing;
    const spec = self.namedLayer(name) orelse return error.SurfaceUnavailable;
    if (!spec.cover_output or !spec.transparent or spec.level != .overlay or spec.on_key == null or spec.output != null)
        return error.InvalidRegionLayer;
    const info = for (self.display.outputSnapshot()) |slot| {
        const item = slot orelse continue;
        if (same(item.name, entry.name())) break item;
    } else return error.LayerOutputMissing;
    const logical = info.logical orelse return error.LayerOutputMissing;
    const pixels = info.pixels orelse return error.LayerOutputMissing;
    if (logical.width == 0 or logical.height == 0 or pixels.width == 0 or pixels.height == 0 or
        logical.width > max_surface_side or logical.height > max_surface_side or
        pixels.width > max_surface_side or pixels.height > max_surface_side)
        return error.LayerOutputMissing;
    const target: Region.Target = .{
        .output = output,
        .occurrence = @backingInt(info.id),
        .origin = .{ logical.x, logical.y },
        .logical = .{ .width = logical.width, .height = logical.height },
        .pixels = .{ .width = pixels.width, .height = pixels.height },
        .scale = info.scale,
    };
    const intended: Window.Extent = .{ .width = pixels.width, .height = pixels.height };
    // zig-audit: acknowledge discard
    // reason: Reject an impossible Region locally before replacing the chooser.
    _ = try intended.layout(max_surface_side, max_surface_bytes);
    const bound_output = self.display.outputNamed(entry.name()) orelse return error.LayerOutputMissing;
    var role = layerRole(spec, "wayspot-region");
    role.output = bound_output;
    role.raster_extent = intended;
    // Retire the picker on the same connection before mapping the selector.
    live.panel.close();
    self.overlay = null;
    self.portal_prompt = .{ .name = name, .request = request };
    errdefer self.portal_prompt = null;
    const surface = try Window.Surface.create(self.display, .{ .width = logical.width, .height = logical.height }, .{ .layer = role });
    self.installOverlay(name, spec, surface, entry.name(), now);
    self.overlay.?.panel.region = .{ .target = target };
    self.overlay.?.panel.snapshot = snapshot;
}

/// Refuse a crop after topology, mode or scale has changed.
pub fn regionStillCurrent(self: *const Self, target: Region.Target) bool {
    for (self.display.outputSnapshot()) |slot| {
        const info = slot orelse continue;
        if (@backingInt(info.id) != target.occurrence) continue;
        const logical = info.logical orelse return false;
        const pixels = info.pixels orelse return false;
        return info.scale == target.scale and logical.x == target.origin[0] and logical.y == target.origin[1] and
            logical.width == target.logical.width and logical.height == target.logical.height and
            pixels.width == target.pixels.width and pixels.height == target.pixels.height;
    }
    return false;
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

/// Toggle a named declaration without assigning its role from the call site.
pub fn toggleSurface(self: *Self, name: SurfaceName, now: u64) !void {
    try self.toggleInvocation(.{ .name = name, .follow_keyboard = true }, now);
}

fn toggleWindow(self: *Self, name: SurfaceName, spec: Shell.Toplevel, now: u64) !void {
    if (!self.mounted) return error.LayerNotReady;
    var empty: ?*?Toplevel = null;
    for (&self.windows) |*slot| {
        if (slot.*) |*window| {
            if (!same(window.name.slice(), name.slice())) continue;
            window.close();
            slot.* = null;
            return;
        }
        if (empty == null) empty = slot;
    }
    const slot = empty orelse return error.WindowLimit;
    slot.* = try Toplevel.open(self.allocator, self.display, self.renderer, name, spec, now);
}

/// Exact window occurrence and its prior commit count before accepting new pixels.
pub const PreviewFrame = struct { surface: u64, before: u64 };

/// Show only a completed raster in the profile's named toplevel. Success takes ownership.
pub fn showScreenshot(self: *Self, name: SurfaceName, raster: ScreenshotPreview.Raster, now: u64) !PreviewFrame {
    if (!self.mounted or self.staging) return error.LayerNotReady;
    var empty: ?*?Toplevel = null;
    for (&self.windows) |*slot| {
        if (slot.*) |*window| {
            if (!window.surface.closed and same(window.name.slice(), name.slice())) {
                window.setScreenshot(raster);
                return .{ .surface = window.surface.surface.stamp, .before = window.surface.presents };
            }
        } else if (empty == null) empty = slot;
    }
    const slot = empty orelse return error.WindowLimit;
    for (self.surfaces) |spec| {
        if (spec.role != .window or !same(spec.name.slice(), name.slice())) continue;
        var window = try Toplevel.open(self.allocator, self.display, self.renderer, name, spec.role.window, now);
        window.setScreenshot(raster);
        slot.* = window;
        return .{ .surface = window.surface.surface.stamp, .before = 0 };
    }
    return error.ScreenshotPreviewUnavailable;
}

/// Confirm the first commit containing the installed screenshot, not an older frame.
pub fn screenshotPresented(self: *const Self, frame: PreviewFrame) !bool {
    for (&self.windows) |*slot| if (slot.*) |*window| {
        if (!window.surface.closed and window.surface.surface.stamp == frame.surface)
            return window.surface.presents > frame.before;
    };
    return error.ScreenshotPreviewClosed;
}

fn refreshDisplayWindows(self: *Self) void {
    for (&self.windows) |*slot| if (slot.*) |*window| {
        if (window.view.displays) window.requestRefresh();
    };
}

fn turnWindows(self: *Self, now: u64) bool {
    var needs_modes = false;
    const layout = if (self.displays) |*value| value else null;
    const previous = self.window_names;
    var observed: WindowNames = .{};
    for (&self.windows) |*slot| if (slot.*) |*window| {
        if (window.surface.presents != 0 and !window.surface.closed) {
            observed.items[observed.len] = window.name;
            observed.len += 1;
        }
    };
    const changed = !previous.eql(&observed);
    self.window_names = observed;
    for (&self.windows) |*slot| if (slot.*) |*window| {
        const alive = window.turn(self.display, self.vm, self.window_names.items[0..self.window_names.len], changed, layout, now) catch |err| failed: {
            std.log.warn("authored window {s} retired: {t}", .{ window.name.slice(), err });
            break :failed false;
        };
        if (alive) {
            if (window.gap_request) |change| {
                window.gap_request = null;
                if (layout) |inventory| for (inventory.rows()) |monitor| {
                    const output = monitor.output orelse continue;
                    if (output.id != change.output_id or output.gap == null) continue;
                    self.submit(self.latest_report.?.incarnation(), .{ .output_gap = change }, now);
                    break;
                };
            }
            needs_modes = needs_modes or window.view.displays;
        } else {
            window.close();
            slot.* = null;
        }
    };
    if (changed) for (&self.panels) |*slot| if (slot.*) |*panel| {
        panel.windows = self.window_names;
        panel.refresh(self.vm);
    };
    return needs_modes;
}

fn toggleInvocation(self: *Self, invocation: Invocation, now: u64) !void {
    self.dismissTooltip();
    if (self.portal_region_name) |name| {
        if (same(name.slice(), invocation.name.slice())) return error.RegionRequiresConsent;
    }
    for (self.surfaces) |spec| {
        if (spec.role == .window and same(spec.name.slice(), invocation.name.slice()))
            return self.toggleWindow(spec.name, spec.role.window, now);
    }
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
        if (live.panel.lease.phase == .idle) live.retire = true;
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
        if (panel.lease.phase != .idle) return error.SurfaceKeyboardBusy;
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
    var role = layerRole(spec, "wayspot-surface");
    role.output = output;
    if (placed) |at| {
        // A launcher may position an authored centered layer in full-output coordinates.
        role.anchor = .{ .top = true, .left = true };
        role.exclusive_zone = -1;
        role.margin = .{ at.y, 0, 0, at.x };
    }
    const surface = try Window.Surface.create(self.display, .{ .width = spec.width, .height = spec.height }, .{ .layer = role });
    self.installOverlay(name, spec, surface, target, now);
}

fn installOverlay(self: *Self, name: SurfaceName, spec: Shell.Layer, surface: *Window.Surface, target: []const u8, now: u64) void {
    self.overlay = .{ .name = name, .ready_by = now + 3000, .panel = .{
        .allocator = self.allocator,
        .config = spec,
        .surface = surface,
        .presentation = .{ .allocator = self.allocator, .renderer = self.renderer },
        .output_len = target.len,
        .standalone = true,
        .displays = &self.displays,
        .active_surface = name,
        .recording = self.recording,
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
        if (panel.region) |*drag| {
            if (!self.regionStillCurrent(drag.target)) live.retire = true;
            if (panel.surface.logical) |extent| {
                if (extent.width != drag.target.logical.width or extent.height != drag.target.logical.height) live.retire = true;
            }
        }
        if (!live.retire and !panel.surface.closed) {
            if (panel.surface.logical) |extent| {
                if (!std.meta.eql(panel.extent, @as(?Window.Extent, extent))) {
                    panel.extent = extent;
                    self.refreshTransient(panel);
                    if (panel.region != null and panel.view_extent == null) live.retire = true;
                }
            }
            if (!live.retire) self.turnPanel(panel, now) catch |err| switch (err) {
                error.LayerClosed => live.retire = true,
                error.BufferBudget => {
                    if (panel.region == null) return err;
                    std.log.warn("region selector could not allocate its frame: {t}", .{err});
                    live.retire = true;
                },
                else => return err,
            };
            if (!live.retire and panel.config.on_key != null and panel.lease.phase == .idle and panel.surface.presents != 0) {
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

/// Read one receipt for the shared layout and per-output taskbar projections.
pub fn observe(self: *Self) !void {
    var buffer: [Snowman.max_reply]u8 = undefined;
    const bytes = (try Snowman.receive(self.watch, &buffer)) orelse return;
    const report = try Snowman.Report.init(self.allocator, bytes);
    if (self.latest_report) |previous| {
        if (!std.meta.eql(previous.incarnation(), report.incarnation())) {
            report.deinit();
            return error.DesktopIncarnationChanged;
        }
    }
    const next = report.displays();
    const changed = self.watch_modes_pending or Snowman.Displays.changed(
        if (self.displays) |*layout| layout else null,
        if (next) |*layout| layout else null,
    );
    if (self.latest_report) |previous| previous.deinit();
    self.latest_report = report;
    self.displays = next;
    self.watch_modes_pending = false;
    if (changed) self.refreshDisplayWindows();
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        const current = report.project(panel.output[0..panel.output_len]);
        if (panel.snapshot) |*previous| {
            const prior: *const Snowman.Snapshot = previous;
            if (!(changed and panel.view.displays) and
                prior.windows_truncated == current.windows_truncated and prior.workspaces_truncated == current.workspaces_truncated and
                prior.workspace == current.workspace and prior.focused == current.focused and
                std.meta.eql(prior.workspaces[0..prior.workspace_count], current.workspaces[0..current.workspace_count]) and
                std.meta.eql(prior.windows[0..prior.window_count], current.windows[0..current.window_count])) continue;
        }
        panel.snapshot = current;
        if (panel.view.snowman) panel.refresh(self.vm);
    };
    if (self.overlay) |*live| {
        const panel = &live.panel;
        if (panel.portal_request != null) {
            panel.snapshot = report.project(panel.output[0..panel.output_len]);
            panel.portal_screens = report.captureScreens();
            self.refreshTransient(panel);
        } else if (changed and panel.view.displays) self.refreshTransient(panel);
    }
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
    panel.displays = &self.displays;
    panel.lease.phase = live.parent.lease.phase;
    panel.notifications = self.notifications;
    panel.recording = self.recording;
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

/// Forward one resident-owned snapshot to mapped layers and styled menus.
pub fn setRecording(self: *Self, view: ?Recording.View) void {
    if (std.meta.eql(self.recording, view)) return;
    self.recording = view;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        panel.recording = view;
        panel.refresh(self.vm);
    };
    if (self.overlay) |*overlay| self.refreshTransient(&overlay.panel);
}

/// The portal owns this snapshot; only a published session has a ticket.
pub fn setScreenCast(self: *Self, ticket: ?u64) void {
    if (self.screencast == ticket) return;
    self.screencast = ticket;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        panel.screencast = ticket;
        panel.refresh(self.vm);
    };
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
            var role = layerRole(spec, "wayspot-notification");
            role.output = output;
            const surface = try Window.Surface.create(self.display, .{ .width = spec.width, .height = spec.height }, .{ .layer = role });
            panel.* = .{
                .allocator = self.allocator,
                .config = spec,
                .surface = surface,
                .presentation = .{ .allocator = self.allocator, .renderer = self.renderer },
                .output_len = name.len,
                .notifications = self.notifications,
                .recording = self.recording,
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
                const hit = panel.presentation.painted.hitAt(button.at.x.toDouble(), button.at.y.toDouble());
                const action = if (hit) |value| value.target else null;
                // A press can span a replacement or a compositor resize. Both
                // ends must refer to the exact active, painted dismiss target.
                if (button.pressed) {
                    panel.pressed = if (action != null and action.? == .notification_dismiss and
                        action.?.notification_dismiss == generation and currentAction(&panel.view, action.?)) hit else null;
                } else {
                    if (Hit.release(&panel.pressed, hit) != null and action != null and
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
            panel.presentation.present();
            self.banner_deadline = null;
        },
        else => {},
    }
}

/// Consume fresh demand from all mapped views, not a process-lifetime latch.
pub fn takeAppsRequest(self: *Self) bool {
    var requested = false;
    if (self.popup) |*live| if (live.active().takeAppsRequest()) {
        requested = true;
    };
    if (self.overlay) |*live| if (live.panel.takeAppsRequest()) {
        requested = true;
    };
    if (self.banner) |panel| if (panel.takeAppsRequest()) {
        requested = true;
    };
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.takeAppsRequest()) requested = true;
    };
    return requested;
}

/// Rebind every borrowed catalogue before the resident releases its predecessor.
pub fn setApps(self: *Self, catalogue: *const Applications.Discovery, apps: []const Applications.SearchResults.Row) void {
    if (self.catalogue == catalogue) return;
    self.catalogue = catalogue;
    self.apps = apps;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        panel.replaceApps(catalogue, apps);
        if (panel.view.apps) panel.refresh(self.vm);
    };
    if (self.popup) |*live| {
        live.panel.replaceApps(catalogue, apps);
        for (live.children[0..live.depth]) |child| child.replaceApps(catalogue, apps);
        if (live.active().view.apps) self.refreshPopup();
    }
    if (self.overlay) |*live| {
        live.panel.replaceApps(catalogue, apps);
        if (live.panel.view.apps) self.refreshTransient(&live.panel);
    }
    if (self.banner) |panel| {
        panel.replaceApps(catalogue, apps);
        if (panel.view.apps) panel.refresh(self.vm);
    }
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
    if (self.latest_report) |report| report.deinit();
    self.latest_report = null;
    self.displays = null;
    self.refreshDisplayWindows();
    Snowman.close(self.receipt);
    self.watch = -1;
    self.receipt = -1;
    self.endpoint = null;
    self.closePortalPrompt();
    if (self.overlay) |*live| if (live.panel.view.displays) self.refreshTransient(&live.panel);
    self.deadline = null;
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        panel.snapshot = null;
        panel.pressed = null;
        if (panel.view.snowman) panel.refresh(self.vm);
    };
    if (self.popup) |*live| if (live.active().view.snowman) self.refreshPopup();
}

fn subscribe(self: *Self, env: *const std.process.Environ.Map, modes: bool) !void {
    const endpoint = try Snowman.Endpoint.init(env, (try self.displayPoll()).fd);
    const watch = try endpoint.subscribe(self.allocator, modes);
    Snowman.close(self.watch);
    self.watch = watch;
    self.endpoint = endpoint;
    self.watch_modes = modes;
    self.watch_modes_pending = true;
}

/// Retire a command receipt; only the watch changes displayed state.
pub fn receiveCommand(self: *Self) !void {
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
    try self.pending_command.check(self.allocator, receipt);
}

const Transient = struct { view: *Panel, keyboard: *Panel };

fn activeTransient(self: *Self) ?Transient {
    if (self.overlay) |*live| return .{ .view = &live.panel, .keyboard = &live.panel };
    if (self.popup) |*live| return .{ .view = live.active(), .keyboard = live.parent };
    return null;
}

fn refreshTransient(self: *Self, panel: *Panel) void {
    if (!panel.standalone) return self.refreshPopup();
    panel.recording = self.recording;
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
        parent.lease.deadline = now + 31_000;
    } else if (self.beginClipboardRequest(.restore, &packet, now + 30_000)) {
        clip.status = .restoring;
        parent.lease.deadline = now + 31_000;
    } else clip.status = .refused;
    self.refreshTransient(panel);
}

fn clipboardReady(status: Snapshot.ClipboardView.Status) bool {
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
    owner.lease.deadline = now + 15_000;
    self.refreshTransient(view);
}

fn draftKey(self: *Self, view: *Panel, panel: *Panel, key: Shell.Key, now: u64) void {
    const clip = if (view.clipboard) |*state| state else return;
    const draft = clip.draft orelse return;
    if (!view.presentation.painted.contains(.{ .clipboard_cancel = 0 })) return;
    panel.lease.deadline = now + draft_idle_ms;
    if (key.alt or key.logo) return;
    if (same(key.name, "Escape") and !key.pressed) {
        self.cancelDraft(view, panel, now);
        return;
    }
    if (clip.status != .draft_ready) return;
    if (key.control and (same(key.name, "s") or same(key.name, "S"))) {
        if (!key.pressed and view.presentation.painted.contains(.{ .clipboard_save = 0 })) self.saveDraft(view, now);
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
            owner.lease.deadline = now + draft_idle_ms;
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
    owner.lease.deadline = now + 15_000;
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
            live.keyboard.lease.deadline = now + 15_000;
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
            live.keyboard.lease.deadline = now + 15_000;
            if (packet.len > 1 and packet[0] == Draft.read_tag) initialized: {
                const draft = live.view.allocator.create(ClipboardEditor) catch break :initialized;
                draft.init(key, packet[1..]) catch {
                    live.view.allocator.destroy(draft);
                    break :initialized;
                };
                clip.draft = draft;
                clip.status = .draft_ready;
                live.keyboard.lease.deadline = now + draft_idle_ms;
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
                live.keyboard.lease.deadline = now + 15_000;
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
                        live.keyboard.lease.deadline = now + 15_000;
                    },
                    .draft => |key| {
                        if (self.beginDraftRead(key, now)) return;
                        clip.status = .draft_unavailable;
                        live.keyboard.lease.deadline = now + 15_000;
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

fn translateKey(key: *const wattle.input.Key, expose_text: bool, in_draft: bool, storage: []u8) ?Shell.Key {
    const text = if (key.pressed and expose_text) key.utf8() else "";
    if (in_draft and key.compose_consumed and text.len == 0) return null;
    const name = Window.InputOwner.keyName(key.symbol, storage) orelse if (in_draft or text.len != 0) "" else return null;
    return .{
        .name = name,
        .text = text,
        .pressed = key.pressed,
        .repeated = !in_draft and key.repeated,
        .shift = key.modifiers.shift,
        .control = key.modifiers.control,
        .alt = key.modifiers.alt,
        .logo = key.modifiers.logo,
    };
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
    // Consent can be a key on an already-painted rectangle: no invalidation
    // or round trip is otherwise required to wake the portal owner.
    if (self.portal_intent != null) return 0;
    var timeout: ?u64 = self.startup_deadline orelse self.deadline;
    if (self.hover_tip) |tip| if (tip.due) |end| {
        timeout = @min(timeout orelse end, end);
    };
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
    var visible_count: usize = 0;
    for (&self.windows) |*slot| if (slot.*) |*window| {
        if (window.surface.closed or self.display.input.hasFor(window.surface.surface)) return 0;
        if (window.surface.presents == 0) timeout = @min(timeout orelse window.ready_by, window.ready_by) else visible_count += 1;
    };
    if (visible_count != self.window_names.len) return 0;
    if (self.overlay) |*live| {
        if (live.retire or self.display.input.hasFor(live.panel.surface.surface)) return 0;
        if (live.panel.surface.presents == 0) timeout = @min(timeout orelse live.ready_by, live.ready_by);
        if (live.panel.lease.deadline) |end| timeout = @min(timeout orelse end, end);
    }
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (self.display.input.hasFor(panel.surface.surface)) return 0;
        if (panel.lease.deadline) |end| timeout = @min(timeout orelse end, end);
    };
    return if (timeout) |end| end -| now else null;
}

fn resolveLayers(self: *Self, plan: ?Shell.Plan, vm: *Shell.Runtime) !?Shell.Layers {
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
    var layers: Shell.Layers = switch (plan orelse return .{ .count = 0 }) {
        .one => |spec| blk: {
            if (spec.output) |name| if (self.display.outputNamed(name) == null) return null;
            var single: Shell.Layers = .{ .count = 1 };
            single.items[0] = spec;
            break :blk single;
        },
        .outputs => |factory| try Shell.plan(vm, self.allocator, factory, outputs[0..count]),
    };
    if (self.displays) |*layout| for (layers.items[0..layers.count]) |*spec| {
        if (spec.follow_output_gap) spec.margin = outputGap(layout, spec.output orelse outputs[0].name, spec) orelse spec.margin;
    };
    return layers;
}

fn outputGap(layout: *const Snowman.Displays, name: []const u8, bar: *const Shell.Layer) ?u8 {
    for (layout.rows()) |monitor| {
        const output = monitor.output orelse continue;
        if (!same(monitor.name, name)) continue;
        const gap = output.gap orelse return null;
        // Keep at least one logical pixel on a filled edge. A zero configure
        // would instead invite the client to choose its own size.
        const horizontal = bar.edge == .top or bar.edge == .bottom;
        const length = if (horizontal) output.bounds.width else output.bounds.height;
        const room = if (horizontal) output.bounds.height -| bar.height else output.bounds.width -| bar.width;
        const limit = if (bar.fill_width or bar.fill_height) (length -| 1) / 2 else length;
        return @intCast(@min(gap, limit, room));
    }
    return null;
}

// Commit just the anchored margins, never the reservation or the Lua plan.
// The layer configure supplies its new size; existing popups keep their parent.
fn followOutputGap(panel: *Panel, layout: *const Snowman.Displays) !void {
    const gap = outputGap(layout, panel.output[0..panel.output_len], &panel.config) orelse return;
    if (gap == panel.config.margin or panel.surface.closed) return;
    const layer = panel.surface.layer orelse return error.RoleUnavailable;
    var next = panel.config;
    next.margin = gap;
    const margins = layerRole(next, "wayspot-shell").margin;
    const requests = panel.surface.display.conn.requests();
    try layer.setMargin(requests, margins[0], margins[1], margins[2], margins[3]);
    try panel.surface.surface.commit(requests);
    panel.config.margin = gap;
}

fn firstOutput(self: *const Self) ?[]const u8 {
    for (self.display.outputSnapshot()) |slot| {
        const output = slot orelse continue;
        if (output.name.len != 0 and output.name.len <= 96) return output.name;
    }
    return null;
}

// Lifecycle does not pick the level, anchors or reservation of an authored layer.
fn layerRole(spec: Shell.Layer, namespace: [:0]const u8) @FieldType(Window.Role, "layer") {
    const horizontal = spec.edge == .top or spec.edge == .bottom;
    const vertical = spec.edge == .left or spec.edge == .right;
    const anchor: @FieldType(@FieldType(Window.Role, "layer"), "anchor") = .{
        .top = spec.cover_output or spec.edge == .top or spec.fill_height or (vertical and spec.alignment == .start),
        .right = spec.cover_output or spec.edge == .right or spec.fill_width or (horizontal and spec.alignment == .end),
        .bottom = spec.cover_output or spec.edge == .bottom or spec.fill_height or (vertical and spec.alignment == .end),
        .left = spec.cover_output or spec.edge == .left or spec.fill_width or (horizontal and spec.alignment == .start),
    };
    const margin: i32 = @intCast(spec.margin);
    return .{
        .namespace = namespace,
        .level = switch (spec.level) {
            .background => .background,
            .bottom => .bottom,
            .top => .top,
            .overlay => .overlay,
        },
        .anchor = anchor,
        // Layer-shell adds the anchored outer margin to the zone itself.
        .exclusive_zone = if (spec.cover_output) -1 else if (spec.reserve) if (spec.edge) |edge| @intCast(spec.reserve_gap + switch (edge) {
            .top, .bottom => spec.height,
            .left, .right => spec.width,
        }) else 0 else 0,
        .alpha = spec.transparent or spec.hasFrameFinish(),
        .keyboard = .none,
        .keyboard_mutable = spec.on_key != null or spec.popup != null,
        .margin = .{
            if (anchor.top) margin else 0,
            if (anchor.right) margin else 0,
            if (anchor.bottom) margin else 0,
            if (anchor.left) margin else 0,
        },
        .fill_width = spec.cover_output or spec.fill_width,
        .fill_height = spec.cover_output or spec.fill_height,
    };
}

fn outputIds(self: *const Self) [Window.output_capacity]?Window.OutputId {
    var ids: [Window.output_capacity]?Window.OutputId = @splat(null);
    for (self.display.outputSnapshot(), &ids) |slot, *id| if (slot) |output| {
        if (output.name.len != 0 and output.name.len <= 96) id.* = output.id;
    };
    return ids;
}

fn findPanel(self: *Self, id: Window.OutputId) ?*Panel {
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.output_id == id) return panel;
    };
    return null;
}

fn retirePanel(self: *Self, slot: *?Panel) void {
    const panel = &slot.*.?;
    if (self.hover_tip) |tip| if (tip.target.surface == panel.surface.surface.stamp) {
        self.dismissTooltip();
        self.hover_tip = null;
    };
    if (self.popupPanel(panel) != null) self.closePopup();
    panel.close();
    slot.* = null;
}

fn mount(self: *Self) !bool {
    self.output_ids = self.outputIds();
    return self.syncPanels();
}

fn syncPanels(self: *Self) !bool {
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.surface.closed or (panel.output_id != null and
            std.mem.indexOfScalar(?Window.OutputId, &self.output_ids, panel.output_id) == null))
            self.retirePanel(slot);
    };

    const layers = (try self.resolveLayers(self.plan, self.vm)) orelse return false;
    const owned = if (self.plan) |value| value == .outputs else false;
    var adopted: [Shell.max_layers]bool = @splat(false);
    defer if (owned) {
        for (layers.items[0..layers.count], adopted[0..layers.count]) |spec, live| {
            if (!live) spec.release(self.allocator, &self.vm.vm);
        }
    };

    const default_output = self.firstOutput() orelse return false;
    const snapshot = self.display.outputSnapshot();
    var ids: [Shell.max_layers]Window.OutputId = undefined;
    for (layers.items[0..layers.count], ids[0..layers.count]) |spec, *id| {
        const name = spec.output orelse default_output;
        id.* = for (snapshot) |entry| {
            const output = entry orelse continue;
            if (same(output.name, name)) break output.id;
        } else return error.LayerOutputMissing;
    }
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.output_id) |id| if (std.mem.indexOfScalar(Window.OutputId, ids[0..layers.count], id) == null) {
            self.retirePanel(slot);
        };
    };
    for (layers.items[0..layers.count], ids[0..layers.count], adopted[0..layers.count]) |spec, id, *live| {
        if (self.findPanel(id)) |existing| {
            if (sameRole(existing.config, spec)) {
                if (!owned) continue;
                if (!optionalTextEqual(existing.config.monospace_font, spec.monospace_font))
                    existing.presentation.resetPainters();
                if (self.popup) |*popup| {
                    if (popup.parent == existing and popup.previous_plan == null) {
                        if (existing.plan_vm) |vm| {
                            popup.previous_plan = .{ .vm = vm, .spec = existing.config };
                            existing.plan_vm = null;
                        }
                    }
                }
                existing.releasePlan();
                existing.config = spec;
                existing.plan_vm = self.vm;
                existing.refresh(self.vm);
                live.* = true;
                continue;
            }
            for (&self.panels) |*slot| if (slot.*) |*panel| {
                if (panel == existing) {
                    self.retirePanel(slot);
                    break;
                }
            };
        }
        const name = spec.output orelse default_output;
        const output = self.display.outputNamed(name) orelse return error.LayerOutputMissing;
        var role = layerRole(spec, "wayspot-shell");
        role.output = output;
        const slot = for (&self.panels) |*slot| {
            if (slot.* == null) break slot;
        } else return error.LayerLimit;
        const surface = try Window.Surface.create(self.display, .{ .width = spec.width, .height = spec.height }, .{ .layer = role });
        var panel: Panel = .{
            .allocator = self.allocator,
            .config = spec,
            .surface = surface,
            .presentation = .{ .allocator = self.allocator, .renderer = self.renderer },
            .output_len = name.len,
            .output_id = id,
            .plan_vm = if (owned) self.vm else null,
            .displays = &self.displays,
            .snapshot = if (self.latest_report) |report| report.project(name) else null,
            .recording = self.recording,
            .screencast = self.screencast,
            .notifications = self.notifications,
            .apps = self.apps,
            .catalogue = self.catalogue,
            .app_icons = self.app_icons,
            .tray_snapshot = self.tray_snapshot,
            .tray_feed = if (self.tray_snapshot != null) self.tray_feed else null,
        };
        @memcpy(panel.output[0..name.len], name);
        slot.* = panel;
        live.* = true;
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
        std.log.warn("desktop command receipt timed out", .{});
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
    if (self.mounted and !self.staging) {
        const current = self.outputIds();
        if (!std.meta.eql(current, self.output_ids)) {
            self.output_ids = current;
            if (self.syncPanels()) |_| {} else |err| std.log.warn("Lua output reconciliation rejected: {t}", .{err});
        }
    }
    if (self.startup_deadline) |end| {
        if (self.mounted) self.startup_deadline = null else if (now >= end) return error.LayerNotReady;
    }
    var needs_modes = if (self.overlay) |*live| live.panel.view.displays else false;
    var needs_watch = needs_modes;
    if (self.popup) |*live| {
        needs_watch = needs_watch or live.active().view.snowman;
        needs_modes = needs_modes or live.active().view.displays;
    }
    for (&self.panels) |*slot| if (slot.*) |*panel| {
        if (panel.config.follow_output_gap) {
            needs_watch = true;
            if (self.displays) |*layout| try followOutputGap(panel, layout);
        }
        if (panel.surface.logical) |extent| {
            if (!std.meta.eql(panel.extent, @as(?Window.Extent, extent))) {
                panel.extent = extent;
                if (!panel.config.follow_output_gap and self.popupPanel(panel) != null) {
                    panel.lease.after_leave = null;
                    self.closePopup();
                    try self.leaveKeyboard(panel, null, now);
                }
                panel.refresh(self.vm);
            }
        }
        needs_watch = needs_watch or panel.view.snowman;
        needs_modes = needs_modes or panel.view.displays;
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
                self.retirePanel(slot);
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
    // A window may be the only reader or switch to Displays on this turn.
    if (self.turnWindows(now)) {
        needs_modes = true;
        needs_watch = true;
    }
    if ((!self.watch_attempted and needs_watch) or (self.watch >= 0 and needs_modes != self.watch_modes_requested)) {
        self.watch_attempted = true;
        self.watch_modes_requested = needs_modes;
        self.subscribe(env, needs_modes) catch |err| std.log.info("layer Snowman data unavailable: {t}", .{err});
    }
    if (self.activeTransient() == null) if (self.paste) |*paste| paste.cancel();
    // Input may change the query without invalidating the surface. Launch
    // that request in this turn, before the event loop can sleep.
    if (self.activeTransient()) |live| self.requestClipboardList(live.view, now);
    self.requestClipboardPreview(now);
    self.turnTooltip(now) catch |err| {
        self.dismissTooltip();
        std.log.info("hover label unavailable: {t}", .{err});
    };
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
    const snapshot = if (panel.snapshot) |*value| value else return;
    if (!eligibleFocus(&panel.presentation.painted, snapshot, target)) return;
    self.submit(snapshot.incarnation, .{ .focus = target }, now);
}

fn submit(self: *Self, incarnation: [32]u8, command: Snowman.Command, now: u64) void {
    if (self.receipt >= 0) return;
    const endpoint = self.endpoint orelse return;
    self.receipt = endpoint.submit(self.allocator, incarnation, command) catch |err| {
        std.log.warn("desktop command not sent: {t}", .{err});
        return;
    };
    self.pending_command = command;
    self.deadline = now + 1000;
}

fn sendAction(self: *Self, panel: *const Panel, intent: Shell.Action, now: u64) void {
    if (!panel.presentation.painted.contains(intent)) return;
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
                for (panel.presentation.painted.items[0..panel.presentation.painted.count]) |hit| {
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
        .screencast_stop => |ticket| {
            if (self.staging or self.screencast != ticket) return;
            self.screencast_stop = ticket;
        },
        .recording => |action| {
            if (self.staging or self.recording == null or self.recording_intent != null) return;
            self.recording_intent = action;
            if (action == .start) if (self.overlay) |*live| {
                if (panel == &live.panel) live.retire = true;
            };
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
        .portal_region => |choice| {
            const request = panel.portal_request orelse return;
            if (request.ticket != choice.ticket or !request.area_enabled or !Portal.permits(request.target, .area) or
                panel.region != null or self.portal_intent != null or !panel.portal_screens.contains(choice.output)) return;
            self.portal_intent = .{ .begin_region = .{ .ticket = choice.ticket, .output = choice.output } };
        },
        .portal_region_capture => |ticket| {
            const request = panel.portal_request orelse return;
            if (request.ticket != ticket or !request.area_enabled or !Portal.permits(request.target, .area) or self.portal_intent != null) return;
            const drag = if (panel.region) |*value| value else return;
            const crop = drag.crop() orelse return;
            const painted = panel.painted_crop orelse return;
            if (!std.meta.eql(crop, painted) or !self.regionStillCurrent(crop.target)) return;
            const snapshot = panel.snapshot orelse return;
            self.portal_intent = .{ .approve = .{ .ticket = ticket, .source = .{ .region = crop }, .incarnation = snapshot.incarnation } };
        },
        .portal_cancel => |ticket| {
            const request = panel.portal_request orelse return;
            if (request.ticket == ticket and self.portal_intent == null) self.portal_intent = .{ .cancel = ticket };
        },
        .output_gap, .keyboard_capture, .popup_toggle, .surface_toggle, .window_move, .window_resize, .window_close, .window_action, .clipboard_restore, .clipboard_pin, .clipboard_unpin, .clipboard_remove, .clipboard_edit, .clipboard_save, .clipboard_cancel, .clipboard_caret, .search_caret => {}, // Surface actions are handled by their parent.

    }
}

/// Only the portal owner retires a consent surface; do not release its
/// keyboard lease before handing the exact painted choice to that owner.
fn portalAction(action: Shell.Action) bool {
    return switch (action) {
        .portal_approve, .portal_screen, .portal_region, .portal_region_capture, .portal_cancel => true,
        else => false,
    };
}

fn currentAction(frame: *const Shell.Frame, action: Shell.Action) bool {
    for (frame.tree.nodes[0..frame.tree.count]) |*node| {
        if (node.action) |candidate| if (std.meta.eql(candidate, action)) return true;
    }
    return false;
}

fn requestKeyboard(self: *Self, panel: *Panel, mode: ?Shell.Capture, now: u64) !void {
    if (self.overlay != null and !panel.standalone) return;
    for (&self.panels) |*slot| if (slot.*) |*other| {
        if (other.lease.phase != .idle) return;
    };
    if (panel.surface.presents == 0 or self.receipt >= 0) return;
    self.dismissTooltip();
    try panel.surface.setLayerKeyboard(true);
    panel.lease.requested(mode, now);
}

fn leaveKeyboard(self: *Self, panel: *Panel, target: ?Shell.Action, now: u64) !void {
    if (panel.lease.phase == .idle or panel.lease.phase == .releasing) return;
    self.display.input.cancelActiveRepeat();
    try panel.surface.setLayerKeyboard(false);
    panel.lease.beginRelease(target, now);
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
        if (panel.config.popup == null or panel.lease.phase != .idle or !currentAction(&panel.view, .popup_toggle)) continue;
        for (panel.presentation.painted.items[0..panel.presentation.painted.count]) |hit| {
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

fn popupPlacement(edge: View.Edge, panel: Window.Extent, anchor: render.Rect, tray: bool, at_edge: bool) Window.PopupPlacement {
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

fn dismissTooltip(self: *Self) void {
    if (self.hover_tip) |*tip| tip.dismiss();
}

fn turnTooltip(self: *Self, now: u64) !void {
    if (self.staging or self.popup != null or self.overlay != null or self.portal_prompt != null) {
        self.dismissTooltip();
        return;
    }
    for (&self.panels) |*slot| {
        const panel = if (slot.*) |*value| value else continue;
        if (panel.surface.closed or panel.viewport_unpainted or panel.lease.phase != .idle) continue;
        const extent = panel.extent orelse continue;
        const edge = panel.config.edge orelse continue;
        const target = Tooltip.target(panel.surface.surface.stamp, &panel.presentation.painted, panel.pointer) orelse continue;
        if (self.hover_tip == null or !std.meta.eql(self.hover_tip.?.target, target)) {
            self.dismissTooltip();
            self.hover_tip = .{ .target = target, .due = now +| 550 };
        }
        const tip = &self.hover_tip.?;
        if (tip.due) |due| {
            if (now < due) return;
            tip.due = null;
            var placement = popupPlacement(edge, extent, target.bounds, true, true);
            switch (edge) {
                .top => placement.offset.y = 6,
                .bottom => placement.offset.y = -6,
                .left => placement.offset.x = 6,
                .right => placement.offset.x = -6,
            }
            tip.popup = try Tooltip.Popup.open(self.allocator, self.renderer, panel.surface, placement, target.name);
        }
        if (tip.popup) |*popup| if (!try popup.draw()) tip.dismiss();
        return;
    }
    self.dismissTooltip();
    self.hover_tip = null;
}

fn openPopup(self: *Self, parent: *Panel, anchor: render.Rect, now: u64) !void {
    try self.openAnchoredPopup(parent, anchor, null, now);
}

fn openAnchoredPopup(self: *Self, parent: *Panel, anchor: render.Rect, tray_item: ?u32, now: u64) !void {
    if (self.popup != null or self.overlay != null or parent.lease.phase != .idle) return;
    const spec = parent.config.popup orelse return;
    self.dismissTooltip();
    const extent = parent.extent orelse return error.LayerNotReady;
    const edge = parent.config.edge orelse return error.InvalidPopupParent;
    const gutter: PopupGutter = .{ .edge = edge, .size = spec.gap orelse 0 };
    const placement = popupPlacement(edge, extent, anchor, tray_item != null, spec.gap != null);
    const height = if (tray_item != null) self.trayPopupHeight(parent, spec, 0) else spec.height;
    const config = spec.layer(height);
    const outer = gutter.surface(spec.width, height);
    const surface = try Window.Surface.create(self.display, .{ .width = outer.width, .height = outer.height }, .{ .layer_popup = .{
        .parent = parent.surface,
        .placement = placement,
        .keyboard = .parent,
        .alpha = gutter.size != 0 or config.hasFrameFinish(),
    } });
    self.requestKeyboard(parent, null, now) catch |err| {
        surface.destroy() catch |close_err| std.log.warn("popup retirement: {t}", .{close_err});
        return err;
    };
    if (parent.lease.phase != .requesting) {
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
        .presentation = .{ .allocator = self.allocator, .renderer = self.renderer },
        .popup_visible = true,
        .clipboard = .{ .base = self.clipboard_base, .session = self.clipboard_base },
    } };
    self.clipboard_base += ClipboardList.capacity;
    parent.popup_visible = true;
    parent.refresh(self.vm);
}

fn paintedTrayAnchor(parent: *const Panel, item: u32) ?render.Rect {
    for (parent.presentation.painted.items[0..parent.presentation.painted.count]) |hit| {
        if (trayMenu(hit) == item) return hit.bounds;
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
    if (self.overlay != null or parent.lease.phase != .idle) return;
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
        const available = switch (parent.config.edge orelse return requested) {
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
    // Keep the root over its painted icon even while a submenu has focus.
    if (live.depth != 0 and !std.meta.eql(anchor, live.anchor)) {
        const root = live.panel.surface;
        const extent = root.logical orelse return;
        const placement = popupPlacement(parent.config.edge.?, parent.extent.?, anchor, true, parent.config.popup.?.gap != null);
        try root.repositionPopup(extent, placement);
        live.anchor = anchor;
    }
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
                    .presentation = .{ .allocator = self.allocator, .renderer = self.renderer },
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
                popupPlacement(parent.config.edge orelse return error.InvalidPopupParent, parent.extent orelse return error.LayerNotReady, anchor, true, spec.gap != null)
            else
                panel.tray_placement.?;
            const extent = if (panel.popup_gutter) |gutter| outer: {
                const size = gutter.surface(panel.config.width, height);
                break :outer Window.Extent{ .width = size.width, .height = size.height };
            } else Window.Extent{ .width = panel.config.width, .height = height };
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
    if (keyboard.lease.phase != .focused or delta == 0 or clipboardBusy(panel)) return;
    const callback = panel.config.on_scroll orelse return;
    const moved = Shell.onScroll(self.vm, callback, delta) catch |err| {
        std.log.info("surface wheel ignored: {t}", .{err});
        return;
    };
    if (!moved) return;
    panel.pressed = null;
    panel.movePointer(null);
    panel.viewport_unpainted = true;
    keyboard.lease.after_paint = null;
    keyboard.lease.deadline = now + 15_000;
    if (panel == keyboard) panel.refresh(self.vm) else self.refreshPopup();
}

fn turnPopup(self: *Self, now: u64) !void {
    const live = if (self.popup) |*value| value else return;
    const parent = live.parent;
    self.turnTrayMenu(live) catch |err| {
        std.log.info("tray menu retired: {t}", .{err});
        self.closePopup();
        parent.lease.after_leave = null;
        try self.leaveKeyboard(parent, null, now);
        return;
    };
    const panel = live.active();
    const surface = panel.surface;
    if (surface.closed) {
        self.closePopup();
        parent.lease.after_leave = null;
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
                    parent.lease.after_leave = null;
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
                const body = gutter.content(.{ .width = extent.width, .height = extent.height });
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
                if (button.code != 272 or parent.lease.phase != .focused or panel.viewport_unpainted or clipboardBusy(panel)) continue;
                const hit = panel.presentation.painted.hitAt(button.at.x.toDouble(), button.at.y.toDouble());
                if (button.pressed) {
                    panel.pressed = hit;
                    continue;
                }
                const clicked = Hit.release(&panel.pressed, hit) orelse continue;
                const target = clicked.target;
                if (!currentAction(&panel.view, target) or target == .keyboard_capture) continue;
                if (target == .search_caret) {
                    self.placeSearchCaret(panel, parent, clicked, button.at.x.toDouble(), now);
                    continue;
                }
                if (target == .clipboard_caret) {
                    self.placeDraftCaret(panel, parent, clicked, button.at.x.toDouble(), now);
                    continue;
                }
                if (target == .tray_navigate) {
                    self.sendAction(panel, target, now);
                    parent.lease.deadline = now + 15_000;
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
            parent.lease.after_leave = null;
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
    if (clip.status != .draft_ready or field.revision != draft.revision) return;
    const dimensions = panel.extent orelse return;
    const inspected = draft.view(dimensions.width, dimensions.height);
    const line = for (inspected.lines[0..inspected.len]) |*candidate| {
        if (candidate.number == hit.target.clipboard_caret) break candidate;
    } else return;
    const byte = panel.presentation.textOffset(hit, line.slice(), x) orelse return;
    const source = line.source(byte) orelse return;
    draft.click(source) catch return;
    self.display.input.cancelActiveRepeat();
    owner.lease.deadline = now + draft_idle_ms;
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
    if (live.keyboard.lease.phase != .focused or !live.view.search_active or clipboardBusy(live.view)) {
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
    if (!view.search_active or view.search.revision != field.revision) return;
    const byte = view.presentation.textOffset(hit, view.search.text(), x) orelse return;
    view.search.jump(byte, false) catch return;
    owner.lease.after_paint = null;
    owner.lease.deadline = now + 15_000;
    self.display.input.cancelActiveRepeat();
    self.refreshTransient(view);
}

fn afterPresent(self: *Self, view: *Panel, keyboard: *Panel, now: u64) !void {
    view.presentation.present();
    view.viewport_unpainted = false;
    view.painted_preview = view.view.clipboard_preview;
    view.painted_crop = view.view_crop;
    const pending = keyboard.lease.after_paint orelse return;
    if (view.awaitsPaintedPreview(pending.action)) return;
    keyboard.lease.after_paint = null;
    if (keyboard.lease.phase != .focused or !view.presentation.painted.contains(pending.action) or
        !currentAction(&view.view, pending.action)) return;
    if (!self.activateClipboard(view, keyboard, pending.action, pending.at, now))
        try self.leaveKeyboard(keyboard, pending.action, now);
}

fn keyboardLeft(self: *Self, panel: *Panel, now: u64) !void {
    if (panel.lease.phase == .focused or panel.lease.phase == .requesting) try panel.surface.setLayerKeyboard(false);
    const target = panel.lease.left();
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
    switch (panel.lease.expire(now)) {
        .none => {},
        .release => try self.leaveKeyboard(panel, null, now),
        .retire => {
            if (panel.standalone) {
                self.overlay.?.retire = true;
                return;
            }
            if (self.popupPanel(panel) != null) self.closePopup() else panel.refresh(self.vm);
        },
    }
    for (0..64) |_| {
        const event = self.display.input.popDeliveryFor(surface.surface) orelse break;
        if (event != .input or self.staging) continue;
        switch (event.input.value) {
            .keyboard_enter => if (panel.lease.entered(panel.region != null, now)) {
                if (self.popupPanel(panel) != null) self.refreshPopup() else panel.refresh(self.vm);
            },
            .keyboard_leave => if (panel.lease.phase != .idle) {
                try self.keyboardLeft(panel, now);
                if (panel.standalone) return;
            },
            .key => |key| {
                if (panel.lease.phase != .focused) continue;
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
                const expose_text = panel.lease.mode != null or view != panel or panel.standalone or policy == .text;
                var storage: [64]u8 = undefined;
                const authored = translateKey(&key, expose_text, in_draft, &storage) orelse continue;
                if (in_draft) {
                    const status = view.clipboard.?.status;
                    self.draftKey(view, panel, authored, now);
                    if (key.pressed and !key.repeated and repeatable and status == .draft_ready)
                        try self.armRepeat(event.input, now);
                    continue;
                }
                const input = authored.text;
                // A popup may recognize a modifier chord on press, but decide
                // to release its lease only after the chord's key has gone up.
                const shortcut_press = key.pressed and (view != panel or panel.standalone) and key.modifiers.logo;
                if (view.search_active and (!key.compose_consumed or input.len != 0)) {
                    const edit = view.search.input(authored);
                    if (edit == .handled) {
                        self.display.input.cancelActiveRepeat();
                        continue;
                    }
                    if (edit != .none) {
                        panel.lease.after_paint = null;
                        panel.lease.deadline = now + 15_000;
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
                panel.lease.renew(panel.region != null, now);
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
                        if (panel.lease.after_paint) |pending| if (pending.action == .clipboard_restore) {
                            panel.lease.after_paint = null;
                        };
                        // A fresh consent highlight must be presented before
                        // Enter can authorize the newly selected target.
                        if (view.portal_request != null) view.viewport_unpainted = true;
                        view.refresh(self.vm);
                        if (key.pressed and !key.repeated and repeatable)
                            try self.armRepeat(event.input, now);
                    },
                    .leave => try self.leaveKeyboard(panel, null, now),
                    .activate => |target| {
                        if (view.viewport_unpainted) continue;
                        if (target == .keyboard_capture or target == .popup_toggle or target == .surface_toggle or !currentAction(&view.view, target)) continue;
                        if (view.presentation.painted.contains(target) and !view.awaitsPaintedPreview(target)) {
                            if (target == .tray_navigate or portalAction(target)) {
                                self.sendAction(view, target, now);
                                continue;
                            }
                            if (!self.activateClipboard(view, panel, target, now, now))
                                try self.leaveKeyboard(panel, target, now);
                        } else if (target == .app_launch or target == .clipboard_restore) {
                            // Fast Enter waits for the matching result to actually be presented.
                            panel.lease.after_paint = .{ .action = target, .at = now };
                        }
                    },
                }
            },
            .pointer_enter => |ent| panel.movePointer(.{ ent.at.x.toDouble(), ent.at.y.toDouble() }),
            .motion => |motion| {
                const x = motion.at.x.toDouble();
                const y = motion.at.y.toDouble();
                panel.movePointer(.{ x, y });
                if (panel.region) |*drag| if (drag.move(x, y)) {
                    panel.lease.deadline = null;
                    panel.refresh(self.vm);
                };
            },
            .pointer_leave => {
                panel.pressed = null;
                panel.right_pressed = false;
                panel.secondary_pressed = null;
                panel.movePointer(null);
                if (panel.region) |*drag| if (drag.abandon()) panel.refresh(self.vm);
            },
            .axis => |axis| if (axis.axis == .vertical_scroll) self.scrollViewport(panel, panel, axis.value.toDouble(), now),
            .button => |button| {
                if (button.pressed) self.dismissTooltip();
                if (panel.viewport_unpainted) continue;
                if (button.code == 273 and (panel.config.on_key != null or panel.config.popup != null)) {
                    const hit = panel.presentation.painted.hitAt(button.at.x.toDouble(), button.at.y.toDouble());
                    if (button.pressed) {
                        panel.secondary_pressed = if (hit) |target| if (trayMenu(target) != null) target else null else null;
                        if (panel.secondary_pressed != null) continue;
                    } else if (panel.secondary_pressed != null) {
                        if (Hit.release(&panel.secondary_pressed, hit)) |clicked| {
                            self.chooseTrayPopup(panel, trayMenu(clicked).?, now) catch |err|
                                std.log.info("tray menu not opened: {t}", .{err});
                        }
                        continue;
                    }
                    const inside = if (panel.extent) |extent| Presentation.hitContains(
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
                            if (panel.lease.phase == .idle) try self.requestKeyboard(panel, null, now) else try self.leaveKeyboard(panel, null, now);
                        }
                    }
                    continue;
                }
                if (button.code != 272) continue;
                const hit = panel.presentation.painted.hitAt(button.at.x.toDouble(), button.at.y.toDouble());
                if (panel.region) |*drag| {
                    if (panel.lease.phase != .focused) continue;
                    const x = button.at.x.toDouble();
                    const y = button.at.y.toDouble();
                    if (!button.pressed and drag.held) {
                        drag.release(x, y);
                        panel.lease.deadline = null;
                        panel.refresh(self.vm);
                        continue;
                    }
                    if (button.pressed and hit == null) {
                        panel.pressed = null;
                        drag.begin(x, y);
                        panel.lease.deadline = null;
                        panel.refresh(self.vm);
                        continue;
                    }
                }
                if (button.pressed) {
                    panel.pressed = hit;
                    continue;
                }
                const clicked = Hit.release(&panel.pressed, hit);
                if (self.popup) |*live| if (live.tray_item != null) {
                    if (clicked == null or clicked.?.target != .tray_menu) {
                        try self.leaveKeyboard(live.parent, null, now);
                        continue;
                    }
                };
                const action_hit = clicked orelse continue;
                const target = action_hit.target;
                if (!currentAction(&panel.view, target)) continue;
                if (clipboardBusy(panel)) continue;
                if (self.popupPanel(panel)) |child| if (clipboardBusy(child)) continue;
                if (target == .tray_menu and panel.config.popup != null) {
                    self.chooseTrayPopup(panel, target.tray_menu, now) catch |err|
                        std.log.info("tray menu not opened: {t}", .{err});
                } else if (target == .surface_toggle) {
                    self.toggleInvocation(.{
                        .name = target.surface_toggle.name,
                        .launcher = self.fromLauncher(panel, action_hit),
                    }, now) catch |err| std.log.warn("surface toggle refused: {t}", .{err});
                } else if (target == .search_caret) {
                    if (panel.standalone and panel.lease.phase == .focused)
                        self.placeSearchCaret(panel, panel, action_hit, button.at.x.toDouble(), now);
                } else if (target == .clipboard_caret) {
                    if (panel.standalone and panel.lease.phase == .focused)
                        self.placeDraftCaret(panel, panel, action_hit, button.at.x.toDouble(), now);
                } else if (panel.standalone and panel.lease.phase == .focused and self.activateClipboard(panel, panel, target, now, now)) {
                    continue;
                } else if (target == .popup_toggle) {
                    if (self.popupPanel(panel) != null) {
                        try self.leaveKeyboard(panel, null, now);
                    } else self.openPopup(panel, action_hit.bounds, now) catch |err| {
                        std.log.warn("anchored popup unavailable: {t}", .{err});
                    };
                } else if (target == .keyboard_capture) {
                    if (panel.config.on_key != null and panel.lease.phase == .idle) {
                        try self.requestKeyboard(panel, target.keyboard_capture, now);
                    }
                } else if (target == .screencast_stop) {
                    self.sendAction(panel, target, now);
                } else if (portalAction(target)) {
                    // The portal owns picker teardown. Screen capture still
                    // waits for the compositor to acknowledge its destruction.
                    self.sendAction(panel, target, now);
                } else if (panel.lease.phase == .focused) {
                    if (self.popupPanel(panel) != null) {
                        try self.leaveKeyboard(panel, null, now);
                    } else try self.leaveKeyboard(panel, target, now);
                } else if (panel.lease.phase == .idle) self.sendAction(panel, target, now);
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
            } else panel.presentation.present();
        },
        else => {},
    }
}

fn paint(panel: *Panel, frame: Window.Frame) !void {
    const draft = if (panel.clipboard) |clip| clip.draft else null;
    const projected = if (draft) |editor| editor.view(frame.logical.width, frame.logical.height) else null;
    var inputs: [View.max_nodes]Presentation.NodeInput = @splat(.{});
    for (panel.view.tree.nodes[0..panel.view.tree.count], inputs[0..panel.view.tree.count]) |*node, *input| {
        if (node.action) |action| switch (action) {
            .tray_navigate => |nav| input.expanded = nav.direction == .child and panel.open_submenu == nav.direction.child,
            .search_caret => {
                const search = &panel.search_frame;
                const bytes = search.text();
                const selected = try search.editor.selected(bytes);
                input.field = .{ .editable = .{
                    .bytes = bytes,
                    .caret_byte = if (panel.search_focused) @intCast(search.editor.cursor) else null,
                    .selection = if (panel.search_focused) if (selected) |range| .{ @intCast(range.start), @intCast(range.end) } else null else null,
                    .placeholder = node.bytes[0..node.len],
                    .revision = search.revision,
                    .mode = .single,
                } };
            },
            .clipboard_caret => |number| {
                input.field = .unavailable;
                if (projected) |*view| {
                    for (view.lines[0..view.len]) |*line| {
                        if (line.number != number or !std.mem.eql(u8, line.slice(), node.bytes[0..node.len])) continue;
                        input.field = .{ .editable = .{
                            .bytes = line.slice(),
                            .caret_byte = line.caret_byte,
                            .selection = line.selection,
                            .selected_break = line.selected_break,
                            .revision = draft.?.revision,
                            .mode = .{ .multiline = line.source(0) },
                        } };
                        break;
                    }
                }
            },
            else => {},
        };
        input.mask = try Shell.controlMask(node.*, frame.scale);
        if (node.image) |handle| switch (handle) {
            .tray => |id| if (panel.tray_snapshot) |snapshot| if (snapshot.find(id)) |entry| if (entry.pixels) |bytes| {
                input.pixels = .{ .bytes = bytes, .width = entry.width, .height = entry.height };
            },
            .clipboard => |id| if (panel.visible_image) |*image| if (image.handle == id) {
                input.pixels = .{ .bytes = image.raster.pixels, .width = image.raster.size.width, .height = image.raster.size.height };
            },
            .app => |id| if (panel.app_icons) |cache| if (cache.image(id)) |image| {
                input.pixels = .{ .bytes = image.pixels, .width = image.width, .height = image.height };
            },
            else => {},
        };
    }
    try panel.presentation.paint(.{
        .frame_style = if (panel.config.hasFrameFinish()) .{
            .radius = panel.config.radius,
            .corner_style = panel.config.corner_style,
            .border = panel.config.border,
        } else null,
        .transparent = panel.config.transparent,
        .monospace_font = panel.config.monospace_font,
        .view = &panel.view.tree,
        .input = inputs[0..panel.view.tree.count],
        .popup_gutter = panel.popup_gutter,
        .pointer = panel.pointer,
    }, try Presentation.Frame.init(frame.pixels, .{ .width = frame.logical.width, .height = frame.logical.height }, .{ .width = frame.layout.extent.width, .height = frame.layout.extent.height }, frame.layout.stride, frame.scale));
}

test "reopened app views refresh installed and removed applications despite persistent icon demand" {
    const t = std.testing;
    const io = t.io;
    var fixture = t.tmpDir(.{});
    defer fixture.cleanup();
    try fixture.dir.createDirPath(io, "applications");
    var path_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = path_buffer[0..try fixture.dir.realPath(io, &path_buffer)];
    var env = std.process.Environ.Map.init(t.allocator);
    defer env.deinit();
    try env.put("HOME", root);
    try env.put("XDG_DATA_HOME", root);
    try env.put("XDG_DATA_DIRS", "");
    try env.put("PATH", root);

    const entry = "[Desktop Entry]\nType=Application\nExec=example\n";
    try fixture.dir.writeFile(io, .{ .sub_path = "applications/old.desktop", .data = entry ++ "Name=Old Team\nIcon=old\n" });

    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const layer = try t.allocator.create(Self);
    defer t.allocator.destroy(layer);
    layer.* = .{
        .allocator = t.allocator,
        .plan = null,
        .surfaces = &.{},
        .environment = &env,
        .vm = &vm,
        .domain = wattle.Domain.init(1),
        .renderer = undefined,
        .banner_spec = null,
        .startup_deadline = null,
    };

    const panel: Panel = .{
        .allocator = t.allocator,
        .config = undefined,
        .surface = undefined,
        .presentation = undefined,
        .output_len = 0,
    };
    layer.panels[0] = panel;
    const bar = &layer.panels[0].?;
    bar.view.apps = true;
    try t.expect(layer.takeAppsRequest());
    try t.expect(!layer.takeAppsRequest()); // A persistent icon view stays sampled.

    var first = try Applications.discover(t.allocator, io, &env);
    var first_live = true;
    defer if (first_live) first.list.deinit();
    const first_rows = try first.search("", Applications.SearchResults.capacity);
    layer.setApps(&first, first_rows.slice());
    try t.expectEqualStrings("old", bar.catalogue.?.iconName("old.desktop").?);

    layer.overlay = .{ .name = undefined, .panel = panel, .ready_by = 0 };
    var picker = &layer.overlay.?.panel;
    picker.view.apps = true;
    try t.expect(layer.takeAppsRequest()); // New view may request despite bar.
    try t.expect(!layer.takeAppsRequest());
    picker.replaceApps(&first, first_rows.slice());
    var query: Shell.AppQuery = .{ .len = 4 };
    @memcpy(query.bytes[0..4], "Team");
    try t.expect(try picker.updateAppWindow(&first, query, null));
    try t.expectEqualStrings("old.desktop", picker.apps_window.?.slice()[0].id);
    try t.expect(!try picker.updateAppWindow(&first, query, null));
    try t.expect(!layer.takeAppsRequest()); // Searching does not discover.

    try fixture.dir.deleteFile(io, "applications/old.desktop");
    try fixture.dir.writeFile(io, .{ .sub_path = "applications/teams.desktop", .data = entry ++ "Name=Teams for Linux\nIcon=new\n" });
    layer.overlay = null;
    try t.expect(!layer.takeAppsRequest());
    layer.overlay = .{ .name = undefined, .panel = panel, .ready_by = 0 };
    picker = &layer.overlay.?.panel;
    picker.view.apps = true;
    try t.expect(layer.takeAppsRequest());
    picker.replaceApps(&first, first_rows.slice());
    try t.expect(try picker.updateAppWindow(&first, query, null));

    var second = try Applications.discover(t.allocator, io, &env);
    defer second.list.deinit();
    const second_rows = try second.search("", Applications.SearchResults.capacity);
    layer.setApps(&second, second_rows.slice());
    try t.expect(picker.apps_ranking == null and picker.apps_window == null);
    first.list.deinit();
    first_live = false;
    try t.expect(try picker.updateAppWindow(&second, query, null)); // Same query; new ranking.
    try t.expectEqualStrings("teams.desktop", picker.apps_window.?.slice()[0].id);
    try t.expectEqualStrings("Teams for Linux", picker.apps_window.?.slice()[0].name);
    try t.expectEqualStrings("new", bar.catalogue.?.iconName("teams.desktop").?);
    try t.expect(bar.catalogue.?.iconName("old.desktop") == null);
    try t.expect(!layer.takeAppsRequest());

    // A persistent view that stops demanding apps can ask again.
    picker.view.apps = false;
    try t.expect(!layer.takeAppsRequest());
    picker.view.apps = true;
    try t.expect(layer.takeAppsRequest());
    try t.expect(!layer.takeAppsRequest());
}

test "keyboard lease completes an action only after actual leave" {
    const t = std.testing;
    var lease: KeyboardLease = .{};
    const target: Shell.Action = .{ .focus = .{ .kind = .workspace, .id = 4 } };

    try t.expect(!lease.entered(false, 1));
    const mode: Shell.Capture = .{};
    lease.requested(mode, 10);
    try t.expectEqual(.requesting, lease.phase);
    try t.expectEqual(@as(?Shell.Capture, mode), lease.mode);
    try t.expectEqual(@as(?u64, 1010), lease.deadline);
    try t.expect(lease.entered(false, 20));
    try t.expectEqual(@as(?u64, 15020), lease.deadline);
    try t.expect(!lease.entered(false, 25));
    try t.expectEqual(@as(?u64, 15020), lease.deadline);
    lease.after_paint = .{ .action = target, .at = 26 };
    lease.beginRelease(target, 30);
    try t.expectEqual(.releasing, lease.phase);
    try t.expectEqual(@as(?u64, 1030), lease.deadline);
    try t.expect(lease.after_paint == null);
    try t.expectEqual(@as(?Shell.Capture, mode), lease.mode);
    try t.expect(!lease.entered(false, 31));
    try t.expectEqual(@as(?Shell.Action, target), lease.left());
    try t.expectEqual(KeyboardLease{}, lease);
    try t.expect(lease.left() == null);

    // A failed focus request and an unsolicited leave cannot dispatch a target.
    lease.requested(null, 40);
    try t.expectEqual(.none, lease.expire(1039));
    try t.expectEqual(.release, lease.expire(1040));
    lease.beginRelease(target, 1040);
    try t.expect(lease.left() == null);
    lease.requested(null, 2050);
    try t.expect(lease.entered(true, 2051));
    try t.expect(lease.deadline == null);
    try t.expectEqual(.none, lease.expire(999_999));
    try t.expect(lease.left() == null);
    try t.expectEqual(KeyboardLease{}, lease);

    // Closing or resizing the popup may cancel an already queued action.
    lease.requested(null, 2052);
    try t.expect(lease.entered(false, 2053));
    lease.beginRelease(target, 2054);
    lease.after_leave = null;
    try t.expect(lease.left() == null);

    // A timeout discards, rather than confirms, a pending action.
    lease.requested(null, 2060);
    try t.expect(lease.entered(false, 2061));
    try t.expectEqual(.none, lease.expire(17_060));
    try t.expectEqual(.release, lease.expire(17_061));
    lease.beginRelease(target, 17_061);
    try t.expectEqual(.none, lease.expire(18_060));
    try t.expectEqual(.retire, lease.expire(18_061));
    try t.expectEqual(KeyboardLease{}, lease);
    try t.expect(lease.left() == null);
}

test "a target removed before keyboard leave acknowledgement cannot be dispatched" {
    const t = std.testing;
    const selected: Snowman.Target = .{ .kind = .workspace, .id = 4 };
    var painted: Hits = .{};
    painted.append(.{ .bounds = .{ .x = 0, .y = 0, .width = 44, .height = 40 }, .target = .{ .focus = selected } });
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

test "layer projection honors authored placement and level independently of host" {
    const t = std.testing;
    const top_right = layerRole(.{
        .edge = .top,
        .alignment = .end,
        .level = .overlay,
        .margin = 14,
        .view = undefined,
    }, "test");
    try t.expect(top_right.anchor.top and top_right.anchor.right);
    try t.expect(!top_right.anchor.left and !top_right.anchor.bottom);
    try t.expectEqual([4]i32{ 14, 14, 0, 0 }, top_right.margin);
    try t.expectEqual(.overlay, top_right.level);
    try t.expectEqual(@as(i32, 0), top_right.exclusive_zone);

    const center = layerRole(.{ .edge = null, .view = undefined }, "test");
    try t.expect(!center.anchor.top and !center.anchor.right and !center.anchor.bottom and !center.anchor.left);
    const bar = layerRole(.{ .fill_width = true, .height = 50, .reserve = true, .reserve_gap = 4, .margin = 4, .view = undefined }, "test");
    try t.expect(bar.anchor.bottom and bar.anchor.left and bar.anchor.right and !bar.anchor.top);
    try t.expectEqual(@as(i32, 54), bar.exclusive_zone);
}

test "reserved bar follows only its own output margin, including zero" {
    const t = std.testing;
    var runtime: Shell.Runtime = undefined;
    try runtime.init();
    defer runtime.deinit();
    const vm = &runtime.vm;
    const options = "return {width='fill',height=48,margin=4,follow_output_gap=true,view=function() end,";
    for ([_][]const u8{ options ++ "}", options ++ "reserve=true,reserve_gap=4}" }) |bad| {
        const value = try vm.run(bad);
        defer vm.discardResult();
        try t.expectError(error.LayerConfig, Shell.Layer.parse(t.allocator, vm, value));
    }
    var bar = try Shell.Layer.parse(t.allocator, vm, try vm.run(options ++ "reserve=true}"));
    vm.discardResult();
    defer bar.release(t.allocator, vm);
    try t.expect(bar.follow_output_gap and bar.margin == 4);
    var layout: Snowman.Displays = .{ .revision = 1, .count = 2 };
    for ([_][]const u8{ "DP-1", "HDMI-A-1" }, 0..) |name, i| {
        layout.entries[i] = .{ .name = name, .id = i + 1, .output = .{
            .id = i + 1,
            .bounds = .{ .x = 0, .y = 0, .width = 800, .height = 600 },
            .scale = .{ .numerator = 1, .denominator = 1 },
            .width_px = 800,
            .height_px = 600,
            .refresh_mhz = 60000,
            .gap = 4,
        } };
    }
    for ([_]?u8{ null, 7, 0, 4 }) |gap| {
        layout.entries[1].output.?.gap = gap;
        try t.expectEqual(@as(?u8, 4), outputGap(&layout, "DP-1", &bar));
        bar.margin = outputGap(&layout, "HDMI-A-1", &bar) orelse bar.margin;
        const role = layerRole(bar, "test");
        const edge: i32 = gap orelse 4;
        try t.expectEqual([4]i32{ 0, edge, edge, edge }, role.margin);
        try t.expectEqual(48, role.exclusive_zone);
    }
    const narrow = &layout.entries[1].output.?;
    narrow.gap = 255;
    narrow.bounds.width = 480;
    try t.expectEqual(@as(?u8, 239), outputGap(&layout, "HDMI-A-1", &bar));
    narrow.bounds.height = 50;
    try t.expectEqual(@as(?u8, 2), outputGap(&layout, "HDMI-A-1", &bar));
}

test "view reload preserves only identical mounted roles" {
    const before: Shell.Layer = .{ .view = undefined, .fill_width = true, .margin = 3, .reserve = true, .reserve_gap = 3, .radius = 14 };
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
    try t.expectEqual(render.Extent{ .width = 260, .height = 75 }, surface);
    try t.expectEqual(render.Rect{ .x = 0, .y = 0, .width = 260, .height = 71 }, gutter.content(surface));

    const legacy = popupPlacement(.bottom, panel, button, true, false);
    try t.expectEqual(button.y, legacy.y);
}

test "draft and authored keys preserve their distinct translation contracts" {
    const t = std.testing;
    var key: wattle.input.Key = .{
        .code = 0,
        .symbol = wattle.keysyms.XKB_KEY_s,
        .serial = null,
        .time = null,
        .pressed = true,
        .repeatable = true,
        .repeated = true,
        .modifiers = .{ .shift = true, .control = true, .alt = true, .logo = true },
    };
    key.text[0] = 's';
    key.text_len = 1;
    var storage: [64]u8 = undefined;
    const authored = translateKey(&key, true, false, &storage).?;
    try t.expectEqualStrings("s", authored.name);
    try t.expectEqualStrings("s", authored.text);
    try t.expect(authored.pressed and authored.repeated);
    try t.expect(authored.shift and authored.control and authored.alt and authored.logo);
    const draft = translateKey(&key, true, true, &storage).?;
    try t.expectEqualStrings("s", draft.name);
    try t.expectEqualStrings("s", draft.text);
    try t.expect(draft.pressed and !draft.repeated);
    try t.expect(draft.shift and draft.control and draft.alt and draft.logo);

    try t.expectEqualStrings("", translateKey(&key, false, false, &storage).?.text);
    key.pressed = false;
    const released = translateKey(&key, true, false, &storage).?;
    try t.expect(!released.pressed and released.text.len == 0);
    try t.expect(released.logo and released.control);

    // The draft accepts an otherwise unnamed transition; authored views only
    // receive it when useful text survives. An empty buffer forces name lookup failure.
    var no_name: [0]u8 = .{};
    try t.expect(translateKey(&key, true, false, &no_name) == null);
    try t.expectEqualStrings("", translateKey(&key, true, true, &no_name).?.name);
    key.pressed = true;
    try t.expectEqualStrings("s", translateKey(&key, true, false, &no_name).?.text);

    // An absorbed compose transition must not reach the draft when no text
    // survives. The authored path retains its separate downstream policy.
    key.compose_consumed = true;
    key.text_len = 0;
    try t.expect(translateKey(&key, true, true, &storage) == null);
    try t.expect(translateKey(&key, true, false, &storage) != null);
    key.text_len = 1;
    try t.expectEqualStrings("s", translateKey(&key, true, true, &storage).?.text);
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

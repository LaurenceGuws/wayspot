//! Borrowed resident service facts serialized for one authored Lua view.
const std = @import("std");
const View = @import("wayspot_view").layout;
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
const SurfaceName = @import("../surface_name.zig");
const Render = @import("wattle_render");

/// Text is escaped byte by byte; reserve space for all admitted collections.
pub const capacity = 128 * 1024;

/// Host inputs for one render. Lua reads capabilities through their imports.
pub const State = struct {
    width: u32,
    height: u32,
    desktop: ?*const Snowman.Snapshot = null,
    displays: ?*const Snowman.Displays = null,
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
    apps: ?[]const Applications.SearchResults.Row = null,
    field_text: []const u8 = "",
    apps_query: []const u8 = "",
    apps_matches: []const Applications.SearchResults.Row = &.{},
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

/// Encode one bounded service snapshot as inert escaped Lua data.
pub fn write(out: *std.Io.Writer, state: State, node_limit: usize) !void {
    try out.print("return {{width={d},height={d},keyboard_focused={},popup_visible={},transient={},node_limit={d}", .{ state.width, state.height, state.keyboard_focused, state.popup_visible, state.transient, node_limit });
    try out.writeAll(",field_text=");
    try View.literal(out, state.field_text);
    if (state.active_surface) |*name| {
        try out.writeAll(",active_surface=");
        try View.literal(out, name.slice());
    }
    if (state.visible_windows.len != 0) {
        try out.writeAll(",visible_windows={");
        for (state.visible_windows) |*name| {
            try out.writeByte('[');
            try View.literal(out, name.slice());
            try out.writeAll("]=true,");
        }
        try out.writeByte('}');
    }
    if (state.screenshot_size) |size| try out.print(",screenshot_size={{width={d},height={d}}}", .{ size.width, size.height });
    if (state.keyboard_mode) |mode| {
        try out.writeAll(",keyboard_mode=");
        try View.literal(out, mode);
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
        try View.literal(out, request.appId());
        var app_label: [80]u8 = undefined;
        try out.writeAll(",app_label=");
        try View.literal(out, trimmedLabel(&app_label, request.appId()));
        try out.writeByte('}');
        try out.writeAll(",portal_screens={");
        for (state.portal_screens) |*screen| {
            try out.print("{{id={d},name=", .{screen.id});
            try View.literal(out, screen.name());
            try out.writeAll("},");
        }
        try out.writeByte('}');
    }
    if (state.notification_count) |count| try out.print(",notification_count={d}", .{count});
    if (state.active_notification) |notice| {
        try out.print(",active_notification={{generation={d},received_at={d},summary=", .{ notice.generation, notice.received_at });
        try View.literal(out, utf8Prefix(notice.summary, 512));
        try out.writeAll(",body=");
        try View.literal(out, utf8Prefix(notice.body, 1024));
        var label: [View.text_capacity]u8 = undefined;
        try out.writeAll(",label=");
        try View.literal(out, trimmedLabel(&label, notice.summary));
        try out.writeAll(",app=");
        try View.literal(out, trimmedLabel(label[0..80], notice.app_name));
        if (state.notification_icon) |id| try out.print(",icon={d}", .{id});
        try out.writeAll(",body_label=");
        try View.literal(out, trimmedLabel(&label, notice.body));
        try out.writeByte('}');
    }
    if (state.clipboard) |clip| {
        try out.writeAll(",clipboard_listed_query=");
        try View.literal(out, clip.listed_query);
        try out.print(",clipboard_status='{s}',clipboard_preferred={d},clipboard_entries={{", .{ @tagName(clip.status), clip.preferred + 1 });
        for (clip.entries, 0..) |*entry, index| {
            try out.print(
                "{{handle={d},age={d},bytes={d},image={},pinned={},editable={},excerpt=",
                .{ clip.base + index, @max(0, clip.time_seconds -| entry.created), entry.bytes, entry.image, entry.key.pinned, !entry.image and entry.bytes <= ClipboardDraft.capacity },
            );
            try View.literal(out, entry.excerpt());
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
                try View.literal(out, row.slice());
                try out.writeAll("},");
            }
            try out.writeAll("}}");
        }
        if (clip.preview) |preview| {
            try out.print(",clipboard_preview_handle={d}", .{preview.handle});
            if (clip.preview_image) |size| try out.print(",clipboard_preview_image={{clipboard={d},width={d},height={d}}}", .{ preview.handle, size.width, size.height });
            if (preview.text) |*text| {
                try out.print(",clipboard_preview_truncated={},clipboard_preview_text=", .{text.truncated});
                try View.literal(out, text.slice());
                try out.writeAll(",clipboard_preview_lines={");
                var lines = std.mem.splitScalar(u8, text.slice(), '\n');
                var label: [View.text_capacity]u8 = undefined;
                while (lines.next()) |line| {
                    try out.writeAll("{text=");
                    try View.literal(out, try Preview.displayLine(line, &label));
                    if (line.len > label.len) try out.writeAll(",shortened=true");
                    try out.writeAll("},");
                }
                try out.writeByte('}');
            }
        }
    }
    if (state.apps) |apps| {
        try out.writeAll(",apps_query=");
        try View.literal(out, state.apps_query);
        try out.writeAll(",apps=");
        try writeApps(out, apps, state.app_icons);
        if (state.apps_window) |page| {
            try out.print(",apps_first={d},apps_total={d},apps_matches=", .{ page.offset + 1, page.total });
            try writeApps(out, page.slice(), state.app_icons);
        } else {
            try out.print(",apps_first=1,apps_total={d}", .{if (state.catalogue) |owner| owner.list.count else apps.len});
            if (state.apps_query.len != 0) {
                try out.writeAll(",apps_matches=");
                try writeApps(out, state.apps_matches, state.app_icons);
            }
        }
    }
    if (state.tray) |data| {
        var label: [View.text_capacity]u8 = undefined;
        try out.writeAll(",tray_items={");
        for (data.entries[0..data.count]) |*entry| {
            try out.print("{{id={d},can_activate={},can_menu={},title=", .{ entry.id, entry.canActivate(), entry.menuPath().len != 0 });
            try View.literal(out, trimmedLabel(&label, entry.titleText()));
            if (entry.pixels != null) try out.print(",icon={d}", .{entry.id});
            try out.writeAll("},");
        }
        try out.writeByte('}');
    }
    if (state.tray_feed) |feed| if (feed.menu()) |menu| {
        try out.print(",tray_menu={{item={d},generation={d},parent={d},depth={d},title=", .{ menu.item_id, menu.generation, menu.layout.parent, menu.depth });
        var label: [View.text_capacity]u8 = undefined;
        try View.literal(out, if (feed.snapshot.find(menu.item_id)) |entry| trimmedLabel(&label, entry.titleText()) else "");
        try out.writeAll(",rows={");
        for (menu.layout.rows[0..menu.layout.count]) |*row| {
            try out.print("{{id={d},enabled={},separator={},submenu={},label=", .{ row.id, row.enabled, row.separator, row.submenu });
            try View.literal(out, displayLabel(&label, row.text()));
            if (row.checked) |checked| try out.print(",checked={}", .{checked});
            try out.writeAll("},");
        }
        try out.writeAll("}}");
    };
    if (state.displays) |layout| {
        try out.print(",displays={{revision={d},monitors={{", .{layout.revision});
        for (layout.rows()) |monitor| {
            try out.print("{{id={d},enabled={},name=", .{ monitor.id, monitor.output != null });
            try View.literal(out, monitor.name);
            if (monitor.modes) |modes| {
                try out.print(",modes_truncated={},modes={{", .{monitor.modes_truncated});
                for (modes) |mode| try out.print("{{width={d},height={d},refresh_mhz={d},preferred={}}},", .{
                    mode.width, mode.height, mode.refresh_mhz, mode.preferred,
                });
                try out.writeByte('}');
            }
            if (monitor.output) |output| {
                const b = output.bounds;
                if (output.gap) |gap| try out.print(",gap={d}", .{gap});
                try out.print(",output_id={d},width_px={d},height_px={d},refresh_mhz={d}", .{
                    output.id, output.width_px, output.height_px, output.refresh_mhz,
                });
                try out.print(",bounds={{x={d},y={d},width={d},height={d}}},scale={{numerator={d},denominator={d}}}", .{
                    b.x, b.y, b.width, b.height, output.scale.numerator, output.scale.denominator,
                });
            }
            try out.writeAll("},");
        }
        try out.writeAll("}}");
    }
    if (state.desktop) |data| {
        try out.writeAll(",desktop={");
        if (data.workspaces_truncated) try out.writeAll("workspaces_status='truncated',");
        if (data.windows_truncated) try out.writeAll("windows_status='truncated',");
        try out.writeAll("workspaces = {");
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
        var label: [View.text_capacity]u8 = undefined;
        for (data.windows[0..data.window_count]) |window| {
            try out.print("{{id={d},active={},title=", .{ window.id, window.id == data.focused });
            try View.literal(out, displayLabel(&label, window.text()));
            if (state.catalogue) |catalogue| if (catalogue.windowApp(window.appId())) |app| {
                try out.writeAll(",desktop_id=");
                try View.literal(out, app.id);
                try writeAppIcon(out, app.icon, state.app_icons);
            };
            try out.writeAll("},");
        }
        try out.writeAll("} }");
    }
    try out.writeByte('}');
}

fn writeApps(out: *std.Io.Writer, apps: []const Applications.SearchResults.Row, cache: ?*const AppIcons) !void {
    try out.writeByte('{');
    var label: [96]u8 = undefined;
    for (apps[0..@min(apps.len, Applications.SearchResults.capacity)]) |app| {
        if (app.id.len == 0 or app.id.len > Applications.id_capacity) continue;
        try out.writeAll("{id=");
        try View.literal(out, app.id);
        try out.writeAll(",name=");
        try View.literal(out, displayLabel(&label, app.name));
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

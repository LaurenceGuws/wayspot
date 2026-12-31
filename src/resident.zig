//! One sequential event owner for independently configured desktop capabilities.
const std = @import("std");
const posix = std.posix;
const Control = @import("control.zig");
const config_file = @import("wayspot_view").profile;
const Stop = @import("stop.zig");
const ScreenshotPreview = @import("portal/preview.zig");
const Portal = @import("portal/root.zig").Service;
const CastService = @import("portal/cast_resident.zig").Service;
const accessibility_proof = @import("wayspot_features").accessibility_proof;
const AccessibilityProof = if (accessibility_proof) @import("accessibility/proof.zig").Service else void;
const RecordingJob = @import("portal/record_job.zig");
const Notification = @import("notifications/root.zig").Service;
const wallpaper_service = @import("wallpaper/service.zig");
const Wallpaper = wallpaper_service.Service;
const Clipboard = @import("clipboard/watch.zig");
const SurfaceName = @import("surface_name.zig");
const Watcher = @import("tray/watcher.zig").Watcher;
const TrayFeed = @import("tray/feed.zig").Feed;
const LayerSurface = @import("shell/layers.zig");
const Shell = @import("shell/runtime.zig");
const View = @import("wayspot_view").layout;
const Snapshot = @import("shell/snapshot.zig");
const Lua = @import("lua_mod");
const Applications = @import("apps/desktop_files.zig");
const IconSource = @import("icons.zig");
const AppIcons = @import("apps/icons.zig").Cache;

const config_capacity = 16 * 1024;

// A new descriptor must have a named slot and an explicit poll mask.
// Disabled capabilities use fd -1 and contribute no readiness.
const PollSet = std.enums.EnumArray(enum {
    stop,
    listener,
    client,
    notifications,
    notification_audio,
    portal_bus,
    portal_child,
    cast_bus,
    cast_pipewire,
    proof_accessibility,
    screenshot_preview,
    tray,
    tray_feed,
    tray_menu,
    app_icons,
    wallpaper,
    layer_display,
    reload_display,
    layer_desktop,
    layer_command,
    layer_placement,
    layer_clipboard,
    search_paste,
}, posix.pollfd);

/// Independently enabled capabilities for one session-owned resident.
pub const Config = struct {
    // Accept existing profiles without claiming a graphical capability.
    shell: ?[]const u8 = null,
    picker: bool = true,
    notifications: bool = true,
    portal: ?SurfaceName = null,
    screencast: bool = false,
    screenshot_preview: ?SurfaceName = null,
    screenshot_region: ?SurfaceName = null,
    recording: bool = false,
    tray: bool = true,
    tray_item: ?SurfaceName = null,
    icon_theme: []const u8 = "hicolor",
    wallpaper: ?wallpaper_service.Config = null,
    clipboard: ?Clipboard.Config = null,
    layer: ?Shell.Layer = null,
    notification_banner: ?Shell.Layer = null,
    layers: ?Lua.Callback = null,
    surfaces: []const Shell.NamedSurface = &.{},
};

const LegacyConfig = struct {
    shell: ?[]const u8 = null,
    picker: bool = true,
    notifications: bool = true,
    tray: bool = true,
    wallpaper: ?[]const u8 = null,
    clipboard: ?Clipboard.Config = null,
};

/// Derives the session identity from its exact runtime and display names.
pub fn signature(init: std.process.Init) ![32]u8 {
    return @import("wallpaper/service.zig").sessionIdentifier(init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.RuntimeDirectoryMissing, init.environ_map.get("WAYLAND_DISPLAY") orelse return error.WaylandDisplayMissing);
}

/// Sends one control command and exposes its accepted receipt or refusal.
pub fn request(init: std.process.Init, command: Control.Command) !void {
    var buffer: [1024]u8 = undefined;
    const reply = try Control.call(init.io, &(try signature(init)), command, &buffer);
    if (std.mem.startsWith(u8, reply, "error:")) {
        try std.Io.File.stderr().writeStreamingAll(init.io, reply);
        return error.ResidentCommandRejected;
    }
    if (command == .status) {
        try std.Io.File.stdout().writeStreamingAll(init.io, reply);
    } else if (!std.mem.eql(u8, reply, "ok\n")) return error.ControlReceiptInvalid;
}

fn readConfig(init: std.process.Init, allocator: std.mem.Allocator, vm: *Shell.Runtime, explicit: ?[]const u8, selected: *[]const u8) !Config {
    if (explicit) |path| {
        selected.* = try allocator.dupe(u8, path);
        return readProfile(init.io, allocator, vm, path);
    }
    const root = config_file.directory(init.gpa, init.environ_map.get("XDG_CONFIG_HOME"), init.environ_map.get("HOME")) catch |err| {
        if (err == error.ResidentConfigHomeMissing) std.log.err("set an absolute XDG_CONFIG_HOME or HOME, or pass a resident config path", .{});
        return err;
    };
    defer init.gpa.free(root);

    const desktop = init.environ_map.get("XDG_SESSION_DESKTOP") orelse
        init.environ_map.get("XDG_CURRENT_DESKTOP") orelse "";
    const profiles: []const []const u8 = if (std.mem.eql(u8, desktop, "Snowman"))
        &.{ "snowman.lua", "snowman.json", "resident.lua", "resident.json" }
    else
        &.{ "resident.lua", "resident.json" };
    // Preserve desktop-specific selection, even for an old JSON profile.
    // Fall back only on absence; a bad selected file must fail startup.
    for (profiles) |name| {
        const path = try std.fs.path.join(init.gpa, &.{ root, name });
        defer init.gpa.free(path);
        const config = readProfile(init.io, allocator, vm, path) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        selected.* = try allocator.dupe(u8, path);
        return config;
    }
    std.log.err("no resident config in {s}; create resident.lua or pass a path", .{root});
    return error.FileNotFound;
}

fn readProfile(io: std.Io, allocator: std.mem.Allocator, vm: *Shell.Runtime, path: []const u8) !Config {
    var storage: [config_capacity]u8 = undefined;
    const bytes = try config_file.read(io, path, &storage);
    if (std.mem.endsWith(u8, path, ".lua")) {
        try vm.modules.open(io, path);
        defer vm.modules.close();
        var config = parseLuaConfig(allocator, vm, bytes) catch |err| {
            const diagnostic = vm.vm.lastDiagnostic();
            if (diagnostic.len != 0) std.log.err("Wayspot profile {s}: {s}", .{ path, diagnostic });
            return err;
        };
        if (config.wallpaper) |*policy| {
            if (policy.directory) |directory| {
                if (std.mem.startsWith(u8, directory, "./")) {
                    const root = try std.Io.Dir.cwd().realPathFileAlloc(io, std.fs.path.dirname(path) orelse ".", allocator);
                    policy.directory = try wallpaperPath(allocator, try std.fs.path.join(allocator, &.{ root, directory[2..] }));
                }
            }
        }
        return config;
    }
    const raw = try std.json.parseFromSliceLeaky(LegacyConfig, allocator, bytes, .{ .allocate = .alloc_always });
    return .{ .shell = raw.shell, .picker = raw.picker, .notifications = raw.notifications, .tray = raw.tray, .wallpaper = if (raw.wallpaper) |directory| .{ .directory = try wallpaperPath(allocator, directory) } else null, .clipboard = raw.clipboard };
}

// The resident owns the VM; profiles without a view only use it at startup.
fn parseLuaConfig(allocator: std.mem.Allocator, vm: *Shell.Runtime, source: []const u8) !Config {
    const value = try vm.configure(source);
    defer vm.vm.discardResult();
    var fields = try value.table();
    defer fields.deinit();
    var config: Config = .{};
    while (fields.next()) |entry| {
        const key = entry.key.string() orelse return error.ExpectedConfigKey;
        if (std.mem.eql(u8, key, "notifications")) {
            config.notifications = entry.value.boolean() orelse return error.ExpectedBoolean;
        } else if (std.mem.eql(u8, key, "portal")) {
            config.portal = try SurfaceName.parse(entry.value.string() orelse return error.ExpectedString);
        } else if (std.mem.eql(u8, key, "screencast")) {
            config.screencast = entry.value.boolean() orelse return error.ExpectedBoolean;
        } else if (std.mem.eql(u8, key, "screenshot_region")) {
            config.screenshot_region = try SurfaceName.parse(entry.value.string() orelse return error.ExpectedString);
        } else if (std.mem.eql(u8, key, "screenshot_preview")) {
            config.screenshot_preview = try SurfaceName.parse(entry.value.string() orelse return error.ExpectedString);
        } else if (std.mem.eql(u8, key, "recording")) {
            config.recording = entry.value.boolean() orelse return error.ExpectedBoolean;
        } else if (std.mem.eql(u8, key, "tray")) {
            config.tray = entry.value.boolean() orelse return error.ExpectedBoolean;
        } else if (std.mem.eql(u8, key, "tray_item")) {
            config.tray_item = try SurfaceName.parse(entry.value.string() orelse return error.ExpectedString);
        } else if (std.mem.eql(u8, key, "icon_theme")) {
            const name = entry.value.string() orelse return error.ExpectedString;
            if (!IconSource.validName(name)) return error.IconThemeInvalid;
            config.icon_theme = try allocator.dupe(u8, name);
        } else if (std.mem.eql(u8, key, "wallpaper")) {
            config.wallpaper = try parseWallpaperConfig(allocator, entry.value);
        } else if (std.mem.eql(u8, key, "clipboard")) {
            config.clipboard = try parseClipboardConfig(allocator, entry.value);
        } else if (std.mem.eql(u8, key, "notification_banner")) {
            const layer = try Shell.Layer.parse(allocator, &vm.vm, entry.value);
            // The notification owner only dispatches pointer dismissal.
            if (layer.reserve or layer.fill_width or layer.fill_height or layer.on_key != null or layer.on_scroll != null or layer.popup != null)
                return error.NotificationBannerConfig;
            config.notification_banner = layer;
        } else if (std.mem.eql(u8, key, "layer")) {
            config.layer = try Shell.Layer.parse(allocator, &vm.vm, entry.value);
        } else if (std.mem.eql(u8, key, "layers")) {
            config.layers = try vm.vm.retain(entry.value);
        } else if (std.mem.eql(u8, key, "surfaces")) {
            var surface_fields = try entry.value.table();
            defer surface_fields.deinit();
            var surfaces: std.ArrayList(Shell.NamedSurface) = .empty;
            while (surface_fields.next()) |item| {
                if (surfaces.items.len == Shell.max_surfaces) return error.LayerLimit;
                const name = try @import("surface_name.zig").parse(item.key.string() orelse return error.ExpectedString);
                var role = try item.value.table();
                defer role.deinit();
                const declaration = role.next() orelse return error.SurfaceConfig;
                const kind = declaration.key.string() orelse return error.SurfaceConfig;
                if (std.mem.eql(u8, kind, "window")) {
                    try surfaces.append(allocator, .{ .name = name, .role = .{ .window = try Shell.Toplevel.parse(allocator, &vm.vm, declaration.value) } });
                } else if (std.mem.eql(u8, kind, "layer")) {
                    const spec = try Shell.Layer.parse(allocator, &vm.vm, declaration.value);
                    if (spec.popup != null or spec.reserve) return error.SurfaceConfig;
                    try surfaces.append(allocator, .{ .name = name, .role = .{ .layer = spec } });
                } else return error.SurfaceConfig;
                if (role.next() != null) return error.SurfaceConfig;
            }
            config.surfaces = try surfaces.toOwnedSlice(allocator);
        } else return error.UnknownField;
    }
    if (config.layer != null and config.layers != null) return error.ConflictingLayerConfig;
    if (config.tray_item) |target| {
        if (!config.tray) return error.TrayItemRequiresTray;
        for (config.surfaces) |surface| {
            if (std.mem.eql(u8, target.slice(), surface.name.slice())) break;
        } else return error.TrayItemRequiresNamedSurface;
    }
    if (config.portal) |target| {
        for (config.surfaces) |surface| {
            if (std.meta.eql(target, surface.name) and surface.role == .layer) break;
        } else return error.PortalRequiresNamedSurface;
    }
    if (config.screencast and config.portal == null) return error.ScreenCastRequiresPortalPicker;
    if (config.screenshot_region) |target| {
        const picker = config.portal orelse return error.ScreenshotRegionRequiresPortal;
        if (std.mem.eql(u8, picker.slice(), target.slice())) return error.InvalidRegionLayer;
        for (config.surfaces) |surface| {
            if (!std.mem.eql(u8, target.slice(), surface.name.slice()) or surface.role != .layer) continue;
            const layer = surface.role.layer;
            if (!layer.cover_output or !layer.transparent or layer.level != .overlay or layer.on_key == null or layer.output != null)
                return error.InvalidRegionLayer;
            break;
        } else return error.InvalidRegionLayer;
    }
    if (config.screenshot_preview) |target| {
        if (config.portal == null) return error.ScreenshotPreviewRequiresPortal;
        for (config.surfaces) |surface| {
            if (surface.role == .window and std.mem.eql(u8, target.slice(), surface.name.slice())) break;
        } else return error.ScreenshotPreviewRequiresWindow;
    }
    return config;
}

fn wallpaperPath(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (!std.fs.path.isAbsolute(path) or path.len > 4095 or
        std.mem.indexOfScalar(u8, path, 0) != null or !std.unicode.utf8ValidateSlice(path))
        return error.WallpaperPathInvalid;
    return allocator.dupe(u8, path);
}

fn parseWallpaperConfig(allocator: std.mem.Allocator, value: Lua.Value) !wallpaper_service.Config {
    if (value.string()) |directory| {
        if (std.mem.startsWith(u8, directory, "./")) {
            const name = directory[2..];
            if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null or
                std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return error.WallpaperPathInvalid;
            return .{ .directory = try allocator.dupe(u8, directory) };
        }
        return .{ .directory = try wallpaperPath(allocator, directory) };
    }
    var fields = try value.table();
    defer fields.deinit();
    var config: wallpaper_service.Config = .{};
    while (fields.next()) |field| {
        const key = field.key.string() orelse return error.ExpectedConfigKey;
        if (std.mem.eql(u8, key, "directory")) {
            config.directory = try wallpaperPath(allocator, field.value.string() orelse return error.ExpectedString);
        } else if (std.mem.eql(u8, key, "outputs")) {
            var outputs = try field.value.table();
            defer outputs.deinit();
            var rules: std.ArrayList(wallpaper_service.OutputConfig) = .empty;
            while (outputs.next()) |entry| {
                const name = entry.key.string() orelse return error.ExpectedConfigKey;
                if (name.len == 0 or name.len > 96 or std.mem.indexOfScalar(u8, name, 0) != null or
                    !std.unicode.utf8ValidateSlice(name)) return error.WallpaperOutputInvalid;
                if (rules.items.len == @import("wallpaper/root.zig").monitor_capacity) return error.WallpaperOutputsTooMany;
                var options = try entry.value.table();
                defer options.deinit();
                var image: ?[]const u8 = null;
                var fit: @FieldType(wallpaper_service.OutputConfig, "fit") = .cover;
                while (options.next()) |option| {
                    const option_key = option.key.string() orelse return error.ExpectedConfigKey;
                    if (std.mem.eql(u8, option_key, "image")) {
                        image = try wallpaperPath(allocator, option.value.string() orelse return error.ExpectedString);
                    } else if (std.mem.eql(u8, option_key, "fit")) {
                        const mode = option.value.string() orelse return error.ExpectedString;
                        fit = std.meta.stringToEnum(@TypeOf(fit), mode) orelse return error.WallpaperFitInvalid;
                    } else return error.UnknownField;
                }
                try rules.append(allocator, .{ .name = try allocator.dupe(u8, name), .image = image orelse return error.MissingField, .fit = fit });
            }
            config.outputs = try rules.toOwnedSlice(allocator);
        } else return error.UnknownField;
    }
    if (config.directory == null and config.outputs.len == 0) return error.WallpaperConfigEmpty;
    return config;
}

fn parseClipboardConfig(allocator: std.mem.Allocator, value: Lua.Value) !Clipboard.Config {
    var fields = try value.table();
    defer fields.deinit();
    var directory: ?[]const u8 = null;
    var limits: @FieldType(Clipboard.Config, "limits") = .{};
    while (fields.next()) |entry| {
        const key = entry.key.string() orelse return error.ExpectedConfigKey;
        if (std.mem.eql(u8, key, "directory")) {
            directory = entry.value.string() orelse return error.ExpectedString;
        } else if (std.mem.eql(u8, key, "limits")) {
            var options = try entry.value.table();
            defer options.deinit();
            while (options.next()) |option| {
                const name = option.key.string() orelse return error.ExpectedConfigKey;
                matched: {
                    inline for (.{ "total_bytes", "copy_bytes", "entries", "days" }) |field| {
                        if (std.mem.eql(u8, name, field)) {
                            const number = option.value.integer() orelse return error.ExpectedInteger;
                            @field(limits, field) = std.math.cast(@TypeOf(@field(limits, field)), number) orelse return error.InvalidClipboardLimits;
                            break :matched;
                        }
                    }
                    return error.UnknownField;
                }
            }
        } else return error.UnknownField;
    }
    const capture: Clipboard.Config = .{ .directory = directory orelse return error.MissingField, .limits = limits };
    try capture.validate();
    return .{ .directory = try allocator.dupe(u8, capture.directory), .limits = limits };
}

fn layerPlan(config: Config) ?Shell.Plan {
    if (config.layers) |factory| return .{ .outputs = factory };
    if (config.layer) |spec| return .{ .one = spec };
    return null;
}

fn optionalTextEqual(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |text| if (b) |other| std.mem.eql(u8, text, other) else false else b == null;
}

fn sameServices(startup: Config, next: Config) bool {
    if (startup.notifications != next.notifications or startup.tray != next.tray or startup.recording != next.recording or startup.screencast != next.screencast or
        !optionalTextEqual(if (startup.screenshot_preview) |*name| name.slice() else null, if (next.screenshot_preview) |*name| name.slice() else null) or
        !optionalTextEqual(if (startup.screenshot_region) |*name| name.slice() else null, if (next.screenshot_region) |*name| name.slice() else null) or
        !std.meta.eql(startup.portal, next.portal) or !std.meta.eql(startup.tray_item, next.tray_item) or !std.mem.eql(u8, startup.icon_theme, next.icon_theme)) return false;
    if (startup.clipboard) |before| {
        const after = next.clipboard orelse return false;
        if (!std.mem.eql(u8, before.directory, after.directory) or !std.meta.eql(before.limits, after.limits)) return false;
    } else if (next.clipboard != null) return false;
    if (startup.wallpaper) |before| {
        const after = next.wallpaper orelse return false;
        if (!optionalTextEqual(before.directory, after.directory) or before.outputs.len != after.outputs.len) return false;
        for (before.outputs) |old| {
            for (after.outputs) |new| {
                if (std.mem.eql(u8, old.name, new.name) and std.mem.eql(u8, old.image, new.image) and old.fit == new.fit) break;
            } else return false;
        }
    } else if (next.wallpaper != null) return false;
    return true;
}

/// The candidate owns its VM and arena until accepted or destroyed. The
/// active layer is always closed before the VM behind its callbacks.
const Reload = struct {
    arena: std.heap.ArenaAllocator,
    vm: Shell.Runtime = undefined,
    layer: ?*LayerSurface = null,
    deadline: u64,
    cli: bool,
    reuse_layers: bool = false,

    fn start(init: std.process.Init, path: []const u8, startup: Config, active: ?*LayerSurface, cli: bool) !*Reload {
        if (!std.mem.endsWith(u8, path, ".lua")) return error.ReloadRequiresLua;
        if (active) |current| if (!current.canReload()) return error.ReloadShellBusy;
        const self = try init.gpa.create(Reload);
        errdefer init.gpa.destroy(self);
        self.* = .{ .arena = std.heap.ArenaAllocator.init(init.gpa), .deadline = now(init.io) + 3000, .cli = cli };
        errdefer self.arena.deinit();
        try self.vm.init();
        errdefer self.vm.deinit();
        const config = try readProfile(init.io, self.arena.allocator(), &self.vm, path);
        if (!sameServices(startup, config)) return error.ReloadServiceChangeRequiresRestart;
        const plan = layerPlan(config);
        if (plan != null or config.surfaces.len != 0 or (config.notifications and config.notification_banner != null)) {
            if (active) |current| {
                self.reuse_layers = try current.reloadViews(&self.vm, plan, config.surfaces, config.notification_banner);
                if (self.reuse_layers) return self;
            }
            const candidate = try LayerSurface.open(init, &self.vm, plan, config.surfaces, config.notification_banner, now(init.io), config.screencast);
            candidate.staging = true;
            candidate.portal_region_name = config.screenshot_region;
            self.layer = candidate;
        }
        return self;
    }

    fn deinit(self: *Reload, allocator: std.mem.Allocator) void {
        if (self.layer) |panel| panel.close();
        self.vm.deinit();
        self.arena.deinit();
        allocator.destroy(self);
    }
};

// zig-audit: acknowledge anyerror
// reason: Startup, Lua and display errors reach both manual entrypoints with their original names.
fn reportReload(control: *Control, cli: bool, result: anyerror!void, last_error: *?[]const u8) void {
    if (result) |_| {
        last_error.* = null;
        std.log.info("Wayspot shell config reloaded", .{});
        if (cli) control.reply("ok\n");
    } else |err| {
        last_error.* = @errorName(err);
        std.log.warn("Wayspot shell reload rejected; kept current config: {t}", .{err});
        if (cli) control.reject(err);
    }
}

/// Owns the configured capability lifetimes and their sequential readiness loop.
pub fn run(init: std.process.Init, path: ?[]const u8) !void {
    const started = std.Io.Clock.awake.now(init.io);
    var arena = std.heap.ArenaAllocator.init(init.gpa);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    var startup_vm_live = true;
    defer if (startup_vm_live) vm.deinit();
    var profile_path: []const u8 = undefined;
    const config = try readConfig(init, arena.allocator(), &vm, path, &profile_path);
    if (config.shell != null) std.log.warn("shell configuration is inactive in this service-only build", .{});
    if (config.clipboard) |capture| {
        try capture.validate();
        // An inherited single connection cannot be consumed by two owners.
        if (init.environ_map.get("WAYLAND_SOCKET") != null) return error.ClipboardNeedsDedicatedConnection;
    }
    const stop = try Stop.open();
    defer stop.close();
    const can_record = config.recording and @import("dbus_c").dbus_threads_init_default() != 0;
    if (config.recording and !can_record) std.log.warn("recording disabled: cannot initialize D-Bus threading", .{});
    var recording: RecordingJob = .{};
    defer recording.deinit();
    var record_start: ?struct { generation: u32, barrier: u64, expires: u64 } = null;
    const identity = try signature(init);
    var control = try Control.open(&identity);
    defer control.deinit();
    var notifications: ?Notification = if (!config.notifications) null else try Notification.init(init.gpa, init.io, init.environ_map.get("XDG_STATE_HOME"), init.environ_map.get("HOME"));
    defer if (notifications) |*service| {
        service.flush() catch |err| std.log.err("notification final flush failed: {s}", .{@errorName(err)});
        service.deinit();
    };
    var wallpaper: ?Wallpaper = if (config.wallpaper) |policy| try Wallpaper.init(init, policy) else null;
    defer if (wallpaper) |*service| service.deinit();
    if (wallpaper) |*service| try service.reserveStandalone(&identity);
    var tray: ?Watcher = if (config.tray) .{ .indicator = config.tray_item != null } else null;
    defer if (tray) |*service| service.close();
    if (tray) |*service| try service.open();
    var tray_feed: ?TrayFeed = null;
    defer if (tray_feed) |*feed| feed.deinit();
    var clipboard: Clipboard.Resident = .{};
    defer clipboard.deinit();
    if (config.clipboard) |capture| try clipboard.start(init, capture);
    const layer_plan = layerPlan(config);
    var apps: ?*Applications.Discovery = null;
    defer if (apps) |catalogue| {
        catalogue.list.deinit();
        init.gpa.destroy(catalogue);
    };
    var app_rows: Applications.SearchResults = .{};
    const icon_source: IconSource.Source = .{ .io = init.io, .env = init.environ_map, .theme = config.icon_theme };
    const needs_display = layer_plan != null or config.surfaces.len != 0 or (config.notifications and config.notification_banner != null);
    var icons_attempted = needs_display;
    var app_icons: ?AppIcons = if (needs_display) AppIcons.init(icon_source) catch |err| blk: {
        std.log.warn("application icon cache unavailable: {t}", .{err});
        break :blk null;
    } else null;
    defer if (app_icons) |*cache| cache.deinit();
    var candidate: ?*Reload = null;
    defer if (candidate) |pending| pending.deinit(init.gpa);
    var active_profile: ?*Reload = null;
    defer if (active_profile) |profile| profile.deinit(init.gpa);
    var config_generation: u64 = 1;
    var reload_error: ?[]const u8 = null;
    var layer: ?*LayerSurface = if (needs_display) LayerSurface.open(init, &vm, layer_plan, config.surfaces, config.notification_banner, now(init.io), config.screencast) catch |err| blk: {
        std.log.warn("layer unavailable: {t}", .{err});
        break :blk null;
    } else null;
    const clipboard_endpoint = if (config.clipboard) |capture| try @import("clipboard/restore.zig").endpoint(init, capture.directory) else null;
    if (layer) |panel| if (clipboard_endpoint) |endpoint| {
        panel.clipboard_endpoint = endpoint;
        panel.clipboard_images = &clipboard.images;
    };
    defer if (layer) |panel| panel.close();
    if (layer) |panel| panel.portal_region_name = config.screenshot_region;
    var portal: ?Portal = if (config.portal) |surface| blk: {
        if (layer == null) break :blk null;
        break :blk Portal.open(surface, config.screenshot_region) catch |err| failed: {
            std.log.warn("portal unavailable: {t}", .{err});
            break :failed null;
        };
    } else null;
    defer if (portal) |*service| service.close(init.io, layer);
    var screencast: ?CastService = if (config.screencast and layer != null) CastService.open(config.portal.?) catch |err| blk: {
        std.log.warn("ScreenCast portal unavailable: {t}", .{err});
        break :blk null;
    } else null;
    defer if (screencast) |*service| service.close(layer);
    if (layer) |panel| if (app_icons) |*cache| {
        panel.app_icons = cache;
    };
    var accessibility: if (accessibility_proof) ?AccessibilityProof else void = if (accessibility_proof) blk: {
        if (init.environ_map.get("WAYSPOT_ACCESSIBILITY_PROOF") == null) break :blk null;
        const runtime = init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.AccessibilityProofRequiresPrivateBus;
        const address = init.environ_map.get("DBUS_SESSION_BUS_ADDRESS") orelse return error.AccessibilityProofRequiresPrivateBus;
        var prefix_buffer: [80]u8 = undefined;
        const prefix = try std.fmt.bufPrint(&prefix_buffer, "/run/user/{d}/wayspot-cast-portal-proof.", .{std.os.linux.getuid()});
        var address_buffer: [220]u8 = undefined;
        const expected = try std.fmt.bufPrint(&address_buffer, "unix:path={s}/bus", .{runtime});
        if (!std.mem.startsWith(u8, runtime, prefix) or !std.mem.endsWith(u8, runtime, "/run") or
            !std.mem.eql(u8, address, expected) or layer == null) return error.AccessibilityProofRequiresPrivateBus;
        break :blk try AccessibilityProof.open();
    } else {};
    defer if (accessibility_proof) if (accessibility) |*service| service.close();
    var accessibility_ready = accessibility_proof;
    var preview: ScreenshotPreview.Job = .{};
    defer preview.deinit();
    var preview_ready = false;
    var preview_receipt: u64 = 0;
    var preview_frame: ?struct { exact: LayerSurface.PreviewFrame, deadline: u64 } = null;
    var rotating = false;
    var tray_retry: ?u64 = null;
    var notification_ready = notifications != null;
    var tray_ready = tray != null;
    var wallpaper_ready = wallpaper != null;
    var control_ready = true;
    var wallpaper_deadline: ?u64 = null;
    // Startup ends at the resident loop, not at the first frame of an optional view.
    const startup_us = started.durationTo(std.Io.Clock.awake.now(init.io)).toMicroseconds();
    std.log.info("WAYSPOT | powered by Zig | Startup: {d} µs (resident entry -> event loop)", .{startup_us});
    while (true) {
        const tick = now(init.io);
        if (screencast) |*service| service.advance(init, layer, tick) catch |err| {
            std.log.warn("ScreenCast route retired: {t}", .{err});
            service.close(layer);
            screencast = null;
        };
        if (accessibility_proof) if (accessibility) |*service| {
            if (accessibility_ready) accessibility_ready = try service.advance(layer, tick);
        };
        if (portal) |*service| service.advance(init, layer, tick) catch |err| {
            std.log.warn("portal retired: {t}", .{err});
            service.close(init.io, layer);
            portal = null;
        };
        if (notifications) |*service| {
            const signaled = try service.expire(tick);
            if (notification_ready or signaled or due(service.wake(), tick)) {
                notification_ready = try service.tick(tick);
            }
        }
        if (layer) |panel| if (panel.dismiss_generation) |generation| {
            panel.dismiss_generation = null;
            if (notifications) |*service| {
                if (try service.dismiss(generation)) notification_ready = true;
            }
        };
        if (tray) |*service| {
            if (tray_retry) |end| {
                if (tick >= end) {
                    if (service.open()) |_| {
                        tray_retry = null;
                        tray_ready = true;
                    } else |err| switch (err) {
                        error.TrayBusUnavailable => tray_retry = tick +| 1000,
                        else => return err,
                    }
                }
            }
            if (tray_retry == null and tray_ready) {
                tray_ready = service.advance() catch |err| switch (err) {
                    error.TrayBusDisconnected => blk: {
                        service.close();
                        tray_retry = tick +| 1000;
                        break :blk false;
                    },
                    else => return err,
                };
            }
        }
        if (tray) |*service| if (service.reload_pending) {
            service.reload_pending = false;
            if (candidate == null and preview.worker == null and preview_frame == null) {
                reload_error = null;
                candidate = Reload.start(init, profile_path, config, layer, false) catch |err| blk: {
                    reportReload(&control, false, err, &reload_error);
                    break :blk null;
                };
            }
        };
        if (tray) |*service| if (service.indicator_toggle_pending) {
            service.indicator_toggle_pending = false;
            if (config.tray_item) |target| {
                if (layer) |panel| panel.toggleSurface(target, tick) catch |err|
                    std.log.warn("tray item could not toggle surface: {t}", .{err});
            }
        };
        const command = if (control_ready or due(control.deadline, tick)) try control.advance(tick) else null;
        control_ready = false;
        if (command) |action| {
            if (rotating) {
                control.reject(error.RotationBusy);
            } else switch (action) {
                .rotate => {
                    if (wallpaper) |*service| {
                        if (service.request()) |_| {
                            rotating = true;
                            wallpaper_ready = true;
                        } else |err| control.reject(err);
                    } else control.reject(error.WallpaperDisabled);
                },
                .reload => {
                    if (candidate != null or preview.worker != null or preview_frame != null) {
                        control.reject(error.ReloadBusy);
                    } else {
                        reload_error = null;
                        candidate = Reload.start(init, profile_path, config, layer, true) catch |err| blk: {
                            reportReload(&control, true, err, &reload_error);
                            break :blk null;
                        };
                    }
                },
                .popup_toggle => {
                    if (layer) |panel| {
                        if (panel.togglePopup(tick)) |_| control.reply("ok\n") else |err| control.reject(err);
                    } else control.reject(error.PopupUnavailable);
                },
                .surface_toggle => |name| {
                    if (layer) |panel| {
                        if (panel.toggleSurface(name, tick)) |_| control.reply("ok\n") else |err| control.reject(err);
                    } else control.reject(error.SurfaceUnavailable);
                },
                .screenshot_preview => |id| preview_request: {
                    if (config.screenshot_preview == null or layer == null or candidate != null or preview_frame != null) {
                        control.reject(error.ScreenshotPreviewUnavailable);
                        break :preview_request;
                    }
                    const exported = (if (portal) |*service| service.previewExport(id) else null) orelse {
                        control.reject(error.ScreenshotNotOwned);
                        break :preview_request;
                    };
                    const runtime = init.environ_map.get("XDG_RUNTIME_DIR") orelse {
                        control.reject(error.RuntimeDirectoryMissing);
                        break :preview_request;
                    };
                    preview.start(init.io, runtime, exported) catch |err| {
                        control.reject(err);
                        break :preview_request;
                    };
                    preview_receipt = control.generation;
                },
                .status => {
                    var buffer: [1024]u8 = undefined;
                    var writer: std.Io.Writer = .fixed(&buffer);
                    try std.json.Stringify.value(.{
                        .schema = "wayspot-resident/v1",
                        .config_generation = config_generation,
                        .reload_error = reload_error,
                        .pid = std.os.linux.getpid(),
                        .picker = false,
                        .clipboard = config.clipboard != null,
                        .clipboard_state = clipboard.status(),
                        .notifications = config.notifications,
                        .wallpaper = wallpaper != null,
                        .wallpaper_outputs = if (wallpaper) |*service| service.count() else 0,
                        .tray = config.tray,
                        .tray_items = if (tray) |*service| service.count() else 0,
                        .layer = if (layer) |panel| if (panel.hasPresented()) @as([]const u8, "visible") else "starting" else if (needs_display) "failed" else "disabled",
                        .surface = if (layer) |panel| panel.visibleSurface() else null,
                    }, .{}, &writer);
                    try writer.writeByte('\n');
                    control.reply(writer.buffered());
                },
            }
        }
        if (preview_ready) {
            preview_ready = false;
            const exact_client = control.pending and control.generation == preview_receipt;
            if (preview.finish()) |raster| {
                if (exact_client) {
                    if (layer) |panel| {
                        if (panel.showScreenshot(config.screenshot_preview.?, raster, tick)) |frame| {
                            preview_frame = .{ .exact = frame, .deadline = tick +| 3000 };
                        } else |err| {
                            raster.deinit();
                            control.reject(err);
                        }
                    } else {
                        raster.deinit();
                        control.reject(error.ScreenshotPreviewUnavailable);
                    }
                } else raster.deinit();
            } else |err| {
                if (exact_client) control.reject(err);
            }
        }
        if (wallpaper) |*service| {
            if (wallpaper_ready or due(wallpaper_deadline, now(init.io))) {
                service.advance(stop.fd) catch |err| switch (err) {
                    error.Stopped => {
                        if (notifications) |*owner| try owner.flush();
                        return;
                    },
                    else => return err,
                };
                wallpaper_ready = false;
                const current_time = now(init.io);
                wallpaper_deadline = if (service.wake(current_time)) |delay| current_time +| delay else null;
                if (service.takeResult()) |success| {
                    if (rotating) {
                        if (success) control.reply("ok\n") else control.reject(error.RotationRejected);
                    }
                    rotating = false;
                }
            }
        }
        if (tray_feed) |*feed| if (tray) |*service| {
            // zig-audit: acknowledge discard
            // reason: Layer revision matching handles invalidation below.
            _ = feed.advance(service);
        };
        if (layer) |panel| {
            const watcher = if (tray) |*service| service else null;
            const feed = if (tray_feed) |*owner| owner else null;
            if (app_icons) |*cache| if (cache.advance()) panel.refreshAppIcons();
            panel.setRecording(if (can_record) recording.view(now(init.io)) else null);
            panel.setNotifications(if (notifications) |*service| service else null);
            panel.setTray(watcher, feed);
            panel.turn(init.environ_map, now(init.io)) catch |err| retireLayer(&layer, err);
            if (layer) |mounted| {
                if (mounted.recording_intent) |intent| {
                    mounted.recording_intent = null;
                    if (can_record) switch (intent) {
                        .start => |generation| if (record_start == null and recording.worker == null) {
                            const barrier = mounted.screenCaptureBarrier() catch |err| failed: {
                                std.log.warn("capture menu did not retire: {t}", .{err});
                                break :failed null;
                            };
                            if (barrier) |exact| record_start = .{ .generation = generation, .barrier = exact, .expires = tick + 1000 };
                        },
                        .cancel, .stop => recording.apply(init, intent),
                    };
                }
                if (record_start) |pending_start| {
                    if (mounted.screenCaptureReady(pending_start.barrier)) {
                        record_start = null;
                        recording.apply(init, .{ .start = pending_start.generation });
                    } else if (tick >= pending_start.expires) {
                        record_start = null;
                        std.log.warn("capture menu retirement timed out", .{});
                    }
                }
                mounted.setRecording(if (can_record) recording.view(now(init.io)) else null);
                mounted.setTray(watcher, feed);
                if (mounted.takeAppsRequest()) refresh: {
                    var discovered = Applications.discover(init.gpa, init.io, init.environ_map) catch |err| {
                        std.log.warn("application catalogue unavailable: {t}", .{err});
                        break :refresh;
                    };
                    errdefer discovered.list.deinit();
                    const rows = try discovered.search("", Applications.SearchResults.capacity);
                    const replacement = try init.gpa.create(Applications.Discovery);
                    replacement.* = discovered;
                    const retired = apps;
                    apps = replacement;
                    app_rows = rows;
                    mounted.setApps(replacement, app_rows.slice());
                    if (candidate) |pending| if (pending.layer) |staged| staged.setApps(replacement, app_rows.slice());
                    if (retired) |old| {
                        old.list.deinit();
                        init.gpa.destroy(old);
                    }
                }
                if (mounted.launch_app) |id| {
                    mounted.launch_app = null;
                    if (apps) |catalogue| {
                        const display_fd = if (@import("apps/launch.zig").inSnowman(init.environ_map)) fd: {
                            break :fd (mounted.displayPoll() catch |err| {
                                std.log.warn("application launch endpoint unavailable: {t}", .{err});
                                break :fd null;
                            }).fd;
                        } else null;
                        catalogue.launchExact(init.gpa, init.io, init.environ_map, id.text(), display_fd) catch |err| {
                            std.log.warn("application not launched: {t}", .{err});
                        };
                    }
                }
            }
        }
        if (candidate) |pending| {
            const ready: bool = stage: {
                if (pending.reuse_layers) break :stage true;
                if (layer) |panel| if (!panel.canReload()) {
                    reportReload(&control, pending.cli, error.ReloadShellBusy, &reload_error);
                    break :stage false;
                };
                if (tick >= pending.deadline) {
                    reportReload(&control, pending.cli, error.ReloadTimedOut, &reload_error);
                    break :stage false;
                }
                if (pending.layer) |panel| {
                    if (!icons_attempted) {
                        icons_attempted = true;
                        app_icons = AppIcons.init(icon_source) catch |err| blk: {
                            std.log.warn("application icon cache unavailable: {t}", .{err});
                            break :blk null;
                        };
                    }
                    if (app_icons) |*cache| panel.app_icons = cache;
                    if (apps) |catalogue| panel.setApps(catalogue, app_rows.slice());
                    panel.setNotifications(if (notifications) |*service| service else null);
                    panel.setTray(if (tray) |*watcher| watcher else null, if (tray_feed) |*feed| feed else null);
                    panel.turn(init.environ_map, tick) catch |err| {
                        reportReload(&control, pending.cli, err, &reload_error);
                        break :stage false;
                    };
                    if (!panel.reloadReady()) break :stage false;
                }
                break :stage true;
            };
            if (ready) {
                if (pending.layer) |panel| {
                    panel.staging = false;
                    panel.setRecording(if (can_record) recording.view(tick) else null);
                    if (layer) |old| panel.clipboard_base = old.clipboard_base;
                    panel.clipboard_endpoint = clipboard_endpoint;
                    if (clipboard_endpoint != null) panel.clipboard_images = &clipboard.images;
                }
                if (!pending.reuse_layers) {
                    if (accessibility_proof) if (accessibility) |*service| try service.project(null);
                    record_start = null;
                    if (layer) |old| old.close();
                    layer = pending.layer;
                    pending.layer = null;
                }
                if (active_profile) |old| {
                    old.deinit(init.gpa);
                } else if (startup_vm_live) {
                    // Startup policy bytes stay borrowed by service owners, not the interpreter.
                    vm.deinit();
                    startup_vm_live = false;
                }
                active_profile = pending;
                candidate = null;
                config_generation +%= 1;
                reportReload(&control, pending.cli, {}, &reload_error);
            } else if (reload_error != null) {
                pending.deinit(init.gpa);
                candidate = null;
            }
        }
        var tray_started = false;
        if (layer) |panel| if (tray) |*service| {
            if (tray_feed == null and service.connection != null and panel.wantsTray()) {
                if (service.observeItems()) |_| {
                    if (TrayFeed.init(@import("tray/watcher.zig").max_items)) |feed| {
                        tray_feed = feed;
                        tray_feed.?.icons = icon_source;
                        tray_started = true;
                    } else |err| std.log.warn("tray feed unavailable: {t}", .{err});
                } else |err| std.log.warn("tray observation unavailable: {t}", .{err});
            }
        };
        const time = now(init.io);
        var timeout: ?u64 = if (notification_ready or tray_ready or tray_started) 0 else null;
        if (layer) |panel| if (panel.dismiss_generation != null or panel.recording_intent != null or panel.screencast_stop != null) shorten(&timeout, 0);
        if (recording.worker != null) shorten(&timeout, 100);
        if (record_start) |pending_start| {
            if (layer) |panel| {
                shorten(&timeout, if (panel.screenCaptureReady(pending_start.barrier)) 0 else pending_start.expires -| time);
            } else record_start = null;
        }
        if (screencast) |*service| if (service.wake(time)) |ms| shorten(&timeout, ms);
        if (portal) |*service| {
            if (service.bus_ready or service.child_ready) shorten(&timeout, 0);
            if (service.wake()) |end| shorten(&timeout, end -| time);
        }
        if (notifications) |*service| if (service.wake()) |end| shorten(&timeout, end -| time);
        if (wallpaper_deadline) |end| shorten(&timeout, end -| time);
        if (tray_retry) |end| shorten(&timeout, end -| time);
        if (control.deadline) |end| shorten(&timeout, end -| time);
        const layer_display = if (layer) |panel| panel.displayPoll() catch |err| blk: {
            retireLayer(&layer, err);
            break :blk pollFd(-1);
        } else pollFd(-1);
        if (layer) |panel| if (panel.wait(time)) |ms| shorten(&timeout, ms);
        var reload_display = pollFd(-1);
        if (candidate) |pending| {
            shorten(&timeout, pending.deadline -| time);
            if (pending.layer) |panel| {
                if (panel.wait(time)) |ms| shorten(&timeout, ms);
                reload_display = panel.displayPoll() catch |err| blk: {
                    reportReload(&control, pending.cli, err, &reload_error);
                    pending.deinit(init.gpa);
                    candidate = null;
                    break :blk pollFd(-1);
                };
            }
        }
        if (preview_frame) |pending_frame| verify: {
            if (!control.pending or control.generation != preview_receipt) {
                preview_frame = null;
                break :verify;
            }
            const panel = layer orelse {
                preview_frame = null;
                control.reject(error.ScreenshotPreviewUnavailable);
                break :verify;
            };
            const shown = panel.screenshotPresented(pending_frame.exact) catch |err| {
                preview_frame = null;
                control.reject(err);
                break :verify;
            };
            if (shown) {
                preview_frame = null;
                control.reply("ok\n");
            } else if (time >= pending_frame.deadline) {
                preview_frame = null;
                control.reject(error.ScreenshotPreviewNotReady);
            } else shorten(&timeout, pending_frame.deadline - time);
        }
        const portal_bus = if (portal) |*service| service.bus.interest() catch |err| blk: {
            std.log.warn("portal bus retired: {t}", .{err});
            service.close(init.io, layer);
            portal = null;
            break :blk pollFd(-1);
        } else pollFd(-1);
        const cast_bus = if (screencast) |*service| service.busPoll() catch |err| blk: {
            std.log.warn("ScreenCast socket retired: {t}", .{err});
            service.close(layer);
            screencast = null;
            break :blk pollFd(-1);
        } else pollFd(-1);
        if (accessibility_proof) if (accessibility) |*service| try service.project(layer);
        const a11y = if (accessibility_proof)
            (if (accessibility) |*service| try service.interest() else pollFd(-1))
        else
            pollFd(-1);
        if (accessibility_ready and a11y.fd >= 0) shorten(&timeout, 0);
        const cast_pipewire = if (screencast) |*service| pollFd(service.pipewireFd()) else pollFd(-1);
        var fds = PollSet.init(.{
            .stop = pollFd(stop.fd),
            .listener = pollFd(control.listener),
            .client = pollFd(control.client),
            .notifications = pollFd(if (notifications) |*service| try service.fd() else -1),
            .notification_audio = pollFd(if (notifications) |*service| service.audioFd() else -1),
            .portal_bus = portal_bus,
            .cast_bus = cast_bus,
            .cast_pipewire = cast_pipewire,
            .proof_accessibility = a11y,
            .portal_child = pollFd(if (portal) |*service| service.childFd() else -1),
            .screenshot_preview = pollFd(preview.fd),
            .tray = pollFd(if (tray) |*service| try service.fd() else -1),
            .tray_feed = pollFd(if (tray_feed) |*feed| feed.fd else -1),
            .tray_menu = pollFd(if (tray_feed) |*feed| feed.menuFd() else -1),
            .app_icons = pollFd(if (app_icons) |*cache| cache.fd else -1),
            .wallpaper = if (wallpaper) |*service| service.pollFd() else pollFd(-1),
            .layer_display = layer_display,
            .reload_display = reload_display,
            .layer_desktop = pollFd(if (layer) |panel| panel.watch else -1),
            .layer_command = pollFd(if (layer) |panel| panel.receipt else -1),
            .layer_placement = pollFd(if (layer) |panel| panel.placementFd() else -1),
            .layer_clipboard = pollFd(if (layer) |panel| panel.clipboard_fd else -1),
            .search_paste = pollFd(if (layer) |panel| panel.searchPasteFd() else -1),
        });
        if ((try pollTurn(init.io, &fds.values, timeout)) == null) continue;
        if (fds.get(.stop).revents != 0) {
            try Stop.consume(init.io, stop.fd);
            if (notifications) |*service| try service.flush();
            return;
        }
        control_ready = fds.get(.listener).revents != 0 or fds.get(.client).revents != 0;
        notification_ready = notification_ready or fds.get(.notifications).revents != 0 or fds.get(.notification_audio).revents != 0;
        if (portal) |*service| {
            service.bus_ready = service.bus_ready or fds.get(.portal_bus).revents != 0;
            service.child_ready = service.child_ready or fds.get(.portal_child).revents != 0;
        }
        if (screencast) |*service| {
            service.bus_ready = service.bus_ready or fds.get(.cast_bus).revents != 0;
        }
        if (accessibility_proof) accessibility_ready = accessibility_ready or fds.get(.proof_accessibility).revents != 0;
        preview_ready = fds.get(.screenshot_preview).revents != 0;
        tray_ready = tray_ready or fds.get(.tray).revents != 0;
        wallpaper_ready = fds.get(.wallpaper).revents != 0;
        if (candidate) |pending| if (pending.layer) |panel| if (fds.get(.reload_display).revents != 0) {
            panel.advanceDisplay(fds.get(.reload_display).revents) catch |err| {
                reportReload(&control, pending.cli, err, &reload_error);
                pending.deinit(init.gpa);
                candidate = null;
            };
        };
        if (layer) |panel| if (fds.get(.layer_display).revents != 0)
            panel.advanceDisplay(fds.get(.layer_display).revents) catch |err| retireLayer(&layer, err);
        if (layer) |panel| if (fds.get(.layer_desktop).revents != 0)
            panel.observe() catch |err| blk: {
                panel.snowmanUnavailable();
                std.log.warn("layer Snowman data unavailable: {t}", .{err});
                break :blk;
            };
        if (layer) |panel| if (fds.get(.layer_clipboard).revents != 0 and panel.clipboard_fd == fds.get(.layer_clipboard).fd)
            panel.receiveClipboard(init.io, now(init.io)) catch |err| retireLayer(&layer, err);
        if (layer) |panel| if (fds.get(.layer_command).revents != 0)
            panel.receiveCommand() catch |err| std.log.warn("desktop command: {t}", .{err});
        if (layer) |panel| if (fds.get(.layer_placement).revents != 0)
            panel.receivePlacement(now(init.io));
        if (layer) |panel| panel.advanceRepeat(init.io) catch |err| retireLayer(&layer, err);
    }
}

// zig-audit: acknowledge anyerror
// reason: An optional panel's transport or presentation error must not stop resident capabilities.
fn retireLayer(layer: *?*LayerSurface, err: anyerror) void {
    std.log.warn("layer retired: {t}", .{err});
    if (layer.*) |bar| bar.close();
    layer.* = null;
}

// An interrupted wait belongs to the deadline owner, not a relative-timeout
// retry loop. Discard the interrupted revents and recompute all readiness.
fn pollTurn(io: std.Io, fds: []posix.pollfd, timeout: ?u64) !?usize {
    const linux = std.os.linux;
    const delay: i32 = if (timeout) |ms| @intCast(@min(ms, std.math.maxInt(i32))) else -1;
    const result = linux.poll(fds.ptr, fds.len, delay);
    switch (linux.errno(result)) {
        .SUCCESS => return result,
        .INTR => {
            try io.checkCancel();
            return null;
        },
        .NOMEM => return error.SystemResources,
        else => return error.ResidentPollFailed,
    }
}

fn due(deadline: ?u64, tick: u64) bool {
    return if (deadline) |end| tick >= end else false;
}

fn now(io: std.Io) u64 {
    return @intCast(std.Io.Clock.awake.now(io).toMilliseconds());
}
fn pollFd(fd: posix.fd_t) posix.pollfd {
    return .{ .fd = fd, .events = posix.POLL.IN, .revents = 0 };
}
fn shorten(timeout: *?u64, delay: u64) void {
    timeout.* = if (timeout.*) |old| @min(old, delay) else delay;
}

test "capability configuration is strict and individually optional" {
    const value = try std.json.parseFromSlice(LegacyConfig, std.testing.allocator, "{\"picker\":false,\"notifications\":false,\"tray\":false,\"wallpaper\":null}", .{});
    defer value.deinit();
    try std.testing.expect(!value.value.picker and !value.value.notifications and !value.value.tray and value.value.wallpaper == null);
    try std.testing.expectError(error.UnknownField, std.json.parseFromSlice(LegacyConfig, std.testing.allocator, "{\"unknown\":true}", .{}));
}

test "resident config admits only bounded regular file bytes" {
    const io = std.testing.io;
    const linux = std.os.linux;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try fixture.dir.realPath(io, &root_buf)];
    const good = "{\"picker\":false,\"notifications\":false,\"tray\":false,\"wallpaper\":null}";
    try fixture.dir.writeFile(io, .{ .sub_path = "config", .data = good });
    try fixture.dir.symLink(io, "config", "linked", .{});
    try fixture.dir.createDir(io, "directory", .default_dir);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mknodat(
        fixture.dir.handle,
        "fifo",
        linux.S.IFIFO | 0o600,
        0,
    )));
    try fixture.dir.symLink(io, "fifo", "linked-fifo", .{});
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    var bytes: [config_capacity]u8 = undefined;
    for ([_][]const u8{ "config", "linked" }) |name| {
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ root, name });
        try std.testing.expectEqualStrings(good, try @import("wayspot_view").profile.read(io, path, &bytes));
    }
    for ([_][]const u8{ "directory", "fifo", "linked-fifo" }) |name| {
        const path = try std.fmt.bufPrint(&path_buf, "{s}/{s}", .{ root, name });
        try std.testing.expectError(error.ResidentConfigNotRegularFile, @import("wayspot_view").profile.read(io, path, &bytes));
    }
    var padded: [config_capacity]u8 = @splat(' ');
    @memcpy(padded[0..good.len], good);
    try fixture.dir.writeFile(io, .{ .sub_path = "below", .data = padded[0 .. padded.len - 1] });
    try fixture.dir.writeFile(io, .{ .sub_path = "limit", .data = &padded });
    const below = try std.fmt.bufPrint(&path_buf, "{s}/below", .{root});
    try std.testing.expectEqualSlices(u8, padded[0 .. padded.len - 1], try @import("wayspot_view").profile.read(io, below, &bytes));
    const limit = try std.fmt.bufPrint(&path_buf, "{s}/limit", .{root});
    try std.testing.expectError(error.StreamTooLong, @import("wayspot_view").profile.read(io, limit, &bytes));
}

test "wallpaper directory follows the profile, never the launch directory" {
    const t = std.testing;
    var fixture = t.tmpDir(.{});
    defer fixture.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const root = try fixture.dir.realPathFileAlloc(t.io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "desktop.lua" });
    try fixture.dir.writeFile(t.io, .{ .sub_path = "desktop.lua", .data = "return {wallpaper='./wallpapers'}" });
    const config = try readProfile(t.io, a, &vm, path);
    try t.expectEqualStrings(try std.fs.path.join(a, &.{ root, "wallpapers" }), config.wallpaper.?.directory.?);
    try t.expectError(error.WallpaperPathInvalid, parseLuaConfig(a, &vm, "return {wallpaper='./..'}"));
    try t.expectError(error.WallpaperPathInvalid, parseLuaConfig(a, &vm, "return {wallpaper='./a/b'}"));
}

test "profile requires local modules explicitly, caches exports, and refuses escaped files" {
    const t = std.testing;
    const io = t.io;
    var fixture = t.tmpDir(.{});
    defer fixture.cleanup();
    try fixture.dir.createDir(io, "myBeautifulComponents", .default_dir);
    try fixture.dir.createDir(io, "wayspot", .default_dir);
    try fixture.dir.writeFile(io, .{ .sub_path = "wayspot/clipboard.lua", .data = "error('cannot shadow builtin')" });
    try fixture.dir.writeFile(io, .{ .sub_path = "wayspot/typo.lua", .data = "return true" });
    try fixture.dir.writeFile(io, .{ .sub_path = "myBeautifulComponents/options.lua", .data =
        \\assert(io == nil and os == nil and package == nil and load == nil and _G == nil)
        \\return { notifications = false }
    });
    try fixture.dir.writeFile(io, .{ .sub_path = "myBeautifulComponents/clipboard.lua", .data =
        \\local options = require("myBeautifulComponents.options")
        \\return { notifications = options.notifications, tray = false }
    });
    try fixture.dir.writeFile(io, .{ .sub_path = "myBeautifulComponents/cycle.lua", .data = "return require('myBeautifulComponents.cycle')" });
    try fixture.dir.writeFile(io, .{ .sub_path = "myBeautifulComponents/loop.lua", .data = "while true do end" });
    try fixture.dir.symLink(io, "clipboard.lua", "myBeautifulComponents/alias.lua", .{});
    try fixture.dir.symLink(io, "myBeautifulComponents", "link", .{ .is_directory = true });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try fixture.dir.realPath(io, &root_buf)];
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/snowman.lua", .{root});
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    try fixture.dir.writeFile(io, .{ .sub_path = "snowman.lua", .data =
        \\local component = require("myBeautifulComponents.clipboard")
        \\assert(component == require("myBeautifulComponents.clipboard"))
        \\assert(type(require("wayspot.clipboard").list) == "function")
        \\return component
    });
    const config = try readProfile(io, arena.allocator(), &vm, path);
    try t.expect(!config.notifications and !config.tray);
    try t.expect(vm.modules.root == null);
    try t.expectEqual(2, vm.modules.files);
    for ([_][]const u8{ "require('link.clipboard')", "require('myBeautifulComponents.alias')", "require('../clipboard')", "require('wayspot.typo')", "require('myBeautifulComponents.cycle')" }) |bad| {
        try t.expectError(error.ScriptRejected, profileSource(io, fixture.dir, path, arena.allocator(), &vm, bad));
    }
    try t.expectError(error.InstructionLimit, profileSource(io, fixture.dir, path, arena.allocator(), &vm, "require('myBeautifulComponents.loop')"));
}

fn profileSource(io: std.Io, fixture: std.Io.Dir, path: []const u8, allocator: std.mem.Allocator, vm: *Shell.Runtime, source: []const u8) !Config {
    try fixture.writeFile(io, .{ .sub_path = "snowman.lua", .data = source });
    try vm.modules.open(io, path);
    defer vm.modules.close();
    return parseLuaConfig(allocator, vm, source);
}

test "resident poll distinguishes timeout from actual descriptor readiness" {
    const io = std.testing.io;
    const linux = std.os.linux;
    const fd_result = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(fd_result));
    const fd: posix.fd_t = @intCast(fd_result);
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    defer file.close(io);
    var fds = [_]posix.pollfd{pollFd(fd)};
    try std.testing.expectEqual(@as(?usize, 0), try pollTurn(io, &fds, 0));
    try std.testing.expectEqual(@as(i16, 0), fds[0].revents);
    const value: u64 = 1;
    try file.writeStreamingAll(io, std.mem.asBytes(&value));
    try std.testing.expectEqual(@as(?usize, 1), try pollTurn(io, &fds, 0));
    try std.testing.expect(fds[0].revents & posix.POLL.IN != 0);
}

test "clipboard capture requires explicit private path and validated limits" {
    const t = std.testing;
    const defaults = try std.json.parseFromSlice(LegacyConfig, t.allocator, "{}", .{});
    defer defaults.deinit();
    try t.expect(defaults.value.clipboard == null);
    const off = try std.json.parseFromSlice(LegacyConfig, t.allocator, "{\"clipboard\":null}", .{});
    defer off.deinit();
    try t.expect(off.value.clipboard == null);
    const enabled = try std.json.parseFromSlice(LegacyConfig, t.allocator,
        \\{"picker":false,"clipboard":{"directory":"/private/history","limits":{"days":7,"entries":12}}}
    , .{});
    defer enabled.deinit();
    const capture = enabled.value.clipboard.?;
    try capture.validate();
    try t.expectEqual(7, capture.limits.days);
    try t.expectEqual(12, capture.limits.entries);
    try t.expectEqual(128 * 1024 * 1024, capture.limits.copy_bytes);
    try t.expectEqual(2 * 1024 * 1024 * 1024, capture.limits.total_bytes);
    try t.expectError(error.MissingField, std.json.parseFromSlice(LegacyConfig, t.allocator, "{\"clipboard\":{}}", .{}));
    try t.expectError(error.UnknownField, std.json.parseFromSlice(LegacyConfig, t.allocator,
        \\{"clipboard":{"directory":"/private/history","limits":{"day":3}}}
    , .{}));
    for ([_][]const u8{ "", "relative", "/private\x00other" }) |directory| {
        const invalid: Clipboard.Config = .{ .directory = directory };
        try t.expectError(error.PrivateClipboardDirectoryRequired, invalid.validate());
    }
    const invalid: Clipboard.Config = .{ .directory = "/private", .limits = .{ .total_bytes = 1 } };
    try t.expectError(error.InvalidClipboardLimits, invalid.validate());
}

test "resident tray item is opt-in and targets a configured surface" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const allocator = arena.allocator();
    const defaults = try parseLuaConfig(allocator, &vm, "return {}");
    try t.expect(defaults.tray_item == null and defaults.layer == null and defaults.layers == null);
    try t.expectError(error.TrayItemRequiresTray, parseLuaConfig(allocator, &vm, "return { tray = false, tray_item = 'apps' }"));
    try t.expectError(error.TrayItemRequiresNamedSurface, parseLuaConfig(allocator, &vm, "return { tray_item = 'apps' }"));
    const configured = try parseLuaConfig(allocator, &vm,
        \\local layer = require("wattle.layer")
        \\local text = require("wattle.text")
        \\return { tray_item = "apps", surfaces = { apps = layer.new {
        \\    width = 120, height = 40,
        \\    view = function() return text.new { text = "test" } end, on_key = function() end,
        \\} } }
    );
    try t.expectEqualStrings("apps", configured.tray_item.?.slice());
}

test "resident ScreenCast service remains explicit and requires a consent picker" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const off = try parseLuaConfig(a, &vm, "return {}");
    try t.expect(!off.screencast);
    try t.expectError(error.ScreenCastRequiresPortalPicker, parseLuaConfig(a, &vm, "return { screencast = true }"));
    const configured = try parseLuaConfig(a, &vm,
        \\local layer = require("wattle.layer")
        \\local text = require("wattle.text")
        \\return { portal = "picker", screencast = true, surfaces = { picker = layer.new {
        \\    width = 120, height = 40,
        \\    view = function() return text.new { text = "consent" } end, on_key = function() end,
        \\} } }
    );
    try t.expect(configured.screencast);
    try t.expectEqualStrings("picker", configured.portal.?.slice());
}

test "resident Lua config copies its service policy out of Lua" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const off = try parseLuaConfig(arena.allocator(), &vm, "return { wallpaper = nil, clipboard = nil }");
    try t.expect(off.notifications and off.tray and off.wallpaper == null and off.clipboard == null);
    const value = try parseLuaConfig(arena.allocator(), &vm,
        \\local home = "/fixture"
        \\return {
        \\    notifications = false, tray = true, wallpaper = home .. "/images",
        \\    clipboard = { directory = home .. "/history", limits = { days = 7, entries = 12 } },
        \\}
    );
    try t.expect(!value.notifications and value.tray);
    try t.expectEqualStrings("/fixture/images", value.wallpaper.?.directory.?);
    try t.expectEqualStrings("/fixture/history", value.clipboard.?.directory);
    try t.expectEqual(7, value.clipboard.?.limits.days);
    try t.expectEqual(12, value.clipboard.?.limits.entries);
    try t.expectEqual(128 * 1024 * 1024, value.clipboard.?.limits.copy_bytes);
}

test "Lua wallpaper admits exact output names and strict fit rules" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(a, &vm,
        \\local image = "/fixture/wide.png"
        \\return { wallpaper = { outputs = { ["DP-1"] = { image = image, fit = "stretch" } } } }
    );
    const policy = config.wallpaper.?;
    try t.expect(policy.directory == null);
    try t.expectEqual(1, policy.outputs.len);
    try t.expectEqualStrings("DP-1", policy.outputs[0].name);
    try t.expectEqualStrings("/fixture/wide.png", policy.outputs[0].image);
    try t.expectEqual(.stretch, policy.outputs[0].fit);
    try t.expectError(error.WallpaperConfigEmpty, parseLuaConfig(a, &vm, "return {wallpaper = {outputs = {}}}"));
    try t.expectError(error.WallpaperPathInvalid, parseLuaConfig(a, &vm, "return {wallpaper = {outputs = {panel = {image = 'relative.png'}}}}"));
    try t.expectError(error.WallpaperFitInvalid, parseLuaConfig(a, &vm, "return {wallpaper = {outputs = {panel = {image = '/image.png', fit = 'typo'}}}}"));
}

test "resident Lua refuses unknown keys, wrong types and unbounded scripts" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    try t.expectError(error.ExpectedTable, parseLuaConfig(a, &vm, "return false"));
    try t.expectError(error.ExpectedConfigKey, parseLuaConfig(a, &vm, "return { true }"));
    try t.expectError(error.ExpectedBoolean, parseLuaConfig(a, &vm, "return { notifications = 1 }"));
    try t.expectError(error.UnknownField, parseLuaConfig(a, &vm, "return { notification = true }"));
    try t.expectError(error.UnknownField, parseLuaConfig(a, &vm, "return { clipboard = { directory = '/private', limits = { day = 3 } } }"));
    try t.expectError(error.MissingField, parseLuaConfig(a, &vm, "return { clipboard = {} }"));
    try t.expectError(error.ExpectedInteger, parseLuaConfig(a, &vm, "return { clipboard = { directory = '/private', limits = { entries = 1.5 } } }"));
    try t.expectError(error.InvalidClipboardLimits, parseLuaConfig(a, &vm, "return { clipboard = { directory = '/private', limits = { days = -1 } } }"));
    try t.expectError(error.ScriptRejected, parseLuaConfig(a, &vm, "return os.getenv('HOME')"));
    try t.expectError(error.InstructionLimit, parseLuaConfig(a, &vm, "while true do end"));
}

test "Lua modules author geometry and focus intent from the active desktop" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local layer = require("wattle.layer")
        \\local layout = require("wattle.layout")
        \\local button = require("wattle.button")
        \\local focus = require("snowman.focus")
        \\local windows = require("snowman.windows")
        \\return { layer = layer.new {
        \\    width = 90, height = 80, edge = "left",
        \\    view = function(...)
        \\        assert(select("#", ...) == 0)
        \\        assert(state == nil)
        \\        local children = {}
        \\        local list, status = windows.list()
        \\        if not list then
        \\            assert(status == "unavailable")
        \\            return require("wattle.text").new {text = "offline"}
        \\        end
        \\        for _, window in ipairs(list) do
        \\            children[#children + 1] = button.new {
        \\                height = 20, text = window.title, fill = window.active and 0x123456 or 0x444444,
        \\                action = focus.window(window.id),
        \\            }
        \\        end
        \\        return layout.column { children = children }
        \\    end,
        \\} }
    );
    const Snowman = @import("snowman.zig");
    var snapshot: Snowman.Snapshot = .{ .focused = 3, .window_count = 2 };
    const title = "quote \" slash \\ braces {}";
    snapshot.windows[0] = .{ .id = 2, .len = title.len };
    @memcpy(snapshot.windows[0].bytes[0..title.len], title);
    snapshot.windows[1] = .{ .id = 3, .len = 1 };
    snapshot.windows[1].bytes[0] = '3';
    const fallback = try Shell.renderFrame(&vm, config.layer.?, null);
    try t.expect(fallback.snowman);
    try t.expectEqualStrings("offline", fallback.tree.nodes[0].bytes[0..fallback.tree.nodes[0].len]);
    const first = try Shell.renderFrame(&vm, config.layer.?, &snapshot);
    try t.expect(first.snowman);
    try t.expectEqual(2, first.tree.count);
    try t.expectEqualStrings(title, first.tree.nodes[0].bytes[0..first.tree.nodes[0].len]);
    try t.expectEqual(20, first.tree.nodes[1].y);
    try t.expectEqual(3, first.tree.nodes[1].action.?.focus.id);
    try t.expectEqual(0x123456, first.tree.nodes[1].fill.?);
    snapshot.focused = 2;
    const next = try Shell.renderFrame(&vm, config.layer.?, &snapshot);
    try t.expectEqual(0x123456, next.tree.nodes[0].fill.?);
    try t.expectEqual(0x444444, next.tree.nodes[1].fill.?);
}

test "display map watches full logical bounds, including a negative origin and a disabled monitor" {
    const t = std.testing;
    const Snowman = @import("snowman.zig");
    const bytes =
        \\{"schema":"snowman-command/v1","ok":true,"operation":"desktop_get","serial":1,"data":{
        \\"incarnation_id":"0123456789abcdef0123456789abcdef","windows_mapped_filter":true,"display_revision":13,
        \\"monitors":[{"id":13,"name":"DP-1","enabled":true,"logical_output_id":7,"width_px":1920,"height_px":1080,"refresh_mhz":240000},
        \\{"id":15,"name":"HDMI-A-1","enabled":true,"logical_output_id":3,"width_px":3840,"height_px":2160,"refresh_mhz":60000},
        \\{"id":16,"name":"DP-3","enabled":false,"logical_output_id":null}],
        \\"outputs":[{"id":3,"work_area":{"x":0,"y":0,"width":2560,"height":1376},
        \\"bounds":{"x":0,"y":0,"width":2560,"height":1440},"scale":{"numerator":3,"denominator":2}},
        \\{"id":7,"work_area":{"x":-1920,"y":0,"width":1920,"height":1018},
        \\"bounds":{"x":-1920,"y":0,"width":1920,"height":1080},"scale":{"numerator":1,"denominator":1}}],
        \\"workspaces":[],"windows":[]}}
    ;
    const report = try Snowman.Report.init(t.allocator, bytes ++ "\n");
    defer report.deinit();
    const display = report.displays().?;
    try t.expectEqual(13, display.revision);
    try t.expectEqual(3, display.count);
    try t.expectEqual(15, display.rows()[1].id);
    try t.expectEqual(3, display.rows()[1].output.?.id);
    try t.expect(display.rows()[2].output == null);

    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm, @embedFile("displays.lua"));
    const layer = config.layer.?;
    const waiting = try Shell.renderFrame(&vm, layer, null);
    try t.expect(waiting.snowman and waiting.displays);
    const frame = try Shell.render(&vm, layer, .{ .width = layer.width, .height = layer.height, .displays = &display });
    try t.expect(frame.snowman and frame.displays);
    var matched: usize = 0;
    for (frame.tree.nodes[0..frame.tree.count]) |*node| {
        const label = node.bytes[0..node.len];
        // Both tiles share one scale and a two-pixel gutter. Neither subtracts panel reservations.
        if (node.fill == 0x81e5c4) {
            try t.expectEqual(@as([3]u32, .{ 102, 211, 118 }), .{ node.x, node.width, node.height });
            matched += 1;
        }
        if (node.fill == 0x98bdff) {
            try t.expectEqual(@as([3]u32, .{ 315, 282, 158 }), .{ node.x, node.width, node.height });
            matched += 1;
        }
        for ([_][]const u8{ "1920 × 1080 at -1920, 0    1×", "3840 × 2160   60 Hz", "2560 × 1440 at 0, 0    1.5×", "Disabled" }) |expected| {
            if (std.mem.eql(u8, label, expected)) matched += 1;
        }
    }
    try t.expectEqual(6, matched);
    var full = display;
    for (full.entries[2..], 2..) |*monitor, index| {
        monitor.* = display.entries[1];
        monitor.id = 100 + index;
        monitor.output.?.id = 200 + index;
        monitor.output.?.bounds.x = @intCast((index - 1) * 2560);
    }
    full.count = full.entries.len;
    const large = try Shell.render(&vm, layer, .{ .width = layer.width, .height = layer.height, .displays = &full });
    try t.expect(large.displays);
    report.parsed.value.data.outputs[0].bounds = null;
    try t.expect(report.displays() == null);
}

fn displayPickerReport() !@import("snowman.zig").Report {
    const Snowman = @import("snowman.zig");
    const bytes =
        \\{"schema":"snowman-command/v1","ok":true,"operation":"desktop_get","serial":1,"data":{
        \\"incarnation_id":"0123456789abcdef0123456789abcdef","windows_mapped_filter":true,"display_revision":31,
        \\"monitors":[{"id":5,"name":"DP-1","enabled":true,"logical_output_id":7,"width_px":1920,"height_px":1080,"refresh_mhz":60000,
        \\"modes":[{"width":1920,"height":1080,"refresh_mhz":59940,"preferred":false},
        \\{"width":1920,"height":1080,"refresh_mhz":60000,"preferred":true}],"modes_truncated":true},
        \\{"id":6,"name":"DP-2","enabled":false,"logical_output_id":null,"modes":[],"modes_truncated":false}],
        \\"outputs":[{"id":7,"gap":4,"work_area":{"x":0,"y":0,"width":1920,"height":1018},
        \\"bounds":{"x":0,"y":0,"width":1920,"height":1080},"scale":{"numerator":1,"denominator":1}}],
        \\"workspaces":[],"windows":[]}}
    ;
    return Snowman.Report.init(std.testing.allocator, bytes ++ "\n");
}

test "display picker preserves exact timings and resets a local mode choice on revision change" {
    const t = std.testing;
    const report = try displayPickerReport();
    defer report.deinit();
    var display = report.displays().?;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm, @embedFile("displays.lua"));
    const spec = config.layer.?;
    const state: Snapshot.State = .{ .width = spec.width, .height = spec.height, .displays = &display };
    const initial = try Shell.render(&vm, spec, state);
    try t.expect(initial.displays);
    try t.expect((try Shell.onKey(&vm, spec.on_key.?, .{ .name = "Return" })) == .redraw);
    const modes = try Shell.render(&vm, spec, state);
    var matched: usize = 0;
    for (modes.tree.nodes[0..modes.tree.count]) |node| {
        for ([_][]const u8{ "1920 × 1080    59.940 Hz", "1920 × 1080    60.000 Hz", "Inventory truncated; only reported modes shown", "Preferred", "Current" }) |label|
            if (std.mem.eql(u8, node.bytes[0..node.len], label)) {
                matched += 1;
            };
    }
    try t.expectEqual(5, matched);
    try t.expect((try Shell.onKey(&vm, spec.on_key.?, .{ .name = "Return" })) == .redraw);
    const chosen = try Shell.render(&vm, spec, state);
    matched = 0;
    for (chosen.tree.nodes[0..chosen.tree.count]) |node| {
        if (std.mem.eql(u8, node.bytes[0..node.len], "Local choice only: 1920 × 1080    59.940 Hz")) matched += 1;
    }
    try t.expectEqual(1, matched);
    display.revision += 1;
    const changed = try Shell.render(&vm, spec, state);
    for (changed.tree.nodes[0..changed.tree.count]) |node| {
        try t.expect(!std.mem.startsWith(u8, node.bytes[0..node.len], "Local choice only:"));
    }
    try t.expect((try Shell.onKey(&vm, spec.on_key.?, .{ .name = "Return" })) == .redraw);
    const reset = try Shell.render(&vm, spec, state);
    matched = 0;
    for (reset.tree.nodes[0..reset.tree.count]) |node| {
        if (std.mem.eql(u8, node.bytes[0..node.len], "Enter selects locally; Esc returns to map")) matched += 1;
    }
    try t.expectEqual(1, matched);
    try t.expect((try Shell.onKey(&vm, spec.on_key.?, .{ .name = "Escape" })) == .redraw);
    const map = try Shell.render(&vm, spec, state);
    try t.expect(map.displays);
    try t.expect(try Shell.onScroll(&vm, spec.on_scroll.?, 15));
    try t.expect((try Shell.onKey(&vm, spec.on_key.?, .{ .name = "Return" })) == .redraw);
    const empty = try Shell.render(&vm, spec, state);
    matched = 0;
    for (empty.tree.nodes[0..empty.tree.count]) |node| {
        if (std.mem.eql(u8, node.bytes[0..node.len], "No advertised alternatives")) matched += 1;
    }
    try t.expectEqual(1, matched);
    display.entries[1].modes = null;
    const unavailable = try Shell.render(&vm, spec, state);
    for (unavailable.tree.nodes[0..unavailable.tree.count]) |node|
        try t.expect(!std.mem.eql(u8, node.bytes[0..node.len], "No advertised alternatives"));
    try t.expect((try Shell.onKey(&vm, spec.on_key.?, .{ .name = "Return" })) == .redraw);
    const pending = try Shell.render(&vm, spec, state);
    matched = 0;
    for (pending.tree.nodes[0..pending.tree.count]) |node| {
        if (std.mem.eql(u8, node.bytes[0..node.len], "Awaiting mode inventory")) matched += 1;
    }
    try t.expectEqual(1, matched);
}

test "Lua shell rejects a filesystem import and invalid views" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    try t.expectError(error.ScriptRejected, parseLuaConfig(t.allocator, &vm, "return require('os')"));
    try t.expectError(error.ScriptRejected, parseLuaConfig(t.allocator, &vm, "return { layer = { view = function() return {} end } }"));
    const bad = try parseLuaConfig(t.allocator, &vm,
        \\return { layer = require('wattle.layer').new { view = function(_) while true do end end } }
    );
    const Snowman = @import("snowman.zig");
    try t.expectError(error.InstructionLimit, Shell.renderFrame(&vm, bad.layer.?, &@as(Snowman.Snapshot, .{})));
}

test "importing the catalogue or a source does not open a feed unless a view reads it" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local builtins = require("wayspot")
        \\local ignored = require("snowman.workspaces")
        \\assert(type(ignored.list) == "function")
        \\return { layer = builtins.wattle.layer.new {
        \\    width = 120, height = 30,
        \\    view = function() return builtins.wattle.text.new { text = "Wattle only" } end,
        \\} }
    );
    const frame = try Shell.renderFrame(&vm, config.layer.?, null);
    try t.expect(!frame.snowman);
    try t.expectEqualStrings("Wattle only", frame.tree.nodes[0].bytes[0..frame.tree.nodes[0].len]);
}

test "Lua output factory fits two named layers and views see configured logical size" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(arena.allocator(), &vm,
        \\local layer = require("wattle.layer")
        \\local outputs = require("wattle.outputs")
        \\local text = require("wattle.text")
        \\return { layers = function()
        \\    local specs = {}
        \\    for _, output in ipairs(outputs.list()) do
        \\        specs[#specs + 1] = layer.new {
        \\            output = output.name, width = "fill", height = 44,
        \\            view = function()
        \\                local width, height = layer.size()
        \\                return text.new {text = output.name .. ":" .. width, width = width, height = height}
        \\            end,
        \\        }
        \\    end
        \\    return specs
        \\end }
    );
    const layers = try Shell.plan(&vm, arena.allocator(), config.layers.?, &.{ .{ .name = "left" }, .{ .name = "right" } });
    try t.expectEqual(2, layers.count);
    try t.expect(layers.items[0].fill_width and layers.items[1].fill_width);
    const first = try Shell.renderSized(&vm, layers.items[0], 1264, 44, null);
    const second = try Shell.renderSized(&vm, layers.items[1], 1008, 44, null);
    try t.expectEqualStrings("left:1264", first.tree.nodes[0].bytes[0..first.tree.nodes[0].len]);
    try t.expectEqualStrings("right:1008", second.tree.nodes[0].bytes[0..second.tree.nodes[0].len]);
    try t.expectEqual(1008, second.tree.nodes[0].width);
    for (layers.items[0..layers.count]) |spec| spec.release(arena.allocator(), &vm.vm);
    var healthy: ?Shell.Layer = null;
    defer if (healthy) |spec| spec.release(t.allocator, &vm.vm);
    const output_sets = [_][]const Shell.Output{
        &.{ .{ .name = "DP-1" }, .{ .name = "HDMI-A-1" } },
        &.{.{ .name = "HDMI-A-1" }},
        &.{},
        &.{ .{ .name = "HDMI-A-1" }, .{ .name = "DP-1" } },
    };
    for (0..128) |cycle| {
        const outputs = output_sets[cycle % output_sets.len];
        const candidate = try Shell.plan(&vm, t.allocator, config.layers.?, outputs);
        defer for (candidate.items[0..candidate.count], 0..) |spec, index| {
            if (cycle != 0 or index != 1) spec.release(t.allocator, &vm.vm);
        };
        if (cycle == 0) healthy = candidate.items[1];
        try t.expectEqual(outputs.len, candidate.count);
        for (candidate.items[0..candidate.count], outputs) |spec, output|
            try t.expectEqualStrings(output.name, spec.output.?);
        const frame = try Shell.renderSized(&vm, healthy.?, 1008, 44, null);
        try t.expectEqualStrings("HDMI-A-1:1008", frame.tree.nodes[0].bytes[0..frame.tree.nodes[0].len]);
    }
}

test "Lua key can return the same focus target as a painted button" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local layer = require("wattle.layer")
        \\local button = require("wattle.button")
        \\local keyboard = require("wattle.keyboard")
        \\local focus = require("snowman.focus")
        \\return { layer = layer.new {
        \\    view = function()
        \\        return button.new {
        \\            text = keyboard.focused() and "focused" or "idle",
        \\            action = focus.workspace(4),
        \\        }
        \\    end,
        \\    on_key = function(key)
        \\        if key.name == "Tab" then return true end
        \\        if key.name == "Escape" then return keyboard.leave() end
        \\        if key.name == "Return" then return focus.workspace(4) end
        \\    end,
        \\} }
    );
    const layer = config.layer.?;
    const view = try Shell.render(&vm, layer, .{ .width = 600, .height = 44, .keyboard_focused = true });
    try t.expectEqualStrings("focused", view.tree.nodes[0].bytes[0..view.tree.nodes[0].len]);
    const on_key = layer.on_key.?;
    try t.expect((try Shell.onKey(&vm, on_key, .{ .name = "Right" })) == .none);
    try t.expect((try Shell.onKey(&vm, on_key, .{ .name = "Tab" })) == .redraw);
    try t.expect((try Shell.onKey(&vm, on_key, .{ .name = "Escape" })) == .leave);
    const intent = try Shell.onKey(&vm, on_key, .{ .name = "Return" });
    try t.expectEqual(view.tree.nodes[0].action.?, intent.activate);
    try t.expect((try Shell.onKey(&vm, on_key, .{ .name = "Return", .pressed = true, .repeated = true })) == .none);
    try t.expect((try Shell.onKey(&vm, on_key, .{ .name = "Escape", .pressed = true, .repeated = true })) == .none);
    try t.expect((try Shell.onKey(&vm, on_key, .{ .name = "Tab", .pressed = true, .repeated = true })) == .redraw);
}

test "notification count is demand tracked and distinguishes zero from unavailable" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local builtins = require("wayspot")
        \\local notifications = builtins.notifications
        \\return { layer = builtins.wattle.layer.new {
        \\    view = function()
        \\        local count, status = notifications.active_count()
        \\        return builtins.wattle.text.new { text = count == nil and status or tostring(count) }
        \\    end,
        \\} }
    );
    const spec = config.layer.?;
    var state: Snapshot.State = .{ .width = 80, .height = 30 };
    const offline = try Shell.render(&vm, spec, state);
    try t.expect(offline.notifications and !offline.snowman);
    try t.expectEqualStrings("unavailable", offline.tree.nodes[0].bytes[0..offline.tree.nodes[0].len]);
    state.notification_count = 0;
    const empty = try Shell.render(&vm, spec, state);
    try t.expectEqualStrings("0", empty.tree.nodes[0].bytes[0..empty.tree.nodes[0].len]);
    state.notification_count = 1;
    const active = try Shell.render(&vm, spec, state);
    try t.expectEqualStrings("1", active.tree.nodes[0].bytes[0..active.tree.nodes[0].len]);
}

test "Lua tray rows and Back keep private targets across paint and keys" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local tray = require("wayspot.tray")
        \\local button = require("wattle.button")
        \\local layout = require("wattle.layout")
        \\local selected
        \\local previous
        \\return { layer = require('wattle.layer').new {
        \\    view = function()
        \\        local menu = assert(tray.menu())
        \\        assert(menu.item == nil and menu.parent == nil and menu.generation == nil)
        \\        assert(menu.rows[2].action == nil and menu.rows[3].action == nil)
        \\        if previous then
        \\            if previous.back and not menu.back then
        \\                assert(tray.corresponding_row(previous, menu, 1) == 1)
        \\            elseif tray.same_menu(previous, menu) then
        \\                assert(tray.corresponding_row(previous, menu, 1) == 1)
        \\            end
        \\        end
        \\        previous = menu
        \\        selected = menu.back or menu.rows[1].action
        \\        assert(next(selected) == nil)
        \\        selected.id, selected.generation, selected.row = 88, 99, 101
        \\        return layout.row { children = {
        \\            button.new { text = "choose", action = selected },
        \\        } }
        \\    end,
        \\    on_key = function(key)
        \\        if key.name == "Return" then return selected end
        \\        tray.open_menu(42)
        \\        return {kind = "tray_invoke", id = 42, generation = 8, row = 11}
        \\    end,
        \\} }
    );
    var feed = try TrayFeed.init(1);
    defer feed.deinit();
    feed.open_menu = .{
        .target = .{ .item = .{}, .path = @splat(0), .path_len = 0 },
        .snapshot = .{ .item_id = 42, .generation = 8, .layout = .{ .count = 3 } },
    };
    const snapshot = &feed.open_menu.?.snapshot.?;
    snapshot.layout.rows[0] = .{ .id = 11, .submenu = true, .length = 7 };
    @memcpy(snapshot.layout.rows[0].label[0..7], "One\nTwo");
    snapshot.layout.rows[1] = .{ .id = 15, .enabled = false };
    snapshot.layout.rows[2] = .{ .id = 19, .separator = true };
    const layer = config.layer.?;
    const state: Snapshot.State = .{ .width = 80, .height = 30, .tray_feed = &feed, .tray = &feed.snapshot };
    const root = try Shell.render(&vm, layer, state);
    const child = root.tree.nodes[0].action.?.tray_navigate;
    try t.expectEqual(42, child.item);
    try t.expectEqual(8, child.generation);
    try t.expectEqual(11, child.direction.child);
    try t.expectEqualStrings("One\nTwo", snapshot.layout.rows[0].text());
    try t.expectEqual(root.tree.nodes[0].action.?, (try Shell.onKey(&vm, layer.on_key.?, .{ .name = "Return" })).activate);
    const same_menu = try Shell.render(&vm, layer, state);
    try t.expectEqual(root.tree.nodes[0].action.?, same_menu.tree.nodes[0].action.?);
    snapshot.generation = 9;
    snapshot.depth = 1;
    snapshot.layout.parent = 11;
    snapshot.layout.rows[0] = .{ .id = 22 };
    const submenu = try Shell.render(&vm, layer, state);
    try t.expect(submenu.tree.nodes[0].action.?.tray_navigate.direction == .back);
    try t.expectEqual(submenu.tree.nodes[0].action.?, (try Shell.onKey(&vm, layer.on_key.?, .{ .name = "Return" })).activate);
    try t.expectError(error.ScriptRejected, Shell.onKey(&vm, layer.on_key.?, .{ .name = "Space" }));
    snapshot.generation = 10;
    snapshot.depth = 0;
    snapshot.layout.parent = 0;
    snapshot.layout.rows[0] = .{ .id = 11, .submenu = true };
    const returned = try Shell.render(&vm, layer, state);
    try t.expectEqual(11, returned.tree.nodes[0].action.?.tray_navigate.direction.child);
}

test "Lua tray image and click share a registration id without exposing its transport" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local builtins = require("wayspot")
        \\local tray, wattle = builtins.tray, builtins.wattle
        \\return { layer = wattle.layer.new { view = function()
        \\    local items, status = tray.items()
        \\    if not items then return wattle.text.new { text = status } end
        \\    assert(items[1].service == nil and items[1].path == nil and items[1].pixels == nil)
        \\    local menu = items[1].can_menu and tray.open_menu(items[1].id) or nil
        \\    return wattle.button.new {
        \\        width = 36, height = 30,
        \\        child = wattle.image.new { source = items[1].icon, width = 20, height = 18 },
        \\        action = items[1].can_activate and tray.activate(items[1].id) or menu,
        \\        secondary = menu,
        \\    }
        \\end } }
    );
    const Snap = @import("tray/host.zig").Snapshot;
    var pixels: [4]u8 = .{ 0x55, 0x77, 0xaa, 0xff };
    var snapshot: Snap = .{ .count = 1 };
    snapshot.entries[0] = .{ .id = 42, .width = 1, .height = 1, .pixels = &pixels };
    const spec = config.layer.?;
    const offline = try Shell.render(&vm, spec, .{ .width = 64, .height = 32 });
    try t.expect(offline.tray and !offline.snowman);
    try t.expectEqualStrings("unavailable", offline.tree.nodes[0].bytes[0..offline.tree.nodes[0].len]);
    const live = try Shell.render(&vm, spec, .{ .width = 64, .height = 32, .tray = &snapshot });
    try t.expectEqual(2, live.tree.count);
    try t.expectEqual(42, live.tree.nodes[0].action.?.tray_activate);
    try t.expectEqual(42, live.tree.nodes[1].image.?.tray);
    try t.expectEqual(8, live.tree.nodes[1].x);
    try t.expectEqual(6, live.tree.nodes[1].y);
    @memcpy(snapshot.entries[0].menu_path[0..9], "/TrayMenu");
    snapshot.entries[0].menu_len = 9;
    const both = try Shell.render(&vm, spec, .{ .width = 64, .height = 32, .tray = &snapshot });
    try t.expectEqual(42, both.tree.nodes[0].action.?.tray_activate);
    try t.expectEqual(@as(?u32, 42), both.tree.nodes[0].secondary_id);
    snapshot.entries[0].activation = false;
    const menu_only = try Shell.render(&vm, spec, .{ .width = 64, .height = 32, .tray = &snapshot });
    try t.expectEqual(42, menu_only.tree.nodes[0].action.?.tray_menu);
    try t.expectEqual(@as(?u32, 42), menu_only.tree.nodes[0].secondary_id);
}

test "notification banner is a non-reserving, fixed-size pointer layer" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\return { notification_banner = require('wattle.layer').new { width = 360, height = 96, edge = "top", level = "overlay", align = "end", margin = 12, view = function() return {} end } }
    );
    const banner = config.notification_banner.?;
    try t.expect(banner.edge == .top and banner.alignment == .end and !banner.reserve and banner.on_key == null);
    try t.expectError(error.NotificationBannerConfig, parseLuaConfig(t.allocator, &vm,
        \\return { notification_banner = require('wattle.layer').new { width = "fill", view = function() return {} end } }
    ));
    try t.expectError(error.NotificationBannerConfig, parseLuaConfig(t.allocator, &vm,
        \\return { notification_banner = require('wattle.layer').new { view = function() return {} end, on_key = function() end } }
    ));
}

test "authored role handles are opaque and lifecycle fields do not select layer placement" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(arena.allocator(), &vm,
        \\local layer, text = require("wattle.layer"), require("wattle.text")
        \\local options = { edge = "right", level = "overlay", align = "end", width = 310, height = 45,
        \\    view = function() return text.new { text = "same view" } end }
        \\local authored = layer.new(options)
        \\assert(type(authored) == "function")
        \\options.edge = "top"
        \\return { layer = authored, surfaces = { panel = authored }, notification_banner = authored }
    );
    const mounted = config.layer.?;
    const named = config.surfaces[0].role.layer;
    const banner = config.notification_banner.?;
    try t.expectEqual(.overlay, mounted.level);
    try t.expectEqual(.right, mounted.edge.?);
    try t.expectEqual(.end, mounted.alignment);
    try t.expect(!mounted.reserve and !named.reserve and !banner.reserve);
    try t.expectEqual(mounted.edge, named.edge);
    try t.expectEqual(mounted.edge, banner.edge);
    try t.expectEqual(mounted.level, named.level);
    try t.expectEqual(mounted.level, banner.level);
    try t.expectEqual(mounted.width, named.width);
    for ([_]Shell.Layer{ mounted, named, banner }) |spec| {
        const rendered = try Shell.renderFrame(&vm, spec, null);
        try t.expectEqualStrings("same view", rendered.tree.nodes[0].bytes[0..rendered.tree.nodes[0].len]);
    }
    try t.expectError(error.ScriptRejected, parseLuaConfig(
        arena.allocator(),
        &vm,
        "return { surfaces = { forged = { edge = 'center', view = function() end } } }",
    ));
    try t.expectError(error.ScriptRejected, parseLuaConfig(
        arena.allocator(),
        &vm,
        "return { layer = require('wattle.popup').new { view = function() end } }",
    ));
    try t.expectError(error.ScriptRejected, parseLuaConfig(
        arena.allocator(),
        &vm,
        "local l = require('wattle.layer'); return { layer = l.new { view = function() end, popup = l.new {} } }",
    ));
    try t.expectError(error.ScriptRejected, parseLuaConfig(
        arena.allocator(),
        &vm,
        "local layer = require('wattle.layer').new {}; layer.edge = 'left'; return {}",
    ));
    try t.expectError(error.LayerConfig, parseLuaConfig(
        arena.allocator(),
        &vm,
        "return { layer = require('wattle.layer').new { edge = 'center', reserve = true, view = function() end } }",
    ));
}

test "Settings window previews modes and applies spacing to the observed logical output" {
    const t = std.testing;
    const io = t.io;
    var files = t.tmpDir(.{});
    defer files.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    try files.dir.createDirPath(io, "views");
    try files.dir.writeFile(io, .{ .sub_path = "views/settings.lua", .data = @embedFile("settings.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "views/appearance.lua", .data = @embedFile("appearance.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "views/framed_window.lua", .data = @embedFile("framed-window.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "theme.lua", .data = @embedFile("clipboard-theme.lua") });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try files.dir.realPath(io, &root_buf)];
    const path = try std.fs.path.join(arena.allocator(), &.{ root, "snowman.lua" });
    const config = try profileSource(io, files.dir, path, arena.allocator(), &vm, "return {surfaces={settings=require('views.settings')()}}");
    const spec = config.surfaces[0].role.window;
    const report = try displayPickerReport();
    defer report.deinit();
    var display = report.displays().?;
    var state: Snapshot.State = .{ .width = spec.width, .height = spec.height };
    var frame = try Shell.renderView(&vm, spec.view, state);
    try t.expect(frame.displays and frame.snowman);

    const Find = struct {
        fn token(view: *const Shell.Frame, name: []const u8) !Shell.WindowAction {
            for (view.tree.nodes[0..view.tree.count]) |*node| {
                const action = node.action orelse continue;
                if (action == .window_action and std.mem.eql(u8, action.window_action.text(), name)) return action.window_action;
            }
            return error.MissingWindowAction;
        }
    };
    state.displays = &display;
    frame = try Shell.renderView(&vm, spec.view, state);
    const mode = try Find.token(&frame, "mode:31:5:1");
    try t.expect(try Shell.onAction(&vm, spec.on_action.?, mode));
    frame = try Shell.renderView(&vm, spec.view, state);
    for (frame.tree.nodes[0..frame.tree.count]) |node| {
        if (std.mem.indexOf(u8, node.bytes[0..node.len], "59.940 Hz  ·  Selected") != null) break;
    } else return error.MissingModePreview;
    display.revision += 1;
    frame = try Shell.renderView(&vm, spec.view, state);
    try t.expect(!try Shell.onAction(&vm, spec.on_action.?, mode));
    try t.expect(try Shell.onAction(&vm, spec.on_action.?, try Find.token(&frame, "appearance")));
    state = .{ .width = 520, .height = 440 };
    frame = try Shell.renderView(&vm, spec.view, state);
    try t.expect(frame.displays and frame.snowman);
    state = .{ .width = 900, .height = 620, .displays = &display };
    frame = try Shell.renderView(&vm, spec.view, state);
    try t.expect(try Shell.onAction(&vm, spec.on_action.?, try Find.token(&frame, "accent:2")));
    try t.expect(try Shell.onAction(&vm, spec.on_action.?, try Find.token(&frame, "gap-zero")));
    frame = try Shell.renderView(&vm, spec.view, state);
    for (frame.tree.nodes[0..frame.tree.count]) |node| {
        const action = node.action orelse continue;
        if (action != .output_gap) continue;
        try t.expectEqual(7, action.output_gap.output_id);
        try t.expectEqual(0, action.output_gap.gap);
        break;
    } else return error.MissingGapAction;
    const before = display;
    display.entries[0].output.?.gap = 0;
    try t.expect(@TypeOf(display).changed(&before, &display));
    try t.expect(!@TypeOf(display).changed(&display, &display));
    frame = try Shell.renderView(&vm, spec.view, state);
    for (frame.tree.nodes[0..frame.tree.count]) |node| {
        if (node.action) |action| try t.expect(action != .output_gap);
    }
    display.entries[1].output = display.entries[0].output;
    display.entries[1].output.?.id = 8;
    display.entries[1].output.?.gap = 254;
    frame = try Shell.renderView(&vm, spec.view, state);
    try t.expect(try Shell.onAction(&vm, spec.on_action.?, try Find.token(&frame, "gap-next")));
    for (0..2) |_| {
        frame = try Shell.renderView(&vm, spec.view, state);
        try t.expect(try Shell.onAction(&vm, spec.on_action.?, try Find.token(&frame, "gap-more")));
    }
    frame = try Shell.renderView(&vm, spec.view, state);
    for (frame.tree.nodes[0..frame.tree.count]) |node| {
        const action = node.action orelse continue;
        if (action != .output_gap) continue;
        try t.expectEqual(8, action.output_gap.output_id);
        try t.expectEqual(255, action.output_gap.gap);
        break;
    } else return error.MissingGapAction;
    display.entries[1].output = null;
    frame = try Shell.renderView(&vm, spec.view, state);
    for (frame.tree.nodes[0..frame.tree.count]) |node| {
        if (node.action) |action| try t.expect(action != .output_gap);
    }
    try t.expect(try Shell.onAction(&vm, spec.on_action.?, try Find.token(&frame, "displays")));
    state.displays = &display;
    frame = try Shell.renderView(&vm, spec.view, state);
    try t.expect(frame.displays);
    try t.expect(try Shell.onAction(&vm, spec.on_action.?, try Find.token(&frame, "connector:32:6")));
    state = .{ .width = 360, .height = 270, .displays = &display };
    frame = try Shell.renderView(&vm, spec.view, state);
    try t.expect(frame.displays);
}

test "named toplevel shares authored view and input without layer fields" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(arena.allocator(), &vm,
        \\local window = require("wattle.window")
        \\local button = require("wattle.button")
        \\return { surfaces = { workbench = window.new {
        \\    title = "Workbench", app_id = "wayspot.workbench", width = 480, height = 280,
        \\    view = function() return button.new { width = 60, text = "Close", action = window.close() } end,
        \\    on_key = function(key) if key.name == "Escape" and not key.pressed then return window.close() end end,
        \\} } }
    );
    const spec = config.surfaces[0].role.window;
    try t.expectEqualStrings("Workbench", spec.title);
    try t.expectEqualStrings("wayspot.workbench", spec.app_id);
    try t.expectEqual(@as(u32, 480), spec.width);
    const frame = try Shell.renderView(&vm, spec.view, .{ .width = 80, .height = 24, .keyboard_focused = true });
    try t.expectEqual(Shell.Action.window_close, frame.tree.nodes[0].action.?);
    const effect = try Shell.onKey(&vm, spec.on_key.?, .{ .name = "Escape", .pressed = false });
    try t.expectEqual(Shell.Action.window_close, effect.activate);
    try t.expectError(error.UnknownField, parseLuaConfig(
        arena.allocator(),
        &vm,
        "return { surfaces = { w = require('wattle.window').new { title='W', app_id='w', edge='top', view=function() end } } }",
    ));
    try t.expectError(error.PortalRequiresNamedSurface, parseLuaConfig(
        arena.allocator(),
        &vm,
        "return { portal='w', surfaces={w=require('wattle.window').new{title='W', app_id='w', view=function() end}} }",
    ));
    try t.expectError(error.ScriptRejected, parseLuaConfig(
        arena.allocator(),
        &vm,
        "return { layer = require('wattle.window').new { title='W', app_id='w', view=function() end } }",
    ));
}

test "screenshot image authority is a window-local supplied handle" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(arena.allocator(), &vm,
        \\local window = require("wattle.window")
        \\local layer = require("wattle.layer")
        \\local screenshot = require("wayspot.screenshot")
        \\local image = require("wattle.image")
        \\local text = require("wattle.text")
        \\return { portal = "picker", screenshot_preview = "preview", surfaces = {
        \\    picker = layer.new { view = function() assert(screenshot.image() == nil); return text.new {} end },
        \\    preview = window.new { title = "Preview", app_id = "wayspot.preview", view = function()
        \\        local source = screenshot.image()
        \\        return source and image.new { source = source } or text.new { text = "empty" }
        \\    end },
        \\} }
    );
    const spec = for (config.surfaces) |surface| {
        if (surface.role == .window) break surface.role.window;
    } else return error.MissingPreview;
    const empty = try Shell.renderView(&vm, spec.view, .{ .width = 300, .height = 200 });
    try t.expectEqualStrings("empty", empty.tree.nodes[0].bytes[0..empty.tree.nodes[0].len]);
    const ready = try Shell.renderView(&vm, spec.view, .{ .width = 300, .height = 200, .screenshot_size = .{ .width = 1920, .height = 1080 } });
    try t.expect(ready.tree.count == 1 and ready.tree.nodes[0].image.? == .screenshot);
    try t.expectError(error.ScreenshotPreviewRequiresWindow, parseLuaConfig(
        arena.allocator(),
        &vm,
        "local layer = require('wattle.layer'); return { portal='p', screenshot_preview='p', surfaces={p=layer.new {view=function() end}} }",
    ));
    const forged = try parseLuaConfig(
        arena.allocator(),
        &vm,
        "return { layer=require('wattle.layer').new {view=function() return {width=10,height=10,screenshot_image=true} end} }",
    );
    try t.expectError(error.ScriptRejected, Shell.renderFrame(&vm, forged.layer.?, null));
}

test "active notification and application reads copy data, not authority" {
    const t = std.testing;
    const History = @import("notifications/history.zig");
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local layer = require("wattle.layer")
        \\local layout = require("wattle.layout")
        \\local button = require("wattle.button")
        \\local text = require("wattle.text")
        \\local notifications = require("wayspot.notifications")
        \\local apps = require("wayspot.apps")
        \\return { layer = layer.new {
        \\    view = function()
        \\        local item, status = notifications.active()
        \\        local list, app_status = apps.list()
        \\        if not list then assert(app_status == "unavailable") end
        \\        if not item then return text.new { text = status or "empty" } end
        \\        assert(item.received_at == 42 and item.summary == "First\nTitle" and item.body == "Body" and item.app == "app" and item.body_label == "Body")
        \\        assert(list[1].id == "test.desktop" and list[1].exec == nil)
        \\        return layout.row { children = {
        \\            button.new { width = 150, text = item.label, action = notifications.dismiss(item.generation) },
        \\            button.new { width = 150, text = list[1].name, action = apps.launch(list[1].id) },
        \\        } }
        \\    end,
        \\} }
    );
    const spec = config.layer.?;
    var state: Snapshot.State = .{ .width = 320, .height = 40 };
    const offline = try Shell.render(&vm, spec, state);
    try t.expect(offline.active_notification and offline.apps and !offline.notifications);
    try t.expectEqualStrings("unavailable", offline.tree.nodes[0].bytes[0..offline.tree.nodes[0].len]);
    state.notification_count = 0;
    state.apps = &.{};
    const empty = try Shell.render(&vm, spec, state);
    try t.expectEqualStrings("empty", empty.tree.nodes[0].bytes[0..empty.tree.nodes[0].len]);
    var fixture = History.testRequest(0, "First\nTitle");
    fixture.body = "Body";
    var notice = try History.Presentation.init(t.allocator, .{ .id = 4, .generation = 12 }, fixture);
    defer notice.deinit(t.allocator);
    notice.received_at = 42;
    state.active_notification = &notice;
    state.notification_count = 1;
    state.apps = &.{.{ .id = "test.desktop", .name = "Test\napp\x7f" }};
    const frame = try Shell.render(&vm, spec, state);
    try t.expectEqualStrings("First Title", frame.tree.nodes[0].bytes[0..frame.tree.nodes[0].len]);
    try t.expectEqualStrings("Test app ", frame.tree.nodes[1].bytes[0..frame.tree.nodes[1].len]);
    try t.expectEqualStrings("Test\napp\x7f", state.apps.?[0].name);
    try t.expectEqual(12, frame.tree.nodes[0].action.?.notification_dismiss);
    try t.expectEqualStrings("test.desktop", frame.tree.nodes[1].action.?.app_launch.text());
}

test "authored notification banner renders title-only and full notices" {
    const t = std.testing;
    const io = t.io;
    const History = @import("notifications/history.zig");
    var files = t.tmpDir(.{});
    defer files.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    try files.dir.writeFile(io, .{ .sub_path = "notification.lua", .data = @embedFile("notification-canary.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "theme.lua", .data = @embedFile("clipboard-theme.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "test.lua", .data = "return {notifications=true, notification_banner=require('notification')}" });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try files.dir.realPath(io, &root_buf)];
    const path = try std.fs.path.join(arena.allocator(), &.{ root, "test.lua" });
    const banner = (try readProfile(io, arena.allocator(), &vm, path)).notification_banner.?;
    for ([_][]const u8{ "", "Body text" }) |body| {
        var fixture = History.testRequest(0, "Title only");
        fixture.body = body;
        var notice = try History.Presentation.init(t.allocator, .{ .id = 4, .generation = 12 }, fixture);
        defer notice.deinit(t.allocator);
        const frame = try Shell.render(&vm, banner, .{ .width = 362, .height = 104, .notification_count = 1, .active_notification = &notice });
        var title = false;
        var text_body = false;
        var dismiss = false;
        for (frame.tree.nodes[0..frame.tree.count]) |node| {
            const bytes = node.bytes[0..node.len];
            title = title or std.mem.eql(u8, bytes, "Title only");
            text_body = text_body or std.mem.eql(u8, bytes, "Body text");
            if (node.action) |action| switch (action) {
                .notification_dismiss => |generation| dismiss = generation == 12,
                else => {},
            };
        }
        try t.expect(title and dismiss);
        try t.expectEqual(body.len != 0, text_body);
    }
}

test "viewport fits, reveals, and scrolls rows without choosing a row" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local viewport = require("wattle.viewport")
        \\local text = require("wattle.text")
        \\return { layer = require("wattle.layer").new { view = function()
        \\    local v = viewport.new()
        \\    local first, count, last = v.fit(8, 3)
        \\    assert(first == 1 and count == 3 and last == 6)
        \\    assert(v.scroll(6) == 0 and v.scroll(9) == 1 and v.range() == 2)
        \\    assert(v.scroll(8) == 0 and v.scroll(-8) == 0 and v.range() == 2)
        \\    assert(v.scroll(-7) == -1 and v.range() == 1)
        \\    assert(v.reveal(6) == 4 and v.reveal(4, "end") == 2)
        \\    assert(v.scroll(900) == 4 and v.range() == 6)
        \\    assert(v.scroll(80) == 0 and v.scroll(-14) == 0 and v.scroll(-1) == -1)
        \\    first, count = v.fit(1, 3)
        \\    assert(first == 1 and count == 1 and v.scroll(15) == 0)
        \\    v.reset()
        \\    first, count = v.range()
        \\    assert(first == 1 and count == 0)
        \\    return text.new { text = "viewport" }
        \\end } }
    );
    const frame = try Shell.render(&vm, config.layer.?, .{ .width = 150, .height = 34 });
    try t.expectEqualStrings("viewport", frame.tree.nodes[0].bytes[0..frame.tree.nodes[0].len]);
}

test "a Lua keyboard capture requests one exact catalogue query" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const cfg = try parseLuaConfig(t.allocator, &vm,
        \\local apps = require("wayspot.apps")
        \\local keyboard = require("wattle.keyboard")
        \\local button = require("wattle.button")
        \\local text = require("wattle.text")
        \\local query = ""
        \\return {layer = require('wattle.layer').new {
        \\    view = function()
        \\        if keyboard.mode() ~= "find" then
        \\            return button.new {text = "Apps", action = keyboard.capture("find")}
        \\        end
        \\        local page = apps.search(query)
        \\        local rows = page.rows
        \\        if not rows or #rows == 0 then return text.new {text = page.status} end
        \\        assert(page.status == "ready" and page.first == 1)
        \\        return button.new {text = rows[1].name, action = apps.launch(rows[1].id)}
        \\    end,
        \\    on_key = function(key)
        \\        if key.text then query = query .. key.text; return true end
        \\    end,
        \\}}
    );
    const spec = cfg.layer.?;
    var state: Snapshot.State = .{ .width = 200, .height = 45 };
    const idle = try Shell.render(&vm, spec, state);
    try t.expectEqualStrings("find", idle.tree.nodes[0].action.?.keyboard_capture.text());
    try t.expect(!idle.apps);
    const effect = try Shell.onKey(&vm, spec.on_key.?, .{ .name = "", .text = "é" });
    try t.expect(effect == .redraw);
    state.keyboard_focused = true;
    state.keyboard_mode = "find";
    state.apps = &.{.{ .id = "old.desktop", .name = "Old result" }};
    const pending = try Shell.render(&vm, spec, state);
    try t.expectEqualStrings("é", pending.apps_query.?.text());
    try t.expectEqualStrings("pending", pending.tree.nodes[0].bytes[0..pending.tree.nodes[0].len]);
    try t.expect(pending.tree.nodes[0].action == null);
    state.apps_query = "é";
    state.apps_matches = &.{.{ .id = "new.desktop", .name = "New result" }};
    const ready = try Shell.render(&vm, spec, state);
    try t.expectEqualStrings("new.desktop", ready.tree.nodes[0].action.?.app_launch.text());
}

test "Lua popup owns a separate view and key handler without changing its bar" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local popup = require("wattle.popup")
        \\local keyboard = require("wattle.keyboard")
        \\local button = require("wattle.button")
        \\local text = require("wattle.text")
        \\return { layer = require('wattle.layer').new {
        \\    view = function()
        \\        return button.new { text = popup.visible() and "Open" or "Apps", action = popup.toggle() }
        \\    end,
        \\    popup = popup.new {
        \\        width = 360, height = 302,
        \\        view = function() return text.new { text = "Search apps" } end,
        \\        on_key = function(key) if key.name == "Escape" then return keyboard.leave() end end,
        \\    },
        \\} }
    );
    const spec = config.layer.?;
    const closed = try Shell.render(&vm, spec, .{ .width = 700, .height = 40 });
    const opened = try Shell.render(&vm, spec, .{ .width = 700, .height = 40, .popup_visible = true });
    try t.expectEqualStrings("Apps", closed.tree.nodes[0].bytes[0..closed.tree.nodes[0].len]);
    try t.expectEqualStrings("Open", opened.tree.nodes[0].bytes[0..opened.tree.nodes[0].len]);
    try t.expectEqual(Shell.Action.popup_toggle, opened.tree.nodes[0].action.?);
    const popup = spec.popup.?;
    try t.expectEqual(360, popup.width);
    try t.expectEqual(302, popup.height);
    const frame = try Shell.renderFrame(&vm, .{ .width = popup.width, .height = popup.height, .view = popup.view }, null);
    try t.expectEqualStrings("Search apps", frame.tree.nodes[0].bytes[0..frame.tree.nodes[0].len]);
    try t.expect((try Shell.onKey(&vm, popup.on_key, .{ .name = "Escape" })) == .leave);
}

test "a profile can define independent surfaces without a bar" {
    const t = std.testing;
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(arena.allocator(), &vm,
        \\local text = require("wattle.text")
        \\local surface = require("wattle.surface")
        \\return { surfaces = {
        \\    apps = require('wattle.layer').new {
        \\        width = 320, height = 200,
        \\        view = function() return text.new { text = surface.visible("apps") and "Open" or "Closed" } end,
        \\        on_key = function() end,
        \\    },
        \\    clipboard = require('wattle.layer').new { width = 350, height = 300, view = function() return text.new { text = "Clipboard" } end, on_key = function() end },
        \\} }
    );
    try t.expect(config.layer == null and config.layers == null);
    try t.expectEqual(2, config.surfaces.len);
    const apps = for (config.surfaces) |entry| {
        if (std.mem.eql(u8, entry.name.slice(), "apps")) break entry;
    } else return error.MissingSurface;
    const frame = try Shell.render(&vm, apps.role.layer, .{ .width = 320, .height = 200, .active_surface = apps.name });
    try t.expectEqualStrings("Open", frame.tree.nodes[0].bytes[0..frame.tree.nodes[0].len]);
    try t.expectError(error.SurfaceNameInvalid, parseLuaConfig(arena.allocator(), &vm, "return {surfaces={['../apps']=require('wattle.layer').new{view=function() end,on_key=function() end}}}"));
}

test "clipboard excerpts are available before the exact selected preview arrives" {
    const t = std.testing;
    const List = @import("clipboard/list.zig");
    const Preview = @import("clipboard/preview.zig");
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local clipboard = require("wayspot.clipboard")
        \\local text = require("wattle.text")
        \\return { layer = require('wattle.layer').new { view = function()
        \\    local page = clipboard.list()
        \\    assert(page.first == 1 and page.total == 2 and page.status == "ready")
        \\    assert(page.session == nil and page.generation == nil and page.reset == nil)
        \\    local copies = page.rows
        \\    local value, status, lines = clipboard.preview(copies[2])
        \\    if value then assert(value == "selected\nÅ" and #lines == 2 and lines[2].text == "Å") end
        \\    return text.new { text = copies[2].excerpt .. ": " .. (lines and lines[1].text or status) }
        \\end } }
    );
    var entries = [_]List.Entry{
        .{ .key = .{ .id = 1, .token = @splat(1), .pinned = false }, .created = 100, .bytes = 8, .image = false },
        .{ .key = .{ .id = 2, .token = @splat(2), .pinned = false }, .created = 101, .bytes = 8, .image = false },
    };
    const excerpt = "quoted \"text\"";
    @memcpy(entries[1].excerpt_bytes[0..excerpt.len], excerpt);
    entries[1].excerpt_len = excerpt.len;
    var result: Preview.Result = .{ .handle = 9, .text = try Preview.decode("\x02\x00previous") };
    const state: Snapshot.State = .{
        .width = 150,
        .height = 60,
        .transient = true,
        .clipboard = .{ .status = .ready, .base = 9, .time_seconds = 102, .entries = &entries, .preview = &result },
    };
    const pending = try Shell.render(&vm, config.layer.?, state);
    try t.expectEqual(@as(?u64, 10), pending.clipboard_preview);
    try t.expectEqualStrings("quoted \"text\": pending", pending.tree.nodes[0].bytes[0..pending.tree.nodes[0].len]);
    result = .{ .handle = 10, .text = try Preview.decode("\x02\x00selected\nÅ") };
    const shown = try Shell.render(&vm, config.layer.?, state);
    try t.expectEqualStrings("quoted \"text\": selected", shown.tree.nodes[0].bytes[0..shown.tree.nodes[0].len]);
}

test "nested Lua padding insets contents without shrinking the painted button" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local layout = require("wattle.layout")
        \\local button = require("wattle.button")
        \\local text = require("wattle.text")
        \\local clipboard = require("wayspot.clipboard")
        \\return { layer = require('wattle.layer').new { view = function()
        \\    return layout.column { padding = 5, gap = 3, children = {
        \\        button.new {
        \\            height = 32, padding = {left=10,right=2,top=3,bottom=1},
        \\            fill = 1, action = clipboard.restore({handle=7}),
        \\            child = layout.row { padding = 2, children = {text.new {text="a",padding=0,font="monospace"}} },
        \\        },
        \\        text.new { height = 20, text = "next" },
        \\    } }
        \\end } }
    );
    const frame = try Shell.render(&vm, config.layer.?, .{ .width = 100, .height = 70 });
    try t.expectEqual(3, frame.tree.count);
    const box = frame.tree.nodes[0];
    try t.expectEqual(@as([4]u32, .{ 5, 5, 90, 32 }), .{ box.x, box.y, box.width, box.height });
    try t.expectEqual(@as(?[4]u32, .{ 3, 2, 1, 10 }), box.padding);
    try t.expectEqual(@as(u64, 7), box.action.?.clipboard_restore);
    const child = frame.tree.nodes[1];
    try t.expectEqual(@as([4]u32, .{ 17, 10, 74, 24 }), .{ child.x, child.y, child.width, child.height });
    try t.expectEqual(@as(?[4]u32, @splat(0)), child.padding);
    try t.expectEqual(View.Font.monospace, child.font);
    try t.expectEqual(View.Font.ui, frame.tree.nodes[2].font);
    try t.expectEqual(@as(u32, 40), frame.tree.nodes[2].y);
    try t.expectEqual(@as(?[4]u32, null), frame.tree.nodes[2].padding);
    try t.expectError(error.ScriptRejected, Shell.render(&vm, config.layer.?, .{ .width = 20, .height = 70 }));
}

test "Lua padding rejects invalid units and unknown sides at render time" {
    const t = std.testing;
    for ([_][:0]const u8{
        "return {layer=require('wattle.layer').new {view=function() return require('wattle.text').new{text='a',padding=-1} end}}",
        "return {layer=require('wattle.layer').new {view=function() return require('wattle.text').new{text='a',padding=2.5} end}}",
        "return {layer=require('wattle.layer').new {view=function() return require('wattle.text').new{text='a',padding={inside=1}} end}}",
    }) |source| {
        var vm: Shell.Runtime = undefined;
        try vm.init();
        defer vm.deinit();
        const config = try parseLuaConfig(t.allocator, &vm, source);
        try t.expectError(error.ScriptRejected, Shell.render(&vm, config.layer.?, .{ .width = 60, .height = 40 }));
    }
}

test "explicit Lua fields beat styles and only typography passes to descendants" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local layout = require("wattle.layout")
        \\local text = require("wattle.text")
        \\local pane = {font="monospace", color=0xabcdef, fill=0x101820, padding=4}
        \\local label = {color=0x405060}
        \\return { layer = require('wattle.layer').new { view = function()
        \\    return layout.column {style=pane, children={
        \\        text.new {height=21, text="inherited"},
        \\        layout.row {height=21, children={
        \\            text.new {width=40, text="styled", style=label},
        \\            text.new {text="explicit", style=label, color=0x708090, font="ui"},
        \\        }},
        \\    }}
        \\end } }
    );
    const frame = try Shell.render(&vm, config.layer.?, .{ .width = 100, .height = 65 });
    try t.expectEqual(4, frame.tree.count);
    const inherited = frame.tree.nodes[1];
    try t.expectEqual(View.Font.monospace, inherited.font);
    try t.expectEqual(@as(u32, 0xabcdef), inherited.color);
    try t.expectEqual(@as(u32, 4), inherited.x);
    try t.expect(inherited.fill == null and inherited.padding == null);
    try t.expectEqual(@as(u32, 0x405060), frame.tree.nodes[2].color);
    try t.expectEqual(View.Font.monospace, frame.tree.nodes[2].font);
    try t.expectEqual(@as(u32, 0x708090), frame.tree.nodes[3].color);
    try t.expectEqual(View.Font.ui, frame.tree.nodes[3].font);
}

test "Lua style tables cannot smuggle layout or actions" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\return {layer=require('wattle.layer').new {view=function()
        \\    return require("wattle.text").new {text="x",style={width=20}}
        \\end}}
    );
    try t.expectError(error.ScriptRejected, Shell.render(&vm, config.layer.?, .{ .width = 50, .height = 32 }));
}

test "growing siblings divide leftover pixels and preserve exact paired hit geometry" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local layout = require("wattle.layout")
        \\local button = require("wattle.button")
        \\local clipboard = require("wayspot.clipboard")
        \\return {layer=require('wattle.layer').new {view=function() return layout.row {padding=2,gap=3,children={
        \\    button.new {width=20,text="fixed",action=clipboard.restore({handle=1})},
        \\    button.new {grow=1,text="a",overflow="ellipsis",action=clipboard.restore({handle=2})},
        \\    button.new {grow=2,text="b",action=clipboard.restore({handle=3})},
        \\}} end}}
    );
    const frame = try Shell.render(&vm, config.layer.?, .{ .width = 100, .height = 30 });
    try t.expectEqual(3, frame.tree.count);
    try t.expectEqual(@as([3]u32, .{ 20, 23, 47 }), .{ frame.tree.nodes[0].width, frame.tree.nodes[1].width, frame.tree.nodes[2].width });
    try t.expectEqual(@as([3]u32, .{ 2, 25, 51 }), .{ frame.tree.nodes[0].x, frame.tree.nodes[1].x, frame.tree.nodes[2].x });
    try t.expectEqual(@as(u64, 2), frame.tree.nodes[1].action.?.clipboard_restore);
    try t.expect(frame.tree.nodes[1].overflow == .ellipsis);
    try t.expectError(error.ScriptRejected, Shell.render(&vm, config.layer.?, .{ .width = 31, .height = 30 }));
}

test "the authored Apps and Tray use the same viewport with different wheel selection" {
    const t = std.testing;
    const io = t.io;
    var files = t.tmpDir(.{});
    defer files.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    try files.dir.createDirPath(io, "views");
    try files.dir.writeFile(io, .{ .sub_path = "views/scroll_thumb.lua", .data = @embedFile("scroll-thumb.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "views/app_label.lua", .data = @embedFile("app-label.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "apps.lua", .data = @embedFile("apps-canary.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "tray.lua", .data = @embedFile("tray-menu-canary.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "theme.lua", .data = @embedFile("clipboard-theme.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "test.lua", .data =
        \\local layer = require("wattle.layer")
        \\local text = require("wattle.text")
        \\return { layer = layer.new {
        \\    view = function() return text.new {} end,
        \\    popup = require("tray")(2),
        \\}, surfaces = { apps = require("apps")() } }
    });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try files.dir.realPath(io, &root_buf)];
    const path = try std.fs.path.join(arena.allocator(), &.{ root, "test.lua" });
    const config = try readProfile(io, arena.allocator(), &vm, path);
    const apps = config.surfaces[0].role.layer;
    const catalogue: []const Applications.SearchResults.Row = &.{
        .{ .id = "a.desktop", .name = "Alpha" },   .{ .id = "b.desktop", .name = "Beta" },
        .{ .id = "c.desktop", .name = "Charlie" }, .{ .id = "d.desktop", .name = "Delta" },
        .{ .id = "e.desktop", .name = "Echo" },    .{ .id = "f.desktop", .name = "Foxtrot" },
        .{ .id = "g.desktop", .name = "Golf" },    .{ .id = "h.desktop", .name = "Hotel" },
    };
    const apps_state: Snapshot.State = .{ .width = 360, .height = 302, .transient = true, .apps = catalogue };
    try t.expect((try Shell.render(&vm, apps, apps_state)).apps);
    try t.expect((try Shell.onKey(&vm, apps.on_key.?, .{ .name = "Up", .pressed = true })) == .redraw);
    try t.expect((try Shell.render(&vm, apps, apps_state)).apps);
    try t.expectEqualStrings("h.desktop", (try Shell.onKey(&vm, apps.on_key.?, .{ .name = "Return" })).activate.app_launch.text());
    try t.expect((try Shell.onKey(&vm, apps.on_key.?, .{ .name = "Down", .pressed = true })) == .redraw);
    try t.expect((try Shell.render(&vm, apps, apps_state)).apps);
    try t.expect((try Shell.onKey(&vm, apps.on_key.?, .{ .name = "Down", .pressed = true })) == .redraw);
    try t.expect((try Shell.render(&vm, apps, apps_state)).apps);
    try t.expect(!(try Shell.onScroll(&vm, apps.on_scroll.?, 6)));
    try t.expect(try Shell.onScroll(&vm, apps.on_scroll.?, 9));
    try t.expect((try Shell.render(&vm, apps, apps_state)).apps);
    // Beta is still visible, so Apps keeps that item rather than the screen slot.
    try t.expectEqualStrings("b.desktop", (try Shell.onKey(&vm, apps.on_key.?, .{ .name = "Return" })).activate.app_launch.text());

    var feed = try TrayFeed.init(1);
    defer feed.deinit();
    feed.open_menu = .{
        .target = .{ .item = .{}, .path = @splat(0), .path_len = 0 },
        .snapshot = .{ .item_id = 42, .generation = 8, .layout = .{ .count = 5 } },
    };
    const snapshot = &feed.open_menu.?.snapshot.?;
    for (snapshot.layout.rows[0..5], 0..) |*row, i| {
        row.* = .{ .id = @intCast(11 + i), .enabled = i != 1, .length = 1 };
        row.label[0] = 'A' + @as(u8, @intCast(i));
    }
    const popup = config.layer.?.popup.?;
    const tray_state: Snapshot.State = .{ .width = 260, .height = 102, .tray_feed = &feed, .tray = &feed.snapshot };
    try t.expect((try Shell.renderView(&vm, popup.view, tray_state)).tray);
    try t.expectEqual(11, (try Shell.onKey(&vm, popup.on_key, .{ .name = "Return" })).activate.tray_invoke.row);
    try t.expect((try Shell.onKey(&vm, popup.on_key, .{ .name = "Down", .pressed = true })) == .redraw);
    try t.expect((try Shell.renderView(&vm, popup.view, tray_state)).tray);
    try t.expectEqual(13, (try Shell.onKey(&vm, popup.on_key, .{ .name = "Return" })).activate.tray_invoke.row);
    try t.expect(try Shell.onScroll(&vm, popup.on_scroll.?, 15));
    try t.expect((try Shell.renderView(&vm, popup.view, tray_state)).tray);
    // The same wheel movement takes the tray's highlight to the next item's slot.
    try t.expectEqual(14, (try Shell.onKey(&vm, popup.on_key, .{ .name = "Return" })).activate.tray_invoke.row);
}

test "real clipboard view keeps selection across a smaller viewport and a new page" {
    const t = std.testing;
    const List = @import("clipboard/list.zig");
    const Preview = @import("clipboard/preview.zig");
    const io = t.io;
    var files = t.tmpDir(.{});
    defer files.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    try files.dir.createDirPath(io, "views");
    try files.dir.writeFile(io, .{ .sub_path = "views/scroll_thumb.lua", .data = @embedFile("scroll-thumb.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "clipboard.lua", .data = @embedFile("clipboard-canary.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "theme.lua", .data = @embedFile("clipboard-theme.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "test.lua", .data = "return {layer=require('clipboard')()}" });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try files.dir.realPath(io, &root_buf)];
    const path = try std.fs.path.join(arena.allocator(), &.{ root, "test.lua" });
    const config = try readProfile(io, arena.allocator(), &vm, path);
    var entries: [8]List.Entry = undefined;
    for (&entries, 0..) |*entry, i| entry.* = .{
        .key = .{ .id = @intCast(i + 1), .token = @splat(@intCast(i)), .pinned = false },
        .created = 1,
        .bytes = 3,
        .image = false,
    };
    var state: Snapshot.State = .{
        .width = 684,
        .height = 426,
        .transient = true,
        .clipboard = .{ .status = .ready, .base = 100, .time_seconds = 2, .entries = &entries },
    };
    const layer = config.layer.?;
    const initial = try Shell.render(&vm, layer, state);
    try t.expectEqual(@as(?u64, 100), initial.clipboard_preview);
    for (initial.tree.nodes[0..initial.tree.count]) |node| try t.expectEqual(@as(u8, 255), node.fill_opacity);
    // Both search modes use the same strip, inset seam, and first row.
    try t.expect((try Shell.onKey(&vm, layer.on_key.?, .{ .name = "f", .control = true })) == .redraw);
    const search = try Shell.render(&vm, layer, state);
    try t.expect(!initial.search_field and search.search_field);
    for (initial.tree.nodes[0..initial.tree.count]) |node| {
        try t.expect(!std.mem.eql(u8, node.bytes[0..node.len], "Clipboard history"));
        if (std.mem.eql(u8, node.bytes[0..node.len], "Search copied text  [/]"))
            try t.expectEqual(@as([4]u32, .{ 12, 6, 272, 34 }), .{ node.x, node.y, node.width, node.height });
    }
    for (search.tree.nodes[0..search.tree.count]) |node| {
        if (node.action != null and node.action.? == .search_caret) {
            try t.expectEqual(@as([4]u32, .{ 12, 6, 272, 34 }), .{ node.x, node.y, node.width, node.height });
            break;
        }
    } else return error.MissingClipboardSearchField;
    for ([_]*const Shell.Frame{ &initial, &search }) |frame| {
        const painted = frame.tree.nodes[0..frame.tree.count];
        for (painted) |node| {
            if (node.fill == 0x1a2537) {
                try t.expectEqual(@as([4]u32, .{ 0, 0, 684, 46 }), .{ node.x, node.y, node.width, node.height });
                break;
            }
        } else return error.MissingClipboardStrip;
        for (painted) |node| {
            if (node.fill == 0x303e56) {
                try t.expectEqual(@as([4]u32, .{ 12, 46, 660, 1 }), .{ node.x, node.y, node.width, node.height });
                try t.expect(node.action == null);
                break;
            }
        } else return error.MissingClipboardSeam;
        for (painted) |node| {
            const action = node.action orelse continue;
            if (action == .clipboard_restore and action.clipboard_restore == 100 and node.x == 12) {
                try t.expectEqual(@as(u32, 50), node.y);
                break;
            }
        } else return error.MissingFirstClipboardRow;
    }
    try t.expect((try Shell.onKey(&vm, layer.on_key.?, .{ .name = "Escape" })) == .clear_field);
    try t.expect(!(try Shell.render(&vm, layer, state)).search_field);
    for (0..6) |_| {
        try t.expect((try Shell.onKey(&vm, layer.on_key.?, .{ .name = "Down", .pressed = true })) == .redraw);
        const frame = try Shell.render(&vm, layer, state);
        try t.expect(frame.clipboard_preview != null);
    }
    // Two complete 42px rows fit at 150px, but not one pixel earlier.
    // The header gap and the gap between rows are not part of painted hits.
    for ([_]u32{ 149, 150 }, [_]usize{ 1, 2 }) |height, expected| {
        state.height = height;
        const frame = try Shell.render(&vm, layer, state);
        try t.expectEqual(@as(?u64, 106), frame.clipboard_preview);
        var visible: usize = 0;
        var thumbs: usize = 0;
        for (frame.tree.nodes[0..frame.tree.count]) |node| {
            if (node.fill_opacity == 36) {
                try t.expectEqual(@as(u32, 2), node.width);
                try t.expect(node.action == null);
                thumbs += 1;
            }
            const action = node.action orelse continue;
            if (action != .clipboard_restore or node.x != 12) continue;
            try t.expectEqual(50 + @as(u32, @intCast(visible)) * 46, node.y);
            try t.expectEqual(@as(u32, 42), node.height);
            try t.expectEqual(107 - @as(u64, @intCast(expected - visible)), action.clipboard_restore);
            visible += 1;
        }
        try t.expectEqual(expected, visible);
        try t.expectEqual(@as(usize, 1), thumbs);
    }
    state.height = 190;
    const short = try Shell.render(&vm, layer, state);
    try t.expectEqual(@as(?u64, 106), short.clipboard_preview);
    var hit = false;
    for (short.tree.nodes[0..short.tree.count]) |node| {
        const action = node.action orelse continue;
        if (action == .clipboard_restore and action.clipboard_restore == 106) hit = true;
    }
    try t.expect(hit);
    state.height = 80;
    try t.expectEqual(@as(?u64, null), (try Shell.render(&vm, layer, state)).clipboard_preview);
    try t.expect((try Shell.onKey(&vm, layer.on_key.?, .{ .name = "Return" })) == .none);
    state.height = 426;
    try t.expectEqual(@as(?u64, 106), (try Shell.render(&vm, layer, state)).clipboard_preview);
    const chosen = try Shell.onKey(&vm, layer.on_key.?, .{ .name = "Return" });
    try t.expectEqual(@as(u64, 106), chosen.activate.clipboard_restore);
    state.clipboard.?.base = 108;
    state.clipboard.?.reset_selection = true;
    state.clipboard.?.preferred = 2;
    const preview: Preview.Result = .{ .handle = 110, .text = null };
    state.clipboard.?.preview = &preview;
    try t.expectEqual(@as(?u64, 110), (try Shell.render(&vm, layer, state)).clipboard_preview);

    var edit: @import("clipboard/editor.zig") = undefined;
    try edit.init(entries[0].key, "a\r\n\r\nb");
    const draft = edit.view(state.width, state.height);
    state.clipboard.?.status = .draft_ready;
    state.clipboard.?.draft = &draft;
    const editing = try Shell.render(&vm, layer, state);
    for (editing.tree.nodes[0..editing.tree.count]) |node| {
        const action = node.action orelse continue;
        if (action == .clipboard_caret and action.clipboard_caret == 2) {
            try t.expectEqual(@as(usize, 0), node.len);
            try t.expectEqual(@as(?u32, 0x344d72), node.selection_fill);
            break;
        }
    } else return error.BlankDraftRowNotPainted;
}

test "authored sharing control is absent until a stream has an exact ticket" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local cast = require("wayspot.screencast")
        \\local layer, button, text = require("wattle.layer"), require("wattle.button"), require("wattle.text")
        \\return { layer = layer.new { view = function()
        \\    if not cast.active() then
        \\        assert(cast.stop() == nil)
        \\        return text.new { text = "Idle" }
        \\    end
        \\    return button.new { text = "Sharing · Stop", action = cast.stop() }
        \\end } }
    );
    const spec = config.layer.?;
    const idle = try Shell.render(&vm, spec, .{ .width = 128, .height = 32 });
    try t.expect(idle.tree.nodes[0].action == null);
    const ticket = 5000000001;
    const live = try Shell.render(&vm, spec, .{ .width = 128, .height = 32, .screencast = ticket });
    try t.expectEqual(ticket, live.tree.nodes[0].action.?.screencast_stop);
    const stopped = try Shell.render(&vm, spec, .{ .width = 128, .height = 32 });
    try t.expect(stopped.tree.nodes[0].action == null);
}

test "real consent picker only returns an explicitly selected live source" {
    const t = std.testing;
    const io = t.io;
    var files = t.tmpDir(.{});
    defer files.cleanup();
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    try files.dir.writeFile(io, .{ .sub_path = "consent.lua", .data = @embedFile("consent-canary.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "theme.lua", .data = @embedFile("clipboard-theme.lua") });
    try files.dir.writeFile(io, .{ .sub_path = "test.lua", .data = "return {layer=require('consent')()}" });
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try files.dir.realPath(io, &root_buf)];
    const path = try std.fs.path.join(arena.allocator(), &.{ root, "test.lua" });
    const spec = (try readProfile(io, arena.allocator(), &vm, path)).layer.?;
    const callback = spec.on_key.?;
    const Entry = @import("snowman.zig").CaptureScreens.Entry;
    const Consent = @import("portal/request.zig");
    var offered: Consent.View = .{ .ticket = 4, .target = .screen, .app_len = 0, .purpose = .screencast };
    var screens: [6]Entry = undefined;
    for (&screens, 0..) |*screen, i| {
        screen.* = .{ .id = 20 + i, .len = 1 };
        screen.label[0] = '0' + @as(u8, @intCast(i));
    }
    var frame: Snapshot.State = .{
        .width = 552,
        .height = 300,
        .transient = true,
        .portal_request = &offered,
        .portal_screens = &screens,
    };
    const enter: Shell.Key = .{ .name = "Return", .pressed = false };
    const down: Shell.Key = .{ .name = "Down", .pressed = true };
    try t.expect((try Shell.render(&vm, spec, frame)).tree.count > 0);
    try t.expect((try Shell.onKey(&vm, callback, enter)) == .none);
    for (0..6) |_| {
        try t.expect((try Shell.onKey(&vm, callback, down)) == .redraw);
        try t.expect((try Shell.render(&vm, spec, frame)).tree.count > 0);
    }
    const chosen = (try Shell.onKey(&vm, callback, enter)).activate;
    try t.expectEqual(Shell.Action{ .portal_screen = .{ .ticket = 4, .output = 25 } }, chosen);
    frame.portal_screens = screens[0..5];
    try t.expect((try Shell.render(&vm, spec, frame)).tree.count > 0);
    try t.expect((try Shell.onKey(&vm, callback, enter)) == .none);
    try t.expect((try Shell.onKey(&vm, callback, down)) == .redraw);
    try t.expect((try Shell.render(&vm, spec, frame)).tree.count > 0);
    offered.ticket += 1;
    try t.expect((try Shell.render(&vm, spec, frame)).tree.count > 0);
    try t.expect((try Shell.onKey(&vm, callback, enter)) == .none);
    try t.expect((try Shell.onKey(&vm, callback, .{ .name = "Escape", .pressed = false })) == .leave);
}

test "positioned decoration uses exact offsets and cannot take an input target" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local layout, box = require("wattle.layout"), require("wattle.box")
        \\return {layer = require("wattle.layer").new { view = function()
        \\    return layout.positioned {base = box.new {fill = 0x101010}, children = {
        \\        {x = 2, y = 3, node = box.new {width = 8, height = 5, fill = 0x202020}},
        \\        {x = 4, y = 7, node = box.new {width = 3, height = 2, fill = 0x303030}},
        \\    }}
        \\end }}
    );
    const frame = try Shell.render(&vm, config.layer.?, .{ .width = 40, .height = 30 });
    try t.expectEqual(3, frame.tree.count);
    try t.expectEqual(2, frame.tree.nodes[1].x);
    try t.expectEqual(3, frame.tree.nodes[1].y);
    try t.expectEqual(4, frame.tree.nodes[2].x);
    try t.expectEqual(7, frame.tree.nodes[2].y);
    const invalid = try parseLuaConfig(t.allocator, &vm,
        \\local layout = require("wattle.layout")
        \\local action = require("snowman.focus").workspace(1)
        \\return {layer = require("wattle.layer").new { view = function()
        \\    return layout.positioned {children = {
        \\        {node = require("wattle.button").new {text = "no", action = action}},
        \\    }}
        \\end }}
    );
    try t.expectError(error.ScriptRejected, Shell.render(&vm, invalid.layer.?, .{ .width = 40, .height = 30 }));
}

test "drawing details spend remaining nodes atomically without evicting compact controls" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local layout, box = require("wattle.layout"), require("wattle.box")
        \\local button, focus = require("wattle.button"), require("snowman.focus")
        \\return {layer = require("wattle.layer").new { view = function()
        \\    local function tile(id, cost)
        \\        local action = focus.workspace(id)
        \\        local decoration = {}
        \\        for i = 1, cost do decoration[i] = {node = box.new {width = 1, height = 1, fill = id}} end
        \\        return layout.detail {
        \\            compact = button.new {width = 1, text = tostring(id), action = action},
        \\            preferred = button.new {
        \\                width = 1, action = action,
        \\                child = layout.positioned {children = decoration},
        \\            },
        \\        }
        \\    end
        \\    local children = {tile(1, 3), tile(2, 2)}
        \\    for i = 3, 62 do children[i] = button.new {width = 1, text = ".", action = focus.workspace(i)} end
        \\    return layout.row {children = children}
        \\end }}
    );
    const frame = try Shell.render(&vm, config.layer.?, .{ .width = 80, .height = 6 });
    try t.expectEqual(View.max_nodes, frame.tree.count);
    try t.expectEqualStrings("1", frame.tree.nodes[0].bytes[0..frame.tree.nodes[0].len]);
    try t.expectEqual(1, frame.tree.nodes[1].x);
    try t.expectEqual(0, frame.tree.nodes[1].len);
    try t.expectEqual(61, frame.tree.nodes[frame.tree.count - 1].x);
    try t.expectEqual(62, frame.tree.nodes[frame.tree.count - 1].action.?.focus.id);
}

test "an icon button's accessible name is independent of painted text" {
    const t = std.testing;
    var vm: Shell.Runtime = undefined;
    try vm.init();
    defer vm.deinit();
    const config = try parseLuaConfig(t.allocator, &vm,
        \\local layer, surface, button = require("wattle.layer"), require("wattle.surface"), require("wattle.button")
        \\return { layer = layer.new { view = function()
        \\    return button.new { name = "Clipboard", action = surface.toggle("clipboard") }
        \\end } }
    );
    const frame = try Shell.render(&vm, config.layer.?, .{ .width = 128, .height = 32 });
    try t.expectEqual(1, frame.tree.count);
    const node = frame.tree.nodes[0];
    try t.expectEqual(0, node.len);
    try t.expectEqualStrings("Clipboard", node.semantic.?.name.text());
    try t.expect(node.semantic.?.role == .button and node.action.? == .surface_toggle);
}

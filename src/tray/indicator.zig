//! Wayspot's opt-in StatusNotifierItem, served on the resident's tray bus connection.
const std = @import("std");
const dbus = @import("dbus_c");

/// Default status notifier object on the resident’s D-Bus connection.
pub const path: [*:0]const u8 = "/StatusNotifierItem";
/// Model path for the resident’s single control menu.
pub const menu_path: [*:0]const u8 = "/WayspotMenu";
const menu_interface = "com.canonical.dbusmenu";
const kde: [*:0]const u8 = "org.kde.StatusNotifierItem";
const freedesktop: [*:0]const u8 = "org.freedesktop.StatusNotifierItem";
// 24x24, straight alpha, A/R/G/B bytes in D-Bus wire order.
// Generated from assets/icons/wayspot.svg; resolution is independent of icon themes.
const edge: i32 = 24;
const pixmap = @embedFile("wayspot.argb");
comptime {
    if (pixmap.len != edge * edge * 4) @compileError("invalid Wayspot tray icon");
}

const Property = enum {
    Category,
    Id,
    Title,
    Status,
    IconPixmap,
    Menu,

    fn signature(self: Property) [*:0]const u8 {
        return switch (self) {
            .IconPixmap => "a(iiay)",
            .Menu => "o",
            else => "s",
        };
    }

    fn append(self: Property, out: *dbus.DBusMessageIter) !void {
        var variant = try container(out, dbus.DBUS_TYPE_VARIANT, self.signature());
        switch (self) {
            .Category => try appendString(&variant, "ApplicationStatus"),
            .Id => try appendString(&variant, "wayspot"),
            .Title => try appendString(&variant, "Wayspot"),
            .Status => try appendString(&variant, "Active"),
            .Menu => {
                const value = menu_path;
                // zig-audit: acknowledge ptr_cast
                // reason: libdbus copies the object path through its pointer address.
                if (dbus.dbus_message_iter_append_basic(&variant, dbus.DBUS_TYPE_OBJECT_PATH, @ptrCast(&value)) == 0)
                    return error.OutOfMemory;
            },
            .IconPixmap => {
                var images = try container(&variant, dbus.DBUS_TYPE_ARRAY, "(iiay)");
                var image = try container(&images, dbus.DBUS_TYPE_STRUCT, null);
                if (dbus.dbus_message_iter_append_basic(&image, dbus.DBUS_TYPE_INT32, &edge) == 0 or
                    dbus.dbus_message_iter_append_basic(&image, dbus.DBUS_TYPE_INT32, &edge) == 0) return error.OutOfMemory;
                var bytes = try container(&image, dbus.DBUS_TYPE_ARRAY, "y");
                const data: [*]const u8 = pixmap;
                // zig-audit: acknowledge ptr_cast
                // reason: libdbus reads the fixed byte array through a pointer address.
                if (dbus.dbus_message_iter_append_fixed_array(&bytes, dbus.DBUS_TYPE_BYTE, @ptrCast(&data), pixmap.len) == 0)
                    return error.OutOfMemory;
                try close(&image, &bytes);
                try close(&images, &image);
                try close(&variant, &images);
            },
        }
        try close(out, &variant);
    }
};

/// The caller owns the optional reply; activation is deferred to the resident.
pub const Response = struct { message: ?*dbus.DBusMessage, activate: bool = false, reload: bool = false };

/// Answer item traffic only. Activation queues a resident turn, never runs shell code in D-Bus dispatch.
pub fn reply(request: *dbus.DBusMessage) !Response {
    const iface = dbus.dbus_message_get_interface(request) orelse return failure(request, "org.freedesktop.DBus.Error.UnknownInterface");
    if (itemInterface(std.mem.span(iface)) and dbus.dbus_message_has_member(request, "Activate") != 0) {
        if (dbus.dbus_message_has_signature(request, "ii") == 0) return failure(request, "org.freedesktop.DBus.Error.InvalidArgs");
        return .{ .activate = true, .message = if (dbus.dbus_message_get_no_reply(request) != 0) null else try methodReturn(request) };
    }
    const properties = "org.freedesktop.DBus.Properties";
    const all = dbus.dbus_message_is_method_call(request, properties, "GetAll") != 0;
    const get = dbus.dbus_message_is_method_call(request, properties, "Get") != 0;
    if (!all and !get) return failure(request, "org.freedesktop.DBus.Error.UnknownMethod");
    if (dbus.dbus_message_has_signature(request, if (all) "s" else "ss") == 0)
        return failure(request, "org.freedesktop.DBus.Error.InvalidArgs");
    var input: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_init(request, &input) == 0) return failure(request, "org.freedesktop.DBus.Error.InvalidArgs");
    if (!itemInterface(readString(&input))) return failure(request, "org.freedesktop.DBus.Error.UnknownInterface");
    const property = if (get) p: {
        if (dbus.dbus_message_iter_next(&input) == 0) return failure(request, "org.freedesktop.DBus.Error.InvalidArgs");
        break :p std.meta.stringToEnum(Property, readString(&input)) orelse
            return failure(request, "org.freedesktop.DBus.Error.UnknownProperty");
    } else null;
    if (dbus.dbus_message_get_no_reply(request) != 0) return .{ .message = null };
    const response = try methodReturn(request);
    errdefer dbus.dbus_message_unref(response);
    var out: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(response, &out);
    if (property) |value| {
        try value.append(&out);
    } else {
        var map = try container(&out, dbus.DBUS_TYPE_ARRAY, "{sv}");
        for (std.enums.values(Property)) |value| {
            var entry = try container(&map, dbus.DBUS_TYPE_DICT_ENTRY, null);
            try appendString(&entry, @tagName(value));
            try value.append(&entry);
            try close(&map, &entry);
        }
        try close(&out, &map);
    }
    return .{ .message = response };
}

/// Export one ordinary DBusMenu row. Only a click on its exact leaf queues reload.
pub fn menuReply(request: *dbus.DBusMessage) !Response {
    if (dbus.dbus_message_is_method_call(request, menu_interface, "Event") != 0) {
        if (dbus.dbus_message_has_signature(request, "isvu") == 0) return failure(request, "org.freedesktop.DBus.Error.InvalidArgs");
        var input = try arguments(request);
        const id = readInt(&input);
        if (dbus.dbus_message_iter_next(&input) == 0) return failure(request, "org.freedesktop.DBus.Error.InvalidArgs");
        return .{
            .reload = id == 1 and std.mem.eql(u8, readString(&input), "clicked"),
            .message = if (dbus.dbus_message_get_no_reply(request) != 0) null else try methodReturn(request),
        };
    }
    const prepare = dbus.dbus_message_is_method_call(request, menu_interface, "AboutToShow") != 0;
    const layout = dbus.dbus_message_is_method_call(request, menu_interface, "GetLayout") != 0;
    if (!prepare and !layout) return failure(request, "org.freedesktop.DBus.Error.UnknownMethod");
    if (dbus.dbus_message_has_signature(request, if (prepare) "i" else "iias") == 0)
        return failure(request, "org.freedesktop.DBus.Error.InvalidArgs");
    var input = try arguments(request);
    const id = readInt(&input);
    if (id != 0 and id != 1) return failure(request, "org.freedesktop.DBus.Error.InvalidArgs");
    if (dbus.dbus_message_get_no_reply(request) != 0) return .{ .message = null };
    const response = try methodReturn(request);
    errdefer dbus.dbus_message_unref(response);
    var out: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(response, &out);
    if (prepare) {
        const unchanged: dbus.dbus_bool_t = 0;
        if (dbus.dbus_message_iter_append_basic(&out, dbus.DBUS_TYPE_BOOLEAN, &unchanged) == 0)
            return error.OutOfMemory;
    } else {
        if (dbus.dbus_message_iter_next(&input) == 0) return error.InvalidMenuRequest;
        const depth = readInt(&input);
        const revision: u32 = 1;
        if (dbus.dbus_message_iter_append_basic(&out, dbus.DBUS_TYPE_UINT32, &revision) == 0)
            return error.OutOfMemory;
        try appendRow(&out, id, depth != 0);
    }
    return .{ .message = response };
}

fn appendRow(parent: *dbus.DBusMessageIter, id: i32, children: bool) error{OutOfMemory}!void {
    var row = try container(parent, dbus.DBUS_TYPE_STRUCT, null);
    if (dbus.dbus_message_iter_append_basic(&row, dbus.DBUS_TYPE_INT32, &id) == 0)
        return error.OutOfMemory;
    var props = try container(&row, dbus.DBUS_TYPE_ARRAY, "{sv}");
    if (id == 1) {
        var entry = try container(&props, dbus.DBUS_TYPE_DICT_ENTRY, null);
        try appendString(&entry, "label");
        var label = try container(&entry, dbus.DBUS_TYPE_VARIANT, "s");
        try appendString(&label, "Reload config");
        try close(&entry, &label);
        try close(&props, &entry);
    }
    try close(&row, &props);
    var nodes = try container(&row, dbus.DBUS_TYPE_ARRAY, "v");
    if (id == 0 and children) {
        var child = try container(&nodes, dbus.DBUS_TYPE_VARIANT, "(ia{sv}av)");
        try appendRow(&child, 1, false);
        try close(&nodes, &child);
    }
    try close(&row, &nodes);
    try close(parent, &row);
}

fn arguments(request: *dbus.DBusMessage) !dbus.DBusMessageIter {
    var iter: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_init(request, &iter) == 0) return error.InvalidMenuRequest;
    return iter;
}

fn readInt(iter: *dbus.DBusMessageIter) i32 {
    var result: i32 = 0;
    dbus.dbus_message_iter_get_basic(iter, &result);
    return result;
}

fn itemInterface(name: []const u8) bool {
    return std.mem.eql(u8, name, std.mem.span(kde)) or std.mem.eql(u8, name, std.mem.span(freedesktop));
}

fn methodReturn(request: *dbus.DBusMessage) !*dbus.DBusMessage {
    return dbus.dbus_message_new_method_return(request) orelse error.OutOfMemory;
}

fn failure(request: *dbus.DBusMessage, name: [*:0]const u8) !Response {
    if (dbus.dbus_message_get_no_reply(request) != 0) return .{ .message = null };
    return .{ .message = dbus.dbus_message_new_error(request, name, "Invalid Wayspot tray item request") orelse return error.OutOfMemory };
}

fn readString(iter: *dbus.DBusMessageIter) []const u8 {
    // Both callers have already checked the complete request signature.
    var value: [*c]const u8 = null;
    // zig-audit: acknowledge ptr_cast
    // reason: libdbus writes the borrowed pointer through its address.
    dbus.dbus_message_iter_get_basic(iter, @ptrCast(&value));
    return if (value == null) "" else std.mem.span(value);
}

fn appendString(iter: *dbus.DBusMessageIter, value: [*:0]const u8) !void {
    // zig-audit: acknowledge ptr_cast
    // reason: libdbus copies the string via the address of the pointer.
    if (dbus.dbus_message_iter_append_basic(iter, dbus.DBUS_TYPE_STRING, @ptrCast(&value)) == 0) return error.OutOfMemory;
}

fn container(iter: *dbus.DBusMessageIter, kind: c_int, sig: ?[*:0]const u8) !dbus.DBusMessageIter {
    var child: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_open_container(iter, kind, sig, &child) == 0) return error.OutOfMemory;
    return child;
}

fn close(iter: *dbus.DBusMessageIter, child: *dbus.DBusMessageIter) !void {
    if (dbus.dbus_message_iter_close_container(iter, child) == 0) return error.OutOfMemory;
}

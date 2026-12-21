//! One-shot shell entrypoint. The installed portal still owns the request.
const std = @import("std");
const dbus = @import("dbus_c");
const frontend = "org.freedesktop.portal.Desktop";
const path = "/org/freedesktop/portal/desktop";
const request_interface = "org.freedesktop.portal.Request";
const response_rule = "type='signal',sender='" ++ frontend ++ "',interface='" ++ request_interface ++ "',member='Response'";

/// Open the same Window/Screen picker an application would use; print its URI.
pub fn screenshot(init: std.process.Init, preview: bool, region: bool) !void {
    const bus = dbus.dbus_bus_get_private(dbus.DBUS_BUS_SESSION, null) orelse return error.SessionBusUnavailable;
    defer dbus.dbus_connection_unref(bus);
    defer dbus.dbus_connection_close(bus);
    dbus.dbus_connection_set_exit_on_disconnect(bus, 0);
    dbus.dbus_connection_set_max_message_size(bus, 64 * 1024);
    dbus.dbus_connection_set_max_message_unix_fds(bus, 0);
    const subscribed = try daemonStringCall(bus, "AddMatch", response_rule);
    dbus.dbus_message_unref(subscribed);
    const call = dbus.dbus_message_new_method_call(frontend, path, "org.freedesktop.portal.Screenshot", "Screenshot") orelse return error.OutOfMemory;
    defer dbus.dbus_message_unref(call);
    var args: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(call, &args);
    try appendString(&args, "");
    var options = try open(&args, dbus.DBUS_TYPE_ARRAY, "{sv}");
    var option = try open(&options, dbus.DBUS_TYPE_DICT_ENTRY, null);
    try appendString(&option, "interactive");
    var variant = try open(&option, dbus.DBUS_TYPE_VARIANT, "b");
    const enabled: dbus.dbus_bool_t = 1;
    if (dbus.dbus_message_iter_append_basic(&variant, dbus.DBUS_TYPE_BOOLEAN, &enabled) == 0) return error.OutOfMemory;
    try end(&option, &variant);
    try end(&options, &option);
    if (region) {
        var target = try open(&options, dbus.DBUS_TYPE_DICT_ENTRY, null);
        try appendString(&target, "target");
        var value = try open(&target, dbus.DBUS_TYPE_VARIANT, "u");
        const area: u32 = @backingInt(@import("request.zig").Target.area);
        if (dbus.dbus_message_iter_append_basic(&value, dbus.DBUS_TYPE_UINT32, &area) == 0) return error.OutOfMemory;
        try end(&target, &value);
        try end(&options, &target);
    }
    try end(&args, &options);
    const reply = dbus.dbus_connection_send_with_reply_and_block(bus, call, 3000, null) orelse return error.ScreenshotPortalUnavailable;
    defer dbus.dbus_message_unref(reply);
    if (dbus.dbus_message_has_signature(reply, "o") == 0 or dbus.dbus_message_iter_init(reply, &args) == 0)
        return error.InvalidScreenshotReply;
    const handle = string(&args);
    if (!std.mem.startsWith(u8, handle, path ++ "/request/")) return error.InvalidScreenshotReply;
    const sender = try daemonStringCall(bus, "GetNameOwner", frontend);
    defer dbus.dbus_message_unref(sender);
    if (dbus.dbus_message_has_signature(sender, "s") == 0 or dbus.dbus_message_iter_init(sender, &args) == 0)
        return error.InvalidScreenshotReply;
    const owner = string(&args);
    const started = std.Io.Clock.awake.now(init.io);
    while (started.durationTo(std.Io.Clock.awake.now(init.io)).toMilliseconds() < 62_000) {
        if (dbus.dbus_connection_read_write(bus, 200) == 0) return error.ScreenshotPortalUnavailable;
        for (0..32) |_| {
            const event = dbus.dbus_connection_pop_message(bus) orelse break;
            defer dbus.dbus_message_unref(event);
            if (dbus.dbus_message_has_sender(event, owner) == 0 or dbus.dbus_message_has_path(event, handle) == 0 or
                dbus.dbus_message_is_signal(event, request_interface, "Response") == 0) continue;
            if (dbus.dbus_message_has_signature(event, "ua{sv}") == 0 or dbus.dbus_message_iter_init(event, &args) == 0)
                return error.InvalidScreenshotReply;
            var response: u32 = undefined;
            dbus.dbus_message_iter_get_basic(&args, &response);
            if (response == 1) return;
            if (response != 0) return error.ScreenshotFailed;
            if (dbus.dbus_message_iter_next(&args) == 0) return error.InvalidScreenshotReply;
            const uri = findUri(&args) orelse return error.InvalidScreenshotReply;
            const out = std.Io.File.stdout();
            try out.writeStreamingAll(init.io, uri);
            try out.writeStreamingAll(init.io, "\n");
            if (preview) {
                const runtime = init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.RuntimeDirectoryMissing;
                const id = try @import("capture.zig").previewId(runtime, uri);
                try @import("../resident.zig").request(init, .{ .screenshot_preview = id });
            }
            return;
        }
    }
    const cancel = dbus.dbus_message_new_method_call(owner, handle, request_interface, "Close") orelse return error.OutOfMemory;
    defer dbus.dbus_message_unref(cancel);
    if (dbus.dbus_connection_send_with_reply_and_block(bus, cancel, 400, null)) |closed| dbus.dbus_message_unref(closed);
    return error.ScreenshotTimeout;
}

fn findUri(args: *dbus.DBusMessageIter) ?[:0]const u8 {
    var fields: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_recurse(args, &fields);
    while (dbus.dbus_message_iter_get_arg_type(&fields) == dbus.DBUS_TYPE_DICT_ENTRY) {
        var entry: dbus.DBusMessageIter = undefined;
        dbus.dbus_message_iter_recurse(&fields, &entry);
        if (std.mem.eql(u8, string(&entry), "uri")) {
            if (dbus.dbus_message_iter_next(&entry) == 0) return null;
            var variant: dbus.DBusMessageIter = undefined;
            dbus.dbus_message_iter_recurse(&entry, &variant);
            if (dbus.dbus_message_iter_get_arg_type(&variant) != dbus.DBUS_TYPE_STRING) return null;
            const uri = string(&variant);
            if (!std.mem.startsWith(u8, uri, "file:///") or std.mem.indexOfAny(u8, uri, "\r\n") != null) return null;
            return uri;
        }
        if (dbus.dbus_message_iter_next(&fields) == 0) break;
    }
    return null;
}

fn daemonStringCall(bus: *dbus.DBusConnection, member: [:0]const u8, value: [:0]const u8) !*dbus.DBusMessage {
    const call = dbus.dbus_message_new_method_call(dbus.DBUS_SERVICE_DBUS, dbus.DBUS_PATH_DBUS, dbus.DBUS_INTERFACE_DBUS, member) orelse return error.OutOfMemory;
    defer dbus.dbus_message_unref(call);
    var args: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(call, &args);
    try appendString(&args, value);
    return dbus.dbus_connection_send_with_reply_and_block(bus, call, 2000, null) orelse error.ScreenshotPortalUnavailable;
}

fn string(iter: *dbus.DBusMessageIter) [:0]const u8 {
    var ptr: [*:0]const u8 = undefined;
    // zig-audit: acknowledge ptr_cast
    // reason: The checked libdbus string/object path ABI writes one borrowed pointer.
    dbus.dbus_message_iter_get_basic(iter, @ptrCast(&ptr));
    return std.mem.span(ptr);
}

fn appendString(iter: *dbus.DBusMessageIter, value: [:0]const u8) !void {
    const ptr = value.ptr;
    // zig-audit: acknowledge ptr_cast
    // reason: libdbus copies the string through a pointer to its NUL-terminated pointer.
    if (dbus.dbus_message_iter_append_basic(iter, dbus.DBUS_TYPE_STRING, @ptrCast(&ptr)) == 0)
        return error.OutOfMemory;
}

fn open(parent: *dbus.DBusMessageIter, kind: c_int, signature: ?[:0]const u8) !dbus.DBusMessageIter {
    var inner: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_open_container(parent, kind, if (signature) |value| value.ptr else null, &inner) == 0)
        return error.OutOfMemory;
    return inner;
}

fn end(parent: *dbus.DBusMessageIter, inner: *dbus.DBusMessageIter) !void {
    if (dbus.dbus_message_iter_close_container(parent, inner) == 0) return error.OutOfMemory;
}

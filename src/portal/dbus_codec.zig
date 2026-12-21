//! Small libdbus iterator helpers shared by the public portal clients.
const std = @import("std");
const dbus = @import("dbus_c");

/// Call a bus daemon method taking a single string. Caller owns the reply.
pub fn daemonStringCall(bus: *dbus.DBusConnection, member: [:0]const u8, value: [:0]const u8) !*dbus.DBusMessage {
    const call = dbus.dbus_message_new_method_call(dbus.DBUS_SERVICE_DBUS, dbus.DBUS_PATH_DBUS, dbus.DBUS_INTERFACE_DBUS, member) orelse return error.OutOfMemory;
    defer dbus.dbus_message_unref(call);
    var args: dbus.DBusMessageIter = undefined;
    dbus.dbus_message_iter_init_append(call, &args);
    try appendString(&args, value);
    return dbus.dbus_connection_send_with_reply_and_block(bus, call, 2000, null) orelse error.PortalBusCallFailed;
}

/// Borrow a string or object path from a type-checked iterator.
pub fn string(iter: *dbus.DBusMessageIter) [:0]const u8 {
    var ptr: [*:0]const u8 = undefined;
    // zig-audit: acknowledge ptr_cast
    // reason: The checked libdbus string/object path ABI writes one borrowed pointer.
    dbus.dbus_message_iter_get_basic(iter, @ptrCast(&ptr));
    return std.mem.span(ptr);
}

/// Append a copied string to a message iterator.
pub fn appendString(iter: *dbus.DBusMessageIter, value: [:0]const u8) !void {
    const ptr = value.ptr;
    // zig-audit: acknowledge ptr_cast
    // reason: libdbus copies the string through a pointer to its NUL-terminated pointer.
    if (dbus.dbus_message_iter_append_basic(iter, dbus.DBUS_TYPE_STRING, @ptrCast(&ptr)) == 0)
        return error.OutOfMemory;
}

/// Open a typed libdbus message container.
pub fn open(parent: *dbus.DBusMessageIter, kind: c_int, signature: ?[:0]const u8) !dbus.DBusMessageIter {
    var inner: dbus.DBusMessageIter = undefined;
    if (dbus.dbus_message_iter_open_container(parent, kind, if (signature) |value| value.ptr else null, &inner) == 0)
        return error.OutOfMemory;
    return inner;
}

/// Commit an open libdbus message container.
pub fn end(parent: *dbus.DBusMessageIter, inner: *dbus.DBusMessageIter) !void {
    if (dbus.dbus_message_iter_close_container(parent, inner) == 0) return error.OutOfMemory;
}

//! A bounded name shared by Lua actions and the resident's local command.
const std = @import("std");
const Name = @This();

/// Maximum bytes admitted in one name (also fits the existing control packet).
pub const capacity = 16;
bytes: [capacity]u8 = @splat(0),
len: u8 = 0,

/// Copy an ASCII identifier. Empty is reserved for unnamed surfaces.
pub fn parse(text: []const u8) !Name {
    if (text.len == 0 or text.len > capacity or !std.ascii.isAlphabetic(text[0])) return error.SurfaceNameInvalid;
    for (text[1..]) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '_' and byte != '-') return error.SurfaceNameInvalid;
    }
    var name: Name = .{ .len = @intCast(text.len) };
    @memcpy(name.bytes[0..text.len], text);
    return name;
}

/// Borrow the copied name without exposing its unused padding.
pub fn slice(name: *const Name) []const u8 {
    return name.bytes[0..name.len];
}

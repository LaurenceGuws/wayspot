//! The shell's one-line query and editing policy. Wattle owns graphemes,
//! replacement ranges and retained visual geometry; Lua owns the search UI.
const std = @import("std");
const ui = @import("wattle_ui");
const grapheme = @import("wattle_ui_grapheme_editor");
const Shell = @import("runtime.zig");
const Self = @This();

/// The same query fits either consumer, including the clipboard wire.
pub const capacity = 128;
bytes: [capacity]u8 = undefined,
len: usize = 0,
editor: ui.Editor = .{},
revision: u64 = 0,

/// Borrow the current, complete UTF-8 query.
pub fn text(self: *const Self) []const u8 {
    return self.bytes[0..self.len];
}

/// Reset the field and invalidate pointer and paste occurrences.
pub fn clear(self: *Self) void {
    const revision = self.revision + 1;
    std.crypto.secureZero(u8, &self.bytes);
    self.* = .{ .revision = revision };
}

/// Install a checked source boundary returned by the painted field.
pub fn jump(self: *Self, at: usize, extend: bool) !void {
    if (!try grapheme.isBoundary(self.text(), at)) return error.InteriorGrapheme;
    try self.editor.jump(self.text(), at, extend);
    self.revision += 1;
}

/// Insert or replace atomically. A splice may join two graphemes.
pub fn insert(self: *Self, bytes: []const u8) !void {
    if (bytes.len == 0 or !std.unicode.utf8ValidateSlice(bytes)) return error.InvalidSearchText;
    for (bytes) |byte| if (byte < 32 or byte == 127) return error.InvalidSearchText;
    try self.editor.insert(&self.bytes, &self.len, bytes, null);
    if (!try grapheme.isBoundary(self.text(), self.editor.cursor)) {
        const next = try grapheme.adjacent(self.text(), self.editor.cursor, .next);
        try self.editor.jump(self.text(), next, false);
    }
    self.revision += 1;
}

/// A single-line paste treats CRLF, CR, LF and tabs as spaces.
pub fn paste(self: *Self, bytes: []const u8) !void {
    if (bytes.len > capacity) return error.SearchTextTooLong;
    var normalized: [capacity]u8 = undefined;
    defer std.crypto.secureZero(u8, &normalized);
    var len: usize = 0;
    for (bytes, 0..) |byte, i| {
        if (byte == '\n' and i > 0 and bytes[i - 1] == '\r') continue;
        normalized[len] = switch (byte) {
            '\r', '\n', '\t' => ' ',
            else => byte,
        };
        len += 1;
    }
    try self.insert(normalized[0..len]);
}

/// A consumed key is never interpreted as a launcher or history shortcut.
pub const Effect = enum { none, handled, edit, paste };

/// Wayspot's shortcuts for an active search field, not for arbitrary text.
pub fn input(self: *Self, key: Shell.Key) Effect {
    const same = struct {
        fn eq(a: []const u8, b: []const u8) bool {
            return std.mem.eql(u8, a, b);
        }
    }.eq;
    if (!key.pressed or key.alt or key.logo) return .none;
    const current = self.text();
    const before = self.editor;
    const length = self.len;
    if (key.control) {
        if (same(key.name, "v") or same(key.name, "V")) return .paste;
        if (!same(key.name, "a") and !same(key.name, "A")) return .none;
        self.editor.selectAll(current) catch return .handled;
    } else if (same(key.name, "Left") or same(key.name, "Right")) {
        grapheme.move(&self.editor, current, if (same(key.name, "Left")) .previous else .next, key.shift) catch return .handled;
    } else if (same(key.name, "Home") or same(key.name, "End")) {
        self.editor.jump(current, if (same(key.name, "Home")) 0 else current.len, key.shift) catch return .handled;
    } else if (same(key.name, "BackSpace") or same(key.name, "Delete")) {
        grapheme.erase(&self.editor, &self.bytes, &self.len, if (same(key.name, "BackSpace")) .previous else .next, null) catch return .handled;
    } else if (key.text.len != 0 and key.text[0] >= 32 and key.text[0] != 127) {
        self.insert(key.text) catch return .handled;
        return .edit;
    } else return .none;
    if (length == self.len and std.meta.eql(before, self.editor)) return .handled;
    const changed = self.text();
    if (!(grapheme.isBoundary(changed, self.editor.cursor) catch false)) {
        const next = grapheme.adjacent(changed, self.editor.cursor, .next) catch return .handled;
        self.editor.jump(changed, next, false) catch return .handled;
    }
    self.revision += 1;
    return .edit;
}

test "search editing keeps grapheme boundaries and replaces or refuses a paste atomically" {
    const t = std.testing;
    var field: Self = .{};
    try field.insert("a👩🏽‍💻z");
    try t.expectEqual(.edit, field.input(.{ .name = "Left", .pressed = true }));
    try t.expectEqual(.edit, field.input(.{ .name = "Left", .pressed = true, .shift = true }));
    try field.insert("β");
    try t.expectEqualStrings("aβz", field.text());
    try t.expectEqual(.edit, field.input(.{ .name = "a", .control = true, .pressed = true }));
    try t.expectError(error.InvalidSearchText, field.paste("x\x00y"));
    try t.expectEqualStrings("aβz", field.text());
    try field.paste("letter\r\nword\tend");
    try t.expectEqualStrings("letter word end", field.text());
    try t.expectEqual(.none, field.input(.{ .name = "Return", .text = "\r", .pressed = true }));
    try t.expectEqual(.paste, field.input(.{ .name = "v", .pressed = true, .control = true }));
    try t.expectEqual(.handled, field.input(.{ .name = "Right", .pressed = true, .repeated = true }));
    field.clear();
    try field.insert("🇿x🇦");
    try field.jump("🇿x".len, false);
    try t.expectEqual(.edit, field.input(.{ .name = "BackSpace", .pressed = true }));
    try t.expectEqualStrings("🇿🇦", field.text());
    try t.expectEqual(field.len, field.editor.cursor);
}

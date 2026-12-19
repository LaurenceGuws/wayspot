//! A transient multiline clipboard draft over the shared Wattle editor.
const std = @import("std");
const ui = @import("wattle_ui");
const grapheme = @import("wattle_ui_grapheme_editor");
const unicode = @import("wattle_unicode");
const Draft = @import("draft.zig");
const History = @import("history.zig");
const Self = @This();

/// Display rows plus their exact mapping back to the unmodified source.
pub const View = struct {
    /// One bounded display row; the caret is separate from the shaped text.
    pub const Line = struct {
        storage: [112]u8 = undefined,
        source_offsets: [113]u16 = undefined,
        caret_byte: ?u32 = null,
        selection: ?[2]u32 = null,
        selected_break: bool = false,
        len: usize = 0,
        number: usize,
        active: bool,

        /// Borrow the final display row.
        pub fn slice(line: *const Line) []const u8 {
            return line.storage[0..line.len];
        }

        /// Resolve a shaped display stop to an original grapheme boundary.
        pub fn source(line: *const Line, byte: usize) ?usize {
            if (byte > line.len) return null;
            return line.source_offsets[byte];
        }

        fn append(line: *Line, bytes: []const u8, from: usize, to: usize) void {
            std.debug.assert(line.len + bytes.len <= line.storage.len);
            @memcpy(line.storage[line.len..][0..bytes.len], bytes);
            @memset(line.source_offsets[line.len..][0..bytes.len], @intCast(from));
            line.len += bytes.len;
            line.source_offsets[line.len] = @intCast(to);
        }
    };
    lines: [12]Line = undefined,
    len: usize = 0,
    empty: bool,
};

key: History.Key,
buffer: [Draft.capacity]u8 = undefined,
len: usize,
caret: ui.Editor = .{},
first_column: usize = 0,
revision: u64 = 0,
newline: enum { lf, cr, crlf },

/// Bind editable bytes to the history generation that supplied them.
pub fn init(self: *Self, key: History.Key, bytes: []const u8) !void {
    if (bytes.len == 0 or !Draft.valid(bytes)) return error.ClipboardDraftInvalid;
    const at = std.mem.indexOfAny(u8, bytes, "\r\n") orelse bytes.len;
    self.* = .{
        .key = key,
        .len = bytes.len,
        .newline = if (at == bytes.len or bytes[at] == '\n') .lf else if (at + 1 < bytes.len and bytes[at + 1] == '\n') .crlf else .cr,
    };
    @memcpy(self.buffer[0..bytes.len], bytes);
}

/// Borrow the exact text that Save as new will send.
pub fn slice(self: *const Self) []const u8 {
    return self.buffer[0..self.len];
}

fn lineStart(text: []const u8, cursor: usize) usize {
    const before = std.mem.lastIndexOfAny(u8, text[0..cursor], "\r\n") orelse return 0;
    return before + 1;
}

fn lineEnd(text: []const u8, from: usize) usize {
    return from + (std.mem.indexOfAny(u8, text[from..], "\r\n") orelse (text.len - from));
}

fn afterBreak(text: []const u8, end: usize) usize {
    if (end == text.len) return end;
    return end + @as(usize, if (text[end] == '\r' and end + 1 < text.len and text[end + 1] == '\n') 2 else 1);
}

fn beforeBreak(text: []const u8, start: usize) usize {
    std.debug.assert(start > 0);
    return start - @as(usize, if (start > 1 and text[start - 2] == '\r' and text[start - 1] == '\n') 2 else 1);
}

fn column(text: []const u8) usize {
    var result: usize = 0;
    var it = unicode.Iterator.init(text) catch return 0;
    while (it.next() != null) result += 1;
    return result;
}

fn vertical(self: *Self, down: bool) !void {
    const text = self.slice();
    const start = lineStart(text, self.caret.cursor);
    const end = lineEnd(text, self.caret.cursor);
    if ((down and end == text.len) or (!down and start == 0)) return;
    const target = if (down) afterBreak(text, end) else lineStart(text, beforeBreak(text, start));
    const target_end = lineEnd(text, target);
    var it = try unicode.Iterator.init(text[target..target_end]);
    var point = target;
    for (0..column(text[start..self.caret.cursor])) |_| {
        const g = it.next() orelse break;
        point = target + g.end;
    }
    try self.caret.jump(text, point, false);
}

/// Consume one admitted editing key on press. The shell owns save and cancel.
pub fn input(self: *Self, name: []const u8, utf8: []const u8, control: bool) !bool {
    const same = std.mem.eql;
    const text = self.slice();
    if (control and same(u8, name, "Home")) {
        try self.caret.jump(text, 0, false);
    } else if (control and same(u8, name, "End")) {
        try self.caret.jump(text, text.len, false);
    } else if (control) {
        return false;
    } else if (same(u8, name, "Left") or same(u8, name, "Right")) {
        try grapheme.move(&self.caret, text, if (same(u8, name, "Left")) .previous else .next, false);
    } else if (same(u8, name, "BackSpace") or same(u8, name, "Delete")) {
        try grapheme.erase(&self.caret, &self.buffer, &self.len, if (same(u8, name, "BackSpace")) .previous else .next, null);
    } else if (same(u8, name, "Up") or same(u8, name, "Down")) {
        try self.vertical(same(u8, name, "Down"));
    } else if (same(u8, name, "Home") or same(u8, name, "End")) {
        const point = if (same(u8, name, "Home")) lineStart(text, self.caret.cursor) else lineEnd(text, self.caret.cursor);
        try self.caret.jump(text, point, false);
    } else {
        const bytes = if (same(u8, name, "Return") or same(u8, name, "KP_Enter")) switch (self.newline) {
            .lf => "\n",
            .cr => "\r",
            .crlf => "\r\n",
        } else if (same(u8, name, "Tab")) "\t" else utf8;
        if (bytes.len == 0 or !Draft.valid(bytes)) return false;
        try self.caret.insert(&self.buffer, &self.len, bytes, null);
    }
    // A splice can join graphemes (or create CRLF) across the new cursor.
    const changed = self.slice();
    if (!try grapheme.isBoundary(changed, self.caret.cursor))
        try self.caret.jump(changed, try grapheme.adjacent(changed, self.caret.cursor, .next), false);
    self.revision +%= 1;
    return true;
}

/// Select the complete draft without touching its bytes or the live clipboard.
pub fn selectAll(self: *Self) !void {
    try self.caret.selectAll(self.slice());
    self.revision +%= 1;
}

/// Place the caret at a checked original grapheme boundary.
pub fn click(self: *Self, byte: usize) !void {
    if (!try grapheme.isBoundary(self.slice(), byte)) return error.InteriorGrapheme;
    try self.caret.jump(self.slice(), byte, false);
    self.revision +%= 1;
}

fn displayCluster(bytes: []const u8) []const u8 {
    if (std.mem.eql(u8, bytes, "\t")) return "⇥";
    return if (bytes.len <= 12) bytes else "…";
}

fn boundCaretPrefix(text: []const u8, first: usize) usize {
    var bytes: usize = 0;
    var scan = unicode.Iterator.init(text) catch return first;
    var index: usize = 0;
    while (scan.next()) |g| : (index += 1) {
        if (index >= first) bytes += displayCluster(text[g.start..g.end]).len;
    }
    if (bytes <= 90) return first;
    scan = unicode.Iterator.init(text) catch return first;
    index = 0;
    while (scan.next()) |g| : (index += 1) {
        if (index < first) continue;
        if (bytes <= 90) return index;
        bytes -= displayCluster(text[g.start..g.end]).len;
    }
    return index;
}

/// Project a moving viewport. Editable tabs are visible, but the tab,
/// CRLF, and remaining original bytes stay untouched.
pub fn view(self: *Self, width: u32, height: u32) View {
    var result: View = .{ .empty = self.len == 0 };
    const text = self.slice();
    // zig-audit: acknowledge catch_unreachable
    // reason: Draft admission, checked edits and checked clicks preserve UTF-8 and both endpoints.
    const selected = if (self.caret.anchor != null) self.caret.selected(text) catch unreachable else null;
    const active_start = lineStart(text, self.caret.cursor);
    const rows = std.math.clamp((height -| 112) / 21, 1, result.lines.len);
    const columns = std.math.clamp((width -| 96) / 10, 6, 60);
    const cursor_col = column(text[active_start..self.caret.cursor]);
    const left = boundCaretPrefix(text[active_start..self.caret.cursor], std.math.clamp(self.first_column, cursor_col -| (columns - 2), cursor_col));
    self.first_column = left;
    var start = active_start;
    for (1..rows) |_| {
        if (start == 0) break;
        start = lineStart(text, beforeBreak(text, start));
    }
    var number: usize = 1;
    var previous_cr = false;
    for (text[0..start]) |b| {
        if (b == '\r' or (b == '\n' and !previous_cr)) number += 1;
        previous_cr = b == '\r';
    }
    while (result.len < rows) : (number += 1) {
        const end = lineEnd(text, start);
        var line: View.Line = .{ .number = number, .active = start == active_start };
        var it = unicode.Iterator.init(text[start..end]) catch break;
        var index: usize = 0;
        line.source_offsets[0] = @intCast(end);
        while (it.next()) |g| : (index += 1) {
            const from = start + g.start;
            const to = start + g.end;
            if (index < left) continue;
            if (line.len == 0 and index != 0) line.append("‹", from, from);
            if (index >= left + columns or line.len > 96) {
                line.append("›", from, from);
                break;
            }
            if (line.active and from == self.caret.cursor) line.caret_byte = @intCast(line.len);
            const displayed_start: u32 = @intCast(line.len);
            line.append(displayCluster(text[from..to]), from, to);
            if (selected) |range| if (range.start <= from and to <= range.end) {
                if (line.selection) |*span| span[1] = @intCast(line.len) else line.selection = .{ displayed_start, @intCast(line.len) };
            };
        }
        if (line.active and end == self.caret.cursor) line.caret_byte = @intCast(line.len);
        if (selected) |range|
            line.selected_break = end < text.len and line.source(line.len).? == end and range.start <= end and end < range.end;
        result.lines[result.len] = line;
        result.len += 1;
        if (end == text.len) break;
        start = afterBreak(text, end);
    }
    return result;
}

test "editor preserves original CRLF, tabs, trailing-newline state and complete graphemes" {
    const t = std.testing;
    const key: History.Key = .{ .id = 1, .token = @splat(0), .pinned = false };
    var draft: Self = undefined;
    try draft.init(key, "a\t\r\n👩🏽‍💻");
    try t.expectEqualStrings("a\t\r\n👩🏽‍💻", draft.slice());
    try t.expect(try draft.input("End", "", true));
    try t.expect(try draft.input("BackSpace", "", false));
    try t.expectEqualStrings("a\t\r\n", draft.slice());
    try t.expect(try draft.input("BackSpace", "", false));
    try t.expectEqualStrings("a\t", draft.slice());
    try t.expect(try draft.input("Return", "", false));
    try t.expect(try draft.input("z", "z", false));
    try t.expectEqualStrings("a\t\r\nz", draft.slice());
    const display = draft.view(680, 420);
    try t.expectEqualStrings("a⇥", display.lines[0].slice());
    try t.expectEqualStrings("z", display.lines[1].slice());
    try t.expectEqual(@as(?u32, 1), display.lines[1].caret_byte);
    try t.expectEqual(@as(?usize, 2), display.lines[0].source("a⇥".len));
    try draft.click(display.lines[0].source(1).?);
    try t.expectEqual(@as(usize, 1), draft.caret.cursor);
}

test "select all projects exact graphemes and blank CRLF rows, and replaces the draft only" {
    const t = std.testing;
    const key: History.Key = .{ .id = 1, .token = @splat(0), .pinned = false };
    const original = "a\t\r\n\r\né👩🏽‍💻";
    var draft: Self = undefined;
    try draft.init(key, original);
    try draft.selectAll();
    try t.expectEqualStrings(original, draft.slice());
    const view_all = draft.view(680, 420);
    try t.expectEqual(@as(usize, 3), view_all.len);
    try t.expectEqual(@as(?[2]u32, .{ 0, "a⇥".len }), view_all.lines[0].selection);
    try t.expect(view_all.lines[0].selected_break);
    try t.expect(view_all.lines[1].selection == null and view_all.lines[1].selected_break);
    try t.expectEqual(@as(?[2]u32, .{ 0, "é…".len }), view_all.lines[2].selection);
    try t.expect(!view_all.lines[2].selected_break);

    try t.expect(try draft.input("Delete", "", false));
    try t.expectEqualStrings("", draft.slice());
    try t.expect(draft.view(680, 420).lines[0].selection == null);
    try draft.init(key, original);
    try draft.selectAll();
    try t.expect(try draft.input("z", "z", false));
    try t.expectEqualStrings("z", draft.slice());
    try t.expect(draft.caret.anchor == null);
    try draft.init(key, original);
    try draft.selectAll();
    try draft.click(1);
    try t.expect(draft.caret.anchor == null);
    try t.expectEqualStrings(original, draft.slice());
}

test "select all clips to displayed clusters; navigation and failed edits do not delete extra text" {
    const t = std.testing;
    const key: History.Key = .{ .id = 1, .token = @splat(0), .pinned = false };
    var draft: Self = undefined;
    try draft.init(key, "abcdefghijABCDEFGHIJ");
    try draft.selectAll();
    const narrow = draft.view(150, 420).lines[0];
    try t.expect(std.mem.startsWith(u8, narrow.slice(), "‹"));
    try t.expectEqual(@as(?[2]u32, .{ "‹".len, @intCast(narrow.len) }), narrow.selection);
    const oversized: [Draft.capacity + 1]u8 = @splat('x');
    try t.expect(!try draft.input("x", &oversized, false));
    try t.expectEqualStrings("abcdefghijABCDEFGHIJ", draft.slice());
    try t.expectEqual(@as(?ui.editor.Range, .{ .start = 0, .end = 20 }), try draft.caret.selected(draft.slice()));
    try t.expect(try draft.input("Left", "", false));
    try t.expect(draft.caret.anchor == null and draft.caret.cursor == 0);
}

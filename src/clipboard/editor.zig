//! A transient multiline clipboard draft over the shared Wattle editor.
const std = @import("std");
const ui = @import("wattle_ui");
const grapheme = @import("wattle_ui_grapheme_editor");
const unicode = @import("wattle_unicode");
const Draft = @import("draft.zig");
const History = @import("history.zig");
const Self = @This();

/// Display-only lines; scrolling and the cursor never change the stored bytes.
pub const View = struct {
    /// One bounded row with the caret projected into the label, not its bytes.
    pub const Line = struct {
        storage: [112]u8 = undefined,
        len: usize = 0,
        number: usize,
        active: bool,

        /// Borrow the final display row.
        pub fn slice(line: *const Line) []const u8 {
            return line.storage[0..line.len];
        }

        fn append(line: *Line, text: []const u8) void {
            if (line.len + text.len > line.storage.len) return;
            @memcpy(line.storage[line.len..][0..text.len], text);
            line.len += text.len;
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
    return true;
}

/// Project a moving viewport over the exact text. Editable tabs are visible;
/// line endings and the caret marker used here never enter the saved payload.
pub fn view(self: *const Self, width: u32, height: u32) View {
    var result: View = .{ .empty = self.len == 0 };
    const text = self.slice();
    const active_start = lineStart(text, self.caret.cursor);
    const rows = std.math.clamp((height -| 112) / 21, 1, result.lines.len);
    const columns = std.math.clamp((width -| 96) / 10, 6, 60);
    const cursor_col = column(text[active_start..self.caret.cursor]);
    const left = cursor_col -| (columns - 2);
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
        if (left != 0) line.append("‹");
        while (it.next()) |g| : (index += 1) {
            if (index < left) continue;
            if (index == left + columns) {
                line.append("›");
                break;
            }
            if (line.active and start + g.start == self.caret.cursor) line.append("▏");
            if (line.active and start + g.end <= self.caret.cursor and line.len >= 86) continue;
            const bytes = text[start + g.start .. start + g.end];
            // Reserve enough room for the caret and overflow marker, even
            // when a single grapheme has a long combining sequence.
            const visual = if (std.mem.eql(u8, bytes, "\t")) "⇥" else if (bytes.len > 12 or line.len + bytes.len > 104) "…" else bytes;
            line.append(visual);
        }
        if (line.active and end == self.caret.cursor) line.append("▏");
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
    try t.expectEqualStrings("z▏", display.lines[1].slice());
}

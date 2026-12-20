//! Focused, read-only Wayland paste for a search field. One exact offer,
//! destination and revision are admitted by an explicit Ctrl+V press.
const std = @import("std");
const api = @import("wattle_panel_window");
const clip = @import("wattle_platform").clipboard;
const SearchField = @import("search_field.zig");
const Owner = clip.Owner(api);
const Self = @This();
const ms = std.time.ns_per_ms;

owner: *Owner,
pending: ?struct {
    id: clip.ReadId,
    offer: clip.OfferId,
    destination: Destination,
    bytes: [SearchField.capacity]u8 = undefined,
    len: usize = 0,
} = null,

/// Exact destination in the current transient keyboard lease.
pub const Destination = struct { surface: u64, revision: u64 };

/// Attach only the ordinary clipboard reader to the selected seat.
pub fn open(allocator: std.mem.Allocator, display: *api.Window.Display) !Self {
    return .{ .owner = try Owner.open(allocator, display, .{ .committed_bytes = SearchField.capacity }) };
}

/// Cancel pending bytes before releasing the Wattle selection lease.
pub fn close(self: *Self) void {
    self.cancel();
    if (self.owner.close()) |retired| {
        if (retired == .connection_failed) std.log.warn("search clipboard connection lost", .{});
    } else |err| std.log.warn("search clipboard retirement: {t}", .{err});
}

fn forget(self: *Self) void {
    if (self.pending) |*pending| std.crypto.secureZero(u8, &pending.bytes);
    self.pending = null;
}

/// Retire the exact pending read, even when the destination disappeared.
pub fn cancel(self: *Self) void {
    if (self.pending) |pending| self.owner.cancel(pending.id) catch |err| {
        if (err != error.StaleRead) std.log.warn("search paste retirement: {t}", .{err});
    };
    self.forget();
}

/// Request only the currently selected text, never history or primary.
pub fn begin(self: *Self, destination: Destination, keyboard_surface: u64, now: u64) !void {
    self.cancel();
    const offer = (try self.owner.selection()) orelse return;
    if (offer.surface != keyboard_surface) return;
    var names: clip.Inventory = .{};
    try self.owner.inventory(offer, &names);
    const mime = choose: {
        for ([_][]const u8{ "text/plain;charset=utf-8", "UTF8_STRING", "text/plain" }) |wanted| {
            for (0..names.count) |i| {
                if (std.mem.eql(u8, names.name(i) orelse return error.InvalidClipboardInventory, wanted)) break :choose wanted;
            }
        }
        return;
    };
    const id = try self.owner.receive(offer, mime, now *| ms, .{
        .max_bytes = SearchField.capacity,
        .deadline_ns = (now +| 1500) *| ms,
        .idle_ns = 400 * ms,
    });
    self.pending = .{ .id = id, .offer = offer, .destination = destination };
}

/// Poll only the exact admitted reader; no idle polling without a paste.
pub fn interest(self: *const Self) ?clip.Interest {
    const pending = self.pending orelse return null;
    return self.owner.interest(pending.id) catch null;
}

/// Apply only a full bounded transfer to an unchanged focused field.
pub fn advance(self: *Self, destination: ?Destination, field: ?*SearchField, now: u64) !bool {
    const pending = if (self.pending) |*value| value else return false;
    errdefer self.cancel();
    if (!std.meta.eql(destination, @as(?Destination, pending.destination)) or
        !std.meta.eql(try self.owner.selection(), @as(?clip.OfferId, pending.offer)))
    {
        self.cancel();
        return false;
    }
    const target = field orelse return error.MissingSearchField;
    const waiter = try self.owner.interest(pending.id);
    var fds = [_]std.os.linux.pollfd{waiter.poll};
    const ready = try api.wait.readyNow(&fds) == .ready and fds[0].revents != 0;
    switch (try self.owner.step(pending.id, now *| ms, ready, pending.bytes[pending.len..])) {
        .bytes => |count| pending.len += count,
        .complete => {
            defer self.forget();
            try target.paste(pending.bytes[0..pending.len]);
            return true;
        },
        else => {},
    }
    return false;
}

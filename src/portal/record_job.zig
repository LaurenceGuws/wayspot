//! Own one resident recording independently of the Lua and Wayland lifetimes.
const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const ScreenCast = @import("screencast.zig");
const Job = @This();

/// View state is copied to a frame; the worker never calls Lua.
pub const View = struct {
    /// Shell states; only a committed export becomes saved.
    pub const Phase = enum { idle, choosing, recording, cancelling, saving, saved, failed };
    phase: Phase = .idle,
    generation: u32 = 0,
    seconds: u16 = 0,
};

/// A painted action binds to the current recording generation.
pub const Intent = union(enum) { start: u32, cancel: u32, stop: u32 };

const Outcome = enum(u8) { pending, cancelled, saved, failed };
worker: ?std.Thread = null,
phase: std.atomic.Value(ScreenCast.Phase) = .init(.choosing),
outcome: std.atomic.Value(Outcome) = .init(.cancelled),
started: ?u64 = null,
fd: posix.fd_t = -1,
generation: u32 = 0,
ending: ?ScreenCast.Termination = null,

/// Reap a finished thread before another attempt is admitted.
pub fn view(self: *Job, tick: u64) View {
    if (self.worker != null) switch (self.outcome.load(.acquire)) {
        .pending => if (self.ending == .discard)
            return .{ .phase = .cancelling, .generation = self.generation }
        else switch (self.phase.load(.acquire)) {
            .choosing => return .{ .phase = .choosing, .generation = self.generation },
            .saving => return .{ .phase = .saving, .generation = self.generation },
            .recording => {
                if (self.started == null) self.started = tick;
                return .{
                    .phase = if (self.ending == .save) .saving else .recording,
                    .generation = self.generation,
                    .seconds = @intCast(@min(600, (tick -| self.started.?) / 1000)),
                };
            },
        },
        else => self.join(),
    };
    return .{ .generation = self.generation, .phase = switch (self.outcome.load(.acquire)) {
        .saved => .saved,
        .failed => .failed,
        .cancelled, .pending => .idle,
    } };
}

/// Restrict starts and stops to the recording displayed in the clicked frame.
pub fn apply(self: *Job, init: std.process.Init, intent: Intent) void {
    switch (intent) {
        .start => |generation| {
            if (generation != self.generation or self.worker != null) return;
            self.generation +%= 1;
            self.start(init) catch |err| {
                self.outcome.store(.failed, .release);
                std.log.warn("recording not started: {t}", .{err});
            };
        },
        .cancel => |generation| self.end(generation, .discard),
        .stop => |generation| self.end(generation, .save),
    }
}

fn start(self: *Job, init: std.process.Init) !void {
    const home = init.environ_map.get("HOME") orelse return error.HomeDirectoryMissing;
    if (!std.fs.path.isAbsolute(home)) return error.RecordingDestinationInvalid;
    var nonce: [8]u8 = undefined;
    init.io.random(&nonce);
    const path = try std.fmt.allocPrint(init.gpa, "{s}/wayspot-{s}.mp4", .{ home, &std.fmt.bytesToHex(nonce, .lower) });
    errdefer init.gpa.free(path);
    const value = linux.eventfd(0, linux.EFD.CLOEXEC | linux.EFD.NONBLOCK);
    if (linux.errno(value) != .SUCCESS) return error.RecordingDescriptor;
    self.fd = @intCast(value);
    errdefer self.closeFd();
    self.started = null;
    self.ending = null;
    self.phase.store(.choosing, .monotonic);
    self.outcome.store(.pending, .monotonic);
    self.worker = try std.Thread.spawn(.{}, run, .{ self, init, path });
}

fn run(self: *Job, init: std.process.Init, path: []const u8) void {
    defer init.gpa.free(path);
    const saved = ScreenCast.run(init, path, .embedded, .{ .fd = self.fd, .phase = &self.phase }) catch |err| {
        std.log.warn("recording failed: {t}", .{err});
        self.outcome.store(.failed, .release);
        return;
    };
    if (saved) std.log.info("Recording saved: {s}", .{path});
    self.outcome.store(if (saved) .saved else .cancelled, .release);
}

fn end(self: *Job, generation: u32, intent: ScreenCast.Termination) void {
    if (generation != self.generation or self.worker == null or self.ending != null or
        self.outcome.load(.acquire) != .pending) return;
    self.signalEnd(intent);
}

fn signalEnd(self: *Job, intent: ScreenCast.Termination) void {
    const bytes = std.mem.asBytes(&@as(u64, @backingInt(intent)));
    while (true) {
        const n = linux.write(self.fd, bytes.ptr, bytes.len);
        switch (linux.errno(n)) {
            .SUCCESS => {
                self.ending = intent;
                return;
            },
            .INTR => continue,
            else => |err| {
                std.log.warn("recording termination signal: {t}", .{err});
                return;
            },
        }
    }
}

fn closeFd(self: *Job) void {
    switch (linux.errno(linux.close(self.fd))) {
        .SUCCESS, .INTR => {},
        else => |err| std.log.warn("recording job descriptor retirement: {t}", .{err}),
    }
    self.fd = -1;
}

fn join(self: *Job) void {
    if (self.worker) |worker| worker.join() else return;
    self.worker = null;
    self.closeFd();
}

/// A resident shutdown closes and joins its recording, including a pending picker.
pub fn deinit(self: *Job) void {
    if (self.worker == null) return;
    self.end(self.generation, .save);
    self.join();
}

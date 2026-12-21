//! One video-only recording from an already approved PipeWire remote.
const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;

const Recording = @This();
const frames_per_second = 30;
const max_frames = 18_000;
const finish_ms = 5_000;
const partial = "capture.mp4";

/// The portal adapter lends this exact stream; the recorder never reconnects.
pub const Stream = struct {
    fd: posix.fd_t,
    target: union(enum) { serial: u64, node: u32 },
};

io: std.Io,
allocator: std.mem.Allocator,
directory: std.Io.Dir,
staging: std.Io.Dir,
stage_name: [40]u8,
name: [128]u8 = undefined,
name_len: usize,
capture: std.process.Child,
encoder: std.process.Child,
encoder_pidfd: posix.fd_t,
input: posix.fd_t,
pixels: ?[]u8 = null,
header: [128]u8 = undefined,
header_len: usize = 0,
marker: [6]u8 = undefined,
marker_len: usize = 0,
filled: usize = 0,
latest: usize = 0,
started: ?std.Io.Timestamp = null,
frames: u32 = 0,
phase: enum { receiving, draining, complete, failed } = .receiving,

const Extent = struct {
    width: u32,
    height: u32,
    chroma: enum { C420jpeg, C420mpeg2 },

    fn parse(header: []const u8) !Extent {
        var fields = std.mem.tokenizeScalar(u8, header, ' ');
        if (!std.mem.eql(u8, fields.next() orelse "", "YUV4MPEG2")) return error.RecordingHeaderInvalid;
        var w: ?u32 = null;
        var h: ?u32 = null;
        var chroma: ?@FieldType(Extent, "chroma") = null;
        while (fields.next()) |field| switch (field[0]) {
            'W' => {
                if (w != null) return error.RecordingHeaderInvalid;
                w = std.fmt.parseInt(u32, field[1..], 10) catch return error.RecordingHeaderInvalid;
            },
            'H' => {
                if (h != null) return error.RecordingHeaderInvalid;
                h = std.fmt.parseInt(u32, field[1..], 10) catch return error.RecordingHeaderInvalid;
            },
            'C' => {
                if (chroma != null) return error.RecordingHeaderInvalid;
                chroma = std.meta.stringToEnum(@FieldType(Extent, "chroma"), field) orelse return error.RecordingHeaderInvalid;
            },
            'I' => if (!std.mem.eql(u8, field, "Ip")) return error.RecordingHeaderInvalid,
            else => {},
        };
        const width = w orelse return error.RecordingHeaderInvalid;
        const height = h orelse return error.RecordingHeaderInvalid;
        if (width == 0 or height == 0 or width > 3840 or height > 2160 or
            width % 2 != 0 or height % 2 != 0) return error.RecordingExtentInvalid;
        return .{ .width = width, .height = height, .chroma = chroma orelse return error.RecordingHeaderInvalid };
    }

    fn bytes(self: Extent) usize {
        return @as(usize, self.width) * self.height * 3 / 2;
    }
};

/// Whether a basename can be used for a new MP4 export.
pub fn validName(name: []const u8) bool {
    return name.len > ".mp4".len and name.len <= 128 and name[0] != '.' and
        std.mem.endsWith(u8, name, ".mp4") and std.mem.indexOfAny(u8, name, "/\\\x00\r\n") == null;
}

fn closeFd(io: std.Io, fd: posix.fd_t) void {
    const file: std.Io.File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    file.close(io);
}

fn retire(child: *std.process.Child, io: std.Io) void {
    const pid = child.id orelse return;
    // The direct, unreaped child cannot have a recycled PID. SIGTERM may
    // be masked by the resident, and the source owns no output to drain.
    while (true) switch (linux.errno(linux.kill(pid, .KILL))) {
        .SUCCESS, .SRCH => break,
        .INTR => continue,
        else => |err| {
            std.log.warn("recording child termination: {t}", .{err});
            break;
        },
    };
    child.kill(io);
}

fn setNonblocking(fd: posix.fd_t) !void {
    const flags = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(flags) != .SUCCESS) return error.RecordingDescriptor;
    const nonblocking: linux.O = .{ .NONBLOCK = true };
    if (linux.errno(linux.fcntl(fd, linux.F.SETFL, flags | @as(u32, @bitCast(nonblocking)))) != .SUCCESS)
        return error.RecordingDescriptor;
}

/// The worker owns both children and an exclusive private staging directory.
/// The caller can close its PipeWire FD after this returns. No final pathname
/// is created until the encoder exits successfully after an explicit Stop.
pub fn start(io: std.Io, allocator: std.mem.Allocator, stream: Stream, destination: []const u8, name: []const u8) !Recording {
    if (!std.fs.path.isAbsolute(destination) or !validName(name)) return error.RecordingDestinationInvalid;
    if (stream.fd <= posix.STDERR_FILENO or switch (stream.target) {
        .serial => |id| id == 0,
        .node => |id| id == 0 or id == std.math.maxInt(u32),
    }) return error.RecordingStreamInvalid;
    // Only the capture exec inherits this descriptor. In particular,
    // the encoder must not keep the approved portal remote alive.
    const flags = linux.fcntl(stream.fd, linux.F.GETFD, 0);
    if (linux.errno(flags) != .SUCCESS or flags & linux.FD_CLOEXEC == 0)
        return error.RecordingDescriptor;
    const directory = try std.Io.Dir.openDirAbsolute(io, destination, .{ .follow_symlinks = false });
    errdefer directory.close(io);
    var random: [16]u8 = undefined;
    io.random(&random);
    var stage_name: [40]u8 = undefined;
    stage_name[0..8].* = ".record-".*;
    stage_name[8..].* = std.fmt.bytesToHex(random, .lower);
    try directory.createDir(io, &stage_name, .fromMode(0o700));
    errdefer directory.deleteDir(io, &stage_name) catch |err| std.log.warn("recording stage retirement: {t}", .{err});
    const staging = try directory.openDir(io, &stage_name, .{ .follow_symlinks = false });
    errdefer {
        staging.deleteFile(io, partial) catch |err| switch (err) {
            error.FileNotFound => {},
            else => std.log.warn("recording retirement: {t}", .{err}),
        };
        staging.close(io);
    }

    var sockets: [2]posix.fd_t = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &sockets)) != .SUCCESS)
        return error.RecordingDescriptor;
    const child_input: std.Io.File = .{ .handle = sockets[0], .flags = .{ .nonblocking = false } };
    defer child_input.close(io);
    errdefer closeFd(io, sockets[1]);
    var encoder = try std.process.spawn(io, .{
        .argv = &.{ "/usr/bin/ffmpeg", "-nostdin", "-loglevel", "error", "-n", "-xerror", "-f", "yuv4mpegpipe", "-i", "pipe:0", "-an", "-filter_threads", "1", "-c:v", "libx264", "-preset", "ultrafast", "-threads", "2", "-maxrate", "16M", "-bufsize", "32M", "-pix_fmt", "yuv420p", "-colorspace", "bt709", "-color_primaries", "bt709", "-color_trc", "bt709", "-color_range", "tv", partial },
        .cwd = .{ .dir = staging },
        .stdin = .{ .file = child_input },
        .stdout = .ignore,
    });
    errdefer retire(&encoder, io);
    const pidfd = linux.pidfd_open(encoder.id orelse return error.RecordingEncoderMissing, 0);
    if (linux.errno(pidfd) != .SUCCESS) return error.RecordingDescriptor;
    const encoder_pidfd: posix.fd_t = @intCast(pidfd);
    errdefer closeFd(io, encoder_pidfd);

    var remote_buf: [32]u8 = undefined;
    var target_buf: [44]u8 = undefined;
    const remote = try std.fmt.bufPrint(&remote_buf, "fd={d}", .{stream.fd});
    const target = switch (stream.target) {
        .serial => |id| try std.fmt.bufPrint(&target_buf, "target-object={d}", .{id}),
        .node => |id| try std.fmt.bufPrint(&target_buf, "path={d}", .{id}),
    };
    const source: std.Io.File = .{ .handle = stream.fd, .flags = .{ .nonblocking = false } };
    var capture = try std.process.spawn(io, .{
        .argv = &.{ "/usr/bin/gst-launch-1.0", "-q", "pipewiresrc", remote, target, "always-copy=true", "!", "video/x-raw", "!", "videoconvert", "!", "video/x-raw,format=I420,interlace-mode=progressive,colorimetry=bt709", "!", "y4menc", "!", "fdsink", "fd=1", "sync=false", "async=false", "enable-last-sample=false" },
        .inherit_files = &.{source},
        .stdin = .ignore,
        .stdout = .pipe,
    });
    errdefer retire(&capture, io);
    try setNonblocking((capture.stdout orelse return error.RecordingDescriptor).handle);
    var self: Recording = .{
        .io = io,
        .allocator = allocator,
        .directory = directory,
        .staging = staging,
        .stage_name = stage_name,
        .name_len = name.len,
        .capture = capture,
        .encoder = encoder,
        .encoder_pidfd = encoder_pidfd,
        .input = sockets[1],
    };
    @memcpy(self.name[0..name.len], name);
    return self;
}

/// Returns the source descriptor for a worker's poll loop.
pub fn sourceFd(self: *const Recording) ?posix.fd_t {
    if (self.phase != .receiving) return null;
    return if (self.capture.stdout) |file| file.handle else null;
}

/// Read at most one complete source frame. The PipeWire consumer writes its
/// negotiated raster in the header; the portal's logical size is not a raster.
pub fn advance(self: *Recording) !bool {
    if (self.phase != .receiving) return error.RecordingNotReceiving;
    errdefer self.phase = .failed;
    const fd = self.sourceFd() orelse return error.RecordingDescriptor;
    if (self.pixels == null) {
        while (self.header_len < self.header.len) {
            const read = try readSource(fd, self.header[self.header_len..][0..1]);
            if (read == 0) return false;
            if (self.header[self.header_len] == '\n') break;
            self.header_len += read;
        } else return error.RecordingHeaderInvalid;
        const extent = try Extent.parse(self.header[0..self.header_len]);
        self.pixels = try self.allocator.alloc(u8, 2 * extent.bytes());
        var out: [96]u8 = undefined;
        const header = try std.fmt.bufPrint(&out, "YUV4MPEG2 W{d} H{d} F{d}:1 Ip A1:1 {t}\n", .{ extent.width, extent.height, frames_per_second, extent.chroma });
        try self.send(header);
    }
    if (self.marker_len < self.marker.len) {
        self.marker_len += try readSource(fd, self.marker[self.marker_len..]);
        if (self.marker_len < self.marker.len) return false;
        if (!std.mem.eql(u8, &self.marker, "FRAME\n")) return error.RecordingHeaderInvalid;
    }
    const pixels = self.pixels.?;
    const frame_len = pixels.len / 2;
    const next = self.latest ^ 1;
    const incoming = pixels[next * frame_len ..][0..frame_len];
    self.filled += try readSource(fd, incoming[self.filled..]);
    if (self.filled < frame_len) return false;
    const now = std.Io.Clock.awake.now(self.io);
    if (self.started == null) self.started = now else try self.sample(now);
    self.latest = next;
    self.filled = 0;
    self.marker_len = 0;
    return true;
}

fn readSource(fd: posix.fd_t, buffer: []u8) !usize {
    while (true) {
        const n = linux.read(fd, buffer.ptr, buffer.len);
        switch (linux.errno(n)) {
            .SUCCESS => return if (n == 0) error.RecordingStreamEnded else n,
            .AGAIN => return 0,
            .INTR => continue,
            else => return error.RecordingReadFailed,
        }
    }
}

/// Sample the most recent complete picture on a fixed-rate monotonic timeline.
/// Preserve elapsed time on static desktops without guessing the source rate.
pub fn sample(self: *Recording, now: std.Io.Timestamp) !void {
    if (self.phase != .receiving) return error.RecordingNotReceiving;
    const started = self.started orelse return;
    errdefer self.phase = .failed;
    const elapsed = started.durationTo(now).toNanoseconds();
    const target = @min(sampleCount(elapsed), max_frames);
    if (target <= self.frames) return;
    if (target - self.frames > 2 * frames_per_second) return error.RecordingEncoderStalled;
    const pixels = self.pixels.?;
    const frame_len = pixels.len / 2;
    const latest = pixels[self.latest * frame_len ..][0..frame_len];
    while (self.frames < target) : (self.frames += 1) {
        try self.send("FRAME\n");
        try self.send(latest);
    }
}

/// Whether the bounded video timeline has reached its automatic Stop.
pub fn atLimit(self: *const Recording, now: std.Io.Timestamp) bool {
    const started = self.started orelse return false;
    return started.durationTo(now).toNanoseconds() >= (max_frames / frames_per_second) * std.time.ns_per_s;
}

fn sampleCount(elapsed: i96) i96 {
    return @divFloor(@max(elapsed, 0) * frames_per_second + std.time.ns_per_s - 1, std.time.ns_per_s);
}

fn send(self: *Recording, payload: []const u8) !void {
    var offset: usize = 0;
    const began = std.Io.Clock.awake.now(self.io);
    while (offset < payload.len) {
        if (began.durationTo(std.Io.Clock.awake.now(self.io)).toMilliseconds() >= 2000)
            return error.RecordingEncoderStalled;
        const bytes = payload[offset..];
        const n = linux.sendto(self.input, bytes.ptr, bytes.len, linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL, null, 0);
        switch (linux.errno(n)) {
            .SUCCESS => {
                if (n == 0) return error.RecordingWriteFailed;
                offset += n;
            },
            .INTR => continue,
            .AGAIN => {
                var fds = [_]posix.pollfd{.{ .fd = self.input, .events = posix.POLL.OUT, .revents = 0 }};
                // zig-audit: acknowledge discard
                // reason: The bounded retry below handles both timeout and writability.
                _ = try posix.poll(&fds, 40);
            },
            else => return error.RecordingWriteFailed,
        }
    }
}

/// Stop admission, reap the capture child, and send EOF after the last whole
/// frame. The caller now closes the exact public portal session before finish.
pub fn beginStop(self: *Recording, at: std.Io.Timestamp) !void {
    if (self.phase != .receiving) return error.RecordingNotReceiving;
    retire(&self.capture, self.io);
    try self.sample(at);
    self.phase = .draining;
    closeFd(self.io, self.input);
    self.input = -1;
}

/// Receipt for the finalized clip at the caller-selected name.
pub const Result = struct { frames: u32, bytes: u64 };

/// Wait for bounded encoder finalization and publish without replacing any
/// existing destination. No unfinalized or empty clip crosses this boundary.
pub fn finish(self: *Recording) !Result {
    if (self.phase != .draining) return error.RecordingNotDraining;
    errdefer self.phase = .failed;
    if (self.frames == 0) return error.RecordingEmpty;
    var fds = [_]posix.pollfd{.{ .fd = self.encoder_pidfd, .events = posix.POLL.IN, .revents = 0 }};
    if (try posix.poll(&fds, finish_ms) == 0) return error.RecordingFinalizeTimedOut;
    if (fds[0].revents & posix.POLL.IN == 0) return error.RecordingDescriptor;
    const term = try self.encoder.wait(self.io);
    if (term != .exited or term.exited != 0) return error.RecordingEncoderFailed;

    const file = try self.staging.openFile(self.io, partial, .{ .mode = .read_write, .follow_symlinks = false });
    defer file.close(self.io);
    const info = try file.stat(self.io);
    if (info.kind != .file or info.size < 32) return error.RecordingEmpty;
    try file.setPermissions(self.io, .fromMode(0o600));
    try file.sync(self.io);
    try self.staging.renamePreserve(partial, self.directory, self.name[0..self.name_len], self.io);
    self.phase = .complete;
    return .{ .frames = self.frames, .bytes = info.size };
}

/// Cancel or retire all local resources. A published clip is left alone.
pub fn deinit(self: *Recording) void {
    retire(&self.capture, self.io);
    retire(&self.encoder, self.io);
    if (self.input >= 0) closeFd(self.io, self.input);
    closeFd(self.io, self.encoder_pidfd);
    self.staging.deleteFile(self.io, partial) catch |err| switch (err) {
        error.FileNotFound => {},
        else => std.log.warn("recording retirement: {t}", .{err}),
    };
    self.staging.close(self.io);
    self.directory.deleteDir(self.io, &self.stage_name) catch |err| std.log.warn("recording stage retirement: {t}", .{err});
    self.directory.close(self.io);
    if (self.pixels) |pixels| self.allocator.free(pixels);
    self.* = undefined;
}

test "capture raster comes from the negotiated packed Y4M header" {
    const raster = try Extent.parse("YUV4MPEG2 C420jpeg W3840 H2160 Ip F0:1 A1:1");
    try std.testing.expectEqual(@as(usize, 12_441_600), raster.bytes());
    try std.testing.expectError(error.RecordingExtentInvalid, Extent.parse("YUV4MPEG2 W3841 H2160 Ip C420jpeg"));
    try std.testing.expectError(error.RecordingHeaderInvalid, Extent.parse("YUV4MPEG2 W1280 W720 H720 Ip C420jpeg"));
    try std.testing.expectError(error.RecordingHeaderInvalid, Extent.parse("YUV4MPEG2 W1280 H720 It C420jpeg"));
}

test "recording duration includes idle intervals within one sample" {
    try std.testing.expectEqual(@as(i96, 0), sampleCount(0));
    try std.testing.expectEqual(@as(i96, 1), sampleCount(1));
    try std.testing.expectEqual(@as(i96, 30), sampleCount(std.time.ns_per_s));
    try std.testing.expectEqual(@as(i96, 31), sampleCount(std.time.ns_per_s + 1));
}

test "recording output is an explicit MP4 basename" {
    try std.testing.expect(validName("Screen 1.mp4"));
    for ([_][]const u8{ ".mp4", "../clip.mp4", "sub/clip.mp4", "clip\n.mp4", "clip.webm" }) |name|
        try std.testing.expect(!validName(name));
}

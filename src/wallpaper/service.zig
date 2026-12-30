//! One Wayland connection and one persistent background surface per output.

const std = @import("std");
const wallpaper = @import("root.zig");
const render = @import("wattle_render");
const codec = @import("wattle_image");
const window = @import("wattle_window");
const LayerSurface = window.LayerSurface;
const StaticBuffer = window.StaticBuffer;
const OutputId = window.Window.OutputId;
const outputs = @import("outputs.zig");
const Stop = @import("../stop.zig");

/// Discovers one fresh bounded catalogue from the configured directory.
pub fn discoverCatalog(io: std.Io, allocator: std.mem.Allocator, root_path: []const u8) !wallpaper.Catalog {
    var source = Discovery{ .io = io };
    return wallpaper.collectCatalog(&source, allocator, root_path);
}

const Discovery = struct {
    io: std.Io,
    root: ?std.Io.Dir = null,
    iterator: std.Io.Dir.Iterator = undefined,

    /// Acquires a non-followed directory and its borrowed iterator.
    pub fn openRoot(source: *Discovery, path: []const u8) !void {
        std.debug.assert(source.root == null);
        const root = try std.Io.Dir.openDirAbsolute(source.io, path, .{
            .iterate = true,
            .follow_symlinks = false,
        });
        source.root = root;
        source.iterator = root.iterate();
    }

    /// Retires the iterator's directory handle.
    pub fn closeRoot(source: *Discovery) void {
        source.root.?.close(source.io);
        source.root = null;
    }

    /// Borrows the next directory entry until the next iterator operation.
    pub fn nextEntry(source: *Discovery) !?wallpaper.CatalogEntry {
        const entry = try source.iterator.next(source.io) orelse return null;
        return .{ .name = entry.name, .kind = entry.kind };
    }

    /// Resolves an unknown entry kind without following its final symlink.
    pub fn statEntry(source: *Discovery, name: []const u8) !std.Io.File.Kind {
        return (try source.root.?.statFile(source.io, name, .{ .follow_symlinks = false })).kind;
    }

    /// Obtains one independent catalogue shuffle seed.
    pub fn randomSeed(source: *Discovery) !u64 {
        var seed: u64 = undefined;
        try source.io.randomSecure(std.mem.asBytes(&seed));
        return seed;
    }
};

/// File/image I/O and the existing per-display rotation endpoint.
const Source = struct {
    io: std.Io,
    file: ?std.Io.File = null,
    rotate_listener: std.posix.fd_t = -1,
    rotate_client: std.posix.fd_t = -1,
    rotate_bytes: [16]u8 = undefined,
    rotate_length: u8 = 0,
    /// Acquires a regular image candidate without following its final symlink.
    pub fn open(source: *Source, path: []const u8) !void {
        std.debug.assert(source.file == null);
        // A catalogue path can change after discovery. Refuse known special
        // files and symlinks before opening, then use a nonblocking, nofollow
        // open so replacement with a FIFO cannot wait for a writer.
        const cwd = std.Io.Dir.cwd();
        const known = try cwd.statFile(source.io, path, .{ .follow_symlinks = false });
        if (known.kind != .file) return error.ImageNotRegularFile;
        const fd = try std.posix.openat(cwd.handle, path, .{
            .ACCMODE = .RDONLY,
            .CLOEXEC = true,
            .NONBLOCK = true,
            .NOFOLLOW = true,
            .NOCTTY = true,
        }, 0);
        // readEncodedImage stats this actual descriptor before reading.
        source.file = .{ .handle = fd, .flags = .{ .nonblocking = true } };
    }

    /// Reports the actual acquired image descriptor kind and byte extent.
    pub fn stat(source: *Source) !struct { kind: std.Io.File.Kind, size: u64 } {
        const value = try (source.file orelse return error.ImageFileNotOpen).stat(source.io);
        return .{ .kind = value.kind, .size = value.size };
    }

    /// Reads at offset zero through the acquired image descriptor.
    pub fn read(source: *Source, bytes: []u8) !usize {
        return (source.file orelse return error.ImageFileNotOpen).readPositionalAll(source.io, bytes, 0);
    }

    /// Retires the descriptor acquired by the image reader.
    pub fn close(source: *Source) void {
        const file = source.file orelse {
            std.debug.assert(false);
            return;
        };
        source.file = null;
        file.close(source.io);
    }

    fn openRotation(source: *Source, signature: []const u8) !void {
        try source.bindRotation(signature, true);
    }

    fn bindRotation(source: *Source, signature: []const u8, listen: bool) !void {
        if (source.rotate_listener >= 0 or source.rotate_client >= 0)
            return error.RotationAlreadyOpen;
        const address = try abstractAddress(signature);
        const fd = try rotationSocket();
        errdefer closeFd(fd);
        // zig-audit: acknowledge ptr_cast
        // reason: Linux bind borrows an exact-length abstract AF_UNIX address.
        switch (std.os.linux.errno(std.os.linux.bind(fd, @ptrCast(&address.value), address.length))) {
            .SUCCESS => {},
            .ADDRINUSE => return error.RotationNameInUse,
            else => return error.RotationSocketBindFailed,
        }
        if (listen and std.os.linux.errno(std.os.linux.listen(fd, 4)) != .SUCCESS)
            return error.RotationSocketListenFailed;
        source.rotate_listener = fd;
    }

    fn closeClient(source: *Source) void {
        if (source.rotate_client >= 0) closeFd(source.rotate_client);
        source.rotate_client = -1;
        source.rotate_length = 0;
    }

    fn closeRotation(source: *Source) void {
        source.closeClient();
        if (source.rotate_listener >= 0) closeFd(source.rotate_listener);
        source.rotate_listener = -1;
    }

    fn acceptRotation(source: *Source) !?std.posix.fd_t {
        const linux = std.os.linux;
        const result = linux.accept4(
            source.rotate_listener,
            null,
            null,
            std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK,
        );
        switch (linux.errno(result)) {
            .SUCCESS => {},
            .AGAIN, .INTR => return null,
            else => return error.RotationAcceptFailed,
        }
        const fd: std.posix.fd_t = @intCast(result);
        errdefer closeFd(fd);
        try authenticatePeer(fd, linux.geteuid());
        return fd;
    }

    fn receiveRotation(source: *Source) !bool {
        if (source.rotate_client >= 0) source.rejectBusy();
        if (source.rotate_client < 0) {
            source.rotate_client = (try source.acceptRotation()) orelse return false;
            std.debug.assert(source.rotate_length == 0);
        }
        const suffix = source.rotate_bytes[source.rotate_length..];
        const count = try receiveBytes(source.rotate_client, suffix) orelse return false;
        if (count == 0) return error.RotationRequestIncomplete;
        source.rotate_length += @intCast(count);
        return switch (wallpaper.classifyRotationRequest(
            source.rotate_bytes[0..source.rotate_length],
        )) {
            .incomplete => false,
            .rotate => true,
            .invalid => error.RotationRequestInvalid,
        };
    }

    fn rejectBusy(source: *Source) void {
        const fd = (source.acceptRotation() catch |err| {
            std.log.warn("wallpaper busy peer refused: {s}", .{@errorName(err)});
            return;
        }) orelse return;
        defer closeFd(fd);
        // Best effort: retire one bounded queued prefix before closing.
        // No request from this descriptor is admitted.
        var ignored: [16]u8 = undefined;
        if (receiveBytes(fd, &ignored)) |received| {
            if (received) |count| std.debug.assert(count <= ignored.len);
        } else |err| {
            std.log.warn("wallpaper busy request read failed: {s}", .{@errorName(err)});
        }
        sendReceipt(fd, false);
    }

    fn replyRotation(source: *Source, success: bool) void {
        if (source.rotate_client < 0) return;
        defer source.closeClient();
        sendReceipt(source.rotate_client, success);
    }

    /// Returns the borrowed I/O clock in monotonic milliseconds for bounded waits.
    pub fn now(source: *Source) u64 {
        return @intCast(std.Io.Clock.awake.now(source.io).toMilliseconds());
    }

    /// Decodes admitted image bytes into an owned XRGB8888 allocation.
    pub fn decode(
        _: *Source,
        allocator: std.mem.Allocator,
        format: wallpaper.ImageFormat,
        bytes: []const u8,
    ) !wallpaper.Image {
        // Preserve the PNG/JPEG product format policy. The cap includes
        // every live decoder allocation and its metadata, not encoded bytes.
        var image = codec.decode(allocator, switch (format) {
            .png => .png,
            .jpeg => .jpeg,
        }, bytes, .{
            .max_encoded_bytes = wallpaper.image_file_capacity,
            .max_side = wallpaper.image_side_capacity,
            .max_pixels = wallpaper.image_pixel_capacity,
            .max_output_bytes = wallpaper.image_pixel_capacity * 4,
            .max_allocated_bytes = 512 * 1024 * 1024,
            .max_chunks = 32768,
        }) catch |err| switch (err) {
            error.InvalidImage, error.UnsupportedFormat => return error.ImageDecodeFailed,
            else => return err,
        };
        errdefer image.deinit();
        try image.compositeXrgb(.{ .red = 0, .green = 0, .blue = 0 });
        return image;
    }

    /// Scales a validated crop into caller-owned destination pixels.
    pub fn scale(
        _: *Source,
        image: render.PixelView,
        crop: wallpaper.Crop,
        width: u32,
        height: u32,
        output: []u32,
    ) !void {
        const bytes = std.mem.sliceAsBytes(output);
        const target = try render.Target.init(bytes, .{
            .width_px = width,
            .height_px = height,
            .stride_bytes = @as(usize, width) * 4,
            .max_bytes = bytes.len,
        });
        const canvas = try render.Canvas.root(target);
        try canvas.drawImage(image, .{
            .source = .{ .x = @intCast(crop.x), .y = @intCast(crop.y), .width = crop.width, .height = crop.height },
            .destination = .{ .x = 0, .y = 0, .width = @floatFromInt(width), .height = @floatFromInt(height) },
            .filter = .linear,
        });
    }
};

const AbstractAddress = struct { value: std.posix.sockaddr.un, length: std.posix.socklen_t };

fn abstractAddress(signature: []const u8) !AbstractAddress {
    const prefix = "wayspot-wallpaper:";
    if (signature.len == 0 or !std.unicode.utf8ValidateSlice(signature) or
        std.mem.indexOfAny(u8, signature, "\x00/") != null or
        prefix.len + signature.len > 107)
    {
        return error.RotationInstanceInvalid;
    }
    var value: std.posix.sockaddr.un = .{ .family = std.posix.AF.UNIX, .path = @splat(0) };
    @memcpy(value.path[1..][0..prefix.len], prefix);
    @memcpy(value.path[1 + prefix.len ..][0..signature.len], signature);
    return .{
        .value = value,
        .length = @intCast(@offsetOf(std.posix.sockaddr.un, "path") + 1 + prefix.len + signature.len),
    };
}

const Credentials = extern struct {
    pid: std.os.linux.pid_t,
    uid: std.os.linux.uid_t,
    gid: std.os.linux.gid_t,
};

fn closeFd(fd: std.posix.fd_t) void {
    // Linux retires the descriptor even when close reports EINTR.
    switch (std.os.linux.errno(std.os.linux.close(fd))) {
        .SUCCESS, .INTR => {},
        else => |err| std.log.err("wallpaper descriptor close failed: {s}", .{@tagName(err)}),
    }
}

fn rotationSocket() !std.posix.fd_t {
    const linux = std.os.linux;
    const result = linux.socket(
        std.posix.AF.UNIX,
        std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK,
        0,
    );
    if (linux.errno(result) != .SUCCESS) return error.RotationSocketOpenFailed;
    return @intCast(result);
}

fn authenticatePeer(fd: std.posix.fd_t, expected_uid: c_uint) !void {
    const linux = std.os.linux;
    var credentials: Credentials = undefined;
    var length: std.posix.socklen_t = @sizeOf(Credentials);
    const result = linux.getsockopt(
        fd,
        std.posix.SOL.SOCKET,
        linux.SO.PEERCRED,
        std.mem.asBytes(&credentials),
        &length,
    );
    if (linux.errno(result) != .SUCCESS or length != @sizeOf(Credentials))
        return error.RotationPeerCredentialsFailed;
    try requireUid(credentials.uid, expected_uid);
}

fn requireUid(actual: c_uint, expected: c_uint) !void {
    if (actual != expected) return error.RotationPeerInvalid;
}

// A null result means no progress; zero bytes means the peer ended its stream.
fn receiveBytes(fd: std.posix.fd_t, bytes: []u8) !?usize {
    std.debug.assert(bytes.len > 0);
    const linux = std.os.linux;
    const result = linux.recvfrom(fd, bytes.ptr, bytes.len, linux.MSG.DONTWAIT, null, null);
    return switch (linux.errno(result)) {
        .SUCCESS => result,
        .AGAIN, .INTR => null,
        else => error.RotationSocketReadFailed,
    };
}

fn sendBytes(fd: std.posix.fd_t, bytes: []const u8) !?usize {
    std.debug.assert(bytes.len > 0);
    const linux = std.os.linux;
    const result = linux.sendto(
        fd,
        bytes.ptr,
        bytes.len,
        linux.MSG.DONTWAIT | linux.MSG.NOSIGNAL,
        null,
        0,
    );
    return switch (linux.errno(result)) {
        .SUCCESS => result,
        .AGAIN, .INTR => null,
        else => error.RotationSocketWriteFailed,
    };
}

fn sendReceipt(fd: std.posix.fd_t, success: bool) void {
    const bytes = if (success) "ok\n" else "error\n";
    const count = sendBytes(fd, bytes) catch |err| {
        std.log.warn("wallpaper receipt failed: {s}", .{@errorName(err)});
        return;
    };
    if (count == null or count.? != bytes.len)
        std.log.warn("wallpaper receipt incomplete", .{});
}

fn connectRotation(
    io: std.Io,
    fd: std.posix.fd_t,
    address: AbstractAddress,
    started: std.Io.Timestamp,
) !void {
    const linux = std.os.linux;
    switch (linux.errno(linux.connect(fd, &address.value, address.length))) {
        .SUCCESS => {},
        .INPROGRESS => {
            try pollDirect(io, fd, std.posix.POLL.OUT, started);
            var socket_error: c_int = 0;
            var length: std.posix.socklen_t = @sizeOf(c_int);
            const result = linux.getsockopt(
                fd,
                std.posix.SOL.SOCKET,
                linux.SO.ERROR,
                std.mem.asBytes(&socket_error),
                &length,
            );
            if (linux.errno(result) != .SUCCESS or length != @sizeOf(c_int))
                return error.RotationSocketConnectFailed;
            if (socket_error != 0) return switch (socket_error) {
                @backingInt(linux.E.CONNREFUSED) => error.WallpaperResidentUnavailable,
                @backingInt(linux.E.TIMEDOUT) => error.RotationTimedOut,
                else => error.RotationSocketConnectFailed,
            };
        },
        .CONNREFUSED => return error.WallpaperResidentUnavailable,
        else => return error.RotationSocketConnectFailed,
    }
    try authenticatePeer(fd, linux.geteuid());
}

/// Sends the legacy newline command and requires an exact close-delimited receipt.
pub fn requestRotation(io: std.Io, signature: []const u8) !void {
    const started = std.Io.Clock.awake.now(io);
    const address = try abstractAddress(signature);
    const fd = try rotationSocket();
    defer closeFd(fd);
    try connectRotation(io, fd, address, started);
    var written: usize = 0;
    const command = "rotate\n";
    for (0..16) |_| {
        try pollDirect(io, fd, std.posix.POLL.OUT, started);
        const count = try sendBytes(fd, command[written..]) orelse continue;
        written += count;
        if (written == command.len) break;
    }
    if (written != command.len) return error.RotationRequestIncomplete;
    try readReceipt(io, fd, started);
}

fn readReceipt(io: std.Io, fd: std.posix.fd_t, started: std.Io.Timestamp) !void {
    // The legacy server closes after replying. A matching prefix alone
    // does not prove the receipt ended; a later fragment could invalidate it.
    var reply: [16]u8 = undefined;
    var used: usize = 0;
    for (0..16) |_| {
        try pollDirect(io, fd, std.posix.POLL.IN, started);
        const count = try receiveBytes(fd, reply[used..]) orelse continue;
        if (count == 0) {
            if (std.mem.eql(u8, reply[0..used], "ok\n")) return;
            return error.RotationRejected;
        }
        used += count;
        if (used > "ok\n".len or !std.mem.eql(u8, reply[0..used], "ok\n"[0..used]))
            return error.RotationRejected;
    }
    return error.RotationRejected;
}

const rotation_request_timeout_milliseconds = 30_000;

fn requestMillisecondsRemaining(elapsed: i64) !i32 {
    if (elapsed >= rotation_request_timeout_milliseconds) return error.RotationTimedOut;
    if (elapsed < 0) return error.RotationClockInvalid;
    return @intCast(rotation_request_timeout_milliseconds - elapsed);
}

fn pollDirect(io: std.Io, fd: std.posix.fd_t, events: i16, started: std.Io.Timestamp) !void {
    const linux = std.os.linux;
    var descriptors = [1]std.posix.pollfd{.{ .fd = fd, .events = events, .revents = 0 }};
    while (true) {
        const elapsed = started.durationTo(std.Io.Clock.awake.now(io)).toMilliseconds();
        const remaining = try requestMillisecondsRemaining(elapsed);
        const result = linux.poll(&descriptors, descriptors.len, remaining);
        switch (linux.errno(result)) {
            .SUCCESS => break,
            .INTR => {
                try io.checkCancel();
                continue;
            },
            else => return error.RotationSocketFailed,
        }
    }
    if (descriptors[0].revents == 0) return error.RotationTimedOut;
    if (descriptors[0].revents & (std.posix.POLL.ERR | std.posix.POLL.NVAL) != 0)
        return error.RotationSocketFailed;
    if (events == std.posix.POLL.OUT and descriptors[0].revents & std.posix.POLL.HUP != 0)
        return error.RotationSocketFailed;
}

/// Stable per-display identity for Wayspot rotation control, independent of
/// compositor-specific sockets and without ever accepting PAM credentials.
pub fn sessionIdentifier(runtime: []const u8, display: []const u8) ![32]u8 {
    if (runtime.len == 0 or runtime.len > 4096 or runtime[0] != '/' or
        display.len == 0 or display.len > 4096 or
        std.mem.indexOfScalar(u8, runtime, 0) != null or
        std.mem.indexOfScalar(u8, display, 0) != null or
        (display[0] != '/' and std.mem.indexOfAny(u8, display, "/\\") != null))
        return error.InvalidWaylandSession;
    var digest: [32]u8 = undefined;
    var sha = std.crypto.hash.sha2.Sha256.init(.{});
    sha.update(runtime);
    sha.update(&.{0});
    sha.update(display);
    sha.final(&digest);
    return std.fmt.bytesToHex(digest[0..16], .lower);
}

test "rotation socket identity is stable per Wayland display and rejects malformed context" {
    const one = try sessionIdentifier("/run/user/1000", "wayland-0");
    const same = try sessionIdentifier("/run/user/1000", "wayland-0");
    const different = try sessionIdentifier("/run/user/1000", "wayland-1");
    try std.testing.expectEqual(one, same);
    try std.testing.expect(!std.mem.eql(u8, &one, &different));
    try std.testing.expectError(error.InvalidWaylandSession, sessionIdentifier("relative", "wayland-0"));
    try std.testing.expectError(error.InvalidWaylandSession, sessionIdentifier("/run/user/1000", "abc/def"));
    try std.testing.expectError(error.InvalidWaylandSession, sessionIdentifier("/run/user/1000", ""));
}

test "source PNG decode and linear cover scaling" {
    const png =
        "\x89PNG\r\n\x1a\n" ++
        "\x00\x00\x00\x0dIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x06\x00\x00\x00\x1f\x15\xc4\x89" ++
        "\x00\x00\x00\x0dIDAT\x78\x9c\x63\xf8\xcf\xc0\xd0\x00\x00\x04\x81\x01\x80\x2c\x55\xce\xb0" ++
        "\x00\x00\x00\x00IEND\xae\x42\x60\x82";
    var source = Source{ .io = std.testing.io };
    const encoded: wallpaper.EncodedImage = .{ .format = .png, .bytes = png };
    var image = try wallpaper.decodeImage(&source, std.testing.allocator, &encoded);
    defer image.deinit();
    try std.testing.expectEqual(@as(u32, 1), image.width);
    try std.testing.expectEqual(@as(u32, 1), image.height);
    try std.testing.expectEqual(@as(u32, 0x00800000), std.mem.readInt(u32, image.pixels[0..4], @import("builtin").cpu.arch.endian()));
    const view = try wallpaper.imageView(&image);
    try std.testing.expect(view.pixels.ptr == image.pixels.ptr);
    var pixels = try wallpaper.coverImage(&source, std.testing.allocator, view, 3, 2);
    defer pixels.deinit(std.testing.allocator);
    try std.testing.expectEqual(@as(u32, 12), pixels.pitch);
    for (pixels.pixels) |pixel| try std.testing.expectEqual(@as(u32, 0x00800000), pixel);
}

test "wallpaper cover preserves centered crop and pixel-centre scaling" {
    var source = Source{ .io = std.testing.io };
    // A wider source must discard exactly its two outside columns.
    const words = [_]u32{
        0x00ff0000, 0x00102030, 0x00405060, 0x00708090, 0x0000ff00,
        0x00ff0000, 0x00010203, 0x00040506, 0x00070809, 0x0000ff00,
        0x00ff0000, 0x00a0b0c0, 0x00d0e0f0, 0x00abcdef, 0x0000ff00,
    };
    const view = try render.PixelView.init(std.mem.sliceAsBytes(&words), .{
        .extent = .{ .width = 5, .height = 3 },
        .stride_bytes = 20,
        .max_bytes = @sizeOf(@TypeOf(words)),
        .format = .xrgb8888,
    });
    var cropped = try wallpaper.coverImage(&source, std.testing.allocator, view, 3, 3);
    defer cropped.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u32, &.{
        0x00102030, 0x00405060, 0x00708090,
        0x00010203, 0x00040506, 0x00070809,
        0x00a0b0c0, 0x00d0e0f0, 0x00abcdef,
    }, cropped.pixels);
    // A 2x2 linear ramp, doubled at pixel centres. Each channel follows
    // exact quarter taps, clamped to the source rectangle edges.
    const ramp = [_]u32{ 0x00000000, 0x00400000, 0x00008000, 0x00408000 };
    const small = try render.PixelView.init(std.mem.sliceAsBytes(&ramp), .{
        .extent = .{ .width = 2, .height = 2 },
        .stride_bytes = 8,
        .max_bytes = @sizeOf(@TypeOf(ramp)),
        .format = .xrgb8888,
    });
    var scaled = try wallpaper.coverImage(&source, std.testing.allocator, small, 4, 4);
    defer scaled.deinit(std.testing.allocator);
    const red = [_]u32{ 0, 16, 48, 64 };
    const green = [_]u32{ 0, 32, 96, 128 };
    for (green, 0..) |g, y| {
        for (red, 0..) |rr, x| {
            try std.testing.expectEqual(rr << 16 | g << 8, scaled.pixels[y * 4 + x]);
        }
    }
}

test "source malformed PNG publishes no image" {
    var png: [24]u8 = @splat(0);
    @memcpy(png[0..8], "\x89PNG\r\n\x1a\n");
    std.mem.writeInt(u32, png[8..12], 13, .big);
    @memcpy(png[12..16], "IHDR");
    std.mem.writeInt(u32, png[16..20], 1, .big);
    std.mem.writeInt(u32, png[20..24], 1, .big);
    var source = Source{ .io = std.testing.io };
    try std.testing.expectError(
        error.ImageDecodeFailed,
        wallpaper.decodeImage(
            &source,
            std.testing.allocator,
            &.{ .format = .png, .bytes = &png },
        ),
    );
}

test "source JPEG memory boundary decodes and frees one bounded image" {
    const encoded =
        "/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsKCwsNDhIQDQ4R" ++
        "DgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQU" ++
        "FBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wAARCAABAAEDAREAAhEBAxEB/8QAFAABAAAAAAAAAAAAAAAAAAAA" ++
        "CP/EABQQAQAAAAAAAAAAAAAAAAAAAAD/xAAUAQEAAAAAAAAAAAAAAAAAAAAH/8QAFBEBAAAAAAAAAAAAAAAAAAAAAP" ++
        "/aAAwDAQACEQMRAD8APg3Lr//Z";
    var bytes: [285]u8 = undefined;
    try std.base64.standard.Decoder.decode(&bytes, encoded);
    var source = Source{ .io = std.testing.io };
    const image_bytes: wallpaper.EncodedImage = .{ .format = .jpeg, .bytes = &bytes };
    var image = try wallpaper.decodeImage(&source, std.testing.allocator, &image_bytes);
    defer image.deinit();
    try std.testing.expectEqual(@as(u32, 1), image.width);
    try std.testing.expectEqual(@as(u32, 1), image.height);
    try std.testing.expectEqual(@as(usize, 4), image.pixels.len);
}

test "abstract rotation endpoint is exact single-instance kernel state" {
    const signature: [62]u8 = @splat('x');
    const address = try abstractAddress(&signature);
    try std.testing.expectEqual(
        @as(std.posix.socklen_t, @offsetOf(std.posix.sockaddr.un, "path") + 1 + 80),
        address.length,
    );
    try std.testing.expectEqual(@as(u8, 0), address.value.path[0]);
    try std.testing.expectEqualStrings("wayspot-wallpaper:" ++ signature, address.value.path[1..][0..80]);
    var resident = Source{ .io = std.testing.io };
    try resident.openRotation(&signature);
    defer resident.closeRotation();
    var duplicate = Source{ .io = std.testing.io };
    try std.testing.expectError(error.RotationNameInUse, duplicate.openRotation(&signature));
    var requester = try std.testing.io.concurrent(requestRotation, .{ std.testing.io, &signature });
    while (true) {
        const ready = try waitRotationTest(&resident, -1, 100);
        if (ready.rotate and try resident.receiveRotation()) break;
    }
    resident.replyRotation(true);
    try requester.await(std.testing.io);
    resident.closeRotation();
    try duplicate.openRotation(&signature);
    duplicate.closeRotation();
}

test "partial request client HUP busy peer and closed fd ownership are exact" {
    const signature = "partial-test";
    var resident = Source{ .io = std.testing.io };
    try resident.openRotation(signature);
    defer resident.closeRotation();
    const client = try connectRotationTest(signature);
    defer closeFd(client);
    const file: std.Io.File = .{ .handle = client, .flags = .{ .nonblocking = true } };
    try file.writeStreamingAll(std.testing.io, "rot");
    try std.testing.expect((try waitRotationTest(&resident, -1, 100)).rotate);
    try std.testing.expect(!try resident.receiveRotation());
    const accepted = resident.rotate_client;
    try std.testing.expect(accepted >= 0);
    try std.testing.expectEqual(@as(u8, 3), resident.rotate_length);
    try file.writeStreamingAll(std.testing.io, "ate\n");
    try std.testing.expect((try waitRotationTest(&resident, -1, 100)).rotate);
    try std.testing.expect(try resident.receiveRotation());

    // A busy peer can have queued its request or connected without writing.
    // Exercise both orderings instead of racing a concurrent request writer.
    for ([_]bool{ true, false }) |queued| {
        const busy = try connectRotationTest(signature);
        defer closeFd(busy);
        if (queued) {
            const busy_file: std.Io.File = .{ .handle = busy, .flags = .{ .nonblocking = true } };
            try busy_file.writeStreamingAll(std.testing.io, "rotate\n");
        }
        try std.testing.expect((try waitRotationTest(&resident, -1, 100)).rotate);
        resident.rejectBusy();
        var receipt: [6]u8 = undefined;
        var used: usize = 0;
        while (used < receipt.len) {
            const count = (try receiveBytes(busy, receipt[used..])) orelse return error.BusyReceiptPending;
            if (count == 0) return error.BusyReceiptIncomplete;
            used += count;
        }
        try std.testing.expectEqualStrings("error\n", &receipt);
        var extra: [1]u8 = undefined;
        try std.testing.expectEqual(@as(?usize, 0), try receiveBytes(busy, &extra));
        try std.testing.expectEqual(accepted, resident.rotate_client);
        try std.testing.expectEqualStrings("rotate\n", resident.rotate_bytes[0..resident.rotate_length]);
    }
    resident.replyRotation(true);
    try readReceipt(std.testing.io, client, std.Io.Clock.awake.now(std.testing.io));
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), resident.rotate_client);
    try std.testing.expectEqual(@as(u8, 0), resident.rotate_length);

    const disconnected = try connectRotationTest(signature);
    closeFd(disconnected);
    try std.testing.expect((try waitRotationTest(&resident, -1, 100)).rotate);
    try std.testing.expectError(error.RotationRequestIncomplete, resident.receiveRotation());
    resident.replyRotation(false);
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), resident.rotate_client);
    try std.testing.expectEqual(@as(u8, 0), resident.rotate_length);
    const ready = try waitRotationTest(&resident, -1, 0);
    try std.testing.expect(!ready.rotate);
}

fn connectRotationTest(signature: []const u8) !std.posix.fd_t {
    const address = try abstractAddress(signature);
    const fd = try rotationSocket();
    errdefer closeFd(fd);
    try connectRotation(std.testing.io, fd, address, std.Io.Clock.awake.now(std.testing.io));
    return fd;
}

test "rotation request has one exact total wait bound" {
    try std.testing.expectError(error.RotationClockInvalid, requestMillisecondsRemaining(-1));
    try std.testing.expectEqual(@as(i32, 30_000), try requestMillisecondsRemaining(0));
    try std.testing.expectEqual(@as(i32, 1), try requestMillisecondsRemaining(29_999));
    try std.testing.expectError(error.RotationTimedOut, requestMillisecondsRemaining(30_000));
    try std.testing.expectError(error.RotationTimedOut, requestMillisecondsRemaining(30_001));
}

test "socket credential transcript rejects either wrong uid before protocol bytes" {
    const own: c_uint = 1000;
    for ([_]struct { peer: c_uint, accepted: bool }{
        .{ .peer = own, .accepted = true },
        .{ .peer = own + 1, .accepted = false },
    }) |step| {
        if (requireUid(step.peer, own)) |_| {
            try std.testing.expect(step.accepted);
        } else |err| {
            try std.testing.expectEqual(error.RotationPeerInvalid, err);
            try std.testing.expect(!step.accepted);
        }
    }
}

test "source unsupported IO acquires no file" {
    var source = Source{ .io = std.Io.failing };
    if (source.open("wallpaper.png")) |_| {
        return error.ExpectedOpenFailure;
    } else |_| {}
    try std.testing.expect(source.file == null);
}

test "bounded malformed image data publishes no partial image" {
    try std.testing.fuzz(wallpaper.ImageFormat.png, fuzzImage, .{ .corpus = &.{ "", "not png" } });
    try std.testing.fuzz(wallpaper.ImageFormat.jpeg, fuzzImage, .{
        .corpus = &.{ "", "\xff\xd8\xff\xd9", "not jpeg" },
    });
}

fn fuzzImage(format: wallpaper.ImageFormat, smith: *std.testing.Smith) !void {
    var bytes: [4096]u8 = undefined;
    const input = bytes[0..smith.slice(&bytes)];
    var source = Source{ .io = std.Io.failing };
    const encoded: wallpaper.EncodedImage = .{ .format = format, .bytes = input };
    if (wallpaper.decodeImage(&source, std.testing.allocator, &encoded)) |value| {
        var image = value;
        defer image.deinit();
        try std.testing.expect(image.width > 0 and image.width <= wallpaper.image_side_capacity);
        try std.testing.expect(image.height > 0 and image.height <= wallpaper.image_side_capacity);
        try std.testing.expectEqual(@as(usize, image.width) * image.height * 4, image.pixels.len);
    } else |_| {}
}

/// Startup wallpaper policy. Named outputs take precedence over the rotating default.
pub const Config = struct {
    directory: ?[]const u8 = null,
    outputs: []const OutputConfig = &.{},
};

/// A fixed wallpaper and scaling policy for one exact compositor output name.
pub const OutputConfig = struct {
    name: []const u8,
    image: []const u8,
    fit: wallpaper.Fit = .cover,
};

const FixedImage = struct {
    name: []const u8,
    encoded: wallpaper.EncodedImage,
    fit: wallpaper.Fit,
};

// A stable array entry owns the wl_output and its layer. Geometry changes
// replace pixels, never the surface. Only registry removal or layer.closed
// retires that role. The array is never moved while callbacks borrow entries.
const Output = struct {
    id: ?OutputId = null,
    layer: LayerSurface = undefined,
    fixed: ?usize = null,
    layer_live: bool = false,
    facts: outputs.Facts = .{},
    observed_pixels: ?window.geometry.Extent = null,
    suspended: bool = false,
    reopen_at: ?u64 = null,

    fn destroyRole(self: *Output, display: *window.Window.Display) !void {
        if (!self.layer_live) return;
        self.layer_live = false;
        self.facts.logical = null;
        self.facts.published = null;
        if (display.conn.failure() == null) try self.layer.destroy(display.conn);
        std.log.info("wallpaper layer retired", .{});
    }

    fn mayCreate(self: *Output, now: u64) bool {
        if (self.id == null or self.facts.pixels == null or self.layer_live) return false;
        if (!self.suspended) return true;
        // A closed role on a still-advertised output is exceptional.
        // Recover at a bounded deadline, not immediately in the callback.
        const end = self.reopen_at orelse blk: {
            self.reopen_at = now +| 5000;
            break :blk self.reopen_at.?;
        };
        if (now < end) return false;
        self.suspended = false;
        self.reopen_at = null;
        return true;
    }

    fn configure(self: *Output, width: u32, height: u32) void {
        // A zero dimension means the client may choose. This fully anchored
        // role needs a real size; retain existing content until one arrives.
        if (wallpaper.surfacePixelCount(width, height)) |_| {
            self.facts.logical = .{ .width = width, .height = height };
        } else |_| {
            self.facts.logical = null;
        }
    }

    fn updatePixels(self: *Output, extent: window.geometry.Extent) void {
        if (std.meta.eql(self.observed_pixels, @as(?window.geometry.Extent, extent))) return;
        self.observed_pixels = extent;
        if (self.facts.updatePixels(.{ .width = extent.width, .height = extent.height }) catch |err| {
            std.log.warn("wallpaper output geometry refused: {t}", .{err});
            return;
        }) {
            self.suspended = false;
            self.reopen_at = null;
        }
    }
};

const Display = struct {
    domain: window.Domain = window.Domain.init(1),
    connection: ?*window.Window.Display = null,
    records: [wallpaper.monitor_capacity]Output = @splat(.{}),
    ready: bool = false,

    fn reserveOutput(self: *Display, id: OutputId) !*Output {
        for (&self.records) |*output| {
            if (output.id == id) return error.WaylandOutputDuplicate;
        }
        for (&self.records) |*output| {
            if (output.id == null) {
                output.* = .{ .id = id };
                return output;
            }
        }
        return error.WaylandOutputCapacityExceeded;
    }

    fn removeOutput(self: *Display, id: OutputId) !void {
        for (&self.records) |*output| {
            if (output.id != id) continue;
            if (self.connection) |display| try output.destroyRole(display);
            output.* = .{};
            return;
        }
    }

    fn connect(self: *Display, allocator: std.mem.Allocator, env: *std.process.Environ.Map) !void {
        std.debug.assert(self.connection == null);
        // Wallpaper owns a separate connection; never adopt a descriptor
        // that another resident component might already be driving.
        if (env.get("WAYLAND_SOCKET") != null) return error.InheritedWaylandSocket;
        const byte_limit = wallpaper.monitor_pixel_capacity * @sizeOf(u32);
        self.connection = window.Window.Display.open(allocator, &self.domain, env, .{
            .surfaces = 1,
            .buffers_per_surface = 1,
            .max_side = 16384,
            .max_buffer_bytes = byte_limit,
            .mapped_bytes = byte_limit,
        }) catch |err| switch (err) {
            error.FileNotFound, error.ConnectionRefused, error.ConnectWouldBlock, error.ConnectInterrupted => return error.WaylandConnectFailed,
            else => return err,
        };
        std.log.info("wallpaper display opened", .{});
    }

    fn deinit(self: *Display) void {
        if (self.connection) |display| {
            for (&self.records) |*output| output.destroyRole(display) catch |err| {
                std.log.debug("wallpaper layer teardown: {t}", .{err});
            };
            if (display.conn.failure() == null) {
                // zig-audit: acknowledge discard
                // reason: Teardown tries one bounded flush, then the display closes the connection.
                _ = display.flushSome() catch .idle;
            }
            display.destroy() catch |err| {
                // This synchronous owner holds no Window surfaces or leases.
                std.debug.panic("wallpaper display retirement: {t}", .{err});
            };
        }
        self.domain.deinit() catch |err| {
            // The display above was the only domain claim.
            std.debug.panic("wallpaper domain retirement: {t}", .{err});
        };
        self.* = .{};
    }

    fn syncOutputs(self: *Display, now: u64, fixed: []const FixedImage, rotating: bool) !void {
        const display = self.connection.?;
        self.ready = display.ready();
        if (!self.ready) return;
        const snapshot = display.outputSnapshot();
        for (&self.records) |*output| {
            const id = output.id orelse continue;
            for (snapshot) |entry| {
                if (entry) |current| if (current.id == id) break;
            } else try self.removeOutput(id);
        }
        for (snapshot) |entry| {
            const current = entry orelse continue;
            const output = for (&self.records) |*record| {
                if (record.id == current.id) break record;
            } else try self.reserveOutput(current.id);
            if (fixed.len != 0 and current.name.len == 0) continue;
            output.fixed = for (fixed, 0..) |image, index| {
                if (std.mem.eql(u8, current.name, image.name)) break index;
            } else null;
            if (!rotating and output.fixed == null) continue;
            if (current.pixels) |extent| output.updatePixels(extent);
            if (output.layer_live) {
                if (output.layer.closed) {
                    try output.destroyRole(display);
                    output.suspended = true;
                } else if (output.layer.configured) |extent| {
                    output.configure(extent.width, extent.height);
                } else output.facts.logical = null;
            }
            if (output.mayCreate(now)) {
                try display.createLayerSurface(&output.layer, current.id, .background, "wayspot-wallpaper");
                output.layer_live = true;
                std.log.info("wallpaper layer opened", .{});
            }
        }
    }

    fn roleWake(self: *const Display, now: u64) ?u64 {
        var result: ?u64 = null;
        for (&self.records) |*output| if (output.reopen_at) |end| {
            result = if (result) |old| @min(old, end -| now) else end -| now;
        };
        return result;
    }

    fn count(self: *const Display) usize {
        var n: usize = 0;
        for (&self.records) |*output| if (output.id != null) {
            n += 1;
        };
        return n;
    }

    fn allReady(self: *const Display) bool {
        if (!self.ready) return false;
        var n: usize = 0;
        for (&self.records) |*output| {
            if (output.id == null or output.fixed != null) continue;
            if (output.suspended or output.facts.geometry() == null) return false;
            n += 1;
        }
        return n > 0;
    }

    const Plan = struct {
        targets: [wallpaper.monitor_capacity]?outputs.Geometry = @splat(null),
        fixed: [wallpaper.monitor_capacity]?usize = @splat(null),
        count: usize = 0,
    };

    fn plan(self: *const Display, force: bool) !Plan {
        var result: Plan = .{};
        var pixels: u64 = 0;
        for (&self.records, 0..) |*output, i| {
            if (output.id == null or output.suspended or (force and output.fixed != null)) continue;
            const geometry = output.facts.geometry() orelse continue;
            pixels += @as(u64, geometry.pixels.width) * geometry.pixels.height;
            if (pixels > wallpaper.round_pixel_capacity) return error.RoundPixelsTooMany;
            if (!force and !output.facts.needsBuffer()) continue;
            result.targets[i] = geometry;
            result.fixed[i] = output.fixed;
            result.count += 1;
        }
        return result;
    }

    fn publish(self: *Display, source: *Source, allocator: std.mem.Allocator, image: ?render.PixelView, fixed: []const FixedImage, pending: Plan, stop_fd: std.posix.fd_t) !void {
        try publishBuffers(StaticBuffer, self, source, allocator, image, fixed, pending, stop_fd);
        try flush(source, self.connection.?, stop_fd);
        if (pending.count != 0) std.log.info("wallpaper published {d} output surfaces ({d} attachments)", .{ self.publishedCount(), pending.count });
    }

    fn discardBuffer(self: *Display, buffer: StaticBuffer) void {
        const display = self.connection.?;
        if (display.conn.failure() != null) return;
        buffer.destroy(display.conn) catch |err| std.log.debug("wallpaper candidate retirement: {t}", .{err});
    }

    fn commitBuffer(self: *Display, index: usize, geometry: outputs.Geometry, buffer: *?StaticBuffer) !void {
        const output = &self.records[index];
        try output.layer.publish(self.connection.?.conn, buffer, .{ .width = geometry.logical.width, .height = geometry.logical.height });
        output.facts.published = geometry;
    }

    fn publishedCount(self: *const Display) usize {
        var n: usize = 0;
        for (&self.records) |*output| if (output.facts.published != null) {
            n += 1;
        };
        return n;
    }

    fn createBuffer(self: *Display, io: std.Io, pixels: *const wallpaper.Cover) !StaticBuffer {
        return self.connection.?.prepareStaticBuffer(io, .{ .width = pixels.width, .height = pixels.height }, wallpaper.monitor_pixel_capacity * @sizeOf(u32), std.mem.sliceAsBytes(pixels.pixels));
    }
};

// Prepare every required immutable buffer before touching any displayed
// content. Failed allocation/scale/buffer creation retires only candidates.
// The same bounded transaction is exercised by the failure-injection test.
fn publishBuffers(
    comptime Buffer: type,
    // zig-audit: acknowledge anytype
    // reason: Zig proxy owner and deterministic buffer target share preparation and commit.
    destination: anytype,
    source: *Source,
    allocator: std.mem.Allocator,
    image: ?render.PixelView,
    fixed: []const FixedImage,
    plan: Display.Plan,
    stop_fd: std.posix.fd_t,
) !void {
    var buffers: [wallpaper.monitor_capacity]?Buffer = @splat(null);
    errdefer for (&buffers) |*buffer| {
        if (buffer.*) |value| destination.discardBuffer(value);
    };
    for (plan.targets, 0..) |target, index| {
        const geometry = target orelse continue;
        try checkStop(source.io, stop_fd);
        var pixels = pixels: {
            if (plan.fixed[index]) |fixed_index| {
                const entry = &fixed[fixed_index];
                var decoded = try wallpaper.decodeImage(source, allocator, &entry.encoded);
                defer decoded.deinit();
                break :pixels try wallpaper.fitImage(source, allocator, try wallpaper.imageView(&decoded), geometry.pixels.width, geometry.pixels.height, entry.fit);
            }
            break :pixels try wallpaper.coverImage(source, allocator, image orelse return error.WallpaperDefaultMissing, geometry.pixels.width, geometry.pixels.height);
        };
        defer pixels.deinit(allocator);
        buffers[index] = try destination.createBuffer(source.io, &pixels);
    }
    // Do not split an admitted commit batch on a later stop. Until this point
    // every prepared buffer still belongs exclusively to the transaction.
    try checkStop(source.io, stop_fd);
    for (plan.targets, 0..) |target, index| {
        const geometry = target orelse continue;
        try destination.commitBuffer(index, geometry, &buffers[index]);
    }
}

const Ready = struct { stop: bool = false, rotate: bool = false };
const poll_failure = std.posix.POLL.ERR | std.posix.POLL.HUP | std.posix.POLL.NVAL;

// An interruption ends this poll turn so the owner recomputes its deadline.
fn pollOnce(io: std.Io, fds: []std.posix.pollfd, timeout: i32) !usize {
    const linux = std.os.linux;
    const result = linux.poll(fds.ptr, @intCast(fds.len), timeout);
    switch (linux.errno(result)) {
        .SUCCESS => return result,
        .INTR => {
            try io.checkCancel();
            return 0;
        },
        else => |err| {
            std.log.err("wallpaper poll failed: {s}", .{@tagName(err)});
            return error.WallpaperPollFailed;
        },
    }
}

fn checkStop(io: std.Io, stop_fd: std.posix.fd_t) !void {
    if (stop_fd < 0) return;
    var fds = [_]std.posix.pollfd{.{ .fd = stop_fd, .events = std.posix.POLL.IN, .revents = 0 }};
    if (try pollOnce(io, &fds, 0) == 0) return;
    if (fds[0].revents != 0) {
        try Stop.consume(io, stop_fd);
        return error.Stopped;
    }
}

// Real socket readiness witness used by the focused transport tests.
fn waitRotationTest(source: *Source, stop_fd: std.posix.fd_t, timeout: i32) !Ready {
    var fds = [_]std.posix.pollfd{
        .{ .fd = stop_fd, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = source.rotate_listener, .events = std.posix.POLL.IN, .revents = 0 },
        .{ .fd = source.rotate_client, .events = std.posix.POLL.IN, .revents = 0 },
    };
    if (try pollOnce(source.io, &fds, timeout) == 0) return .{};
    if (fds[0].revents != 0) {
        try Stop.consume(source.io, stop_fd);
        return .{ .stop = true };
    }
    if (fds[1].revents & poll_failure != 0) return error.RotationListenerLost;
    return .{ .rotate = fds[1].revents != 0 or fds[2].revents != 0 };
}

// Receipt means the commit requests were written, not a frame was displayed.
fn flush(source: *Source, display: *window.Window.Display, stop_fd: std.posix.fd_t) !void {
    const deadline = source.now() +| 1000;
    while (true) {
        switch (try display.flushSome()) {
            .idle => return,
            .transferred => continue,
            .blocked, .interrupted => {},
        }
        const remaining = deadline -| source.now();
        if (remaining == 0) return error.WaylandDisplayLost;
        const interest = try display.interest();
        try display.cancel(interest);
        var fds = [_]std.posix.pollfd{
            .{ .fd = stop_fd, .events = std.posix.POLL.IN, .revents = 0 },
            interest.poll,
        };
        fds[1].events = std.posix.POLL.OUT;
        if (try pollOnce(source.io, &fds, @intCast(remaining)) == 0) continue;
        if (fds[0].revents != 0) {
            try Stop.consume(source.io, stop_fd);
            return error.Stopped;
        }
        if (fds[1].revents & poll_failure != 0) return error.WaylandDisplayLost;
    }
}

/// Stable wallpaper owner. No nested blocking event loop in the resident.
pub const Service = struct {
    allocator: std.mem.Allocator,
    source: Source,
    catalog: ?wallpaper.Catalog = null,
    selected: ?wallpaper.EncodedImage = null,
    fixed: [wallpaper.monitor_capacity]FixedImage = undefined,
    fixed_count: usize = 0,
    schedule: wallpaper.Schedule = .{},
    display: Display = .{},
    direct: bool = false,
    request_deadline: ?u64 = null,
    retry_at: ?u64 = null,
    reconnect_at: u64 = 0,
    env: *std.process.Environ.Map = undefined,
    poll: std.posix.pollfd = .{ .fd = -1, .events = 0, .revents = 0 },
    rotation_result: ?bool = null,

    /// Owns the startup catalogue and one admitted encoded image, without a display connection.
    pub fn init(init_process: std.process.Init, config: Config) !Service {
        const allocator = init_process.gpa;
        var self: Service = .{ .allocator = allocator, .source = .{ .io = init_process.io }, .env = init_process.environ_map };
        errdefer self.deinit();
        var retained: usize = 0;
        for (config.outputs) |output| {
            if (self.fixed_count == self.fixed.len) return error.WallpaperOutputsTooMany;
            var encoded = try wallpaper.readEncodedImage(&self.source, allocator, output.image);
            errdefer encoded.deinit(allocator);
            retained += encoded.bytes.len;
            if (retained > wallpaper.image_file_capacity) return error.WallpaperFixedImagesTooLarge;
            var decoded = try wallpaper.decodeImage(&self.source, allocator, &encoded);
            decoded.deinit();
            self.fixed[self.fixed_count] = .{ .name = output.name, .encoded = encoded, .fit = output.fit };
            self.fixed_count += 1;
        }
        if (config.directory) |root_path| {
            self.catalog = try discoverCatalog(init_process.io, allocator, root_path);
            var first = try wallpaper.choose(&self.source, allocator, &self.catalog.?);
            first.image.deinit();
            self.catalog.?.published = first.index;
            self.selected = first.encoded;
        }
        return self;
    }

    /// Retires display resources, retained images, catalogue and legacy endpoint.
    pub fn deinit(self: *Service) void {
        self.display.deinit();
        if (self.selected) |*image| image.deinit(self.allocator);
        if (self.catalog) |*catalog| catalog.deinit();
        for (self.fixed[0..self.fixed_count]) |*entry| entry.encoded.deinit(self.allocator);
        self.source.closeRotation();
    }

    /// Reserve the old standalone identity without opening another listener.
    /// A legacy wallpaper process must not compete with a resident surface owner.
    pub fn reserveStandalone(self: *Service, identity: []const u8) !void {
        try self.source.bindRotation(identity, false);
    }

    /// Admits one direct rotation and its bounded readiness deadline.
    pub fn request(self: *Service) !void {
        if (self.catalog == null) return error.WallpaperRotationDisabled;
        if (self.direct or self.rotation_result != null) return error.RotationBusy;
        if (self.display.connection == null) return error.WallpaperResidentUnavailable;
        self.direct = true;
        self.request_deadline = self.source.now() +| 2000;
        for (&self.display.records) |*output| {
            output.suspended = false;
            output.reopen_at = null;
        }
    }

    /// Consumes the exact pending direct rotation result once.
    pub fn takeResult(self: *Service) ?bool {
        const value = self.rotation_result;
        self.rotation_result = null;
        return value;
    }

    /// Returns the number of locally committed output geometries.
    pub fn count(self: *const Service) usize {
        return self.display.publishedCount();
    }

    /// Borrows the current Wayland descriptor and required readiness mask.
    pub fn pollFd(self: *const Service) std.posix.pollfd {
        return self.poll;
    }

    /// Returns milliseconds to the earliest owned deadline, or null when idle.
    pub fn wake(self: *const Service, now: u64) ?u64 {
        if (self.display.connection == null) return self.reconnect_at -| now;
        var timeout = if (self.catalog != null) self.schedule.wake(now, self.display.allReady()) else null;
        for ([_]?u64{ self.request_deadline, self.retry_at }) |deadline| if (deadline) |end| {
            timeout = if (timeout) |old| @min(old, end -| now) else end -| now;
        };
        if (self.display.roleWake(now)) |delay| timeout = if (timeout) |old| @min(old, delay) else delay;
        return timeout;
    }

    /// Advances one display turn or schedules ordinary transport recovery.
    pub fn advance(self: *Service, stop_fd: std.posix.fd_t) !void {
        try checkStop(self.source.io, stop_fd);
        if (self.display.connection == null) {
            if (self.source.now() < self.reconnect_at) return;
            self.display.connect(self.allocator, self.env) catch |err| return self.recover(err);
        }
        self.turn(stop_fd) catch |err| return self.recover(err);
    }

    // zig-audit: acknowledge anyerror
    // reason: Preserve exact Live operations and allocation errors; only transport loss reconnects.
    fn recover(self: *Service, err: anyerror) !void {
        switch (err) {
            error.ConnectionClosed, error.WaylandDisplayLost, error.WaylandConnectFailed => {
                self.display.deinit();
                self.finishRequest(false);
                self.retry_at = null;
                self.poll = .{ .fd = -1, .events = 0, .revents = 0 };
                self.reconnect_at = self.source.now() +| 1000;
                std.log.warn("wallpaper connection unavailable: {s}", .{@errorName(err)});
            },
            else => return err,
        }
    }

    fn finishRequest(self: *Service, success: bool) void {
        if (self.direct) self.rotation_result = success;
        self.direct = false;
        self.request_deadline = null;
    }

    fn turn(self: *Service, stop_fd: std.posix.fd_t) !void {
        const display = &self.display;
        const source = &self.source;
        const allocator = self.allocator;
        const fixed = self.fixed[0..self.fixed_count];
        const schedule = &self.schedule;
        const connection = display.connection.?;
        var interest = try connection.interest();
        var descriptor = [_]std.posix.pollfd{interest.poll};
        // zig-audit: acknowledge discard
        // reason: This poll has one descriptor; its revents carry the exact readiness.
        _ = pollOnce(source.io, &descriptor, 0) catch |err| {
            try connection.cancel(interest);
            return err;
        };
        interest.poll = descriptor[0];
        try connection.advance(interest);
        const now = source.now();
        try display.syncOutputs(now, fixed, self.catalog != null);
        if (self.request_deadline) |end| {
            if (now >= end or (self.direct and display.ready and display.count() == 0)) {
                self.finishRequest(false);
            }
        }
        // A direct request may expedite recovery of a closed background role.
        if (self.catalog != null and (self.direct or schedule.due(now, display.allReady()))) {
            if (display.allReady()) {
                const success = rotate(display, source, allocator, &self.catalog.?, &self.selected.?, stop_fd) catch |err| switch (err) {
                    error.Stopped, error.Canceled, error.ConnectionClosed, error.WaylandDisplayLost => return err,
                    else => blk: {
                        if (connection.conn.failure() != null) return err;
                        std.log.warn("wallpaper rotation refused: {s}", .{@errorName(err)});
                        break :blk false;
                    },
                };
                try schedule.attempted(source.now(), self.direct, success);
                self.finishRequest(success);
            }
        }
        if (self.retry_at == null or now >= self.retry_at.?) {
            self.retry_at = null;
            if (display.plan(false)) |pending| {
                if (pending.count != 0) {
                    const result = result: {
                        var decoded: ?wallpaper.Image = null;
                        defer if (decoded) |*image| image.deinit();
                        for (pending.targets, pending.fixed) |target, rule| {
                            if (target == null or rule != null) continue;
                            decoded = wallpaper.decodeImage(source, allocator, &self.selected.?) catch |err| break :result err;
                            break;
                        }
                        const view = if (decoded) |*image| wallpaper.imageView(image) catch |err| break :result err else null;
                        break :result display.publish(source, allocator, view, fixed, pending, stop_fd);
                    };
                    result catch |err| switch (err) {
                        error.Stopped, error.Canceled, error.ConnectionClosed, error.WaylandDisplayLost => return err,
                        else => {
                            if (connection.conn.failure() != null) return err;
                            std.log.warn("wallpaper publication refused: {s}", .{@errorName(err)});
                            self.retry_at = source.now() +| 1000;
                        },
                    };
                    if (self.catalog != null and self.retry_at == null and schedule.deadline == null)
                        try schedule.advance(source.now());
                }
            } else |err| {
                std.log.warn("wallpaper geometry refused: {s}", .{@errorName(err)});
                self.retry_at = now +| 1000;
            }
        }

        switch (try connection.flushSome()) {
            .idle, .transferred, .blocked, .interrupted => {},
        }
        const next = try connection.interest();
        try connection.cancel(next);
        self.poll = next.poll;
    }
};

/// Runs the standalone wallpaper owner until stop or a terminal failure.
pub fn run(init_process: std.process.Init, root_path: []const u8) !void {
    const stop = try Stop.open();
    defer stop.close();
    var service = try Service.init(init_process, .{ .directory = root_path });
    defer service.deinit();
    const signature = try sessionIdentifier(init_process.environ_map.get("XDG_RUNTIME_DIR") orelse return error.RuntimeDirectoryMissing, init_process.environ_map.get("WAYLAND_DISPLAY") orelse return error.WaylandDisplayMissing);
    try service.source.openRotation(&signature);
    var partial_deadline: ?u64 = null;
    while (true) {
        service.advance(stop.fd) catch |err| switch (err) {
            error.Stopped => return,
            else => return err,
        };
        if (service.takeResult()) |success| {
            service.source.replyRotation(success);
            partial_deadline = null;
        }
        const now = service.source.now();
        if (partial_deadline) |end| if (!service.direct and now >= end) {
            service.source.replyRotation(false);
            partial_deadline = null;
        };
        var timeout = service.wake(now);
        if (partial_deadline) |end| if (!service.direct) {
            timeout = if (timeout) |old| @min(old, end -| now) else end -| now;
        };
        var fds = [_]std.posix.pollfd{
            .{ .fd = stop.fd, .events = std.posix.POLL.IN, .revents = 0 },
            service.pollFd(),
            .{ .fd = service.source.rotate_listener, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = service.source.rotate_client, .events = std.posix.POLL.IN, .revents = 0 },
        };
        const delay: i32 = if (timeout) |ms| @intCast(@min(ms, std.math.maxInt(i32))) else -1;
        if (try pollOnce(init_process.io, &fds, delay) == 0) continue;
        if (fds[0].revents != 0) {
            try Stop.consume(init_process.io, stop.fd);
            return;
        }
        if (fds[2].revents & poll_failure != 0) return error.RotationListenerLost;
        if (fds[2].revents != 0 or fds[3].revents != 0) {
            if (service.direct) {
                if (fds[2].revents != 0) service.source.rejectBusy();
                if (fds[3].revents != 0) {
                    service.source.replyRotation(false);
                    service.direct = false;
                    service.request_deadline = null;
                    partial_deadline = null;
                }
            } else {
                const complete = service.source.receiveRotation() catch |err| blk: {
                    std.log.warn("wallpaper rotation request refused: {s}", .{@errorName(err)});
                    service.source.replyRotation(false);
                    break :blk false;
                };
                if (service.source.rotate_client >= 0 and partial_deadline == null) partial_deadline = service.source.now() +| 2000;
                if (complete) service.request() catch {
                    service.source.replyRotation(false);
                    partial_deadline = null;
                };
                if (service.source.rotate_client < 0) partial_deadline = null;
            }
        }
    }
}

fn rotate(display: *Display, source: *Source, allocator: std.mem.Allocator, catalog: *wallpaper.Catalog, selected: *wallpaper.EncodedImage, stop_fd: std.posix.fd_t) !bool {
    std.debug.assert(display.allReady());
    try checkStop(source.io, stop_fd);
    const pending = try display.plan(true);
    var candidate = try wallpaper.choose(source, allocator, catalog);
    defer candidate.image.deinit();
    errdefer candidate.encoded.deinit(allocator);
    try display.publish(source, allocator, try wallpaper.imageView(&candidate.image), &.{}, pending, stop_fd);
    selected.deinit(allocator);
    selected.* = candidate.encoded;
    catalog.published = candidate.index;
    return true;
}

test "repeated configure events do not invalidate a background" {
    var display: Display = .{ .ready = true };
    const output = &display.records[0];
    output.* = .{ .id = @fromBackingInt(@intCast(1)), .facts = .{ .pixels = .{ .width = 1920, .height = 1080 }, .logical = .{ .width = 1280, .height = 720 } } };
    output.facts.published = output.facts.geometry();
    for (0..1000) |_| {
        output.configure(1280, 720);
        try std.testing.expectEqual(@as(usize, 0), (try display.plan(false)).count);
    }
    try std.testing.expect(display.allReady());
    output.configure(1920, 1080);
    try std.testing.expectEqual(@as(usize, 1), (try display.plan(false)).count);
}

test "plan retains survivors and rotates all current outputs without recreating roles" {
    var display: Display = .{ .ready = true };
    const facts: outputs.Facts = .{ .pixels = .{ .width = 1920, .height = 1080 }, .logical = .{ .width = 1280, .height = 720 } };
    display.records[0] = .{ .id = @fromBackingInt(@intCast(1)), .facts = facts };
    display.records[0].facts.published = facts.geometry();
    display.records[1] = .{ .id = @fromBackingInt(@intCast(2)), .facts = facts };
    const add = try display.plan(false);
    try std.testing.expectEqual(@as(usize, 1), add.count);
    try std.testing.expect(add.targets[0] == null and add.targets[1] != null);
    try std.testing.expectEqual(@as(usize, 2), (try display.plan(true)).count);
    try display.removeOutput(@fromBackingInt(@intCast(2)));
    try std.testing.expectEqual(@as(usize, 0), (try display.plan(false)).count);
    try display.removeOutput(@fromBackingInt(@intCast(1)));
    try std.testing.expect(!display.allReady());
    try std.testing.expectEqual(@as(usize, 0), (try display.plan(true)).count);
}

test "closed role recovery has a deadline and disappears with its output" {
    var display: Display = .{ .ready = true };
    const output = &display.records[0];
    output.* = .{ .id = @fromBackingInt(@intCast(1)), .facts = .{ .pixels = .{ .width = 1280, .height = 720 } }, .suspended = true };
    try std.testing.expect(!output.mayCreate(10));
    try std.testing.expectEqual(@as(?u64, 5000), display.roleWake(10));
    try std.testing.expect(!output.mayCreate(5009));
    try std.testing.expect(output.mayCreate(5010));
    try std.testing.expect(display.roleWake(5010) == null);
    output.suspended = true;
    try std.testing.expect(!output.mayCreate(6000));
    try display.removeOutput(@fromBackingInt(@intCast(1)));
    try std.testing.expect(display.roleWake(6000) == null);
    try std.testing.expect(!output.mayCreate(12000));
}

test "total output bound refuses a rotation without changing existing geometry" {
    var display: Display = .{ .ready = true };
    const facts: outputs.Facts = .{
        .pixels = .{ .width = 7680, .height = 4320 },
        .logical = .{ .width = 3840, .height = 2160 },
    };
    for (display.records[0..3], 0..) |*output, index| {
        output.* = .{ .id = @fromBackingInt(@intCast(index + 1)), .facts = facts };
        output.facts.published = facts.geometry();
    }
    try std.testing.expectError(error.RoundPixelsTooMany, display.plan(true));
    for (display.records[0..3]) |output| try std.testing.expect(!output.facts.needsBuffer());
}

test "stop readiness takes priority over rotation" {
    var fds: [2]std.posix.fd_t = undefined;
    const result = std.posix.system.socketpair(std.posix.AF.UNIX, std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC, 0, &fds);
    try std.testing.expectEqual(std.posix.E.SUCCESS, std.posix.errno(result));
    defer closeFd(fds[0]);
    defer closeFd(fds[1]);
    const writer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = false } };
    try writer.writeStreamingAll(std.testing.io, &(@as([128]u8, @splat(0))));
    var source: Source = .{ .io = std.testing.io };
    try source.openRotation("wallpaper-stop-priority-test");
    defer source.closeRotation();
    const client = try connectRotationTest("wallpaper-stop-priority-test");
    defer closeFd(client);
    const ready = try waitRotationTest(&source, fds[0], 100);
    try std.testing.expect(ready.stop and !ready.rotate);
}

test "all buffer preparation precedes every commit and failures discard only candidates" {
    const Target = struct {
        created: usize = 0,
        committed: usize = 0,
        discarded: usize = 0,
        fail_at: ?usize = null,
        stop_after: ?usize = null,
        stop: ?std.Io.File = null,
        invalid: bool = false,
        retired: [3]bool = @splat(false),

        fn createBuffer(self: *@This(), _: std.Io, _: *const wallpaper.Cover) !usize {
            if (self.fail_at == self.created) return error.SurfaceBufferFailed;
            self.created += 1;
            if (self.stop_after == self.created)
                try self.stop.?.writeStreamingAll(std.testing.io, &(@as([128]u8, @splat(0))));
            return self.created;
        }
        fn discardBuffer(self: *@This(), buffer: usize) void {
            if (buffer == 0 or buffer > self.created or self.retired[buffer - 1])
                self.invalid = true
            else
                self.retired[buffer - 1] = true;
            self.discarded += 1;
        }
        fn commitBuffer(self: *@This(), _: usize, _: outputs.Geometry, buffer: *?usize) !void {
            if (self.created != 3 or self.discarded != 0 or buffer.* != self.committed + 1)
                self.invalid = true;
            self.committed += 1;
            buffer.* = null;
        }
    };
    var source: Source = .{ .io = std.testing.io };
    var pixel = [_]u32{0xff203040};
    const image = try render.PixelView.init(std.mem.sliceAsBytes(&pixel), .{
        .extent = .{ .width = 1, .height = 1 },
        .stride_bytes = 4,
        .max_bytes = 4,
        .format = .xrgb8888,
    });
    const geometry: outputs.Geometry = .{ .pixels = .{ .width = 2, .height = 2 }, .logical = .{ .width = 2, .height = 2 } };
    var plan: Display.Plan = .{ .count = 3 };
    plan.targets[0] = geometry;
    plan.targets[2] = geometry;
    plan.targets[5] = geometry;
    for (0..3) |failure| {
        var target: Target = .{ .fail_at = failure };
        try std.testing.expectError(error.SurfaceBufferFailed, publishBuffers(usize, &target, &source, std.testing.allocator, image, &.{}, plan, -1));
        try std.testing.expectEqual(failure, target.created);
        try std.testing.expectEqual(failure, target.discarded);
        try std.testing.expectEqual(@as(usize, 0), target.committed);
        try std.testing.expect(!target.invalid);
        target = .{};
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = failure });
        try std.testing.expectError(error.OutOfMemory, publishBuffers(usize, &target, &source, failing.allocator(), image, &.{}, plan, -1));
        try std.testing.expectEqual(failure, target.discarded);
        try std.testing.expectEqual(@as(usize, 0), target.committed);
        try std.testing.expect(!target.invalid);
    }
    const linux = std.os.linux;
    for (1..4) |prepared| {
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(
            &fds,
            .{ .CLOEXEC = true, .NONBLOCK = true },
        )));
        defer closeFd(fds[0]);
        defer closeFd(fds[1]);
        var target: Target = .{
            .stop_after = prepared,
            .stop = .{ .handle = fds[1], .flags = .{ .nonblocking = true } },
        };
        try std.testing.expectError(
            error.Stopped,
            publishBuffers(usize, &target, &source, std.testing.allocator, image, &.{}, plan, fds[0]),
        );
        try std.testing.expectEqual(prepared, target.created);
        try std.testing.expectEqual(prepared, target.discarded);
        try std.testing.expectEqual(@as(usize, 0), target.committed);
        try std.testing.expect(!target.invalid);
        for (target.retired[0..prepared]) |retired| try std.testing.expect(retired);
    }
    var success: Target = .{};
    try publishBuffers(usize, &success, &source, std.testing.allocator, image, &.{}, plan, -1);
    try std.testing.expectEqual(@as(usize, 3), success.committed);
    try std.testing.expectEqual(@as(usize, 0), success.discarded);
    try std.testing.expect(!success.invalid);
}

test "image open rejects paths replaced after catalogue discovery" {
    const io = std.testing.io;
    var fixture = std.testing.tmpDir(.{});
    defer fixture.cleanup();
    const linux = std.os.linux;
    var root_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = root_buf[0..try fixture.dir.realPath(io, &root_buf)];
    try fixture.dir.writeFile(io, .{ .sub_path = "first.png", .data = "fixture" });
    try fixture.dir.writeFile(io, .{ .sub_path = "second.png", .data = "second" });
    var catalog = try discoverCatalog(io, std.testing.allocator, root);
    defer catalog.deinit();
    try std.testing.expectEqual(@as(usize, 2), catalog.paths.items.len);
    const path = catalog.paths.items[1];
    var source: Source = .{ .io = io };

    try fixture.dir.deleteFile(io, "second.png");
    try std.testing.expectEqual(
        linux.E.SUCCESS,
        linux.errno(linux.mknodat(fixture.dir.handle, "second.png", linux.S.IFIFO | 0o600, 0)),
    );
    try std.testing.expectError(error.ImageNotRegularFile, source.open(path));
    try std.testing.expect(source.file == null);
    try fixture.dir.deleteFile(io, "second.png");
    try fixture.dir.symLink(io, "first.png", "second.png", .{});
    try std.testing.expectError(error.ImageNotRegularFile, source.open(path));
    try std.testing.expect(source.file == null);
    try fixture.dir.deleteFile(io, "second.png");
    try fixture.dir.writeFile(io, .{ .sub_path = "second.png", .data = "replacement" });
    try source.open(path);
    defer source.close();
    const stat = try source.stat();
    try std.testing.expectEqual(std.Io.File.Kind.file, stat.kind);
    var data: [11]u8 = undefined;
    try std.testing.expectEqual(data.len, try source.read(&data));
    try std.testing.expectEqualStrings("replacement", &data);

    var failing: Source = .{ .io = std.Io.failing };
    if (failing.open(path)) |_| {
        failing.close();
        return error.ExpectedOpenFailure;
    } else |_| {}
    try std.testing.expect(failing.file == null);
}

test "rotation accepts no pending connection without losing listener ownership" {
    var source: Source = .{ .io = std.testing.io };
    try source.openRotation("rotation-empty-accept-test");
    defer source.closeRotation();
    const listener = source.rotate_listener;
    try std.testing.expect(!try source.receiveRotation());
    try std.testing.expectEqual(listener, source.rotate_listener);
    try std.testing.expectEqual(@as(std.posix.fd_t, -1), source.rotate_client);
    try std.testing.expectError(error.RotationAlreadyOpen, source.openRotation("other"));
    try std.testing.expectEqual(listener, source.rotate_listener);
}

test "rotation receipt requires end of stream after an exact success" {
    const linux = std.os.linux;
    const cases = [_]struct { bytes: []const u8, success: bool }{
        .{ .bytes = "ok\n", .success = true },
        .{ .bytes = "ok\nextra", .success = false },
        .{ .bytes = "ok", .success = false },
        .{ .bytes = "error\n", .success = false },
        .{ .bytes = "", .success = false },
    };
    for (cases) |case| {
        var fds: [2]std.posix.fd_t = undefined;
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(
            std.posix.AF.UNIX,
            std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK,
            0,
            &fds,
        )));
        defer closeFd(fds[0]);
        defer closeFd(fds[1]);
        if (case.bytes.len != 0)
            try std.testing.expectEqual(case.bytes.len, (try sendBytes(fds[1], case.bytes)).?);
        try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.shutdown(fds[1], 1)));
        const now = std.Io.Clock.awake.now(std.testing.io);
        if (case.success) {
            try readReceipt(std.testing.io, fds[0], now);
        } else {
            try std.testing.expectError(error.RotationRejected, readReceipt(std.testing.io, fds[0], now));
        }
    }
}

test "rotation send to retired peer reports failure without signal delivery" {
    const linux = std.os.linux;
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(
        std.posix.AF.UNIX,
        std.posix.SOCK.STREAM | std.posix.SOCK.CLOEXEC | std.posix.SOCK.NONBLOCK,
        0,
        &fds,
    )));
    defer closeFd(fds[0]);
    closeFd(fds[1]);
    try std.testing.expectError(error.RotationSocketWriteFailed, sendBytes(fds[0], "ok\n"));
}

test "wallpaper outputs reject duplicate occurrences and reuse retired slots within their bound" {
    var display: Display = .{};
    const first = try display.reserveOutput(@fromBackingInt(@intCast(1)));
    try std.testing.expectError(error.WaylandOutputDuplicate, display.reserveOutput(@fromBackingInt(@intCast(1))));
    for (2..wallpaper.monitor_capacity + 1) |id| {
        const output = try display.reserveOutput(@fromBackingInt(@intCast(id)));
        try std.testing.expectEqual(@as(?OutputId, @fromBackingInt(@intCast(id))), output.id);
    }
    try std.testing.expectError(error.WaylandOutputCapacityExceeded, display.reserveOutput(@fromBackingInt(@intCast(wallpaper.monitor_capacity + 1))));
    try display.removeOutput(@fromBackingInt(@intCast(1)));
    const replacement = try display.reserveOutput(@fromBackingInt(@intCast(wallpaper.monitor_capacity + 1)));
    try std.testing.expectEqual(first, replacement);
    try std.testing.expectEqual(wallpaper.monitor_capacity, display.count());
    try std.testing.expect(replacement.facts.geometry() == null);
}

test "invalid layer extent retains published pixels until valid configure returns" {
    var output: Output = .{ .id = @fromBackingInt(@intCast(1)), .facts = .{
        .pixels = .{ .width = 1920, .height = 1080 },
    } };
    output.configure(1280, 720);
    output.facts.published = output.facts.geometry();
    const published = output.facts.published.?;
    output.configure(0, 720);
    try std.testing.expect(output.facts.geometry() == null);
    try std.testing.expect(!output.facts.needsBuffer());
    try std.testing.expectEqual(published, output.facts.published.?);
    output.configure(8192, 8193);
    try std.testing.expect(output.facts.geometry() == null);
    try std.testing.expectEqual(published, output.facts.published.?);
    output.configure(1280, 720);
    try std.testing.expect(!output.facts.needsBuffer());
    output.configure(1920, 1080);
    try std.testing.expect(output.facts.needsBuffer());
}

test "ready termination wins before a disconnected service can open a display" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const linux = std.os.linux;
    var fds: [2]std.posix.fd_t = undefined;
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(
        &fds,
        .{ .CLOEXEC = true, .NONBLOCK = true },
    )));
    defer closeFd(fds[0]);
    defer closeFd(fds[1]);
    const writer: std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = true } };
    try writer.writeStreamingAll(io, &(@as([128]u8, @splat(0))));
    var service: Service = .{
        .allocator = allocator,
        .source = .{ .io = io },
        .catalog = .{ .allocator = allocator, .prng = .init(0) },
        .selected = .{ .format = .png, .bytes = &.{} },
        .reconnect_at = std.math.maxInt(u64),
    };
    try std.testing.expectError(error.Stopped, service.advance(fds[0]));
    try std.testing.expect(service.display.connection == null);
    try std.testing.expect(service.rotation_result == null);
}

//! Opt-in private compositor witness; not a portal or an installed command.
const std = @import("std");
const linux = std.os.linux;
const pw = @import("pipewire_source");
const wattle_window = @import("wattle_window");
const Display = wattle_window.Window.Display;

fn drive(d: *Display, until: u64) !void {
    switch (try d.flushSome()) {
        .idle, .blocked, .interrupted, .transferred => {},
    }
    var interest = try d.interest();
    var pending = true;
    defer if (pending) d.cancel(interest) catch |err| std.log.err("capture witness lease: {t}", .{err});
    var fds = [_]linux.pollfd{interest.poll};
    switch (try wattle_window.wait.until(&fds, until)) {
        .timeout => return error.CaptureWitnessTimedOut,
        .interrupted => return,
        .ready => {},
    }
    interest.poll.revents = fds[0].revents;
    pending = false;
    try d.advance(interest);
}

fn deadline() !u64 {
    return (try wattle_window.wait.nowNs()) + 6 * std.time.ns_per_s;
}

fn capture(d: *Display) !void {
    try d.requestCapture();
    const end = try deadline();
    while (d.captureStatus() == .copying) try drive(d, end);
}

fn publishUntilGate(source: *pw, io: std.Io) !void {
    const end = (try wattle_window.wait.nowNs()) + 12 * std.time.ns_per_s;
    var next = try wattle_window.wait.nowNs();
    const stdin = std.Io.File.stdin();
    var ingress = [_]linux.pollfd{.{ .fd = stdin.handle, .events = linux.POLL.IN, .revents = 0 }};
    while (true) {
        try source.advance(10);
        if (try wattle_window.wait.readyNow(&ingress) == .ready) {
            var byte: [1]u8 = undefined;
            if (try stdin.readStreaming(io, &.{&byte}) != 1) return error.ProofGateClosed;
            return;
        }
        const now = try wattle_window.wait.nowNs();
        if (now >= end) return error.ProofGateTimedOut;
        if (now >= next) {
            try source.tick();
            next = now + std.time.ns_per_s / 30;
        }
    }
}

/// Share one explicitly named output in a disposable private PipeWire graph.
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2 or args.len > 3) return error.ExpectedExactOutputName;
    const fixture = args.len == 3 and std.mem.eql(u8, args[2], "cursor-fixture");
    if (args.len == 3 and !fixture) return error.ExpectedExactOutputName;
    const runtime = init.environ_map.get("XDG_RUNTIME_DIR") orelse return error.PrivateRuntimeRequired;
    if (!std.mem.startsWith(u8, std.fs.path.basename(std.fs.path.dirname(runtime) orelse ""), "wayspot-pw-proof.") or
        !std.mem.eql(u8, init.environ_map.get("PIPEWIRE_RUNTIME_DIR") orelse "", runtime) or
        init.environ_map.get("WAYLAND_SOCKET") != null or init.environ_map.get("PIPEWIRE_REMOTE") != null)
        return error.PrivateRuntimeRequired;
    var domain = wattle_window.Domain.init(1);
    defer domain.deinit() catch |err| std.log.err("capture witness domain: {t}", .{err});
    const display = try Display.open(init.gpa, &domain, init.environ_map, .{
        .surfaces = 1,
        .buffers_per_surface = 1,
        .max_side = 4096,
        .max_buffer_bytes = 40 * 1024 * 1024,
        .mapped_bytes = 40 * 1024 * 1024,
        .output_capture = true,
    });
    defer display.destroy() catch |err| std.log.err("capture witness display: {t}", .{err});
    const end = try deadline();
    while (!display.ready()) try drive(display, end);
    var chosen: ?wattle_window.Window.OutputId = null;
    for (display.outputSnapshot()) |slot| if (slot) |info| {
        if (std.mem.eql(u8, info.name, args[1])) {
            if (chosen != null) return error.AmbiguousOutput;
            chosen = info.id;
        }
    };
    try display.beginCapture(chosen orelse return error.OutputNotFound, !fixture);
    while (display.captureStatus() == .constraints) try drive(display, end);
    try capture(display);
    const first = display.capturedPixels() orelse return error.CaptureUnavailable;
    if (first.transform != .normal) return error.CaptureTransformUnsupported;
    var source: pw = undefined;
    try source.openMode(init.gpa, "wayspot-private-monitor-proof", .{ .width = first.extent.width, .height = first.extent.height }, fixture);
    defer source.close();
    try source.offer(first.bytes, first.stride, first.presentation_ns);
    const ready_by = try deadline();
    while (source.node() == null or source.serial() == null) {
        if (try wattle_window.wait.nowNs() >= ready_by) return error.PipeWireNodeUnavailable;
        try source.advance(10);
    }
    var receipt: [96]u8 = undefined;
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.fmt.bufPrint(&receipt, "{{\"node\":{d},\"serial\":{d},\"width\":{d},\"height\":{d}}}\n", .{ source.node().?, source.serial().?, first.extent.width, first.extent.height }));
    if (fixture) {
        // Test-only known pixels and coordinates through the real producer.
        // The raster is the actual clean output. This separate fixture does
        // not claim to move a Snowman pointer or authorize any capture.
        const bitmap = [_]u8{
            0,  0,  0,   0,   16, 32, 64, 128,
            19, 37, 101, 255, 4,  8,  16, 32,
        };
        const image: @FieldType(pw.CursorUpdate, "bitmap") = .{ .extent = .{ .width = 2, .height = 2 }, .bytes = &bitmap, .stride = 8 };
        try source.offerCursor(.{ .sequence = 1, .position = .{ -3, 19 }, .hotspot = .{ 1, 1 }, .bitmap = image });
        try publishUntilGate(&source, init.io);
        try source.offerCursor(.{ .sequence = 2, .position = .{ 97, 61 }, .hotspot = .{ 1, 1 }, .bitmap = image });
        try publishUntilGate(&source, init.io);
        try source.offerCursor(.{ .sequence = 3, .position = .{ 0, 0 }, .hotspot = .{ 0, 0 } });
        try publishUntilGate(&source, init.io);
        try source.offerCursor(.{ .sequence = 4, .position = .{ 7, 11 }, .hotspot = .{ 1, 1 }, .bitmap = image });
        try publishUntilGate(&source, init.io);
        try display.endCapture();
        return;
    }
    try publishUntilGate(&source, init.io);
    try capture(display);
    const next = display.capturedPixels() orelse return error.CaptureUnavailable;
    if (next.transform != .normal or !std.meta.eql(next.extent, first.extent)) return error.CaptureExtentChanged;
    try source.offer(next.bytes, next.stride, next.presentation_ns);
    try publishUntilGate(&source, init.io);
    try display.endCapture();
}

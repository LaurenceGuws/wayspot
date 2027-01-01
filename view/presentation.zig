//! Paints an authored shell frame and records hit geometry from that same pass.
//! This owner has no surface, input dispatch, Lua VM or service lifecycle.
const std = @import("std");
const render = @import("wattle_render");
const ui = @import("wattle_ui");
const visual = @import("wattle_text_visual");
const grapheme = @import("wattle_unicode");
const mono_font = @embedFile("fonts/JetBrainsMonoNL-Regular.ttf");
const View = @import("view.zig");

/// One paint and hit owner over the caller's exact typed action and asset schema.
pub fn Renderer(comptime Action: type, comptime Image: type) type {
    return struct {
        const Self = @This();
        const Node = View.Node(Action, Image);

        allocator: std.mem.Allocator,
        renderer: *render.Renderer,
        painters: [@typeInfo(View.Font).@"enum".field_names.len]?*ui.Painter = @splat(null),
        scale: u32 = 0,
        field_cache: ?*EditableLineCache = null,
        field_scroll: f32 = 0,
        field_start: ?usize = null,
        single_scroll: f32 = 0,
        staged: Hits = .{},
        painted: Hits = .{},

        /// Optional alpha-buffer finish, shared by layers and popups.
        pub const FrameStyle = struct {
            radius: u32,
            corner_style: render.CornerStyle,
            border: ?View.Border,
        };

        /// Borrowed physical buffer and its logical geometry; no Window owner required.
        pub const Frame = struct {
            target: render.Target,
            logical: render.Extent,
            scale: u32,

            /// Convert a native-endian pixel lease into a checked render target.
            pub fn init(pixels: []u32, logical: render.Extent, physical: render.Extent, stride: usize, scale: u32) !Frame {
                const bytes = std.mem.sliceAsBytes(pixels);
                return .{
                    .target = try render.Target.init(bytes, .{ .width_px = physical.width, .height_px = physical.height, .stride_bytes = stride, .max_bytes = bytes.len }),
                    .logical = logical,
                    .scale = scale,
                };
            }
        };

        /// One borrowed node's native content, projected by the service owner.
        pub const NodeInput = struct {
            pixels: ?Pixels = null,
            mask: ?render.PixelView = null,
            expanded: bool = false,
            field: union(enum) { none, unavailable, editable: Field } = .none,
        };

        /// Exact field bytes, edit revision and scroll policy for one paint occurrence.
        pub const Field = struct {
            bytes: []const u8,
            caret_byte: ?u32 = null,
            selection: ?[2]u32 = null,
            selected_break: bool = false,
            placeholder: []const u8 = "",
            revision: u64,
            mode: union(enum) { single, multiline: ?usize },
        };

        /// Borrowed inputs for one paint; the caller retains all native content.
        pub const Scene = struct {
            frame_style: ?FrameStyle = null,
            transparent: bool = false,
            monospace_font: ?[]const u8 = null,
            view: *const View.Frame(Action, Image),
            input: []const NodeInput = &.{},
            popup_gutter: ?PopupGutter = null,
            pointer: ?[2]f64 = null,
        };

        /// Publish hit geometry only after Wattle accepts the buffer commit.
        pub fn present(self: *Self) void {
            self.painted = self.staged;
        }

        /// Convert a pointer occurrence into a boundary for the caller's checked revision.
        pub fn textOffset(self: *Self, hit: Hit, bytes: []const u8, x: f64) ?u32 {
            const field = hit.field orelse return null;
            if (field.scale != self.scale) return null;
            const painter = self.painters[@backingInt(field.font)] orelse return null;
            const cache = self.field_cache orelse return null;
            // zig-audit: acknowledge discard
            // reason: Hit testing uses the exact source line prepared in this cache.
            _ = cache.prepare(painter, bytes) catch return null;
            const scale = @as(f32, @floatFromInt(field.scale)) / 120;
            const position = @as(f32, @floatCast(x - @as(f64, @floatFromInt(hit.bounds.x)))) - field.origin;
            return (cache.hit(position * scale) catch return null).byte;
        }

        const EditableLineCache = ui.field_line.Cache(View.text_capacity);
        const FieldHit = struct { revision: u64, origin: f32, font: View.Font, scale: u32 };
        /// Action and logical bounds recorded by the same frame paint.
        pub const Hit = struct {
            bounds: render.Rect,
            target: Action,
            field: ?FieldHit = null,
            secondary_id: ?u32 = null,
            semantic: ?ui.semantics.Control = null,

            /// Consume a press exactly once. A release must match its painted
            /// action, geometry and editable-field revision, not just its target.
            pub fn release(pressed: *?Hit, current: ?Hit) ?Hit {
                const prior = pressed.* orelse return null;
                pressed.* = null;
                const hit = current orelse return null;
                return if (std.meta.eql(prior, hit)) hit else null;
            }
        };
        /// Use half-open logical bounds for hover and pointer delivery.
        pub fn hitContains(b: render.Rect, x: f64, y: f64) bool {
            return x >= @as(f64, @floatFromInt(b.x)) and x < @as(f64, @floatFromInt(@as(i64, b.x) + b.width)) and
                y >= @as(f64, @floatFromInt(b.y)) and y < @as(f64, @floatFromInt(@as(i64, b.y) + b.height));
        }

        /// Bounded hit occurrences in authored paint order.
        pub const Hits = struct {
            items: [View.max_nodes]Hit = undefined,
            count: usize = 0,

            /// Return the first painted occurrence containing the pointer.
            pub fn hitAt(self: *const Hits, x: f64, y: f64) ?Hit {
                for (self.items[0..self.count]) |hit| {
                    if (hitContains(hit.bounds, x, y)) return hit;
                }
                return null;
            }

            /// Return the action at the logical pointer position.
            pub fn at(self: *const Hits, x: f64, y: f64) ?Action {
                return if (self.hitAt(x, y)) |hit| hit.target else null;
            }

            /// Check that the painted frame admitted this exact action.
            pub fn contains(self: *const Hits, target: Action) bool {
                for (self.items[0..self.count]) |hit| if (std.meta.eql(target, hit.target)) return true;
                return false;
            }

            /// Record another occurrence if the hit table has room.
            pub fn append(self: *Hits, hit: Hit) void {
                if (self.count == self.items.len) return;
                self.items[self.count] = hit;
                self.count += 1;
            }
        };

        /// XDG popups must touch their parent. Keep that relation on the
        /// surface and exclude the transparent visual gutter from the input region.
        pub const PopupGutter = struct {
            edge: View.Edge,
            size: u8,

            /// Extend the role size to include the transparent gutter.
            pub fn surface(self: PopupGutter, width: u32, height: u32) render.Extent {
                return switch (self.edge) {
                    .top, .bottom => .{ .width = width, .height = height + self.size },
                    .left, .right => .{ .width = width + self.size, .height = height },
                };
            }

            /// Return the interactive body inside the configured surface.
            pub fn content(self: PopupGutter, extent: render.Extent) render.Rect {
                return switch (self.edge) {
                    .top => .{ .x = 0, .y = self.size, .width = extent.width, .height = extent.height -| self.size },
                    .bottom => .{ .x = 0, .y = 0, .width = extent.width, .height = extent.height -| self.size },
                    .left => .{ .x = self.size, .y = 0, .width = extent.width -| self.size, .height = extent.height },
                    .right => .{ .x = 0, .y = 0, .width = extent.width -| self.size, .height = extent.height },
                };
            }

            fn finish(frame: Frame, body: render.Rect, mark_opaque: bool) void {
                const target = frame.target;
                const width = target.width_px;
                const left: usize = @intCast(body.x);
                const top: usize = @intCast(body.y);
                const right = left + body.width;
                const bottom = top + body.height;
                for (0..target.height_px) |row| {
                    const bytes = target.pixels[row * target.stride_bytes ..][0 .. @as(usize, width) * 4];
                    if (row < top or row >= bottom) {
                        @memset(bytes, 0);
                    } else {
                        @memset(bytes[0 .. left * 4], 0);
                        if (mark_opaque) markOpaquePixels(bytes[left * 4 .. right * 4]);
                        @memset(bytes[right * 4 ..], 0);
                    }
                }
            }
        };

        // Native-endian XRGB/ARGB: retain all color bytes and replace alpha only.
        fn markOpaquePixels(bytes: []u8) void {
            const alpha: usize = if (@import("builtin").cpu.arch.endian() == .little) 3 else 0;
            for (0..bytes.len / 4) |i| bytes[i * 4 + alpha] = 255;
        }

        /// Drop shaped editable text and its retained scroll origin.
        pub fn clearFieldCache(self: *Self) void {
            if (self.field_cache) |cache| {
                std.crypto.secureZero(u8, std.mem.asBytes(cache));
                self.allocator.destroy(cache);
                for (self.painters) |slot| if (slot) |painter| painter.releaseVisualScratch();
                self.field_cache = null;
            }
            self.field_scroll = 0;
            self.field_start = null;
        }

        fn editableCache(self: *Self) !*EditableLineCache {
            if (self.field_cache) |cache| return cache;
            const cache = try self.allocator.create(EditableLineCache);
            errdefer self.allocator.destroy(cache);
            try cache.init();
            self.field_cache = cache;
            return cache;
        }

        /// Discard scale- or font-specific painters and field geometry.
        pub fn resetPainters(self: *Self) void {
            self.clearFieldCache();
            for (&self.painters) |*slot| {
                if (slot.*) |painter| painter.deinit();
                slot.* = null;
            }
        }

        fn rgb(value: u32) render.Rgb {
            return .{ .red = @truncate(value >> 16), .green = @truncate(value >> 8), .blue = @truncate(value) };
        }

        /// Borrowed RGBA pixels for the duration of the render pass.
        pub const Pixels = struct { bytes: []const u8, width: u32, height: u32 };

        fn drawIcon(canvas: render.Canvas, content: render.Rect, icon: Pixels) !void {
            const source = try render.PixelView.init(icon.bytes, .{
                .extent = .{ .width = icon.width, .height = icon.height },
                .stride_bytes = @as(usize, icon.width) * 4,
                .max_bytes = icon.bytes.len,
                .format = .rgba8,
            });
            const box_width: f64 = @floatFromInt(content.width);
            const box_height: f64 = @floatFromInt(content.height);
            const image_width: f64 = @floatFromInt(icon.width);
            const image_height: f64 = @floatFromInt(icon.height);
            const scale = @min(box_width / image_width, box_height / image_height);
            const width = image_width * scale;
            const height = image_height * scale;
            try canvas.drawImage(source, .{
                .destination = .{ .x = (box_width - width) / 2, .y = (box_height - height) / 2, .width = width, .height = height },
                .filter = .linear,
            });
        }

        const ellipsis = "…";

        fn ellipsize(painter: *ui.Painter, text: []const u8, available: f32, out: []u8) ![]const u8 {
            if (try painter.width(text) <= available) return text;
            if (try painter.width(ellipsis) > available) return "";
            var ends: [View.text_capacity]usize = undefined;
            var count: usize = 0;
            var clusters = try grapheme.Iterator.init(text);
            while (clusters.next()) |cluster| {
                if (cluster.end >= text.len) break;
                ends[count] = cluster.end;
                count += 1;
            }
            // Bound shaping work even for unbroken captions. Measure the candidate
            // with the suffix included: joining/kerning can change when it is appended.
            var left: usize = 0;
            var right = count;
            while (left < right) {
                const mid = left + (right - left + 1) / 2;
                const end = ends[mid - 1];
                @memcpy(out[0..end], text[0..end]);
                @memcpy(out[end..][0..ellipsis.len], ellipsis);
                if (try painter.width(out[0 .. end + ellipsis.len]) <= available) left = mid else right = mid - 1;
            }
            const end = if (left == 0) 0 else ends[left - 1];
            @memcpy(out[0..end], text[0..end]);
            @memcpy(out[end..][0..ellipsis.len], ellipsis);
            return out[0 .. end + ellipsis.len];
        }

        fn paintEditableLine(panel: *Self, inner: render.Canvas, painter: *ui.Painter, line: Field, node: Node, y: f32, scroll: *f32) !?f32 {
            const cache = try panel.editableCache();
            const prepared = cache.prepare(painter, line.bytes) catch |err| {
                if (!ui.field_line.isLayoutRefusal(err)) return err;
                // Unsupported visual layout remains display-only; don't guess a click offset.
                try painter.drawPixelAligned(inner, line.bytes, rgb(node.color), 0, y);
                return null;
            };
            const width: f32 = @floatFromInt(inner.bounds.width);
            const height: f32 = @floatFromInt(inner.bounds.height);
            var origin: f32 = 0;
            var caret_x: ?f32 = null;
            if (line.caret_byte) |at| {
                const stop = try prepared.caret(try cache.displayOffset(at), .downstream);
                const caret = painter.logicalPosition(stop.x);
                scroll.* = ui.field_line.reveal(painter.logicalPosition(try prepared.width()), caret, @max(0, width - 1), scroll.*);
                origin = -scroll.*;
                caret_x = @min(@max(0, width - 1), caret + origin);
            }
            const line_height = @min(height - y, painter.lineHeight());
            const selection_fill = rgb(node.selection_fill orelse 0x344d72);
            if (line.selection) |span| {
                // Wattle resolves potentially disjoint visual spans from the shaped
                // line, not from logical byte widths or the click target.
                var intervals: [View.text_capacity]visual.Interval = undefined;
                for (try prepared.selection(try cache.displayOffset(span[0]), try cache.displayOffset(span[1]), &intervals)) |piece| {
                    const left = painter.logicalPosition(piece.left);
                    const right = painter.logicalPosition(piece.right);
                    try inner.fillFractionalRect(.{ .x = origin + left, .y = y, .width = right - left, .height = line_height }, selection_fill);
                }
            }
            if (line.selected_break) {
                const advance = painter.logicalPosition(try prepared.width());
                try inner.fillFractionalRect(.{ .x = origin + advance, .y = y, .width = try painter.width(" "), .height = line_height }, selection_fill);
            }
            if (line.bytes.len == 0 and line.placeholder.len != 0) {
                const inset: f32 = if (caret_x != null) 3 else 0;
                try painter.drawPixelAligned(inner, line.placeholder, rgb(node.color), inset, y);
            } else try painter.drawVisualPixelAligned(inner, prepared, rgb(node.color), origin, y);
            if (caret_x) |x| {
                try inner.fillFractionalRect(.{ .x = x, .y = y, .width = 1, .height = line_height }, rgb(0x82beff));
            }
            return origin;
        }

        fn labelPainter(self: *Self, font: View.Font, monospace_font: ?[]const u8) !*ui.Painter {
            const slot = &self.painters[@backingInt(font)];
            if (slot.* == null) {
                const scale = @as(f32, @floatFromInt(self.scale)) / 120;
                const monospace = font == .monospace;
                const path = if (monospace) monospace_font else null;
                if (path) |file| {
                    slot.* = ui.Painter.initPath(self.allocator, self.renderer, .{
                        .font_size = 14,
                        .scale = scale,
                        .primary = file,
                    }) catch |err| blk: {
                        std.log.warn("shell monospace font unavailable; using bundled face: {t}", .{err});
                        break :blk null;
                    };
                }
                if (slot.* == null) slot.* = try ui.Painter.init(self.allocator, self.renderer, .{
                    .font_size = 14,
                    .scale = scale,
                    .primary = if (monospace) mono_font else null,
                });
            }
            return slot.*.?;
        }

        /// Measure a passive label using the same font and density as shell paint.
        pub fn labelWidth(self: *Self, scale: u32, bytes: []const u8) !f32 {
            if (self.scale != scale) {
                self.resetPainters();
                self.scale = scale;
            }
            return (try self.labelPainter(.ui, null)).width(bytes);
        }

        /// Draw the authored frame and stage matching hits; the caller admits them on presentation.
        pub fn paint(self: *Self, scene: Scene, frame: Frame) !void {
            if (self.scale != frame.scale) {
                self.resetPainters();
                self.scale = frame.scale;
            }
            const target = frame.target;
            const logical = frame.logical;
            try target.validate();
            if (scene.input.len != 0 and scene.input.len != scene.view.count) return error.PaintInputCount;
            // An alpha surface owns the whole configured viewport, including the
            // last fractional-scale pixel. This also covers square bordered layers.
            const finish_frame = scene.frame_style != null;
            const viewport: render.Viewport = if (finish_frame or scene.transparent or scene.popup_gutter != null) .{
                .logical = logical,
                .physical = .{ .x = 0, .y = 0, .width = target.width_px, .height = target.height_px },
            } else try render.Viewport.fit(target, logical);
            var backing_rects: [View.max_nodes]render.Rect = undefined;
            var opaque_count: usize = 0;
            const physical: render.Extent = .{ .width = target.width_px, .height = target.height_px };
            const transparent_geometry = if (scene.transparent) try render.Geometry.root(physical, viewport) else null;
            if (scene.transparent) @memset(target.pixels, 0);
            const pass = try self.renderer.begin(target, viewport);
            var painting = true;
            errdefer if (painting) pass.abort() catch |err| std.log.warn("layer paint retirement: {t}", .{err});
            if (!scene.transparent) try pass.clear(rgb(0x10131e));
            const canvas = try pass.canvas();
            self.staged.count = 0;
            const content_rect = if (scene.popup_gutter) |gutter| gutter.content(frame.logical) else render.Rect{
                .x = 0,
                .y = 0,
                .width = frame.logical.width,
                .height = frame.logical.height,
            };
            for (scene.view.nodes[0..scene.view.count], 0..) |node, index| {
                const input = if (scene.input.len == 0) NodeInput{} else scene.input[index];
                if (node.x + node.width > content_rect.width or node.y + node.height > content_rect.height) continue;
                const rect: render.Rect = .{
                    .x = content_rect.x + @as(i32, @intCast(node.x)),
                    .y = content_rect.y + @as(i32, @intCast(node.y)),
                    .width = node.width,
                    .height = node.height,
                };
                const child = try canvas.child(rect);
                const hovered = node.action != null and if (scene.pointer) |at| hitContains(rect, at[0], at[1]) else false;
                const background = if (input.expanded) node.expanded_fill orelse node.fill else if (hovered) node.hover orelse node.fill else node.fill;
                if (transparent_geometry) |geometry| {
                    // The CPU painter writes XRGB. Record opaque backing from the same
                    // rectangles instead of treating any RGB value as a transparency key.
                    const area = (try geometry.project(physical, render.FractionalRect.fromRect(rect))) orelse continue;
                    if (background != null and node.radius == 0 and node.fill_opacity == 255) {
                        std.debug.assert(opaque_count < backing_rects.len);
                        backing_rects[opaque_count] = area;
                        opaque_count += 1;
                    } else if (background != null or node.len != 0 or node.image != null or node.action != null) {
                        for (backing_rects[0..opaque_count]) |backing| {
                            if (area.x >= backing.x and area.y >= backing.y and
                                @as(i64, area.x) + area.width <= @as(i64, backing.x) + backing.width and
                                @as(i64, area.y) + area.height <= @as(i64, backing.y) + backing.height) break;
                        } else return error.TransparentContentNeedsBacking;
                    }
                }
                if (background) |fill| try child.roundedRect(
                    render.FractionalRect.fromRect(.{ .x = 0, .y = 0, .width = node.width, .height = node.height }),
                    .{ .radius = @floatFromInt(@min(node.radius, @min(node.width, node.height) / 2)), .corner_style = node.corner_style, .color = rgb(fill), .opacity = node.fill_opacity },
                );
                const content: render.Rect = if (node.padding) |pad| .{
                    .x = @intCast(pad[3]),
                    .y = @intCast(pad[0]),
                    .width = node.width - pad[3] - pad[1],
                    .height = node.height - pad[0] - pad[2],
                } else .{ .x = 0, .y = 0, .width = node.width, .height = node.height };
                // The inner canvas clips content, not the background or painted hit area.
                const field = input.field != .none;
                const inner = if (node.padding != null and (node.image != null or node.len != 0 or field)) try child.child(content) else child;
                if (node.image != null) {
                    if (input.mask) |mask| {
                        const side = @min(content.width, content.height);
                        try inner.drawMask(mask, .{
                            .destination = render.FractionalRect.fromRect(.{
                                .x = @intCast((content.width - side) / 2),
                                .y = @intCast((content.height - side) / 2),
                                .width = side,
                                .height = side,
                            }),
                            .filter = .linear,
                        }, rgb(node.color));
                    } else if (input.pixels) |source| try drawIcon(inner, content, source);
                }
                if (node.len > 0 or field) {
                    var label: []const u8 = node.bytes[0..node.len];
                    const painter = try self.labelPainter(node.font, scene.monospace_font);
                    const legacy_inset: f32 = if (node.padding == null) 4 else 0;
                    const width: f32 = @floatFromInt(content.width);
                    const height: f32 = @floatFromInt(content.height);
                    const y = @max(0, (height - painter.lineHeight()) / 2);
                    if (field) {
                        const editable = switch (input.field) {
                            .editable => |value| value,
                            else => continue,
                        };
                        const single = editable.mode == .single;
                        if (!single and editable.caret_byte != null) {
                            const start = editable.mode.multiline;
                            if (self.field_start != start) self.field_scroll = 0;
                            self.field_start = start;
                        }
                        const scroll = if (single) &self.single_scroll else &self.field_scroll;
                        if (try paintEditableLine(self, inner, painter, editable, node, y, scroll)) |origin| {
                            const action = node.action orelse return error.PaintFieldAction;
                            self.staged.append(.{
                                .bounds = if (single) rect else inner.bounds,
                                .target = action,
                                .field = .{ .revision = editable.revision, .origin = origin + (if (single) @as(f32, @floatFromInt(inner.bounds.x - rect.x)) else 0), .font = node.font, .scale = self.scale },
                            });
                        }
                        continue;
                    }
                    var shortened: [View.text_capacity + ellipsis.len]u8 = undefined;
                    if (node.overflow == .ellipsis)
                        label = try ellipsize(painter, label, width - 2 * legacy_inset, &shortened);
                    const x: f32 = switch (node.text_align) {
                        .left => legacy_inset,
                        .center => @max(legacy_inset, (width - try painter.width(label)) / 2),
                        .right => @max(legacy_inset, width - try painter.width(label) - legacy_inset),
                    };
                    try painter.drawPixelAligned(inner, label, rgb(node.color), x, y);
                }
                if (node.action) |intent| self.staged.append(.{ .bounds = rect, .target = intent, .secondary_id = node.secondary_id, .semantic = node.semantic });
            }
            try pass.end();
            painting = false;
            if (scene.transparent) {
                for (backing_rects[0..opaque_count]) |area| {
                    const left: usize = @intCast(area.x);
                    const top: usize = @intCast(area.y);
                    for (top..top + area.height) |y| {
                        markOpaquePixels(target.pixels[y * target.stride_bytes + left * 4 ..][0 .. @as(usize, area.width) * 4]);
                    }
                }
            }
            const body_viewport: render.Viewport = if (scene.popup_gutter != null) blk: {
                const extent: render.Extent = .{ .width = target.width_px, .height = target.height_px };
                const geometry = try render.Geometry.root(extent, viewport);
                const body = (try geometry.project(extent, render.FractionalRect.fromRect(content_rect))) orelse return error.InvalidGeometry;
                PopupGutter.finish(frame, body, !finish_frame);
                break :blk .{ .logical = .{ .width = content_rect.width, .height = content_rect.height }, .physical = body };
            } else viewport;
            if (scene.frame_style) |style| try target.finishRoundedRegion(body_viewport, @floatFromInt(style.radius), style.corner_style, if (style.border) |border|
                .{ .width = @floatFromInt(border.width), .color = rgb(border.color) }
            else
                null);
        }
    };
}

const TestAction = union(enum) { focus: struct { kind: enum { workspace }, id: u64 }, search_caret, clipboard_caret: u64, submit };
const TestPresentation = Renderer(TestAction, void);

test "painted task targets include only their actual logical geometry" {
    var hits: TestPresentation.Hits = .{};
    hits.append(.{ .bounds = .{ .x = 10, .y = 4, .width = 16, .height = 10 }, .target = .{ .focus = .{ .kind = .workspace, .id = 4 } } });
    try std.testing.expectEqual(@as(?TestAction, .{ .focus = .{ .kind = .workspace, .id = 4 } }), hits.at(10, 4));
    try std.testing.expect(hits.at(26, 4) == null and hits.at(12, 14) == null);
}

test "release consumes only the matching painted hit" {
    const t = std.testing;
    const Hit = TestPresentation.Hit;
    const first: Hit = .{ .bounds = .{ .x = 10, .y = 4, .width = 16, .height = 10 }, .target = .search_caret, .field = .{ .revision = 11, .origin = 4, .font = .ui, .scale = 120 } };
    var pressed: ?Hit = first;
    try t.expectEqual(@as(?Hit, first), Hit.release(&pressed, first));
    try t.expect(pressed == null and Hit.release(&pressed, first) == null);
    var moved = first;
    moved.bounds.x += 1;
    var changed = first;
    changed.field.?.revision += 1;
    var different = first;
    different.target = .submit;
    for ([_]?Hit{ null, moved, changed, different }) |hit| {
        pressed = first;
        try t.expect(Hit.release(&pressed, hit) == null);
        try t.expect(pressed == null and Hit.release(&pressed, first) == null);
    }
}

test "the preview face advances one cell for letters, whitespace and punctuation" {
    const t = std.testing;
    const renderer = try render.Renderer.init(t.allocator, .{ .limits = .{
        .max_textures = 1,
        .max_texture_bytes = 8192,
        .max_total_texture_bytes = 8192,
    } });
    defer renderer.deinit();
    for ([_]f32{ 1, 1.5 }) |scale| {
        const painter = try ui.Painter.init(t.allocator, renderer, .{ .font_size = 14, .scale = scale, .primary = mono_font });
        defer painter.deinit();
        const cell = try painter.width("0");
        try t.expect(cell > 0);
        for ([_][]const u8{ "i", "W", " ", "+", "-", ">", "=", "[", "]", "(", ")", "{", "}" }) |glyph| {
            try t.expectApproxEqAbs(cell, try painter.width(glyph), 0.0001);
        }
        try t.expectApproxEqAbs(cell * 8, try painter.width("-> == []"), 0.0001);
    }
}

test "ellipsis is shaped as part of a fitting prefix and never splits a grapheme" {
    const t = std.testing;
    const renderer = try render.Renderer.init(t.allocator, .{ .limits = .{
        .max_textures = 1,
        .max_texture_bytes = 8192,
        .max_total_texture_bytes = 8192,
    } });
    defer renderer.deinit();
    for ([_]f32{ 1, 1.5 }) |scale| {
        const painter = try ui.Painter.init(t.allocator, renderer, .{ .font_size = 14, .scale = scale });
        defer painter.deinit();
        var scratch: [View.text_capacity + TestPresentation.ellipsis.len]u8 = undefined;
        const cluster = "e\u{301}";
        const sample = cluster ++ "WWWWW";
        const budget = try painter.width(cluster ++ TestPresentation.ellipsis);
        try t.expectEqualStrings(cluster ++ TestPresentation.ellipsis, try TestPresentation.ellipsize(painter, sample, budget, &scratch));
        try t.expectEqualStrings("", try TestPresentation.ellipsize(painter, sample, 0, &scratch));
        try t.expectEqualStrings(sample, try TestPresentation.ellipsize(painter, sample, try painter.width(sample), &scratch));
    }
}

test "fractional popup paint stages hits without changing the presented frame" {
    const t = std.testing;
    const renderer = try render.Renderer.init(t.allocator, .{ .limits = .{
        .max_textures = 1,
        .max_texture_bytes = 8192,
        .max_total_texture_bytes = 8192,
    } });
    defer renderer.deinit();
    var presentation: TestPresentation = .{ .allocator = t.allocator, .renderer = renderer };
    defer presentation.resetPainters();
    var view: View.Frame(TestAction, void) = .{ .count = 1 };
    view.nodes[0] = .{ .x = 2, .y = 2, .width = 4, .height = 4, .fill = 0xff0000, .action = .{ .focus = .{ .kind = .workspace, .id = 1 } } };
    var pixels: [18 * 18]u32 = undefined;
    const frame = try TestPresentation.Frame.init(&pixels, .{ .width = 12, .height = 12 }, .{ .width = 18, .height = 18 }, 18 * 4, 180);
    const scene: TestPresentation.Scene = .{
        .view = &view,
        .popup_gutter = .{ .edge = .top, .size = 2 },
        .pointer = null,
    };
    // The button fill spans logical [2,6) x [4,8); the gutter is transparent.
    try presentation.paint(scene, frame);
    try t.expectEqual(@as(u32, 0), pixels[18 + 4]);
    try t.expectEqual(@as(u32, 0xffff0000), pixels[7 * 18 + 4]);
    try t.expectEqual(@as(?TestAction, null), presentation.painted.at(2, 4));
    presentation.present();
    try t.expectEqual(view.nodes[0].action, presentation.painted.at(2, 4));
    try t.expect(presentation.painted.at(2, 3) == null and presentation.painted.at(6, 4) == null);

    view.nodes[0].x = 7;
    try presentation.paint(scene, frame);
    try t.expectEqual(view.nodes[0].action, presentation.painted.at(2, 4));
    try t.expectEqual(@as(?TestAction, null), presentation.painted.at(7, 4));
    presentation.present();
    try t.expect(presentation.painted.at(2, 4) == null);
    try t.expectEqual(view.nodes[0].action, presentation.painted.at(7, 4));
}

test "borrowed field revision and inner geometry are committed together" {
    const t = std.testing;
    const renderer = try render.Renderer.init(t.allocator, .{ .limits = .{
        .max_textures = 64,
        .max_texture_bytes = 4 * 1024 * 1024,
        .max_total_texture_bytes = 16 * 1024 * 1024,
    } });
    defer renderer.deinit();
    var presentation: TestPresentation = .{ .allocator = t.allocator, .renderer = renderer };
    defer presentation.resetPainters();
    var view: View.Frame(TestAction, void) = .{ .count = 2 };
    view.nodes[0] = .{ .x = 2, .y = 2, .width = 60, .height = 24, .padding = .{ 0, 4, 0, 4 }, .action = .search_caret };
    view.nodes[1] = .{ .x = 2, .y = 28, .width = 60, .height = 24, .padding = .{ 0, 4, 0, 4 }, .action = .{ .clipboard_caret = 3 } };
    var inputs = [_]TestPresentation.NodeInput{
        .{ .field = .{ .editable = .{ .bytes = "abc", .caret_byte = 3, .revision = 11, .mode = .single } } },
        .{ .field = .{ .editable = .{ .bytes = "def", .caret_byte = 3, .revision = 19, .mode = .{ .multiline = 5 } } } },
    };
    var pixels: [64 * 56]u32 = undefined;
    const frame = try TestPresentation.Frame.init(&pixels, .{ .width = 64, .height = 56 }, .{ .width = 64, .height = 56 }, 64 * 4, 120);
    const scene: TestPresentation.Scene = .{ .view = &view, .input = &inputs };
    try presentation.paint(scene, frame);
    try t.expectEqual(@as(usize, 0), presentation.painted.count);
    presentation.present();
    try t.expectEqual(@as(usize, 2), presentation.painted.count);
    const first = presentation.painted.items[0];
    const second = presentation.painted.items[1];
    try t.expectEqual(@as(u64, 11), first.field.?.revision);
    try t.expectEqual(@as(u64, 19), second.field.?.revision);
    try t.expectEqual(@as(i32, 2), first.bounds.x);
    try t.expectEqual(@as(i32, 6), second.bounds.x);
    try t.expectEqual(@as(?u32, 0), presentation.textOffset(first, "abc", 6));
    inputs[0].field = .unavailable;
    inputs[1].field.editable.revision = 20;
    try presentation.paint(scene, frame);
    try t.expectEqual(@as(u64, 19), presentation.painted.items[1].field.?.revision);
    presentation.present();
    try t.expectEqual(@as(usize, 1), presentation.painted.count);
    try t.expectEqual(@as(u64, 20), presentation.painted.items[0].field.?.revision);
}

test "independent authored state reaches the same native paint and typed hit contract" {
    const t = std.testing;
    const Lua = @import("lua_mod");
    const Intent = enum { submit };
    const Authored = View.Frame(Intent, void);
    const Paint = Renderer(Intent, void);
    const Decode = struct {
        /// Admit only the synthetic presentation intent.
        pub fn field(_: *@This(), node: *View.Node(Intent, void), key: []const u8, value: Lua.Value) !void {
            if (!View.eq(key, "action")) return error.UnknownField;
            var fields = try value.table();
            defer fields.deinit();
            while (fields.next()) |entry| {
                if (!View.eq(entry.key.string() orelse return error.ExpectedConfigKey, "kind")) return error.ViewAction;
                if (!View.eq(entry.value.string() orelse return error.ExpectedString, "submit")) return error.ViewAction;
                node.action = .submit;
            }
            if (node.action == null) return error.ViewAction;
        }
        /// No additional service combinations exist for this synthetic role.
        pub fn finish(_: *@This(), _: *View.Node(Intent, void)) !void {}
    };
    var vm: Lua = undefined;
    try vm.initWithLibraries(.{ .source_bytes = 64 * 1024, .callbacks = 4 }, .{
        .base = true,
        .string = true,
        .table = true,
        .math = true,
    });
    defer vm.deinit();
    const authored =
        \\local compiler = viewCompiler(function(node) return node.action end)
        \\local button = compiler.modules["wattle.button"]
        \\local text = compiler.modules["wattle.text"]
        \\local function view(state)
        \\    local node
        \\    if state == "ready" then
        \\        node = button.new({ width=64, height=24, fill=0x123456, text="Ready", action={kind="submit"} })
        \\    else
        \\        node = text.new({ width=64, height=24, fill=0x123456, text=state })
        \\    end
        \\    return { nodes=compiler.compile(node, 64, 24, 64) }
        \\end
    ;
    const renderer = try render.Renderer.init(t.allocator, .{ .limits = .{
        .max_textures = 64,
        .max_texture_bytes = 4 * 1024 * 1024,
        .max_total_texture_bytes = 16 * 1024 * 1024,
    } });
    defer renderer.deinit();
    var painter: Paint = .{ .allocator = t.allocator, .renderer = renderer };
    defer painter.resetPainters();
    var decode: Decode = .{};
    var pixels: [64 * 24]u32 = undefined;
    const frame = try Paint.Frame.init(&pixels, .{ .width = 64, .height = 24 }, .{ .width = 64, .height = 24 }, 64 * 4, 120);
    inline for (.{ "ready", "checking", "failed" }, 0..) |state, index| {
        const result = try vm.run(View.source ++ "\n" ++ authored ++ "\nreturn view('" ++ state ++ "')");
        const decoded = try Authored.read(result, 64, 24, Decode, &decode);
        vm.discardResult();
        try t.expectEqual(@as(usize, 1), decoded.count);
        try painter.paint(.{ .view = &decoded }, frame);
        try t.expectEqual(@as(?Intent, if (index == 1) .submit else null), painter.painted.at(1, 1));
        painter.present();
        try t.expectEqual(@as(?Intent, if (index == 0) .submit else null), painter.painted.at(1, 1));
        try t.expectEqual(@as(u32, 0x123456), pixels[0] & 0xffffff);
        try t.expectEqual(@as(?Intent, null), painter.painted.at(64, 1));
    }
}

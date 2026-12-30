//! Shared authored view compiler and native presentation, independent of roles.
/// Bounded Lua and native geometry.
pub const layout = @import("view.zig");
/// Typed CPU paint and committed hits.
pub const presentation = @import("presentation.zig");

test {
    // zig-audit: acknowledge discard
    // reason: Admit the source package's colocated compiler and painter tests.
    _ = .{ layout, presentation };
}

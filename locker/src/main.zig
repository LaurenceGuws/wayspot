//! Standalone lock application, independent of the Wayspot resident.
/// Start the standalone lock client.
pub const main = @import("client.zig").main;
/// Start the real application from the enclosing command dispatcher.
pub const run = @import("client.zig").run;

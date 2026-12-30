//! One local, user-initiated PAM check. No display, lock, client IPC or
//! automatic attempts. The password stays inside the C authentication owner.
const std = @import("std");

extern fn snow_auth_trial() c_int;
extern "c" fn tcgetpgrp(fd: c_int) c_int;
extern "c" fn getpgrp() c_int;

/// Both attended checks require a local foreground terminal.
pub fn foreground() bool {
    return std.c.isatty(0) == 1 and std.c.isatty(1) == 1 and std.c.isatty(2) == 1 and tcgetpgrp(0) == getpgrp();
}

/// The guarded build step checks both refusals without reaching PAM.
pub fn main(init: std.process.Init) u8 {
    var args = std.process.Args.Iterator.init(init.minimal.args);
    defer args.deinit();
    if (args.next() == null or args.next() != null) {
        std.debug.print("This trial accepts no arguments.\n", .{});
        return 2;
    }
    if (!foreground()) {
        std.debug.print("A foreground terminal is required.\n", .{});
        return 2;
    }
    return switch (snow_auth_trial()) {
        0 => result(0, "PASS  PAM authentication and account check succeeded."),
        1 => result(1, "DENIED  PAM did not approve the transaction. No retry."),
        2 => result(2, "CANCELLED  No PAM attempt was made."),
        else => result(3, "UNAVAILABLE  Check /etc/pam.d/snowman-lock and protected memory requirements."),
    };
}

fn result(status: u8, message: []const u8) u8 {
    std.debug.print("{s}\n", .{message});
    return status;
}

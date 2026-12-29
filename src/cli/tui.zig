const std = @import("std");
const builtin = @import("builtin");

pub const can_pretty_print = switch (builtin.target.os.tag) {
    .ios, .tvos, .watchos => false,
    else => true,
};

/// Whether to show a TUI or a pager on this stdout.
pub fn interactive(io: std.Io, stdout: std.Io.File) !bool {
    if (!can_pretty_print or !try stdout.isTty(io)) return false;

    // On Windows we may write to the console of a shell that didn't give us
    // its input, so a TUI couldn't read keys.
    if (builtin.target.os.tag != .windows) return true;
    return try std.Io.File.stdin().isTty(io);
}

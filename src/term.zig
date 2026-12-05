//! Color and emoji for the lines dksysconf prints. On when the stream is a terminal, or with `--color=always`; never with
//! `--color=never` or when NO_COLOR is set (no color, no emoji, so logs and pipes stay plain text).

const std = @import("std");

pub const Kind = enum { ok, skipped, failed, due, would, issue, quiet };
pub const Stream = enum { out, err };

var on: [2]bool = .{ false, false };

/// `mode` is the value of --color (null: auto); `no_color` is "NO_COLOR is set and not empty".
pub fn setup(io: std.Io, mode: ?[]const u8, no_color: bool) void {
    const m = mode orelse "auto";
    if (std.mem.eql(u8, m, "always")) {
        on = .{ true, true };
    } else if (std.mem.eql(u8, m, "never") or no_color) {
        on = .{ false, false };
    } else {
        on[0] = std.Io.File.stdout().isTty(io) catch false;
        on[1] = std.Io.File.stderr().isTty(io) catch false;
    }
}

/// What goes before a line of this kind (empty when off).
pub fn pre(s: Stream, k: Kind) []const u8 {
    if (!on[@intFromEnum(s)]) return "";
    return switch (k) {
        .ok => "\x1b[32m✅ ",
        .skipped => "\x1b[33m⏭️  ",
        .failed => "\x1b[1;31m❌ ",
        .due => "\x1b[1;33m⚠️  ",
        .would => "\x1b[36m🔧 ",
        .issue => "\x1b[1;31m⛔ ",
        .quiet => "\x1b[2m",
    };
}

/// What ends the line (empty when off).
pub fn post(s: Stream) []const u8 {
    return if (on[@intFromEnum(s)]) "\x1b[0m" else "";
}

test "off by default and with never" {
    on = .{ false, false };
    try std.testing.expectEqualStrings("", pre(.err, .ok));
    try std.testing.expectEqualStrings("", post(.err));
    setup(std.testing.io, "always", true);
    try std.testing.expect(pre(.out, .failed).len > 0);
    setup(std.testing.io, "never", false);
    try std.testing.expectEqualStrings("", pre(.out, .failed));
    setup(std.testing.io, null, true);
    try std.testing.expectEqualStrings("", pre(.err, .ok));
    on = .{ false, false };
}

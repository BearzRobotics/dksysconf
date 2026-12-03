const std = @import("std");
pub const rule = @import("rule.zig");

pub fn main() !void {}

test {
    std.testing.refAllDecls(@This());
}

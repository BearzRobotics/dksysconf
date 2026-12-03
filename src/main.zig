const std = @import("std");
pub const rule = @import("rule.zig");
pub const fsinfo = @import("fsinfo.zig");
pub const order = @import("order.zig");
pub const loader = @import("loader.zig");

pub fn main() !void {}

test {
    std.testing.refAllDecls(@This());
}

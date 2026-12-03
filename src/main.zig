const std = @import("std");
pub const rule = @import("rule.zig");
pub const fsinfo = @import("fsinfo.zig");
pub const order = @import("order.zig");
pub const loader = @import("loader.zig");
pub const glob = @import("glob.zig");
pub const state = @import("state.zig");
pub const runner = @import("runner.zig");

pub fn main() !void {}

test {
    std.testing.refAllDecls(@This());
}

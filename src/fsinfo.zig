// SPDX-License-Identifier: GPL-2.0-or-later
//! File facts std.Io's Stat does not give: owner and group. Linux only (statx
//! through the kernel, so it is the same under static musl).

const std = @import("std");
const linux = std.os.linux;

pub const Kind = enum { file, directory, symlink, other };

pub const Info = struct {
    kind: Kind,
    /// Permission bits only (the low 12 bits of st_mode).
    mode: u16,
    uid: u32,
    gid: u32,
    /// Modification time, nanoseconds since the epoch (an i64 lasts until 2262).
    /// Seconds would miss a change made in the second a task started.
    mtime_ns: i64,
};

pub const Error = error{ NotFound, PathTooLong, Failed };

/// `statx` on an absolute or relative path. A final symlink is not followed
/// unless `follow` is set.
pub fn stat(path: []const u8, follow: bool) Error!Info {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    if (path.len >= buf.len) return error.PathTooLong;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    const z: [*:0]const u8 = @ptrCast(&buf);

    var sx: linux.Statx = undefined;
    const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
    const want: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .GID = true, .MTIME = true };
    const rc = linux.statx(linux.AT.FDCWD, z, flags, want, &sx);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .NOENT, .NOTDIR => return error.NotFound,
        else => return error.Failed,
    }
    const fmt = sx.mode & linux.S.IFMT;
    return .{
        .kind = switch (fmt) {
            linux.S.IFREG => .file,
            linux.S.IFDIR => .directory,
            linux.S.IFLNK => .symlink,
            else => .other,
        },
        .mode = sx.mode & 0o7777,
        .uid = sx.uid,
        .gid = sx.gid,
        .mtime_ns = @as(i64, sx.mtime.sec) * std.time.ns_per_s + sx.mtime.nsec,
    };
}

/// Now, in the same unit and clock as `Info.mtime_ns` (CLOCK_REALTIME).
pub fn nowNs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.REALTIME, &ts);
    return @as(i64, @intCast(ts.sec)) * std.time.ns_per_s + @as(i64, @intCast(ts.nsec));
}

pub fn exists(path: []const u8) bool {
    _ = stat(path, true) catch return false;
    return true;
}

test "stat a directory and a missing path" {
    const i = try stat("/", true);
    try std.testing.expectEqual(Kind.directory, i.kind);
    try std.testing.expectError(error.NotFound, stat("/no/such/dksysconf/path", true));
    try std.testing.expect(exists("/"));
}

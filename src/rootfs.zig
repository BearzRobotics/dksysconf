// SPDX-License-Identifier: GPL-2.0-or-later
//! Opening paths inside a root without leaving it (spec 4.1, DKS-061).
//!
//! dksysconf runs outside the chroot, so "/var/log" under `--root /mnt` is
//! `/mnt/var/log` and an absolute symbolic link inside the target (say
//! `/mnt/var/run -> /run`) must mean `/mnt/run`, not the host's. Joining strings
//! and calling open gets that wrong. `openat2` with RESOLVE_IN_ROOT gets it
//! right: every component, including links, is resolved with the root directory
//! as `/`. Linux 5.6 or newer.

const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;

const RESOLVE_NO_MAGICLINKS: u64 = 0x02;
const RESOLVE_IN_ROOT: u64 = 0x10;

const OpenHow = extern struct { flags: u64, mode: u64, resolve: u64 };

pub const OpenError = error{ NotFound, IsSymlink, Failed };

/// Open `path` (absolute, meaning inside `root`) without following a final
/// symbolic link. The caller closes the descriptor.
pub fn openIn(root: []const u8, path: []const u8, flags: linux.O) (OpenError || Allocator.Error)!linux.fd_t {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const r = if (root.len == 0) "/" else root;
    if (r.len >= buf.len or path.len >= buf.len) return error.Failed;
    @memcpy(buf[0..r.len], r);
    buf[r.len] = 0;
    const rrc = linux.open(@ptrCast(&buf), .{ .ACCMODE = .RDONLY, .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rrc) != .SUCCESS) return error.NotFound;
    const rootfd: linux.fd_t = @intCast(rrc);
    defer _ = linux.close(rootfd);

    var pbuf: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(pbuf[0..path.len], path);
    pbuf[path.len] = 0;
    var f = flags;
    f.NOFOLLOW = true;
    f.CLOEXEC = true;
    const how: OpenHow = .{ .flags = @as(u32, @bitCast(f)), .mode = 0, .resolve = RESOLVE_IN_ROOT | RESOLVE_NO_MAGICLINKS };
    const rc = linux.syscall4(.openat2, @as(usize, @bitCast(@as(isize, rootfd))), @intFromPtr(&pbuf), @intFromPtr(&how), @sizeOf(OpenHow));
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .NOENT, .NOTDIR => error.NotFound,
        .LOOP => error.IsSymlink, // the final component is a link (NOFOLLOW)
        else => error.Failed,
    };
}

/// A file's contents, read inside the root; null if it is missing or unreadable.
/// At most `limit` bytes; a longer file is treated as unreadable.
pub fn readIn(arena: Allocator, root: []const u8, path: []const u8, limit: usize) Allocator.Error!?[]u8 {
    const fd = openIn(root, path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer _ = linux.close(fd);
    var list: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &chunk, chunk.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return list.items;
                if (list.items.len + rc > limit) return null;
                try list.appendSlice(arena, chunk[0..rc]);
            },
            .INTR => {},
            else => return null,
        }
    }
}

pub const Facts = struct {
    uid: u32,
    gid: u32,
    /// Permission bits with setuid, setgid and sticky.
    mode: u16,
    /// Nanoseconds since the epoch.
    mtime_ns: i64,
};

pub fn factsOf(fd: linux.fd_t) ?Facts {
    var sx: linux.Statx = undefined;
    const want: linux.STATX = .{ .TYPE = true, .MODE = true, .UID = true, .GID = true, .MTIME = true };
    const rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, want, &sx);
    if (linux.errno(rc) != .SUCCESS) return null;
    return .{
        .uid = sx.uid,
        .gid = sx.gid,
        .mode = sx.mode & 0o7777,
        .mtime_ns = @as(i64, sx.mtime.sec) * std.time.ns_per_s + sx.mtime.nsec,
    };
}

const testing = std.testing;

fn scratchRoot(tmp: *testing.TmpDir, arena: Allocator) ![]const u8 {
    const real = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(real);
    return arena.dupe(u8, real);
}

test "an absolute link inside the target stays inside the target" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try scratchRoot(&tmp, arena.allocator());

    try tmp.dir.createDirPath(testing.io, "etc");
    try tmp.dir.createDirPath(testing.io, "real");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/inside", .data = "target's file" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "real/f", .data = "x" });
    // /d -> /etc is absolute: inside the target it means <root>/etc, not the host's /etc.
    try tmp.dir.symLink(testing.io, "/etc", "d", .{});
    try tmp.dir.symLink(testing.io, "/real/f", "final-link", .{});
    try tmp.dir.symLink(testing.io, "../../../../../../etc", "dots", .{});

    const text = (try readIn(arena.allocator(), root, "/d/inside", 1024)).?;
    try testing.expectEqualStrings("target's file", text);
    // the host's /etc/passwd is not reachable through the link
    try testing.expect((try readIn(arena.allocator(), root, "/d/passwd", 1 << 20)) == null);
    // .. cannot climb out
    try testing.expect((try readIn(arena.allocator(), root, "/dots/inside", 1024)) != null);
    try testing.expect((try readIn(arena.allocator(), root, "/../../../etc/passwd", 1 << 20)) == null);

    // the final component is never followed
    try testing.expectError(error.IsSymlink, openIn(root, "/final-link", .{ .ACCMODE = .RDONLY }));
    try testing.expectError(error.NotFound, openIn(root, "/missing", .{ .ACCMODE = .RDONLY }));
    // a file over the limit is treated as unreadable
    try testing.expect((try readIn(arena.allocator(), root, "/etc/inside", 3)) == null);
}

test "facts of an open file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const root = try scratchRoot(&tmp, arena.allocator());
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "x" });
    const fd = try openIn(root, "/f", .{ .ACCMODE = .RDONLY });
    defer _ = linux.close(fd);
    const f = factsOf(fd).?;
    try testing.expectEqual(linux.getuid(), f.uid);
    try testing.expect(f.mtime_ns > 0);
}

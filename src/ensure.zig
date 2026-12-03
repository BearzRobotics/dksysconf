// SPDX-License-Identifier: GPL-2.0-or-later
//! `[[path]]` and `[[member]]` (spec 4.1): compare what a root has with what a
//! rule wants, and change it. `inspect` is used by `check` and by `run` alike,
//! so what `check` reports is exactly what `run` would fix, and a rule that is
//! already satisfied changes nothing.

const std = @import("std");
const rule = @import("rule.zig");
const accounts = @import("accounts.zig");
const rootfs = @import("rootfs.zig");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

/// Limit for /etc/passwd and /etc/group: a root with a megabyte of accounts is not a root.
const max_account_file = 4 * 1024 * 1024;

pub const Wanted = struct { uid: ?u32 = null, gid: ?u32 = null, mode: ?u16 = null };

pub const Inspection = union(enum) {
    /// The path does not exist in the root (the task is skipped, not failed).
    missing,
    /// The path is a symbolic link: refused.
    symlink,
    /// Owner, group and mode are as wanted.
    fine: Wanted,
    /// They are not; the text says how ("owner is 0, want 120").
    wrong: Differ,
    /// Could not decide: an unknown account, an unreadable file.
    fail: []const u8,
};

pub const Differ = struct { wanted: Wanted, what: []const u8 };

/// Names to numbers, in the root's own account files, at this moment.
fn resolve(arena: Allocator, root: []const u8, spec: rule.PathSpec) Allocator.Error!union(enum) { ok: Wanted, fail: []const u8 } {
    var w: Wanted = .{ .mode = spec.mode };
    if (spec.owner) |o| {
        if (accounts.parseId(o)) |n| {
            w.uid = n;
        } else {
            const text = (try rootfs.readIn(arena, root, "/etc/passwd", max_account_file)) orelse
                return .{ .fail = try std.fmt.allocPrint(arena, "cannot read /etc/passwd of the root to find user '{s}'", .{o}) };
            w.uid = accounts.userId(text, o) orelse return .{ .fail = try std.fmt.allocPrint(arena, "user '{s}' does not exist", .{o}) };
        }
    }
    if (spec.group) |g| {
        if (accounts.parseId(g)) |n| {
            w.gid = n;
        } else {
            const text = (try rootfs.readIn(arena, root, "/etc/group", max_account_file)) orelse
                return .{ .fail = try std.fmt.allocPrint(arena, "cannot read /etc/group of the root to find group '{s}'", .{g}) };
            w.gid = accounts.groupId(text, g) orelse return .{ .fail = try std.fmt.allocPrint(arena, "group '{s}' does not exist", .{g}) };
        }
    }
    return .{ .ok = w };
}

pub fn inspect(arena: Allocator, root: []const u8, spec: rule.PathSpec) Allocator.Error!Inspection {
    const fd = rootfs.openIn(root, spec.path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound => return .missing,
        error.IsSymlink => return .symlink,
        error.Failed => return .{ .fail = try std.fmt.allocPrint(arena, "cannot open {s}", .{spec.path}) },
    };
    defer _ = linux.close(fd);
    const facts = rootfs.factsOf(fd) orelse return .{ .fail = try std.fmt.allocPrint(arena, "cannot stat {s}", .{spec.path}) };

    const w = switch (try resolve(arena, root, spec)) {
        .ok => |w| w,
        .fail => |msg| return .{ .fail = msg },
    };

    var what: std.ArrayList(u8) = .empty;
    if (w.uid) |u| if (u != facts.uid) try appendDiff(arena, &what, "owner is {d}, want {d}", .{ facts.uid, u });
    if (w.gid) |g| if (g != facts.gid) try appendDiff(arena, &what, "group is {d}, want {d}", .{ facts.gid, g });
    if (w.mode) |m| if (m != facts.mode) try appendDiff(arena, &what, "mode is {o:0>4}, want {o:0>4}", .{ facts.mode, m });
    if (what.items.len == 0) return .{ .fine = w };
    return .{ .wrong = .{ .wanted = w, .what = what.items } };
}

fn appendDiff(arena: Allocator, list: *std.ArrayList(u8), comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    if (list.items.len > 0) try list.appendSlice(arena, ", ");
    try list.print(arena, fmt, args);
}

/// Change owner and group, then the mode (changing the owner clears the setuid
/// bits, so the mode comes last). Null on success, else what went wrong.
pub fn apply(arena: Allocator, root: []const u8, spec: rule.PathSpec, w: Wanted) Allocator.Error!?[]const u8 {
    const fd = rootfs.openIn(root, spec.path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NotFound => return try std.fmt.allocPrint(arena, "{s} is gone", .{spec.path}),
        error.IsSymlink => return try std.fmt.allocPrint(arena, "{s} is a symbolic link; refused", .{spec.path}),
        error.Failed => return try std.fmt.allocPrint(arena, "cannot open {s}", .{spec.path}),
    };
    defer _ = linux.close(fd);

    const keep: u32 = std.math.maxInt(u32); // "leave as it is" for fchown
    if (w.uid != null or w.gid != null) {
        const rc = linux.fchown(fd, w.uid orelse keep, w.gid orelse keep);
        const e = linux.errno(rc);
        if (e != .SUCCESS) return try std.fmt.allocPrint(arena, "cannot change the owner of {s}: {t}", .{ spec.path, e });
    }
    if (w.mode) |m| {
        // fchown may have cleared setuid and setgid: look again before deciding.
        const now = rootfs.factsOf(fd);
        if (now == null or now.?.mode != m) {
            const e = linux.errno(linux.fchmod(fd, m));
            if (e != .SUCCESS) return try std.fmt.allocPrint(arena, "cannot change the mode of {s}: {t}", .{ spec.path, e });
        }
    }
    return null;
}

/// When the file was last modified, to compare with the last run of a `caps` rule.
pub fn mtimeNs(root: []const u8, path: []const u8) ?i64 {
    const fd = rootfs.openIn(root, path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true }) catch return null;
    defer _ = linux.close(fd);
    return (rootfs.factsOf(fd) orelse return null).mtime_ns;
}

pub fn memberStatus(arena: Allocator, root: []const u8, user: []const u8, group: []const u8) Allocator.Error!accounts.Membership {
    const passwd = (try rootfs.readIn(arena, root, "/etc/passwd", max_account_file)) orelse return .no_user;
    const groups = (try rootfs.readIn(arena, root, "/etc/group", max_account_file)) orelse return .no_group;
    return accounts.membership(passwd, groups, user, group);
}

// ---- tests ----

const testing = std.testing;

const Scratch = struct {
    tmp: testing.TmpDir,
    root: []const u8,
    arena: std.heap.ArenaAllocator,

    fn init() !*Scratch {
        const s = try testing.allocator.create(Scratch);
        s.tmp = testing.tmpDir(.{});
        s.arena = std.heap.ArenaAllocator.init(testing.allocator);
        const real = try s.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(real);
        s.root = try s.arena.allocator().dupe(u8, real);
        return s;
    }

    fn deinit(s: *Scratch) void {
        s.arena.deinit();
        s.tmp.cleanup();
        testing.allocator.destroy(s);
    }

    fn a(s: *Scratch) Allocator {
        return s.arena.allocator();
    }

    fn mode(s: *Scratch, rel: []const u8, m: u32) !void {
        const full = try std.fmt.allocPrintSentinel(s.a(), "{s}/{s}", .{ s.root, rel }, 0);
        if (linux.errno(linux.chmod(full.ptr, m)) != .SUCCESS) return error.ChmodFailed;
    }
};

test "inspect and apply: mode, numbers, names from the root's files" {
    const s = try Scratch.init();
    defer s.deinit();
    const uid = linux.getuid();
    const gid = linux.getgid();
    try s.tmp.dir.createDirPath(testing.io, "etc");
    // A user and group defined only in this root, with this process's own ids so chown is allowed unprivileged.
    const acct = try std.fmt.allocPrint(s.a(), "me:x:{d}:{d}::/:/bin/sh\n", .{ uid, gid });
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/passwd", .data = acct });
    const grp = try std.fmt.allocPrint(s.a(), "mygroup:x:{d}:me\n", .{gid});
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/group", .data = grp });
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "tool", .data = "x" });
    try s.mode("tool", 0o755);

    const spec: rule.PathSpec = .{ .path = "/tool", .owner = "me", .group = "mygroup", .mode = 0o750 };
    const first = try inspect(s.a(), s.root, spec);
    try testing.expectEqualStrings("mode is 0755, want 0750", first.wrong.what);
    try testing.expectEqual(@as(?u32, uid), first.wrong.wanted.uid);

    try testing.expect((try apply(s.a(), s.root, spec, first.wrong.wanted)) == null);
    try testing.expect((try inspect(s.a(), s.root, spec)) == .fine);
    // applying when nothing differs changes nothing and does not fail
    try testing.expect((try apply(s.a(), s.root, spec, first.wrong.wanted)) == null);

    // numbers are taken as they are, even with no account file entry
    const num: rule.PathSpec = .{ .path = "/tool", .owner = "4242" };
    const ni = try inspect(s.a(), s.root, num);
    try testing.expect(std.mem.startsWith(u8, ni.wrong.what, "owner is "));
    try testing.expect(std.mem.endsWith(u8, ni.wrong.what, "want 4242"));
}

test "inspect: unknown account, missing path, symbolic link, setuid bits" {
    const s = try Scratch.init();
    defer s.deinit();
    try s.tmp.dir.createDirPath(testing.io, "etc");
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/passwd", .data = "root:x:0:0::/:/bin/sh\n" });
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/group", .data = "root:x:0:\n" });
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "f", .data = "x" });
    try s.tmp.dir.symLink(testing.io, "f", "link", .{});

    try testing.expect((try inspect(s.a(), s.root, .{ .path = "/nope", .mode = 0o644 })) == .missing);
    try testing.expect((try inspect(s.a(), s.root, .{ .path = "/link", .mode = 0o644 })) == .symlink);
    const bad = try inspect(s.a(), s.root, .{ .path = "/f", .owner = "ghost" });
    try testing.expectEqualStrings("user 'ghost' does not exist", bad.fail);
    const badg = try inspect(s.a(), s.root, .{ .path = "/f", .group = "ghosts" });
    try testing.expectEqualStrings("group 'ghosts' does not exist", badg.fail);

    // setuid/setgid/sticky are part of the mode, so a rule for 4750 differs from 0750
    try s.mode("f", 0o750);
    const su = try inspect(s.a(), s.root, .{ .path = "/f", .mode = 0o4750 });
    try testing.expectEqualStrings("mode is 0750, want 4750", su.wrong.what);
    try testing.expect((try apply(s.a(), s.root, .{ .path = "/f", .mode = 0o4750 }, su.wrong.wanted)) == null);
    try testing.expect((try inspect(s.a(), s.root, .{ .path = "/f", .mode = 0o4750 })) == .fine);
    // apply refuses a link
    try testing.expect((try apply(s.a(), s.root, .{ .path = "/link", .mode = 0o600 }, .{ .mode = 0o600 })) != null);
}

test "members" {
    const s = try Scratch.init();
    defer s.deinit();
    try s.tmp.dir.createDirPath(testing.io, "etc");
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/passwd", .data = "qemu:x:130:130::/:/bin/false\nroot:x:0:0::/:/bin/sh\n" });
    try s.tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/group", .data = "kvm:x:36:qemu\nwheel:x:10:\n" });
    try testing.expectEqual(accounts.Membership.member, try memberStatus(s.a(), s.root, "qemu", "kvm"));
    try testing.expectEqual(accounts.Membership.not_member, try memberStatus(s.a(), s.root, "root", "kvm"));
    try testing.expectEqual(accounts.Membership.no_user, try memberStatus(s.a(), s.root, "ghost", "kvm"));
    try testing.expectEqual(accounts.Membership.no_group, try memberStatus(s.a(), s.root, "root", "ghosts"));
    // a root with no account files at all
    const empty = try Scratch.init();
    defer empty.deinit();
    try testing.expectEqual(accounts.Membership.no_user, try memberStatus(empty.a(), empty.root, "root", "root"));
}

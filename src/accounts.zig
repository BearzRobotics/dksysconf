// SPDX-License-Identifier: GPL-2.0-or-later
//! Users and groups of a root, read from its own /etc/passwd and /etc/group.
//! dksysconf runs outside the chroot and musl has no NSS, so names under
//! `--root` can only be resolved by reading the files (spec 4.1, DKS-062).
//! The text is untrusted: malformed lines are skipped, nothing is assumed.

const std = @import("std");

/// A number written as digits only. Accounts are taken as they are, whether
/// or not a name is defined for them.
pub fn parseId(s: []const u8) ?u32 {
    if (s.len == 0 or s.len > 10) return null;
    for (s) |c| if (c < '0' or c > '9') return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

/// uid of a user given as a name or a number; null if there is no such name.
pub fn userId(passwd: []const u8, who: []const u8) ?u32 {
    if (parseId(who)) |n| return n;
    var lines = std.mem.splitScalar(u8, passwd, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ':');
        const name = f.next() orelse continue;
        if (!std.mem.eql(u8, name, who)) continue;
        _ = f.next(); // password
        const uid = f.next() orelse continue;
        return parseId(uid) orelse continue;
    }
    return null;
}

/// gid of a group given as a name or a number; null if there is no such name.
pub fn groupId(group: []const u8, who: []const u8) ?u32 {
    if (parseId(who)) |n| return n;
    var lines = std.mem.splitScalar(u8, group, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ':');
        const name = f.next() orelse continue;
        if (!std.mem.eql(u8, name, who)) continue;
        _ = f.next();
        const gid = f.next() orelse continue;
        return parseId(gid) orelse continue;
    }
    return null;
}

pub const Membership = enum { member, not_member, no_user, no_group };

/// Is `user` in `group`: a supplementary member listed in /etc/group, or the
/// group is the user's primary group in /etc/passwd.
pub fn membership(passwd: []const u8, group: []const u8, user: []const u8, group_name: []const u8) Membership {
    // The user's primary gid, and whether the user exists.
    var primary: ?u32 = null;
    var user_found = false;
    var lines = std.mem.splitScalar(u8, passwd, '\n');
    while (lines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ':');
        const name = f.next() orelse continue;
        if (!std.mem.eql(u8, name, user)) continue;
        _ = f.next();
        _ = f.next(); // uid
        const gid = f.next() orelse continue;
        user_found = true;
        primary = parseId(gid);
        break;
    }
    if (!user_found) return .no_user;

    var group_found = false;
    var glines = std.mem.splitScalar(u8, group, '\n');
    while (glines.next()) |line| {
        var f = std.mem.splitScalar(u8, line, ':');
        const name = f.next() orelse continue;
        if (!std.mem.eql(u8, name, group_name)) continue;
        _ = f.next();
        const gid = f.next() orelse continue;
        group_found = true;
        if (primary != null and parseId(gid) == primary) return .member;
        const members = f.next() orelse "";
        var m = std.mem.splitScalar(u8, std.mem.trimEnd(u8, members, "\r"), ',');
        while (m.next()) |x| if (std.mem.eql(u8, x, user)) return .member;
        break;
    }
    return if (group_found) .not_member else .no_group;
}

const testing = std.testing;

const passwd_text =
    \\root:x:0:0:root:/root:/bin/sh
    \\# a comment
    \\nginx:x:120:121::/var/lib/nginx:/bin/false
    \\malformed
    \\bad:x:notnumber:1::/:/bin/false
    \\qemu:x:130:130::/:/bin/false
    \\
;
const group_text =
    \\root:x:0:
    \\nginx:x:121:
    \\kvm:x:36:alice,qemu,bob
    \\empty:x:200:
    \\
;

test "ids by name and by number" {
    try testing.expectEqual(@as(?u32, 0), userId(passwd_text, "root"));
    try testing.expectEqual(@as(?u32, 120), userId(passwd_text, "nginx"));
    try testing.expectEqual(@as(?u32, 42), userId(passwd_text, "42")); // a number is taken as it is
    try testing.expectEqual(@as(?u32, null), userId(passwd_text, "ghost"));
    try testing.expectEqual(@as(?u32, null), userId(passwd_text, "bad")); // its uid is not a number
    try testing.expectEqual(@as(?u32, 36), groupId(group_text, "kvm"));
    try testing.expectEqual(@as(?u32, 7), groupId(group_text, "7"));
    try testing.expectEqual(@as(?u32, null), groupId(group_text, "nope"));
    try testing.expectEqual(@as(?u32, null), parseId("-1"));
    try testing.expectEqual(@as(?u32, null), parseId("99999999999"));
    try testing.expectEqual(@as(?u32, null), parseId(""));
}

test "membership: listed, primary, not, and missing" {
    try testing.expectEqual(Membership.member, membership(passwd_text, group_text, "qemu", "kvm"));
    try testing.expectEqual(Membership.member, membership(passwd_text, group_text, "nginx", "nginx")); // primary group
    try testing.expectEqual(Membership.not_member, membership(passwd_text, group_text, "nginx", "kvm"));
    try testing.expectEqual(Membership.not_member, membership(passwd_text, group_text, "root", "empty"));
    try testing.expectEqual(Membership.no_user, membership(passwd_text, group_text, "ghost", "kvm"));
    try testing.expectEqual(Membership.no_group, membership(passwd_text, group_text, "qemu", "nogroup"));
    // a name that is only a prefix of a member is not a member
    try testing.expectEqual(Membership.not_member, membership(passwd_text, group_text, "root", "kvm"));
    // no files at all
    try testing.expectEqual(Membership.no_user, membership("", "", "root", "root"));
}

// SPDX-License-Identifier: GPL-2.0-or-later
//! The patterns `when` allows: a path whose components may contain `*` (any run
//! of characters) and `?` (one character). A wildcard never matches `/` or a
//! leading `.`. Only directories are ever returned (spec section 4: `when` names
//! directories).

const std = @import("std");
const fsinfo = @import("fsinfo.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub fn hasWildcard(s: []const u8) bool {
    return std.mem.indexOfAny(u8, s, "*?") != null;
}

/// One path component against one pattern component.
pub fn matchComponent(pat: []const u8, name: []const u8) bool {
    if (name.len > 0 and name[0] == '.' and !(pat.len > 0 and pat[0] == '.')) return false;
    return matchAt(pat, name);
}

fn matchAt(pat: []const u8, s: []const u8) bool {
    var p: usize = 0;
    var i: usize = 0;
    var star_p: ?usize = null; // where the last '*' was in pat
    var star_i: usize = 0; // how much of s it has swallowed so far
    while (i < s.len) {
        if (p < pat.len and (pat[p] == '?' or pat[p] == s[i])) {
            p += 1;
            i += 1;
        } else if (p < pat.len and pat[p] == '*') {
            star_p = p;
            star_i = i;
            p += 1;
        } else if (star_p) |sp| {
            p = sp + 1;
            star_i += 1;
            i = star_i;
        } else return false;
    }
    while (p < pat.len and pat[p] == '*') p += 1;
    return p == pat.len;
}

/// Does the directory `path` (absolute, inside the root) match `pattern`?
/// Component by component, so `*` cannot reach across a `/`.
pub fn matches(pattern: []const u8, path: []const u8) bool {
    var pi = std.mem.tokenizeScalar(u8, pattern, '/');
    var ai = std.mem.tokenizeScalar(u8, path, '/');
    while (true) {
        const pc = pi.next();
        const ac = ai.next();
        if (pc == null and ac == null) return true;
        if (pc == null or ac == null) return false;
        if (!matchComponent(pc.?, ac.?)) return false;
    }
}

/// The directories under `root` that `pattern` names, as absolute in-root paths,
/// sorted. A pattern without wildcards gives itself if it is a directory.
pub fn expand(arena: Allocator, io: Io, root: []const u8, pattern: []const u8) Allocator.Error![][]const u8 {
    var cur: std.ArrayList([]const u8) = .empty;
    try cur.append(arena, "");
    var comps = std.mem.tokenizeScalar(u8, pattern, '/');
    while (comps.next()) |comp| {
        var next: std.ArrayList([]const u8) = .empty;
        for (cur.items) |base| {
            if (!hasWildcard(comp)) {
                const cand = try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, comp });
                if (isDir(arena, root, cand)) try next.append(arena, cand);
                continue;
            }
            const dpath = try inRoot(arena, root, if (base.len == 0) "/" else base);
            var dir = Io.Dir.cwd().openDir(io, dpath, .{ .iterate = true }) catch continue;
            defer dir.close(io);
            var it = dir.iterate();
            while (it.next(io) catch null) |e| {
                if (!matchComponent(comp, e.name)) continue;
                const cand = try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, e.name });
                if (isDir(arena, root, cand)) try next.append(arena, cand);
            }
        }
        cur = next;
    }
    std.mem.sort([]const u8, cur.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.less);
    return cur.items;
}

pub fn inRoot(arena: Allocator, root: []const u8, path: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(arena, "{s}{s}", .{ std.mem.trimEnd(u8, root, "/"), path });
}

fn isDir(arena: Allocator, root: []const u8, path: []const u8) bool {
    const full = inRoot(arena, root, path) catch return false;
    const info = fsinfo.stat(full, true) catch return false;
    return info.kind == .directory;
}

const testing = std.testing;

test "component matching" {
    try testing.expect(matchComponent("*", "hicolor"));
    try testing.expect(matchComponent("h*r", "hicolor"));
    try testing.expect(matchComponent("hi?olor", "hicolor"));
    try testing.expect(matchComponent("*lor", "hicolor"));
    try testing.expect(!matchComponent("*x", "hicolor"));
    try testing.expect(!matchComponent("h", "hicolor"));
    try testing.expect(matchComponent("a*b*c", "aXbYbZc"));
    try testing.expect(!matchComponent("*", ".hidden"));
    try testing.expect(matchComponent(".*", ".hidden"));
    try testing.expect(matchComponent("*", ""));
}

test "path matching does not cross a slash" {
    try testing.expect(matches("/usr/share/icons/*", "/usr/share/icons/hicolor"));
    try testing.expect(!matches("/usr/share/icons/*", "/usr/share/icons/hicolor/48x48"));
    try testing.expect(!matches("/usr/share/icons/*", "/usr/share/icons"));
    try testing.expect(matches("/usr/share/fonts", "/usr/share/fonts/"));
    try testing.expect(matches("/usr/share/fonts", "/usr/share/fonts"));
    try testing.expect(!matches("/usr/share/fonts", "/usr/share/fonts/TTF"));
}

test "expand finds directories only, sorted" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "usr/share/icons/hicolor");
    try tmp.dir.createDirPath(testing.io, "usr/share/icons/Adwaita");
    try tmp.dir.createDirPath(testing.io, "usr/share/icons/.hidden");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "usr/share/icons/file", .data = "x" });
    const real = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(real);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const got = try expand(a, testing.io, real, "/usr/share/icons/*");
    try testing.expectEqual(@as(usize, 2), got.len);
    try testing.expectEqualStrings("/usr/share/icons/Adwaita", got[0]);
    try testing.expectEqualStrings("/usr/share/icons/hicolor", got[1]);

    const exact = try expand(a, testing.io, real, "/usr/share/icons");
    try testing.expectEqual(@as(usize, 1), exact.len);
    try testing.expectEqual(@as(usize, 0), (try expand(a, testing.io, real, "/usr/share/nothing")).len);
    try testing.expectEqual(@as(usize, 0), (try expand(a, testing.io, real, "/nope/*")).len);
    const mid = try expand(a, testing.io, real, "/usr/*/icons/hi*");
    try testing.expectEqual(@as(usize, 1), mid.len);
}

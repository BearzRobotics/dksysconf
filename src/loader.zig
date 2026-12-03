// SPDX-License-Identifier: GPL-2.0-or-later
//! Finds the rule files and merges them into the task list (spec section 4,
//! DKS-010, DKS-011, DKS-013).
//!
//! Order of precedence: `/usr/lib/dksysconf/rules.d` (packages) then
//! `/etc/dksysconf/rules.d` (the administrator). A task of the same name in /etc
//! replaces the packaged one; an /etc task that only says `disabled = true`
//! keeps the packaged definition and switches it off.

const std = @import("std");
const rule = @import("rule.zig");
const fsinfo = @import("fsinfo.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const packaged_dir = "/usr/lib/dksysconf/rules.d";
pub const admin_dir = "/etc/dksysconf/rules.d";

/// A rule file is read whole, so it is bounded: the real ones are under 1 KiB.
pub const max_file_bytes = 256 * 1024;

pub const Options = struct {
    /// The only owner a rule file or its directory may have. Root in
    /// production; tests set the uid they run as.
    required_uid: u32 = 0,
};

pub const Loaded = struct {
    /// Merged tasks in no particular order (see order.zig), each with
    /// `file` and `line` of the definition that won.
    tasks: []rule.Task,
    issues: []rule.Issue,
};

/// All strings in the result are allocated from `arena`. `root` is the
/// directory standing for `/` ("/" or "" for the real one).
pub fn load(gpa: Allocator, arena: Allocator, io: Io, root: []const u8, opts: Options) Allocator.Error!Loaded {
    var issues: std.ArrayList(rule.Issue) = .empty;
    const pkg = try loadDir(gpa, arena, io, root, packaged_dir, opts, &issues);
    const adm = try loadDir(gpa, arena, io, root, admin_dir, opts, &issues);

    var merged: std.ArrayList(rule.Task) = .empty;
    for (pkg) |t| try merged.append(arena, t);
    for (adm) |t| {
        if (indexOf(merged.items, t.name)) |i| {
            if (t.run == null and t.builtin == null) {
                // A bare `disabled = true`: keep what the package defined.
                merged.items[i].disabled = t.disabled;
            } else merged.items[i] = t;
        } else if (t.run == null and t.builtin == null) {
            try issues.append(arena, .{
                .file = t.file,
                .line = t.line,
                .message = try std.fmt.allocPrint(arena, "task {s}: disables a task that is not installed", .{t.name}),
            });
        } else try merged.append(arena, t);
    }
    return .{ .tasks = merged.items, .issues = issues.items };
}

fn indexOf(tasks: []const rule.Task, name: []const u8) ?usize {
    for (tasks, 0..) |t, i| if (std.mem.eql(u8, t.name, name)) return i;
    return null;
}

fn joinRoot(arena: Allocator, root: []const u8, path: []const u8) Allocator.Error![]u8 {
    const r = std.mem.trimEnd(u8, root, "/");
    return std.fmt.allocPrint(arena, "{s}{s}", .{ r, path });
}

/// Rules from one directory. A directory that is missing is not a problem; one
/// with the wrong owner or mode is refused whole, with a message.
fn loadDir(gpa: Allocator, arena: Allocator, io: Io, root: []const u8, dir_path: []const u8, opts: Options, issues: *std.ArrayList(rule.Issue)) Allocator.Error![]rule.Task {
    const path = try joinRoot(arena, root, dir_path);
    const info = fsinfo.stat(path, true) catch |e| switch (e) {
        error.NotFound => return &.{},
        else => {
            try addIssue(arena, issues, path, "cannot stat it ({t})", .{e});
            return &.{};
        },
    };
    if (info.kind != .directory) {
        try addIssue(arena, issues, path, "is not a directory; its rules are ignored", .{});
        return &.{};
    }
    if (badPerms(info, opts)) |why| {
        try addIssue(arena, issues, path, "{s}; its rules are ignored", .{why});
        return &.{};
    }

    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e| {
        try addIssue(arena, issues, path, "cannot open it ({t})", .{e});
        return &.{};
    };
    defer dir.close(io);

    var files: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |e| {
        try addIssue(arena, issues, path, "cannot read it ({t})", .{e});
        return &.{};
    }) |entry| {
        if (!std.mem.endsWith(u8, entry.name, ".toml")) continue;
        if (entry.name[0] == '.') continue;
        try files.append(arena, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, files.items, {}, nameLess);

    var result: rule.Result = .{};
    for (files.items) |name| {
        const fpath = try std.fmt.allocPrint(arena, "{s}/{s}", .{ path, name });
        const finfo = fsinfo.stat(fpath, false) catch {
            try addIssue(arena, issues, fpath, "cannot stat it", .{});
            continue;
        };
        if (finfo.kind != .file) {
            try addIssue(arena, issues, fpath, "is not a regular file; refused", .{});
            continue;
        }
        if (badPerms(finfo, opts)) |why| {
            try addIssue(arena, issues, fpath, "{s}; refused", .{why});
            continue;
        }
        const text = Io.Dir.cwd().readFileAlloc(io, fpath, gpa, .limited(max_file_bytes)) catch |e| {
            try addIssue(arena, issues, fpath, "cannot read it ({t})", .{e});
            continue;
        };
        defer gpa.free(text);
        try rule.parseText(gpa, arena, text, fpath, &result);
    }
    try issues.appendSlice(arena, result.issues.items);

    return refuseDuplicates(arena, result.tasks.items, issues);
}

/// A name used twice in one directory refuses both definitions (DKS-013).
fn refuseDuplicates(arena: Allocator, tasks: []rule.Task, issues: *std.ArrayList(rule.Issue)) Allocator.Error![]rule.Task {
    var keep: std.ArrayList(rule.Task) = .empty;
    for (tasks, 0..) |t, i| {
        var dup = false;
        for (tasks, 0..) |u, j| {
            if (i != j and std.mem.eql(u8, t.name, u.name)) dup = true;
        }
        if (!dup) {
            try keep.append(arena, t);
            continue;
        }
        try issues.append(arena, .{
            .file = t.file,
            .line = t.line,
            .message = try std.fmt.allocPrint(arena, "task {s} is defined more than once in this directory; refused", .{t.name}),
        });
    }
    return keep.items;
}

fn nameLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Rules run as root, so whoever can write a rule file or its directory can run
/// anything as root: it must belong to root and not be writable by group or others.
fn badPerms(info: fsinfo.Info, opts: Options) ?[]const u8 {
    if (info.uid != opts.required_uid) return "is not owned by the right user";
    if (info.mode & 0o022 != 0) return "is writable by group or others";
    return null;
}

fn addIssue(arena: Allocator, issues: *std.ArrayList(rule.Issue), file: []const u8, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    try issues.append(arena, .{ .file = file, .line = 0, .message = try std.fmt.allocPrint(arena, fmt, args) });
}

// ---- tests ----

const testing = std.testing;

const Scratch = struct {
    tmp: testing.TmpDir,
    root: []u8,

    fn init() !Scratch {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        // realPathFileAlloc returns a sentinel-terminated slice; keep a plain copy so free() sees the right length.
        const real = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(real);
        return .{ .tmp = tmp, .root = try testing.allocator.dupe(u8, real) };
    }

    fn deinit(s: *Scratch) void {
        testing.allocator.free(s.root);
        s.tmp.cleanup();
    }

    /// Writes root/<dir>/<name> with `mode` (directories get 0755).
    fn put(s: *Scratch, dir: []const u8, name: []const u8, text: []const u8, mode: u32) !void {
        try s.tmp.dir.createDirPath(testing.io, dir[1..]);
        // The umask may leave the directory group-writable (002); the loader rightly refuses that.
        try s.chmodDir(dir, 0o755);
        const rel = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ dir[1..], name });
        defer testing.allocator.free(rel);
        try s.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = text });
        const full = try std.fmt.allocPrint(testing.allocator, "{s}/{s}", .{ s.root, rel });
        defer testing.allocator.free(full);
        try chmod(full, mode);
    }

    fn chmod(path: []const u8, mode: u32) !void {
        var buf: [std.fs.max_path_bytes]u8 = undefined;
        @memcpy(buf[0..path.len], path);
        buf[path.len] = 0;
        const rc = std.os.linux.chmod(@ptrCast(&buf), mode);
        if (std.os.linux.errno(rc) != .SUCCESS) return error.ChmodFailed;
    }

    fn chmodDir(s: *Scratch, dir: []const u8, mode: u32) !void {
        const full = try std.fmt.allocPrint(testing.allocator, "{s}{s}", .{ s.root, dir });
        defer testing.allocator.free(full);
        try chmod(full, mode);
    }
};

fn testOpts() Options {
    return .{ .required_uid = std.os.linux.getuid() };
}

const t_a =
    \\[[task]]
    \\name = "a"
    \\run = ["/bin/true"]
    \\
;

fn hasIssue(l: Loaded, needle: []const u8) bool {
    for (l.issues) |i| if (std.mem.indexOf(u8, i.message, needle) != null) return true;
    return false;
}

test "missing directories are fine" {
    var s = try Scratch.init();
    defer s.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const l = try load(testing.allocator, arena.allocator(), testing.io, s.root, testOpts());
    try testing.expectEqual(@as(usize, 0), l.tasks.len);
    try testing.expectEqual(@as(usize, 0), l.issues.len);
}

test "packaged tasks load in file-name order; non-.toml files are skipped" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.put(packaged_dir, "b.toml", "[[task]]\nname = \"b\"\nrun = [\"/bin/true\"]\n", 0o644);
    try s.put(packaged_dir, "a.toml", t_a, 0o644);
    try s.put(packaged_dir, "notes.txt", "garbage", 0o644);
    try s.put(packaged_dir, ".hidden.toml", t_a, 0o644);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const l = try load(testing.allocator, arena.allocator(), testing.io, s.root, testOpts());
    try testing.expectEqual(@as(usize, 0), l.issues.len);
    try testing.expectEqual(@as(usize, 2), l.tasks.len);
    try testing.expectEqualStrings("a", l.tasks[0].name);
    try testing.expectEqualStrings("b", l.tasks[1].name);
}

test "/etc replaces a packaged task of the same name" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.put(packaged_dir, "a.toml", t_a, 0o644);
    try s.put(admin_dir, "a.toml", "[[task]]\nname = \"a\"\nrun = [\"/bin/false\"]\ntimeout = 5\n", 0o644);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const l = try load(testing.allocator, arena.allocator(), testing.io, s.root, testOpts());
    try testing.expectEqual(@as(usize, 1), l.tasks.len);
    try testing.expectEqualStrings("/bin/false", l.tasks[0].run.?[0]);
    try testing.expectEqual(@as(u32, 5), l.tasks[0].timeout);
}

test "a bare disabled in /etc keeps the packaged rule and switches it off" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.put(packaged_dir, "a.toml", t_a, 0o644);
    try s.put(admin_dir, "off.toml", "[[task]]\nname = \"a\"\ndisabled = true\n", 0o644);
    try s.put(admin_dir, "ghost.toml", "[[task]]\nname = \"ghost\"\ndisabled = true\n", 0o644);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const l = try load(testing.allocator, arena.allocator(), testing.io, s.root, testOpts());
    try testing.expectEqual(@as(usize, 1), l.tasks.len);
    try testing.expect(l.tasks[0].disabled);
    try testing.expectEqualStrings("/bin/true", l.tasks[0].run.?[0]);
    try testing.expect(hasIssue(l, "not installed"));
}

test "a group- or world-writable file is refused, the others still load" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.put(packaged_dir, "a.toml", t_a, 0o644);
    try s.put(packaged_dir, "evil.toml", "[[task]]\nname = \"evil\"\nrun = [\"/bin/true\"]\n", 0o666);
    try s.put(packaged_dir, "grp.toml", "[[task]]\nname = \"grp\"\nrun = [\"/bin/true\"]\n", 0o664);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const l = try load(testing.allocator, arena.allocator(), testing.io, s.root, testOpts());
    try testing.expectEqual(@as(usize, 1), l.tasks.len);
    try testing.expectEqualStrings("a", l.tasks[0].name);
    try testing.expect(hasIssue(l, "writable by group or others"));
    try testing.expectEqual(@as(usize, 2), l.issues.len);
}

test "a writable directory refuses all its rules" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.put(packaged_dir, "a.toml", t_a, 0o644);
    try s.chmodDir(packaged_dir, 0o777);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const l = try load(testing.allocator, arena.allocator(), testing.io, s.root, testOpts());
    try testing.expectEqual(@as(usize, 0), l.tasks.len);
    try testing.expect(hasIssue(l, "writable by group or others"));
}

test "the wrong owner is refused" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.put(packaged_dir, "a.toml", t_a, 0o644);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Tests do not run as root, so the production default must refuse the files.
    if (std.os.linux.getuid() == 0) return error.SkipZigTest;
    const l = try load(testing.allocator, arena.allocator(), testing.io, s.root, .{});
    try testing.expectEqual(@as(usize, 0), l.tasks.len);
    try testing.expect(hasIssue(l, "not owned by the right user"));
}

test "a symlink is not a regular file" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.put(packaged_dir, "real.txt", t_a, 0o644);
    try s.tmp.dir.symLink(testing.io, "real.txt", "usr/lib/dksysconf/rules.d/link.toml", .{});
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const l = try load(testing.allocator, arena.allocator(), testing.io, s.root, testOpts());
    try testing.expectEqual(@as(usize, 0), l.tasks.len);
    try testing.expect(hasIssue(l, "not a regular file"));
}

test "a name used twice in one directory refuses both" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.put(packaged_dir, "a.toml", t_a, 0o644);
    try s.put(packaged_dir, "b.toml", t_a, 0o644);
    try s.put(packaged_dir, "c.toml", "[[task]]\nname = \"c\"\nrun = [\"/bin/true\"]\n", 0o644);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const l = try load(testing.allocator, arena.allocator(), testing.io, s.root, testOpts());
    try testing.expectEqual(@as(usize, 1), l.tasks.len);
    try testing.expectEqualStrings("c", l.tasks[0].name);
    try testing.expect(hasIssue(l, "more than once"));
}

test "a broken file does not stop the others" {
    var s = try Scratch.init();
    defer s.deinit();
    try s.put(packaged_dir, "a.toml", t_a, 0o644);
    try s.put(packaged_dir, "bad.toml", "[[task]\nname =", 0o644);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const l = try load(testing.allocator, arena.allocator(), testing.io, s.root, testOpts());
    try testing.expectEqual(@as(usize, 1), l.tasks.len);
    try testing.expectEqual(@as(usize, 1), l.issues.len);
}

// SPDX-License-Identifier: GPL-2.0-or-later
//! `dksysconf utils`: use util-core's and util-unix's commands in place of the
//! GNU ones, and go back (spec section 12). No package changes: apk owns
//! /usr/bin/ls and keeps owning it; this puts a link there and keeps the
//! original.
//!
//!   /usr/bin/ls                  -> ../lib/utils/current/ls
//!   /usr/lib/utils/current       -> sets/zig   (sets/gnu: back by hand)
//!   /usr/lib/utils/sets/zig/ls   a hard link of /opt/util-core/bin/ls
//!   /usr/lib/utils/sets/gnu/ls   -> ../../gnu/ls
//!   /usr/lib/utils/gnu/ls        the original, kept
//!
//! A command is never missing: the set entries exist before the system path is
//! replaced, and every replacement is one rename. The sets hold hard links, so
//! commands keep working while apk removes the Zig packages. `apply` is safe to
//! repeat; apk's trigger runs it, because an upgrade puts the real file back.

const std = @import("std");
const linux = std.os.linux;
const fsinfo = @import("fsinfo.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const base = "/usr/lib/utils";
const link_prefix = "../lib/utils/current/";
const choice_file = "/var/lib/dksysconf/utils.choice";
const sources = [_][]const u8{ "/opt/util-core/bin", "/opt/util-unix/bin" };
const system_dirs = [_][]const u8{ "/usr/bin", "/usr/sbin" };
/// Always the original. Zig reads /usr/bin/env to learn which C library a system
/// has; for a statically linked one it warns on every native build and assumes musl.
const kept = [_][]const u8{"env"};

pub const Action = enum { status, apply, use_zig, use_gnu };

pub const Options = struct {
    root: []const u8 = "/",
    dry_run: bool = false,
    /// With `use_zig`: /bin/sh too.
    shell: bool = false,
};

const Choice = struct { on: bool = false, shell: bool = false };

const Command = struct {
    name: []const u8,
    /// The Zig program, a path inside the root.
    source: []const u8,
};

const Ctx = struct {
    arena: Allocator,
    io: Io,
    opts: Options,
    out: *Io.Writer,
    err: *Io.Writer,
    failed: bool = false,

    /// `path` inside the root, as the host sees it.
    fn host(c: *Ctx, comptime fmt: []const u8, args: anytype) Allocator.Error![:0]const u8 {
        const path = try std.fmt.allocPrint(c.arena, fmt, args);
        const root = std.mem.trimEnd(u8, c.opts.root, "/");
        return std.fmt.allocPrintSentinel(c.arena, "{s}{s}", .{ root, path }, 0);
    }

    fn fail(c: *Ctx, comptime fmt: []const u8, args: anytype) Io.Writer.Error!void {
        c.failed = true;
        try c.err.print("dksysconf: " ++ fmt ++ "\n", args);
    }
};

const Error = Allocator.Error || Io.Writer.Error;

fn kind(path: []const u8) ?fsinfo.Kind {
    const info = fsinfo.stat(path, false) catch return null;
    return info.kind;
}

fn readLink(arena: Allocator, path: [:0]const u8) Allocator.Error!?[]const u8 {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const rc = linux.readlink(path, &buf, buf.len);
    if (linux.errno(rc) != .SUCCESS) return null;
    return try arena.dupe(u8, buf[0..rc]);
}

/// Put a symbolic link to `target` at `path`, replacing whatever is there in one step.
fn replaceWithLink(c: *Ctx, target: []const u8, path: [:0]const u8) Error!bool {
    const t = try std.fmt.allocPrintSentinel(c.arena, "{s}", .{target}, 0);
    const tmp = try std.fmt.allocPrintSentinel(c.arena, "{s}.dksysconf-new", .{path}, 0);
    _ = linux.unlink(tmp);
    var rc = linux.symlink(t, tmp);
    if (linux.errno(rc) == .SUCCESS) rc = linux.rename(tmp, path);
    if (linux.errno(rc) == .SUCCESS) return true;
    try c.fail("{s}: cannot make the link ({t})", .{ path, linux.errno(rc) });
    _ = linux.unlink(tmp);
    return false;
}

/// A second name for the file `from` at `path`; a symbolic link when they are on
/// different file systems.
fn replaceWithFile(c: *Ctx, from: [:0]const u8, from_in_root: []const u8, path: [:0]const u8) Error!bool {
    const tmp = try std.fmt.allocPrintSentinel(c.arena, "{s}.dksysconf-new", .{path}, 0);
    _ = linux.unlink(tmp);
    var rc = linux.link(from, tmp);
    if (linux.errno(rc) == .XDEV) return replaceWithLink(c, from_in_root, path);
    if (linux.errno(rc) == .SUCCESS) rc = linux.rename(tmp, path);
    // rename does nothing when both names are the same file already
    _ = linux.unlink(tmp);
    if (linux.errno(rc) == .SUCCESS) return true;
    try c.fail("{s}: cannot link the file ({t})", .{ path, linux.errno(rc) });
    return false;
}

fn listDir(c: *Ctx, path: []const u8) Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    var dir = Io.Dir.cwd().openDir(c.io, path, .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return &.{},
        else => {
            try c.fail("{s}: cannot open it ({t})", .{ path, e });
            return &.{};
        },
    };
    defer dir.close(c.io);
    var it = dir.iterate();
    while (it.next(c.io) catch |e| {
        try c.fail("{s}: cannot read it ({t})", .{ path, e });
        return &.{};
    }) |entry| try names.append(c.arena, try c.arena.dupe(u8, entry.name));
    std.mem.sort([]const u8, names.items, {}, less);
    return names.items;
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// The system path of a command (inside the root), or null if the system has none.
fn systemPath(c: *Ctx, name: []const u8) Error!?[]const u8 {
    for (system_dirs) |d| {
        if (kind(try c.host("{s}/{s}", .{ d, name })) != null) return try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ d, name });
    }
    return null;
}

fn isOurs(c: *Ctx, name: []const u8, sys: []const u8) Error!bool {
    const target = (try readLink(c.arena, try c.host("{s}", .{sys}))) orelse return false;
    return std.mem.startsWith(u8, target, link_prefix) and std.mem.eql(u8, target[link_prefix.len..], name);
}

/// The commands to switch: those a Zig package has and the system has too.
fn wanted(c: *Ctx, choice: Choice) Error![]const Command {
    var list: std.ArrayList(Command) = .empty;
    for (sources) |dir| {
        next: for (try listDir(c, try c.host("{s}", .{dir}))) |name| {
            for (kept) |k| if (std.mem.eql(u8, name, k)) continue :next;
            if (!choice.shell and std.mem.eql(u8, name, "sh")) continue;
            const source = try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ dir, name });
            const info = fsinfo.stat(try c.host("{s}", .{source}), false) catch continue;
            if (info.kind != .file or info.mode & 0o111 == 0) continue;
            if ((try systemPath(c, name)) == null) continue;
            try list.append(c.arena, .{ .name = name, .source = source });
        }
    }
    return list.items;
}

/// Keep what is at `sys` now as gnu/NAME.
fn keepOriginal(c: *Ctx, name: []const u8, sys: []const u8) Error!bool {
    const from = try c.host("{s}", .{sys});
    const to = try c.host(base ++ "/gnu/{s}", .{name});
    switch (kind(from) orelse return false) {
        .file => return replaceWithFile(c, from, sys, to),
        .symlink => {
            const target = (try readLink(c.arena, from)) orelse return false;
            const absolute = if (std.mem.startsWith(u8, target, "/")) target else try std.fs.path.resolvePosix(c.arena, &.{ std.fs.path.dirnamePosix(sys).?, target });
            return replaceWithLink(c, absolute, to);
        },
        else => {
            try c.fail("{s} is not a file or a link; left alone", .{sys});
            return false;
        },
    }
}

/// Put the kept original back at `sys`.
fn restore(c: *Ctx, name: []const u8, sys: []const u8) Error!void {
    const saved = try c.host(base ++ "/gnu/{s}", .{name});
    const to = try c.host("{s}", .{sys});
    if (kind(saved) == null) return c.fail("{s}: the original is not in " ++ base ++ "/gnu; reinstall its package (apk fix)", .{sys});
    if (c.opts.dry_run) return c.out.print("would restore {s}\n", .{sys});
    if (kind(saved).? == .symlink) {
        // a link to a neighbour was relative (sh -> dash): make it so again
        const target = (try readLink(c.arena, saved)) orelse return;
        const dir = std.fs.path.dirnamePosix(sys).?;
        const same_dir = std.mem.eql(u8, std.fs.path.dirnamePosix(target) orelse "", dir);
        if (!try replaceWithLink(c, if (same_dir) std.fs.path.basenamePosix(target) else target, to)) return;
        _ = linux.unlink(saved);
    } else {
        const rc = linux.rename(saved, to);
        if (linux.errno(rc) != .SUCCESS) try c.fail("{s}: cannot restore it ({t})", .{ sys, linux.errno(rc) });
    }
}

/// Every system path that is one of our links.
fn switched(c: *Ctx) Error![]const Command {
    var list: std.ArrayList(Command) = .empty;
    for (system_dirs) |d| {
        for (try listDir(c, try c.host("{s}", .{d}))) |name| {
            const sys = try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ d, name });
            if (try isOurs(c, name, sys)) try list.append(c.arena, .{ .name = name, .source = sys });
        }
    }
    return list.items;
}

fn named(list: []const Command, name: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item.name, name)) return true;
    return false;
}

fn apply(c: *Ctx, choice: Choice) Error!void {
    const want: []const Command = if (choice.on) try wanted(c, choice) else &.{};

    // what is switched and should not be (turned off, or its Zig package removed)
    var restored: usize = 0;
    for (try switched(c)) |s| {
        if (named(want, s.name)) continue;
        try restore(c, s.name, s.source);
        restored += 1;
    }

    var changed: usize = 0;
    if (want.len > 0) {
        if (!c.opts.dry_run) {
            for ([_][]const u8{ base ++ "/gnu", base ++ "/sets/gnu", base ++ "/sets/zig" }) |d| {
                const path = try c.host("{s}", .{d});
                Io.Dir.cwd().createDirPath(c.io, path) catch |e| return c.fail("{s}: cannot create it ({t})", .{ path, e });
            }
            const current = try c.host(base ++ "/current", .{});
            if (kind(current) == null and !try replaceWithLink(c, "sets/zig", current)) return;
        }
        for (want) |cmd| {
            const sys = (try systemPath(c, cmd.name)).?;
            const ours = try isOurs(c, cmd.name, sys);
            if (c.opts.dry_run) {
                if (!ours) {
                    try c.out.print("would switch {s} to {s}\n", .{ sys, cmd.source });
                    changed += 1;
                }
                continue;
            }
            const zig_entry = try c.host(base ++ "/sets/zig/{s}", .{cmd.name});
            if (!try replaceWithFile(c, try c.host("{s}", .{cmd.source}), cmd.source, zig_entry)) continue;
            if (!try replaceWithLink(c, try std.fmt.allocPrint(c.arena, "../../gnu/{s}", .{cmd.name}), try c.host(base ++ "/sets/gnu/{s}", .{cmd.name}))) continue;
            if (ours) continue;
            if (!try keepOriginal(c, cmd.name, sys)) continue;
            if (try replaceWithLink(c, try std.fmt.allocPrint(c.arena, link_prefix ++ "{s}", .{cmd.name}), try c.host("{s}", .{sys}))) changed += 1;
        }
    }

    // entries of commands that are no longer switched
    if (!c.opts.dry_run) {
        for ([_][]const u8{ "sets/zig", "sets/gnu", "gnu" }) |d| {
            for (try listDir(c, try c.host(base ++ "/{s}", .{d}))) |name| {
                if (named(want, name)) continue;
                // an original that could not be restored stays, unless the system dropped the command
                if (std.mem.eql(u8, d, "gnu")) {
                    if (try systemPath(c, name)) |sys| if (try isOurs(c, name, sys)) continue;
                }
                _ = linux.unlink(try c.host(base ++ "/{s}/{s}", .{ d, name }));
            }
        }
    }
    if (changed > 0 or restored > 0) try c.out.print("{s}{d} switched, {d} restored\n", .{ if (c.opts.dry_run) "dry run: " else "", changed, restored });
}

fn readChoice(c: *Ctx) Error!Choice {
    const path = try c.host(choice_file, .{});
    const text = Io.Dir.cwd().readFileAlloc(c.io, path, c.arena, .limited(64)) catch return .{};
    var choice: Choice = .{};
    var it = std.mem.tokenizeAny(u8, text, " \n");
    while (it.next()) |word| {
        if (std.mem.eql(u8, word, "zig")) choice.on = true;
        if (std.mem.eql(u8, word, "shell")) choice.shell = true;
    }
    return choice;
}

fn writeChoice(c: *Ctx, choice: Choice) Error!bool {
    const path = try c.host(choice_file, .{});
    if (!choice.on) {
        _ = linux.unlink(path);
        return true;
    }
    Io.Dir.cwd().createDirPath(c.io, try c.host("/var/lib/dksysconf", .{})) catch {};
    Io.Dir.cwd().writeFile(c.io, .{ .sub_path = path, .data = if (choice.shell) "zig shell\n" else "zig\n" }) catch |e| {
        try c.fail("{s}: cannot write it ({t})", .{ path, e });
        return false;
    };
    return true;
}

fn status(c: *Ctx) Error!void {
    const choice = try readChoice(c);
    const now = try switched(c);
    if (!choice.on) {
        try c.out.writeAll("chosen: the GNU tools\n");
    } else {
        try c.out.print("chosen: the Zig tools, {s}\n", .{if (choice.shell) "with /bin/sh" else "/bin/sh stays"});
    }
    try c.out.print("switched: {d} commands\n", .{now.len});
    if (try readLink(c.arena, try c.host(base ++ "/current", .{}))) |set| {
        try c.out.print("in use: {s}{s}\n", .{ set, if (choice.on and std.mem.eql(u8, set, "sets/gnu")) " (switched back by hand)" else "" });
    }
}

/// Exit status: 0 done, 1 something could not be changed.
pub fn run(arena: Allocator, io: Io, opts: Options, action: Action, out: *Io.Writer, err: *Io.Writer) Error!u8 {
    var c: Ctx = .{ .arena = arena, .io = io, .opts = opts, .out = out, .err = err };
    switch (action) {
        .status => try status(&c),
        .apply => try apply(&c, try readChoice(&c)),
        .use_zig => {
            const choice: Choice = .{ .on = true, .shell = opts.shell };
            if ((try wanted(&c, choice)).len == 0) {
                try c.fail("nothing to switch to: install util-core and util-unix", .{});
                return 1;
            }
            if (!opts.dry_run) {
                if (!try writeChoice(&c, choice)) return 1;
                // an explicit choice also undoes a switch back by hand
                const current = try c.host(base ++ "/current", .{});
                if (kind(current) != null) _ = try replaceWithLink(&c, "sets/zig", current);
            }
            try apply(&c, choice);
        },
        .use_gnu => {
            try apply(&c, .{});
            // keep the choice when something is still switched, so that running it again finishes the work
            if (!opts.dry_run and !c.failed) {
                _ = try writeChoice(&c, .{});
                _ = linux.unlink(try c.host(base ++ "/current", .{}));
                for ([_][]const u8{ "/sets/zig", "/sets/gnu", "/sets", "/gnu", "" }) |d| _ = linux.rmdir(try c.host(base ++ "{s}", .{d}));
            }
        },
    }
    return if (c.failed) 1 else 0;
}

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8,
    buf: [8192]u8 = undefined,

    fn init(f: *Fixture) !void {
        f.tmp = testing.tmpDir(.{});
        f.arena = .init(testing.allocator);
        const real = try f.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(real);
        f.root = try f.arena.allocator().dupe(u8, real);
        for ([_][]const u8{ "usr/bin", "usr/sbin", "opt/util-core/bin", "opt/util-unix/bin", "var/lib" }) |d| try f.tmp.dir.createDirPath(testing.io, d);
        for ([_][]const u8{ "usr/bin/ls", "usr/bin/env", "usr/bin/dash", "usr/sbin/chroot" }) |p| try f.program(p, "gnu");
        for ([_][]const u8{ "opt/util-core/bin/ls", "opt/util-core/bin/env", "opt/util-core/bin/chroot", "opt/util-core/bin/arch", "opt/util-unix/bin/sh" }) |p| try f.program(p, "zig");
        try f.tmp.dir.symLink(testing.io, "dash", "usr/bin/sh", .{});
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn program(f: *Fixture, path: []const u8, text: []const u8) !void {
        f.tmp.dir.deleteFile(testing.io, path) catch {};
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = text, .flags = .{ .permissions = .executable_file } });
    }

    fn do(f: *Fixture, action: Action, shell: bool) !u8 {
        var out = Io.Writer.fixed(&f.buf);
        var err_buf: [2048]u8 = undefined;
        var err = Io.Writer.fixed(&err_buf);
        const rc = try run(f.arena.allocator(), testing.io, .{ .root = f.root, .shell = shell }, action, &out, &err);
        if (rc != 0) std.debug.print("{s}\n", .{err.buffered()});
        return rc;
    }

    fn expectText(f: *Fixture, path: []const u8, want: []const u8) !void {
        const got = try f.tmp.dir.readFileAlloc(testing.io, path, f.arena.allocator(), .limited(64));
        try testing.expectEqualStrings(want, got);
    }

    fn expectLink(f: *Fixture, path: []const u8, want: []const u8) !void {
        var buf: [256]u8 = undefined;
        const n = try f.tmp.dir.readLink(testing.io, path, &buf);
        try testing.expectEqualStrings(want, buf[0..n]);
    }
};

test "switch, upgrade, switch back by hand, restore" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try testing.expectEqual(0, try f.do(.use_zig, false));
    try f.expectText("usr/bin/ls", "zig");
    try f.expectText("usr/sbin/chroot", "zig");
    try f.expectText("usr/bin/env", "gnu"); // kept
    try f.expectLink("usr/bin/sh", "dash"); // not asked for
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "usr/bin/arch", .{})); // the system had none
    try f.expectText("usr/lib/utils/gnu/ls", "gnu");

    // apk upgrades coreutils: the real file is back until the trigger runs apply
    try f.program("usr/bin/ls", "gnu2");
    try testing.expectEqual(0, try f.do(.apply, false));
    try f.expectText("usr/bin/ls", "zig");
    try f.expectText("usr/lib/utils/gnu/ls", "gnu2");

    // by hand: one link, and apply leaves it
    try f.tmp.dir.deleteFile(testing.io, "usr/lib/utils/current");
    try f.tmp.dir.symLink(testing.io, "sets/gnu", "usr/lib/utils/current", .{});
    try testing.expectEqual(0, try f.do(.apply, false));
    try f.expectText("usr/bin/ls", "gnu2");

    try testing.expectEqual(0, try f.do(.use_zig, false));
    try f.expectText("usr/bin/ls", "zig");
    try testing.expectEqual(0, try f.do(.use_gnu, false));
    try f.expectText("usr/bin/ls", "gnu2");
    try f.expectText("usr/sbin/chroot", "gnu");
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, "usr/lib/utils", .{}));
}

test "the shell is switched only when asked and its link comes back relative" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try testing.expectEqual(0, try f.do(.use_zig, true));
    try f.expectText("usr/bin/sh", "zig");
    try testing.expectEqual(0, try f.do(.apply, false)); // the choice remembers the shell
    try f.expectText("usr/bin/sh", "zig");
    try testing.expectEqual(0, try f.do(.use_zig, false));
    try f.expectLink("usr/bin/sh", "dash");
    try f.expectText("usr/bin/ls", "zig");
}

test "removing a Zig package restores its commands" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();

    try testing.expectEqual(0, try f.do(.use_zig, false));
    try f.tmp.dir.deleteFile(testing.io, "opt/util-core/bin/ls");
    try f.expectText("usr/bin/ls", "zig"); // the hard link still works
    try testing.expectEqual(0, try f.do(.apply, false));
    try f.expectText("usr/bin/ls", "gnu");
    try f.expectText("usr/sbin/chroot", "zig");
}

// SPDX-License-Identifier: GPL-2.0-or-later
//! `dksysconf configs`: the new versions apk leaves beside configuration files
//! people changed (`FILE.apk-new`), and what to do with them (spec section 13).
//!
//! Settings, /etc/dksysconf/configs.toml (all optional):
//!
//!   mode = "ask"          # ask | keep | override | skip
//!   default = "keep"      # what Enter chooses when asked: keep | override | skip
//!   [files]
//!   "/etc/ssh/sshd_config" = "keep"    # keep | override | skip | ask
//!
//! DKSYSCONF_CONFIGS in the environment replaces `mode`; "ask" also sets the
//! per-file answers aside, so that every file is asked about. Without a
//! terminal nothing is asked: a file that needs an answer is left where it is.
//! The account files, sudoers and fstab are never replaced unless a person says so.

const std = @import("std");
const linux = std.os.linux;
const toml = @import("toml");
const fsinfo = @import("fsinfo.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const settings_path = "/etc/dksysconf/configs.toml";
const suffix = ".apk-new";
const backup_suffix = ".apk-old";
const limit = 8 << 20;

/// Replacing one of these can lock everybody out or stop the boot.
const guarded = [_][]const u8{ "/etc/passwd", "/etc/shadow", "/etc/group", "/etc/gshadow", "/etc/sudoers", "/etc/fstab" };

pub const Action = enum { review, list, notice };
pub const Mode = enum { ask, keep, override, skip };

pub const Options = struct {
    root: []const u8 = "/",
    dry_run: bool = false,
    /// A person is there to answer.
    tty: bool = false,
    /// DKSYSCONF_CONFIGS, if set.
    env: ?[]const u8 = null,
    /// What `[e]dit` starts.
    editor: []const u8 = "edit",
};

const Settings = struct {
    mode: Mode = .ask,
    default: Mode = .keep,
    files: std.StringArrayHashMapUnmanaged(Mode) = .empty,
};

const Error = Allocator.Error || Io.Writer.Error;

const Ctx = struct {
    arena: Allocator,
    io: Io,
    opts: Options,
    in: *Io.Reader,
    out: *Io.Writer,
    err: *Io.Writer,
    settings: Settings = .{},
    forced: bool = false,
    failed: bool = false,
    quit: bool = false,

    /// `path` inside the root, as the host sees it.
    fn host(c: *Ctx, path: []const u8, tail: []const u8) Allocator.Error![:0]const u8 {
        const root = std.mem.trimEnd(u8, c.opts.root, "/");
        return std.fmt.allocPrintSentinel(c.arena, "{s}{s}{s}", .{ root, path, tail }, 0);
    }

    fn fail(c: *Ctx, comptime fmt: []const u8, args: anytype) Io.Writer.Error!void {
        c.failed = true;
        try c.err.print("dksysconf: " ++ fmt ++ "\n", args);
    }
};

pub fn run(arena: Allocator, io: Io, gpa: Allocator, opts: Options, action: Action, in: *Io.Reader, out: *Io.Writer, err: *Io.Writer) Error!u8 {
    var c: Ctx = .{ .arena = arena, .io = io, .opts = opts, .in = in, .out = out, .err = err };
    const pending = try find(&c);

    switch (action) {
        .notice => {
            if (pending.len > 0) try out.print("dksysconf: {d} configuration file(s) have a new version waiting. Review them with: dksysconf configs\n", .{pending.len});
            return 0;
        },
        .list => {
            for (pending) |path| try out.print("{s}\n", .{path});
            return 0;
        },
        .review => {},
    }

    if (!try loadSettings(&c, gpa)) return 2;
    if (opts.env) |v| if (v.len > 0) {
        c.settings.mode = std.meta.stringToEnum(Mode, v) orelse {
            try err.print("dksysconf: DKSYSCONF_CONFIGS is '{s}'; it must be ask, keep, override or skip\n", .{v});
            return 2;
        };
        c.forced = c.settings.mode == .ask;
    };

    if (pending.len == 0) {
        try out.writeAll("No configuration file has a new version waiting.\n");
        return 0;
    }
    var left: usize = 0;
    for (pending, 0..) |path, i| {
        if (c.quit) {
            left += pending.len - i;
            break;
        }
        if (!try one(&c, path)) left += 1;
        try out.flush();
    }
    if (left > 0) try out.print("{d} file(s) left for later.\n", .{left});
    return if (c.failed) 1 else 0;
}

/// Every `FILE.apk-new` under /etc, as the path of FILE inside the root, sorted.
/// Linked directories are not followed.
fn find(c: *Ctx) Error![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    var dirs: std.ArrayList([]const u8) = .empty;
    try dirs.append(c.arena, "/etc");
    while (dirs.pop()) |d| {
        var dir = Io.Dir.cwd().openDir(c.io, try c.host(d, ""), .{ .iterate = true }) catch continue;
        defer dir.close(c.io);
        var it = dir.iterate();
        while (it.next(c.io) catch null) |e| {
            const path = try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ d, e.name });
            if (e.kind == .directory) {
                try dirs.append(c.arena, path);
            } else if (e.name.len > suffix.len and std.mem.endsWith(u8, e.name, suffix)) {
                try found.append(c.arena, path[0 .. path.len - suffix.len]);
            }
        }
    }
    std.mem.sort([]const u8, found.items, {}, less);
    return found.items;
}

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

fn loadSettings(c: *Ctx, gpa: Allocator) Error!bool {
    const text = (try readFile(c, try c.host(settings_path, ""))) orelse return true;
    var diag: toml.Diagnostic = .{};
    var doc = toml.Document.parse(gpa, text, .{}, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try c.fail("{s}:{d}: {s}", .{ settings_path, diag.line, diag.message });
            return false;
        },
    };
    defer doc.deinit();

    var it = doc.root.entries.iterator();
    while (it.next()) |e| {
        const key = e.key_ptr.*;
        if (std.mem.eql(u8, key, "mode") or std.mem.eql(u8, key, "default")) {
            const m = modeOf(e.value_ptr.*) orelse {
                try c.fail("{s}: '{s}' must be \"ask\", \"keep\", \"override\" or \"skip\"", .{ settings_path, key });
                return false;
            };
            if (std.mem.eql(u8, key, "mode")) {
                c.settings.mode = m;
            } else if (m == .ask) {
                try c.fail("{s}: 'default' must be \"keep\", \"override\" or \"skip\"", .{settings_path});
                return false;
            } else c.settings.default = m;
        } else if (std.mem.eql(u8, key, "files") and e.value_ptr.* == .table) {
            var files = e.value_ptr.table.entries.iterator();
            while (files.next()) |f| {
                const m = modeOf(f.value_ptr.*) orelse {
                    try c.fail("{s}: '{s}' must be \"ask\", \"keep\", \"override\" or \"skip\"", .{ settings_path, f.key_ptr.* });
                    return false;
                };
                try c.settings.files.put(c.arena, try c.arena.dupe(u8, f.key_ptr.*), m);
            }
        } else {
            try c.fail("{s}: unknown key '{s}'", .{ settings_path, key });
            return false;
        }
    }
    return true;
}

fn modeOf(v: toml.Value) ?Mode {
    return switch (v) {
        .string => |s| std.meta.stringToEnum(Mode, s),
        else => null,
    };
}

fn isGuarded(path: []const u8) bool {
    for (guarded) |g| if (std.mem.eql(u8, g, path)) return true;
    return false;
}

fn isRegular(path: []const u8) bool {
    const info = fsinfo.stat(path, false) catch return false;
    return info.kind == .file;
}

fn exists(path: []const u8) bool {
    _ = fsinfo.stat(path, false) catch return false;
    return true;
}

/// Decide about one file. False: it is still waiting.
fn one(c: *Ctx, path: []const u8) Error!bool {
    const current = try c.host(path, "");
    const new = try c.host(path, suffix);
    if (!isRegular(new) or (exists(current) and !isRegular(current))) {
        try c.fail("{s}: not a plain file; left alone", .{path});
        return false;
    }
    if (try same(c, current, new)) {
        if (!c.opts.dry_run) _ = linux.unlink(new);
        try c.out.print("{s}: the new version is the same as yours\n", .{path});
        return true;
    }

    var choice = c.settings.mode;
    if (!c.forced) {
        if (c.settings.files.get(path)) |m| choice = m;
    }
    if (choice == .override and isGuarded(path)) {
        try c.out.print("{s}: not replaced without being asked (run with DKSYSCONF_CONFIGS=ask)\n", .{path});
        return false;
    }
    if (choice == .ask) {
        if (!c.opts.tty) {
            try c.out.print("{s}: waiting (no terminal to ask on)\n", .{path});
            return false;
        }
        choice = try ask(c, path, current, new);
        // editing may have made the two the same
        if (!exists(new)) return true;
    }
    return apply(c, path, current, new, choice);
}

fn ask(c: *Ctx, path: []const u8, current: [:0]const u8, new: [:0]const u8) Error!Mode {
    const enter: []const u8 = switch (c.settings.default) {
        .override => "o",
        .skip => "s",
        else => "k",
    };
    while (true) {
        try c.out.print("\n{s} has a new version.\n  [k]eep yours  [o]verride with the new one  [d]iff  [e]dit  [s]kip  [q]uit  (Enter: {s}) ", .{ path, enter });
        try c.out.flush();
        const line = (c.in.takeDelimiter('\n') catch null) orelse {
            c.quit = true;
            return .skip;
        };
        var answer = std.mem.trim(u8, line, " \t\r");
        if (answer.len == 0) answer = enter;
        switch (answer[0]) {
            'k' => return .keep,
            'o' => return .override,
            's' => return .skip,
            'q' => {
                c.quit = true;
                return .skip;
            },
            'd' => try program(c, &.{ "diff", "-u", current, new }),
            'e' => {
                try c.out.writeAll("Your file and the new one open together. Save what you want in yours, then choose keep.\n");
                try c.out.flush();
                // VISUAL and EDITOR may carry options ("vim -f")
                var argv: std.ArrayList([]const u8) = .empty;
                var words = std.mem.tokenizeScalar(u8, c.opts.editor, ' ');
                while (words.next()) |w| try argv.append(c.arena, w);
                if (argv.items.len == 0) try argv.append(c.arena, "edit");
                try argv.appendSlice(c.arena, &.{ current, new });
                try program(c, argv.items);
                if (try same(c, current, new)) {
                    _ = linux.unlink(new);
                    try c.out.print("{s}: the two are the same now\n", .{path});
                    return .keep;
                }
            },
            else => try c.out.writeAll("Type k, o, d, e, s or q.\n"),
        }
    }
}

fn program(c: *Ctx, argv: []const []const u8) Error!void {
    var child = std.process.spawn(c.io, .{ .argv = argv }) catch |e| {
        try c.err.print("dksysconf: cannot run {s} ({t})\n", .{ argv[0], e });
        try c.err.flush();
        return;
    };
    _ = child.wait(c.io) catch |e| {
        try c.err.print("dksysconf: {s}: {t}\n", .{ argv[0], e });
    };
}

fn apply(c: *Ctx, path: []const u8, current: [:0]const u8, new: [:0]const u8, choice: Mode) Error!bool {
    const would: []const u8 = if (c.opts.dry_run) "would be " else "";
    switch (choice) {
        .keep => {
            if (!c.opts.dry_run and linux.errno(linux.unlink(new)) != .SUCCESS) {
                try c.fail("{s}{s}: cannot remove it", .{ path, suffix });
                return false;
            }
            try c.out.print("{s}: yours {s}kept\n", .{ path, would });
            return true;
        },
        .override => {
            if (!c.opts.dry_run and !try replace(c, path, current, new)) return false;
            try c.out.print("{s}: {s}replaced (yours is {s}{s})\n", .{ path, would, path, backup_suffix });
            return true;
        },
        .skip, .ask => return false,
    }
}

/// The new content goes into the file that is there, so that its owner, mode and
/// SELinux label stay; what it held goes to FILE.apk-old first.
fn replace(c: *Ctx, path: []const u8, current: [:0]const u8, new: [:0]const u8) Error!bool {
    if (!exists(current)) {
        if (linux.errno(linux.rename(new, current)) == .SUCCESS) return true;
        try c.fail("{s}: cannot put the new file there", .{path});
        return false;
    }
    const info = fsinfo.stat(current, false) catch {
        try c.fail("{s}: cannot look at it", .{path});
        return false;
    };
    const old_text = (try readFile(c, current)) orelse {
        try c.fail("{s}: cannot read it", .{path});
        return false;
    };
    const new_text = (try readFile(c, new)) orelse {
        try c.fail("{s}{s}: cannot read it", .{ path, suffix });
        return false;
    };

    const backup = try c.host(path, backup_suffix);
    _ = linux.unlink(backup);
    const made = linux.open(backup, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(made) != .SUCCESS) {
        try c.fail("{s}{s}: cannot make the backup; nothing changed", .{ path, backup_suffix });
        return false;
    }
    const bfd: linux.fd_t = @intCast(made);
    defer _ = linux.close(bfd);
    _ = linux.fchown(bfd, info.uid, info.gid);
    _ = linux.fchmod(bfd, info.mode);
    // a copy of shadow must not be more readable than shadow
    copyLabel(current, bfd);
    if (!writeAll(bfd, old_text) or linux.errno(linux.fsync(bfd)) != .SUCCESS) {
        try c.fail("{s}{s}: cannot write the backup; nothing changed", .{ path, backup_suffix });
        return false;
    }

    const opened = linux.open(current, .{ .ACCMODE = .WRONLY, .TRUNC = true, .NOFOLLOW = true, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) {
        try c.fail("{s}: cannot write it", .{path});
        return false;
    }
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);
    if (!writeAll(fd, new_text) or linux.errno(linux.fsync(fd)) != .SUCCESS) {
        try c.fail("{s}: writing failed; your file is {s}{s}", .{ path, path, backup_suffix });
        return false;
    }
    _ = linux.unlink(new);
    return true;
}

/// The SELinux label of `from`, put on the open file `to`. Nothing happens without SELinux.
fn copyLabel(from: [:0]const u8, to: linux.fd_t) void {
    const opened = linux.open(from, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);
    var label: [256]u8 = undefined;
    const n = linux.fgetxattr(fd, "security.selinux", &label, label.len);
    if (linux.errno(n) != .SUCCESS) return;
    _ = linux.fsetxattr(to, "security.selinux", &label, n, 0);
}

fn writeAll(fd: linux.fd_t, data: []const u8) bool {
    var done: usize = 0;
    while (done < data.len) {
        const rc = linux.write(fd, data[done..].ptr, data.len - done);
        switch (linux.errno(rc)) {
            .SUCCESS => done += rc,
            .INTR => {},
            else => return false,
        }
    }
    return true;
}

/// A file's contents; null if it is missing, a link, unreadable or too large.
fn readFile(c: *Ctx, path: [:0]const u8) Allocator.Error!?[]const u8 {
    const opened = linux.open(path, .{ .ACCMODE = .RDONLY, .NOFOLLOW = true, .NONBLOCK = true, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);
    var list: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        const rc = linux.read(fd, &chunk, chunk.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return list.items;
                if (list.items.len + rc > limit) return null;
                try list.appendSlice(c.arena, chunk[0..rc]);
            },
            .INTR => {},
            else => return null,
        }
    }
}

fn same(c: *Ctx, a: [:0]const u8, b: [:0]const u8) Allocator.Error!bool {
    const x = (try readFile(c, a)) orelse return false;
    const y = (try readFile(c, b)) orelse return false;
    return std.mem.eql(u8, x, y);
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: []const u8 = "",
    out: Io.Writer.Allocating,

    fn init() !*Fixture {
        const f = try testing.allocator.create(Fixture);
        f.* = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .out = .init(testing.allocator) };
        const real = try f.tmp.dir.realPathFileAlloc(testing.io, ".", f.arena.allocator());
        f.root = real;
        try f.tmp.dir.createDirPath(testing.io, "etc/dksysconf");
        try f.tmp.dir.createDirPath(testing.io, "etc/app");
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.out.deinit();
        f.arena.deinit();
        f.tmp.cleanup();
        testing.allocator.destroy(f);
    }

    fn put(f: *Fixture, path: []const u8, data: []const u8) !void {
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
    }

    fn pair(f: *Fixture, comptime path: []const u8) !void {
        try f.put(path, "mine\n");
        try f.put(path ++ suffix, "theirs\n");
    }

    fn is(f: *Fixture, path: []const u8, data: []const u8) !void {
        var buf: [256]u8 = undefined;
        try testing.expectEqualStrings(data, try f.tmp.dir.readFile(testing.io, path, &buf));
    }

    fn gone(f: *Fixture, path: []const u8) !void {
        try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, path, .{}));
    }

    fn go(f: *Fixture, opts: Options, action: Action, typed: []const u8) !u8 {
        var o = opts;
        o.root = f.root;
        var in = Io.Reader.fixed(typed);
        f.out.clearRetainingCapacity();
        return run(f.arena.allocator(), testing.io, testing.allocator, o, action, &in, &f.out.writer, &f.out.writer);
    }

    fn said(f: *Fixture, text: []const u8) !void {
        try testing.expect(std.mem.indexOf(u8, f.out.written(), text) != null);
    }
};

test "keep, override with a backup, skip and the Enter default" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.pair("etc/a.conf");
    try f.pair("etc/app/b.conf");
    try f.pair("etc/c.conf");
    try testing.expectEqual(@as(u8, 0), try f.go(.{ .tty = true }, .review, "k\ns\ns\n"));
    // order: /etc/a.conf, /etc/app/b.conf, /etc/c.conf
    try f.is("etc/a.conf", "mine\n");
    try f.gone("etc/a.conf.apk-new");
    try f.is("etc/c.conf.apk-new", "theirs\n");
    try f.is("etc/app/b.conf", "mine\n");
    try f.is("etc/app/b.conf.apk-new", "theirs\n");
    try f.is("etc/c.conf", "mine\n");

    try testing.expectEqual(@as(u8, 0), try f.go(.{ .tty = true }, .review, "o\n\n"));
    try f.is("etc/app/b.conf", "theirs\n");
    try f.is("etc/app/b.conf.apk-old", "mine\n");
    try f.gone("etc/app/b.conf.apk-new");
    try f.is("etc/c.conf", "mine\n"); // Enter: keep
    try f.gone("etc/c.conf.apk-new");
}

test "without a terminal nothing is decided; list and notice change nothing" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.pair("etc/a.conf");
    _ = try f.go(.{}, .review, "");
    try f.said("waiting");
    _ = try f.go(.{}, .list, "");
    try testing.expectEqualStrings("/etc/a.conf\n", f.out.written());
    _ = try f.go(.{}, .notice, "");
    try f.said("1 configuration file(s)");
    try f.is("etc/a.conf.apk-new", "theirs\n");
}

test "settings, the environment and the guarded files" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.put("etc/dksysconf/configs.toml", "mode = \"override\"\n[files]\n\"/etc/a.conf\" = \"keep\"\n");
    try f.pair("etc/a.conf");
    try f.pair("etc/b.conf");
    try f.pair("etc/fstab");
    _ = try f.go(.{}, .review, "");
    try f.is("etc/a.conf", "mine\n");
    try f.is("etc/b.conf", "theirs\n");
    try f.is("etc/fstab", "mine\n");
    try f.is("etc/fstab.apk-new", "theirs\n");
    try f.said("not replaced without being asked");

    // ask forces the questions, also for a file with its own answer
    try f.pair("etc/a.conf");
    _ = try f.go(.{ .tty = true, .env = "ask" }, .review, "o\no\n");
    try f.is("etc/a.conf", "theirs\n");
    try f.is("etc/fstab", "theirs\n");

    try testing.expectEqual(@as(u8, 2), try f.go(.{ .env = "yes" }, .review, ""));
    try f.put("etc/dksysconf/configs.toml", "default = \"ask\"\n");
    try testing.expectEqual(@as(u8, 2), try f.go(.{}, .review, ""));
}

test "a dry run and an identical new version" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.pair("etc/a.conf");
    try f.put("etc/same", "x");
    try f.put("etc/same.apk-new", "x");
    _ = try f.go(.{ .env = "override", .dry_run = true }, .review, "");
    try f.said("would be replaced");
    try f.is("etc/a.conf", "mine\n");
    try f.is("etc/same.apk-new", "x");
    _ = try f.go(.{}, .review, "");
    try f.gone("etc/same.apk-new");
}

test "a link is left alone" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.put("etc/target", "mine\n");
    try f.tmp.dir.symLink(testing.io, "target", "etc/l.conf", .{});
    try f.put("etc/l.conf.apk-new", "theirs\n");
    try testing.expectEqual(@as(u8, 1), try f.go(.{ .env = "override" }, .review, ""));
    try f.is("etc/target", "mine\n");
}

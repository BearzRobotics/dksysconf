// SPDX-License-Identifier: GPL-2.0-or-later
//! `dksysconf restarts`: what still runs the files an upgrade replaced (spec
//! section 14). apk replaces a file by renaming a new one over it, so a process
//! that had the old one open shows it in /proc as "(deleted)". It only reports:
//! nothing is restarted.
//!
//! A process is named as a dinit service when its command line is the service's
//! `command`; a worker it forked (the same program) counts as that service.

const std = @import("std");
const linux = std.os.linux;
const rootfs = @import("rootfs.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Action = enum { list, notice };

pub const Options = struct {
    /// A directory standing for / (tests). The real command always looks at /.
    root: []const u8 = "/",
};

const service_dirs = [_][]const u8{ "/etc/dinit.d", "/run/dinit.d", "/usr/local/lib/dinit.d", "/usr/lib/dinit.d" };
const deleted = " (deleted)";

const Process = struct {
    pid: u32,
    ppid: u32,
    /// The program, without the "(deleted)" mark.
    exe: []const u8,
    /// Arguments, joined with single spaces.
    cmdline: []const u8,
    stale: bool,
};

const Service = struct { name: []const u8, command: []const u8 };

const Error = Allocator.Error || Io.Writer.Error;

const Ctx = struct {
    arena: Allocator,
    io: Io,
    root: []const u8,

    fn host(c: *Ctx, path: []const u8) Allocator.Error![:0]const u8 {
        return std.fmt.allocPrintSentinel(c.arena, "{s}{s}", .{ std.mem.trimEnd(u8, c.root, "/"), path }, 0);
    }

    fn read(c: *Ctx, comptime fmt: []const u8, args: anytype) Allocator.Error!?[]u8 {
        return rootfs.readIn(c.arena, c.root, try std.fmt.allocPrint(c.arena, fmt, args), 8 << 20);
    }

    fn list(c: *Ctx, path: []const u8) Allocator.Error![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        var dir = Io.Dir.cwd().openDir(c.io, try c.host(path), .{ .iterate = true }) catch return &.{};
        defer dir.close(c.io);
        var it = dir.iterate();
        while (it.next(c.io) catch null) |e| try names.append(c.arena, try c.arena.dupe(u8, e.name));
        std.mem.sort([]const u8, names.items, {}, less);
        return names.items;
    }
};

fn less(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// Is this the running system's own root? Inside an image being built (a chroot with the
/// host's /proc) the host's processes say nothing about that image.
fn isRunningSystem() bool {
    var a: linux.Statx = undefined;
    var b: linux.Statx = undefined;
    const want: linux.STATX = .{ .INO = true };
    if (linux.errno(linux.statx(linux.AT.FDCWD, "/", 0, want, &a)) != .SUCCESS) return false;
    if (linux.errno(linux.statx(linux.AT.FDCWD, "/proc/1/root", 0, want, &b)) != .SUCCESS) return false;
    return a.ino == b.ino and a.dev_major == b.dev_major and a.dev_minor == b.dev_minor;
}

fn readProcess(c: *Ctx, pid: u32) Allocator.Error!?Process {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const link = try c.host(try std.fmt.allocPrint(c.arena, "/proc/{d}/exe", .{pid}));
    const rc = linux.readlink(link, &buf, buf.len);
    // kernel threads have none
    if (linux.errno(rc) != .SUCCESS) return null;
    var exe: []const u8 = try c.arena.dupe(u8, buf[0..rc]);
    var stale = false;
    if (std.mem.endsWith(u8, exe, deleted)) {
        exe = exe[0 .. exe.len - deleted.len];
        stale = true;
    }
    if (!stale) {
        if (try c.read("/proc/{d}/maps", .{pid})) |maps| stale = mapsReplaced(maps);
    }

    var ppid: u32 = 0;
    if (try c.read("/proc/{d}/stat", .{pid})) |stat| {
        // "PID (name) STATE PPID ...": the name may hold spaces and brackets
        if (std.mem.lastIndexOfScalar(u8, stat, ')')) |close| {
            var it = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
            _ = it.next();
            if (it.next()) |p| ppid = std.fmt.parseInt(u32, p, 10) catch 0;
        }
    }
    var cmdline: []const u8 = exe;
    if (try c.read("/proc/{d}/cmdline", .{pid})) |raw| {
        const trimmed = std.mem.trimEnd(u8, raw, "\x00");
        if (trimmed.len > 0) {
            std.mem.replaceScalar(u8, raw[0..trimmed.len], 0, ' ');
            cmdline = trimmed;
        }
    }
    return .{ .pid = pid, .ppid = ppid, .exe = exe, .cmdline = cmdline, .stale = stale };
}

/// Does a maps file list code from a file under /usr that is gone?
fn mapsReplaced(maps: []const u8) bool {
    var lines = std.mem.splitScalar(u8, maps, '\n');
    while (lines.next()) |line| {
        if (!std.mem.endsWith(u8, line, deleted)) continue;
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        _ = it.next(); // addresses
        const perms = it.next() orelse continue;
        if (std.mem.indexOfScalar(u8, perms, 'x') == null) continue;
        const slash = std.mem.indexOfScalar(u8, line, '/') orelse continue;
        const path = line[slash..];
        if (std.mem.startsWith(u8, path, "/usr/") or std.mem.startsWith(u8, path, "/lib/")) return true;
    }
    return false;
}

/// The services that run a program of their own. A shell script as the command says nothing.
fn services(c: *Ctx) Allocator.Error![]const Service {
    var out: std.ArrayList(Service) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (service_dirs) |d| {
        for (try c.list(d)) |name| {
            // the first directory that has a service wins, as in dinit
            if ((try seen.getOrPut(c.arena, name)).found_existing) continue;
            const text = (try c.read("{s}/{s}", .{ d, name })) orelse continue;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |raw| {
                const line = std.mem.trim(u8, raw, " \t\r");
                if (!std.mem.startsWith(u8, line, "command")) continue;
                const rest = std.mem.trimStart(u8, line["command".len..], " \t");
                if (rest.len == 0 or (rest[0] != '=' and rest[0] != ':')) continue;
                var command: std.ArrayList(u8) = .empty;
                var words = std.mem.tokenizeAny(u8, rest[1..], " \t");
                while (words.next()) |w| {
                    if (command.items.len > 0) try command.append(c.arena, ' ');
                    try command.appendSlice(c.arena, w);
                }
                if (command.items.len > 0) try out.append(c.arena, .{ .name = name, .command = command.items });
            }
        }
    }
    return out.items;
}

fn program(command: []const u8) []const u8 {
    return command[0 .. std.mem.indexOfScalar(u8, command, ' ') orelse command.len];
}

/// The service this process is, or null.
fn serviceOf(list: []const Service, p: Process) ?[]const u8 {
    for (list) |s| if (std.mem.eql(u8, s.command, p.cmdline)) return s.name;
    // programs change their own command line (sshd does): then the program, if only one service runs it
    var found: ?[]const u8 = null;
    for (list) |s| {
        if (!std.mem.eql(u8, program(s.command), p.exe)) continue;
        if (found != null) return null;
        found = s.name;
    }
    return found;
}

/// A newer distribution kernel than the running one is installed.
fn newKernel(c: *Ctx) Allocator.Error!bool {
    const raw = (try c.read("/proc/sys/kernel/osrelease", .{})) orelse return false;
    const running = std.mem.trim(u8, raw, " \n");
    // a kernel somebody built themselves is theirs to manage
    if (std.mem.indexOf(u8, running, "-FenrirOS") == null) return false;
    var any = false;
    for (try c.list("/usr/lib/kernel-keep")) |name| {
        if (!std.mem.endsWith(u8, name, ".manifest")) continue;
        const text = (try c.read("/usr/lib/kernel-keep/{s}", .{name})) orelse continue;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const prefix = "usr/lib/modules/";
            if (!std.mem.startsWith(u8, line, prefix)) continue;
            const rest = line[prefix.len..];
            const rel = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
            if (std.mem.eql(u8, rel, running)) return false;
            any = true;
        }
    }
    return any;
}

pub fn run(arena: Allocator, io: Io, opts: Options, action: Action, out: *Io.Writer) Error!u8 {
    var c: Ctx = .{ .arena = arena, .io = io, .root = opts.root };
    if (std.mem.eql(u8, opts.root, "/") and !isRunningSystem()) {
        if (action == .list) try out.writeAll("This is not the running system (or you are not root): nothing to look at.\n");
        return 0;
    }

    var procs: std.AutoArrayHashMapUnmanaged(u32, Process) = .empty;
    for (try c.list("/proc")) |name| {
        const pid = std.fmt.parseInt(u32, name, 10) catch continue;
        if (try readProcess(&c, pid)) |p| try procs.put(arena, pid, p);
    }
    const known = try services(&c);

    var affected: std.StringArrayHashMapUnmanaged(void) = .empty;
    var others: std.ArrayList(Process) = .empty;
    var init_stale = false;
    for (procs.values()) |p| {
        if (!p.stale) continue;
        if (p.pid == 1) {
            init_stale = true;
            continue;
        }
        var q = p;
        var name = serviceOf(known, q);
        while (name == null) {
            const parent = procs.get(q.ppid) orelse break;
            if (parent.pid <= 1 or !std.mem.eql(u8, parent.exe, p.exe)) break;
            q = parent;
            name = serviceOf(known, q);
        }
        if (name) |n| try affected.put(arena, n, {}) else try others.append(arena, p);
    }
    const kernel = try newKernel(&c);

    const names = try arena.dupe([]const u8, affected.keys());
    std.mem.sort([]const u8, names, {}, less);
    std.mem.sort(Process, others.items, {}, byPid);

    const nothing = names.len == 0 and others.items.len == 0 and !init_stale and !kernel;
    switch (action) {
        .notice => {
            if (nothing) return 0;
            try out.print("dksysconf: {d} service(s) and {d} other process(es) still run replaced files{s}{s}. See: dksysconf restarts\n", .{
                names.len, others.items.len, if (init_stale) ", and so does init" else "", if (kernel) "; a newer kernel is installed" else "",
            });
        },
        .list => {
            if (nothing) try out.writeAll("Nothing needs a restart.\n");
            if (names.len > 0) {
                try out.writeAll("Services running replaced files (dinitctl restart NAME):\n");
                for (names) |n| try out.print("  {s}\n", .{n});
            }
            if (others.items.len > 0) {
                try out.writeAll("Other processes (close and start them again, or log out):\n");
                for (others.items) |p| try out.print("  {d}  {s}\n", .{ p.pid, p.exe });
            }
            if (init_stale) try out.writeAll("init (dinit) was replaced: reboot.\n");
            if (kernel) try out.writeAll("A newer kernel is installed: reboot to use it.\n");
        },
    }
    return 0;
}

fn byPid(_: void, a: Process, b: Process) bool {
    return a.pid < b.pid;
}

// ---- tests ------------------------------------------------------------------

const testing = std.testing;

test "services, their workers, other processes and a newer kernel" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const d = tmp.dir;
    const io = testing.io;

    const put = struct {
        fn put(dir: Io.Dir, path: []const u8, data: []const u8) !void {
            if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
            try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
        }
    }.put;
    try put(d, "usr/lib/dinit.d/sshd", "type = process\ncommand = /usr/sbin/sshd -D\n");
    try put(d, "etc/dinit.d/tty1", "command = /usr/sbin/agetty tty1\n");
    try put(d, "etc/dinit.d/tty2", "command = /usr/sbin/agetty tty2\n");
    try put(d, "proc/sys/kernel/osrelease", "7.3.5-FenrirOS\n");
    try put(d, "usr/lib/kernel-keep/linux.manifest", "boot/vmlinuz-7.3-FenrirOS\nusr/lib/modules/7.3.6-FenrirOS/modules.dep\n");

    const Fake = struct { pid: []const u8, ppid: []const u8, exe: []const u8, cmd: []const u8, maps: []const u8 };
    for ([_]Fake{
        .{ .pid = "10", .ppid = "1", .exe = "/usr/sbin/sshd (deleted)", .cmd = "sshd: /usr/sbin/sshd -D [listener]\x00", .maps = "" },
        .{ .pid = "11", .ppid = "10", .exe = "/usr/sbin/sshd (deleted)", .cmd = "sshd-session\x00", .maps = "" },
        .{ .pid = "12", .ppid = "11", .exe = "/usr/bin/bash", .cmd = "-bash\x00", .maps = "7f00-7f01 r-xp 0 08:01 5  /usr/lib/libreadline.so.8 (deleted)\n" },
        .{ .pid = "13", .ppid = "1", .exe = "/usr/sbin/agetty", .cmd = "/usr/sbin/agetty\x00tty2\x00", .maps = "7f00-7f01 r-xp 0 08:01 5  /usr/lib/libc.so (deleted)\n" },
        // data that is gone, and a memory file: neither is a replaced program
        .{ .pid = "14", .ppid = "1", .exe = "/usr/bin/quiet", .cmd = "quiet\x00", .maps = "7f00-7f01 r--p 0 08:01 5  /usr/lib/locale (deleted)\n7f02-7f03 rwxs 0 00:01 9  /memfd:x (deleted)\n" },
    }) |f| {
        const dir = try std.fmt.allocPrint(a, "proc/{s}", .{f.pid});
        try d.createDirPath(io, dir);
        try d.symLink(io, f.exe, try std.fmt.allocPrint(a, "{s}/exe", .{dir}), .{});
        try put(d, try std.fmt.allocPrint(a, "{s}/stat", .{dir}), try std.fmt.allocPrint(a, "{s} (x y) S {s} 0 0\n", .{ f.pid, f.ppid }));
        try put(d, try std.fmt.allocPrint(a, "{s}/cmdline", .{dir}), f.cmd);
        try put(d, try std.fmt.allocPrint(a, "{s}/maps", .{dir}), f.maps);
    }

    var out = Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    _ = try run(a, io, .{ .root = root }, .list, &out.writer);
    try testing.expectEqualStrings(
        \\Services running replaced files (dinitctl restart NAME):
        \\  sshd
        \\  tty2
        \\Other processes (close and start them again, or log out):
        \\  12  /usr/bin/bash
        \\A newer kernel is installed: reboot to use it.
        \\
    , out.written());

    out.clearRetainingCapacity();
    _ = try run(a, io, .{ .root = root }, .notice, &out.writer);
    try testing.expect(std.mem.indexOf(u8, out.written(), "2 service(s) and 1 other") != null);
}

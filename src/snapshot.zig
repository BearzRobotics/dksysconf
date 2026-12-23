// SPDX-License-Identifier: GPL-2.0-or-later
//! `dksysconf snapshot`: going back after a bad upgrade (spec section 15).
//!
//! This is the "packages" backend, the one that needs no particular file
//! system. A snapshot is a directory under /var/lib/dksysconf/snapshots/ID with
//!   installed   a copy of apk's database (/lib/apk/db/installed): every package and its version
//!   world       a copy of /etc/apk/world
//!   etc.tar     /etc as it was
//!   meta        when, and why (one `key=value` a line)
//! Restoring puts the packages back to the versions in `installed` (apk fetches
//! them from the cache or a repository: a version that no source has cannot be
//! restored, and the plan says so before anything changes), removes the ones
//! that were not there, restores the saved `world`, and unpacks /etc.tar.
//! It is not atomic and it does not touch /var, /home or /boot.
//! The btrfs and ZFS backends of the spec are not written yet.
//!
//! apk runs hook scripts (/etc/apk/commit_hooks.d) with only the stage name
//! ("pre-commit" or "post-commit", apk(8)), so the hook takes a snapshot of
//! everything before each transaction and does not know what will change.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Action = enum { create, list, restore, delete, prune, hook };

pub const Options = struct {
    /// The system to work on (tests use a directory standing for /).
    root: []const u8 = "/",
    dry_run: bool = false,
    /// restore: do it (without it, only the plan is printed).
    yes: bool = false,
    /// Seconds since the epoch; the caller reads the clock, so tests can fix it.
    now: i64 = 0,
};

pub const Config = struct {
    enabled: Enabled = .auto,
    keep: u32 = 5,
    on_failure: OnFailure = .warn,

    pub const Enabled = enum { auto, yes, no };
    pub const OnFailure = enum { warn, stop };
};

pub const Pkg = struct { name: []const u8, version: []const u8 };

pub const Plan = struct {
    /// Packages to bring back (missing now, or at another version), with the saved version.
    add: []const Pkg,
    /// Packages that were not installed then.
    del: []const []const u8,

    pub fn isEmpty(p: Plan) bool {
        return p.add.len == 0 and p.del.len == 0;
    }
};

const Error = Allocator.Error || Io.Writer.Error;

const dir_path = "/var/lib/dksysconf/snapshots";
const db_path = "/lib/apk/db/installed";
const world_path = "/etc/apk/world";
const config_path = "/etc/dksysconf/snapshots.toml";

/// The packages in an apk database file: records separated by a blank line,
/// each with a `P:` (name) and a `V:` (version) line.
pub fn parseInstalled(arena: Allocator, text: []const u8) Allocator.Error![]const Pkg {
    var out: std.ArrayList(Pkg) = .empty;
    var name: ?[]const u8 = null;
    var version: ?[]const u8 = null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) {
            if (name != null and version != null) try out.append(arena, .{ .name = name.?, .version = version.? });
            name = null;
            version = null;
            continue;
        }
        if (std.mem.startsWith(u8, line, "P:")) name = line[2..];
        if (std.mem.startsWith(u8, line, "V:")) version = line[2..];
    }
    // the last record may have no blank line after it
    if (name != null and version != null) try out.append(arena, .{ .name = name.?, .version = version.? });
    std.mem.sort(Pkg, out.items, {}, pkgLess);
    return out.items;
}

fn pkgLess(_: void, a: Pkg, b: Pkg) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn find(sorted: []const Pkg, name: []const u8) ?Pkg {
    var lo: usize = 0;
    var hi: usize = sorted.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, sorted[mid].name, name)) {
            .eq => return sorted[mid],
            .lt => lo = mid + 1,
            .gt => hi = mid,
        }
    }
    return null;
}

/// What to do to the system `now` to make it the system `saved`. Both are sorted by name.
pub fn plan(arena: Allocator, saved: []const Pkg, now: []const Pkg) Allocator.Error!Plan {
    var add: std.ArrayList(Pkg) = .empty;
    var del: std.ArrayList([]const u8) = .empty;
    for (saved) |s| {
        const c = find(now, s.name) orelse {
            try add.append(arena, s);
            continue;
        };
        if (!std.mem.eql(u8, c.version, s.version)) try add.append(arena, s);
    }
    for (now) |c| {
        if (find(saved, c.name) == null) try del.append(arena, c.name);
    }
    return .{ .add = add.items, .del = del.items };
}

/// The settings file: `key = value` lines, `#` comments, quotes around a value optional.
pub fn parseConfig(text: []const u8) Config {
    var c: Config = .{};
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        var val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (std.mem.indexOfScalar(u8, val, '#')) |h| {
            if (val.len == 0 or val[0] != '"') val = std.mem.trim(u8, val[0..h], " \t");
        }
        val = std.mem.trim(u8, val, "\"");
        if (std.mem.eql(u8, key, "enabled")) {
            c.enabled = std.meta.stringToEnum(Config.Enabled, val) orelse c.enabled;
        } else if (std.mem.eql(u8, key, "keep")) {
            c.keep = std.fmt.parseInt(u32, val, 10) catch c.keep;
        } else if (std.mem.eql(u8, key, "on_failure")) {
            c.on_failure = std.meta.stringToEnum(Config.OnFailure, val) orelse c.on_failure;
        }
    }
    return c;
}

/// "YYYYMMDD-HHMMSS" (UTC) of a time in seconds.
pub fn idOf(arena: Allocator, secs: i64) Allocator.Error![]const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(secs, 0)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d:0>4}{d:0>2}{d:0>2}-{d:0>2}{d:0>2}{d:0>2}", .{
        yd.year,                         @intFromEnum(md.month),          md.day_index + 1,
        ds.getHoursIntoDay(),            ds.getMinutesIntoHour(),         ds.getSecondsIntoMinute(),
    });
}

const Ctx = struct {
    arena: Allocator,
    io: Io,
    opts: Options,
    out: *Io.Writer,
    err: *Io.Writer,

    fn host(c: *Ctx, path: []const u8) Allocator.Error![]u8 {
        return std.fmt.allocPrint(c.arena, "{s}{s}", .{ std.mem.trimEnd(u8, c.opts.root, "/"), path });
    }

    fn read(c: *Ctx, path: []const u8, limit: usize) ?[]u8 {
        const p = c.host(path) catch return null;
        return Io.Dir.cwd().readFileAlloc(c.io, p, c.arena, .limited(limit)) catch null;
    }

    fn fail(c: *Ctx, comptime fmt: []const u8, args: anytype) Io.Writer.Error!void {
        try c.out.flush();
        try c.err.print("dksysconf: snapshot: " ++ fmt ++ "\n", args);
        try c.err.flush();
    }
};

fn config(c: *Ctx) Config {
    const text = c.read(config_path, 1 << 16) orelse return .{};
    return parseConfig(text);
}

/// Snapshot ids, oldest first (they sort as text because they are dates).
fn ids(c: *Ctx) Allocator.Error![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    const p = try c.host(dir_path);
    var dir = Io.Dir.cwd().openDir(c.io, p, .{ .iterate = true }) catch return &.{};
    defer dir.close(c.io);
    var it = dir.iterate();
    while (it.next(c.io) catch null) |e| {
        if (e.kind != .directory or e.name.len != 15 or e.name[8] != '-') continue;
        try names.append(c.arena, try c.arena.dupe(u8, e.name));
    }
    std.mem.sort([]const u8, names.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return names.items;
}

fn program(c: *Ctx, argv: []const []const u8) bool {
    var child = std.process.spawn(c.io, .{ .argv = argv }) catch return false;
    const term = child.wait(c.io) catch return false;
    return switch (term) {
        .exited => |code| code == 0,
        else => false,
    };
}

fn writeFile(c: *Ctx, dir: []const u8, name: []const u8, data: []const u8) bool {
    const p = std.fmt.allocPrint(c.arena, "{s}/{s}", .{ dir, name }) catch return false;
    Io.Dir.cwd().writeFile(c.io, .{ .sub_path = p, .data = data }) catch return false;
    return true;
}

const Made = union(enum) {
    /// The id of the snapshot just taken (or that would be, with --dry-run).
    made: []const u8,
    /// The package database is the same as in the newest snapshot: none needed.
    unchanged,
    /// Failed, and already reported.
    failed,
};

fn create(c: *Ctx, reason: []const u8) Error!Made {
    const installed = c.read(db_path, 256 << 20) orelse {
        try c.fail("cannot read {s}", .{db_path});
        return .failed;
    };
    const known = try ids(c);
    if (known.len > 0) {
        const last = try c.host(try std.fmt.allocPrint(c.arena, "{s}/{s}/installed", .{ dir_path, known[known.len - 1] }));
        if (Io.Dir.cwd().readFileAlloc(c.io, last, c.arena, .limited(256 << 20))) |prev| {
            if (std.mem.eql(u8, prev, installed)) return .unchanged;
        } else |_| {}
    }
    // two transactions in the same second must not share a directory: take the next free second
    var secs = c.opts.now;
    var id = try idOf(c.arena, secs);
    while (contains(known, id)) {
        secs += 1;
        id = try idOf(c.arena, secs);
    }
    if (c.opts.dry_run) {
        try c.out.print("would take snapshot {s}\n", .{id});
        return .{ .made = id };
    }
    const dir = try c.host(try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ dir_path, id }));
    Io.Dir.cwd().createDirPath(c.io, dir) catch {
        try c.fail("cannot make {s}", .{dir});
        return .failed;
    };
    const world = c.read(world_path, 1 << 20) orelse "";
    const meta = try std.fmt.allocPrint(c.arena, "time={d}\nreason={s}\nbackend=packages\npackages={d}\n", .{ c.opts.now, reason, (try parseInstalled(c.arena, installed)).len });
    const etc = try std.fmt.allocPrint(c.arena, "{s}/etc.tar", .{dir});
    const rootdir = try c.host("");
    const ok = writeFile(c, dir, "installed", installed) and writeFile(c, dir, "world", world) and
        program(c, &.{ "tar", "-C", if (rootdir.len == 0) "/" else rootdir, "-cf", etc, "etc" }) and
        // meta last: a snapshot without it is a half one
        writeFile(c, dir, "meta", meta);
    if (!ok) {
        Io.Dir.cwd().deleteTree(c.io, dir) catch {};
        try c.fail("could not take snapshot {s}", .{id});
        return .failed;
    }
    return .{ .made = id };
}

fn contains(set: []const []const u8, id: []const u8) bool {
    for (set) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

fn prune(c: *Ctx, keep: u32) Error!void {
    const known = try ids(c);
    if (known.len <= keep) return;
    for (known[0 .. known.len - keep]) |id| try remove(c, id);
}

fn remove(c: *Ctx, id: []const u8) Error!void {
    const dir = try c.host(try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ dir_path, id }));
    if (c.opts.dry_run) {
        try c.out.print("would delete snapshot {s}\n", .{id});
        return;
    }
    Io.Dir.cwd().deleteTree(c.io, dir) catch try c.fail("cannot delete {s}", .{dir});
}

fn valid(c: *Ctx, id: []const u8) bool {
    if (id.len != 15 or id[8] != '-') return false;
    for (id, 0..) |ch, i| {
        if (i == 8) continue;
        if (!std.ascii.isDigit(ch)) return false;
    }
    const p = std.fmt.allocPrint(c.arena, "{s}/{s}/meta", .{ dir_path, id }) catch return false;
    return c.read(p, 1 << 16) != null;
}

fn metaValue(meta: []const u8, key: []const u8) []const u8 {
    var lines = std.mem.splitScalar(u8, meta, '\n');
    while (lines.next()) |l| {
        if (l.len > key.len and l[key.len] == '=' and std.mem.startsWith(u8, l, key)) return l[key.len + 1 ..];
    }
    return "";
}

fn list(c: *Ctx) Error!u8 {
    const known = try ids(c);
    if (known.len == 0) {
        try c.out.writeAll("No snapshots.\n");
        return 0;
    }
    for (known) |id| {
        const meta = c.read(try std.fmt.allocPrint(c.arena, "{s}/{s}/meta", .{ dir_path, id }), 1 << 16) orelse {
            try c.out.print("{s}  (incomplete: no meta file)\n", .{id});
            continue;
        };
        try c.out.print("{s}  {s}  {s} packages  {s}\n", .{ id, metaValue(meta, "backend"), metaValue(meta, "packages"), metaValue(meta, "reason") });
    }
    return 0;
}

fn restore(c: *Ctx, id: []const u8) Error!u8 {
    if (!valid(c, id)) {
        try c.fail("no snapshot '{s}' (see: dksysconf snapshot list)", .{id});
        return 1;
    }
    const base = try std.fmt.allocPrint(c.arena, "{s}/{s}", .{ dir_path, id });
    const saved_text = c.read(try std.fmt.allocPrint(c.arena, "{s}/installed", .{base}), 256 << 20) orelse {
        try c.fail("snapshot {s} has no package list", .{id});
        return 1;
    };
    const now_text = c.read(db_path, 256 << 20) orelse {
        try c.fail("cannot read {s}", .{db_path});
        return 1;
    };
    const p = try plan(c.arena, try parseInstalled(c.arena, saved_text), try parseInstalled(c.arena, now_text));
    try c.out.print("Going back to snapshot {s}:\n", .{id});
    for (p.add) |a| try c.out.print("  install {s}={s}\n", .{ a.name, a.version });
    for (p.del) |d| try c.out.print("  remove  {s}\n", .{d});
    if (p.isEmpty()) try c.out.writeAll("  no package differs\n");
    try c.out.writeAll("  restore /etc (not the account files: passwd, shadow, group, gshadow)\n");
    if (!c.opts.yes or c.opts.dry_run) {
        try c.out.writeAll(if (c.opts.dry_run) "Nothing was changed (--dry-run).\n" else "Nothing was changed. Run it again with --yes to do this.\n");
        return 0;
    }
    try c.out.flush();

    const rootdir = try c.host("");
    const r = if (rootdir.len == 0) "/" else rootdir;
    // 1. the packages. `apk add NAME=VERSION` writes the exact version into the world file; the
    // saved world file is put back afterwards.
    if (p.add.len > 0) {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(c.arena, &.{ "apk", "--root", r, "add", "--no-interactive" });
        for (p.add) |a| try argv.append(c.arena, try std.fmt.allocPrint(c.arena, "{s}={s}", .{ a.name, a.version }));
        if (!program(c, argv.items)) {
            try c.fail("apk could not install the saved versions (is every one in the cache or a repository?); nothing else was changed", .{});
            return 1;
        }
    }
    if (p.del.len > 0) {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(c.arena, &.{ "apk", "--root", r, "del", "--no-interactive" });
        try argv.appendSlice(c.arena, p.del);
        if (!program(c, argv.items)) {
            try c.fail("apk could not remove the packages that were not there; /etc was not restored", .{});
            return 1;
        }
    }
    // 2. the world file, then /etc
    const world = c.read(try std.fmt.allocPrint(c.arena, "{s}/world", .{base}), 1 << 20) orelse "";
    Io.Dir.cwd().writeFile(c.io, .{ .sub_path = try c.host(world_path), .data = world }) catch {
        try c.fail("cannot write {s}", .{world_path});
        return 1;
    };
    const tar = try c.host(try std.fmt.allocPrint(c.arena, "{s}/etc.tar", .{base}));
    if (!program(c, &.{ "tar", "-C", r, "-xf", tar, "--exclude=etc/passwd", "--exclude=etc/shadow", "--exclude=etc/group", "--exclude=etc/gshadow", "--exclude=etc/passwd-", "--exclude=etc/shadow-", "--exclude=etc/group-" })) {
        try c.fail("packages are back, but /etc could not be unpacked from {s}", .{tar});
        return 1;
    }
    try c.out.print("Done. The system is as snapshot {s} had it (packages and /etc). Restart what runs the old files, and reboot if the kernel changed.\n", .{id});
    return 0;
}

pub fn run(arena: Allocator, io: Io, opts: Options, action: Action, arg: ?[]const u8, out: *Io.Writer, err: *Io.Writer) Error!u8 {
    var c: Ctx = .{ .arena = arena, .io = io, .opts = opts, .out = out, .err = err };
    const cfg = config(&c);
    switch (action) {
        .list => return list(&c),
        .create => {
            switch (try create(&c, arg orelse "by hand")) {
                .made => |id| try out.print("Snapshot {s} taken.\n", .{id}),
                .unchanged => try out.writeAll("No snapshot taken: the packages are the same as in the newest one.\n"),
                .failed => return 1,
            }
            return 0;
        },
        .delete => {
            const id = arg orelse {
                try c.fail("delete needs a snapshot id", .{});
                return 2;
            };
            if (!valid(&c, id)) {
                try c.fail("no snapshot '{s}'", .{id});
                return 1;
            }
            try remove(&c, id);
            return 0;
        },
        .prune => {
            try prune(&c, cfg.keep);
            return 0;
        },
        .restore => {
            const id = arg orelse blk: {
                const known = try ids(&c);
                if (known.len == 0) {
                    try c.fail("there are no snapshots", .{});
                    return 1;
                }
                break :blk known[known.len - 1];
            };
            return restore(&c, id);
        },
        // what apk runs: `dksysconf snapshot hook pre-commit|post-commit`
        .hook => {
            if (cfg.enabled == .no) return 0;
            const stage = arg orelse return 0;
            if (std.mem.eql(u8, stage, "pre-commit")) {
                // a failure is reported; with on_failure = stop it also stops apk (a non-zero exit)
                if (try create(&c, "before an apk transaction") == .failed and cfg.on_failure == .stop) return 1;
            } else if (std.mem.eql(u8, stage, "post-commit")) {
                try prune(&c, cfg.keep);
            }
            return 0;
        },
    }
}

const testing = std.testing;

test "the packages in an apk database" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const text =
        "C:Q1abc=\nP:musl\nV:1.2.5-r3\nA:x86_64\n\nC:Q1def=\nP:apk-tools\nV:3.0.12-r2\n\nP:no-version\n\nP:zlib\nV:1.3-r1\n";
    const pkgs = try parseInstalled(arena.allocator(), text);
    try testing.expectEqual(@as(usize, 3), pkgs.len);
    try testing.expectEqualStrings("apk-tools", pkgs[0].name);
    try testing.expectEqualStrings("1.2.5-r3", pkgs[1].version);
    try testing.expectEqualStrings("zlib", pkgs[2].name);
}

test "the plan to go back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saved = try parseInstalled(a, "P:a\nV:1\n\nP:b\nV:1\n\nP:c\nV:1\n");
    const now = try parseInstalled(a, "P:a\nV:1\n\nP:b\nV:2\n\nP:d\nV:1\n");
    const p = try plan(a, saved, now);
    try testing.expectEqual(@as(usize, 2), p.add.len); // b back to 1, c reinstalled
    try testing.expectEqualStrings("b", p.add[0].name);
    try testing.expectEqualStrings("1", p.add[0].version);
    try testing.expectEqualStrings("c", p.add[1].name);
    try testing.expectEqual(@as(usize, 1), p.del.len);
    try testing.expectEqualStrings("d", p.del[0]);
    try testing.expect((try plan(a, saved, saved)).isEmpty());
}

test "the settings file" {
    const c = parseConfig("# snapshots\nenabled = \"no\"\nkeep = 9  # nine\non_failure = \"stop\"\n");
    try testing.expectEqual(Config.Enabled.no, c.enabled);
    try testing.expectEqual(@as(u32, 9), c.keep);
    try testing.expectEqual(Config.OnFailure.stop, c.on_failure);
    const d = parseConfig("keep = lots\nenabled = maybe\n");
    try testing.expectEqual(@as(u32, 5), d.keep);
    try testing.expectEqual(Config.Enabled.auto, d.enabled);
}

test "an id is the date" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectEqualStrings("20261223-130800", try idOf(arena.allocator(), 1798031280));
}

test "create, list, prune, and the plan from a saved snapshot, in a scratch root" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try tmp.dir.createDirPath(testing.io, "lib/apk/db");
    try tmp.dir.createDirPath(testing.io, "etc/apk");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/apk/db/installed", .data = "P:a\nV:1\n\nP:b\nV:1\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/apk/world", .data = "a\nb\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/hostname", .data = "one\n" });

    var ob: Io.Writer.Allocating = .init(a);
    var eb: Io.Writer.Allocating = .init(a);
    const t0: i64 = 1798031280;
    try testing.expectEqual(@as(u8, 0), try run(a, testing.io, .{ .root = root, .now = t0 }, .create, "test", &ob.writer, &eb.writer));
    try testing.expect(std.mem.indexOf(u8, ob.written(), "Snapshot 20261223-130800 taken") != null);

    // nothing changed: no second snapshot
    ob.clearRetainingCapacity();
    _ = try run(a, testing.io, .{ .root = root, .now = t0 + 60 }, .create, "again", &ob.writer, &eb.writer);
    try testing.expect(std.mem.indexOf(u8, ob.written(), "No snapshot taken") != null);

    // an upgrade, then a second snapshot
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "lib/apk/db/installed", .data = "P:a\nV:2\n\nP:b\nV:1\n\nP:n\nV:1\n" });
    _ = try run(a, testing.io, .{ .root = root, .now = t0 + 120 }, .create, "after", &ob.writer, &eb.writer);
    ob.clearRetainingCapacity();
    _ = try run(a, testing.io, .{ .root = root }, .list, null, &ob.writer, &eb.writer);
    try testing.expect(std.mem.indexOf(u8, ob.written(), "20261223-130800") != null);
    try testing.expect(std.mem.indexOf(u8, ob.written(), "20261223-131000") != null);

    // the plan back to the first one lists a=1 and removes n; nothing changes without --yes
    ob.clearRetainingCapacity();
    try testing.expectEqual(@as(u8, 0), try run(a, testing.io, .{ .root = root }, .restore, "20261223-130800", &ob.writer, &eb.writer));
    try testing.expect(std.mem.indexOf(u8, ob.written(), "install a=1") != null);
    try testing.expect(std.mem.indexOf(u8, ob.written(), "remove  n") != null);
    try testing.expect(std.mem.indexOf(u8, ob.written(), "Nothing was changed") != null);

    // a snapshot id that does not exist
    try testing.expectEqual(@as(u8, 1), try run(a, testing.io, .{ .root = root }, .restore, "20990101-000000", &ob.writer, &eb.writer));

    // prune keeps the newest `keep` (5 by default: both stay), delete removes one
    try tmp.dir.createDirPath(testing.io, "etc/dksysconf");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/dksysconf/snapshots.toml", .data = "keep = 1\n" });
    _ = try run(a, testing.io, .{ .root = root }, .prune, null, &ob.writer, &eb.writer);
    ob.clearRetainingCapacity();
    _ = try run(a, testing.io, .{ .root = root }, .list, null, &ob.writer, &eb.writer);
    try testing.expect(std.mem.indexOf(u8, ob.written(), "20261223-130800") == null);
    try testing.expect(std.mem.indexOf(u8, ob.written(), "20261223-131000") != null);
}

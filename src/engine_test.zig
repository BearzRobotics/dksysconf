// SPDX-License-Identifier: GPL-2.0-or-later
//! End to end: a scratch root, rule files, stub programs, the real engine
//! (spec section 10, DKS-050). Programs run on the host with `no_chroot`; the
//! stubs are `/bin/sh -c` one-liners that append to a marker file.

const std = @import("std");
const engine = @import("engine.zig");
const loader = @import("loader.zig");
const fsinfo = @import("fsinfo.zig");
const state = @import("state.zig");
const linux = std.os.linux;
const testing = std.testing;
const Io = std.Io;

const Fixture = struct {
    tmp: testing.TmpDir,
    root: []u8,
    arena: std.heap.ArenaAllocator,
    out: Io.Writer.Allocating,
    err: Io.Writer.Allocating,

    fn init() !*Fixture {
        const f = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(f);
        f.tmp = testing.tmpDir(.{});
        errdefer f.tmp.cleanup();
        const real = try f.tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(real);
        f.root = try testing.allocator.dupe(u8, real);
        f.arena = std.heap.ArenaAllocator.init(testing.allocator);
        f.out = Io.Writer.Allocating.init(testing.allocator);
        f.err = Io.Writer.Allocating.init(testing.allocator);
        // The rule directory must not be group-writable (umask 002 would make it so).
        try f.tmp.dir.createDirPath(testing.io, "usr/lib/dksysconf/rules.d");
        try f.chmod("/usr/lib/dksysconf/rules.d", 0o755);
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.out.deinit();
        f.err.deinit();
        f.arena.deinit();
        testing.allocator.free(f.root);
        f.tmp.cleanup();
        testing.allocator.destroy(f);
    }

    fn chmod(f: *Fixture, path: []const u8, mode: u32) !void {
        const full = try std.fmt.allocPrintSentinel(testing.allocator, "{s}{s}", .{ f.root, path }, 0);
        defer testing.allocator.free(full);
        if (linux.errno(linux.chmod(full.ptr, mode)) != .SUCCESS) return error.ChmodFailed;
    }

    /// A rule file; `%R` in the text stands for the root.
    fn rules(f: *Fixture, name: []const u8, text: []const u8) !void {
        const body = try std.mem.replaceOwned(u8, testing.allocator, text, "%R", f.root);
        defer testing.allocator.free(body);
        const rel = try std.fmt.allocPrint(testing.allocator, "usr/lib/dksysconf/rules.d/{s}", .{name});
        defer testing.allocator.free(rel);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = body });
        const abs = try std.fmt.allocPrint(testing.allocator, "/{s}", .{rel});
        defer testing.allocator.free(abs);
        try f.chmod(abs, 0o644);
    }

    fn file(f: *Fixture, rel: []const u8, data: []const u8) !void {
        if (std.fs.path.dirname(rel)) |d| try f.tmp.dir.createDirPath(testing.io, d);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = rel, .data = data });
    }

    fn engineFor(f: *Fixture, opts: engine.Options) !engine.Engine {
        var o = opts;
        o.root = f.root;
        o.no_chroot = true;
        o.required_uid = linux.getuid();
        var e: engine.Engine = .{ .gpa = testing.allocator, .arena = f.arena.allocator(), .io = testing.io, .opts = o, .out = &f.out.writer, .err = &f.err.writer };
        try e.load();
        return e;
    }

    fn read(f: *Fixture, rel: []const u8) ![]u8 {
        return f.tmp.dir.readFileAlloc(testing.io, rel, testing.allocator, .limited(1 << 20)) catch |e| switch (e) {
            error.FileNotFound => return testing.allocator.dupe(u8, ""),
            else => return e,
        };
    }

    fn errText(f: *Fixture) []const u8 {
        return f.err.written();
    }
};

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn expectHas(hay: []const u8, needle: []const u8) !void {
    if (!has(hay, needle)) {
        std.debug.print("expected to find '{s}' in:\n{s}\n", .{ needle, hay });
        return error.TestExpectedText;
    }
}

const two_tasks =
    \\[[task]]
    \\name = "second"
    \\after = ["first"]
    \\run = ["/bin/sh", "-c", "echo second >> %R/marker"]
    \\[[task]]
    \\name = "first"
    \\run = ["/bin/sh", "-c", "echo first >> %R/marker"]
    \\
;

test "run --all runs in order, records state, check goes from 3 to 0, a second run still works" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.rules("a.toml", two_tasks);

    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_due, try e.check()); // never run

    try testing.expectEqual(engine.exit_ok, try e.run(.all));
    const m = try f.read("marker");
    defer testing.allocator.free(m);
    try testing.expectEqualStrings("first\nsecond\n", m);
    try expectHas(f.errText(), "first: ok");
    try expectHas(f.errText(), "second: ok");

    var e2 = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e2.check()); // DKS-052

    // idempotent: running again changes nothing that matters
    try testing.expectEqual(engine.exit_ok, try e2.run(.all));
    try testing.expectEqual(engine.exit_ok, try e2.check());

    // the log has what the programs and the engine wrote
    const log = try f.read("var/log/dksysconf.log");
    defer testing.allocator.free(log);
    try expectHas(log, "== first: /bin/sh -c");
}

test "dry run prints and writes nothing" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.rules("a.toml", two_tasks);
    var e = try f.engineFor(.{ .dry_run = true });
    try testing.expectEqual(engine.exit_ok, try e.run(.all));
    try expectHas(f.errText(), "first: would run: /bin/sh -c");
    const m = try f.read("marker");
    defer testing.allocator.free(m);
    try testing.expectEqual(@as(usize, 0), m.len);
    try testing.expect(!fsinfo.exists(try std.fmt.allocPrint(f.arena.allocator(), "{s}/var/lib/dksysconf/first.toml", .{f.root})));
    try testing.expect(!fsinfo.exists(try std.fmt.allocPrint(f.arena.allocator(), "{s}/var/log/dksysconf.log", .{f.root})));
}

test "failure: the rest still runs; fatal skips what comes after" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.rules("a.toml",
        \\[[task]]
        \\name = "a-bad"
        \\run = ["/bin/sh", "-c", "echo oops; exit 4"]
        \\[[task]]
        \\name = "b-good"
        \\after = ["a-bad"]
        \\run = ["/bin/true"]
        \\
    );
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_failed, try e.run(.all));
    try expectHas(f.errText(), "a-bad: FAILED (exit 4, see /var/log/dksysconf.log)");
    try expectHas(f.errText(), "b-good: ok");
    const st = (try state.read(testing.allocator, f.arena.allocator(), testing.io, f.root, "a-bad")).?;
    try testing.expectEqual(state.Result.failed, st.result);
    try testing.expectEqual(@as(i32, 4), st.exit_status);
    // a failed task is due again, and `run NAME` retries just it
    var e2 = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_due, try e2.check());
    try expectHas(f.out.written(), "a-bad: due (failed last time)");

    const g = try Fixture.init();
    defer g.deinit();
    try g.rules("a.toml",
        \\[[task]]
        \\name = "a-fatal"
        \\failure = "fatal"
        \\run = ["/bin/false"]
        \\[[task]]
        \\name = "b-after"
        \\after = ["a-fatal"]
        \\run = ["/bin/sh", "-c", "echo ran >> %R/marker"]
        \\
    );
    var ge = try g.engineFor(.{});
    try testing.expectEqual(engine.exit_failed, try ge.run(.all));
    try expectHas(g.errText(), "b-after: skipped (an earlier task failed fatally: a-fatal)");
    const m = try g.read("marker");
    defer testing.allocator.free(m);
    try testing.expectEqual(@as(usize, 0), m.len);
}

test "a missing needs is skipped, not failed; disabled is skipped; online is skipped in another root" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.rules("a.toml",
        \\[[task]]
        \\name = "needs-tool"
        \\needs = ["/usr/bin/not-installed"]
        \\run = ["/bin/false"]
        \\[[task]]
        \\name = "off"
        \\disabled = true
        \\run = ["/bin/false"]
        \\[[task]]
        \\name = "live"
        \\online = true
        \\run = ["/bin/false"]
        \\
    );
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e.run(.all));
    try testing.expect(!has(f.errText(), "skipped")); // not asked for by name: nothing is said
    var loud = try f.engineFor(.{ .verbose = true });
    try testing.expectEqual(engine.exit_ok, try loud.run(.all));
    try expectHas(f.errText(), "off: skipped (disabled)");
    var named = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try named.run(.{ .names = &.{ "needs-tool", "off", "live" } }));
    try expectHas(f.errText(), "needs-tool: skipped (not installed)");
    try expectHas(f.errText(), "off: skipped (disabled)");
    try expectHas(f.errText(), "live: skipped (needs a running system)");
    var e2 = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e2.check()); // nothing is due
}

test "dirs: append and each, through --trigger, with the icon-theme filter" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.file("usr/share/fonts/TTF/a.ttf", "x");
    try f.file("usr/share/fonts/OTF/b.otf", "x");
    try f.file("usr/share/icons/hicolor/index.theme", "x");
    try f.file("usr/share/icons/not-a-theme/readme", "x");
    try f.rules("a.toml",
        \\[[task]]
        \\name = "font-cache"
        \\when = ["/usr/share/fonts", "/usr/share/fonts/*"]
        \\dirs = "append"
        \\run = ["/bin/sh", "-c", "echo \"fonts: $@\" >> %R/marker", "x"]
        \\[[task]]
        \\name = "icon-cache"
        \\when = ["/usr/share/icons/*"]
        \\dirs = "each"
        \\run = ["/bin/sh", "-c", "echo \"icons: $1\" >> %R/marker", "x"]
        \\
    );
    var e = try f.engineFor(.{ .verbose = true });
    try testing.expectEqual(engine.exit_ok, try e.run(.{ .trigger = &.{ "/usr/share/fonts/TTF", "/usr/share/icons/hicolor", "/usr/share/icons/not-a-theme", "/usr/share/icons/gone", "/etc/unrelated" } }));
    const m = try f.read("marker");
    defer testing.allocator.free(m);
    try expectHas(m, "fonts: /usr/share/fonts/TTF\n");
    try expectHas(m, "icons: /usr/share/icons/hicolor\n");
    try testing.expect(!has(m, "not-a-theme"));
    try testing.expect(!has(m, "gone"));
    try testing.expect(!has(m, "OTF")); // not named by the trigger

    // a trigger whose directories do not exist: skipped, still success
    var e2 = try f.engineFor(.{ .verbose = true });
    try testing.expectEqual(engine.exit_ok, try e2.run(.{ .trigger = &.{"/usr/share/icons/gone"} }));
    try expectHas(f.errText(), "icon-cache: skipped (nothing to do)");

    // --all expands the patterns: every font directory, every real theme
    var e3 = try f.engineFor(.{ .verbose = true });
    try testing.expectEqual(engine.exit_ok, try e3.run(.all));
    const m2 = try f.read("marker");
    defer testing.allocator.free(m2);
    try expectHas(m2, "fonts: /usr/share/fonts /usr/share/fonts/OTF /usr/share/fonts/TTF\n");

    // nothing names this directory: not an error
    var e4 = try f.engineFor(.{ .verbose = true });
    try testing.expectEqual(engine.exit_ok, try e4.run(.{ .trigger = &.{"/nowhere"} }));
}

test "a directory changed after the last run makes the task due again" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.file("usr/share/mime/a.xml", "x");
    try f.rules("a.toml",
        \\[[task]]
        \\name = "mime"
        \\when = ["/usr/share/mime"]
        \\dirs = "append"
        \\run = ["/bin/true"]
        \\
    );
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e.run(.all));
    var e2 = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e2.check());

    // File times come from a coarse kernel clock (a few ms behind); a change in the same tick
    // as the end of a run is not seen. Nothing installs a package that fast, so the test waits.
    const pause: linux.timespec = .{ .sec = 0, .nsec = 50 * std.time.ns_per_ms };
    _ = linux.nanosleep(&pause, null);
    try f.file("usr/share/mime/new.xml", "y"); // a package installed a file
    var e3 = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_due, try e3.check());
    try expectHas(f.out.written(), "mime: due (/usr/share/mime changed)");
}

test "run NAME: unknown name is a usage error; a named task runs alone" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.rules("a.toml", two_tasks);
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_usage, try e.run(.{ .names = &.{"nope"} }));
    try testing.expectEqual(engine.exit_ok, try e.run(.{ .names = &.{"first"} }));
    const m = try f.read("marker");
    defer testing.allocator.free(m);
    try testing.expectEqualStrings("first\n", m);
}

test "a rule error costs only its task and makes the exit status 2" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.rules("a.toml",
        \\[[task]]
        \\name = "good"
        \\run = ["/bin/true"]
        \\[[task]]
        \\name = "bad"
        \\run = ["relative"]
        \\
    );
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_usage, try e.run(.all));
    try expectHas(f.errText(), "good: ok");
    try expectHas(f.errText(), "a.toml:4: task bad: run[0] 'relative' is not an absolute path");
    var e2 = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_usage, try e2.check());
}

test "an ordering cycle refuses its members" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.rules("a.toml",
        \\[[task]]
        \\name = "x"
        \\after = ["y"]
        \\run = ["/bin/true"]
        \\[[task]]
        \\name = "y"
        \\after = ["x"]
        \\run = ["/bin/true"]
        \\[[task]]
        \\name = "z"
        \\run = ["/bin/true"]
        \\
    );
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_usage, try e.run(.all));
    try expectHas(f.errText(), "z: ok");
    try expectHas(f.errText(), "ordering cycle");
    try testing.expect(!has(f.errText(), "x: ok"));
}

test "a second instance gives up when the lock is held" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.rules("a.toml", two_tasks);
    try f.tmp.dir.createDirPath(testing.io, "var/lib/dksysconf");
    const lock = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/var/lib/dksysconf/lock", .{f.root}, 0);
    defer testing.allocator.free(lock);
    const fd: linux.fd_t = @intCast(linux.open(lock.ptr, .{ .ACCMODE = .RDWR, .CREAT = true }, 0o600));
    defer _ = linux.close(fd);
    try testing.expectEqual(@as(usize, 0), linux.flock(fd, 2 | 4));

    var e = try f.engineFor(.{ .lock_wait_s = 0 });
    try testing.expectEqual(engine.exit_failed, try e.run(.all));
    try expectHas(f.errText(), "another instance is running");
    try expectHas(f.errText(), "giving up");
    const m = try f.read("marker");
    defer testing.allocator.free(m);
    try testing.expectEqual(@as(usize, 0), m.len);
}

test "list, status and show print what they should" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.rules("a.toml", two_tasks);
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e.list(true));
    const first_pos = std.mem.indexOf(u8, f.out.written(), "first").?;
    const second_pos = std.mem.indexOf(u8, f.out.written(), "second").?;
    try testing.expect(first_pos < second_pos);
    try expectHas(f.out.written(), "due (never run)");
    try testing.expectEqual(engine.exit_ok, try e.show("second"));
    try expectHas(f.out.written(), "after:       first");
    try testing.expectEqual(engine.exit_usage, try e.show("nope"));
}

test "a task that writes into its own watched directory is not due afterwards" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.file("usr/share/schemas/a.xml", "x");
    try f.rules("a.toml",
        \\[[task]]
        \\name = "schemas"
        \\when = ["/usr/share/schemas"]
        \\run = ["/bin/sh", "-c", "echo compiled > %R/usr/share/schemas/gschemas.compiled"]
        \\
    );
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e.run(.all));
    var e2 = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e2.check());
}

test "every shipped rule file is valid, with unique names" {
    const rule = @import("rule.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // `zig build test` runs from the project root.
    var dir = try Io.Dir.cwd().openDir(testing.io, "rules.d", .{ .iterate = true });
    defer dir.close(testing.io);
    var result: rule.Result = .{};
    var files: usize = 0;
    var it = dir.iterate();
    while (try it.next(testing.io)) |e| {
        if (!std.mem.endsWith(u8, e.name, ".toml")) continue;
        files += 1;
        const text = try dir.readFileAlloc(testing.io, e.name, testing.allocator, .limited(1 << 20));
        defer testing.allocator.free(text);
        try rule.parseText(testing.allocator, a, text, try a.dupe(u8, e.name), &result);
    }
    for (result.issues.items) |i| std.debug.print("{s}:{d}: {s}\n", .{ i.file, i.line, i.message });
    try testing.expectEqual(@as(usize, 0), result.issues.items.len);
    try testing.expect(files >= 5);
    try testing.expect(result.tasks.items.len >= 20);
    for (result.tasks.items, 0..) |t, i| {
        for (result.tasks.items[i + 1 ..]) |u| try testing.expect(!std.mem.eql(u8, t.name, u.name));
        // every `after`/`before` names a task that exists
        for ([_][]const []const u8{ t.after, t.before }) |names| for (names) |n| {
            var found = false;
            for (result.tasks.items) |u| if (std.mem.eql(u8, u.name, n)) {
                found = true;
            };
            if (!found) std.debug.print("{s}: ordering names unknown task {s}\n", .{ t.name, n });
            try testing.expect(found);
        };
    }
}

test "the examples in dksysconf.rule(5) are valid rules" {
    const rule = @import("rule.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const page = try Io.Dir.cwd().readFileAlloc(testing.io, "docs/manpage/dksysconf.rule.5.md", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(page);

    // An example is a run of lines indented by four spaces that starts with [[task]].
    var block: std.ArrayList(u8) = .empty;
    var examples: usize = 0;
    var result: rule.Result = .{};
    var lines = std.mem.splitScalar(u8, page, '\n');
    while (true) {
        const line = lines.next();
        const indented = line != null and std.mem.startsWith(u8, line.?, "    ");
        if (indented) {
            try block.appendSlice(a, line.?[4..]);
            try block.append(a, '\n');
            continue;
        }
        if (std.mem.startsWith(u8, block.items, "[[task]]") or std.mem.startsWith(u8, block.items, "[[path]]") or std.mem.startsWith(u8, block.items, "[[member]]")) {
            examples += 1;
            try rule.parseText(testing.allocator, a, block.items, "example", &result);
        }
        block.clearRetainingCapacity();
        if (line == null) break;
    }
    for (result.issues.items) |i| std.debug.print("example {d}: {s}\n", .{ i.line, i.message });
    try testing.expectEqual(@as(usize, 0), result.issues.items.len);
    try testing.expect(examples >= 8);
}

// ---- [[path]] and [[member]] (spec 4.1) ----
// These tests never reach a live `setcap` or `usermod`: with `no_chroot` they would run the host's.

fn accountFiles(f: *Fixture) !void {
    const a = f.arena.allocator();
    const passwd = try std.fmt.allocPrint(a, "me:x:{d}:{d}::/:/bin/sh\nqemu:x:130:130::/:/bin/false\nroot:x:0:0::/:/bin/sh\n", .{ linux.getuid(), linux.getgid() });
    try f.file("etc/passwd", passwd);
    const group = try std.fmt.allocPrint(a, "mygroup:x:{d}:me\nkvm:x:36:qemu\nwheel:x:10:\n", .{linux.getgid()});
    try f.file("etc/group", group);
}

fn modeOf(f: *Fixture, rel: []const u8) !u16 {
    const full = try std.fmt.allocPrint(f.arena.allocator(), "{s}/{s}", .{ f.root, rel });
    return (try fsinfo.stat(full, true)).mode;
}

test "path: check reports a wrong mode, run fixes it, check is quiet, a second run changes nothing" {
    const f = try Fixture.init();
    defer f.deinit();
    try accountFiles(f);
    try f.file("usr/libexec/helper", "x");
    try f.chmod("/usr/libexec/helper", 0o755);
    try f.rules("p.toml",
        \\[[path]]
        \\name = "helper"
        \\path = "/usr/libexec/helper"
        \\owner = "me"
        \\group = "mygroup"
        \\mode = "4750"
        \\
    );
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_due, try e.check());
    try expectHas(f.out.written(), "helper: due (mode is 0755, want 4750)");

    var e2 = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e2.run(.all));
    try expectHas(f.errText(), "helper: ok (fixed: mode is 0755, want 4750)");
    try testing.expectEqual(@as(u16, 0o4750), try modeOf(f, "usr/libexec/helper"));

    var e3 = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e3.check());
    // repair means: someone changes it back (an upgrade), check sees it, run fixes it again
    try f.chmod("/usr/libexec/helper", 0o777);
    var e4 = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_due, try e4.check());
    try testing.expectEqual(engine.exit_ok, try e4.run(.all));
    try testing.expectEqual(@as(u16, 0o4750), try modeOf(f, "usr/libexec/helper"));
    // already right: ok with no "fixed"
    f.err.clearRetainingCapacity();
    var e5 = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e5.run(.all));
    try expectHas(f.errText(), "helper: ok\n");
}

test "path: dry run changes nothing; missing is skipped; a link and an unknown user fail" {
    const f = try Fixture.init();
    defer f.deinit();
    try accountFiles(f);
    try f.file("usr/bin/tool", "x");
    try f.chmod("/usr/bin/tool", 0o755);
    try f.file("usr/bin/real", "x");
    try f.tmp.dir.symLink(testing.io, "real", "usr/bin/link", .{});
    const real_before = try modeOf(f, "usr/bin/real");
    try f.rules("p.toml",
        \\[[path]]
        \\name = "a-dry"
        \\path = "/usr/bin/tool"
        \\mode = "0700"
        \\[[path]]
        \\name = "b-missing"
        \\path = "/usr/bin/not-there"
        \\mode = "0700"
        \\[[path]]
        \\name = "c-link"
        \\path = "/usr/bin/link"
        \\mode = "0700"
        \\[[path]]
        \\name = "d-ghost"
        \\path = "/usr/bin/real"
        \\owner = "ghost"
        \\
    );
    var d = try f.engineFor(.{ .dry_run = true, .verbose = true });
    _ = try d.run(.all);
    try expectHas(f.errText(), "a-dry: would fix /usr/bin/tool: mode is 0755, want 0700");
    try testing.expectEqual(@as(u16, 0o755), try modeOf(f, "usr/bin/tool"));

    var e = try f.engineFor(.{ .verbose = true });
    try testing.expectEqual(engine.exit_failed, try e.run(.all));
    try expectHas(f.errText(), "b-missing: skipped (not installed)");
    try expectHas(f.errText(), "c-link: FAILED (the path is a symbolic link; refused)");
    try expectHas(f.errText(), "d-ghost: FAILED (user 'ghost' does not exist)");
    try testing.expectEqual(@as(u16, 0o700), try modeOf(f, "usr/bin/tool"));
    try testing.expectEqual(real_before, try modeOf(f, "usr/bin/real")); // untouched by the failed rule
}

test "path: an absolute link in the target does not lead out of it" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.file("etc/hostname-copy", "x");
    try f.chmod("/etc/hostname-copy", 0o644);
    // <root>/shortcut -> /etc  (absolute: inside the target it means <root>/etc)
    try f.tmp.dir.symLink(testing.io, "/etc", "shortcut", .{});
    try f.rules("p.toml",
        \\[[path]]
        \\name = "through-link"
        \\path = "/shortcut/hostname-copy"
        \\mode = "0600"
        \\
    );
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e.run(.all));
    try testing.expectEqual(@as(u16, 0o600), try modeOf(f, "etc/hostname-copy"));
}

test "path with caps: setcap is an implied need; dry run says what it would run; check wants a first run" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.file("usr/bin/ping", "x");
    try f.chmod("/usr/bin/ping", 0o755);
    try f.rules("p.toml",
        \\[[path]]
        \\name = "ping-caps"
        \\path = "/usr/bin/ping"
        \\caps = "cap_net_raw+ep"
        \\
    );
    var e = try f.engineFor(.{ .verbose = true });
    try testing.expectEqual(engine.exit_ok, try e.run(.all)); // no setcap in the root: skipped
    try expectHas(f.errText(), "ping-caps: skipped (not installed)");

    try f.file("usr/bin/setcap", "stub");
    try f.chmod("/usr/bin/setcap", 0o755);
    var d = try f.engineFor(.{ .dry_run = true, .verbose = true });
    try testing.expectEqual(engine.exit_ok, try d.run(.all));
    try expectHas(f.errText(), "ping-caps: would run: /usr/bin/setcap cap_net_raw+ep /usr/bin/ping");
    var c = try f.engineFor(.{ .verbose = true });
    try testing.expectEqual(engine.exit_due, try c.check());
    try expectHas(f.out.written(), "ping-caps: due (never run)");
}

test "member: already in the group is ok; unknown user or group fails; no usermod is skipped" {
    const f = try Fixture.init();
    defer f.deinit();
    try accountFiles(f);
    try f.rules("m.toml",
        \\[[member]]
        \\name = "a-already"
        \\user = "qemu"
        \\group = "kvm"
        \\[[member]]
        \\name = "b-ghost-user"
        \\user = "ghost"
        \\group = "kvm"
        \\[[member]]
        \\name = "c-ghost-group"
        \\user = "qemu"
        \\group = "ghosts"
        \\
    );
    var e = try f.engineFor(.{ .verbose = true });
    try testing.expectEqual(engine.exit_ok, try e.run(.all));
    try expectHas(f.errText(), "a-already: skipped (not installed)"); // no usermod in the root yet

    try f.file("usr/bin/usermod", "stub");
    try f.chmod("/usr/bin/usermod", 0o755);
    var e2 = try f.engineFor(.{ .verbose = true });
    try testing.expectEqual(engine.exit_failed, try e2.run(.all));
    try expectHas(f.errText(), "a-already: ok\n");
    try expectHas(f.errText(), "b-ghost-user: FAILED (user 'ghost' does not exist)");
    try expectHas(f.errText(), "c-ghost-group: FAILED (group 'ghosts' does not exist)");
}

test "member: check says who is missing; dry run prints the usermod call" {
    const f = try Fixture.init();
    defer f.deinit();
    try accountFiles(f);
    try f.file("usr/bin/usermod", "stub");
    try f.chmod("/usr/bin/usermod", 0o755);
    try f.rules("m.toml",
        \\[[member]]
        \\name = "me-in-kvm"
        \\user = "me"
        \\group = "kvm"
        \\
    );
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_due, try e.check());
    try expectHas(f.out.written(), "me-in-kvm: due (me is not in kvm)");
    var d = try f.engineFor(.{ .dry_run = true });
    try testing.expectEqual(engine.exit_ok, try d.run(.all));
    try expectHas(f.errText(), "me-in-kvm: would run: /usr/bin/usermod -a -G kvm me");
}

test "member: usermod in /usr/sbin is found" {
    const f = try Fixture.init();
    defer f.deinit();
    try accountFiles(f);
    try f.file("usr/sbin/usermod", "stub");
    try f.chmod("/usr/sbin/usermod", 0o755);
    try f.rules("m.toml", "[[member]]\nname = \"me-in-kvm\"\nuser = \"me\"\ngroup = \"kvm\"\n");
    var d = try f.engineFor(.{ .dry_run = true });
    try testing.expectEqual(engine.exit_ok, try d.run(.all));
    try expectHas(f.errText(), "me-in-kvm: would run: /usr/sbin/usermod -a -G kvm me");
}

test "an /etc override can switch a path rule off" {
    const f = try Fixture.init();
    defer f.deinit();
    try accountFiles(f);
    try f.file("usr/bin/tool", "x");
    try f.chmod("/usr/bin/tool", 0o755);
    try f.rules("p.toml", "[[path]]\nname = \"tool\"\npath = \"/usr/bin/tool\"\nmode = \"0700\"\n");
    try f.tmp.dir.createDirPath(testing.io, "etc/dksysconf/rules.d");
    try f.chmod("/etc/dksysconf/rules.d", 0o755);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "etc/dksysconf/rules.d/off.toml", .data = "[[path]]\nname = \"tool\"\ndisabled = true\n" });
    try f.chmod("/etc/dksysconf/rules.d/off.toml", 0o644);
    var e = try f.engineFor(.{ .verbose = true });
    try testing.expectEqual(engine.exit_ok, try e.run(.all));
    try expectHas(f.errText(), "tool: skipped (disabled)");
    try testing.expectEqual(@as(u16, 0o755), try modeOf(f, "usr/bin/tool"));
}

test "triggers lists each pattern once, sorted, leaving out disabled tasks" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.rules("a.toml",
        \\[[task]]
        \\name = "one"
        \\run = ["/bin/true"]
        \\when = ["/usr/share/b", "/usr/share/a"]
        \\[[task]]
        \\name = "two"
        \\run = ["/bin/true"]
        \\when = ["/usr/share/a"]
        \\[[task]]
        \\name = "three"
        \\run = ["/bin/true"]
        \\when = ["/usr/share/off"]
        \\disabled = true
        \\[[path]]
        \\name = "four"
        \\path = "/usr/bin/x"
        \\mode = "0755"
        \\when = ["/usr/bin"]
        \\
    );
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e.triggers());
    try testing.expectEqualStrings("/usr/bin\n/usr/share/a\n/usr/share/b\n", f.out.written());
}

test "a path rule with `when` is picked by --trigger" {
    const f = try Fixture.init();
    defer f.deinit();
    try f.rules("a.toml",
        \\[[path]]
        \\name = "fix"
        \\path = "/usr/bin/tool"
        \\mode = "0750"
        \\when = ["/usr/bin"]
        \\
    );
    try f.file("usr/bin/tool", "x");
    try f.chmod("/usr/bin/tool", 0o755);
    var e = try f.engineFor(.{});
    try testing.expectEqual(engine.exit_ok, try e.run(.{ .trigger = &.{"/usr/bin"} }));
    const st = try @import("fsinfo.zig").stat(try std.fmt.allocPrint(f.arena.allocator(), "{s}/usr/bin/tool", .{f.root}), true);
    try testing.expectEqual(@as(u16, 0o750), st.mode);
}

// SPDX-License-Identifier: GPL-2.0-or-later
//! dksysconf: system setup after packages change. See ai/DKSYSCONF-SPEC.md.

const std = @import("std");
const build_options = @import("build_options");
const term = @import("term.zig");
pub const rule = @import("rule.zig");
pub const fsinfo = @import("fsinfo.zig");
pub const order = @import("order.zig");
pub const loader = @import("loader.zig");
pub const glob = @import("glob.zig");
pub const state = @import("state.zig");
pub const runner = @import("runner.zig");
pub const accounts = @import("accounts.zig");
pub const rootfs = @import("rootfs.zig");
pub const ensure = @import("ensure.zig");
pub const engine = @import("engine.zig");
pub const utils = @import("utils.zig");
pub const configs = @import("configs.zig");
pub const restarts = @import("restarts.zig");
pub const snapshot = @import("snapshot.zig");
test {
    _ = @import("engine_test.zig");
    _ = snapshot;
}

const usage =
    \\usage: dksysconf [--root DIR] [--no-chroot] [--dry-run] [-v] [--log FILE] [--color=WHEN] COMMAND
    \\
    \\commands:
    \\  list                    the tasks in the order they run, with their state
    \\  status                  the state of every task, by name
    \\  show NAME               one task: its rule, its state, what makes it due
    \\  run NAME...             run those tasks
    \\  run --all               run every task that is not disabled
    \\  run --trigger DIR...    run the tasks whose `when` names one of the directories
    \\  check                   say what is due or failed, change nothing; status 3 if something is
    \\  triggers                the directories the rules watch, one a line (apk trigger list)
    \\  utils status            which of the GNU or the Zig tools are in use
    \\  utils use zig [--shell] use util-core and util-unix for the system's commands (--shell: /bin/sh too)
    \\  utils use gnu           put the GNU tools back
    \\  utils apply             make the system match the choice again (what the apk trigger runs)
    \\  configs                 decide about the new versions of changed files in /etc (FILE.apk-new)
    \\  configs list            the files that have one waiting
    \\  configs notice          say how many are waiting, if any (what the apk trigger runs)
    \\  restarts [notice]       what still runs files an upgrade replaced (reports only)
    \\  snapshot create [WHY]   save the package list and /etc (what an apk hook does before each upgrade)
    \\  snapshot list           the snapshots
    \\  snapshot restore [ID] [--yes]  go back to one (the newest if no ID): shows the plan, changes nothing without --yes
    \\  snapshot delete ID, prune   remove one, or all but the newest `keep`
    \\  snapshot hook STAGE     for /etc/apk/commit_hooks.d: pre-commit takes one, post-commit prunes
    \\  help, version
    \\
    \\options:
    \\  --root DIR              work on the system under DIR (default /)
    \\  --no-chroot             run programs on the host, not inside DIR (for tests)
    \\  --dry-run               print what would run; run and write nothing
    \\  -v, --verbose           run: also say which tasks were skipped, and why
    \\  --log FILE              the log file (default /var/log/dksysconf.log inside the root)
    \\  --color=WHEN            always (default), never, or auto (only on a terminal); NO_COLOR turns color and emoji off
    \\
    \\exit status: 0 ok, 1 a task failed, 2 usage or a rule error, 3 check found something
    \\
;

const Command = enum { list, status, show, run, check, triggers, utils, configs, restarts, snapshot, help, version };

const Parsed = struct {
    opts: engine.Options = .{},
    command: Command = .help,
    names: []const []const u8 = &.{},
    all: bool = false,
    trigger: bool = false,
    color: ?[]const u8 = null,
    shell: bool = false,
    utils_action: utils.Action = .status,
    configs_action: configs.Action = .review,
    restarts_action: restarts.Action = .list,
    snapshot_action: snapshot.Action = .list,
    yes: bool = false,
};

const ParseError = error{ Usage, OutOfMemory };

/// Reports a usage problem on `err` and returns error.Usage.
fn parseArgs(arena: std.mem.Allocator, args: []const []const u8, err: *std.Io.Writer) (ParseError || std.Io.Writer.Error)!Parsed {
    var p: Parsed = .{};
    var have_command = false;
    var names: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--")) {
            try err.writeAll("dksysconf: arguments for built-in tasks (`--`) are not supported yet\n");
            return error.Usage;
        } else if (std.mem.eql(u8, a, "--root") or std.mem.eql(u8, a, "--log")) {
            i += 1;
            if (i >= args.len) {
                try err.print("dksysconf: {s} needs a value\n", .{a});
                return error.Usage;
            }
            if (std.mem.eql(u8, a, "--root")) p.opts.root = args[i] else p.opts.log_path = args[i];
        } else if (std.mem.startsWith(u8, a, "--root=")) {
            p.opts.root = a["--root=".len..];
        } else if (std.mem.startsWith(u8, a, "--log=")) {
            p.opts.log_path = a["--log=".len..];
        } else if (std.mem.startsWith(u8, a, "--color=")) {
            const v = a["--color=".len..];
            if (!std.mem.eql(u8, v, "auto") and !std.mem.eql(u8, v, "always") and !std.mem.eql(u8, v, "never")) {
                try err.print("dksysconf: --color wants auto, always or never, not '{s}'\n", .{v});
                return error.Usage;
            }
            p.color = v;
        } else if (std.mem.eql(u8, a, "--no-chroot")) {
            p.opts.no_chroot = true;
        } else if (std.mem.eql(u8, a, "--dry-run")) {
            p.opts.dry_run = true;
        } else if (std.mem.eql(u8, a, "-v") or std.mem.eql(u8, a, "--verbose")) {
            p.opts.verbose = true;
        } else if (std.mem.eql(u8, a, "--all")) {
            p.all = true;
        } else if (std.mem.eql(u8, a, "--trigger")) {
            p.trigger = true;
        } else if (std.mem.eql(u8, a, "--yes")) {
            p.yes = true;
        } else if (std.mem.eql(u8, a, "--shell")) {
            p.shell = true;
        } else if (std.mem.eql(u8, a, "-h") or std.mem.eql(u8, a, "--help")) {
            p.command = .help;
            have_command = true;
        } else if (std.mem.eql(u8, a, "--version")) {
            p.command = .version;
            have_command = true;
        } else if (std.mem.startsWith(u8, a, "-")) {
            try err.print("dksysconf: unknown option '{s}'\n", .{a});
            return error.Usage;
        } else if (!have_command) {
            p.command = std.meta.stringToEnum(Command, a) orelse {
                try err.print("dksysconf: unknown command '{s}'\n", .{a});
                return error.Usage;
            };
            have_command = true;
        } else {
            try names.append(arena, a);
        }
    }
    p.names = names.items;
    if (!have_command) {
        try err.writeAll(usage);
        return error.Usage;
    }

    if (p.shell and p.command != .utils) {
        try err.writeAll("dksysconf: --shell goes with `utils use zig`\n");
        return error.Usage;
    }

    const bad: ?[]const u8 = switch (p.command) {
        .list, .status, .check, .triggers => if (p.names.len > 0 or p.all or p.trigger) "takes no arguments" else null,
        .show => if (p.names.len != 1 or p.all or p.trigger) "takes one task name" else null,
        .run => blk: {
            if (p.all and p.trigger) break :blk "--all and --trigger do not go together";
            if (p.all and p.names.len > 0) break :blk "--all takes no names";
            if (p.trigger and p.names.len == 0) break :blk "--trigger needs at least one directory";
            if (!p.all and p.names.len == 0) break :blk "needs task names, --all, or --trigger DIR...";
            break :blk null;
        },
        .utils => blk: {
            const wrong = "takes status, apply, use zig [--shell] or use gnu";
            if (p.all or p.trigger or p.names.len == 0) break :blk wrong;
            const verb = p.names[0];
            if (p.names.len == 1 and std.mem.eql(u8, verb, "status")) {
                p.utils_action = .status;
            } else if (p.names.len == 1 and std.mem.eql(u8, verb, "apply")) {
                p.utils_action = .apply;
            } else if (p.names.len == 2 and std.mem.eql(u8, verb, "use") and std.mem.eql(u8, p.names[1], "zig")) {
                p.utils_action = .use_zig;
            } else if (p.names.len == 2 and std.mem.eql(u8, verb, "use") and std.mem.eql(u8, p.names[1], "gnu")) {
                p.utils_action = .use_gnu;
            } else break :blk wrong;
            if (p.shell and p.utils_action != .use_zig) break :blk "--shell goes with `use zig`";
            break :blk null;
        },
        .configs => blk: {
            const wrong = "takes nothing, list or notice";
            if (p.all or p.trigger or p.names.len > 1) break :blk wrong;
            if (p.names.len == 1) p.configs_action = std.meta.stringToEnum(configs.Action, p.names[0]) orelse break :blk wrong;
            break :blk null;
        },
        .restarts => blk: {
            const wrong = "takes nothing or notice";
            if (p.all or p.trigger or p.names.len > 1) break :blk wrong;
            if (p.names.len == 1) {
                if (!std.mem.eql(u8, p.names[0], "notice")) break :blk wrong;
                p.restarts_action = .notice;
            }
            break :blk null;
        },
        .snapshot => blk: {
            const wrong = "takes create [WHY], list, restore [ID] [--yes], delete ID, prune, or hook STAGE";
            if (p.all or p.trigger or p.names.len == 0 or p.names.len > 2) break :blk wrong;
            p.snapshot_action = std.meta.stringToEnum(snapshot.Action, p.names[0]) orelse break :blk wrong;
            if (p.names.len == 2 and (p.snapshot_action == .list or p.snapshot_action == .prune)) break :blk wrong;
            if (p.names.len == 1 and (p.snapshot_action == .delete or p.snapshot_action == .hook)) break :blk wrong;
            break :blk null;
        },
        .help, .version => null,
    };
    if (bad) |why| {
        try err.print("dksysconf: {t} {s}\n", .{ p.command, why });
        return error.Usage;
    }
    return p;
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;

    var out_buf: [4096]u8 = undefined;
    var err_buf: [1024]u8 = undefined;
    var out_w = std.Io.File.stdout().writer(io, &out_buf);
    var err_w = std.Io.File.stderr().writer(io, &err_buf);
    const out = &out_w.interface;
    const err = &err_w.interface;
    defer out.flush() catch {};
    defer err.flush() catch {};

    const all_args = try init.minimal.args.toSlice(arena);
    const args = try arena.alloc([]const u8, all_args.len -| 1);
    for (all_args[@min(1, all_args.len)..], 0..) |a, i| args[i] = a;

    const p = parseArgs(arena, args, err) catch |e| switch (e) {
        error.Usage => return engine.exit_usage,
        else => return e,
    };

    switch (p.command) {
        .help => {
            try out.writeAll(usage);
            return engine.exit_ok;
        },
        .version => {
            try out.print("dksysconf {s}\n", .{build_options.version});
            return engine.exit_ok;
        },
        // not a task: no rules are read and no lock is taken, so that a rule can run `utils apply`
        .utils => return utils.run(arena, io, .{ .root = p.opts.root, .dry_run = p.opts.dry_run, .shell = p.shell }, p.utils_action, out, err),
        // not a task either: it asks a person, and takes no lock
        .configs => {
            var in_buf: [1024]u8 = undefined;
            var in_r = std.Io.File.stdin().reader(io, &in_buf);
            return configs.run(arena, io, init.gpa, .{
                .root = p.opts.root,
                .dry_run = p.opts.dry_run,
                .tty = std.Io.File.stdin().isTty(io) catch false,
                .env = init.environ_map.get("DKSYSCONF_CONFIGS"),
                .editor = init.environ_map.get("VISUAL") orelse init.environ_map.get("EDITOR") orelse "edit",
            }, p.configs_action, &in_r.interface, out, err);
        },
        // about the running system only: --root has nothing to say here
        .restarts => return if (std.mem.eql(u8, p.opts.root, "/")) restarts.run(arena, io, .{}, p.restarts_action, out) else engine.exit_ok,
        .snapshot => {
            const secs: i64 = @intCast(@divTrunc(std.Io.Timestamp.now(io, .real).nanoseconds, std.time.ns_per_s));
            return snapshot.run(arena, io, .{
                .root = p.opts.root,
                .dry_run = p.opts.dry_run,
                .yes = p.yes,
                .now = secs,
            }, p.snapshot_action, if (p.names.len == 2) p.names[1] else null, out, err);
        },
        else => {},
    }

    const nc = init.environ_map.get("NO_COLOR");
    term.setup(io, p.color, nc != null and nc.?.len > 0);
    var eng: engine.Engine = .{ .gpa = init.gpa, .arena = arena, .io = io, .opts = p.opts, .out = out, .err = err };
    try eng.load();
    // Stdout and stderr interleave: show what was printed so far before a task's own work.
    return switch (p.command) {
        .list => eng.list(true),
        .status => eng.list(false),
        .show => eng.show(p.names[0]),
        .check => eng.check(),
        .triggers => eng.triggers(),
        .run => eng.run(if (p.all) .all else if (p.trigger) .{ .trigger = p.names } else .{ .names = p.names }),
        .utils, .configs, .restarts, .snapshot, .help, .version => unreachable,
    };
}

test {
    std.testing.refAllDecls(@This());
}

test "argument parsing" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    var buf: [4096]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);

    const p = try parseArgs(a.allocator(), &.{ "--root", "/mnt", "--dry-run", "run", "--trigger", "/usr/share/fonts", "/usr/share/icons/x" }, &w);
    try std.testing.expectEqualStrings("/mnt", p.opts.root);
    try std.testing.expect(p.opts.dry_run and p.trigger and !p.all);
    try std.testing.expectEqual(@as(usize, 2), p.names.len);

    const q = try parseArgs(a.allocator(), &.{ "run", "--all", "--no-chroot", "--log=/tmp/l" }, &w);
    try std.testing.expect(q.all and q.opts.no_chroot);
    try std.testing.expectEqualStrings("/tmp/l", q.opts.log_path.?);

    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{"run"}, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{ "run", "--all", "x" }, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{ "run", "--trigger" }, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{"show"}, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{ "list", "x" }, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{"frobnicate"}, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{ "list", "--bogus" }, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{"--root"}, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{ "run", "x", "--", "arg" }, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{}, &w));
    try std.testing.expect((try parseArgs(a.allocator(), &.{ "run", "--all", "-v" }, &w)).opts.verbose);
    const u = try parseArgs(a.allocator(), &.{ "utils", "use", "zig", "--shell" }, &w);
    try std.testing.expect(u.utils_action == .use_zig and u.shell);
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{"utils"}, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{ "utils", "use", "bsd" }, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{ "utils", "use", "gnu", "--shell" }, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{ "list", "--shell" }, &w));
    try std.testing.expectEqual(configs.Action.review, (try parseArgs(a.allocator(), &.{"configs"}, &w)).configs_action);
    try std.testing.expectEqual(configs.Action.list, (try parseArgs(a.allocator(), &.{ "configs", "list" }, &w)).configs_action);
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{ "configs", "merge" }, &w));
    try std.testing.expectEqual(restarts.Action.notice, (try parseArgs(a.allocator(), &.{ "restarts", "notice" }, &w)).restarts_action);
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{ "restarts", "now" }, &w));
    try std.testing.expectEqual(snapshot.Action.restore, (try parseArgs(a.allocator(), &.{ "snapshot", "restore", "20261223-130800", "--yes" }, &w)).snapshot_action);
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{ "snapshot", "delete" }, &w));
    try std.testing.expectError(error.Usage, parseArgs(a.allocator(), &.{"snapshot"}, &w));
    try std.testing.expectEqual(Command.version, (try parseArgs(a.allocator(), &.{"--version"}, &w)).command);
}

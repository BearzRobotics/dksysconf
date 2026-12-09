// SPDX-License-Identifier: GPL-2.0-or-later
//! The commands' logic (spec sections 5 and 6): which tasks run, in what order,
//! with which directories, and what is said about it. `main.zig` only parses the
//! command line and calls these.
//!
//! One `Engine` lives for one command and owns nothing it must free one by one:
//! everything is allocated from `arena` and dropped with it.

const std = @import("std");
const term = @import("term.zig");
const rule = @import("rule.zig");
const loader = @import("loader.zig");
const order_mod = @import("order.zig");
const glob = @import("glob.zig");
const state = @import("state.zig");
const runner = @import("runner.zig");
const fsinfo = @import("fsinfo.zig");
const ensure = @import("ensure.zig");
const rootfs = @import("rootfs.zig");
const accounts = @import("accounts.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;

pub const default_log = "/var/log/dksysconf.log";
const setcap_path = "/usr/bin/setcap";
// shadow installs usermod in /usr/sbin on some systems (FenrirOS) and /usr/bin on others; the first one found is used.
const usermod_paths = [_][]const u8{ "/usr/sbin/usermod", "/usr/bin/usermod" };

pub const Options = struct {
    /// The directory standing for `/`.
    root: []const u8 = "/",
    /// Run programs on the host without chroot (for tests, spec DKS-021).
    no_chroot: bool = false,
    dry_run: bool = false,
    /// Say why each skipped task did not run, not only for tasks asked for by name.
    verbose: bool = false,
    /// A log file on the host (`--log`); default is `default_log` inside the root.
    log_path: ?[]const u8 = null,
    /// The owner rule files must have; root unless a test says otherwise.
    required_uid: u32 = 0,
    /// How long a second instance waits for the first.
    lock_wait_s: u32 = 120,
};

pub const Selection = union(enum) {
    all,
    names: []const []const u8,
    /// Directories that changed (what apk's trigger scripts pass).
    trigger: []const []const u8,
};

/// Exit statuses (DKS-031).
pub const exit_ok: u8 = 0;
pub const exit_failed: u8 = 1;
pub const exit_usage: u8 = 2;
pub const exit_due: u8 = 3;

const Skip = enum {
    disabled,
    not_installed,
    needs_running_system,
    nothing_to_do,
    after_fatal,

    fn text(s: Skip) []const u8 {
        return switch (s) {
            .disabled => "disabled",
            .not_installed => "not installed",
            .needs_running_system => "needs a running system",
            .nothing_to_do => "nothing to do",
            .after_fatal => "an earlier task failed fatally",
        };
    }
};

pub const Engine = struct {
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    opts: Options,
    /// Results of list, status, show and check (standard output in the program).
    out: *Io.Writer,
    /// Diagnostics and the one line per task of `run` (standard error).
    err: *Io.Writer,
    tasks: []rule.Task = &.{},
    /// Indices into `tasks`, in run order; cyclic tasks are not in it.
    order: []usize = &.{},
    issues: []rule.Issue = &.{},

    /// Load the rules and decide the order. Rule problems are kept in `issues`
    /// and printed by `reportIssues`.
    pub fn load(self: *Engine) Allocator.Error!void {
        const l = try loader.load(self.gpa, self.arena, self.io, self.opts.root, .{ .required_uid = self.opts.required_uid });
        const o = try order_mod.sort(self.arena, l.tasks);
        var issues: std.ArrayList(rule.Issue) = .empty;
        try issues.appendSlice(self.arena, l.issues);
        for (o.cyclic) |i| try issues.append(self.arena, .{
            .file = l.tasks[i].file,
            .line = l.tasks[i].line,
            .message = try std.fmt.allocPrint(self.arena, "task {s} is on an ordering cycle (after/before); refused", .{l.tasks[i].name}),
        });
        self.tasks = l.tasks;
        self.order = o.order;
        self.issues = issues.items;
    }

    pub fn reportIssues(self: *Engine) Io.Writer.Error!void {
        for (self.issues) |i| try self.err.print("{s}rule error: {f}{s}\n", .{ term.pre(.err, .issue), i, term.post(.err) });
    }

    fn findTask(self: *const Engine, name: []const u8) ?*const rule.Task {
        for (self.tasks) |*t| if (std.mem.eql(u8, t.name, name)) return t;
        return null;
    }

    // ---- directories ----

    /// Every directory the task's `when` patterns match now.
    fn allDirs(self: *Engine, task: rule.Task) Allocator.Error![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        for (task.when) |pat| {
            for (try glob.expand(self.arena, self.io, self.opts.root, pat)) |d| {
                if (!self.usableDir(d) or contains(found.items, d)) continue;
                try found.append(self.arena, d);
            }
        }
        return found.items;
    }

    /// The given directories that match one of the task's patterns (by name:
    /// they need not exist, that is what a removal looks like).
    fn matchingDirs(self: *Engine, task: rule.Task, given: []const []const u8) Allocator.Error![]const []const u8 {
        var found: std.ArrayList([]const u8) = .empty;
        for (given) |d| {
            const norm = if (d.len > 1) std.mem.trimEnd(u8, d, "/") else d;
            for (task.when) |pat| {
                if (glob.matches(pat, norm)) {
                    if (!contains(found.items, norm)) try found.append(self.arena, norm);
                    break;
                }
            }
        }
        return found.items;
    }

    /// A directory worth handing to a program: it exists, and an icon theme
    /// directory has an `index.theme` (spec 6.5). The icon rule is by path
    /// because gtk-update-icon-cache fails on a directory that is not a theme.
    fn usableDir(self: *Engine, path: []const u8) bool {
        const full = glob.inRoot(self.arena, self.opts.root, path) catch return false;
        const info = fsinfo.stat(full, true) catch return false;
        if (info.kind != .directory) return false;
        if (std.mem.startsWith(u8, path, "/usr/share/icons/")) {
            const idx = std.fmt.allocPrint(self.arena, "{s}/index.theme", .{full}) catch return false;
            return fsinfo.exists(idx);
        }
        return true;
    }

    // ---- gating ----

    /// Why the task does not run now, or null if it should.
    fn gate(self: *Engine, task: rule.Task, dirs: []const []const u8) Allocator.Error!?Skip {
        if (task.disabled) return .disabled;
        for (task.needs) |p| {
            if (!fsinfo.exists(try glob.inRoot(self.arena, self.opts.root, p))) return .not_installed;
        }
        if (task.online and !self.isRealRoot()) return .needs_running_system;
        if (task.dirs != .none and dirs.len == 0) return .nothing_to_do;
        // The programs a path or member rule uses are implied needs (spec 4.1).
        if (task.path) |ps| {
            if (ps.caps != null and !fsinfo.exists(try glob.inRoot(self.arena, self.opts.root, setcap_path))) return .not_installed;
            const fd = rootfs.openIn(self.opts.root, ps.path, .{ .ACCMODE = .RDONLY, .PATH = true }) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NotFound => return .not_installed,
                else => return null, // a link or an error: `inspect` says so when the task runs
            };
            runner.closeFd(fd);
        }
        if (task.member != null and (try self.findUsermod()) == null) return .not_installed;
        return null;
    }

    /// The path (inside the root) of usermod, or null when the root has none.
    fn findUsermod(self: *const Engine) Allocator.Error!?[]const u8 {
        for (usermod_paths) |candidate| {
            if (fsinfo.exists(try glob.inRoot(self.arena, self.opts.root, candidate))) return candidate;
        }
        return null;
    }

    fn isRealRoot(self: *const Engine) bool {
        return std.mem.eql(u8, std.mem.trimEnd(u8, self.opts.root, "/"), "");
    }

    // ---- run ----

    pub fn run(self: *Engine, sel: Selection) (Allocator.Error || Io.Writer.Error)!u8 {
        try self.reportIssues();
        // Which tasks, with which directories, in run order.
        var picks: std.ArrayList(Pick) = .empty;
        switch (sel) {
            .names => |names| {
                for (names) |n| {
                    if (self.findTask(n) == null) {
                        try self.err.print("dksysconf: no task named '{s}'\n", .{n});
                        return exit_usage;
                    }
                }
                for (self.order) |i| {
                    const t = self.tasks[i];
                    if (!containsStr(names, t.name)) continue;
                    try picks.append(self.arena, .{ .task = t, .dirs = try self.allDirs(t) });
                }
                // A name that is on an ordering cycle is not in `order`.
                for (names) |n| {
                    var found = false;
                    for (picks.items) |p| if (std.mem.eql(u8, p.task.name, n)) {
                        found = true;
                    };
                    if (!found) try self.err.print("{s}: refused (see the rule error above)\n", .{n});
                }
            },
            .all => for (self.order) |i| {
                const t = self.tasks[i];
                try picks.append(self.arena, .{ .task = t, .dirs = try self.allDirs(t) });
            },
            .trigger => |given| for (self.order) |i| {
                const t = self.tasks[i];
                if (t.when.len == 0) continue;
                const matched = try self.matchingDirs(t, given);
                if (matched.len == 0) continue;
                var dirs: std.ArrayList([]const u8) = .empty;
                for (matched) |d| if (self.usableDir(d)) try dirs.append(self.arena, d);
                try picks.append(self.arena, .{ .task = t, .dirs = dirs.items });
            },
        }
        if (picks.items.len == 0) return if (self.issues.len > 0) exit_usage else exit_ok;

        var lock_fd: ?linux.fd_t = null;
        var log_fd: linux.fd_t = -1;
        const live = !self.opts.dry_run;
        if (live) {
            lock_fd = self.acquireLock() catch |e| {
                try self.err.print("dksysconf: {s}\n", .{switch (e) {
                    error.Busy => "another dksysconf is still running on this root; giving up",
                    else => "cannot create its lock file (is the root writable and /var/lib present?)",
                }});
                return exit_failed;
            };
            log_fd = self.openLogFile() catch {
                try self.err.print("dksysconf: cannot open the log file\n", .{});
                return exit_failed;
            };
        }
        defer if (lock_fd) |fd| runner.closeFd(fd);
        defer if (live) runner.closeFd(log_fd);

        var failures: usize = 0;
        var fatal: ?[]const u8 = null;
        for (picks.items) |p| {
            if (fatal) |who| {
                try self.err.print("{s}{s}: skipped ({s}: {s}){s}\n", .{ term.pre(.err, .skipped), p.task.name, Skip.after_fatal.text(), who, term.post(.err) });
                continue;
            }
            const skip = try self.gate(p.task, p.dirs);
            if (skip) |why| {
                // Packages ship rules for tools that may not be installed: only a task asked for by name,
                // or --verbose, says why it did not run.
                if (sel == .names or self.opts.verbose) try self.err.print("{s}{s}: skipped ({s}){s}\n", .{ term.pre(.err, .skipped), p.task.name, why.text(), term.post(.err) });
                continue;
            }
            if (!try self.runTask(p.task, p.dirs, log_fd)) {
                failures += 1;
                if (p.task.failure == .fatal) fatal = p.task.name;
            }
        }
        if (failures > 0) return exit_failed;
        return if (self.issues.len > 0) exit_usage else exit_ok;
    }

    const Pick = struct { task: rule.Task, dirs: []const []const u8 };

    /// One task: its invocations, its state. True if it succeeded.
    fn runTask(self: *Engine, task: rule.Task, dirs: []const []const u8, log_fd: linux.fd_t) (Allocator.Error || Io.Writer.Error)!bool {
        if (task.path != null) return self.runPath(task, log_fd);
        if (task.member != null) return self.runMember(task, log_fd);
        const base = task.run orelse {
            try self.err.print("{s}: FAILED (built-in task '{s}' is not implemented yet)\n", .{ task.name, task.builtin.? });
            return false;
        };
        var calls: std.ArrayList([]const []const u8) = .empty;
        switch (task.dirs) {
            .none => try calls.append(self.arena, base),
            .append => try calls.append(self.arena, try std.mem.concat(self.arena, []const u8, &.{ base, dirs })),
            .each => for (dirs) |d| try calls.append(self.arena, try std.mem.concat(self.arena, []const u8, &.{ base, &.{d} })),
        }

        if (self.opts.dry_run) {
            for (calls.items) |argv| {
                try self.err.print("{s}: would run:", .{task.name});
                for (argv) |a| try self.err.print(" {s}", .{a});
                try self.err.print("\n", .{});
            }
            return true;
        }

        const start_ns = fsinfo.nowNs();
        var bad: ?runner.Outcome = null;
        var status: i32 = 0;
        for (calls.items) |argv| {
            const out = try self.invoke(task, argv, log_fd);
            const code = outcomeStatus(out);
            if (code != 0 and bad == null) {
                bad = out;
                status = code;
            }
        }
        const ok = bad == null;
        try self.record(task, start_ns, ok, status);

        if (ok) {
            try self.err.print("{s}{s}: ok{s}\n", .{ term.pre(.err, .ok), task.name, term.post(.err) });
        } else {
            try self.err.print("{s}{s}: FAILED ({f}, see {s}){s}\n", .{ term.pre(.err, .failed), task.name, OutcomeText{ .o = bad.?, .timeout = task.timeout }, self.logDisplay(), term.post(.err) });
        }
        return ok;
    }

    /// Start one program of a task, with its header in the log.
    fn invoke(self: *Engine, task: rule.Task, argv: []const []const u8, log_fd: linux.fd_t) Allocator.Error!runner.Outcome {
        const header = try std.fmt.allocPrint(self.arena, "\n== {s}: {s} ==\n", .{ task.name, try std.mem.join(self.arena, " ", argv) });
        writeAll(log_fd, header);
        return runner.run(self.arena, .{
            .argv = argv,
            .env = task.env,
            .timeout_s = task.timeout,
            .chroot = if (self.isRealRoot() or self.opts.no_chroot) null else self.opts.root,
            .log_fd = log_fd,
        });
    }

    /// Write the state file. The time of the FINISH is what is recorded: most
    /// programs write their result into a directory they watch
    /// (glib-compile-schemas writes gschemas.compiled into the schemas
    /// directory), and a start time would make that task due forever. A change
    /// made by someone else while the task ran, or in the same few milliseconds
    /// (file times come from a coarse clock), is missed; with one instance per
    /// root and apk's own lock that does not happen.
    fn record(self: *Engine, task: rule.Task, start_ns: i64, ok: bool, status: i32) (Allocator.Error || Io.Writer.Error)!void {
        const end_ns = fsinfo.nowNs();
        const dur_ms: u64 = @intCast(@max(0, @divTrunc(end_ns - start_ns, std.time.ns_per_ms)));
        state.write(self.arena, self.io, self.opts.root, task.name, .{
            .last_run_ns = end_ns,
            .result = if (ok) .ok else .failed,
            .exit_status = status,
            .duration_ms = dur_ms,
        }) catch try self.err.print("{s}: warning: could not write its state file\n", .{task.name});
    }

    /// `[[path]]`: owner and group, then mode, then capabilities (spec 4.1).
    fn runPath(self: *Engine, task: rule.Task, log_fd: linux.fd_t) (Allocator.Error || Io.Writer.Error)!bool {
        const ps = task.path.?;
        const start_ns = fsinfo.nowNs();
        var fail: ?[]const u8 = null;
        var fixed: []const u8 = "";
        switch (try ensure.inspect(self.arena, self.opts.root, ps)) {
            .missing => fail = "the path is missing",
            .symlink => fail = "the path is a symbolic link; refused",
            .fail => |m| fail = m,
            .fine => {},
            .wrong => |d| {
                if (self.opts.dry_run) {
                    try self.err.print("{s}: would fix {s}: {s}\n", .{ task.name, ps.path, d.what });
                } else if (try ensure.apply(self.arena, self.opts.root, ps, d.wanted)) |m| {
                    fail = m;
                } else fixed = d.what;
            },
        }
        var status: i32 = if (fail == null) 0 else 1;
        if (fail == null) if (ps.caps) |caps| {
            const argv: []const []const u8 = &.{ setcap_path, caps, ps.path };
            if (self.opts.dry_run) {
                try self.err.print("{s}: would run: {s} {s} {s}\n", .{ task.name, setcap_path, caps, ps.path });
            } else {
                const out = try self.invoke(task, argv, log_fd);
                status = outcomeStatus(out);
                if (status != 0) fail = try std.fmt.allocPrint(self.arena, "setcap: {f}, see {s}", .{ OutcomeText{ .o = out, .timeout = task.timeout }, self.logDisplay() });
            }
        };
        return self.finishEnsure(task, start_ns, fail, status, if (fixed.len > 0) try std.fmt.allocPrint(self.arena, "fixed: {s}", .{fixed}) else "");
    }

    /// `[[member]]`: `usermod -a -G`, only when the user is not in the group yet.
    fn runMember(self: *Engine, task: rule.Task, log_fd: linux.fd_t) (Allocator.Error || Io.Writer.Error)!bool {
        const m = task.member.?;
        const start_ns = fsinfo.nowNs();
        var fail: ?[]const u8 = null;
        var status: i32 = 0;
        var note: []const u8 = "";
        switch (try ensure.memberStatus(self.arena, self.opts.root, m.user, m.group)) {
            .member => {},
            .no_user => fail = try std.fmt.allocPrint(self.arena, "user '{s}' does not exist", .{m.user}),
            .no_group => fail = try std.fmt.allocPrint(self.arena, "group '{s}' does not exist", .{m.group}),
            .not_member => {
                const usermod_path = (try self.findUsermod()) orelse usermod_paths[0];
                const argv: []const []const u8 = &.{ usermod_path, "-a", "-G", m.group, m.user };
                if (self.opts.dry_run) {
                    try self.err.print("{s}: would run: {s} -a -G {s} {s}\n", .{ task.name, usermod_path, m.group, m.user });
                } else {
                    const out = try self.invoke(task, argv, log_fd);
                    status = outcomeStatus(out);
                    if (status != 0) {
                        fail = try std.fmt.allocPrint(self.arena, "usermod: {f}, see {s}", .{ OutcomeText{ .o = out, .timeout = task.timeout }, self.logDisplay() });
                    } else note = try std.fmt.allocPrint(self.arena, "added {s} to {s}", .{ m.user, m.group });
                }
            },
        }
        if (fail != null and status == 0) status = 1;
        return self.finishEnsure(task, start_ns, fail, status, note);
    }

    fn finishEnsure(self: *Engine, task: rule.Task, start_ns: i64, fail: ?[]const u8, status: i32, note: []const u8) (Allocator.Error || Io.Writer.Error)!bool {
        if (self.opts.dry_run) {
            if (fail) |m| try self.err.print("{s}{s}: FAILED ({s}){s}\n", .{ term.pre(.err, .failed), task.name, m, term.post(.err) });
            return fail == null;
        }
        try self.record(task, start_ns, fail == null, status);
        if (fail) |m| {
            try self.err.print("{s}{s}: FAILED ({s}){s}\n", .{ term.pre(.err, .failed), task.name, m, term.post(.err) });
        } else if (note.len > 0) {
            try self.err.print("{s}{s}: ok ({s}){s}\n", .{ term.pre(.err, .ok), task.name, note, term.post(.err) });
        } else try self.err.print("{s}{s}: ok{s}\n", .{ term.pre(.err, .ok), task.name, term.post(.err) });
        return fail == null;
    }

    /// The state of a path or member rule: what differs now (DKS-064).
    fn viewEnsure(self: *Engine, t: rule.Task) Allocator.Error!View {
        const root = self.opts.root;
        if (t.member) |m| {
            return switch (try ensure.memberStatus(self.arena, root, m.user, m.group)) {
                .member => .{ .kind = .quiet, .label = "ok" },
                .not_member => .{ .kind = .due, .label = try std.fmt.allocPrint(self.arena, "due ({s} is not in {s})", .{ m.user, m.group }) },
                .no_user => .{ .kind = .due, .label = try std.fmt.allocPrint(self.arena, "due (user '{s}' does not exist)", .{m.user}) },
                .no_group => .{ .kind = .due, .label = try std.fmt.allocPrint(self.arena, "due (group '{s}' does not exist)", .{m.group}) },
            };
        }
        const ps = t.path.?;
        switch (try ensure.inspect(self.arena, root, ps)) {
            .missing => return .{ .kind = .skipped, .label = "skipped: not installed" },
            .symlink => return .{ .kind = .due, .label = "due (the path is a symbolic link)" },
            .fail => |m| return .{ .kind = .due, .label = try std.fmt.allocPrint(self.arena, "due ({s})", .{m}) },
            .wrong => |d| return .{ .kind = .due, .label = try std.fmt.allocPrint(self.arena, "due ({s})", .{d.what}) },
            .fine => {},
        }
        if (ps.caps == null) return .{ .kind = .quiet, .label = "ok" };
        // Capabilities cannot be read back here; an upgrade replaces the file and drops them,
        // so a file newer than the last good run, or no good run, is due.
        const st = try state.read(self.gpa, self.arena, self.io, root, t.name);
        if (st == null) return .{ .kind = .due, .label = "due (never run)" };
        if (st.?.result != .ok) return .{ .kind = .due, .label = "due (failed last time)" };
        if (ensure.mtimeNs(root, ps.path)) |m| if (m > st.?.last_run_ns) {
            return .{ .kind = .due, .label = try std.fmt.allocPrint(self.arena, "due ({s} changed)", .{ps.path}) };
        };
        return .{ .kind = .quiet, .label = "ok" };
    }

    // ---- check, list, show ----

    /// What is due or failed, without running anything (DKS-032).
    pub fn check(self: *Engine) (Allocator.Error || Io.Writer.Error)!u8 {
        try self.reportIssues();
        var due_count: usize = 0;
        for (self.order) |i| {
            const t = self.tasks[i];
            const v = try self.view(t);
            switch (v.kind) {
                .due => {
                    due_count += 1;
                    try self.out.print("{s}{s}: {s}{s}\n", .{ term.pre(.out, .due), t.name, v.label, term.post(.out) });
                },
                else => {},
            }
        }
        if (self.issues.len > 0) return exit_usage;
        return if (due_count > 0) exit_due else exit_ok;
    }

    const Kind = enum { disabled, skipped, due, quiet };
    const View = struct { kind: Kind, label: []const u8 };

    /// The state of one task, as one short phrase.
    fn view(self: *Engine, t: rule.Task) Allocator.Error!View {
        const dirs = try self.allDirs(t);
        if (try self.gate(t, dirs)) |why| {
            return .{ .kind = if (why == .disabled) .disabled else .skipped, .label = try std.fmt.allocPrint(self.arena, "{s}{s}", .{
                if (why == .disabled) "" else "skipped: ",
                why.text(),
            }) };
        }
        if (t.path != null or t.member != null) return self.viewEnsure(t);
        const st = try state.read(self.gpa, self.arena, self.io, self.opts.root, t.name);
        const d = try state.due(self.arena, self.opts.root, t, st, dirs);
        return switch (d) {
            .no => .{ .kind = .quiet, .label = "ok" },
            .never => .{ .kind = .due, .label = "due (never run)" },
            .failed_last_time => .{ .kind = .due, .label = "due (failed last time)" },
            .changed => |p| .{ .kind = .due, .label = try std.fmt.allocPrint(self.arena, "due ({s} changed)", .{p}) },
        };
    }

    /// `list` (run order) and `status` (by name).
    pub fn list(self: *Engine, in_run_order: bool) (Allocator.Error || Io.Writer.Error)!u8 {
        try self.reportIssues();
        var idx: std.ArrayList(usize) = .empty;
        try idx.appendSlice(self.arena, self.order);
        if (!in_run_order) std.mem.sort(usize, idx.items, self.tasks, struct {
            fn less(tasks: []rule.Task, a: usize, b: usize) bool {
                return std.mem.order(u8, tasks[a].name, tasks[b].name) == .lt;
            }
        }.less);
        for (idx.items) |i| {
            const t = self.tasks[i];
            const v = try self.view(t);
            try self.out.print("{s}{s:<24} {s:<40}{s} {s}\n", .{ term.pre(.out, switch (v.kind) {
                .due => .due,
                .skipped => .skipped,
                .disabled => .quiet,
                .quiet => .ok,
            }), t.name, v.label, term.post(.out), t.description });
        }
        return if (self.issues.len > 0) exit_usage else exit_ok;
    }

    /// `triggers`: the `when` patterns of every task that is not disabled, sorted, one a line.
    /// The dksysconf package lists exactly these as its apk trigger directories; a test in the
    /// package's recipe compares its list with this output so the two cannot drift apart.
    pub fn triggers(self: *Engine) (Allocator.Error || Io.Writer.Error)!u8 {
        try self.reportIssues();
        var pats: std.ArrayList([]const u8) = .empty;
        for (self.tasks) |t| {
            if (t.disabled) continue;
            for (t.when) |p| try pats.append(self.arena, p);
        }
        std.mem.sort([]const u8, pats.items, {}, struct {
            fn less(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.less);
        for (pats.items, 0..) |p, i| {
            if (i > 0 and std.mem.eql(u8, p, pats.items[i - 1])) continue;
            try self.out.print("{s}\n", .{p});
        }
        return if (self.issues.len > 0) exit_usage else exit_ok;
    }

    pub fn show(self: *Engine, name: []const u8) (Allocator.Error || Io.Writer.Error)!u8 {
        try self.reportIssues();
        const t = self.findTask(name) orelse {
            try self.err.print("dksysconf: no task named '{s}'\n", .{name});
            return exit_usage;
        };
        const w = self.out;
        try w.print("name:        {s}\n", .{t.name});
        try w.print("description: {s}\n", .{t.description});
        try w.print("from:        {s}:{d}\n", .{ t.file, t.line });
        if (t.run) |argv| {
            try w.print("run:        ", .{});
            for (argv) |a| try w.print(" {s}", .{a});
            try w.print("\n", .{});
        }
        if (t.builtin) |b| try w.print("builtin:     {s}\n", .{b});
        if (t.path) |ps| {
            try w.print("path:        {s}\n", .{ps.path});
            if (ps.owner) |o| try w.print("owner:       {s}\n", .{o});
            if (ps.group) |g| try w.print("group:       {s}\n", .{g});
            if (ps.mode) |m| try w.print("mode:        {o:0>4}\n", .{m});
            if (ps.caps) |c| try w.print("caps:        {s}\n", .{c});
        }
        if (t.member) |m| try w.print("member:      {s} in {s}\n", .{ m.user, m.group });
        try printList(w, "when", t.when);
        try printList(w, "watch", t.watch);
        try printList(w, "needs", t.needs);
        try printList(w, "after", t.after);
        try printList(w, "before", t.before);
        try w.print("dirs:        {t}\n", .{t.dirs});
        try w.print("failure:     {t}\n", .{t.failure});
        try w.print("timeout:     {d} s\n", .{t.timeout});
        try w.print("online:      {}\n", .{t.online});
        const v = try self.view(t.*);
        try w.print("state:       {s}\n", .{v.label});
        if (try state.read(self.gpa, self.arena, self.io, self.opts.root, t.name)) |st| {
            try w.print("last run:    {d} ({t}, exit status {d}, {d} ms)\n", .{ @divTrunc(st.last_run_ns, std.time.ns_per_s), st.result, st.exit_status, st.duration_ms });
        }
        return exit_ok;
    }

    // ---- lock and log ----

    // flock(2) operations; std has no names for them. Stable Linux ABI values.
    const lock_ex = 2;
    const lock_nb = 4;

    const LockError = error{ Busy, LockFailed } || Allocator.Error;

    /// One instance per root (DKS-023). `flock` has no timeout, so a busy lock
    /// is retried a few times a second until `lock_wait_s` has passed.
    fn acquireLock(self: *Engine) LockError!linux.fd_t {
        const dir = try glob.inRoot(self.arena, self.opts.root, state.state_dir);
        Io.Dir.cwd().createDirPath(self.io, dir) catch return error.LockFailed;
        const path = try std.fmt.allocPrintSentinel(self.arena, "{s}/lock", .{dir}, 0);
        const orc = linux.open(path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600);
        if (linux.errno(orc) != .SUCCESS) return error.LockFailed;
        const fd: linux.fd_t = @intCast(orc);
        var waited_ms: u64 = 0;
        var said = false;
        while (true) {
            const rc = linux.flock(fd, lock_ex | lock_nb);
            switch (linux.errno(rc)) {
                .SUCCESS => return fd,
                .AGAIN => {},
                .INTR => continue,
                else => {
                    runner.closeFd(fd);
                    return error.LockFailed;
                },
            }
            if (!said) {
                said = true;
                self.err.print("dksysconf: another instance is running on this root; waiting\n", .{}) catch {};
                self.err.flush() catch {};
            }
            if (waited_ms >= @as(u64, self.opts.lock_wait_s) * 1000) {
                runner.closeFd(fd);
                return error.Busy;
            }
            const ts: linux.timespec = .{ .sec = 0, .nsec = 250 * std.time.ns_per_ms };
            _ = linux.nanosleep(&ts, null);
            waited_ms += 250;
        }
    }

    fn logPath(self: *Engine) Allocator.Error![]const u8 {
        if (self.opts.log_path) |p| return p;
        return glob.inRoot(self.arena, self.opts.root, default_log);
    }

    fn logDisplay(self: *Engine) []const u8 {
        return self.opts.log_path orelse default_log;
    }

    fn openLogFile(self: *Engine) !linux.fd_t {
        const path = try self.logPath();
        if (std.fs.path.dirname(path)) |d| Io.Dir.cwd().createDirPath(self.io, d) catch {};
        try runner.rotateLog(self.arena, path);
        return runner.openLog(self.arena, path);
    }
};

const OutcomeText = struct {
    o: runner.Outcome,
    timeout: u32,

    pub fn format(self: OutcomeText, w: *Io.Writer) Io.Writer.Error!void {
        switch (self.o) {
            .exited => |c| try w.print("exit {d}", .{c}),
            .signaled => |s| try w.print("killed by signal {d}", .{s}),
            .timed_out => try w.print("timed out after {d} s", .{self.timeout}),
            .start_failed => |e| try w.print("could not start: {t}", .{e}),
        }
    }
};

/// The number kept in the state file: exit status, 128 + signal, 124 for a
/// timeout, -1 when the program could not be started.
fn outcomeStatus(o: runner.Outcome) i32 {
    return switch (o) {
        .exited => |c| c,
        .signaled => |s| 128 + @as(i32, s),
        .timed_out => 124,
        .start_failed => -1,
    };
}

fn writeAll(fd: linux.fd_t, bytes: []const u8) void {
    var off: usize = 0;
    while (off < bytes.len) {
        const rc = linux.write(fd, bytes[off..].ptr, bytes.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => off += rc,
            .INTR => {},
            else => return,
        }
    }
}

fn printList(w: *Io.Writer, label: []const u8, items: []const []const u8) Io.Writer.Error!void {
    if (items.len == 0) return;
    try w.print("{s}:", .{label});
    for (0..(12 -| (label.len + 1))) |_| try w.writeAll(" ");
    for (items) |s| try w.print(" {s}", .{s});
    try w.print("\n", .{});
}

fn contains(list: []const []const u8, s: []const u8) bool {
    return containsStr(list, s);
}

fn containsStr(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

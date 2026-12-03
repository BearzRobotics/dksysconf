// SPDX-License-Identifier: GPL-2.0-or-later
//! Running one program (spec section 6, DKS-021, DKS-022).
//!
//! The child gets: its own process group (so a timeout can kill the whole
//! group), standard input from /dev/null, standard output and error on the log,
//! a cleaned environment (PATH, LANG and the rule's `env`), and, with a root, a
//! `chroot` and `chdir("/")` before `execve`. The program is never given to a
//! shell. The parent waits on a pidfd with `poll`, so there is no polling loop
//! and the timeout needs no timer thread.
//!
//! Linux only. Everything is a raw system call, so it works the same in a static
//! musl build. The process is single-threaded, which is what makes a bare
//! `fork` safe here: the child allocates nothing between `fork` and `execve`.

const std = @import("std");
const rule = @import("rule.zig");
const Allocator = std.mem.Allocator;
const linux = std.os.linux;

pub const default_path = "/usr/sbin:/usr/bin:/sbin:/bin";
pub const default_lang = "C";

pub const Spec = struct {
    /// argv; `argv[0]` is the path to execute (inside the chroot, if any).
    argv: []const []const u8,
    env: []const rule.EnvVar = &.{},
    timeout_s: u32 = rule.default_timeout,
    /// Directory to `chroot` into before the exec; null runs on the host as is.
    chroot: ?[]const u8 = null,
    /// An open file for the child's standard output and error.
    log_fd: linux.fd_t,
};

pub const Outcome = union(enum) {
    exited: u8,
    /// Killed by this signal number.
    signaled: u8,
    timed_out,
    /// Could not start: fork, pipe, or exec failed (the errno name).
    start_failed: linux.E,
};

pub fn run(arena: Allocator, spec: Spec) Allocator.Error!Outcome {
    // Everything the child needs is built before the fork.
    const argv = try cstrArray(arena, spec.argv);
    const envp = try buildEnv(arena, spec.env);
    const root_z: ?[:0]const u8 = if (spec.chroot) |r| try arena.dupeSentinel(u8, r, 0) else null;

    // A pipe closed by a successful exec tells the parent the exec worked; if it
    // failed, the child writes its errno into it.
    var pipe: [2]i32 = undefined;
    {
        const rc = linux.pipe2(&pipe, .{ .CLOEXEC = true });
        const e = linux.errno(rc);
        if (e != .SUCCESS) return .{ .start_failed = e };
    }

    const frc = linux.fork();
    const fe = linux.errno(frc);
    if (fe != .SUCCESS) {
        _ = linux.close(pipe[0]);
        _ = linux.close(pipe[1]);
        return .{ .start_failed = fe };
    }
    if (frc == 0) child(argv, envp, root_z, spec.log_fd, pipe[1]);

    const pid: linux.pid_t = @intCast(frc);
    _ = linux.close(pipe[1]);
    defer _ = linux.close(pipe[0]);

    // Did the exec work? 0 bytes: yes. 4 bytes: its errno.
    var err_buf: [4]u8 = undefined;
    const n = readFull(pipe[0], &err_buf);
    if (n == err_buf.len) {
        _ = reap(pid);
        const code: u16 = @intCast(std.mem.readInt(u32, &err_buf, .little));
        return .{ .start_failed = @fromBackingInt(@intCast(code)) };
    }

    const pfd_rc = linux.pidfd_open(pid, 0);
    if (linux.errno(pfd_rc) != .SUCCESS) {
        const e = linux.errno(pfd_rc);
        killGroup(pid);
        _ = reap(pid);
        return .{ .start_failed = e };
    }
    const pidfd: linux.fd_t = @intCast(pfd_rc);
    defer _ = linux.close(pidfd);

    var timed_out = false;
    const deadline = nowMs() + @as(i64, spec.timeout_s) * 1000;
    while (true) {
        const left = deadline - nowMs();
        if (left <= 0) {
            timed_out = true;
            break;
        }
        var pfd = [1]linux.pollfd{.{ .fd = pidfd, .events = linux.POLL.IN }};
        const prc = linux.poll(&pfd, 1, @intCast(@min(left, std.math.maxInt(i32))));
        switch (linux.errno(prc)) {
            .SUCCESS => if (prc > 0) break, // the child is a zombie now
            .INTR => {},
            else => break,
        }
    }
    if (timed_out) killGroup(pid);
    const status = reap(pid) orelse return .{ .start_failed = .CHILD };
    if (timed_out) return .timed_out;
    if (linux.W.IFEXITED(status)) return .{ .exited = linux.W.EXITSTATUS(status) };
    return .{ .signaled = @intCast(@backingInt(linux.W.TERMSIG(status))) };
}

/// Runs in the forked child; never returns. No allocation, no Zig error paths:
/// every failure reports on the exec pipe or the log and exits.
fn child(argv: [:null]const ?[*:0]const u8, envp: [:null]const ?[*:0]const u8, root: ?[:0]const u8, log_fd: linux.fd_t, report_fd: i32) noreturn {
    _ = linux.setpgid(0, 0);
    const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDONLY }, 0);
    if (linux.errno(devnull) == .SUCCESS) _ = linux.dup2(@intCast(devnull), 0);
    _ = linux.dup2(log_fd, 1);
    _ = linux.dup2(log_fd, 2);
    if (root) |r| {
        const ce = linux.errno(linux.chroot(r.ptr));
        if (ce != .SUCCESS) failExec(report_fd, ce);
        const de = linux.errno(linux.chdir("/"));
        if (de != .SUCCESS) failExec(report_fd, de);
    }
    const rc = linux.execve(argv[0].?, argv.ptr, envp.ptr);
    failExec(report_fd, linux.errno(rc));
}

fn failExec(report_fd: i32, e: linux.E) noreturn {
    const code: u32 = @backingInt(e);
    var b: [4]u8 = undefined;
    std.mem.writeInt(u32, &b, code, .little);
    _ = linux.write(report_fd, &b, b.len);
    linux.exit_group(127);
}

fn readFull(fd: i32, buf: []u8) usize {
    var got: usize = 0;
    while (got < buf.len) {
        const rc = linux.read(fd, buf[got..].ptr, buf.len - got);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                got += rc;
            },
            .INTR => {},
            else => break,
        }
    }
    return got;
}

/// Wait for the child; returns its raw status.
fn reap(pid: linux.pid_t) ?u32 {
    var status: i32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &status, 0);
        switch (linux.errno(rc)) {
            .SUCCESS => return @bitCast(status),
            .INTR => {},
            else => return null,
        }
    }
}

fn killGroup(pid: linux.pid_t) void {
    _ = linux.kill(-pid, .KILL);
    _ = linux.kill(pid, .KILL); // in case it had not made its group yet
}

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

fn cstrArray(arena: Allocator, items: []const []const u8) Allocator.Error![:null]const ?[*:0]const u8 {
    const out = try arena.allocSentinel(?[*:0]const u8, items.len, null);
    for (items, 0..) |s, i| out[i] = (try arena.dupeSentinel(u8, s, 0)).ptr;
    return out;
}

/// PATH and LANG, then the rule's variables; a rule may override either.
fn buildEnv(arena: Allocator, extra: []const rule.EnvVar) Allocator.Error![:null]const ?[*:0]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    const defaults = [_]rule.EnvVar{ .{ .name = "PATH", .value = default_path }, .{ .name = "LANG", .value = default_lang } };
    for (defaults) |d| {
        var overridden = false;
        for (extra) |x| {
            if (std.mem.eql(u8, x.name, d.name)) overridden = true;
        }
        if (!overridden) try list.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ d.name, d.value }));
    }
    for (extra) |x| try list.append(arena, try std.fmt.allocPrint(arena, "{s}={s}", .{ x.name, x.value }));
    return cstrArray(arena, list.items);
}

// ---- the log ----

pub const max_log_bytes: u64 = 1024 * 1024;

/// Move a log that has grown past the limit to `<path>.1` (one old log is kept).
pub fn rotateLog(arena: Allocator, path: []const u8) Allocator.Error!void {
    const z = try arena.dupeSentinel(u8, path, 0);
    var sx: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, z.ptr, 0, .{ .SIZE = true }, &sx);
    if (linux.errno(rc) != .SUCCESS or sx.size <= max_log_bytes) return;
    const old = try std.fmt.allocPrintSentinel(arena, "{s}.1", .{path}, 0);
    _ = linux.rename(z.ptr, old.ptr);
}

/// Open (creating) the log for appending. The caller closes it.
pub fn openLog(arena: Allocator, path: []const u8) (Allocator.Error || error{OpenFailed})!linux.fd_t {
    const z = try arena.dupeSentinel(u8, path, 0);
    const rc = linux.open(z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o640);
    if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
    return @intCast(rc);
}

pub fn closeFd(fd: linux.fd_t) void {
    _ = linux.close(fd);
}

// ---- tests ----

const testing = std.testing;

const Harness = struct {
    tmp: testing.TmpDir,
    dir: []u8,
    log_path: []u8,
    fd: linux.fd_t,

    fn init(arena: Allocator) !Harness {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const real = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(real);
        const dir = try testing.allocator.dupe(u8, real);
        errdefer testing.allocator.free(dir);
        const log_path = try std.fmt.allocPrint(testing.allocator, "{s}/log", .{dir});
        errdefer testing.allocator.free(log_path);
        const fd = try openLog(arena, log_path);
        return .{ .tmp = tmp, .dir = dir, .log_path = log_path, .fd = fd };
    }

    fn deinit(h: *Harness) void {
        closeFd(h.fd);
        testing.allocator.free(h.dir);
        testing.allocator.free(h.log_path);
        h.tmp.cleanup();
    }

    fn logText(h: *Harness) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(testing.io, h.log_path, testing.allocator, .limited(65536));
    }
};

fn sh(script: []const u8, arena: Allocator) ![]const []const u8 {
    const a = try arena.alloc([]const u8, 3);
    a[0] = "/bin/sh";
    a[1] = "-c";
    a[2] = script;
    return a;
}

test "exit status, signal, and a program that is not there" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try Harness.init(a);
    defer h.deinit();

    try testing.expectEqual(Outcome{ .exited = 0 }, try run(a, .{ .argv = &.{"/bin/true"}, .log_fd = h.fd }));
    try testing.expectEqual(Outcome{ .exited = 3 }, try run(a, .{ .argv = try sh("exit 3", a), .log_fd = h.fd }));
    try testing.expectEqual(Outcome{ .signaled = 9 }, try run(a, .{ .argv = try sh("kill -9 $$", a), .log_fd = h.fd }));
    const missing = try run(a, .{ .argv = &.{"/nonexistent/prog"}, .log_fd = h.fd });
    try testing.expectEqual(linux.E.NOENT, missing.start_failed);
    // 127 from the program itself is an exit status, not a failed start
    try testing.expectEqual(Outcome{ .exited = 127 }, try run(a, .{ .argv = try sh("exit 127", a), .log_fd = h.fd }));
}

test "environment is cleaned; stdin is /dev/null; output goes to the log" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try Harness.init(a);
    defer h.deinit();

    try testing.expectEqual(Outcome{ .exited = 0 }, try run(a, .{
        .argv = try sh("echo \"PATH=$PATH LANG=$LANG FOO=$FOO HOME=${HOME-unset}\"; cat; echo err >&2", a),
        .env = &.{.{ .name = "FOO", .value = "bar" }},
        .log_fd = h.fd,
    }));
    const text = try h.logText();
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "PATH=" ++ default_path ++ " LANG=C FOO=bar HOME=unset") != null);
    try testing.expect(std.mem.indexOf(u8, text, "err") != null);
}

test "a rule may override PATH" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try Harness.init(a);
    defer h.deinit();
    _ = try run(a, .{ .argv = try sh("echo $PATH", a), .env = &.{.{ .name = "PATH", .value = "/x" }}, .log_fd = h.fd });
    const text = try h.logText();
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("/x\n", text);
}

test "timeout kills the whole process group, promptly" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try Harness.init(a);
    defer h.deinit();

    const t0 = nowMs();
    const out = try run(a, .{ .argv = try sh("sleep 30 & sleep 30; wait", a), .timeout_s = 1, .log_fd = h.fd });
    const took = nowMs() - t0;
    try testing.expectEqual(Outcome.timed_out, out);
    try testing.expect(took >= 900 and took < 5000);
}

test "a chroot that cannot be entered fails the start (unprivileged tests)" {
    if (linux.getuid() == 0) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try Harness.init(a);
    defer h.deinit();
    const out = try run(a, .{ .argv = &.{"/bin/true"}, .chroot = h.dir, .log_fd = h.fd });
    try testing.expectEqual(linux.E.PERM, out.start_failed);
}

test "log rotation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = try Harness.init(a);
    defer h.deinit();

    try rotateLog(a, h.log_path); // small: stays
    try testing.expect(@import("fsinfo.zig").exists(h.log_path));

    const big = try testing.allocator.alloc(u8, max_log_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try h.tmp.dir.writeFile(testing.io, .{ .sub_path = "log", .data = big });
    try rotateLog(a, h.log_path);
    const old = try std.fmt.allocPrint(a, "{s}.1", .{h.log_path});
    try testing.expect(@import("fsinfo.zig").exists(old));
    try testing.expect(!@import("fsinfo.zig").exists(h.log_path));
}

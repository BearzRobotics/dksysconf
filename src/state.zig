// SPDX-License-Identifier: GPL-2.0-or-later
//! What a task did last time, and whether it is due again (spec sections 3 and
//! 5, DKS-032). One small TOML file per task in /var/lib/dksysconf inside the
//! root. A task that was skipped (its program is not installed) writes nothing.

const std = @import("std");
const toml = @import("toml");
const rule = @import("rule.zig");
const fsinfo = @import("fsinfo.zig");
const glob = @import("glob.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const linux = std.os.linux;

pub const state_dir = "/var/lib/dksysconf";

pub const Result = enum { ok, failed };

pub const State = struct {
    /// When the run FINISHED (ns since the epoch): a file the task itself wrote
    /// into a directory it watches must not make it due again (see engine.zig).
    last_run_ns: i64,
    result: Result,
    /// Exit status, or 128 + signal, or -1 when it could not be started.
    exit_status: i32,
    duration_ms: u64,
};

fn statePath(arena: Allocator, root: []const u8, name: []const u8) Allocator.Error![]u8 {
    return std.fmt.allocPrint(arena, "{s}{s}/{s}.toml", .{ std.mem.trimEnd(u8, root, "/"), state_dir, name });
}

/// Null when there is no state, or it cannot be understood (then the task is
/// treated as never run: re-running is always safe).
pub fn read(gpa: Allocator, arena: Allocator, io: Io, root: []const u8, name: []const u8) Allocator.Error!?State {
    const path = try statePath(arena, root, name);
    const text = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4096)) catch return null;
    defer gpa.free(text);
    var doc = toml.Document.parse(gpa, text, .{}, null) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer doc.deinit();
    const last = doc.root.getInt("last_run_ns") orelse return null;
    const res = std.meta.stringToEnum(Result, doc.root.getString("result") orelse return null) orelse return null;
    const status = doc.root.getInt("exit_status") orelse return null;
    const dur = doc.root.getInt("duration_ms") orelse return null;
    if (dur < 0 or status < std.math.minInt(i32) or status > std.math.maxInt(i32)) return null;
    return .{ .last_run_ns = last, .result = res, .exit_status = @intCast(status), .duration_ms = @intCast(dur) };
}

pub const WriteError = error{ WriteFailed, OutOfMemory };

/// Write to a temporary name and rename, so a reader never sees half a file.
pub fn write(arena: Allocator, io: Io, root: []const u8, name: []const u8, st: State) WriteError!void {
    const dir = try std.fmt.allocPrint(arena, "{s}{s}", .{ std.mem.trimEnd(u8, root, "/"), state_dir });
    Io.Dir.cwd().createDirPath(io, dir) catch return error.WriteFailed;
    const final = try statePath(arena, root, name);
    const tmp = try std.fmt.allocPrint(arena, "{s}.tmp", .{final});
    const body = try std.fmt.allocPrint(arena,
        \\last_run_ns = {d}
        \\result = "{t}"
        \\exit_status = {d}
        \\duration_ms = {d}
        \\
    , .{ st.last_run_ns, st.result, st.exit_status, st.duration_ms });
    Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp, .data = body }) catch return error.WriteFailed;
    const tz = try arena.dupeSentinel(u8, tmp, 0);
    const fz = try arena.dupeSentinel(u8, final, 0);
    if (linux.errno(linux.rename(tz, fz)) != .SUCCESS) return error.WriteFailed;
}

pub const Due = union(enum) {
    /// Nothing to do.
    no,
    never,
    failed_last_time,
    /// This directory or file is newer than the last good run.
    changed: []const u8,
};

/// Is the task due? `dirs` are the directories its `when` patterns match now
/// (in-root paths). Pure apart from reading file times.
pub fn due(arena: Allocator, root: []const u8, task: rule.Task, st: ?State, dirs: []const []const u8) Allocator.Error!Due {
    const s = st orelse return .never;
    if (s.result != .ok) return .failed_last_time;
    for ([_][]const []const u8{ dirs, task.watch }) |paths| {
        for (paths) |p| {
            const info = fsinfo.stat(try glob.inRoot(arena, root, p), true) catch continue;
            if (info.mtime_ns > s.last_run_ns) return .{ .changed = p };
        }
    }
    return .no;
}

const testing = std.testing;

test "state round trip and bad files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const real = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(real);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    try testing.expect((try read(testing.allocator, a, testing.io, real, "x")) == null);
    const st: State = .{ .last_run_ns = 1_700_000_000_123_456_789, .result = .failed, .exit_status = 3, .duration_ms = 42 };
    try write(a, testing.io, real, "x", st);
    const got = (try read(testing.allocator, a, testing.io, real, "x")).?;
    try testing.expectEqual(st, got);
    // writing again replaces it
    try write(a, testing.io, real, "x", .{ .last_run_ns = 5, .result = .ok, .exit_status = 0, .duration_ms = 1 });
    try testing.expectEqual(Result.ok, (try read(testing.allocator, a, testing.io, real, "x")).?.result);

    try tmp.dir.writeFile(testing.io, .{ .sub_path = "var/lib/dksysconf/junk.toml", .data = "last_run_ns = \"soon\"\n" });
    try testing.expect((try read(testing.allocator, a, testing.io, real, "junk")) == null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "var/lib/dksysconf/broken.toml", .data = "[[[" });
    try testing.expect((try read(testing.allocator, a, testing.io, real, "broken")) == null);
}

test "due: never, failed, changed directory, changed watched file, quiet" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "usr/share/x");
    try tmp.dir.createDirPath(testing.io, "usr/bin");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "usr/bin/tool", .data = "t" });
    const real = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(real);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const task: rule.Task = .{ .name = "t", .when = &.{"/usr/share/x"}, .watch = &.{"/usr/bin/tool"} };
    const dirs: []const []const u8 = &.{"/usr/share/x"};
    const now = fsinfo.nowNs();
    const old: i64 = now - 10 * std.time.ns_per_s;
    const fresh: i64 = now + 10 * std.time.ns_per_s;

    try testing.expectEqual(Due.never, try due(a, real, task, null, dirs));
    const bad: State = .{ .last_run_ns = fresh, .result = .failed, .exit_status = 1, .duration_ms = 0 };
    try testing.expectEqual(Due.failed_last_time, try due(a, real, task, bad, dirs));

    // last good run in the future: nothing is newer than it
    const quiet: State = .{ .last_run_ns = fresh, .result = .ok, .exit_status = 0, .duration_ms = 0 };
    try testing.expectEqual(Due.no, try due(a, real, task, quiet, dirs));

    // last good run long ago: the directory is newer
    const stale: State = .{ .last_run_ns = old - 3600 * std.time.ns_per_s, .result = .ok, .exit_status = 0, .duration_ms = 0 };
    const d = try due(a, real, task, stale, dirs);
    try testing.expectEqualStrings("/usr/share/x", d.changed);

    // only the watched file counts when the directory list is empty
    const w = try due(a, real, task, stale, &.{});
    try testing.expectEqualStrings("/usr/bin/tool", w.changed);

    // a path that does not exist is not "changed"
    const ghost: rule.Task = .{ .name = "g", .watch = &.{"/usr/bin/gone"} };
    try testing.expectEqual(Due.no, try due(a, real, ghost, stale, &.{}));
}

// SPDX-License-Identifier: GPL-2.0-or-later
//! Run order (spec section 6, DKS-020): a topological order of `after` and
//! `before`, ties broken by name. A name that no task has is ignored: those keys
//! only order, they never pull a task in. A task on an ordering cycle is
//! refused; the tasks that merely come after a cycle still run.

const std = @import("std");
const rule = @import("rule.zig");
const Allocator = std.mem.Allocator;

pub const Ordered = struct {
    /// Indices into the task slice, in run order.
    order: []usize,
    /// Indices of the tasks refused because they are on a cycle.
    cyclic: []usize,
};

pub fn sort(arena: Allocator, tasks: []const rule.Task) Allocator.Error!Ordered {
    const n = tasks.len;
    // edge[a * n + b]: a must run before b. n is a few dozen; a matrix is simplest.
    const edge = try arena.alloc(bool, n * n);
    @memset(edge, false);
    for (tasks, 0..) |t, i| {
        for (t.after) |name| if (find(tasks, name)) |j| {
            if (j != i) edge[j * n + i] = true;
        };
        for (t.before) |name| if (find(tasks, name)) |j| {
            if (j != i) edge[i * n + j] = true;
        };
    }

    // A task that names itself is a (one-task) cycle.
    const self_loop = try arena.alloc(bool, n);
    for (tasks, 0..) |t, i| {
        self_loop[i] = false;
        for (t.after) |name| if (std.mem.eql(u8, name, t.name)) {
            self_loop[i] = true;
        };
        for (t.before) |name| if (std.mem.eql(u8, name, t.name)) {
            self_loop[i] = true;
        };
    }

    const removed = try arena.alloc(bool, n);
    @memset(removed, false);

    // Pass 1: Kahn's algorithm over everything. Whatever is left is on a cycle
    // or after one.
    const first = try kahn(arena, tasks, edge, removed, self_loop);

    // Pass 2: peel the left-over tasks that have nothing left over after them.
    // What remains is on a cycle (or between cycles).
    const left = try arena.alloc(bool, n);
    @memset(left, true);
    for (first) |i| left[i] = false;
    var changed = true;
    while (changed) {
        changed = false;
        for (0..n) |a| {
            if (!left[a] or self_loop[a]) continue;
            var has_out = false;
            for (0..n) |b| if (left[b] and edge[a * n + b]) {
                has_out = true;
            };
            if (!has_out) {
                left[a] = false;
                changed = true;
            }
        }
    }

    var cyclic: std.ArrayList(usize) = .empty;
    for (0..n) |i| if (left[i]) {
        try cyclic.append(arena, i);
        removed[i] = true;
    };

    // Pass 3: the order again without the cyclic tasks.
    return .{ .order = try kahn(arena, tasks, edge, removed, self_loop), .cyclic = cyclic.items };
}

fn find(tasks: []const rule.Task, name: []const u8) ?usize {
    for (tasks, 0..) |t, i| if (std.mem.eql(u8, t.name, name)) return i;
    return null;
}

/// Kahn's algorithm skipping `removed` tasks (and self-loops); at each step the
/// ready task with the smallest name goes first.
fn kahn(arena: Allocator, tasks: []const rule.Task, edge: []const bool, removed: []const bool, self_loop: []const bool) Allocator.Error![]usize {
    const n = tasks.len;
    const done = try arena.alloc(bool, n);
    @memset(done, false);
    var out: std.ArrayList(usize) = .empty;
    while (true) {
        var pick: ?usize = null;
        for (0..n) |i| {
            if (done[i] or removed[i] or self_loop[i]) continue;
            var ready = true;
            for (0..n) |j| {
                if (edge[j * n + i] and !done[j] and !removed[j]) {
                    ready = false;
                    break;
                }
            }
            if (!ready) continue;
            if (pick == null or std.mem.order(u8, tasks[i].name, tasks[pick.?].name) == .lt) pick = i;
        }
        const p = pick orelse break;
        done[p] = true;
        try out.append(arena, p);
    }
    return out.items;
}

const testing = std.testing;

fn mk(name: []const u8, after: []const []const u8, before: []const []const u8) rule.Task {
    return .{ .name = name, .after = after, .before = before };
}

fn names(arena: Allocator, tasks: []const rule.Task, idx: []const usize) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    for (idx, 0..) |i, k| {
        if (k > 0) try s.append(arena, ' ');
        try s.appendSlice(arena, tasks[i].name);
    }
    return s.items;
}

test "ties go by name" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const t = [_]rule.Task{ mk("c", &.{}, &.{}), mk("a", &.{}, &.{}), mk("b", &.{}, &.{}) };
    const o = try sort(a.allocator(), &t);
    try testing.expectEqualStrings("a b c", try names(a.allocator(), &t, o.order));
    try testing.expectEqual(@as(usize, 0), o.cyclic.len);
}

test "after and before" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const t = [_]rule.Task{
        mk("a", &.{"z"}, &.{}), // a after z
        mk("b", &.{}, &.{"a"}), // b before a
        mk("z", &.{}, &.{}),
    };
    const o = try sort(a.allocator(), &t);
    try testing.expectEqualStrings("b z a", try names(a.allocator(), &t, o.order));
}

test "names no task has are ignored" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const t = [_]rule.Task{mk("a", &.{"ghost"}, &.{"phantom"})};
    const o = try sort(a.allocator(), &t);
    try testing.expectEqualStrings("a", try names(a.allocator(), &t, o.order));
}

test "a cycle refuses its members; a task after it still runs" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const t = [_]rule.Task{
        mk("a", &.{"b"}, &.{}),
        mk("b", &.{"a"}, &.{}),
        mk("after-cycle", &.{"a"}, &.{}),
        mk("free", &.{}, &.{}),
    };
    const o = try sort(a.allocator(), &t);
    try testing.expectEqualStrings("a b", try names(a.allocator(), &t, o.cyclic));
    try testing.expectEqualStrings("after-cycle free", try names(a.allocator(), &t, o.order));
}

test "a task ordered against itself is a cycle" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const t = [_]rule.Task{ mk("a", &.{"a"}, &.{}), mk("b", &.{}, &.{}) };
    const o = try sort(a.allocator(), &t);
    try testing.expectEqualStrings("a", try names(a.allocator(), &t, o.cyclic));
    try testing.expectEqualStrings("b", try names(a.allocator(), &t, o.order));
}

test "empty" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const o = try sort(a.allocator(), &.{});
    try testing.expectEqual(@as(usize, 0), o.order.len);
}

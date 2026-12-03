// SPDX-License-Identifier: GPL-2.0-or-later
//! Rule files: TOML text to validated tasks (spec section 4, DKS-012..016).
//!
//! This file only turns text into `Task` values and `Issue`s. Finding the files,
//! checking their owner and mode, and detecting names used twice across files
//! belong to the loader, which has the directory in hand.
//!
//! Ownership: every string in a `Task` or `Issue` is allocated from the arena
//! the caller passes in; the caller frees them all by freeing the arena.

const std = @import("std");
const toml = @import("toml");
const Allocator = std.mem.Allocator;

pub const Failure = enum { warn, fatal };
pub const Dirs = enum { none, append, each };

/// Tasks the program implements itself (spec section 8).
pub const builtins = [_][]const u8{ "kernel-keep", "boot-entries" };

pub const default_timeout: u32 = 300;
pub const max_timeout: u32 = 24 * 60 * 60;

pub const Task = struct {
    name: []const u8,
    description: []const u8 = "",
    /// argv; `run[0]` is absolute. Null when `builtin` is set.
    run: ?[]const []const u8 = null,
    builtin: ?[]const u8 = null,
    when: []const []const u8 = &.{},
    after: []const []const u8 = &.{},
    before: []const []const u8 = &.{},
    needs: []const []const u8 = &.{},
    watch: []const []const u8 = &.{},
    online: bool = false,
    timeout: u32 = default_timeout,
    failure: Failure = .warn,
    env: []const EnvVar = &.{},
    dirs: Dirs = .none,
    disabled: bool = false,
    /// Where it came from, for messages.
    file: []const u8 = "",
    line: usize = 0,
};

pub const EnvVar = struct { name: []const u8, value: []const u8 };

/// A problem in a rule file. `line` is 0 when it concerns the whole file.
pub const Issue = struct {
    file: []const u8,
    line: usize,
    message: []const u8,

    pub fn format(self: Issue, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.line == 0) {
            try w.print("{s}: {s}", .{ self.file, self.message });
        } else {
            try w.print("{s}:{d}: {s}", .{ self.file, self.line, self.message });
        }
    }
};

pub const Result = struct {
    tasks: std.ArrayList(Task) = .empty,
    issues: std.ArrayList(Issue) = .empty,
};

const known_keys = [_][]const u8{
    "name",     "description", "run",    "builtin", "when",    "after", "before",
    "needs",    "watch",       "online", "timeout", "failure", "env",   "dirs",
    "disabled",
};

pub fn isValidName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64) return false;
    for (name, 0..) |c, i| {
        const alnum = (c >= 'a' and c <= 'z') or (c >= '0' and c <= '9');
        if (alnum) continue;
        if (i > 0 and (c == '.' or c == '_' or c == '-')) continue;
        return false;
    }
    return true;
}

/// Parse one rule file's text. Valid tasks go to `out.tasks`; each problem goes
/// to `out.issues` and costs only the task it belongs to (DKS-013). `gpa` is
/// used for the TOML document only; results live in `arena`.
pub fn parseText(
    gpa: Allocator,
    arena: Allocator,
    text: []const u8,
    file: []const u8,
    out: *Result,
) Allocator.Error!void {
    var diag: toml.Diagnostic = .{};
    var doc = toml.Document.parse(gpa, text, .{}, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            try addIssue(arena, out, file, diag.line, "{s} ({t})", .{ diag.message, e });
            return;
        },
    };
    defer doc.deinit();

    var it = doc.root.entries.iterator();
    while (it.next()) |e| {
        if (!std.mem.eql(u8, e.key_ptr.*, "task")) {
            try addIssue(arena, out, file, 0, "unknown top-level key '{s}' (rules are [[task]] tables)", .{e.key_ptr.*});
        }
    }

    const arr = doc.root.getArray("task") orelse {
        if (doc.root.get("task") != null) try addIssue(arena, out, file, 0, "'task' must be an array of tables ([[task]])", .{});
        return;
    };

    var headers = HeaderLines.init(text);
    for (arr.items.items) |item| {
        const line = headers.next();
        const t = switch (item) {
            .table => |t| t,
            else => {
                try addIssue(arena, out, file, line, "'task' must be an array of tables ([[task]])", .{});
                continue;
            },
        };
        if (try buildTask(arena, t, file, line, out)) |task| try out.tasks.append(arena, task);
    }
}

/// Line numbers of the `[[task]]` headers, in order. toml-zig keeps no line for
/// a table, so this scans the text; it is only used for messages.
const HeaderLines = struct {
    lines: std.mem.SplitIterator(u8, .scalar),
    n: usize = 0,

    fn init(text: []const u8) HeaderLines {
        return .{ .lines = std.mem.splitScalar(u8, text, '\n') };
    }

    fn next(self: *HeaderLines) usize {
        while (self.lines.next()) |l| {
            self.n += 1;
            const s = std.mem.trim(u8, l, " \t\r");
            if (std.mem.startsWith(u8, s, "[[")) {
                const close = std.mem.indexOf(u8, s, "]]") orelse continue;
                if (std.mem.eql(u8, std.mem.trim(u8, s[2..close], " \t"), "task")) return self.n;
            }
        }
        return 0;
    }
};

fn addIssue(arena: Allocator, out: *Result, file: []const u8, line: usize, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const msg = try std.fmt.allocPrint(arena, fmt, args);
    try out.issues.append(arena, .{ .file = file, .line = line, .message = msg });
}

/// Returns the task, or null after recording at least one issue.
fn buildTask(arena: Allocator, t: *const toml.Table, file: []const u8, line: usize, out: *Result) Allocator.Error!?Task {
    const before = out.issues.items.len;
    var task: Task = .{ .name = "", .file = file, .line = line };

    // Name first: later messages quote it.
    if (t.get("name")) |v| switch (v) {
        .string => |s| {
            if (isValidName(s)) {
                task.name = try arena.dupe(u8, s);
            } else try addIssue(arena, out, file, line, "task name '{s}' is not [a-z0-9][a-z0-9._-]* (at most 64)", .{s});
        },
        else => try addIssue(arena, out, file, line, "'name' must be a string", .{}),
    } else try addIssue(arena, out, file, line, "task has no 'name'", .{});
    const who: []const u8 = if (task.name.len > 0) task.name else "(unnamed)";

    var it = t.entries.iterator();
    while (it.next()) |e| {
        var known = false;
        for (known_keys) |k| {
            if (std.mem.eql(u8, k, e.key_ptr.*)) known = true;
        }
        if (!known) try addIssue(arena, out, file, line, "task {s}: unknown key '{s}'", .{ who, e.key_ptr.* });
    }

    if (try getString(arena, t, "description", who, file, line, out)) |s| task.description = s;
    if (try getStrings(arena, t, "when", who, file, line, out)) |a| task.when = a;
    if (try getStrings(arena, t, "after", who, file, line, out)) |a| task.after = a;
    if (try getStrings(arena, t, "before", who, file, line, out)) |a| task.before = a;
    if (try getStrings(arena, t, "needs", who, file, line, out)) |a| task.needs = a;
    if (try getStrings(arena, t, "watch", who, file, line, out)) |a| task.watch = a;
    if (try getBool(arena, t, "online", who, file, line, out)) |b| task.online = b;
    if (try getBool(arena, t, "disabled", who, file, line, out)) |b| task.disabled = b;

    for (task.after) |n| if (!isValidName(n)) try addIssue(arena, out, file, line, "task {s}: 'after' names '{s}', which is not a task name", .{ who, n });
    for (task.before) |n| if (!isValidName(n)) try addIssue(arena, out, file, line, "task {s}: 'before' names '{s}', which is not a task name", .{ who, n });
    for ([_][]const []const u8{ task.when, task.needs, task.watch }, [_][]const u8{ "when", "needs", "watch" }) |paths, key| {
        for (paths) |p| if (!isAbsolute(p)) try addIssue(arena, out, file, line, "task {s}: '{s}' has '{s}', which is not an absolute path", .{ who, key, p });
    }

    if (t.get("timeout")) |v| switch (v) {
        .integer => |n| if (n >= 1 and n <= max_timeout) {
            task.timeout = @intCast(n);
        } else try addIssue(arena, out, file, line, "task {s}: 'timeout' must be 1..{d} seconds", .{ who, max_timeout }),
        else => try addIssue(arena, out, file, line, "task {s}: 'timeout' must be an integer", .{who}),
    };

    if (try getString(arena, t, "failure", who, file, line, out)) |s| {
        task.failure = std.meta.stringToEnum(Failure, s) orelse blk: {
            try addIssue(arena, out, file, line, "task {s}: 'failure' must be \"warn\" or \"fatal\", not \"{s}\"", .{ who, s });
            break :blk .warn;
        };
    }
    if (try getString(arena, t, "dirs", who, file, line, out)) |s| {
        task.dirs = std.meta.stringToEnum(Dirs, s) orelse blk: {
            try addIssue(arena, out, file, line, "task {s}: 'dirs' must be \"none\", \"append\" or \"each\", not \"{s}\"", .{ who, s });
            break :blk .none;
        };
    }
    if (task.dirs != .none and task.when.len == 0) {
        try addIssue(arena, out, file, line, "task {s}: 'dirs' is {t} but there is no 'when' to supply directories", .{ who, task.dirs });
    }

    if (t.get("env")) |v| switch (v) {
        .table => |et| {
            var vars: std.ArrayList(EnvVar) = .empty;
            var eit = et.entries.iterator();
            while (eit.next()) |e| switch (e.value_ptr.*) {
                .string => |s| {
                    if (!isValidEnvName(e.key_ptr.*)) {
                        try addIssue(arena, out, file, line, "task {s}: env name '{s}' is not valid", .{ who, e.key_ptr.* });
                    } else try vars.append(arena, .{ .name = try arena.dupe(u8, e.key_ptr.*), .value = try arena.dupe(u8, s) });
                },
                else => try addIssue(arena, out, file, line, "task {s}: env '{s}' must be a string", .{ who, e.key_ptr.* }),
            };
            task.env = vars.items;
        },
        else => try addIssue(arena, out, file, line, "task {s}: 'env' must be a table of strings", .{who}),
    };

    // Exactly one of run and builtin (DKS-012).
    const has_run = t.get("run") != null;
    const has_builtin = t.get("builtin") != null;
    // A task that only says `disabled = true` is an /etc override of a packaged one.
    if (has_run and has_builtin) {
        try addIssue(arena, out, file, line, "task {s}: exactly one of 'run' and 'builtin' is required, not both", .{who});
    } else if (!has_run and !has_builtin) {
        if (!task.disabled) try addIssue(arena, out, file, line, "task {s}: exactly one of 'run' and 'builtin' is required", .{who});
    } else if (has_run) {
        if (try getStrings(arena, t, "run", who, file, line, out)) |argv| {
            if (argv.len == 0) {
                try addIssue(arena, out, file, line, "task {s}: 'run' is empty", .{who});
            } else if (!isAbsolute(argv[0])) {
                try addIssue(arena, out, file, line, "task {s}: run[0] '{s}' is not an absolute path", .{ who, argv[0] });
            } else task.run = argv;
        }
    } else if (try getString(arena, t, "builtin", who, file, line, out)) |b| {
        var found = false;
        for (builtins) |k| {
            if (std.mem.eql(u8, k, b)) found = true;
        }
        if (found) task.builtin = b else try addIssue(arena, out, file, line, "task {s}: unknown builtin '{s}'", .{ who, b });
    }

    return if (out.issues.items.len == before) task else null;
}

fn isAbsolute(p: []const u8) bool {
    return p.len > 0 and p[0] == '/';
}

fn isValidEnvName(n: []const u8) bool {
    if (n.len == 0) return false;
    for (n, 0..) |c, i| {
        const ok = c == '_' or std.ascii.isAlphabetic(c) or (i > 0 and std.ascii.isDigit(c));
        if (!ok) return false;
    }
    return true;
}

fn getString(arena: Allocator, t: *const toml.Table, key: []const u8, who: []const u8, file: []const u8, line: usize, out: *Result) Allocator.Error!?[]const u8 {
    const v = t.get(key) orelse return null;
    switch (v) {
        .string => |s| return try arena.dupe(u8, s),
        else => {
            try addIssue(arena, out, file, line, "task {s}: '{s}' must be a string", .{ who, key });
            return null;
        },
    }
}

fn getBool(arena: Allocator, t: *const toml.Table, key: []const u8, who: []const u8, file: []const u8, line: usize, out: *Result) Allocator.Error!?bool {
    const v = t.get(key) orelse return null;
    switch (v) {
        .boolean => |b| return b,
        else => {
            try addIssue(arena, out, file, line, "task {s}: '{s}' must be true or false", .{ who, key });
            return null;
        },
    }
}

fn getStrings(arena: Allocator, t: *const toml.Table, key: []const u8, who: []const u8, file: []const u8, line: usize, out: *Result) Allocator.Error!?[]const []const u8 {
    const v = t.get(key) orelse return null;
    const bad = "task {s}: '{s}' must be an array of strings";
    switch (v) {
        .array => |a| {
            const list = try arena.alloc([]const u8, a.items.items.len);
            for (a.items.items, 0..) |item, i| switch (item) {
                .string => |s| list[i] = try arena.dupe(u8, s),
                else => {
                    try addIssue(arena, out, file, line, bad, .{ who, key });
                    return null;
                },
            };
            return list;
        },
        else => {
            try addIssue(arena, out, file, line, bad, .{ who, key });
            return null;
        },
    }
}

// ---- tests ----

const testing = std.testing;

fn parseForTest(arena: Allocator, text: []const u8) !Result {
    var out: Result = .{};
    try parseText(testing.allocator, arena, text, "t.toml", &out);
    return out;
}

fn expectIssue(out: Result, line: usize, needle: []const u8) !void {
    for (out.issues.items) |i| {
        if (i.line == line and std.mem.indexOf(u8, i.message, needle) != null) return;
    }
    std.debug.print("no issue at line {d} containing '{s}'; have:\n", .{ line, needle });
    for (out.issues.items) |i| std.debug.print("  {d}: {s}\n", .{ i.line, i.message });
    return error.TestExpectedIssue;
}

test "a full task parses with every key" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try parseForTest(arena.allocator(),
        \\[[task]]
        \\name = "glib-schemas"
        \\description = "Compile"
        \\run = ["/usr/bin/glib-compile-schemas", "/usr/share/glib-2.0/schemas"]
        \\when = ["/usr/share/glib-2.0/schemas"]
        \\after = ["a"]
        \\before = ["b"]
        \\needs = ["/usr/bin/glib-compile-schemas"]
        \\watch = ["/usr/bin/glib-compile-schemas"]
        \\online = true
        \\timeout = 120
        \\failure = "fatal"
        \\env = { LC_ALL = "C" }
        \\dirs = "append"
        \\
    );
    try testing.expectEqual(@as(usize, 0), out.issues.items.len);
    try testing.expectEqual(@as(usize, 1), out.tasks.items.len);
    const t = out.tasks.items[0];
    try testing.expectEqualStrings("glib-schemas", t.name);
    try testing.expectEqual(@as(usize, 2), t.run.?.len);
    try testing.expectEqual(@as(u32, 120), t.timeout);
    try testing.expectEqual(Failure.fatal, t.failure);
    try testing.expectEqual(Dirs.append, t.dirs);
    try testing.expect(t.online);
    try testing.expectEqualStrings("LC_ALL", t.env[0].name);
    try testing.expectEqual(@as(usize, 1), t.line);
}

test "defaults" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try parseForTest(arena.allocator(), "[[task]]\nname = \"x\"\nbuiltin = \"kernel-keep\"\n");
    try testing.expectEqual(@as(usize, 0), out.issues.items.len);
    const t = out.tasks.items[0];
    try testing.expectEqual(default_timeout, t.timeout);
    try testing.expectEqual(Failure.warn, t.failure);
    try testing.expectEqual(Dirs.none, t.dirs);
    try testing.expect(!t.online and !t.disabled);
}

test "unknown key, with the line of its task" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try parseForTest(arena.allocator(),
        \\[[task]]
        \\name = "ok"
        \\run = ["/bin/true"]
        \\
        \\[[task]]
        \\name = "bad"
        \\run = ["/bin/true"]
        \\colour = "red"
        \\
    );
    try testing.expectEqual(@as(usize, 1), out.tasks.items.len); // only the bad one is refused
    try expectIssue(out, 5, "unknown key 'colour'");
}

test "run and builtin: both, neither" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try parseForTest(arena.allocator(),
        \\[[task]]
        \\name = "both"
        \\run = ["/bin/true"]
        \\builtin = "kernel-keep"
        \\[[task]]
        \\name = "neither"
        \\
    );
    try testing.expectEqual(@as(usize, 0), out.tasks.items.len);
    try expectIssue(out, 1, "exactly one");
    try expectIssue(out, 5, "exactly one");
}

test "unknown builtin and relative run[0]" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try parseForTest(arena.allocator(),
        \\[[task]]
        \\name = "a"
        \\builtin = "nope"
        \\[[task]]
        \\name = "b"
        \\run = ["true"]
        \\[[task]]
        \\name = "c"
        \\run = []
        \\
    );
    try testing.expectEqual(@as(usize, 0), out.tasks.items.len);
    try expectIssue(out, 1, "unknown builtin 'nope'");
    try expectIssue(out, 4, "not an absolute path");
    try expectIssue(out, 7, "'run' is empty");
}

test "names" {
    try testing.expect(isValidName("glib-schemas"));
    try testing.expect(isValidName("a.b_c-1"));
    try testing.expect(isValidName("9lives"));
    try testing.expect(!isValidName(""));
    try testing.expect(!isValidName("-x"));
    try testing.expect(!isValidName(".x"));
    try testing.expect(!isValidName("Upper"));
    try testing.expect(!isValidName("a b"));
    try testing.expect(!isValidName("a/b"));
}

test "wrong types are reported, not crashed on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try parseForTest(arena.allocator(),
        \\[[task]]
        \\name = "t"
        \\run = "/bin/true"
        \\when = [1]
        \\timeout = "soon"
        \\online = "yes"
        \\env = { A = 1, "1X" = "v" }
        \\failure = "maybe"
        \\dirs = "all"
        \\
    );
    try testing.expectEqual(@as(usize, 0), out.tasks.items.len);
    try expectIssue(out, 1, "'run' must be an array of strings");
    try expectIssue(out, 1, "'when' must be an array of strings");
    try expectIssue(out, 1, "'timeout' must be an integer");
    try expectIssue(out, 1, "'online' must be true or false");
    try expectIssue(out, 1, "env 'A' must be a string");
    try expectIssue(out, 1, "env name '1X'");
    try expectIssue(out, 1, "'failure' must be");
    try expectIssue(out, 1, "'dirs' must be");
}

test "timeout bounds" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try parseForTest(arena.allocator(),
        \\[[task]]
        \\name = "z"
        \\run = ["/bin/true"]
        \\timeout = 0
        \\[[task]]
        \\name = "big"
        \\run = ["/bin/true"]
        \\timeout = 999999
        \\
    );
    try testing.expectEqual(@as(usize, 0), out.tasks.items.len);
    try expectIssue(out, 1, "'timeout' must be 1..");
    try expectIssue(out, 5, "'timeout' must be 1..");
}

test "dirs needs when; paths must be absolute" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try parseForTest(arena.allocator(),
        \\[[task]]
        \\name = "a"
        \\run = ["/bin/true"]
        \\dirs = "each"
        \\[[task]]
        \\name = "b"
        \\run = ["/bin/true"]
        \\needs = ["usr/bin/x"]
        \\after = ["Not A Name"]
        \\
    );
    try testing.expectEqual(@as(usize, 0), out.tasks.items.len);
    try expectIssue(out, 1, "no 'when'");
    try expectIssue(out, 5, "'needs' has 'usr/bin/x'");
    try expectIssue(out, 5, "not a task name");
}

test "syntax error carries its own line; top-level junk" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var out = try parseForTest(arena.allocator(), "[[task]]\nname = \n");
    try testing.expectEqual(@as(usize, 1), out.issues.items.len);
    try testing.expect(out.issues.items[0].line == 2);

    out = try parseForTest(arena.allocator(), "colour = 1\n");
    try expectIssue(out, 0, "unknown top-level key 'colour'");
    out = try parseForTest(arena.allocator(), "task = 3\n");
    try expectIssue(out, 0, "'task' must be an array of tables");
}

test "disabled and an empty file" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var out = try parseForTest(arena.allocator(), "[[task]]\nname = \"x\"\ndisabled = true\n");
    try testing.expectEqual(@as(usize, 0), out.issues.items.len);
    try testing.expect(out.tasks.items[0].disabled);
    out = try parseForTest(arena.allocator(), "# nothing\n");
    try testing.expectEqual(@as(usize, 0), out.tasks.items.len);
    try testing.expectEqual(@as(usize, 0), out.issues.items.len);
}

test "an override in /etc may be just name and disabled" {
    // `disabled = true` must work without run/builtin: the loader handles the
    // replacement, so the parser has to let a bare override through.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const out = try parseForTest(arena.allocator(), "[[task]]\nname = \"x\"\ndisabled = true\n");
    try testing.expectEqual(@as(usize, 1), out.tasks.items.len);
}

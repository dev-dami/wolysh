//! Runs a command for its help or lists, with a time limit and a cache.

const std = @import("std");
const os = @import("../../base/os.zig");
const shellmod = @import("../../shell/shell.zig");
const proc = @import("../../base/proc.zig");
const helper_proc = @import("../../base/helper_proc.zig");
const workspace = @import("../workspace.zig");
const testShell = @import("../../testing.zig").shell;
const match_mod = @import("match.zig");
const candidates_mod = @import("candidates.zig");
const helptext = @import("helptext.zig");

const linux = os.linux;
const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const basename = candidates_mod.basename;
const eql = candidates_mod.eql;
const freeLines = candidates_mod.freeLines;
const Option = helptext.Option;
const parseOptions = helptext.parseOptions;
const parseSubcommands = helptext.parseSubcommands;

pub const helper_timeout_ms = 1000;

pub const helper_output_max = 1 << 20;

// --- helper processes ----------------------------------------------------------------------

/// What helpers printed, kept until the caches are reset.
const Cache = struct {
    /// Caches that live for the session, owned by `gpa` (the process
    /// allocator, not any one shell's, since they outlive none of them): git
    /// subcommands, and the options and subcommands read from helper output,
    /// keyed by what ran (`ls`, `git commit`, `cargo --list`).
    gpa: ?Allocator = null,
    git_commands: ?[]const []const u8 = null,
    options: std.StringHashMapUnmanaged([]const Option) = .empty,
    /// When a helper run that yielded nothing may be tried again, by key. One
    /// Tab asks for the same help several times (the subcommand, its options,
    /// the hint), and each ask that times out would hold the editor for the
    /// whole helper timeout again.
    failed: std.StringHashMapUnmanaged(i64) = .empty,
};
pub var cache: Cache = .{};

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

/// Runs `argv` with stdin on /dev/null and returns what it printed, or null
/// when it cannot start or runs past `timeout_ms` (it and its group are killed
/// then). stderr goes to /dev/null unless `merge_stderr` sends it to the
/// output. The bounded runner is shared with the hints and the workspace.
pub fn runHelper(sh: *Shell, arena: Allocator, argv: []const []const u8, timeout_ms: i64, merge_stderr: bool) ?[]const u8 {
    if (!match_mod.scan.helpers_allowed) return null;
    // The last line of defence for every path that reaches here: `zig build`
    // runs the project's build.zig, whatever its arguments.
    if (isZigBuild(argv)) {
        if (!sh.config.workspace_exec) return null;
        // It compiles build.zig first, seconds on a cold cache: never on the
        // editor's time. `zig build --help` runs in the background like the
        // step list, and a later Tab reads it; other `zig build` runs are
        // not made for Tab.
        if (argv.len != 3 or !eql(argv[2], "--help")) return null;
        const text = (workspace.zigBuildHelp(sh, workspace.tab_wait_ms) catch null) orelse return null;
        return arena.dupe(u8, text) catch null;
    }
    const path = (proc.resolve(arena, argv[0], sh.pathEnv()) catch return null) orelse return null;
    const envp = sh.buildEnvp(arena) catch return null;
    return helper_proc.run(arena, path, argv, envp, .{ .timeout_ms = timeout_ms, .max_output = helper_output_max, .merge_stderr = merge_stderr });
}

const helper_retry_ms = 5000;

fn ownOptions(gpa: Allocator, options: []const Option) ![]const Option {
    const owned = try gpa.alloc(Option, options.len);
    for (options, owned) |option, *slot| slot.* = .{
        .name = try gpa.dupe(u8, option.name),
        .description = try gpa.dupe(u8, option.description),
        .argument = try gpa.dupe(u8, option.argument),
    };
    return owned;
}

fn freeOptions(gpa: Allocator, options: []const Option) void {
    for (options) |option| {
        gpa.free(option.name);
        gpa.free(option.description);
        gpa.free(option.argument);
    }
    gpa.free(options);
}

/// Frees the session caches (git subcommands, parsed helper output).
pub fn resetCaches() void {
    const gpa = cache.gpa orelse return;
    if (cache.git_commands) |names| freeLines(gpa, names);
    cache.git_commands = null;
    var it = cache.options.iterator();
    while (it.next()) |entry| {
        gpa.free(entry.key_ptr.*);
        freeOptions(gpa, entry.value_ptr.*);
    }
    cache.options.deinit(gpa);
    cache.options = .empty;
    var failed = cache.failed.iterator();
    while (failed.next()) |entry| gpa.free(entry.key_ptr.*);
    cache.failed.deinit(gpa);
    cache.failed = .empty;
    cache.gpa = null;
}

/// Runs `argv` once per `key` and keeps what `parse` makes of its output
/// (stderr included) for the session. A run that yields nothing is not
/// kept, but it is not repeated for `helper_retry_ms` either, so one Tab
/// pays a timeout once; a later Tab tries again.
pub fn cachedHelper(sh: *Shell, arena: Allocator, key: []const u8, argv: []const []const u8, parse: *const fn (Allocator, []const u8) Allocator.Error![]const Option) ![]const Option {
    if (cache.options.get(key)) |cached| return cached;
    // Failures are keyed by the invocation, not the cache key: option
    // discovery and the subcommand fallback run the same `tool --help` under
    // different cache keys, and one Tab must not time out on it twice.
    const fail_key = try failureKey(arena, argv);
    if (cache.failed.get(fail_key)) |retry_at| {
        if (helper_proc.monotonicMs() < retry_at) return &.{};
    }
    const output = runHelper(sh, arena, argv, helper_timeout_ms, true) orelse {
        // Not failures: hints run no helpers, and `zig build --help` answers
        // null while its background run is still going. A later Tab reads it.
        if (match_mod.scan.helpers_allowed and !isZigBuild(argv)) rememberFailure(fail_key);
        return &.{};
    };
    const parsed = try parse(arena, output);
    if (cache.gpa == null) cache.gpa = std.heap.smp_allocator;
    const gpa = cache.gpa.?;
    const owned = try ownOptions(gpa, parsed);
    errdefer freeOptions(gpa, owned);
    const owned_key = try gpa.dupe(u8, key);
    errdefer gpa.free(owned_key);
    try cache.options.put(gpa, owned_key, owned);
    return owned;
}

fn isZigBuild(argv: []const []const u8) bool {
    return argv.len >= 2 and eql(basename(argv[0]), "zig") and eql(argv[1], "build");
}

fn failureKey(arena: Allocator, argv: []const []const u8) ![]const u8 {
    return std.mem.join(arena, "\x00", argv);
}

/// Notes that the helper for `key` just failed. Out of memory only means it
/// is tried again at once.
fn rememberFailure(key: []const u8) void {
    if (cache.gpa == null) cache.gpa = std.heap.smp_allocator;
    const gpa = cache.gpa.?;
    const retry_at = helper_proc.monotonicMs() + helper_retry_ms;
    if (cache.failed.getPtr(key)) |slot| {
        slot.* = retry_at;
        return;
    }
    const owned_key = gpa.dupe(u8, key) catch return;
    cache.failed.put(gpa, owned_key, retry_at) catch gpa.free(owned_key);
}

/// The options in `argv`'s help output, read once per `key`.
pub fn commandOptions(sh: *Shell, arena: Allocator, key: []const u8, argv: []const []const u8) ![]const Option {
    return cachedHelper(sh, arena, key, argv, parseOptions);
}

test "helper processes time out" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.setEnv("PATH", "/usr/bin:/bin");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("hi\n", runHelper(&sh, arena, &.{ "echo", "hi" }, 1000, false).?);
    const started = nowMs();
    try testing.expect(runHelper(&sh, arena, &.{ "sleep", "5" }, 100, false) == null);
    try testing.expect(nowMs() - started < 2000);
}

test "a helper that closes stdout and keeps running does not freeze completion" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.setEnv("PATH", "/usr/bin:/bin");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const started = nowMs();
    try testing.expect(runHelper(&sh, arena, &.{ "/bin/sh", "-c", "exec 1>&-; sleep 30" }, 300, false) == null);
    try testing.expect(nowMs() - started < 2000);
}

test "a helper that failed is not run again at once, but is after its backoff" {
    var sh = try testShell();
    defer sh.deinit();
    defer resetCaches();
    try sh.setEnv("PATH", "/usr/bin:/bin");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = &[_][]const u8{ "wsh-no-such-helper", "--help" };
    const key = try failureKey(arena, argv);
    try testing.expectEqual(@as(usize, 0), (try cachedHelper(&sh, arena, "subcommands wsh-no-such-helper", argv, parseSubcommands)).len);
    try testing.expect(cache.failed.get(key) != null);
    // Within the backoff the helper is not even looked for: a script that
    // appears now stays unrun.
    cache.failed.getPtr(key).?.* = helper_proc.monotonicMs() + 60_000;
    try testing.expectEqual(@as(usize, 0), (try cachedHelper(&sh, arena, "subcommands wsh-no-such-helper", argv, parseSubcommands)).len);
    // Past it, the run is tried (and fails again here), with a new deadline.
    cache.failed.getPtr(key).?.* = helper_proc.monotonicMs() - 1;
    try testing.expectEqual(@as(usize, 0), (try cachedHelper(&sh, arena, "subcommands wsh-no-such-helper", argv, parseSubcommands)).len);
    try testing.expect(cache.failed.get(key).? > helper_proc.monotonicMs());
}

test "one failing invocation is not rerun under another cache key" {
    var sh = try testShell();
    defer sh.deinit();
    defer resetCaches();
    try sh.setEnv("PATH", "/usr/bin:/bin");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Option discovery keys its cache by `tool`, the subcommand fallback by
    // `subcommands tool`; both run `tool --help`.
    const argv = &[_][]const u8{ "wsh-no-such-helper", "--help" };
    const key = try failureKey(arena, argv);
    try testing.expectEqual(@as(usize, 0), (try cachedHelper(&sh, arena, "wsh-no-such-helper", argv, parseOptions)).len);
    try testing.expectEqual(@as(u32, 1), cache.failed.count());
    const marker = helper_proc.monotonicMs() + 60_000;
    cache.failed.getPtr(key).?.* = marker;
    try testing.expectEqual(@as(usize, 0), (try cachedHelper(&sh, arena, "subcommands wsh-no-such-helper", argv, parseSubcommands)).len);
    // A rerun would have replaced the marker with a fresh short deadline.
    try testing.expectEqual(marker, cache.failed.get(key).?);
    try testing.expectEqual(@as(u32, 1), cache.failed.count());
}

test "runHelper never runs zig build without workspace_exec" {
    var sh = try testShell();
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    match_mod.scan.helpers_allowed = true;
    sh.config.workspace_exec = false;
    try testing.expect(runHelper(&sh, arena, &.{ "zig", "build", "--help" }, 1000, true) == null);
    try testing.expect(runHelper(&sh, arena, &.{ "/usr/bin/zig", "build" }, 1000, true) == null);
}

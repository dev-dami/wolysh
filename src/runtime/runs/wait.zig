//! `run wait`: until a run ends, or prints a line that was asked for.

const std = @import("std");
const os = @import("../../base/os.zig");
const sys = @import("../../base/sys.zig");
const regex = @import("../../base/regex.zig");
const clock = @import("../../base/clock.zig");
const state = @import("../state.zig");
const common = @import("common.zig");

const linux = os.linux;
const Context = state.Context;
const testing = std.testing;

const load = common.load;
const eql = common.eql;
const usageError = common.usageError;
const optionValue = common.optionValue;
const isOption = common.isOption;
const runsDir = common.runsDir;
const loadNamed = common.loadNamed;
const lost_status = common.lost_status;
const sameRun = common.sameRun;
const Run = common.Run;

// --- wait ----------------------------------------------------------------------

/// `run wait` status when the time limit passes first, as in `timeout(1)`.
const timeout_status: u8 = 124;

const Matcher = struct {
    text: []const u8,
    compiled: ?regex.Regex,

    fn matches(self: *const Matcher, line: []const u8) bool {
        if (self.compiled) |*re| return (re.match(line) catch null) != null;
        return std.mem.indexOf(u8, line, self.text) != null;
    }
};

/// Scans `output.log` for a matching line, reading only what is new.
const LineScanner = struct {
    fd: i32,
    offset: u64 = 0,
    /// The current line so far, which has no newline yet.
    partial: std.ArrayList(u8) = .empty,

    const max_partial = 1 << 20;

    /// The first matching line in the new output, if any. `at_end` also
    /// tries a last line without a newline.
    fn scan(self: *LineScanner, arena: std.mem.Allocator, matcher: *const Matcher, at_end: bool) ?[]const u8 {
        var buf: [65536]u8 = undefined;
        while (true) {
            const rc = linux.pread(self.fd, &buf, buf.len, @intCast(self.offset));
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
            const chunk = buf[0..rc];
            self.offset += rc;
            var rest: []const u8 = chunk;
            while (std.mem.indexOfScalar(u8, rest, '\n')) |newline| {
                const piece = rest[0..newline];
                rest = rest[newline + 1 ..];
                const line = if (self.partial.items.len == 0) piece else blk: {
                    self.partial.appendSlice(arena, piece) catch {};
                    break :blk self.partial.items;
                };
                if (matcher.matches(line)) return arena.dupe(u8, line) catch line;
                self.partial.clearRetainingCapacity();
            }
            // Only whole lines match, so the line printed is the one the
            // program wrote (`READY on 8080`, not `READY on `); a last line
            // without a newline is tried once the run has ended.
            if (self.partial.items.len + rest.len <= max_partial) self.partial.appendSlice(arena, rest) catch {};
        }
        if (at_end and self.partial.items.len != 0 and matcher.matches(self.partial.items)) return self.partial.items;
        return null;
    }
};

const WaitArgs = struct {
    name: []const u8,
    pattern: ?[]const u8,
    use_regex: bool,
    timeout_ms: ?i64,
};

/// Reads `NAME [--match TEXT] [--regex] [--timeout D]`; null after printing
/// the usage or duration error, with the status to return in `status`.
fn parseWaitArgs(ctx: Context, args: []const []const u8, status: *u8) ?WaitArgs {
    var name: ?[]const u8 = null;
    var parsed = WaitArgs{ .name = "", .pattern = null, .use_regex = false, .timeout_ms = null };
    status.* = 2;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (isOption(arg, "--match")) {
            parsed.pattern = optionValue(args, &index, "--match") orelse return usage(ctx, status);
        } else if (isOption(arg, "--timeout")) {
            const text = optionValue(args, &index, "--timeout") orelse return usage(ctx, status);
            parsed.timeout_ms = state.parseDuration(text) orelse {
                ctx.errFmt("wsh: run: {s}: invalid duration\n", .{text});
                return null;
            };
        } else if (eql(arg, "--regex")) {
            parsed.use_regex = true;
        } else if (arg.len != 0 and arg[0] == '-') {
            return usage(ctx, status);
        } else if (name == null) {
            name = arg;
        } else return usage(ctx, status);
    }
    parsed.name = name orelse return usage(ctx, status);
    return parsed;
}

fn usage(ctx: Context, status: *u8) ?WaitArgs {
    status.* = usageError(ctx);
    return null;
}

/// The `--match` matcher, compiled when `--regex` was given; null with the
/// error printed when the pattern does not compile.
fn buildMatcher(ctx: Context, text: []const u8, use_regex: bool) ?Matcher {
    var matcher = Matcher{ .text = text, .compiled = null };
    if (use_regex) {
        matcher.compiled = regex.compile(ctx.arena, text) catch |e| {
            ctx.errFmt("wsh: run: {s}: {s}\n", .{ text, regex.errorMessage(e) });
            return null;
        };
    }
    return matcher;
}

/// Sleeps until the run's directory changes: inotify wakes the wait on new
/// output or a rewritten `meta.json`; the poll timeout still catches a
/// supervisor that dies without writing. The watch is made only when the
/// wait has to sleep: tearing it down costs the exiting process about 15 ms
/// in the kernel.
const Sleeper = struct {
    notify: i32 = -1,
    watch_tried: bool = false,

    fn deinit(self: *Sleeper) void {
        if (self.notify >= 0) sys.closeFd(self.notify);
    }

    /// Returns false when the caller should look again at once (the first
    /// call, on macOS, where there is no watch to make).
    fn sleep(self: *Sleeper, dir: [:0]const u8, wait_ms: i64) bool {
        if (!self.watch_tried) {
            // Look again before the first sleep: anything written before the
            // watch existed raises no event.
            self.watch_tried = true;
            // Without inotify (macOS) the wait below polls.
            if (os.is_darwin) return false;
            const rc = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
            if (linux.errno(rc) == .SUCCESS) {
                self.notify = @intCast(rc);
                _ = linux.inotify_add_watch(self.notify, dir.ptr, linux.IN.MODIFY | linux.IN.MOVED_TO | linux.IN.DELETE_SELF);
            }
            return true;
        }
        if (self.notify >= 0) {
            var fds = [_]linux.pollfd{.{ .fd = self.notify, .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&fds, 1, @intCast(wait_ms));
            var events: [4096]u8 align(8) = undefined;
            while (sys.readSome(self.notify, &events)) |n| {
                if (n == 0) break;
            }
        } else clock.sleepMs(@intCast(@min(wait_ms, 50)));
        return true;
    }
};

/// Re-reads the run's meta data; null with the error printed when the run
/// was removed, or expired and its name was reused: the replacement's
/// status and end say nothing about the run waited for.
fn reloadSame(ctx: Context, runs: []const u8, name: []const u8, run: Run) ?Run {
    const next = load(ctx.arena, runs, name) orelse {
        ctx.errFmt("wsh: run: {s}: removed while waiting\n", .{name});
        return null;
    };
    if (!sameRun(run.meta, next.meta)) {
        ctx.errFmt("wsh: run: {s}: removed while waiting\n", .{name});
        return null;
    }
    return next;
}

/// Prints the first matching line, if any; true when one was found.
fn printMatch(ctx: Context, scanner: *LineScanner, matcher: ?Matcher, at_end: bool) bool {
    var m = matcher orelse return false;
    if (scanner.fd < 0) return false;
    const line = scanner.scan(ctx.arena, &m, at_end) orelse return false;
    ctx.outFmt("{s}\n", .{line});
    return true;
}

pub fn wait(ctx: Context, args: []const []const u8) u8 {
    var status: u8 = 2;
    const parsed = parseWaitArgs(ctx, args, &status) orelse return status;
    const run_name = parsed.name;
    var run = loadNamed(ctx, run_name) orelse return 1;
    const arena = ctx.arena;

    const matcher: ?Matcher = if (parsed.pattern) |text| buildMatcher(ctx, text, parsed.use_regex) orelse return 2 else null;
    const log_path = std.fmt.allocPrintSentinel(arena, "{s}/output.log", .{run.dir}, 0) catch return 1;
    var scanner = LineScanner{ .fd = sys.openRead(log_path) orelse -1 };
    defer if (scanner.fd >= 0) sys.closeFd(scanner.fd);
    const runs = runsDir(ctx) orelse return 1;
    // The log is opened by name after the meta data was read, so the run
    // may have expired and its name been reused in between. A run's meta
    // data is never rewritten under another directory, so if a fresh read
    // still names the same run, the log opened before it is that run's.
    if (matcher != null and scanner.fd >= 0) run = reloadSame(ctx, runs, run_name, run) orelse return 1;

    var sleeper = Sleeper{};
    defer sleeper.deinit();

    const deadline = if (parsed.timeout_ms) |ms| clock.deadlineAfterMs(ms) else null;
    while (true) {
        if (printMatch(ctx, &scanner, matcher, false)) return 0;
        if (run.state.finished()) break;
        var wait_ms: i64 = 500;
        if (deadline) |limit| {
            const left = limit - clock.monotonicMs();
            if (left <= 0) {
                ctx.errFmt("wsh: run: {s}: timed out\n", .{run_name});
                return timeout_status;
            }
            wait_ms = @min(wait_ms, left);
        }
        if (!sleeper.sleep(run.dir, wait_ms)) continue;
        if (interrupted(ctx)) return 130;
        run = reloadSame(ctx, runs, run_name, run) orelse return 1;
    }

    if (printMatch(ctx, &scanner, matcher, true)) return 0;
    if (run.state == .lost) {
        ctx.errFmt("wsh: run: {s}: lost; its supervisor ended without recording a status\n", .{run_name});
        return lost_status;
    }
    if (matcher != null) {
        ctx.errFmt("wsh: run: {s}: ended with status {d} before a line matched\n", .{ run_name, run.exitStatus() });
        return if (run.exitStatus() != 0) run.exitStatus() else 1;
    }
    return run.exitStatus();
}

/// Ctrl-C in an interactive shell ends a blocking `run wait`.
fn interrupted(ctx: Context) bool {
    const sh = ctx.sh orelse return false;
    return sh.interrupted;
}

// --- kill and rm ----------------------------------------------------------------

test "line scanner matches lines across reads" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fd_rc = linux.memfd_create("wsh-test", linux.MFD.CLOEXEC);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(fd_rc));
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);

    var scanner = LineScanner{ .fd = fd };
    const matcher = Matcher{ .text = "ready on", .compiled = null };
    try testing.expectEqual(sys.WriteResult.ok, sys.writeAll(fd, "booting\nrea"));
    try testing.expect(scanner.scan(arena, &matcher, false) == null);
    try testing.expectEqual(sys.WriteResult.ok, sys.writeAll(fd, "dy on 8080\nmore\n"));
    try testing.expectEqualStrings("ready on 8080", scanner.scan(arena, &matcher, false).?);

    const anchored = Matcher{ .text = "^done$", .compiled = try regex.compile(arena, "^done$") };
    var second = LineScanner{ .fd = fd, .offset = scanner.offset };
    try testing.expectEqual(sys.WriteResult.ok, sys.writeAll(fd, "not done\ndone"));
    try testing.expect(second.scan(arena, &anchored, false) == null);
    try testing.expectEqualStrings("done", second.scan(arena, &anchored, true).?);
}

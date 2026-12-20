//! One bounded runner for the helper programs the interactive layer asks for
//! text: the command-not-found handler, `zig build -l` and the option lists of
//! the generic completion helper. None of them may freeze the prompt or leave
//! a process behind.
//!
//! The child leads its own process group (`setpgid` in the child, via
//! `proc.launch`). Its output is read with `poll` until EOF, the size cap or
//! the deadline. Then the leader is waited for with `WNOHANG` until the
//! deadline, and the whole group is killed with SIGKILL and the leader reaped,
//! so a helper that closed stdout, flooded it, or exited and left a descendant
//! holding the pipe is still gone by the deadline. There is no blocking
//! `waitpid` before the kill.

const std = @import("std");
const linux = std.os.linux;
const proc = @import("proc.zig");
const sys = @import("sys.zig");

pub const Options = struct {
    /// Milliseconds the whole run may take.
    timeout_ms: i64,
    /// Output past this many bytes stops the read; the helper then has until
    /// the deadline to exit on its own.
    max_output: usize,
    /// Send stderr to the output rather than /dev/null.
    merge_stderr: bool = false,
};

pub fn monotonicMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

/// Runs `path` with `argv` and `envp`, stdin on /dev/null, and returns what it
/// printed, cut at `max_output`. Null when it cannot start or does not exit
/// by the deadline (it and its group are killed then).
pub fn run(
    arena: std.mem.Allocator,
    path: []const u8,
    argv: []const []const u8,
    envp: [*:null]const ?[*:0]const u8,
    options: Options,
) ?[]const u8 {
    // With SIGCHLD ignored (or SA_NOCLDWAIT set) the kernel reaps the leader
    // the moment it exits, so its pid, and the group id, would stop being
    // ours before the kill. Keep it a zombie for the whole call.
    var saved: linux.Sigaction = undefined;
    // A failed query leaves `saved` undefined, so return before any field of
    // it is read.
    if (!chld_query(&saved)) return null;
    const swapped = switch (prepareChld(
        true,
        saved.handler.handler == linux.SIG.IGN or saved.flags & linux.SA.NOCLDWAIT != 0,
        setChldDefault,
    )) {
        // Auto-reaping cannot be ruled out or switched off: launching would
        // let the kernel reap the leader before the kill, so the helper is
        // unavailable instead.
        .unavailable => return null,
        .unchanged => false,
        .swapped => true,
    };
    defer if (swapped) {
        _ = linux.sigaction(.CHLD, &saved, null);
    };
    return runLeader(arena, path, argv, envp, options);
}

/// Reads the current SIGCHLD action into `out`; false when the query fails.
/// A variable so a test can make the real query path fail.
var chld_query: *const fn (*linux.Sigaction) bool = queryChld;

fn queryChld(out: *linux.Sigaction) bool {
    return linux.errno(linux.sigaction(.CHLD, null, out)) == .SUCCESS;
}

const ChldPlan = enum { unchanged, swapped, unavailable };

/// Decides what to do about the SIGCHLD disposition: leave it when it is
/// known not to auto-reap, switch it to the default when it does, and give up
/// when it cannot be read or cannot be switched.
fn prepareChld(query_ok: bool, auto_reaps: bool, set_default: *const fn () bool) ChldPlan {
    if (!query_ok) return .unavailable;
    if (!auto_reaps) return .unchanged;
    return if (set_default()) .swapped else .unavailable;
}

fn setChldDefault() bool {
    var dfl = std.mem.zeroes(linux.Sigaction);
    dfl.handler = .{ .handler = linux.SIG.DFL };
    return linux.errno(linux.sigaction(.CHLD, &dfl, null)) == .SUCCESS;
}

fn runLeader(
    arena: std.mem.Allocator,
    path: []const u8,
    argv: []const []const u8,
    envp: [*:null]const ?[*:0]const u8,
    options: Options,
) ?[]const u8 {
    const null_fd = sys.openRead("/dev/null") orelse return null;
    defer sys.closeFd(null_fd);
    // stderr gets its own descriptor opened for writing: a helper that
    // prints diagnostics must not get EBADF from a read-only /dev/null.
    const err_fd = sys.openWrite("/dev/null", true) orelse return null;
    defer sys.closeFd(err_fd);
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    var read_open = true;
    defer if (read_open) sys.closeFd(fds[0]);

    const exec = arena.create(proc.Exec) catch {
        sys.closeFd(fds[1]);
        return null;
    };
    exec.* = .{
        .path = (arena.dupeZ(u8, path) catch {
            sys.closeFd(fds[1]);
            return null;
        }).ptr,
        .argv = proc.buildArgv(arena, argv) catch {
            sys.closeFd(fds[1]);
            return null;
        },
        .envp = envp,
    };
    const stage = proc.Stage{
        .exec = exec,
        .stdio = .{ .in = null_fd, .out = fds[1], .err = if (options.merge_stderr) fds[1] else err_fd },
    };
    const launched = proc.launch(arena, &.{stage}, .{ .new_group = true }) catch {
        sys.closeFd(fds[1]);
        return null;
    };
    sys.closeFd(fds[1]);

    const deadline = monotonicMs() + options.timeout_ms;
    var output: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    var stopped = false;
    while (true) {
        const remaining = deadline - monotonicMs();
        if (remaining <= 0) break;
        var poll_fds = [_]linux.pollfd{.{ .fd = fds[0], .events = linux.POLL.IN, .revents = 0 }};
        const ready = linux.poll(&poll_fds, 1, @intCast(remaining));
        const err = linux.errno(ready);
        if (err == .INTR) continue;
        if (err != .SUCCESS) break;
        if (ready == 0) continue;
        const n = sys.readSome(fds[0], &buf) orelse break;
        if (n == 0) {
            stopped = true;
            break;
        }
        // Keep what still fits of this chunk, then stop reading.
        const room = options.max_output -| output.items.len;
        output.appendSlice(arena, buf[0..@min(n, room)]) catch break;
        if (n > room) {
            stopped = true;
            break;
        }
    }
    sys.closeFd(fds[0]);
    read_open = false;

    const exited = waitBy(launched.pids[0], launched.pgid, deadline);
    if (!exited or !stopped) return null;
    return output.items;
}

/// Waits for the leader `pid` with `WNOHANG` until `deadline` (monotonic ms).
/// Then the whole group `pgid` is killed, so a descendant that outlived the
/// leader goes too, and the leader is reaped. The leader is only reaped after
/// the kill, so its group id cannot have been reused. True when the leader
/// exited on its own in time.
///
/// `run` keeps SIGCHLD from auto-reaping the leader, so `.lost` is only a
/// fallback (another thread or a failed sigaction).
///
/// Ownership rule: the group is only signalled while the leader is proven
/// ours, that is still running or left as a zombie by `WNOWAIT` (its pid, and
/// so the group id, cannot be reused until we reap it). If `waitid` fails for
/// any other reason (ECHILD when SIGCHLD is ignored or `trap '' CHLD` made the
/// kernel auto-reap it), the leader is gone and the pid may already belong to
/// someone else, so nothing is signalled and nothing is reaped.
fn waitBy(pid: i32, pgid: i32, deadline: i64) bool {
    var exited = false;
    while (true) {
        switch (leaderState(pid)) {
            .lost => return true,
            .zombie => {
                exited = true;
                break;
            },
            .running => {},
        }
        if (monotonicMs() >= deadline) break;
        const nap = linux.timespec{ .sec = 0, .nsec = 2_000_000 };
        _ = linux.nanosleep(&nap, null);
    }
    proc.signalGroup(pgid, .KILL);
    proc.signalProcess(pid, .KILL);
    _ = proc.waitPid(pid, 0);
    return exited;
}

const LeaderState = enum { running, zombie, lost };

/// `.zombie` when `pid` has exited and is left unreaped (`WNOWAIT`, so still
/// ours); `.lost` when `waitid` fails for a reason other than EINTR.
fn leaderState(pid: i32) LeaderState {
    var info = std.mem.zeroes(linux.siginfo_t);
    while (true) {
        const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS) return .lost;
        return if (info.fields.common.first.piduid.pid != 0) .zombie else .running;
    }
}

// --- tests -----------------------------------------------------------------

const testing = std.testing;

fn testEnvp(arena: std.mem.Allocator) ![*:null]const ?[*:0]const u8 {
    const list = try arena.allocSentinel(?[*:0]const u8, 1, null);
    list[0] = "PATH=/usr/bin:/bin";
    return list.ptr;
}

fn scriptPath(arena: std.mem.Allocator, name: []const u8, text: []const u8) ![:0]const u8 {
    const path = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-helper-{d}-{s}", .{ linux.getpid(), name }, 0);
    const fs = @import("fs.zig");
    if (!fs.writeFile(path, text)) return error.WriteFailed;
    return path;
}

/// Test helper: fails unless `pid`, a process a killed helper started, exits.
///
/// `run` reaps the leader itself, so `expectNoChildren` checks it at once. A
/// descendant is not our child and cannot be checked at once: `run` has sent
/// it SIGKILL through the group, but the kernel only marks the signal pending
/// and wakes it, and it exits the next time the scheduler runs it. That is
/// often after `run` returns, idle machine or not (seen as state R, ppid 1,
/// SIGKILL in SigPnd), and then its new parent, init, reaps it, not us. So
/// wait for the exit itself on a pidfd, which turns readable once the process
/// has exited (zombie or reaped), instead of sampling `kill(pid, 0)`. The
/// bound only turns a real survivor, the `sleep 30` the tests start, into a
/// failure.
pub fn expectGone(pid: i32) !void {
    const rc = linux.pidfd_open(pid, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        // Already exited and reaped. EINVAL is the same for a reaped leader
        // whose number lives on as the group id of a member still dying: the
        // pid exists, but no process has it.
        .SRCH, .INVAL => return,
        else => return error.PidfdOpenFailed,
    }
    const fd: i32 = @intCast(rc);
    defer sys.closeFd(fd);
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    while (true) {
        const ready = linux.poll(&fds, 1, 10_000);
        switch (linux.errno(ready)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.PollFailed,
        }
    }
    try testing.expect(fds[0].revents & linux.POLL.IN != 0);
}

/// Fails when the test process has any child left, running or zombie.
pub fn expectNoChildren() !void {
    var status: u32 = 0;
    const rc = linux.wait4(-1, &status, linux.W.NOHANG, null);
    try testing.expectEqual(linux.E.CHILD, linux.errno(rc));
}

fn readPid(path: [:0]const u8) !i32 {
    const fs = @import("fs.zig");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const text = (try fs.readFileAlloc(arena_state.allocator(), path, 64)) orelse return error.NoPid;
    return try std.fmt.parseInt(i32, std.mem.trim(u8, text, " \n"), 10);
}

fn replacePid(arena: std.mem.Allocator, text: []const u8, pidfile: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, text, "%s").?;
    return std.fmt.allocPrint(arena, "{s}{s}{s}", .{ text[0..at], pidfile, text[at + 2 ..] });
}

/// Runs `script` under /bin/sh and checks it returns null by the deadline and
/// that the process whose pid the script wrote to `pidfile` is gone.
fn expectKilled(name: []const u8, script_text: []const u8, timeout_ms: i64) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pidfile = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-helper-{d}-{s}.pid", .{ linux.getpid(), name }, 0);
    defer _ = linux.unlink(pidfile.ptr);
    const body = try replacePid(arena, script_text, pidfile);
    const script = try scriptPath(arena, name, body);
    defer _ = linux.unlink(script.ptr);
    const started = monotonicMs();
    const out = run(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), .{ .timeout_ms = timeout_ms, .max_output = 4096 });
    try testing.expect(out == null);
    try testing.expect(monotonicMs() - started < timeout_ms + 1500);
    const pid = try readPid(pidfile);
    // The leader is reaped by `run`; a descendant exits on its own schedule
    // (see `expectGone`).
    try expectGone(pid);
    try expectNoChildren();
}

test "a helper that answers in time is read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = run(arena, "/bin/echo", &.{ "echo", "hi" }, try testEnvp(arena), .{ .timeout_ms = 2000, .max_output = 4096 });
    try testing.expectEqualStrings("hi\n", out.?);
    try expectNoChildren();
}

test "a helper that writes to stderr still returns its stdout" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try scriptPath(arena, "stderr", "echo diag >&2 || exit 9\necho out\n");
    defer _ = linux.unlink(script.ptr);
    const out = run(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), .{ .timeout_ms = 2000, .max_output = 4096 });
    try testing.expectEqualStrings("out\n", out.?);
    try expectNoChildren();
}

test "with SIGCHLD ignored the leader is still ours and the group is killed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pidfile = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-helper-{d}-lost.pid", .{linux.getpid()}, 0);
    defer _ = linux.unlink(pidfile.ptr);
    const body = try replacePid(arena, "sleep 30 &\necho $! > %s\nexit 0\n", pidfile);
    const script = try scriptPath(arena, "lost", body);
    defer _ = linux.unlink(script.ptr);

    var old: linux.Sigaction = undefined;
    var ign = std.mem.zeroes(linux.Sigaction);
    ign.handler = .{ .handler = linux.SIG.IGN };
    _ = linux.sigaction(.CHLD, &ign, &old);
    defer _ = linux.sigaction(.CHLD, &old, null);

    const started = monotonicMs();
    _ = run(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), .{ .timeout_ms = 400, .max_output = 4096 });
    try testing.expect(monotonicMs() - started < 2500);
    const pid = try readPid(pidfile);
    try expectGone(pid);
    // The leader was reaped by us, and the ignore is back.
    try expectNoChildren();
    var now: linux.Sigaction = undefined;
    _ = linux.sigaction(.CHLD, null, &now);
    try testing.expect(now.handler.handler == linux.SIG.IGN);
}

fn failSet() bool {
    return false;
}

fn okSet() bool {
    return true;
}

test "an unreadable or unswitchable SIGCHLD disposition makes the helper unavailable" {
    try testing.expectEqual(ChldPlan.unavailable, prepareChld(false, false, okSet));
    try testing.expectEqual(ChldPlan.unavailable, prepareChld(true, true, failSet));
    try testing.expectEqual(ChldPlan.swapped, prepareChld(true, true, okSet));
    try testing.expectEqual(ChldPlan.unchanged, prepareChld(true, false, failSet));
}

test "a failed SIGCHLD query returns null without launching or reading the saved action" {
    const Hook = struct {
        var calls: u32 = 0;
        fn fail(_: *linux.Sigaction) bool {
            calls += 1;
            return false;
        }
    };
    const real = chld_query;
    chld_query = Hook.fail;
    defer chld_query = real;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const envp: [*:null]const ?[*:0]const u8 = &.{null};
    const out = run(arena_state.allocator(), "/bin/echo", &.{ "echo", "hi" }, envp, .{ .timeout_ms = 2000, .max_output = 100 });
    try testing.expect(out == null);
    try testing.expectEqual(@as(u32, 1), Hook.calls);
}

test "a helper that closes stdout and keeps running is killed at the deadline" {
    // The `sleep` is recorded, not the leader: `expectNoChildren` already
    // covers the leader, and the group kill must reach the descendant too.
    try expectKilled("closer", "exec 1>&-\nsleep 30 &\necho $! > %s\nwait\n", 300);
}

test "a helper that floods its output is killed at the deadline" {
    try expectKilled("flood", "echo $$ > %s\ntrap '' PIPE\nwhile :; do echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx 2>/dev/null; done\n", 300);
}

test "a descendant holding the pipe after the leader exits is killed" {
    try expectKilled("orphan", "sleep 30 &\necho $! > %s\nexit 0\n", 300);
}

test "output past max_output is cut at the limit, not dropped with its chunk" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // One byte first, then a burst larger than the cap: the second read
    // crosses the limit, and the bytes that still fit must be kept.
    const script = try scriptPath(arena, "cap", "printf a\nsleep 0.3\nhead -c 8192 /dev/zero | tr '\\000' b\n");
    defer _ = linux.unlink(script.ptr);
    const out = run(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), .{ .timeout_ms = 3000, .max_output = 4096 });
    try testing.expectEqual(@as(usize, 4096), out.?.len);
    try testing.expectEqual(@as(u8, 'a'), out.?[0]);
    try testing.expectEqual(@as(u8, 'b'), out.?[4095]);
}

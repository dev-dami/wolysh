//! A bounded blocking `flock`: the caller sleeps until the lock is free, and
//! gives up after a deadline or when the user interrupts.
//!
//! Polling `flock(LOCK_NB)` with naps lets a shell that writes in a burst
//! release and re-take the lock inside the poller's nap, so the poller wins
//! only by chance. A blocking `flock` is queued with the kernel, which wakes
//! the waiter on unlock. A blocking call has no timeout of its own, and
//! interrupting it with a timer signal would take SIGALRM away from the
//! user's `trap ... ALRM` and any timer inherited across `exec`.
//!
//! So the blocking call is made by a helper process instead. An `flock` lock
//! belongs to the open file description, which a child created without
//! `CLONE_FILES` shares through its copy of the descriptor: when the helper's
//! blocking `flock` returns, the lock is the caller's. The shell waits for
//! the helper with `ppoll` on its pidfd, which takes a timeout and returns
//! early on any signal, so Ctrl-C is seen at once. On timeout or interrupt
//! the helper is killed, and an `flock(LOCK_NB)` on the caller's descriptor
//! then tells whether it got the lock first.
//!
//! The shell's own signal state is never changed: SIGALRM, interval timers
//! and traps behave exactly as they would with no lock contention. The
//! helper shares memory (`CLONE_VM`, so nothing is copied), has every signal
//! blocked (so no shell handler ever runs in it), sends no SIGCHLD
//! (`exit_signal` 0, so the job reaper's `waitpid(-1)` never sees it), closes
//! every other descriptor (so it cannot hold a pipe open), and dies with the
//! shell (`PR_SET_PDEATHSIG`).

const std = @import("std");
const os = @import("os.zig");
const linux = os.linux;
const posix = std.posix;

pub const Result = union(enum) {
    acquired,
    /// The deadline passed with the lock still held by someone else.
    timeout,
    /// `interrupted` said to stop (Ctrl-C) before the lock was free.
    interrupted,
    /// `flock` failed for another reason (`ENOLCK`, `EBADF`, ...).
    failed: linux.E,
};

/// Returns true when the wait should stop, such as a pending SIGINT. Called
/// after each signal that wakes the wait.
pub const StopCheck = *const fn () bool;

/// `wait4` flag for a child whose exit signal is not SIGCHLD.
const WCLONE: u32 = 0x80000000;

/// The helper's stack. The shell is single-threaded and reaps the helper
/// before `lockExclusive` returns, so one stack is enough.
var helper_stack: [16 * 1024]u8 align(16) = undefined;

const HelperArg = struct {
    fd: i32,
    parent: linux.pid_t,
};

/// Helper exit statuses that are not `flock` errnos. Linux errnos stop below
/// 200, so these cannot be mistaken for one (a bare `1` would read as EPERM).
const status_parent_gone: u8 = 200;
const status_no_close_range: u8 = 201;

/// Runs in the helper. Only raw syscalls: it shares the shell's memory and
/// thread pointer, so it must not touch anything the shell might be using.
fn helper(arg_addr: usize) callconv(.c) u8 {
    const arg: *const HelperArg = @ptrFromInt(arg_addr);
    const fd = arg.fd;
    _ = linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(linux.SIG.KILL), 0, 0, 0);
    // The shell died before the line above: nothing is waiting for the lock.
    if (linux.getppid() != arg.parent) return status_parent_gone;
    // `close_range` needs Linux 5.9. Without it the helper would keep the
    // shell's descriptors (a pipe write end, say) open for the whole wait, so
    // it gives up and the caller polls instead.
    if (fd > 0 and linux.errno(linux.close_range(0, fd - 1, .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) return status_no_close_range;
    if (linux.errno(linux.close_range(fd + 1, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = false })) != .SUCCESS) return status_no_close_range;
    while (true) switch (linux.errno(linux.flock(fd, posix.LOCK.EX))) {
        .SUCCESS => return 0,
        .INTR => continue,
        else => |e| return @intCast(@intFromEnum(e)),
    };
}

pub fn monotonicNs() u64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

fn tryLock(fd: i32) ?Result {
    return switch (linux.errno(linux.flock(fd, posix.LOCK.EX | posix.LOCK.NB))) {
        .SUCCESS => .acquired,
        .AGAIN => null,
        else => |e| .{ .failed = e },
    };
}

fn stopRequested(stop: ?StopCheck) bool {
    return if (stop) |check| check() else false;
}

/// Takes an exclusive `flock` on `fd`, waiting at most `wait_ms`. A free
/// lock returns at once without starting anything. `stop`, when given, is
/// asked after every signal that arrives during the wait; when it returns
/// true the wait ends with `.interrupted` and the lock is not taken.
pub fn lockExclusive(fd: i32, wait_ms: u64, stop: ?StopCheck) Result {
    if (tryLock(fd)) |r| return r;
    const deadline = monotonicNs() + wait_ms * std.time.ns_per_ms;
    return waitWithHelper(fd, deadline, stop) orelse pollUntil(fd, deadline, stop);
}

/// What changes when someone replaces or rewrites a file: enough to tell that
/// a lock holder is making progress.
const FileStamp = struct { present: bool = false, ino: u64 = 0, size: u64 = 0, sec: i64 = 0, nsec: u32 = 0 };

fn fileStamp(path: [*:0]const u8) FileStamp {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .{ .MTIME = true, .SIZE = true, .INO = true }, &st)) != .SUCCESS) return .{};
    return .{ .present = true, .ino = st.ino, .size = st.size, .sec = st.mtime.sec, .nsec = st.mtime.nsec };
}

/// Like `lockExclusive`, but a wait of `wait_ms` that ends while the file at
/// `watched` has changed is not final: the holders ahead are getting through,
/// so it waits again. Only a whole wait with the file unchanged (a stuck
/// holder), or `cap_ms` in total, gives `.timeout`. A waiter woken from a
/// queue of shells that release and re-take the lock in bursts can be passed
/// over for longer than any fixed `wait_ms`.
pub fn lockWhileProgress(fd: i32, wait_ms: u64, cap_ms: u64, stop: ?StopCheck, watched: [*:0]const u8) Result {
    const end = monotonicNs() + cap_ms * std.time.ns_per_ms;
    var seen = fileStamp(watched);
    while (true) {
        const left_ms = (end -| monotonicNs()) / std.time.ns_per_ms;
        const r = lockExclusive(fd, @min(wait_ms, left_ms), stop);
        if (r != .timeout or left_ms <= wait_ms) return r;
        const now = fileStamp(watched);
        if (std.meta.eql(now, seen)) return r;
        seen = now;
    }
}

/// Fallback when no helper can be started (macOS, an old kernel without
/// `CLONE_PIDFD`, a process limit) or the helper cannot close the shell's
/// descriptors (a kernel before 5.9, which lacks `close_range`): poll with
/// short naps.
fn pollUntil(fd: i32, deadline: u64, stop: ?StopCheck) Result {
    while (true) {
        // The interrupt first: a lock that came free meanwhile must not be
        // taken for a command the user has already cancelled.
        if (stopRequested(stop)) return .interrupted;
        if (tryLock(fd)) |r| return r;
        const now = monotonicNs();
        if (now >= deadline) return .timeout;
        const nap = @min(deadline - now, std.time.ns_per_ms);
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = @intCast(nap) }, null);
    }
}

/// Starts the helper that waits for the lock for us, with a pidfd in `pidfd`.
/// Null when it could not be started.
fn startHelper(fd: i32, pidfd: *i32) ?linux.pid_t {
    const arg: HelperArg = .{ .fd = fd, .parent = linux.getpid() };
    // Block every signal around the clone so the helper starts with all of
    // them blocked and no shell handler can run in it; the shell's own mask
    // is back right after, so a signal that came meanwhile is only delayed.
    const all = linux.sigfillset();
    var old_mask: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.SETMASK, &all, &old_mask);
    const stack_top = @intFromPtr(&helper_stack) + helper_stack.len;
    const rc = linux.clone(helper, stack_top, linux.CLONE.VM | linux.CLONE.PIDFD, @intFromPtr(&arg), pidfd, 0, null);
    _ = linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

const HelperWait = enum { exited, stopped, timeout };

/// Waits for the helper behind `pidfd` to exit, a stop request or the deadline.
fn awaitHelper(pidfd: i32, deadline: u64, stop: ?StopCheck, wait_mask: *const linux.sigset_t) HelperWait {
    while (true) {
        if (stopRequested(stop)) return .stopped;
        const now = monotonicNs();
        if (now >= deadline) return .timeout;
        const left = deadline - now;
        var ts: linux.timespec = .{ .sec = @intCast(left / std.time.ns_per_s), .nsec = @intCast(left % std.time.ns_per_s) };
        var fds = [_]linux.pollfd{.{ .fd = pidfd, .events = linux.POLL.IN, .revents = 0 }};
        const prc = linux.ppoll(&fds, 1, &ts, wait_mask);
        switch (linux.errno(prc)) {
            .SUCCESS => if (prc > 0) return .exited,
            .INTR => if (stopRequested(stop)) return .stopped,
            else => return .timeout,
        }
    }
}

/// Null when the helper could not be started.
fn waitWithHelper(fd: i32, deadline: u64, stop: ?StopCheck) ?Result {
    // macOS has no `clone`: a child always raises SIGCHLD and shows up in
    // `waitpid(-1)`, so the lock is polled there.
    if (os.is_darwin) return null;
    var pidfd: i32 = -1;
    const pid = startHelper(fd, &pidfd) orelse return null;
    defer _ = linux.close(pidfd);

    // Signals stay blocked except inside `ppoll`, whose mask argument opens
    // them atomically with the wait. A SIGINT that arrives between the stop
    // check and the wait is then delivered by it (EINTR), not lost.
    const all = linux.sigfillset();
    var wait_mask: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.SETMASK, &all, &wait_mask);
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &wait_mask, null);
    const waited = awaitHelper(pidfd, deadline, stop, &wait_mask);
    const exited = waited == .exited;
    const stopped = waited == .stopped;
    if (!exited) _ = linux.kill(pid, .KILL);
    var status: u32 = 0;
    while (true) switch (linux.errno(linux.wait4(pid, &status, WCLONE, null))) {
        .INTR => continue,
        else => break,
    };
    // The helper may have taken the lock just before it was killed; it is
    // ours either way, through the shared open file description.
    if (linux.W.IFEXITED(status)) {
        // The helper never waited on the lock; poll for the rest of the time.
        const code = linux.W.EXITSTATUS(status);
        if (code == status_parent_gone or code == status_no_close_range) return null;
    }
    if (linux.W.IFEXITED(status) and linux.W.EXITSTATUS(status) != 0) {
        return .{ .failed = @enumFromInt(linux.W.EXITSTATUS(status)) };
    }
    const held = tryLock(fd);
    // A cancel that arrived while the holder was letting go wins over the
    // lock, which is given back.
    if (stopped or stopRequested(stop)) {
        if (held != null and held.? == .acquired) _ = linux.flock(fd, posix.LOCK.UN);
        return .interrupted;
    }
    return held orelse .timeout;
}

// --- tests -------------------------------------------------------------------

const testing = std.testing;

fn openLockFile(name: [:0]const u8) i32 {
    const rc = linux.openat(linux.AT.FDCWD, name.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600);
    std.debug.assert(linux.errno(rc) == .SUCCESS);
    return @intCast(rc);
}

const Itimerval = os.Itimerval;

fn setitimer(new: *const Itimerval, old: ?*Itimerval) bool {
    return linux.errno(os.setRealTimer(new, old)) == .SUCCESS;
}

var alarms_seen: std.atomic.Value(u32) = std.atomic.Value(u32).init(0);

fn countAlarm(_: linux.SIG) callconv(.c) void {
    _ = alarms_seen.fetchAdd(1, .monotonic);
}

fn installAlarmCounter(saved: *linux.Sigaction) void {
    var act = std.mem.zeroes(linux.Sigaction);
    act.handler = .{ .handler = countAlarm };
    _ = linux.sigaction(.ALRM, &act, saved);
}

fn tmpPath(buf: []u8, tag: []const u8) [:0]const u8 {
    return std.fmt.bufPrintZ(buf, "/tmp/wsh-timedlock-{d}-{s}", .{ linux.getpid(), tag }) catch unreachable;
}

test "a lock held elsewhere times out without touching the SIGALRM action" {
    var buf: [64]u8 = undefined;
    const path = tmpPath(&buf, "a");
    defer _ = linux.unlink(path.ptr);
    const holder = openLockFile(path);
    defer _ = linux.close(holder);
    try testing.expectEqual(Result.acquired, lockExclusive(holder, 100, null));
    const waiter = openLockFile(path);
    defer _ = linux.close(waiter);

    var user = std.mem.zeroes(linux.Sigaction);
    user.handler = .{ .handler = linux.SIG.IGN };
    var saved: linux.Sigaction = undefined;
    _ = linux.sigaction(.ALRM, &user, &saved);
    defer _ = linux.sigaction(.ALRM, &saved, null);

    const t0 = monotonicNs();
    try testing.expectEqual(Result.timeout, lockExclusive(waiter, 200, null));
    const took_ms = (monotonicNs() - t0) / std.time.ns_per_ms;
    try testing.expect(took_ms >= 190 and took_ms < 1000);

    var now: linux.Sigaction = undefined;
    _ = linux.sigaction(.ALRM, null, &now);
    try testing.expect(now.handler.handler == linux.SIG.IGN);
    var timer: Itimerval = .{};
    try testing.expect(setitimer(&.{}, &timer));
    try testing.expect(timer.value_sec == 0 and timer.value_usec == 0);
    // The waiter does not hold the lock after a timeout.
    try testing.expectEqual(linux.E.AGAIN, linux.errno(linux.flock(waiter, posix.LOCK.EX | posix.LOCK.NB)));
}

test "a lock released while waiting is acquired promptly" {
    var buf: [64]u8 = undefined;
    const path = tmpPath(&buf, "b");
    defer _ = linux.unlink(path.ptr);
    const holder = openLockFile(path);
    try testing.expectEqual(Result.acquired, lockExclusive(holder, 100, null));
    const waiter = openLockFile(path);
    defer _ = linux.close(waiter);
    defer _ = linux.close(holder);

    const rc = linux.fork();
    if (rc == 0) {
        // Child: release after a moment. It shares the open file description
        // with `holder`, so closing is not enough; unlock explicitly.
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 150 * std.time.ns_per_ms }, null);
        _ = linux.flock(holder, posix.LOCK.UN);
        linux.exit(0);
    }
    const t0 = monotonicNs();
    try testing.expectEqual(Result.acquired, lockExclusive(waiter, 5000, null));
    const took_ms = (monotonicNs() - t0) / std.time.ns_per_ms;
    try testing.expect(took_ms >= 100 and took_ms < 1000);
    // The lock is the waiter's own: another description cannot take it.
    const third = openLockFile(path);
    defer _ = linux.close(third);
    try testing.expectEqual(linux.E.AGAIN, linux.errno(linux.flock(third, posix.LOCK.EX | posix.LOCK.NB)));
    var status: u32 = 0;
    _ = linux.waitpid(@intCast(rc), &status, 0);
}

test "a user's interval timer fires on time during the wait and keeps its schedule (I1)" {
    var buf: [64]u8 = undefined;
    const path = tmpPath(&buf, "c");
    defer _ = linux.unlink(path.ptr);
    const holder = openLockFile(path);
    defer _ = linux.close(holder);
    try testing.expectEqual(Result.acquired, lockExclusive(holder, 100, null));
    const waiter = openLockFile(path);
    defer _ = linux.close(waiter);

    var saved: linux.Sigaction = undefined;
    installAlarmCounter(&saved);
    defer _ = linux.sigaction(.ALRM, &saved, null);
    alarms_seen.store(0, .monotonic);

    // One alarm due inside the wait, then a 60 s timer that must keep counting.
    try testing.expect(setitimer(&.{ .value_usec = 50_000 }, null));
    try testing.expectEqual(Result.timeout, lockExclusive(waiter, 200, null));
    try testing.expectEqual(@as(u32, 1), alarms_seen.load(.monotonic));

    try testing.expect(setitimer(&.{ .value_sec = 60 }, null));
    try testing.expectEqual(Result.timeout, lockExclusive(waiter, 100, null));
    var timer: Itimerval = .{};
    try testing.expect(setitimer(&.{}, &timer));
    try testing.expect(timer.value_sec >= 58 and timer.value_sec <= 60);
    try testing.expectEqual(@as(u32, 1), alarms_seen.load(.monotonic));
}

test "a SIGALRM sent during the wait reaches the user's handler (I2)" {
    var buf: [64]u8 = undefined;
    const path = tmpPath(&buf, "d");
    defer _ = linux.unlink(path.ptr);
    const holder = openLockFile(path);
    defer _ = linux.close(holder);
    try testing.expectEqual(Result.acquired, lockExclusive(holder, 100, null));
    const waiter = openLockFile(path);
    defer _ = linux.close(waiter);

    var saved: linux.Sigaction = undefined;
    installAlarmCounter(&saved);
    defer _ = linux.sigaction(.ALRM, &saved, null);
    alarms_seen.store(0, .monotonic);

    const me = linux.getpid();
    const rc = linux.fork();
    if (rc == 0) {
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 50 * std.time.ns_per_ms }, null);
        _ = linux.kill(me, .ALRM);
        linux.exit(0);
    }
    try testing.expectEqual(Result.timeout, lockExclusive(waiter, 200, null));
    var status: u32 = 0;
    _ = linux.waitpid(@intCast(rc), &status, 0);
    try testing.expectEqual(@as(u32, 1), alarms_seen.load(.monotonic));
}

var stop_now: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn onTestInterrupt(_: linux.SIG) callconv(.c) void {
    stop_now.store(true, .monotonic);
}

fn testStop() bool {
    return stop_now.load(.monotonic);
}

test "an interrupt ends the wait at once, without the lock" {
    var buf: [64]u8 = undefined;
    const path = tmpPath(&buf, "e");
    defer _ = linux.unlink(path.ptr);
    const holder = openLockFile(path);
    defer _ = linux.close(holder);
    try testing.expectEqual(Result.acquired, lockExclusive(holder, 100, null));
    const waiter = openLockFile(path);
    defer _ = linux.close(waiter);

    // SIGUSR1 stands in for Ctrl-C, so the test runner's SIGINT is untouched.
    var act = std.mem.zeroes(linux.Sigaction);
    act.handler = .{ .handler = onTestInterrupt };
    var saved: linux.Sigaction = undefined;
    _ = linux.sigaction(.USR1, &act, &saved);
    defer _ = linux.sigaction(.USR1, &saved, null);
    stop_now.store(false, .monotonic);

    const me = linux.getpid();
    const rc = linux.fork();
    if (rc == 0) {
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 100 * std.time.ns_per_ms }, null);
        _ = linux.kill(me, .USR1);
        linux.exit(0);
    }
    const t0 = monotonicNs();
    try testing.expectEqual(Result.interrupted, lockExclusive(waiter, 5000, testStop));
    const took_ms = (monotonicNs() - t0) / std.time.ns_per_ms;
    var status: u32 = 0;
    _ = linux.waitpid(@intCast(rc), &status, 0);
    try testing.expect(took_ms < 1000);
    try testing.expectEqual(linux.E.AGAIN, linux.errno(linux.flock(waiter, posix.LOCK.EX | posix.LOCK.NB)));
}

test "a short wait stays short (I3)" {
    var buf: [64]u8 = undefined;
    const path = tmpPath(&buf, "f");
    defer _ = linux.unlink(path.ptr);
    const holder = openLockFile(path);
    defer _ = linux.close(holder);
    try testing.expectEqual(Result.acquired, lockExclusive(holder, 100, null));
    const waiter = openLockFile(path);
    defer _ = linux.close(waiter);
    const t0 = monotonicNs();
    try testing.expectEqual(Result.timeout, lockExclusive(waiter, 5, null));
    const took_ms = (monotonicNs() - t0) / std.time.ns_per_ms;
    // The wait must follow its own 5 ms bound, not the multi-second bound the
    // callers use by default. A loaded machine can stretch 5 ms by tens or
    // hundreds of milliseconds, so the bound is one only a real bug exceeds.
    try testing.expect(took_ms < 1000);
}

fn alwaysStop() bool {
    return true;
}

test "an interrupt already pending when the wait starts ends it at once" {
    var buf: [64]u8 = undefined;
    const path = tmpPath(&buf, "pending");
    defer _ = linux.unlink(path.ptr);
    const holder = openLockFile(path);
    defer _ = linux.close(holder);
    try testing.expectEqual(Result.acquired, lockExclusive(holder, 100, null));
    const waiter = openLockFile(path);
    defer _ = linux.close(waiter);

    // The signal handler ran before the wait could block, so no EINTR comes:
    // only the stop check can end the wait.
    const t0 = monotonicNs();
    try testing.expectEqual(Result.interrupted, lockExclusive(waiter, 5000, alwaysStop));
    try testing.expect((monotonicNs() - t0) / std.time.ns_per_ms < 1000);
    try testing.expectEqual(linux.E.AGAIN, linux.errno(linux.flock(waiter, posix.LOCK.EX | posix.LOCK.NB)));
}

test "the polling fallback checks for an interrupt before taking the lock" {
    var buf: [64]u8 = undefined;
    const path = tmpPath(&buf, "pollstop");
    defer _ = linux.unlink(path.ptr);
    const fd = openLockFile(path);
    defer _ = linux.close(fd);
    const deadline = monotonicNs() + 1000 * std.time.ns_per_ms;
    try testing.expectEqual(Result.interrupted, pollUntil(fd, deadline, alwaysStop));
    // Free lock, but the interrupt won: it is not held.
    const other = openLockFile(path);
    defer _ = linux.close(other);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.flock(other, posix.LOCK.EX | posix.LOCK.NB)));
}

/// Test holder: takes the lock, rewrites `store` (temp file and rename, as the
/// real store is written) every 50 ms for `busy_ms`, unlocks and exits.
fn forkWriter(lock_fd: i32, store: [:0]const u8, tmp: [:0]const u8, busy_ms: u64) linux.pid_t {
    const rc = linux.fork();
    if (rc != 0) return @intCast(rc);
    const t0 = monotonicNs();
    var n: u8 = 0;
    while ((monotonicNs() - t0) / std.time.ns_per_ms < busy_ms) : (n +%= 1) {
        const f = openLockFile(tmp);
        _ = linux.write(f, &[_]u8{n}, 1);
        _ = linux.close(f);
        _ = linux.rename(tmp.ptr, store.ptr);
        _ = linux.nanosleep(&.{ .sec = 0, .nsec = 50 * std.time.ns_per_ms }, null);
    }
    _ = linux.flock(lock_fd, posix.LOCK.UN);
    linux.exit(0);
}

test "a waiter outlasts the wait while the holder keeps rewriting the store" {
    var b1: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    var b3: [64]u8 = undefined;
    const lock_path = tmpPath(&b1, "p");
    const store = tmpPath(&b2, "ps");
    const tmp = tmpPath(&b3, "pt");
    defer _ = linux.unlink(lock_path.ptr);
    defer _ = linux.unlink(store.ptr);
    defer _ = linux.unlink(tmp.ptr);
    const holder = openLockFile(lock_path);
    defer _ = linux.close(holder);
    try testing.expectEqual(Result.acquired, lockExclusive(holder, 100, null));
    const waiter = openLockFile(lock_path);
    defer _ = linux.close(waiter);
    const pid = forkWriter(holder, store, tmp, 700);
    // 700 ms of writes against a 200 ms wait: only the progress rule gets in.
    try testing.expectEqual(Result.acquired, lockWhileProgress(waiter, 200, 5000, null, store.ptr));
    var status: u32 = 0;
    _ = linux.waitpid(pid, &status, 0);
}

test "a holder that never writes still times out after one wait" {
    var b1: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    const lock_path = tmpPath(&b1, "q");
    const store = tmpPath(&b2, "qs");
    defer _ = linux.unlink(lock_path.ptr);
    const holder = openLockFile(lock_path);
    defer _ = linux.close(holder);
    try testing.expectEqual(Result.acquired, lockExclusive(holder, 100, null));
    const waiter = openLockFile(lock_path);
    defer _ = linux.close(waiter);
    const t0 = monotonicNs();
    try testing.expectEqual(Result.timeout, lockWhileProgress(waiter, 200, 5000, null, store.ptr));
    const took_ms = (monotonicNs() - t0) / std.time.ns_per_ms;
    try testing.expect(took_ms >= 190 and took_ms < 1000);
}

test "the overall cap ends the wait even while the holder keeps writing" {
    var b1: [64]u8 = undefined;
    var b2: [64]u8 = undefined;
    var b3: [64]u8 = undefined;
    const lock_path = tmpPath(&b1, "r");
    const store = tmpPath(&b2, "rs");
    const tmp = tmpPath(&b3, "rt");
    defer _ = linux.unlink(lock_path.ptr);
    defer _ = linux.unlink(store.ptr);
    defer _ = linux.unlink(tmp.ptr);
    const holder = openLockFile(lock_path);
    defer _ = linux.close(holder);
    try testing.expectEqual(Result.acquired, lockExclusive(holder, 100, null));
    const waiter = openLockFile(lock_path);
    defer _ = linux.close(waiter);
    const pid = forkWriter(holder, store, tmp, 1500);
    const t0 = monotonicNs();
    try testing.expectEqual(Result.timeout, lockWhileProgress(waiter, 200, 600, null, store.ptr));
    const took_ms = (monotonicNs() - t0) / std.time.ns_per_ms;
    try testing.expect(took_ms >= 550 and took_ms < 1200);
    _ = linux.kill(pid, .KILL);
    var status: u32 = 0;
    _ = linux.waitpid(pid, &status, 0);
}

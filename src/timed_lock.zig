//! A bounded blocking `flock`: the caller sleeps in the kernel until the lock
//! is free, and gives up after a deadline.
//!
//! Polling `flock(LOCK_NB)` with naps lets a shell that writes in a burst
//! release and re-take the lock inside the poller's nap, so the poller wins
//! only by chance. A blocking `flock` is queued with the kernel, which wakes
//! the waiter on unlock. A blocking call has no timeout of its own and a
//! stopped holder must not hang the shell, so the wait is interrupted by a
//! repeating `ITIMER_REAL` tick whose SIGALRM handler is installed without
//! `SA_RESTART`: `flock` then returns `EINTR` and the loop checks the clock.
//! The tick repeats, rather than firing once at the deadline, because a
//! signal that lands just before the syscall is entered would otherwise be
//! consumed and the call would block with no timer left.
//!
//! The SIGALRM action, the signal mask and any interval timer the shell
//! already had (one survives `exec`) are put back afterwards, so a user's
//! `trap ... ALRM` is unaffected. An existing timer's countdown is carried
//! across the wait; if it ran out meanwhile it is re-armed to fire at once,
//! after the user's own handler is back. The shell is single-threaded, which
//! is what makes swapping a process-wide signal action safe.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;

pub const Result = union(enum) {
    acquired,
    /// The deadline passed with the lock still held by someone else.
    timeout,
    /// `flock` failed for another reason (`ENOLCK`, `EBADF`, ...).
    failed: linux.E,
};

/// Kernel `struct itimerval`: microseconds, unlike the `itimerspec` std
/// declares for `setitimer`.
const Itimerval = extern struct {
    interval_sec: i64 = 0,
    interval_usec: i64 = 0,
    value_sec: i64 = 0,
    value_usec: i64 = 0,
};

const ITIMER_REAL = 0;

/// How often the wait wakes to look at the clock.
const tick_us = 50_000;

fn setitimer(new: *const Itimerval, old: ?*Itimerval) bool {
    return linux.errno(linux.syscall3(.setitimer, ITIMER_REAL, @intFromPtr(new), @intFromPtr(old))) == .SUCCESS;
}

fn noop(_: linux.SIG) callconv(.c) void {}

pub fn monotonicNs() u64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return 0;
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Takes an exclusive `flock` on `fd`, waiting at most `wait_ms`. Free locks
/// return at once without touching any signal state.
pub fn lockExclusive(fd: i32, wait_ms: u64) Result {
    switch (linux.errno(linux.flock(fd, posix.LOCK.EX | posix.LOCK.NB))) {
        .SUCCESS => return .acquired,
        .AGAIN => {},
        else => |e| return .{ .failed = e },
    }
    const started = monotonicNs();
    const deadline = started + wait_ms * std.time.ns_per_ms;

    var act = std.mem.zeroes(linux.Sigaction);
    act.handler = .{ .handler = noop };
    var old_act: linux.Sigaction = undefined;
    // Without a readable action there is no way to put it back: fail rather
    // than leave the user's SIGALRM handler replaced.
    if (linux.errno(linux.sigaction(.ALRM, null, &old_act)) != .SUCCESS) return .{ .failed = .INVAL };
    var unblock = linux.sigemptyset();
    linux.sigaddset(&unblock, .ALRM);
    var old_mask: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.UNBLOCK, &unblock, &old_mask);
    if (linux.errno(linux.sigaction(.ALRM, &act, null)) != .SUCCESS) {
        _ = linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null);
        return .{ .failed = .INVAL };
    }
    const tick: Itimerval = .{ .interval_usec = tick_us, .value_usec = tick_us };
    var old_timer: Itimerval = .{};
    const timer_set = setitimer(&tick, &old_timer);

    var result: Result = .timeout;
    // Without a timer nothing would interrupt the wait: poll instead of
    // blocking, so a stuck holder still cannot hang the shell.
    const flags: i32 = if (timer_set) posix.LOCK.EX else posix.LOCK.EX | posix.LOCK.NB;
    while (true) {
        switch (linux.errno(linux.flock(fd, flags))) {
            .SUCCESS => {
                result = .acquired;
                break;
            },
            .INTR => {},
            .AGAIN => _ = linux.nanosleep(&.{ .sec = 0, .nsec = 1_000_000 }, null),
            else => |e| {
                result = .{ .failed = e };
                break;
            },
        }
        if (monotonicNs() >= deadline) break;
    }

    if (timer_set) {
        var restore = old_timer;
        if (old_timer.value_sec != 0 or old_timer.value_usec != 0) {
            const elapsed_us: i64 = @intCast((monotonicNs() - started) / 1000);
            const left = old_timer.value_sec * 1_000_000 + old_timer.value_usec - elapsed_us;
            // Ran out meanwhile: fire as soon as the user's handler is back.
            const us = if (left < 1) 1 else left;
            restore.value_sec = @divTrunc(us, 1_000_000);
            restore.value_usec = @mod(us, 1_000_000);
        }
        _ = setitimer(&restore, null);
    }
    _ = linux.sigaction(.ALRM, &old_act, null);
    _ = linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null);
    return result;
}

// --- tests -------------------------------------------------------------------

const testing = std.testing;

fn openLockFile(name: [:0]const u8) i32 {
    const rc = linux.openat(linux.AT.FDCWD, name.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600);
    std.debug.assert(linux.errno(rc) == .SUCCESS);
    return @intCast(rc);
}

fn currentAlrm() linux.Sigaction {
    var cur: linux.Sigaction = undefined;
    _ = linux.sigaction(.ALRM, null, &cur);
    return cur;
}

test "a lock held elsewhere times out, and the SIGALRM action and timer are put back" {
    var buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&buf, "/tmp/wsh-timedlock-{d}-a", .{linux.getpid()});
    defer _ = linux.unlink(path.ptr);
    const holder = openLockFile(path);
    defer _ = linux.close(holder);
    try testing.expectEqual(.acquired, lockExclusive(holder, 100));
    const waiter = openLockFile(path);
    defer _ = linux.close(waiter);

    // A distinctive user action, so a restore of the wrong one is visible.
    var user = std.mem.zeroes(linux.Sigaction);
    user.handler = .{ .handler = linux.SIG.IGN };
    var saved: linux.Sigaction = undefined;
    _ = linux.sigaction(.ALRM, &user, &saved);
    defer _ = linux.sigaction(.ALRM, &saved, null);

    const t0 = monotonicNs();
    try testing.expectEqual(.timeout, lockExclusive(waiter, 200));
    const took_ms = (monotonicNs() - t0) / std.time.ns_per_ms;
    try testing.expect(took_ms >= 190 and took_ms < 1000);

    const now = currentAlrm();
    try testing.expect(now.handler.handler == linux.SIG.IGN);
    var timer: Itimerval = .{};
    try testing.expect(setitimer(&.{}, &timer));
    try testing.expect(timer.value_sec == 0 and timer.value_usec == 0);
}

test "a lock released while waiting is acquired promptly" {
    var buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&buf, "/tmp/wsh-timedlock-{d}-b", .{linux.getpid()});
    defer _ = linux.unlink(path.ptr);
    const holder = openLockFile(path);
    try testing.expectEqual(.acquired, lockExclusive(holder, 100));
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
    try testing.expectEqual(.acquired, lockExclusive(waiter, 5000));
    const took_ms = (monotonicNs() - t0) / std.time.ns_per_ms;
    try testing.expect(took_ms >= 100 and took_ms < 1000);
    var status: u32 = 0;
    _ = linux.waitpid(@intCast(rc), &status, 0);
}

test "an interval timer the shell already had keeps counting" {
    var buf: [64]u8 = undefined;
    const path = try std.fmt.bufPrintZ(&buf, "/tmp/wsh-timedlock-{d}-c", .{linux.getpid()});
    defer _ = linux.unlink(path.ptr);
    const holder = openLockFile(path);
    defer _ = linux.close(holder);
    try testing.expectEqual(.acquired, lockExclusive(holder, 100));
    const waiter = openLockFile(path);
    defer _ = linux.close(waiter);

    var ign = std.mem.zeroes(linux.Sigaction);
    ign.handler = .{ .handler = linux.SIG.IGN };
    var saved: linux.Sigaction = undefined;
    _ = linux.sigaction(.ALRM, &ign, &saved);
    defer _ = linux.sigaction(.ALRM, &saved, null);

    // A 60 s timer: after a 100 ms wait about 59.9 s must remain.
    try testing.expect(setitimer(&.{ .value_sec = 60 }, null));
    try testing.expectEqual(.timeout, lockExclusive(waiter, 100));
    var timer: Itimerval = .{};
    try testing.expect(setitimer(&.{}, &timer));
    try testing.expect(timer.value_sec >= 58 and timer.value_sec <= 60);
}

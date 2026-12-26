//! Runs a program under a supervisor that kills it after a time limit.

const std = @import("std");
const os = @import("../os.zig");
const sys = @import("../sys.zig");
const signals = @import("signals.zig");
const wait = @import("wait.zig");
const launch_mod = @import("launch.zig");

const linux = os.linux;

const setHandler = signals.setHandler;
const signalBit = signals.signalBit;
const resetSignals = signals.resetSignals;
const decode = wait.decode;
const Stage = launch_mod.Stage;
const childRun = launch_mod.childRun;
const closeAllBut = launch_mod.closeAllBut;

/// A program `launchSupervised` started: the supervisor's pid, which is also
/// the process group the program runs in, and a pidfd that turns readable
/// once the supervisor has exited.
pub const Detached = struct { pid: i32, pidfd: i32 };

/// Starts `stage` under a supervisor that is not the shell's child, by a
/// double fork: an intermediate child forks the supervisor and exits at once,
/// and the shell reaps the intermediate before returning. The supervisor is
/// then init's (or a subreaper's) child, so `waitpid(-1)` never sees it:
/// `wait`, `wait -n`, job reaping and `parallel` cannot reap it or block on
/// it, and it never becomes the shell's zombie. A pipe tells the shell its
/// pid; it goes on only after the shell holds a pidfd on it, so the pid
/// cannot be reused before the shell can tell whether it exited. A clone
/// child with no exit signal looked simpler, but `execve` resets the exit
/// signal to SIGCHLD (seen in `/proc/PID/stat`), so it does not stay hidden.
///
/// The supervisor is a forked shell that never execs. It leads a new process
/// group, forks the program into it and waits. When the program exits it
/// writes a trailer to the program's stdout, a NUL and the exit status in
/// decimal (`supervisorTrailer`), because init, not the shell, reaps
/// whatever the double fork started. Then, and when its alarm goes off
/// `limit_ms` (0 for none) after the start or when `alive` (the read end of
/// a pipe only the shell holds open for writing) reaches EOF, it kills its
/// whole group, itself included, so anything the program left behind goes
/// too. The alarm and the pipe hold the limit when the shell itself is gone:
/// nothing like PR_SET_PDEATHSIG survives the double fork, and a shell killed
/// by SIGKILL can no longer stop a listing that hangs. The caller keeps the
/// write end of `alive`; closing it also stops the run.
pub fn launchSupervised(stage: Stage, alive: i32, limit_ms: u64) error{ForkFailed}!Detached {
    // The shell tells the supervisor to go on (`go`); the intermediate tells
    // the shell the supervisor's pid (`report`).
    var go: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })) != .SUCCESS) return error.ForkFailed;
    var report: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&report, .{ .CLOEXEC = true })) != .SUCCESS) {
        sys.closeFd(go[0]);
        sys.closeFd(go[1]);
        return error.ForkFailed;
    }
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) {
        for ([_]i32{ go[0], go[1], report[0], report[1] }) |fd| sys.closeFd(fd);
        return error.ForkFailed;
    }
    if (rc == 0) {
        sys.closeFd(go[1]);
        sys.closeFd(report[0]);
        const inner = linux.fork();
        if (linux.errno(inner) != .SUCCESS) linux.exit(1);
        if (inner == 0) {
            sys.closeFd(report[1]);
            _ = linux.setpgid(0, 0);
            var byte: [1]u8 = undefined;
            while (true) {
                const n = linux.read(go[0], &byte, 1);
                if (linux.errno(n) == .INTR) continue;
                // EOF: the shell gave up on it.
                if (linux.errno(n) != .SUCCESS or n != 1) linux.exit(127);
                break;
            }
            supervise(stage, alive, limit_ms);
        }
        const child: i32 = @intCast(inner);
        // Both set the group, so neither has to win the race.
        _ = linux.setpgid(child, child);
        // Neither call took (a seccomp filter, say): the supervisor would
        // share the shell's group and a descendant of the program could
        // outlive every cleanup. Report no pid, so the shell refuses to run.
        if (linux.getpgid(child) != child) {
            linux.exit(0);
        }
        _ = linux.write(report[1], std.mem.asBytes(&child), @sizeOf(i32));
        linux.exit(0);
    }
    sys.closeFd(go[0]);
    sys.closeFd(report[1]);
    defer sys.closeFd(go[1]);
    defer sys.closeFd(report[0]);
    // The intermediate exits at once; reap it now so it never lingers.
    var status: u32 = 0;
    while (linux.errno(linux.wait4(@intCast(rc), &status, 0, null)) == .INTR) {}
    var pid: i32 = 0;
    const got = linux.read(report[0], std.mem.asBytes(&pid), @sizeOf(i32));
    if (linux.errno(got) != .SUCCESS or got != @sizeOf(i32) or pid <= 0) return error.ForkFailed;
    // Until the byte below, the supervisor waits, so `pid` is still its own.
    const fd_rc = linux.pidfd_open(pid, 0);
    // Closing `go` unwritten (the defer) makes it exit without running.
    if (linux.errno(fd_rc) != .SUCCESS) return error.ForkFailed;
    _ = linux.write(go[1], "g", 1);
    return .{ .pid = pid, .pidfd = @intCast(fd_rc) };
}

/// The trailer the supervisor writes after the program's own output: a NUL,
/// which a text listing never prints, then the exit status in decimal (128 +
/// the signal for a program killed by one, as `$?` reports it).
pub fn supervisorTrailer(buf: *[8]u8, code: u8) []const u8 {
    return std.fmt.bufPrint(buf, "\x00{d}", .{code}) catch unreachable;
}

/// The supervisor leads its own process group. Both `setpgid` calls can
/// fail (a seccomp filter, say), and the supervisor then shares the shell's
/// group, where a group-wide kill would take the shell and its other jobs.
var supervisor_leads_group = false;
/// The program the supervisor started, 0 until it has one.
var supervisor_child: i32 = 0;
/// A pidfd for `supervisor_child`, -1 until it has one. Once the program is
/// reaped its pid may belong to an unrelated process, but a signal through
/// the pidfd still reaches only the program (or nothing, ESRCH).
var supervisor_pidfd: i32 = -1;

const KillTarget = union(enum) {
    /// The supervisor's whole process group.
    group,
    /// The program, through its pidfd.
    pidfd: i32,
    /// The program by pid: only before the pidfd exists, while the program
    /// is not yet reaped and so still owns the pid.
    pid: i32,
};

/// What the supervisor's cleanup sends SIGKILL to: its whole group when it
/// leads that group, else only the program it started, through the pidfd
/// once there is one, never a pid it has reaped. Null when there is none yet.
fn supervisorKillTarget(leads_group: bool, child: i32, pidfd: i32) ?KillTarget {
    if (leads_group) return .group;
    if (pidfd >= 0) return .{ .pidfd = pidfd };
    if (child > 0) return .{ .pid = child };
    return null;
}

fn killSupervised() void {
    const target = supervisorKillTarget(supervisor_leads_group, supervisor_child, supervisor_pidfd) orelse return;
    switch (target) {
        .group => _ = linux.kill(0, .KILL),
        .pidfd => |fd| _ = linux.pidfd_send_signal(fd, .KILL, null, 0),
        .pid => |pid| _ = linux.kill(pid, .KILL),
    }
}

/// Kills the caller's whole process group, the caller included, or only
/// the program when the group is not the supervisor's own.
fn killOwnGroup() noreturn {
    killSupervised();
    linux.exit(137);
}

fn onSupervisorAlarm(_: linux.SIG) callconv(.c) void {
    killSupervised();
    // Outside its own group the kill above spared the supervisor.
    if (!supervisor_leads_group) linux.exit(137);
}

/// The supervisor's side of `launchSupervised`; never returns.
fn supervise(stage: Stage, alive: i32, limit_ms: u64) noreturn {
    supervisor_leads_group = linux.getpgid(0) == linux.getpid();
    resetSignals();
    // Not the shell's handlers: its SIGCHLD handler would reap the program
    // first, and an ignored SIGCHLD reaps it before its status can be read.
    setHandler(.CHLD, linux.SIG.DFL);
    // A trailer written to a reader that is gone fails with EPIPE instead.
    setHandler(.PIPE, linux.SIG.IGN);
    // The shell's stop request (`Background.finish`, by pidfd): SIGTERM's
    // default would end only the supervisor and leave the program running.
    setHandler(.TERM, onSupervisorAlarm);
    var keep = [_]i32{ stage.stdio.in, stage.stdio.out, stage.stdio.err, alive };
    var kept: usize = 0;
    for (keep) |fd| {
        if (fd < 0) continue;
        keep[kept] = fd;
        kept += 1;
    }
    closeAllBut(keep[0..kept]);

    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) killOwnGroup();
    if (rc == 0) {
        sys.closeFd(alive);
        // `childRun` leaves a signal the user ignores (`trap '' TERM`) alone,
        // but here it is the supervisor's handler, which exec would reset.
        if (signals.trap_ignored & signalBit(.TERM) != 0) setHandler(.TERM, linux.SIG.IGN);
        const none = std.mem.zeroes(linux.sigset_t);
        childRun(&.{ .stage = stage, .fd_in = stage.stdio.in, .fd_out = stage.stdio.out, .unblock_mask = &none });
    }
    const child: i32 = @intCast(rc);
    supervisor_child = child;
    // A forked child has no timer, so only the supervisor carries it. The
    // handler kills the group; SIGALRM's default would end only the
    // supervisor and leave the program running.
    if (limit_ms > 0) {
        setHandler(.ALRM, onSupervisorAlarm);
        _ = os.setRealTimer(&.{ .value_sec = @intCast(limit_ms / 1000), .value_usec = @intCast((limit_ms % 1000) * 1000) }, null);
    }
    const empty = std.mem.zeroes(linux.sigset_t);
    _ = linux.sigprocmask(linux.SIG.SETMASK, &empty, null);

    const pidfd_rc = linux.pidfd_open(child, 0);
    if (linux.errno(pidfd_rc) != .SUCCESS) killOwnGroup();
    // From here on cleanup signals the pidfd: after `wait4` below the pid is
    // free for reuse, and the trailer write or the alarm may still kill.
    supervisor_pidfd = @intCast(pidfd_rc);
    var fds = [_]linux.pollfd{
        .{ .fd = @intCast(pidfd_rc), .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = alive, .events = linux.POLL.IN, .revents = 0 },
    };
    while (true) {
        const n = linux.poll(&fds, fds.len, -1);
        switch (linux.errno(n)) {
            .SUCCESS => {},
            .INTR => continue,
            else => killOwnGroup(),
        }
        // EOF (or anything at all) on `alive`: the shell is gone.
        if (fds[1].revents != 0) killOwnGroup();
        if (fds[0].revents != 0) break;
    }
    var wstatus: u32 = 0;
    while (true) {
        const w = linux.wait4(child, &wstatus, 0, null);
        switch (linux.errno(w)) {
            .SUCCESS => break,
            .INTR => continue,
            else => killOwnGroup(),
        }
    }
    var buf: [8]u8 = undefined;
    const trailer = supervisorTrailer(&buf, decode(wstatus).exitCode());
    var done: usize = 0;
    while (done < trailer.len) {
        const w = linux.write(stage.stdio.out, trailer[done..].ptr, trailer.len - done);
        switch (linux.errno(w)) {
            .SUCCESS => done += w,
            .INTR => continue,
            else => killOwnGroup(),
        }
    }
    // Whatever the program left running goes with it.
    killOwnGroup();
}

test "the supervisor kills its group only when it leads that group" {
    try std.testing.expectEqual(@as(?KillTarget, .group), supervisorKillTarget(true, 0, -1));
    try std.testing.expectEqual(@as(?KillTarget, .group), supervisorKillTarget(true, 4242, 7));
    // Still in the shell's group: never `kill(0)`, only the program.
    try std.testing.expectEqual(@as(?KillTarget, .{ .pid = 4242 }), supervisorKillTarget(false, 4242, -1));
    try std.testing.expectEqual(@as(?KillTarget, null), supervisorKillTarget(false, 0, -1));
}

test "the supervisor signals its reaped program only through the pidfd" {
    // Once the pidfd exists the program may be reaped and its pid reused,
    // so the bare pid is never a target again.
    try std.testing.expectEqual(@as(?KillTarget, .{ .pidfd = 7 }), supervisorKillTarget(false, 4242, 7));

    // A pidfd of a reaped child signals nothing, where its old pid might.
    const rc = linux.fork();
    if (rc == 0) linux.exit(0);
    const child: i32 = @intCast(rc);
    const fd_rc = linux.pidfd_open(child, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(fd_rc));
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    var status: u32 = 0;
    while (linux.errno(linux.wait4(child, &status, 0, null)) == .INTR) {}
    try std.testing.expectEqual(linux.E.SRCH, linux.errno(linux.pidfd_send_signal(fd, .KILL, null, 0)));
}

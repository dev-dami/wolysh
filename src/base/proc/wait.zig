//! Waits for children and reads how they ended.

const std = @import("std");
const os = @import("../os.zig");
const clock = @import("../clock.zig");
const signals = @import("signals.zig");

const linux = os.linux;

pub const StatusKind = enum { exited, signaled, stopped, continued };

pub const Status = struct {
    kind: StatusKind,
    code: u8 = 0,
    sig: u32 = 0,
    /// The signal that killed the process left a core dump (`WCOREDUMP`).
    core: bool = false,

    pub fn exitCode(self: Status) u8 {
        return switch (self.kind) {
            .exited => self.code,
            .signaled => 128 +% @as(u8, @intCast(@min(self.sig, 127))),
            .stopped => 128 +% @as(u8, @intCast(@min(self.sig, 127))),
            .continued => 0,
        };
    }
};

pub fn decode(wstatus: u32) Status {
    if (linux.W.IFEXITED(wstatus)) return .{ .kind = .exited, .code = linux.W.EXITSTATUS(wstatus) };
    if (linux.W.IFSIGNALED(wstatus)) return .{ .kind = .signaled, .sig = @intFromEnum(linux.W.TERMSIG(wstatus)), .core = wstatus & 0x80 != 0 };
    if (linux.W.IFSTOPPED(wstatus)) return .{ .kind = .stopped, .sig = @intFromEnum(linux.W.STOPSIG(wstatus)) };
    return .{ .kind = .continued };
}

/// Children reaped (exited or killed) since the shell last ran its CHLD
/// trap. Bash runs that trap once per reaped child, not once per burst of
/// SIGCHLD, which the kernel coalesces.
var reaped_children: u32 = 0;

pub fn countReaped(status: Status) void {
    if (status.kind != .exited and status.kind != .signaled) return;
    reaped_children +|= 1;
    if (os.is_darwin) last_reap_ms = clock.monotonicMs();
}

/// macOS lets a parent reap a child before it sends the SIGCHLD for it. That
/// signal then finds nothing to reap, like one from `kill`, though its child
/// has been counted.
var last_reap_ms: i64 = std.math.minInt(i64) / 2;

const late_signal_ms = 50;

/// Whether a SIGCHLD that left nothing to reap belongs to a child counted just
/// before. Never on Linux, nor for one this shell's own `kill` sent. Time has
/// to decide: macOS names the child in `si_pid`, but leaves it blank, as for
/// `kill`, for some of the children that exit together.
pub fn lateChildSignal() bool {
    if (!os.is_darwin) return false;
    defer signals.sent_child_signal = false;
    return !signals.sent_child_signal and clock.monotonicMs() - last_reap_ms < late_signal_ms;
}

/// Returns and clears the number of children reaped since the last call.
pub fn takeReapedCount() u32 {
    const n = reaped_children;
    reaped_children = 0;
    return n;
}

/// Waits for one pid. Returns null with `WNOHANG` when nothing is ready.
pub fn waitPid(pid: i32, flags: u32) ?Status {
    var wstatus: u32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &wstatus, flags);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS) return null;
        const p: i32 = @intCast(rc);
        if (p == 0) return null;
        const status = decode(wstatus);
        countReaped(status);
        return status;
    }
}

/// `waitPid` for a child this process started and has not reaped. A child
/// the kernel already reaped, as it does while SIGCHLD is ignored, fails
/// with ECHILD: it is gone and its status lost, so it counts as exited with
/// 0, as a wait reports such a child in other shells. Without this a wait
/// for it would never end.
pub fn waitOwnChild(pid: i32, flags: u32) ?Status {
    var wstatus: u32 = 0;
    while (true) {
        const rc = linux.waitpid(pid, &wstatus, flags);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err == .CHILD) return .{ .kind = .exited, .code = 0 };
        if (err != .SUCCESS or rc == 0) return null;
        const status = decode(wstatus);
        countReaped(status);
        return status;
    }
}

pub const ChildEvent = struct { pid: i32, status: Status };

pub fn waitAny(flags: u32) ?ChildEvent {
    var wstatus: u32 = 0;
    while (true) {
        const rc = linux.waitpid(-1, &wstatus, flags);
        const err = linux.errno(rc);
        if (err == .INTR) {
            // Ctrl-C in an interactive shell ends `wait -n` instead of resuming it.
            if (signals.interrupt_flag) |flag| {
                if (flag.*) return null;
            }
            continue;
        }
        if (err != .SUCCESS or rc == 0) return null;
        const status = decode(wstatus);
        countReaped(status);
        return .{ .pid = @intCast(rc), .status = status };
    }
}

//! Signal names and handlers, and what a child process gets back.

const std = @import("std");
const os = @import("../os.zig");
const sys = @import("../sys.zig");
const clock = @import("../clock.zig");

const linux = os.linux;

/// Signals whose disposition may differ from the default, so that a child
/// resets only those. All of them until `recordEntryDispositions` has looked.
var nondefault: u64 = std.math.maxInt(u64);

/// Call when a disposition is set without `setHandler`.
pub fn noteHandler(sig: linux.SIG, handler: ?linux.Sigaction.handler_fn) void {
    // SIG_DFL is the null handler.
    if (handler == null) nondefault &= ~signalBit(sig) else nondefault |= signalBit(sig);
}

pub fn setHandler(sig: linux.SIG, handler: ?linux.Sigaction.handler_fn) void {
    noteHandler(sig, handler);
    setHandlerUnrecorded(sig, handler);
}

/// For a child that borrows the shell's memory: its dispositions are its own,
/// but the record of them is the shell's.
pub fn setHandlerUnrecorded(sig: linux.SIG, handler: ?linux.Sigaction.handler_fn) void {
    var act = std.mem.zeroes(linux.Sigaction);
    act.handler = .{ .handler = handler };
    _ = linux.sigaction(sig, &act, null);
}

/// Dispositions in force before `trap` first changed each signal, so `trap -
/// SIG` puts back what the shell itself had (an interactive shell ignores
/// SIGINT, for instance).
var original_actions: [linux.NSIG]?linux.Sigaction = [_]?linux.Sigaction{null} ** linux.NSIG;
/// Signals a `trap '' SIG` ignores. Children keep ignoring them.
pub var trap_ignored: u64 = 0;
/// Signals a trap handler catches.
var trap_caught: u64 = 0;

/// Signals already ignored when the shell started. Bash lists them in `trap`
/// output (`trap -- '' SIGTSTP`), so a script sees what it inherited.
var entry_ignored: u64 = 0;

/// Notes which signals the shell inherited as ignored. Call once at start-up,
/// before the shell changes any disposition.
pub fn recordEntryDispositions() void {
    var sig: u32 = 1;
    while (sig <= os.max_signal) : (sig += 1) {
        // The std wrapper asserts on these (they cannot have handlers).
        if (sig == @intFromEnum(linux.SIG.KILL) or sig == @intFromEnum(linux.SIG.STOP)) continue;
        var current: linux.Sigaction = undefined;
        if (linux.errno(linux.sigaction(@enumFromInt(sig), null, &current)) != .SUCCESS) continue;
        noteHandler(@enumFromInt(sig), current.handler.handler);
        const handler = current.handler.handler orelse continue;
        if (@intFromPtr(handler) == @intFromPtr(linux.SIG.IGN.?)) entry_ignored |= @as(u64, 1) << @intCast(sig - 1);
    }
    // With SIGCHLD ignored the kernel reaps every child at once and the
    // shell reads no status (`(exit 4)` would give 0). Bash installs its
    // own SIGCHLD handling whatever it inherited and starts programs with
    // the inherited SIG_IGN, as after `trap '' CHLD` (`installHandler`).
    if (ignoredOnEntry(@intFromEnum(linux.SIG.CHLD))) {
        setHandler(.CHLD, linux.SIG.DFL);
        trap_ignored |= signalBit(.CHLD);
    }
}

pub fn ignoredOnEntry(sig: u32) bool {
    if (sig < 1 or sig > os.max_signal) return false;
    return entry_ignored & (@as(u64, 1) << @intCast(sig - 1)) != 0;
}

/// Shell signals a child must find ignored because the shell did. SIGCHLD is
/// `trap_ignored`'s: a child that runs shell code must not ignore it.
fn staysIgnored(sig: linux.SIG) bool {
    return sig != .CHLD and std.mem.indexOfScalar(linux.SIG, &shell_signals, sig) != null and ignoredOnEntry(@intFromEnum(sig));
}

/// What a subshell does with a signal its parent's trap caught.
pub fn untrappedHandler(sig: linux.SIG) ?linux.Sigaction.handler_fn {
    return if (staysIgnored(sig)) linux.SIG.IGN else linux.SIG.DFL;
}

pub fn signalBit(sig: linux.SIG) u64 {
    return @as(u64, 1) << @intCast(@intFromEnum(sig) - 1);
}

/// Installs a disposition for one signal. Used by `trap`.
pub fn installHandler(sig: linux.SIG, handler: ?linux.Sigaction.handler_fn) void {
    if (sig == .KILL or sig == .STOP) return;
    const ignoring = if (handler) |h| @intFromPtr(h) == @intFromPtr(linux.SIG.IGN.?) else false;
    var act = std.mem.zeroes(linux.Sigaction);
    // An ignored SIGCHLD makes the kernel reap every child at once, so the
    // shell could never read a status. Bash keeps its own SIGCHLD handling
    // after `trap '' CHLD` and only starts programs with it ignored, which
    // `ignoreTrappedChld` does just before `execve`.
    act.handler = .{ .handler = if (ignoring and sig == .CHLD) linux.SIG.DFL else handler };
    var old: linux.Sigaction = undefined;
    if (linux.errno(linux.sigaction(sig, &act, &old)) != .SUCCESS) return;
    noteHandler(sig, act.handler.handler);
    const index = @intFromEnum(sig);
    if (original_actions[index] == null) original_actions[index] = old;
    trap_ignored &= ~signalBit(sig);
    trap_caught &= ~signalBit(sig);
    if (ignoring) trap_ignored |= signalBit(sig) else if (handler != null) trap_caught |= signalBit(sig);
}

/// `trap - SIG`: puts back the disposition the shell had before any trap. In
/// the interactive shell that is its own handling, so `trap - INT` does not
/// let Ctrl-C kill the shell.
pub fn restoreHandler(sig: linux.SIG) void {
    if (sig == .KILL or sig == .STOP) return;
    trap_ignored &= ~signalBit(sig);
    trap_caught &= ~signalBit(sig);
    // The shell's own default hides that its programs inherit the ignore.
    if (sig == .CHLD and ignoredOnEntry(@intFromEnum(sig))) trap_ignored |= signalBit(sig);
    if (interrupt_flag != null) {
        if (interactiveDisposition(sig)) |own| return setHandler(sig, own);
    }
    const original = original_actions[@intFromEnum(sig)] orelse {
        // Never trapped, so an inherited ignore still holds.
        const inherited = sig != .CHLD and ignoredOnEntry(@intFromEnum(sig));
        return setHandler(sig, if (inherited) linux.SIG.IGN else linux.SIG.DFL);
    };
    noteHandler(sig, original.handler.handler);
    _ = linux.sigaction(sig, &original, null);
}

/// True when the shell started with `sig` at its default action, so catching
/// it changes nothing but the chance to run cleanup first.
pub fn startedDefault(sig: linux.SIG) bool {
    if (isUncatchable(sig)) return true;
    // SIG_DFL is the null handler.
    if (original_actions[@intFromEnum(sig)]) |original| return original.handler.handler == null;
    var current: linux.Sigaction = undefined;
    if (linux.errno(linux.sigaction(sig, null, &current)) != .SUCCESS) return false;
    return current.handler.handler == null;
}

/// Signals that can never be caught or ignored.
pub fn isUncatchable(sig: linux.SIG) bool {
    return sig == .KILL or sig == .STOP;
}

/// Resolves `INT`, `SIGINT`, `int` or `2` to a signal number.
pub fn signalFromName(text: []const u8) ?linux.SIG {
    var buf: [16]u8 = undefined;
    var name = text;
    if (std.mem.startsWith(u8, name, "SIG") or std.mem.startsWith(u8, name, "sig")) name = name[3..];
    if (name.len == 0 or name.len > buf.len) return null;
    for (name, 0..) |c, i| buf[i] = std.ascii.toUpper(c);
    name = buf[0..name.len];

    if (std.fmt.parseInt(u32, name, 10)) |n| {
        if (n == 0 or n > os.max_signal) return null;
        return @enumFromInt(n);
    } else |_| {}

    const known = [_]struct { []const u8, linux.SIG }{
        .{ "HUP", .HUP },       .{ "INT", .INT },   .{ "QUIT", .QUIT },
        .{ "ILL", .ILL },       .{ "TRAP", .TRAP }, .{ "ABRT", .ABRT },
        .{ "BUS", .BUS },       .{ "FPE", .FPE },   .{ "KILL", .KILL },
        .{ "USR1", .USR1 },     .{ "SEGV", .SEGV }, .{ "USR2", .USR2 },
        .{ "PIPE", .PIPE },     .{ "ALRM", .ALRM }, .{ "TERM", .TERM },
        .{ "CHLD", .CHLD },     .{ "CONT", .CONT }, .{ "STOP", .STOP },
        .{ "TSTP", .TSTP },     .{ "TTIN", .TTIN }, .{ "TTOU", .TTOU },
        .{ "URG", .URG },       .{ "XCPU", .XCPU }, .{ "XFSZ", .XFSZ },
        .{ "VTALRM", .VTALRM }, .{ "PROF", .PROF }, .{ "WINCH", .WINCH },
        .{ "IO", .IO },         .{ "SYS", .SYS },
    };
    for (known) |entry| {
        if (std.mem.eql(u8, name, entry[0])) return entry[1];
    }
    // `EMT` and `INFO`.
    if (os.is_darwin) {
        for (os.signal_names[1..], 1..) |known_name, n| {
            if (std.mem.eql(u8, name, known_name)) return @enumFromInt(n);
        }
    }
    return null;
}

/// Canonical short name of a signal number, without the `SIG` prefix.
pub fn signalName(sig: u32) []const u8 {
    if (sig == 0 or sig > os.max_signal) return "0";
    if (os.is_darwin) return os.signal_names[sig];
    const named: linux.SIG = @enumFromInt(sig);
    return switch (named) {
        .HUP => "HUP",
        .INT => "INT",
        .QUIT => "QUIT",
        .ILL => "ILL",
        .TRAP => "TRAP",
        .ABRT => "ABRT",
        .BUS => "BUS",
        .FPE => "FPE",
        .KILL => "KILL",
        .USR1 => "USR1",
        .SEGV => "SEGV",
        .USR2 => "USR2",
        .PIPE => "PIPE",
        .ALRM => "ALRM",
        .TERM => "TERM",
        .CHLD => "CHLD",
        .CONT => "CONT",
        .STOP => "STOP",
        .TSTP => "TSTP",
        .TTIN => "TTIN",
        .TTOU => "TTOU",
        .URG => "URG",
        .XCPU => "XCPU",
        .XFSZ => "XFSZ",
        .VTALRM => "VTALRM",
        .PROF => "PROF",
        .WINCH => "WINCH",
        .IO => "IO",
        .SYS => "SYS",
        else => "SIG",
    };
}

/// The interactive shell's `Shell.interrupted`, raised by the SIGINT and SIGHUP
/// handlers. Volatile because a handler writes it behind the compiler's back.
pub var interrupt_flag: ?*volatile bool = null;
var hangup_received: std.atomic.Value(bool) = std.atomic.Value(bool).init(false);

fn onInterrupt(_: linux.SIG) callconv(.c) void {
    if (interrupt_flag) |flag| flag.* = true;
}

fn onHangup(_: linux.SIG) callconv(.c) void {
    hangup_received.store(true, .monotonic);
    if (interrupt_flag) |flag| flag.* = true;
    // The shell may be blocked waiting for a foreground job; hang that up too,
    // as a real terminal hangup does, so the shell gets to act on it.
    var foreground: linux.pid_t = 0;
    if (linux.errno(linux.tcgetpgrp(0, &foreground)) != .SUCCESS or foreground <= 0) return;
    if (foreground != @as(linux.pid_t, @intCast(linux.getpgid(0)))) _ = linux.kill(-foreground, .HUP);
}

/// What the interactive shell does with `sig` when no trap is set.
fn interactiveDisposition(sig: linux.SIG) ?linux.Sigaction.handler_fn {
    return switch (sig) {
        .INT => onInterrupt,
        .HUP => onHangup,
        .TERM, .QUIT, .TSTP, .TTIN, .TTOU, .PIPE => linux.SIG.IGN,
        else => null,
    };
}

/// True once Ctrl-C (or SIGHUP) reached the interactive shell and the command
/// line has not been reset yet.
pub fn interruptRaised() bool {
    return if (interrupt_flag) |flag| flag.* else false;
}

/// True once SIGHUP reached the interactive shell; the REPL then hangs up.
pub fn hangupPending() bool {
    return hangup_received.load(.monotonic);
}

/// Dispositions for the interactive shell. SIGINT and SIGHUP are caught
/// without `SA_RESTART`, so a blocking read or wait returns EINTR instead of
/// resuming and the command line can stop; SIGTERM is ignored, as in bash.
pub fn shellSignals(interrupted: *bool) void {
    interrupt_flag = interrupted;
    // Job control needs programs that stop, so Bash starts an interactive
    // shell's programs with these at the default whatever it inherited.
    for (stop_signals) |sig| entry_ignored &= ~signalBit(sig);
    setHandler(.INT, onInterrupt);
    setHandler(.HUP, onHangup);
    setHandler(.TERM, linux.SIG.IGN);
    setHandler(.QUIT, linux.SIG.IGN);
    setHandler(.TSTP, linux.SIG.IGN);
    setHandler(.TTIN, linux.SIG.IGN);
    setHandler(.TTOU, linux.SIG.IGN);
    setHandler(.PIPE, linux.SIG.IGN);
}

/// Children must get the default dispositions back, otherwise Ctrl-C would be
/// ignored by everything the shell starts. Ignored signals survive `execve`,
/// and caught ones would run the shell's handler in a forked builtin. Signals
/// `trap ''` ignores stay ignored, as in other shells, and so do those the
/// shell inherited as ignored (`nohup wsh script`).
pub fn resetSignals() void {
    interrupt_flag = null;
    for (shell_signals) |sig| {
        if (nondefault & ~trap_ignored & signalBit(sig) != 0) setHandler(sig, untrappedHandler(sig));
    }
}

/// `resetSignals` for a daemon, session or run, which outlives the command
/// that started it and must not keep what that one happened to ignore: a
/// script's `wsh run ... &` ignores SIGINT.
pub fn defaultSignals() void {
    for (shell_signals) |sig| entry_ignored &= ~signalBit(sig);
    resetSignals();
}

const shell_signals = [_]linux.SIG{ .INT, .HUP, .TERM, .QUIT, .TSTP, .TTIN, .TTOU, .PIPE, .CHLD };
const stop_signals = [_]linux.SIG{ .TSTP, .TTIN, .TTOU };

/// Signals `noteSignal` caught in a child between its start and its `execve`.
var early_signals = std.atomic.Value(u64).init(0);

fn noteSignal(sig: linux.SIG) callconv(.c) void {
    _ = early_signals.fetchOr(signalBit(sig), .monotonic);
}

/// `resetSignals` for a child that shares the shell's memory until `execve`
/// and keeps the shell suspended until then, so it may change nothing the
/// shell reads. No trap handler may run in it either: it would record the
/// signal as the shell's own. And it must not stop, because a suspended shell
/// can neither see that nor continue it: a stop signal is only noted, for
/// `resendSignals`, and `execve` puts its default action back. So is a SIGQUIT
/// the shell survives: before Linux 5.16 a core dump kills every process that
/// shares the memory.
pub fn resetSignalsForExec() void {
    for (shell_signals) |sig| {
        if (trap_ignored & signalBit(sig) != 0) continue;
        const changed = nondefault & signalBit(sig) != 0;
        const stops = std.mem.indexOfScalar(linux.SIG, &stop_signals, sig) != null;
        if (!staysIgnored(sig) and (stops or (changed and sig == .QUIT))) {
            setHandlerUnrecorded(sig, noteSignal);
        } else if (changed) setHandlerUnrecorded(sig, untrappedHandler(sig));
    }
    var caught = trap_caught;
    for (shell_signals) |sig| caught &= ~signalBit(sig);
    while (caught != 0) : (caught &= caught - 1) setHandlerUnrecorded(@enumFromInt(@ctz(caught) + 1), linux.SIG.DFL);
}

/// The signals a program must start with at their default, as `resetSignals`
/// leaves them, for a start that can only reset signals and not ignore them.
/// Null when the program must find one ignored that the shell does not ignore.
pub fn spawnDefaults() ?linux.sigset_t {
    if (trap_ignored & signalBit(.CHLD) != 0) return null;
    var defaults = linux.sigemptyset();
    for (shell_signals) |sig| {
        if (trap_ignored & signalBit(sig) != 0) continue;
        if (!staysIgnored(sig)) {
            linux.sigaddset(&defaults, sig);
            continue;
        }
        var now: linux.Sigaction = undefined;
        if (linux.errno(linux.sigaction(sig, null, &now)) != .SUCCESS) return null;
        if (now.handler.handler != linux.SIG.IGN) return null;
    }
    return defaults;
}

/// Sends the started program `pid` the signals noted before its `execve`.
pub fn resendSignals(pid: i32) void {
    const noted = early_signals.swap(0, .monotonic);
    for (stop_signals ++ .{.QUIT}) |sig| if (noted & signalBit(sig) != 0) signalProcess(pid, sig);
}

pub var sent_child_signal = false;

/// `execve` of `e`, falling back to its script runner; on failure, reports
/// why and returns the exit status.
/// A program started after `trap '' CHLD` starts with SIGCHLD ignored, as
/// Bash starts it; the shell itself kept the default (`installHandler`).
/// Call just before `execve`, never in a child that goes on running shell
/// code, which has to wait for its own children.
pub fn ignoreTrappedChld() void {
    if (trap_ignored & signalBit(.CHLD) != 0) setHandlerUnrecorded(.CHLD, linux.SIG.IGN);
}

/// Undoes `ignoreTrappedChld` after a failed `execve`, before this process
/// runs shell code again: an interactive shell that survives a failed
/// `exec`, or the copy of wsh that runs a script without `#!`, which Bash
/// also runs with its own SIGCHLD handling and no `trap '' CHLD`.
pub fn unignoreTrappedChld() void {
    if (trap_ignored & signalBit(.CHLD) != 0) setHandlerUnrecorded(.CHLD, linux.SIG.DFL);
}

pub fn signalProcess(pid: i32, sig: linux.SIG) void {
    _ = linux.kill(pid, sig);
}

/// `kill(2)` with any signal number, real-time ones included, returning the
/// errno so the caller can say why it failed. A negative `pid` names a group.
pub fn sendSignal(pid: i32, sig: u32) linux.E {
    const err = linux.errno(os.kill(pid, sig));
    if (os.is_darwin and err == .SUCCESS and sig == @intFromEnum(linux.SIG.CHLD) and reachesShell(pid)) sent_child_signal = true;
    return err;
}

/// Whether a signal sent to `target`, as `kill(2)` reads it, comes back here.
/// Not so for -1: macOS leaves the sender out.
fn reachesShell(target: i32) bool {
    if (target == 0 or target == linux.getpid()) return true;
    return target < -1 and sys.getpgid(0) == -target;
}

pub fn signalGroup(pgid: i32, sig: linux.SIG) void {
    _ = linux.kill(-pgid, sig);
}

/// Waits until `pgid` owns the terminal, as Bash's `initialize_job_control`
/// does: a shell started in the background stops its own group with SIGTTOU
/// and tries again when it is continued. The shell ignores SIGTTOU, so the
/// default is put back for the one signal, or it would be a no-op and the
/// loop a busy spin. A stop signal never reaches an orphaned group, where
/// the kernel drops it; a send that returns at once, repeatedly, means that,
/// so the shell gives up and goes on without the terminal.
pub fn waitForForeground(tty_fd: i32, pgid: i32) void {
    var unstopped: u8 = 0;
    while (true) {
        const foreground = sys.tcgetpgrp(tty_fd) orelse return;
        if (foreground == pgid) return;
        setHandler(.TTOU, linux.SIG.DFL);
        const sent = clock.monotonicMs();
        signalGroup(pgid, .TTOU);
        setHandler(.TTOU, linux.SIG.IGN);
        if (clock.monotonicMs() - sent >= 5) continue;
        unstopped += 1;
        if (unstopped >= 50) return;
        clock.sleepMs(10);
    }
}

/// Signal 0 (`kill -0`): reports whether the process exists and is ours to
/// signal. Sent as a raw syscall because `linux.kill` takes a `SIG` enum, which
/// has no zero member.
pub fn probeProcess(pid: i32) bool {
    const rc = os.kill(pid, 0);
    return linux.errno(rc) == .SUCCESS;
}

test "trap '' CHLD keeps the shell's SIGCHLD at its default" {
    var saved: linux.Sigaction = undefined;
    _ = linux.sigaction(.CHLD, null, &saved);
    const saved_original = original_actions[@intFromEnum(linux.SIG.CHLD)];
    defer {
        _ = linux.sigaction(.CHLD, &saved, null);
        original_actions[@intFromEnum(linux.SIG.CHLD)] = saved_original;
        trap_ignored &= ~signalBit(.CHLD);
    }

    installHandler(.CHLD, linux.SIG.IGN);
    var now: linux.Sigaction = undefined;
    _ = linux.sigaction(.CHLD, null, &now);
    try std.testing.expect(now.handler.handler == linux.SIG.DFL);
    try std.testing.expect(trap_ignored & signalBit(.CHLD) != 0);
}

test "recording entry dispositions skips signals that cannot have handlers" {
    // The std sigaction wrapper asserts on SIGKILL and SIGSTOP in Debug builds.
    recordEntryDispositions();
    try std.testing.expect(!ignoredOnEntry(@intFromEnum(linux.SIG.KILL)));
    try std.testing.expect(!ignoredOnEntry(@intFromEnum(linux.SIG.STOP)));
    try std.testing.expect(startedDefault(.KILL));
}

test "signal names round-trip" {
    try std.testing.expectEqual(linux.SIG.INT, signalFromName("INT").?);
    try std.testing.expectEqual(linux.SIG.TERM, signalFromName("SIGTERM").?);
    try std.testing.expectEqual(linux.SIG.TERM, signalFromName("term").?);
    try std.testing.expectEqual(@as(linux.SIG, @enumFromInt(10)), signalFromName("10").?);
    try std.testing.expect(signalFromName("NOPE") == null);
    try std.testing.expect(signalFromName("0") == null);
    try std.testing.expectEqualStrings("INT", signalName(2));
    try std.testing.expectEqualStrings("TERM", signalName(15));
    try std.testing.expect(isUncatchable(linux.SIG.KILL));
    try std.testing.expect(!isUncatchable(linux.SIG.INT));
}

test "a stop signal that came before execve stops the program after it" {
    const rc = linux.fork();
    if (rc == 0) while (true) {
        _ = linux.nanosleep(&.{ .sec = 1, .nsec = 0 }, null);
    };
    const pid: i32 = @intCast(rc);
    // The kernel drops a terminal stop in an orphaned group, which a group
    // of its own under this process is not.
    _ = linux.setpgid(pid, pid);
    defer {
        signalProcess(pid, .KILL);
        var ended: u32 = 0;
        _ = linux.waitpid(pid, &ended, 0);
    }
    noteSignal(.TSTP);
    try std.testing.expect(early_signals.load(.monotonic) == signalBit(.TSTP));
    resendSignals(pid);
    var status: u32 = 0;
    _ = linux.waitpid(pid, &status, linux.W.UNTRACED);
    try std.testing.expect(linux.W.IFSTOPPED(status));
    try std.testing.expectEqual(@as(u64, 0), early_signals.load(.monotonic));
}

test "a child that borrows the shell's memory catches no trapped signal" {
    const saved = .{ trap_caught, trap_ignored, nondefault, interrupt_flag };
    defer {
        trap_caught, trap_ignored, nondefault, interrupt_flag = saved;
        setHandlerUnrecorded(.USR1, linux.SIG.DFL);
        setHandlerUnrecorded(.USR2, linux.SIG.DFL);
        original_actions[@intFromEnum(linux.SIG.USR1)] = null;
        original_actions[@intFromEnum(linux.SIG.USR2)] = null;
    }
    installHandler(.USR1, onInterrupt);
    installHandler(.USR2, linux.SIG.IGN);
    const recorded = nondefault;
    const rc = linux.fork();
    if (rc == 0) {
        resetSignalsForExec();
        var usr1: linux.Sigaction = undefined;
        var usr2: linux.Sigaction = undefined;
        var tstp: linux.Sigaction = undefined;
        _ = linux.sigaction(.USR1, null, &usr1);
        _ = linux.sigaction(.USR2, null, &usr2);
        _ = linux.sigaction(.TSTP, null, &tstp);
        const right = usr1.handler.handler == null and usr2.handler.handler == linux.SIG.IGN and
            tstp.handler.handler == noteSignal and nondefault == recorded and trap_caught & signalBit(.USR1) != 0;
        linux.exit(if (right) 0 else 1);
    }
    var status: u32 = 0;
    _ = linux.waitpid(@intCast(rc), &status, 0);
    try std.testing.expectEqual(@as(u32, 0), status);
}

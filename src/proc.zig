//! Process engine: fork/exec, pipelines, process groups and waiting.

const std = @import("std");
const os = @import("os.zig");
const state = @import("agent/state.zig");
const linux = os.linux;
const sys = @import("sys.zig");
const fs = @import("fs.zig");

pub const Error = error{
    ForkFailed,
    PipeFailed,
    NotFound,
    NotExecutable,
} || std.mem.Allocator.Error;

/// Which descriptors a stage reads from and writes to. `0`/`1`/`2` mean
/// "inherit the shell's own".
pub const Stdio = struct {
    in: i32 = 0,
    out: i32 = 1,
    err: i32 = 2,
};

/// A prepared `execve` call. Everything is built in the parent so the child
/// never allocates.
pub const Exec = struct {
    path: [*:0]const u8,
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    /// Fallback used when `execve` reports `ENOEXEC`: run the file through
    /// `/bin/sh`, the way a real shell does.
    shell_path: ?[*:0]const u8 = null,
    shell_argv: ?[*:null]const ?[*:0]const u8 = null,
};

/// Sets up `exec` so that a file `execve` refuses as not a program
/// (`ENOEXEC`: a script without `#!`) runs as a shell script instead, the
/// way Bash runs it in a copy of itself. `shell` is this shell's executable.
pub fn addScriptFallback(arena: std.mem.Allocator, exec: *Exec, shell: []const u8, resolved: []const u8, argv: []const []const u8) !void {
    const shell_argv = try arena.alloc([]const u8, argv.len + 1);
    shell_argv[0] = shell;
    shell_argv[1] = resolved;
    for (argv[1..], 0..) |argument, index| shell_argv[index + 2] = argument;
    exec.shell_path = (try arena.dupeZ(u8, shell)).ptr;
    exec.shell_argv = try buildArgv(arena, shell_argv);
}

/// One process in a pipeline. Either exec a program or run shell code in the
/// forked child (used for builtins that appear inside a pipeline).
pub const Stage = struct {
    exec: ?*const Exec = null,
    child_fn: ?*const fn (*anyopaque) noreturn = null,
    child_ctx: ?*anyopaque = null,
    stdio: Stdio = .{},
    redirects: []const Redirection = &.{},
    /// Descriptors the child must not keep: the shell's ends of a coprocess's
    /// pipes, which would otherwise stop the child seeing end of input.
    close_in_child: []const i32 = &.{},
};

pub const Redirection = struct {
    target: i32,
    /// Negative closes `target` (`N>&-`), standard descriptors included, as
    /// Bash leaves them closed for the program it runs.
    source: i32,
    close_source: bool = false,
    /// A `/dev/stdout`-style path names the descriptor the stage itself has
    /// once its pipes and earlier redirections are in place, which the parent
    /// cannot see. When set, the child opens `<os.fd_dir>/<reopen>` with
    /// `reopen_flags` and puts the result on `target`, as Bash opens the path
    /// in the child; `source` only held the parent's place, and a failed open
    /// fails the command with the error Bash prints for `reopen_path`.
    reopen: i32 = -1,
    reopen_flags: u32 = 0,
    reopen_path: []const u8 = "",
};

/// Puts one redirection in place in a forked child. Returns false, after
/// reporting why, when a reopened path cannot be opened.
fn applyRedirection(redirect: Redirection) bool {
    if (redirect.source < 0) {
        _ = linux.close(redirect.target);
        return true;
    }
    if (redirect.reopen >= 0) {
        var buf: [40]u8 = undefined;
        const path = std.fmt.bufPrintZ(&buf, os.fd_dir ++ "/{d}", .{redirect.reopen}) catch unreachable;
        const rc = linux.openat(linux.AT.FDCWD, path.ptr, @bitCast(redirect.reopen_flags), 0o644);
        const err = linux.errno(rc);
        if (err != .SUCCESS) {
            var line: [linux.PATH_MAX + 128]u8 = undefined;
            const text = std.fmt.bufPrint(&line, "wsh: {s}: {s}\n", .{ redirect.reopen_path, errorText(err) }) catch "wsh: cannot open file\n";
            _ = linux.write(2, text.ptr, text.len);
            return false;
        }
        const fd: i32 = @intCast(rc);
        sys.dup2(fd, redirect.target);
        if (fd != redirect.target) sys.closeFd(fd);
        if (redirect.close_source) sys.closeFd(redirect.source);
        return true;
    }
    sys.dup2(redirect.source, redirect.target);
    if (redirect.close_source) sys.closeFd(redirect.source);
    return true;
}

pub const LaunchOptions = struct {
    /// Put the job in its own process group. Real job control needs this;
    /// command substitution does not, and staying in the shell's group means
    /// it still receives terminal signals.
    new_group: bool = true,
    /// Terminal to hand to the job's group from the child itself, for a
    /// foreground job under job control. As Bash does, the child takes the
    /// terminal before it runs, so a Ctrl-Z typed as soon as the child has
    /// printed something reaches the job and not a shell that has not yet
    /// called `tcsetpgrp` in the parent.
    terminal_fd: i32 = -1,
    /// An asynchronous command of a shell without job control starts with
    /// SIGINT and SIGQUIT ignored, as POSIX requires and Bash does. What the
    /// child itself forks gets the default dispositions again, and a `trap`
    /// in the child can still catch them.
    ignore_interrupts: bool = false,
};

pub const Launched = struct {
    /// Process group shared by every stage.
    pgid: i32,
    /// Pids in pipeline order.
    pids: []i32,
};

fn setHandler(sig: linux.SIG, handler: ?linux.Sigaction.handler_fn) void {
    var act = std.mem.zeroes(linux.Sigaction);
    act.handler = .{ .handler = handler };
    _ = linux.sigaction(sig, &act, null);
}

/// Dispositions in force before `trap` first changed each signal, so `trap -
/// SIG` puts back what the shell itself had (an interactive shell ignores
/// SIGINT, for instance).
var original_actions: [linux.NSIG]?linux.Sigaction = [_]?linux.Sigaction{null} ** linux.NSIG;
/// Signals a `trap '' SIG` ignores. Children keep ignoring them.
var trap_ignored: u64 = 0;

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

fn signalBit(sig: linux.SIG) u64 {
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
    const index = @intFromEnum(sig);
    if (original_actions[index] == null) original_actions[index] = old;
    if (ignoring) trap_ignored |= signalBit(sig) else trap_ignored &= ~signalBit(sig);
}

/// `trap - SIG`: puts back the disposition the shell had before any trap. In
/// the interactive shell that is its own handling, so `trap - INT` does not
/// let Ctrl-C kill the shell.
pub fn restoreHandler(sig: linux.SIG) void {
    if (sig == .KILL or sig == .STOP) return;
    trap_ignored &= ~signalBit(sig);
    if (interrupt_flag != null) {
        if (interactiveDisposition(sig)) |own| return setHandler(sig, own);
    }
    const original = original_actions[@intFromEnum(sig)] orelse return setHandler(sig, linux.SIG.DFL);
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
var interrupt_flag: ?*volatile bool = null;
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
/// `trap ''` ignores stay ignored, as in other shells.
pub fn resetSignals() void {
    interrupt_flag = null;
    for ([_]linux.SIG{ .INT, .HUP, .TERM, .QUIT, .TSTP, .TTIN, .TTOU, .PIPE, .CHLD }) |sig| {
        if (trap_ignored & signalBit(sig) == 0) setHandler(sig, linux.SIG.DFL);
    }
}

/// Builds a null-terminated argument vector in `arena`.
pub fn buildArgv(arena: std.mem.Allocator, items: []const []const u8) ![*:null]const ?[*:0]const u8 {
    const arr = try arena.alloc(?[*:0]const u8, items.len + 1);
    for (items, 0..) |item, i| {
        arr[i] = (try arena.dupeZ(u8, item)).ptr;
    }
    arr[items.len] = null;
    return @ptrCast(arr.ptr);
}

/// Finds the file to `execve` for `name`. A name with a `/` is used as it is,
/// so `execve` reports why it cannot run. Otherwise the first executable on
/// `PATH` wins; failing that, the first other non-directory match, which
/// `execve` then refuses with `Permission denied`, as in bash. Null when
/// nothing on `PATH` matches.
pub fn locate(arena: std.mem.Allocator, name: []const u8, path_env: []const u8) !?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) return name;
    var fallback: ?[]const u8 = null;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name });
        const z = try arena.dupeZ(u8, full);
        const found = fs.kind(z) orelse continue;
        if (found == .dir) continue;
        if (fs.isExecutable(z)) return full;
        if (fallback == null) fallback = full;
    }
    return fallback;
}

/// The C library's message for the errors the shell reports.
pub fn errorText(err: linux.E) []const u8 {
    return switch (err) {
        .PERM => "Operation not permitted",
        .NOENT => "No such file or directory",
        .SRCH => "No such process",
        .@"2BIG" => "Argument list too long",
        .NOEXEC => "Exec format error",
        .NOMEM => "Cannot allocate memory",
        .ACCES => "Permission denied",
        .NOTDIR => "Not a directory",
        .ISDIR => "Is a directory",
        .INVAL => "Invalid argument",
        .TXTBSY => "Text file busy",
        .NAMETOOLONG => "File name too long",
        .LOOP => "Too many levels of symbolic links",
        .IO => "Input/output error",
        else => std.enums.tagName(linux.E, err) orelse "Unknown error",
    };
}

/// Locates `name` on `PATH`. Returns null when it is not an executable file.
pub fn resolve(arena: std.mem.Allocator, name: []const u8, path_env: []const u8) !?[]const u8 {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        const z = try arena.dupeZ(u8, name);
        if (fs.isExecutable(z)) return name;
        return null;
    }
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name });
        const z = try arena.dupeZ(u8, full);
        if (fs.isExecutable(z)) return full;
    }
    return null;
}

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
    if (os.is_darwin) last_reap_ms = state.monotonicMs();
}

/// macOS lets a parent reap a child before it sends the SIGCHLD for it. That
/// signal then finds nothing to reap, like one from `kill`, though its child
/// has been counted.
var last_reap_ms: i64 = std.math.minInt(i64) / 2;
var sent_child_signal = false;
const late_signal_ms = 50;

/// Whether a SIGCHLD that left nothing to reap belongs to a child counted just
/// before. Never on Linux, nor for one this shell's own `kill` sent. Time has
/// to decide: macOS names the child in `si_pid`, but leaves it blank, as for
/// `kill`, for some of the children that exit together.
pub fn lateChildSignal() bool {
    if (!os.is_darwin) return false;
    defer sent_child_signal = false;
    return !sent_child_signal and state.monotonicMs() - last_reap_ms < late_signal_ms;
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
            if (interrupt_flag) |flag| {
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

/// Signals the terminal sends the foreground group for a typed Ctrl-Z, Ctrl-C
/// or Ctrl-Backslash. The shell hands a job the terminal (`tcsetpgrp`) as soon as the
/// job is forked, often before the child has run, while the child still has
/// the shell's TSTP/INT/QUIT dispositions (ignored or caught). A key typed in
/// that window would be lost, so `launch` blocks these signals across `fork`:
/// the child starts with them held pending and releases them only after
/// `resetSignals`, when a pending one takes its default action. A signal
/// blocked at generation is queued even if ignored, so none is dropped.
fn jobControlSignals() linux.sigset_t {
    var set = linux.sigemptyset();
    for ([_]linux.SIG{ .INT, .QUIT, .TSTP }) |sig| linux.sigaddset(&set, sig);
    return set;
}

/// `group` is the process group to join: 0 makes this child the leader of a
/// new one, null keeps the shell's.
fn childRun(stage: Stage, fd_in: i32, fd_out: i32, pipes: []const [2]i32, group: ?i32, terminal_fd: i32, ignore_interrupts: bool, unblock_mask: *const linux.sigset_t) noreturn {
    // Both parent and child call setpgid so neither has to win the race.
    if (group) |pgid| {
        _ = linux.setpgid(0, pgid);
        if (terminal_fd >= 0) {
            // A background group may not call tcsetpgrp without ignoring TTOU.
            setHandler(.TTOU, linux.SIG.IGN);
            sys.tcsetpgrp(terminal_fd, @intCast(linux.getpgid(0)));
        }
    }
    resetSignals();
    if (ignore_interrupts) {
        setHandler(.INT, linux.SIG.IGN);
        setHandler(.QUIT, linux.SIG.IGN);
    }
    // Only now may a held Ctrl-Z or Ctrl-C act, with the default disposition.
    _ = linux.sigprocmask(linux.SIG.SETMASK, unblock_mask, null);

    const sources = [3]i32{ fd_in, fd_out, stage.stdio.err };
    var cross_standard = false;
    for (sources, 0..) |source, target| {
        if (source >= 0 and source < 3 and source != @as(i32, @intCast(target))) cross_standard = true;
    }
    if (cross_standard) {
        // Preserve standard descriptors before a remapping can overwrite them.
        var saved: [3]i32 = undefined;
        for (sources, 0..) |source, index| saved[index] = sys.duplicate(source) orelse linux.exit(126);
        for (saved, 0..) |source, target| {
            if (linux.errno(linux.dup3(source, @intCast(target), 0)) != .SUCCESS) linux.exit(126);
            sys.closeFd(source);
        }
    } else {
        for (sources, 0..) |source, target| {
            if (source == @as(i32, @intCast(target))) continue;
            if (linux.errno(linux.dup3(source, @intCast(target), 0)) != .SUCCESS) linux.exit(126);
        }
    }

    for (pipes) |fds| {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
    }
    for (stage.close_in_child) |fd| _ = linux.close(fd);

    // A redirection error ends the stage with status 1, as in Bash.
    for (stage.redirects) |redirect| if (!applyRedirection(redirect)) linux.exit(1);

    if (stage.child_fn) |f| f(stage.child_ctx.?);

    const e = stage.exec orelse {
        const msg = "wsh: internal error: a stage has nothing to run\n";
        _ = linux.write(2, msg.ptr, msg.len);
        linux.exit(127);
    };
    execReplace(e);
}

/// Replaces the forked child with `e`, reporting a failure the way bash does.
pub fn execReplace(e: *const Exec) noreturn {
    linux.exit(tryExec(e));
}

/// Runs the external command of `stage` in place of the shell, as Bash runs
/// the last command of `-c`: the stage has no redirections and uses the
/// shell's standard descriptors. Like a forked child it gets the default
/// signal dispositions back. Returns only when `execve` fails, with the
/// status a child would have exited with, after reporting why.
pub fn execInPlace(stage: Stage) u8 {
    for (stage.close_in_child) |fd| _ = linux.close(fd);
    // Only a subshell's last command has any: the shell is a forked child.
    for (stage.redirects) |redirect| if (!applyRedirection(redirect)) return 1;
    resetSignals();
    return tryExec(stage.exec.?);
}

/// `execve` of `e`, falling back to its script runner; on failure, reports
/// why and returns the exit status.
/// A program started after `trap '' CHLD` starts with SIGCHLD ignored, as
/// Bash starts it; the shell itself kept the default (`installHandler`).
/// Call just before `execve`, never in a child that goes on running shell
/// code, which has to wait for its own children.
pub fn ignoreTrappedChld() void {
    if (trap_ignored & signalBit(.CHLD) != 0) setHandler(.CHLD, linux.SIG.IGN);
}

/// Undoes `ignoreTrappedChld` after a failed `execve`, before this process
/// runs shell code again: an interactive shell that survives a failed
/// `exec`, or the copy of wsh that runs a script without `#!`, which Bash
/// also runs with its own SIGCHLD handling and no `trap '' CHLD`.
pub fn unignoreTrappedChld() void {
    if (trap_ignored & signalBit(.CHLD) != 0) setHandler(.CHLD, linux.SIG.DFL);
}

fn tryExec(e: *const Exec) u8 {
    ignoreTrappedChld();
    const err = linux.errno(linux.execve(e.path, e.argv, e.envp));
    unignoreTrappedChld();
    if (err == .NOEXEC) {
        if (e.shell_path) |sh| {
            if (e.shell_argv) |argv| _ = linux.execve(sh, argv, e.envp);
        }
    }
    var buf: [linux.PATH_MAX + 512]u8 = undefined;
    const failure = describeExecFailure(&buf, std.mem.span(e.path), err);
    _ = linux.write(2, failure.text.ptr, failure.text.len);
    return failure.status;
}

pub const ExecFailure = struct {
    /// A whole `wsh: ...` line.
    text: []const u8,
    status: u8,
};

/// Explains a failed `execve` of `path` the way bash does: status 127 when
/// the command does not exist, 126 when it exists but cannot run. Uses only
/// `buf` and the stack, so a forked child can call it.
pub fn describeExecFailure(buf: []u8, path: [:0]const u8, err: linux.E) ExecFailure {
    var head: [256]u8 = undefined;
    var status: u8 = 126;
    const text = switch (err) {
        .NOENT => if (interpreterOf(path, &head)) |interpreter|
            std.fmt.bufPrint(buf, "wsh: {s}: {s}: bad interpreter: No such file or directory\n", .{ path, interpreter })
        else blk: {
            status = 127;
            break :blk std.fmt.bufPrint(buf, "wsh: {s}: No such file or directory\n", .{path});
        },
        .ACCES => std.fmt.bufPrint(buf, "wsh: {s}: {s}\n", .{ path, if (fs.isDir(path)) "Is a directory" else "Permission denied" }),
        else => std.fmt.bufPrint(buf, "wsh: {s}: {s}\n", .{ path, errorText(err) }),
    } catch "wsh: cannot execute command: name too long\n";
    return .{ .text = text, .status = status };
}

/// The interpreter named by a `#!` line, or null when `path` cannot be read
/// or does not start with one.
fn interpreterOf(path: [:0]const u8, buf: []u8) ?[]const u8 {
    const fd = sys.openRead(path.ptr) orelse return null;
    defer sys.closeFd(fd);
    const n = sys.readAll(fd, buf);
    const head = buf[0..n];
    if (!std.mem.startsWith(u8, head, "#!")) return null;
    const line = head[2 .. std.mem.indexOfScalar(u8, head, '\n') orelse head.len];
    const trimmed = std.mem.trimStart(u8, line, " \t");
    const end = std.mem.indexOfAny(u8, trimmed, " \t\r") orelse trimmed.len;
    if (end == 0) return null;
    return trimmed[0..end];
}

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

/// Closes every descriptor but those in `keep`, so the supervisor holds none
/// of the shell's (a pipe end it kept would hold off a reader's EOF for as
/// long as the run lasts).
fn closeAllBut(keep: []i32) void {
    std.mem.sort(i32, keep, {}, std.sort.asc(i32));
    var next: i32 = 0;
    for (keep) |fd| {
        if (fd > next) closeRange(next, fd - 1);
        next = fd + 1;
    }
    closeRange(next, std.math.maxInt(i32));
}

fn closeRange(first: i32, last: i32) void {
    if (linux.errno(linux.close_range(first, last, .{ .UNSHARE = false, .CLOEXEC = false })) == .SUCCESS) return;
    // Kernels before 5.9: close one at a time, up to the descriptor limit
    // (the shell may hold a descriptor well above 4095).
    var limit: i32 = 4096;
    var rlim: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.NOFILE, &rlim)) == .SUCCESS) {
        limit = @intCast(@min(rlim.cur, 1 << 20));
    }
    var fd = first;
    while (fd <= @min(last, limit - 1)) : (fd += 1) _ = linux.close(fd);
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
        if (trap_ignored & signalBit(.TERM) != 0) setHandler(.TERM, linux.SIG.IGN);
        const none = std.mem.zeroes(linux.sigset_t);
        childRun(stage, stage.stdio.in, stage.stdio.out, &.{}, null, -1, false, &none);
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

/// Undoes a launch whose setup failed after children were forked: kills and
/// reaps them, then, when `terminal_fd` is a terminal, takes it back for this
/// shell's group. A child that took the terminal in `childRun` would otherwise
/// leave it with a group that is gone. Reaping comes first so that no late
/// child can take the terminal again.
pub fn abortLaunch(pids: []const i32, pgid: i32, terminal_fd: i32) void {
    if (terminal_fd >= 0 and pgid > 0) signalGroup(pgid, .KILL);
    for (pids) |pid| {
        if (pid <= 0) continue;
        signalProcess(pid, .KILL);
        _ = waitPid(pid, 0);
    }
    if (terminal_fd >= 0) {
        if (sys.getpgid(0)) |mine| sys.tcsetpgrp(terminal_fd, mine);
    }
}

/// Forks every stage, wiring the pipes between them, and returns the pids.
/// The caller waits for the job or registers it as a background job.
pub fn launch(arena: std.mem.Allocator, stages: []const Stage, options: LaunchOptions) Error!Launched {
    std.debug.assert(stages.len > 0);

    var pipes: std.ArrayList([2]i32) = .empty;
    var i: usize = 0;
    while (i + 1 < stages.len) : (i += 1) {
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) {
            for (pipes.items) |p| {
                _ = linux.close(p[0]);
                _ = linux.close(p[1]);
            }
            return error.PipeFailed;
        }
        try pipes.append(arena, fds);
    }

    const pids = try arena.alloc(i32, stages.len);
    var pgid: i32 = 0;
    const held = jobControlSignals();
    var old_mask: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &held, &old_mask);
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null);

    for (stages, 0..) |stage, idx| {
        const fd_in = if (idx == 0) stage.stdio.in else pipes.items[idx - 1][0];
        const fd_out = if (idx + 1 == stages.len) stage.stdio.out else pipes.items[idx][1];

        const rc = linux.fork();
        if (linux.errno(rc) != .SUCCESS) {
            for (pipes.items) |p| {
                _ = linux.close(p[0]);
                _ = linux.close(p[1]);
            }
            // Earlier stages already forked; one may hold the terminal.
            abortLaunch(pids[0..idx], pgid, options.terminal_fd);
            return error.ForkFailed;
        }
        const pid: i32 = @intCast(rc);
        if (pid == 0) childRun(stage, fd_in, fd_out, pipes.items, if (options.new_group) pgid else null, options.terminal_fd, options.ignore_interrupts, &old_mask);

        pids[idx] = pid;
        if (options.new_group) {
            if (idx == 0) {
                pgid = pid;
                _ = linux.setpgid(pid, pid);
            } else {
                _ = linux.setpgid(pid, pgid);
            }
        }
    }

    for (pipes.items) |p| {
        _ = linux.close(p[0]);
        _ = linux.close(p[1]);
    }

    const process_group = if (pgid != 0)
        pgid
    else if (options.new_group)
        pids[0]
    else
        (sys.getpgid(0) orelse pids[0]);
    return .{ .pgid = process_group, .pids = pids };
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

/// Signal 0 (`kill -0`): reports whether the process exists and is ours to
/// signal. Sent as a raw syscall because `linux.kill` takes a `SIG` enum, which
/// has no zero member.
pub fn probeProcess(pid: i32) bool {
    const rc = os.kill(pid, 0);
    return linux.errno(rc) == .SUCCESS;
}

test "create a pipe and read from a child" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var fds: [2]i32 = undefined;
    try std.testing.expectEqual(
        linux.E.SUCCESS,
        linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })),
    );

    const argv = try buildArgv(arena, &.{ "echo", "hello" });
    const envp = try buildArgv(arena, &.{"PATH=/usr/bin:/bin"});
    const exec = Exec{
        .path = "/bin/echo",
        .argv = argv,
        .envp = envp,
    };

    const launched = try launch(arena, &.{.{ .exec = &exec, .stdio = .{ .out = fds[1] } }}, .{});
    _ = linux.close(fds[1]);

    var buf: [64]u8 = undefined;
    const n = sys.readAll(fds[0], &buf);
    _ = linux.close(fds[0]);
    try std.testing.expectEqualStrings("hello\n", buf[0..n]);

    const st = waitPid(launched.pids[0], 0).?;
    try std.testing.expectEqual(@as(u8, 0), st.exitCode());
}

test "abortLaunch kills and reaps what a failed setup leaves running" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = try buildArgv(arena, &.{ "sleep", "30" });
    const envp = try buildArgv(arena, &.{"PATH=/usr/bin:/bin"});
    const exec = Exec{ .path = "/bin/sleep", .argv = argv, .envp = envp };
    const launched = try launch(arena, &.{.{ .exec = &exec, .stdio = .{} }}, .{ .new_group = true });
    abortLaunch(launched.pids, launched.pgid, -1);
    // Reaped already: nothing is left to wait for.
    try std.testing.expect(waitPid(launched.pids[0], linux.W.NOHANG) == null);
    try std.testing.expect(!probeProcess(launched.pids[0]));
}

test "a child the kernel reaped itself counts as exited with 0" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ign = std.mem.zeroes(linux.Sigaction);
    ign.handler = .{ .handler = linux.SIG.IGN };
    var old: linux.Sigaction = undefined;
    _ = linux.sigaction(.CHLD, &ign, &old);
    defer _ = linux.sigaction(.CHLD, &old, null);

    const argv = try buildArgv(arena, &.{"false"});
    const envp = try buildArgv(arena, &.{"PATH=/usr/bin:/bin"});
    const exec = Exec{ .path = "/usr/bin/false", .argv = argv, .envp = envp };
    const launched = try launch(arena, &.{.{ .exec = &exec, .stdio = .{} }}, .{});
    // Blocks until the child ends; the kernel reaps it, so waitpid then
    // reports ECHILD.
    const st = waitOwnChild(launched.pids[0], 0).?;
    try std.testing.expectEqual(StatusKind.exited, st.kind);
    try std.testing.expectEqual(@as(u8, 0), st.exitCode());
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

test "resolve finds real binaries and rejects missing ones" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const found = try resolve(arena, "sh", "/usr/bin:/bin");
    try std.testing.expect(found != null);
    const missing = try resolve(arena, "definitely-not-a-real-binary-xyz", "/usr/bin:/bin");
    try std.testing.expect(missing == null);
}

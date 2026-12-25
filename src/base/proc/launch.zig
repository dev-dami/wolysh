//! Starts a pipeline of programs, with their redirections.

const std = @import("std");
const os = @import("../os.zig");
const sys = @import("../sys.zig");
const signals = @import("signals.zig");
const lookup = @import("lookup.zig");
const wait = @import("wait.zig");

const linux = os.linux;

const setHandler = signals.setHandler;
const resetSignals = signals.resetSignals;
const ignoreTrappedChld = signals.ignoreTrappedChld;
const unignoreTrappedChld = signals.unignoreTrappedChld;
const signalProcess = signals.signalProcess;
const signalGroup = signals.signalGroup;
const probeProcess = signals.probeProcess;
const errorText = lookup.errorText;
const describeExecFailure = lookup.describeExecFailure;
const StatusKind = wait.StatusKind;
const waitPid = wait.waitPid;
const waitOwnChild = wait.waitOwnChild;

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
    reopen_path: [:0]const u8 = "",

    /// As `reopen`: the child opens `reopen_path` itself. Opening a FIFO waits
    /// for its other end, which must not hold up the shell.
    pub const named_path = std.math.maxInt(i32);
};

/// Whether the child is to open a FIFO, which may take until another process
/// opens the other end.
pub fn opensFifo(redirects: []const Redirection) bool {
    for (redirects) |redirect| if (redirect.reopen == Redirection.named_path) return true;
    return false;
}

/// Puts one redirection in place in a forked child. Returns false, after
/// reporting why, when a reopened path cannot be opened.
fn applyRedirection(redirect: Redirection) bool {
    if (redirect.source < 0) {
        _ = linux.close(redirect.target);
        return true;
    }
    if (redirect.reopen >= 0) {
        var buf: [40]u8 = undefined;
        const path = if (redirect.reopen == Redirection.named_path)
            redirect.reopen_path
        else
            std.fmt.bufPrintZ(&buf, os.fd_dir ++ "/{d}", .{redirect.reopen}) catch unreachable;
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

/// Builds a null-terminated argument vector in `arena`.
pub fn buildArgv(arena: std.mem.Allocator, items: []const []const u8) ![*:null]const ?[*:0]const u8 {
    const arr = try arena.alloc(?[*:0]const u8, items.len + 1);
    for (items, 0..) |item, i| {
        arr[i] = (try arena.dupeZ(u8, item)).ptr;
    }
    arr[items.len] = null;
    return @ptrCast(arr.ptr);
}

/// What a new child needs to become its stage.
pub const Child = struct {
    stage: Stage,
    fd_in: i32,
    fd_out: i32,
    pipes: []const [2]i32 = &.{},
    /// The process group to join: 0 makes this child the leader of a new one,
    /// null keeps the shell's.
    group: ?i32 = null,
    terminal_fd: i32 = -1,
    ignore_interrupts: bool = false,
    unblock_mask: *const linux.sigset_t,
    /// The child runs in the shell's memory, on a stack of its own, and the
    /// shell is suspended until `execve` or exit.
    borrowed: bool = false,
};

/// A borrowed child may write to its own stack only.
pub fn childRun(child: *const Child) noreturn {
    const stage = child.stage;
    // Both parent and child call setpgid so neither has to win the race.
    if (child.group) |pgid| {
        _ = linux.setpgid(0, pgid);
        if (child.terminal_fd >= 0) {
            // A background group may call tcsetpgrp only with TTOU ignored or
            // blocked; `launch` blocks every signal.
            sys.tcsetpgrp(child.terminal_fd, @intCast(linux.getpgid(0)));
        }
    }
    if (child.borrowed) signals.resetSignalsForExec() else resetSignals();
    if (child.ignore_interrupts) {
        const set = if (child.borrowed) &signals.setHandlerUnrecorded else &setHandler;
        set(.INT, linux.SIG.IGN);
        set(.QUIT, linux.SIG.IGN);
    }
    // Only now may a held Ctrl-Z or Ctrl-C act, with the default disposition.
    _ = linux.sigprocmask(linux.SIG.SETMASK, child.unblock_mask, null);

    const sources = [3]i32{ child.fd_in, child.fd_out, stage.stdio.err };
    if (crossesStandard(sources)) {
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

    // `execve` closes them for a program.
    if (stage.child_fn != null) for (child.pipes) |fds| {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
    };
    for (stage.close_in_child) |fd| _ = linux.close(fd);

    // A redirection error ends the stage with status 1, as in Bash.
    for (stage.redirects) |redirect| if (!applyRedirection(redirect)) linux.exit(1);

    if (stage.child_fn) |f| f(stage.child_ctx.?);

    const e = stage.exec orelse {
        const msg = "wsh: internal error: a stage has nothing to run\n";
        _ = linux.write(2, msg.ptr, msg.len);
        linux.exit(127);
    };
    linux.exit(tryExec(e, child.borrowed));
}

/// Replaces the forked child with `e`, reporting a failure the way bash does.
pub fn execReplace(e: *const Exec) noreturn {
    linux.exit(tryExec(e, false));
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
    return tryExec(stage.exec.?, false);
}

fn tryExec(e: *const Exec, borrowed: bool) u8 {
    ignoreTrappedChld();
    const err = linux.errno(linux.execve(e.path, e.argv, e.envp));
    unignoreTrappedChld();
    if (err == .NOEXEC) {
        if (e.shell_path) |sh| {
            if (e.shell_argv) |argv| _ = linux.execve(sh, argv, e.envp);
        }
    }
    // Under `stty tostop` a background job's write raises SIGTTOU, which a
    // borrowed child only notes: the write would fail and lose the message.
    if (borrowed) signals.setHandlerUnrecorded(.TTOU, linux.SIG.IGN);
    var buf: [linux.PATH_MAX + 512]u8 = undefined;
    const failure = describeExecFailure(&buf, std.mem.span(e.path), err);
    _ = linux.write(2, failure.text.ptr, failure.text.len);
    return failure.status;
}

/// Closes every descriptor but those in `keep`, so the supervisor holds none
/// of the shell's (a pipe end it kept would hold off a reader's EOF for as
/// long as the run lasts).
pub fn closeAllBut(keep: []i32) void {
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

/// Starts `child`, as `fork` returns. A program needs none of the shell's
/// memory, and copying the page tables is most of what starting one costs.
fn start(child: *Child) usize {
    if (startsProgram(child.stage)) {
        if (os.is_darwin) {
            if (spawn(child)) |pid| return @intCast(pid);
        } else if (borrowedStack()) |stack_top| {
            child.borrowed = true;
            const flags = linux.CLONE.VM | linux.CLONE.VFORK | @intFromEnum(linux.SIG.CHLD);
            const rc = linux.clone(borrowedMain, stack_top, flags, @intFromPtr(child), null, 0, null);
            if (linux.errno(rc) == .SUCCESS) {
                signals.resendSignals(@intCast(rc));
                return rc;
            }
            // A sandbox may refuse this `clone` and still allow a fork.
            child.borrowed = false;
        }
    }
    const rc = linux.fork();
    if (rc == 0) childRun(child);
    return rc;
}

/// Starts `child` with macOS's `posix_spawn`, which, like `clone` on Linux,
/// copies no page tables. Null when it cannot do all that `childRun` does, or
/// failed: the fork that follows then reports the error.
fn spawn(child: *const Child) ?i32 {
    const c = std.c;
    const ext = struct {
        extern "c" fn posix_spawnattr_setpgroup(attr: *c.posix_spawnattr_t, pgroup: c.pid_t) c_int;
        extern "c" fn posix_spawnattr_setsigdefault(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;
        extern "c" fn posix_spawnattr_setsigmask(attr: *c.posix_spawnattr_t, set: *const c.sigset_t) c_int;
    };
    if (child.terminal_fd >= 0 or child.ignore_interrupts) return null;
    const stage = child.stage;
    const sources = [3]i32{ child.fd_in, child.fd_out, stage.stdio.err };
    if (crossesStandard(sources)) return null;
    const defaults = signals.spawnDefaults() orelse return null;

    var attr: c.posix_spawnattr_t = undefined;
    if (c.posix_spawnattr_init(&attr) != 0) return null;
    defer _ = c.posix_spawnattr_destroy(&attr);
    const flags: c.POSIX_SPAWN = .{ .SETPGROUP = child.group != null, .SETSIGDEF = true, .SETSIGMASK = true };
    if (c.posix_spawnattr_setflags(&attr, flags) != 0) return null;
    if (ext.posix_spawnattr_setpgroup(&attr, child.group orelse 0) != 0) return null;
    if (ext.posix_spawnattr_setsigdefault(&attr, &defaults) != 0) return null;
    if (ext.posix_spawnattr_setsigmask(&attr, child.unblock_mask) != 0) return null;

    var actions: c.posix_spawn_file_actions_t = undefined;
    if (c.posix_spawn_file_actions_init(&actions) != 0) return null;
    defer _ = c.posix_spawn_file_actions_destroy(&actions);
    for (sources, 0..) |source, target| {
        if (source == @as(i32, @intCast(target))) continue;
        if (c.posix_spawn_file_actions_adddup2(&actions, source, @intCast(target)) != 0) return null;
    }
    for (stage.close_in_child) |fd| if (c.posix_spawn_file_actions_addclose(&actions, fd) != 0) return null;
    for (stage.redirects) |redirect| {
        // As `applyRedirection` does, step by step.
        const closes = if (redirect.source < 0) redirect.target else if (redirect.close_source) redirect.source else -1;
        if (redirect.source >= 0 and redirect.source != redirect.target) {
            if (c.posix_spawn_file_actions_adddup2(&actions, redirect.source, redirect.target) != 0) return null;
        }
        if (closes >= 0 and c.posix_spawn_file_actions_addclose(&actions, closes) != 0) return null;
    }

    const exec = stage.exec.?;
    var pid: c.pid_t = 0;
    if (c.posix_spawn(&pid, exec.path, &actions, &attr, exec.argv, exec.envp) != 0) return null;
    return pid;
}

/// Whether one standard descriptor is to become another (`2>&1` of a function
/// around the command), which takes a copy of each before any is replaced.
fn crossesStandard(sources: [3]i32) bool {
    for (sources, 0..) |source, target| {
        if (source >= 0 and source < 3 and source != @as(i32, @intCast(target))) return true;
    }
    return false;
}

/// Whether the stage only sets up descriptors and runs a program. Reopening
/// one can wait for another stage to open the other end of a FIFO, and a
/// suspended shell would never start that stage.
fn startsProgram(stage: Stage) bool {
    if (stage.exec == null or stage.child_fn != null) return false;
    for (stage.redirects) |redirect| if (redirect.reopen >= 0) return false;
    return true;
}

fn borrowedMain(address: usize) callconv(.c) u8 {
    childRun(@as(*const Child, @ptrFromInt(address)));
}

/// Top of the stack every borrowed child runs on, 0 until the first. The
/// shell is suspended while a child uses it, so one is enough.
var borrowed_stack_top: usize = 0;

/// Null when there is no memory for it.
fn borrowedStack() ?usize {
    if (borrowed_stack_top != 0) return borrowed_stack_top;
    // The lowest page stays inaccessible, so an overflow faults instead of
    // writing over the shell's memory.
    const guard = std.heap.pageSize();
    const size = guard + 128 * 1024;
    const rc = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    if (linux.errno(linux.mprotect(@ptrFromInt(rc), guard, .{})) != .SUCCESS) {
        _ = linux.munmap(@ptrFromInt(rc), size);
        return null;
    }
    borrowed_stack_top = rc + size;
    return borrowed_stack_top;
}

/// Starts every stage, wiring the pipes between them, and returns the pids.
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
    // The shell hands a job the terminal (`tcsetpgrp`) as soon as the job is
    // started, often before the child has run, while the child still has the
    // shell's TSTP/INT/QUIT dispositions (ignored or caught). A key typed in
    // that window would be lost, so signals are held until the child has reset
    // them, when a pending one takes its default action. A signal blocked at
    // generation is queued even if ignored, so none is dropped. All of them are
    // held, because no handler may run in a child that borrows the shell's
    // memory.
    const held = linux.sigfillset();
    var old_mask: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.SETMASK, &held, &old_mask);
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &old_mask, null);

    for (stages, 0..) |stage, idx| {
        const fd_in = if (idx == 0) stage.stdio.in else pipes.items[idx - 1][0];
        const fd_out = if (idx + 1 == stages.len) stage.stdio.out else pipes.items[idx][1];

        var child: Child = .{
            .stage = stage,
            .fd_in = fd_in,
            .fd_out = fd_out,
            .pipes = pipes.items,
            .group = if (options.new_group) pgid else null,
            .terminal_fd = options.terminal_fd,
            .ignore_interrupts = options.ignore_interrupts,
            .unblock_mask = &old_mask,
        };
        const rc = start(&child);
        if (linux.errno(rc) != .SUCCESS) {
            for (pipes.items) |p| {
                _ = linux.close(p[0]);
                _ = linux.close(p[1]);
            }
            // Earlier stages already started; one may hold the terminal.
            abortLaunch(pids[0..idx], pgid, options.terminal_fd);
            return error.ForkFailed;
        }
        const pid: i32 = @intCast(rc);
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

test "a child that fails to exec leaves the shell's signal state alone" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var interrupted = false;
    const saved_flag = signals.interrupt_flag;
    signals.interrupt_flag = &interrupted;
    defer signals.interrupt_flag = saved_flag;

    const argv = try buildArgv(arena, &.{"missing"});
    const exec = Exec{ .path = "/nonexistent/missing", .argv = argv, .envp = argv };
    var null_out: [2]i32 = undefined;
    _ = linux.pipe2(&null_out, .{ .CLOEXEC = true });
    defer for (null_out) |fd| sys.closeFd(fd);
    const launched = try launch(arena, &.{.{ .exec = &exec, .stdio = .{ .err = null_out[1] } }}, .{ .ignore_interrupts = true });
    try std.testing.expectEqual(@as(u8, 127), waitPid(launched.pids[0], 0).?.exitCode());
    try std.testing.expect(signals.interrupt_flag == @as(?*volatile bool, &interrupted));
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

test "only a stage that cannot block before execve borrows the shell's memory" {
    const argv = [_:null]?[*:0]const u8{"true"};
    const exec = Exec{ .path = "/bin/true", .argv = &argv, .envp = &argv };
    try std.testing.expect(startsProgram(.{ .exec = &exec, .redirects = &.{.{ .target = 1, .source = 5 }} }));
    try std.testing.expect(!startsProgram(.{ .exec = &exec, .redirects = &.{.{ .target = 1, .source = 5, .reopen = 1 }} }));
    try std.testing.expect(!startsProgram(.{}));
}

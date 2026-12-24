//! Commands started with `&`.

const std = @import("std");
const ast = @import("../../lang/ast.zig");
const jobs_mod = @import("../../shell/jobs.zig");
const proc = @import("../../base/proc.zig");
const shellmod = @import("../../shell/shell.zig");
const sys = @import("../../base/sys.zig");
const subshell = @import("../subshell.zig");
const assign = @import("../assign.zig");
const cmdtext = @import("../../lang/cmdtext.zig");
const pipeline = @import("../pipeline.zig");

const Shell = shellmod.Shell;

const ErrorHandler = pipeline.ErrorHandler;
const Runtime = pipeline.Runtime;

/// `a && b || c &`: the whole list runs in one forked subshell that is the
/// job, and the job's text is the list.
pub fn startBackgroundChain(sh: *Shell, chain: ast.Pipeline, runtime: Runtime) u8 {
    const arena = sh.scratch();
    const links = arena.dupe(ast.ChainLink, chain.links) catch return runtime.expression_error(sh, error.OutOfMemory);
    var whole = chain;
    if (links.len != 0) links[links.len - 1].pipeline.background = false else whole.background = false;
    whole.links = links;
    const stmts = arena.alloc(ast.Stmt, 1) catch return runtime.expression_error(sh, error.OutOfMemory);
    stmts[0] = .{ .pipeline = whole };
    const text = cmdtext.chainText(arena, whole) catch "pipeline";
    const none: ast.Command = .{ .words = &.{}, .redirects = &.{} };
    const scope = assign.enter(sh, arena, none) catch |err| return runtime.expression_error(sh, err);
    defer scope.restore();
    const stage = subshell.makeStage(sh, arena, stmts, &.{}, scope, runtime.run_statements) catch |err| {
        return runtime.expression_error(sh, err);
    };
    return startBackground(sh, arena, &.{stage}, text, runtime.expression_error);
}

/// A simple command, `(( ))` or `[[ ]]`: what the DEBUG trap runs before.
pub fn runsAsCommand(cmd: ast.Command) bool {
    if (cmd.subshell != null or cmd.group != null) return false;
    const compound = cmd.compound orelse return true;
    return compound.kind.isTest();
}

/// Adds what `proc.launch` started to the job table. When that fails (out
/// of memory) nothing would ever wait for the processes, so they are killed
/// and reaped instead, and the command fails. `terminal_fd` is the terminal
/// the launch handed to the job's group, or -1.
pub fn trackLaunch(sh: *Shell, launched: proc.Launched, text: []const u8, foreground: bool, terminal_fd: i32) ?*jobs_mod.Job {
    return sh.jobs.add(sh.gpa, launched.pgid, launched.pids, text, foreground) catch {
        proc.abortLaunch(launched.pids, launched.pgid, terminal_fd);
        return null;
    };
}

pub fn startBackground(
    sh: *Shell,
    arena: std.mem.Allocator,
    stages: []const proc.Stage,
    text: []const u8,
    expression_error: ErrorHandler,
) u8 {
    // A script that starts many jobs must not keep the finished ones as
    // zombies until it next waits; their statuses stay for `wait` and `jobs`.
    sh.collectExits();
    // A shell without job control starts asynchronous commands with SIGINT
    // and SIGQUIT ignored, as Bash does (`setup_async_signals`).
    // Without job control, a lone asynchronous command reads /dev/null
    // unless its input is redirected, as POSIX asks and Bash does
    // (`true && read x &`). A pipeline's first stage keeps it, as in Bash.
    var detached: [1]proc.Stage = undefined;
    var null_in: i32 = -1;
    defer if (null_in >= 0) sys.closeFd(null_in);
    var launch_stages = stages;
    if (stages.len == 1 and !sh.asyncKeepsStdin(stages[0].redirects)) {
        if (sys.openRead("/dev/null")) |fd| {
            null_in = fd;
            detached[0] = stages[0];
            detached[0].stdio.in = fd;
            launch_stages = &detached;
        }
    }
    const launched = proc.launch(arena, launch_stages, .{ .ignore_interrupts = !sh.job_control and !sh.options.monitor }) catch |err| return expression_error(sh, err);
    const last_pid = launched.pids[launched.pids.len - 1];
    sh.last_bg_pid = last_pid;

    sh.reapJobs();
    const job = trackLaunch(sh, launched, text, false, -1) orelse return 1;
    // As in bash, only an interactive shell announces the job.
    if (!sh.interactive) return 0;
    var buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "[{d}] {d}\n", .{ job.id, last_pid }) catch return 0;
    sys.writeStr(sh.default_err, line);
    return 0;
}

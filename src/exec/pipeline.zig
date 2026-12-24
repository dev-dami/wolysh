const std = @import("std");
const linux = @import("../base/os.zig").linux;
const ast = @import("../lang/ast.zig");
const expand_mod = @import("../shell/expand.zig");
const jobs_mod = @import("../shell/jobs.zig");
const proc = @import("../base/proc.zig");
const shellmod = @import("../shell/shell.zig");
const sys = @import("../base/sys.zig");
const value = @import("../base/value.zig");
const command = @import("command.zig");
const expression = @import("expression.zig");
const redirect = @import("redirect.zig");
const procsub = @import("procsub.zig");
const subshell = @import("subshell.zig");
const assign = @import("assign.zig");
const timing = @import("timing.zig");
const session = @import("../interactive/session.zig");
const strict = @import("../shell/strict.zig");
const node = @import("node.zig");
const cmdtext = @import("../lang/cmdtext.zig");

const pipelineText = cmdtext.pipelineText;

const Shell = shellmod.Shell;

pub const Error = expand_mod.Error || std.Io.Writer.Error || error{ CommandNotFound, ExecutionFailed };
pub const ErrorHandler = *const fn (*Shell, anyerror) u8;

pub const Runtime = struct {
    command: command.Runtime,
    run_statements: subshell.RunStatements,
    /// Runs an `if`, loop, `case` or `select` in the current shell.
    run_compound: *const fn (*Shell, *const ast.Compound) u8,
    expression_error: ErrorHandler,
};

const ChildPayload = struct {
    sh: *Shell,
    argv: []const []const u8,
    command_runtime: command.Runtime,
    scope: assign.State,
    /// The name may be an autoloadable function: source its file here, in the
    /// stage's own process, and fall through to `PATH` when it defines nothing.
    autoload: bool = false,
    /// See `Shell.stdin_redirected`.
    stdin_redirected: bool,
};

const MissingCommandPayload = struct { message: []const u8 };

fn childReportMissingCommand(ctx_ptr: *anyopaque) noreturn {
    const payload: *MissingCommandPayload = @ptrCast(@alignCast(ctx_ptr));
    sys.writeStr(2, payload.message);
    linux.exit(127);
}

fn childExecute(ctx_ptr: *anyopaque) noreturn {
    const payload: *ChildPayload = @ptrCast(@alignCast(ctx_ptr));
    const sh = payload.sh;
    sh.default_in = 0;
    sh.stdin_redirected = payload.stdin_redirected;
    sh.default_out = 1;
    sh.default_err = 2;
    sh.job_control = false;
    sh.tty_fd = -1;
    sh.should_exit = false;
    strict.enterSubshell(sh);
    payload.scope.apply() catch linux.exit(1);
    if (payload.autoload) {
        command.autoloadFunction(sh, payload.argv[0], payload.command_runtime.run_source);
        // A file that ran `exit N` ends the stage with N; nothing else runs.
        if (sh.should_exit) strict.exitChild(sh, sh.exit_code);
        if (!command.isInternal(sh, payload.argv[0])) {
            const arena = sh.scratch();
            const stage = launchStage(sh, arena, payload.argv, &.{}) catch linux.exit(126);
            if (stage.child_fn) |f| f(stage.child_ctx.?);
            if (stage.exec) |e| proc.execReplace(e);
            linux.exit(127);
        }
    }
    strict.exitChild(sh, command.dispatch(sh, payload.argv, payload.command_runtime));
}

pub fn runChain(sh: *Shell, chain: ast.Pipeline, runtime: Runtime) u8 {
    // `a && b &` runs the whole list in the background, as Bash does, and
    // a backgrounded list is never exec'd in place.
    // A backgrounded `time cmd &` does too: the child prints the report when
    // the job ends, not the parent at once.
    const timed_background = chain.links.len == 0 and chain.background and chain.time != .none and chain.commands.len != 0;
    if (timed_background or (chain.links.len != 0 and chain.links[chain.links.len - 1].pipeline.background)) {
        sh.exec_candidate = false;
        return startBackgroundChain(sh, chain, runtime);
    }
    // Of an `&&`/`||` list that ends `-c`, Bash execs only the last command.
    const exec_last = sh.exec_candidate;
    if (chain.links.len != 0) sh.exec_candidate = false;
    var status = runLink(sh, chain, chain.links.len != 0, runtime);
    for (chain.links, 0..) |link, index| {
        if (sh.interrupted) break;
        // `cd dir && make`: chpwd runs before `make`, as it would in zsh.
        session.checkDirectory(sh);
        const should_run = switch (link.op) {
            .and_ => status == 0,
            .or_ => status != 0,
        };
        if (!should_run) continue;
        if (index + 1 == chain.links.len) sh.exec_candidate = exec_last;
        status = runLink(sh, link.pipeline, index + 1 < chain.links.len, runtime);
    }
    return status;
}

/// One pipeline of an `&&`/`||` list, recording its line and honouring
/// `time`. Every part but the last, and any `!` pipeline, is a condition: its
/// failure does not trip `set -e` or ERR.
fn runLink(sh: *Shell, link: ast.Pipeline, more_follow: bool, runtime: Runtime) u8 {
    if (link.line != 0) sh.current_line = link.line;
    const condition = more_follow or link.negate;
    if (condition) sh.condition_depth += 1;
    defer if (condition) {
        sh.condition_depth -= 1;
    };
    const start = if (link.time != .none) timing.Snapshot.take() else null;
    const status = runPipeline(sh, link, runtime);
    if (start) |snapshot| timing.report(sh, snapshot, link.time == .posix);
    return if (link.negate) invert(status) else status;
}

/// `a && b || c &`: the whole list runs in one forked subshell that is the
/// job, and the job's text is the list.
fn startBackgroundChain(sh: *Shell, chain: ast.Pipeline, runtime: Runtime) u8 {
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
fn runsAsCommand(cmd: ast.Command) bool {
    if (cmd.subshell != null or cmd.group != null) return false;
    const compound = cmd.compound orelse return true;
    return compound.kind.isTest();
}

/// The statements a forked stage runs for a subshell, group or compound
/// command, or null for a simple command.
fn stageBody(arena: std.mem.Allocator, cmd: ast.Command) Error!?[]ast.Stmt {
    if (cmd.subshell orelse cmd.group) |statements| return statements;
    const compound = cmd.compound orelse return null;
    // Redirections were already applied to the stage itself.
    const commands = try arena.alloc(ast.Command, 1);
    commands[0] = .{ .words = &.{}, .redirects = &.{}, .compound = compound };
    const statements = try arena.alloc(ast.Stmt, 1);
    statements[0] = .{ .pipeline = .{ .commands = commands } };
    return statements;
}

/// `! pipeline`: success and failure trade places, so a signal-killed pipeline
/// (a non-zero status) becomes a success.
fn invert(status: u8) u8 {
    return if (status == 0) 1 else 0;
}

/// What `runStages` learned besides the status.
const Outcome = struct {
    /// Each stage's status for a multi-command pipeline.
    statuses: []const u8 = &.{},
    /// The command ran as a `{ ...; }` group, loop, `if` or `case` in this
    /// shell (an alias with operators does too).
    grouped: bool = false,
    /// The pipeline's `!` and `time`, for the text of a job it becomes.
    header: cmdtext.Header = .{},
};

fn runPipeline(sh: *Shell, link: ast.Pipeline, runtime: Runtime) u8 {
    const background = link.background;
    var outcome: Outcome = .{ .header = .{ .negate = link.negate, .time = link.time } };
    const status = runStages(sh, link.commands, background, runtime, &outcome);
    // A group's or loop's own status is not a command failure: the commands
    // inside it were checked as they ran.
    if (background or outcome.grouped) return status;
    strict.setPipeStatus(sh, if (outcome.statuses.len != 0) outcome.statuses else &.{status});
    strict.commandDone(sh, status);
    return status;
}

fn runStages(
    sh: *Shell,
    commands: []const ast.Command,
    background: bool,
    runtime: Runtime,
    outcome: *Outcome,
) u8 {
    const arena = sh.scratch();
    if (commands.len == 0) return 0;

    var opened: std.ArrayList(i32) = .empty;
    defer for (opened.items) |fd| sys.closeFd(fd);
    // `{name}` descriptors of forked stages: Bash opens them in the child, so
    // the shell drops them once the pipeline is done.
    var named: std.ArrayList(redirect.Named) = .empty;
    defer redirect.releaseNamed(sh, named.items);
    const substitutions = procsub.mark();
    defer procsub.release(substitutions);

    if (commands.len == 1) return runSingle(sh, arena, commands[0], background, &opened, runtime, outcome);

    // A stage after the first reads a pipe, so an asynchronous command
    // inside it keeps that input, as in Bash (`echo x | { cat & }`); the
    // first stage's does not (`{ cat & } | cat`).
    const stdin_was_redirected = sh.stdin_redirected;
    defer sh.stdin_redirected = stdin_was_redirected;

    // Alias names stay suppressed until every stage has forked, so a body that
    // mentions its own alias does not expand it again in the child.
    var alias_names: std.ArrayList([]const u8) = .empty;
    var stages: std.ArrayList(proc.Stage) = .empty;
    // `shopt -s lastpipe`: the final stage runs in this shell, reading the
    // pipe the others write (bash does so only without job control).
    const lastpipe = sh.options.lastpipe and !background and !sh.job_control and commands[commands.len - 1].coproc == null;
    var tail_pipe: [2]i32 = .{ -1, -1 };
    if (lastpipe and linux.errno(linux.pipe2(&tail_pipe, .{ .CLOEXEC = true })) != .SUCCESS) return 1;
    // Closed here on any early return; `runLastInShell` takes them over.
    var tail_owned = lastpipe;
    defer if (tail_owned) {
        sys.closeFd(tail_pipe[0]);
        sys.closeFd(tail_pipe[1]);
    };
    for (if (lastpipe) commands[0 .. commands.len - 1] else commands) |original| {
        sh.stdin_redirected = stdin_was_redirected or stages.items.len != 0;
        var cmd = original;
        var resolved: command.Resolved = .{ .words = cmd.words };
        if (cmd.subshell == null and cmd.group == null and cmd.compound == null) {
            resolved = command.resolveAliases(sh, arena, cmd.words) catch return 1;
            if (resolved.body != null) {
                cmd.group = (command.aliasStatements(sh, arena, resolved) catch |err| return runtime.expression_error(sh, err)) orelse return 2;
                cmd.words = &.{};
                alias_names.appendSlice(arena, resolved.names) catch return 1;
            }
        }
        if (runsAsCommand(cmd)) strict.beforeCommand(sh, cmd.words);

        const scope = assign.enter(sh, arena, cmd) catch |err| return runtime.expression_error(sh, err);
        defer scope.restore();

        const body = stageBody(arena, cmd) catch |err| return runtime.expression_error(sh, err);
        if (body) |statements| {
            const prepared = redirect.apply(sh, arena, cmd, &opened, true) catch |err| return runtime.expression_error(sh, err);
            keepNamed(arena, &named, scope, prepared.named) catch {
                redirect.releaseNamed(sh, prepared.named);
                return 1;
            };
            const stage = subshell.makeStage(sh, arena, statements, prepared.redirects, scope, runtime.run_statements) catch |err| {
                return runtime.expression_error(sh, err);
            };
            stages.append(arena, stage) catch return 1;
            continue;
        }
        if (expression.misuse(cmd.words)) |name| {
            expression.reportMisuse(sh, name);
            return 2;
        }
        var argv: std.ArrayList([]const u8) = .empty;
        expand_mod.expandCommand(sh, arena, resolved.words, &argv) catch |err| {
            // Bash expands each stage in its own process, so a failed
            // expansion ends that stage, not the shell.
            const exiting = sh.should_exit;
            const status = runtime.expression_error(sh, err);
            if (!exiting) sh.should_exit = false;
            return status;
        };
        if (argv.items.len == 0) continue;

        const prepared = redirect.apply(sh, arena, cmd, &opened, true) catch |err| return runtime.expression_error(sh, err);
        keepNamed(arena, &named, scope, prepared.named) catch {
            redirect.releaseNamed(sh, prepared.named);
            return 1;
        };
        const call_argv = argv.toOwnedSlice(arena) catch return 1;
        strict.traceCommand(sh, call_argv);
        const stage = makeStage(sh, arena, call_argv, prepared.redirects, scope, runtime) catch |err| {
            return runtime.expression_error(sh, err);
        };
        stages.append(arena, stage) catch return 1;
    }

    if (stages.items.len == 0 and !lastpipe) return 0;

    const mark = command.suppressAliases(alias_names.items) catch return aliasTooDeep(sh);
    defer command.restoreAliases(mark);
    const text = pipelineText(arena, commands, outcome.header) catch "pipeline";
    if (lastpipe) {
        sh.stdin_redirected = true;
        tail_owned = false;
        return runLastInShell(sh, arena, stages.items, commands[commands.len - 1], text, tail_pipe, &opened, &named, runtime, outcome);
    }
    if (background) return startBackground(sh, arena, stages.items, text, runtime.expression_error);
    const statuses = arena.alloc(u8, stages.items.len) catch return runtime.expression_error(sh, error.OutOfMemory);
    outcome.statuses = statuses;
    return waitStages(sh, arena, stages.items, text, runtime.expression_error, statuses);
}

/// The `lastpipe` tail of a pipeline: `stages` are forked with their output
/// joined to `pipe`, and `last` runs here with the pipe as its input. The
/// pipeline's status is the last command's.
fn runLastInShell(
    sh: *Shell,
    arena: std.mem.Allocator,
    stages: []proc.Stage,
    last: ast.Command,
    text: []const u8,
    pipe: [2]i32,
    opened: *std.ArrayList(i32),
    named: *std.ArrayList(redirect.Named),
    runtime: Runtime,
    outcome: *Outcome,
) u8 {
    const interrupted_before = strict.interruptPending();
    var launched: ?proc.Launched = null;
    if (stages.len > 0) {
        stages[stages.len - 1].stdio.out = pipe[1];
        sh.reapForCommandString();
        launched = proc.launch(arena, stages, .{ .new_group = false }) catch |err| {
            sys.closeFd(pipe[0]);
            sys.closeFd(pipe[1]);
            return runtime.expression_error(sh, err);
        };
    }
    // The forked stages hold their own copies now. The last command runs
    // here and may assign the very variable `{v}` named (`... {v}>f | read
    // v`), so the shell's temporary state goes before it, not after.
    redirect.releaseNamed(sh, named.items);
    named.clearRetainingCapacity();
    sys.closeFd(pipe[1]);

    const saved_in = sh.default_in;
    sh.default_in = pipe[0];
    var inner: Outcome = .{};
    const last_status = runSingle(sh, arena, last, false, opened, runtime, &inner);
    sh.default_in = saved_in;
    // A last command that stopped reading must not keep its writers waiting.
    sys.closeFd(pipe[0]);

    const statuses = arena.alloc(u8, stages.len + 1) catch return runtime.expression_error(sh, error.OutOfMemory);
    @memset(statuses, 0);
    statuses[stages.len] = last_status;
    if (launched) |started| {
        const job = trackLaunch(sh, started, text, true, -1) orelse return 1;
        const waited = sh.waitForegroundStages(job, statuses[0..stages.len]);
        sh.reportForegroundSignal(job);
        if (sh.jobs.indexOf(job)) |index| sh.jobs.removeAt(sh.gpa, index);
        sh.reapCoprocs();
        strict.foregroundDone(waited.signal, interrupted_before);
    }
    outcome.statuses = statuses;
    if (!sh.options.pipefail) return last_status;
    var status: u8 = 0;
    for (statuses) |stage_status| {
        if (stage_status != 0) status = stage_status;
    }
    return status;
}

/// Remembers the `{name}` descriptors of a forked stage for the pipeline to
/// release. A prefix assignment on the same stage has shadowed the variable
/// by then, and its restore runs before the release does: the value to give
/// back is the one from before the assignment.
fn keepNamed(arena: std.mem.Allocator, list: *std.ArrayList(redirect.Named), scope: assign.State, items: []const redirect.Named) std.mem.Allocator.Error!void {
    try list.ensureUnusedCapacity(arena, items.len);
    for (items) |item| {
        var entry = item;
        if (scope.shadowed(item.name)) |original| entry.previous = original;
        list.appendAssumeCapacity(entry);
    }
}

fn makeStage(
    sh: *Shell,
    arena: std.mem.Allocator,
    argv: []const []const u8,
    redirects: []const proc.Redirection,
    scope: assign.State,
    runtime: Runtime,
) Error!proc.Stage {
    // A pipeline stage runs in a forked child, so an autoloaded file is
    // sourced there and never changes the parent shell while it is built.
    const autoloadable = command.isAutoloadable(sh, argv[0]);
    if (autoloadable or command.isInternal(sh, argv[0])) {
        const payload = try arena.create(ChildPayload);
        payload.* = .{ .sh = sh, .argv = argv, .command_runtime = runtime.command, .scope = scope, .autoload = autoloadable, .stdin_redirected = sh.stdin_redirected };
        return .{
            .child_fn = childExecute,
            .child_ctx = payload,
            .stdio = .{ .in = sh.default_in, .out = sh.default_out, .err = sh.default_err },
            .redirects = redirects,
        };
    }
    return try launchStage(sh, arena, argv, redirects);
}

/// `coproc [NAME] command`: starts the command in the background with a pipe
/// to its input and another from its output. The shell's ends are left in
/// `NAME[1]` (to write to it) and `NAME[0]` (to read from it), and the
/// process id in `NAME_PID`.
fn runCoproc(
    sh: *Shell,
    arena: std.mem.Allocator,
    cmd: ast.Command,
    name: []const u8,
    opened: *std.ArrayList(i32),
    runtime: Runtime,
) u8 {
    var inner = cmd;
    inner.coproc = null;

    var to_child: [2]i32 = undefined;
    var from_child: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&to_child, .{ .CLOEXEC = true })) != .SUCCESS) return 1;
    if (linux.errno(linux.pipe2(&from_child, .{ .CLOEXEC = true })) != .SUCCESS) {
        sys.closeFd(to_child[0]);
        sys.closeFd(to_child[1]);
        return 1;
    }

    const status = launchCoproc(sh, arena, inner, name, to_child, from_child, opened, runtime);
    // The child holds its own ends now; on failure nothing else needs them.
    sys.closeFd(to_child[0]);
    sys.closeFd(from_child[1]);
    if (status != 0) {
        sys.closeFd(to_child[1]);
        sys.closeFd(from_child[0]);
    }
    return status;
}

fn launchCoproc(
    sh: *Shell,
    arena: std.mem.Allocator,
    cmd: ast.Command,
    name: []const u8,
    to_child: [2]i32,
    from_child: [2]i32,
    opened: *std.ArrayList(i32),
    runtime: Runtime,
) u8 {
    const scope = assign.enter(sh, arena, cmd) catch |err| return runtime.expression_error(sh, err);
    defer scope.restore();
    const prepared = redirect.apply(sh, arena, cmd, opened, true) catch |err| return runtime.expression_error(sh, err);
    defer redirect.releaseNamed(sh, prepared.named);

    // The coprocess reads the shell's pipe, so an asynchronous command inside
    // it keeps that input (`coproc { cat & wait; }`), as in Bash.
    const stdin_was_redirected = sh.stdin_redirected;
    sh.stdin_redirected = true;
    defer sh.stdin_redirected = stdin_was_redirected;
    var stage: proc.Stage = undefined;
    const body = stageBody(arena, cmd) catch |err| return runtime.expression_error(sh, err);
    if (body) |statements| {
        stage = subshell.makeStage(sh, arena, statements, prepared.redirects, scope, runtime.run_statements) catch |err| {
            return runtime.expression_error(sh, err);
        };
    } else {
        var argv: std.ArrayList([]const u8) = .empty;
        expand_mod.expandCommand(sh, arena, cmd.words, &argv) catch |err| return runtime.expression_error(sh, err);
        if (argv.items.len == 0) return 0;
        const call_argv = argv.toOwnedSlice(arena) catch return 1;
        strict.traceCommand(sh, call_argv);
        stage = makeStage(sh, arena, call_argv, prepared.redirects, scope, runtime) catch |err| {
            return runtime.expression_error(sh, err);
        };
    }
    stage.stdio.in = to_child[0];
    stage.stdio.out = from_child[1];
    stage.close_in_child = arena.dupe(i32, &.{ to_child[1], from_child[0] }) catch return 1;

    // Bash's job text is `coproc NAME cmd`, the command as written.
    const text = blk: {
        const cmd_text = pipelineText(arena, &.{cmd}, .{}) catch break :blk "coproc";
        break :blk std.fmt.allocPrint(arena, "coproc {s} {s}", .{ name, cmd_text }) catch "coproc";
    };
    sh.collectExits();
    const launched = proc.launch(arena, &.{stage}, .{}) catch |err| return runtime.expression_error(sh, err);
    const pid = launched.pids[launched.pids.len - 1];
    sh.last_bg_pid = pid;
    sh.reapJobs();
    const job = trackLaunch(sh, launched, text, false, -1) orelse return 1;
    if (sh.interactive) {
        var buf: [64]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "[{d}] {d}\n", .{ job.id, pid }) catch "";
        sys.writeStr(sh.default_err, line);
    }

    // The shell reads what the child writes (`NAME[0]`) and writes what the
    // child reads (`NAME[1]`).
    var pid_name_buf: [256]u8 = undefined;
    const pid_name = std.fmt.bufPrint(&pid_name_buf, "{s}_PID", .{name}) catch return 1;
    closeCoprocDescriptors(sh, name, pid_name);
    // These two are named by the script (`>&${NAME[1]}`), and redirections
    // only accept descriptors that are not close-on-exec.
    for ([_]i32{ from_child[0], to_child[1] }) |fd| _ = linux.fcntl(fd, linux.F.SETFD, 0);
    const fds = [_]value.Value{ .{ .int = from_child[0] }, .{ .int = to_child[1] } };
    sh.setVar(name, .{ .list = &fds }) catch return 1;
    sh.setVar(pid_name, .{ .int = pid }) catch return 1;
    sh.trackCoproc(name, pid) catch return 1;
    return 0;
}

/// A new coprocess under a name that already holds one replaces it, so the
/// shell's ends of the old pipes are closed before the names are rebound.
fn closeCoprocDescriptors(sh: *Shell, name: []const u8, pid_name: []const u8) void {
    if (sh.getVar(pid_name) == null) return;
    const old = sh.getVar(name) orelse return;
    switch (old) {
        .list => |items| for (items) |item| {
            const number = item.asInt() orelse continue;
            if (number > 2) sys.closeFd(@intCast(number));
        },
        else => {},
    }
}

/// True when `cat`'s arguments name no file: only options, or nothing. A lone
/// `-` asks for standard input explicitly, so it counts as something to read.
fn catHasNothingToRead(args: []const []const u8) bool {
    var options_ended = false;
    for (args) |arg| {
        if (!options_ended and std.mem.eql(u8, arg, "--")) {
            options_ended = true;
            continue;
        }
        if (options_ended or arg.len == 0 or arg[0] != '-' or arg.len == 1) return false;
    }
    return true;
}

fn runSingle(
    sh: *Shell,
    arena: std.mem.Allocator,
    cmd: ast.Command,
    background: bool,
    opened: *std.ArrayList(i32),
    runtime: Runtime,
    outcome: *Outcome,
) u8 {
    if (cmd.coproc) |coproc_name| return runCoproc(sh, arena, cmd, coproc_name, opened, runtime);
    if (expression.misuse(cmd.words)) |name| {
        expression.reportMisuse(sh, name);
        return 2;
    }

    const resolved = command.resolveAliases(sh, arena, cmd.words) catch return 1;
    if (resolved.body != null) {
        // An alias with operators runs like `{ body args; }` in this command's
        // place, so its redirections and assignments cover the whole body.
        var grouped = cmd;
        grouped.group = (command.aliasStatements(sh, arena, resolved) catch |err| return runtime.expression_error(sh, err)) orelse return 2;
        grouped.words = &.{};
        const mark = command.suppressAliases(resolved.names) catch return aliasTooDeep(sh);
        defer command.restoreAliases(mark);
        return runSingle(sh, arena, grouped, background, opened, runtime, outcome);
    }
    if (runsAsCommand(cmd)) strict.beforeCommand(sh, cmd.words);

    const substitutions = sh.substitutions;
    var argv: std.ArrayList([]const u8) = .empty;
    expand_mod.expandCommand(sh, arena, resolved.words, &argv) catch |err| return runtime.expression_error(sh, err);

    // `exec`'s redirections change the shell's own descriptors for good.
    if (!background and argv.items.len > 0 and std.mem.eql(u8, argv.items[0], "exec")) {
        redirect.applyPersistent(sh, arena, cmd.redirects) catch |err| return runtime.expression_error(sh, err);
        const scope = assign.enter(sh, arena, cmd) catch |err| return runtime.expression_error(sh, err);
        defer scope.restore();
        return command.dispatch(sh, argv.items, runtime.command);
    }

    const prepared = redirect.apply(sh, arena, cmd, opened, false) catch |err| return runtime.expression_error(sh, err);
    if (argv.items.len == 0 and cmd.subshell == null and cmd.group == null and cmd.compound == null) {
        // `NAME=value` on its own outlives the command line.
        assign.persist(sh, arena, cmd.assigns) catch |err| return runtime.expression_error(sh, err);
        // POSIX: the status of the last command substitution performed, else 0.
        return if (sh.substitutions != substitutions) sh.last_status else 0;
    }

    // Declared before the assignment scope so it runs after the scope's
    // restore: `enter` saved `v` holding the descriptor number `{v}` just
    // assigned, and putting that back last would leave `v` naming a closed
    // descriptor. Set once the command has been handed to a forked child.
    var release_named = false;
    defer if (release_named) redirect.releaseNamed(sh, prepared.named);
    const scope = assign.enter(sh, arena, cmd) catch |err| return runtime.expression_error(sh, err);
    defer scope.restore();

    if ((cmd.group != null or cmd.compound != null) and !background) {
        outcome.grouped = if (cmd.compound) |compound| !compound.kind.isTest() else true;
        const high = prepared.enter(arena) catch |err| return runtime.expression_error(sh, err);
        defer high.restore();
        const saved = redirect.Fds{ .in = sh.default_in, .out = sh.default_out, .err = sh.default_err };
        sh.default_in = prepared.fds.in;
        sh.default_out = prepared.fds.out;
        sh.default_err = prepared.fds.err;
        // A compound command's input redirection (`{ cat & wait; } <file`)
        // stays with its asynchronous commands, as Bash's `stdin_redir`.
        const stdin_was_redirected = sh.stdin_redirected;
        sh.stdin_redirected = sh.stdinRedirected(prepared.redirects);
        defer {
            sh.default_in = saved.in;
            sh.default_out = saved.out;
            sh.default_err = saved.err;
            sh.stdin_redirected = stdin_was_redirected;
        }
        if (cmd.compound) |compound| return runtime.run_compound(sh, compound);
        return runtime.run_statements(sh, cmd.group.?);
    }

    // The last command of a subshell is a subshell too: Bash runs it in the
    // same process, so one process is killed and the notice shows the whole
    // text, `( ( cmd ) )`.
    if (sh.exec_candidate and sh.subshell_process and !background and cmd.redirects.len == 0) {
        if (cmd.subshell) |statements| {
            // Only when the inner subshell needs no boundary of its own: an
            // EXIT, ERR, DEBUG or RETURN trap the enclosing subshell set would
            // be replaced by the inner one's, where Bash runs both.
            if (!sh.hasScopedTraps()) {
                sh.subshell_exec = true;
                // As a forked subshell starts: the logical depth goes up and
                // the parent's jobs are gone (`( sleep 1 & ( jobs ) )`).
                strict.enterSubshell(sh);
                sh.jobs.forgetAll();
                sh.coproc_list.clearRetainingCapacity();
                return runtime.run_statements(sh, statements);
            }
        }
    }

    const body = stageBody(arena, cmd) catch |err| return runtime.expression_error(sh, err);
    if (body) |statements| {
        const stage = subshell.makeStage(sh, arena, statements, prepared.redirects, scope, runtime.run_statements) catch |err| {
            return runtime.expression_error(sh, err);
        };
        const text = pipelineText(arena, &.{cmd}, outcome.header) catch "subshell";
        release_named = true;
        if (background) return startBackground(sh, arena, &.{stage}, text, runtime.expression_error);
        return runForeground(sh, arena, &.{stage}, text, runtime.expression_error);
    }

    const call_argv = argv.toOwnedSlice(arena) catch return 1;
    const name = call_argv[0];
    const text = pipelineText(arena, &.{cmd}, outcome.header) catch name;
    strict.traceCommand(sh, call_argv);
    // `name &` runs in a forked child, which sources the file itself (see
    // makeStage), so the file cannot change this shell.
    if (!background and command.isAutoloadable(sh, name)) {
        // Inside the command's own redirections, so `f >out` sends what the
        // file prints while loading to `out`, as it would the body's output.
        // The scope is left again before the command itself runs below.
        const high = prepared.enter(arena) catch |err| return runtime.expression_error(sh, err);
        const saved = redirect.Fds{ .in = sh.default_in, .out = sh.default_out, .err = sh.default_err };
        sh.default_in = prepared.fds.in;
        sh.default_out = prepared.fds.out;
        sh.default_err = prepared.fds.err;
        command.autoloadFunction(sh, name, runtime.command.run_source);
        sh.default_in = saved.in;
        sh.default_out = saved.out;
        sh.default_err = saved.err;
        high.restore();
        if (sh.should_exit) return sh.exit_code;
    }

    if (sh.interactive and std.mem.eql(u8, name, "cat") and !command.isInternal(sh, name) and
        catHasNothingToRead(call_argv[1..]) and sys.isTty(prepared.fds.in))
    {
        // A bare `cat` at the prompt would just sit waiting for typed input.
        sys.writeStr(prepared.fds.err, "wsh: cat: nothing to cat (name a file, or pipe something in)\n");
        sh.last_status = 1;
        return 1;
    }

    if (command.isInternal(sh, name) and !background) {
        const high = prepared.enter(arena) catch |err| return runtime.expression_error(sh, err);
        defer high.restore();
        const saved = redirect.Fds{ .in = sh.default_in, .out = sh.default_out, .err = sh.default_err };
        sh.default_in = prepared.fds.in;
        sh.default_out = prepared.fds.out;
        sh.default_err = prepared.fds.err;
        defer {
            sh.default_in = saved.in;
            sh.default_out = saved.out;
            sh.default_err = saved.err;
        }
        return command.dispatch(sh, call_argv, runtime.command);
    }

    const stage = makeStage(sh, arena, call_argv, prepared.redirects, scope, runtime) catch |err| {
        return runtime.expression_error(sh, err);
    };
    // The child holds its own copy; Bash never allocates `{name}` in the shell.
    release_named = true;
    if (background) return startBackground(sh, arena, &.{stage}, text, runtime.expression_error);
    return runForeground(sh, arena, &.{stage}, text, runtime.expression_error);
}

pub fn launchStage(
    sh: *Shell,
    arena: std.mem.Allocator,
    argv: []const []const u8,
    redirects: []const proc.Redirection,
) Error!proc.Stage {
    // Paths and non-executable matches still go to `execve`, whose error the
    // child reports by name ("Permission denied", "Is a directory", ...).
    // An interactive shell also runs a project's `node_modules/.bin`
    // commands that PATH lacks.
    const located = try proc.locate(arena, argv[0], sh.pathEnv()) orelse try node.localCommand(sh, arena, argv[0]);
    const resolved = located orelse {
        const payload = try arena.create(MissingCommandPayload);
        payload.* = .{ .message = try command.commandNotFoundMessage(sh, arena, argv[0]) };
        return .{
            .child_fn = childReportMissingCommand,
            .child_ctx = payload,
            .stdio = .{ .in = sh.default_in, .out = sh.default_out, .err = sh.default_err },
            .redirects = redirects,
        };
    };

    const exec = try arena.create(proc.Exec);
    exec.* = .{
        .path = (try arena.dupeZ(u8, resolved)).ptr,
        .argv = try proc.buildArgv(arena, argv),
        .envp = try sh.buildEnvp(arena),
    };

    try proc.addScriptFallback(arena, exec, sh.shellExecutable(), resolved, argv);

    return .{
        .exec = exec,
        .stdio = .{ .in = sh.default_in, .out = sh.default_out, .err = sh.default_err },
        .redirects = redirects,
    };
}

fn aliasTooDeep(sh: *Shell) u8 {
    sys.writeStr(sh.default_err, "wsh: alias expansion nested too deeply\n");
    return 1;
}

/// Adds what `proc.launch` started to the job table. When that fails (out
/// of memory) nothing would ever wait for the processes, so they are killed
/// and reaped instead, and the command fails. `terminal_fd` is the terminal
/// the launch handed to the job's group, or -1.
fn trackLaunch(sh: *Shell, launched: proc.Launched, text: []const u8, foreground: bool, terminal_fd: i32) ?*jobs_mod.Job {
    return sh.jobs.add(sh.gpa, launched.pgid, launched.pids, text, foreground) catch {
        proc.abortLaunch(launched.pids, launched.pgid, terminal_fd);
        return null;
    };
}

fn startBackground(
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

pub fn runForeground(
    sh: *Shell,
    arena: std.mem.Allocator,
    stages: []const proc.Stage,
    text: []const u8,
    expression_error: ErrorHandler,
) u8 {
    const statuses = arena.alloc(u8, stages.len) catch return expression_error(sh, error.OutOfMemory);
    return waitStages(sh, arena, stages, text, expression_error, statuses);
}

/// Runs `stages` as a foreground job, recording each one's status in
/// `statuses`. With `set -o pipefail` the result is the last non-zero status.
fn waitStages(
    sh: *Shell,
    arena: std.mem.Allocator,
    stages: []const proc.Stage,
    text: []const u8,
    expression_error: ErrorHandler,
    statuses: []u8,
) u8 {
    const interrupted_before = strict.interruptPending();
    sh.reapForCommandString();
    if (stages.len == 1 and sh.mayExecInPlace(stages[0])) {
        // Bash execs the last command of `-c` when it is an external one: the
        // program takes over the shell's process, so its parent sees its
        // exit or signal directly and its `$PPID` is the shell's parent.
        // Nothing waits for it, so no job notice follows either.
        const status = sh.execInPlace(stages[0]);
        @memset(statuses, status);
        return status;
    }
    sh.captureTerminalModes();
    const launched = proc.launch(arena, stages, .{
        .new_group = sh.job_control,
        .terminal_fd = if (sh.job_control) sh.tty_fd else -1,
    }) catch |err| {
        const status = expression_error(sh, err);
        @memset(statuses, status);
        return status;
    };
    @memset(statuses, 0);
    const job = trackLaunch(sh, launched, text, true, if (sh.job_control) sh.tty_fd else -1) orelse return 1;
    const outcome = sh.waitForegroundStages(job, statuses);

    if (outcome.stopped) {
        sh.reportStopped(job);
        return outcome.status;
    }

    sh.reportForegroundSignal(job);
    if (sh.jobs.indexOf(job)) |index| sh.jobs.removeAt(sh.gpa, index);
    sh.reapCoprocs();
    // Background jobs that finished while the child ran were reaped by
    // Bash's SIGCHLD handler, which drops them with `-c`.
    sh.reapForCommandString();
    strict.foregroundDone(outcome.signal, interrupted_before);
    if (!sh.options.pipefail) return outcome.status;
    var status: u8 = 0;
    for (statuses) |stage_status| {
        if (stage_status != 0) status = stage_status;
    }
    return status;
}

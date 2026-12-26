//! Pipelines: starts their stages, waits for them, and links them with `&&` and `||`.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const ast = @import("../lang/ast.zig");
const expand_mod = @import("../shell/expand.zig");
const proc = @import("../base/proc.zig");
const shellmod = @import("../shell/shell.zig");
const sys = @import("../base/sys.zig");
const command = @import("command.zig");
const expression = @import("expression.zig");
const redirect = @import("redirect.zig");
const procsub = @import("procsub.zig");
const subshell = @import("subshell.zig");
const assign = @import("assign.zig");
const timing = @import("timing.zig");
const strict = @import("../shell/strict.zig");
const node = @import("node.zig");
const cmdtext = @import("../lang/cmdtext.zig");
const coproc_mod = @import("pipeline/coproc.zig");
const background_mod = @import("pipeline/background.zig");
const inprocess = @import("pipeline/inprocess.zig");

const pipelineText = cmdtext.pipelineText;
const Shell = shellmod.Shell;

const keepNamed = coproc_mod.keepNamed;
const runCoproc = coproc_mod.runCoproc;
const startBackgroundChain = background_mod.startBackgroundChain;
const runsAsCommand = background_mod.runsAsCommand;
const trackLaunch = background_mod.trackLaunch;
const startBackground = background_mod.startBackground;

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
    command_runtime: *const command.Runtime,
    scope: assign.State,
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
    const name = payload.argv[0];
    const target = command.resolve(sh, name) orelse found: {
        // An autoloadable function's file is sourced here, in the stage's own
        // process, and the name falls through to `PATH` when it defines nothing.
        if (command.autoloadPath(sh, name)) |path| command.autoloadFunction(sh, name, path, payload.command_runtime.run_source);
        // A file that ran `exit N` ends the stage with N; nothing else runs.
        if (sh.should_exit) strict.exitChild(sh, sh.exit_code);
        break :found command.resolve(sh, name) orelse {
            const stage = launchStage(sh, sh.scratch(), payload.argv, &.{}) catch linux.exit(126);
            if (stage.child_fn) |f| f(stage.child_ctx.?);
            if (stage.exec) |e| proc.execReplace(e);
            linux.exit(127);
        };
    };
    strict.exitChild(sh, command.runTarget(sh, target, payload.argv, payload.command_runtime));
}

pub fn runChain(sh: *Shell, chain: *const ast.Pipeline, runtime: *const Runtime) u8 {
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
    for (chain.links, 0..) |*link, index| {
        if (sh.interrupted) break;
        // `cd dir && make`: chpwd runs before `make`, as it would in zsh.
        if (sh.directory_check) |check| check(sh);
        const should_run = switch (link.op) {
            .and_ => status == 0,
            .or_ => status != 0,
        };
        if (!should_run) continue;
        if (index + 1 == chain.links.len) sh.exec_candidate = exec_last;
        status = runLink(sh, &link.pipeline, index + 1 < chain.links.len, runtime);
    }
    return status;
}

/// One pipeline of an `&&`/`||` list, recording its line and honouring
/// `time`. Every part but the last, and any `!` pipeline, is a condition: its
/// failure does not trip `set -e` or ERR.
fn runLink(sh: *Shell, link: *const ast.Pipeline, more_follow: bool, runtime: *const Runtime) u8 {
    if (link.line != 0) sh.current_line = link.line;
    const condition = more_follow or link.negate;
    if (condition) sh.condition_depth += 1;
    defer if (condition) {
        sh.condition_depth -= 1;
    };
    const status = if (link.time == .none) runPipeline(sh, link, runtime) else runTimed(sh, link, runtime);
    return if (link.negate) invert(status) else status;
}

/// Not inlined: the snapshot would sit on the stack of every nested command.
noinline fn runTimed(sh: *Shell, link: *const ast.Pipeline, runtime: *const Runtime) u8 {
    const start = timing.Snapshot.take();
    const status = runPipeline(sh, link, runtime);
    timing.report(sh, start, link.time == .posix);
    return status;
}

/// The statements a forked stage runs for a subshell, group or compound
/// command, or null for a simple command.
pub fn stageBody(arena: std.mem.Allocator, cmd: *const ast.Command) Error!?[]ast.Stmt {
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

fn runPipeline(sh: *Shell, link: *const ast.Pipeline, runtime: *const Runtime) u8 {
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
    runtime: *const Runtime,
    outcome: *Outcome,
) u8 {
    const arena = sh.scratch();
    if (commands.len == 0) return 0;

    var opened: std.ArrayList(i32) = .empty;
    defer for (opened.items) |fd| sys.closeFd(fd);
    const substitutions = procsub.mark();
    defer procsub.release(substitutions);

    if (commands.len == 1) return runSingle(sh, arena, &commands[0], background, &opened, runtime, outcome);
    return runJoined(sh, arena, commands, background, &opened, runtime, outcome);
}

/// Forks two or more commands with pipes between them.
noinline fn runJoined(
    sh: *Shell,
    arena: std.mem.Allocator,
    commands: []const ast.Command,
    background: bool,
    opened: *std.ArrayList(i32),
    runtime: *const Runtime,
    outcome: *Outcome,
) u8 {
    // `{name}` descriptors of forked stages: Bash opens them in the child, so
    // the shell drops them once the pipeline is done.
    var named: std.ArrayList(redirect.Named) = .empty;
    defer redirect.releaseNamed(sh, named.items);
    var stages: Stages = .{ .sh = sh, .arena = arena, .runtime = runtime, .opened = opened, .named = &named };
    // A stage after the first reads a pipe, so an asynchronous command
    // inside it keeps that input, as in Bash (`echo x | { cat & }`); the
    // first stage's does not (`{ cat & } | cat`).
    const stdin_was_redirected = sh.stdin_redirected;
    defer sh.stdin_redirected = stdin_was_redirected;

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
    for (if (lastpipe) commands[0 .. commands.len - 1] else commands) |*original| {
        sh.stdin_redirected = stdin_was_redirected or stages.list.items.len != 0;
        if (stages.add(original)) |status| return status;
    }

    const list = stages.list.items;
    if (list.len == 0 and !lastpipe) return 0;

    const mark = command.suppressAliases(stages.alias_names.items) catch return aliasTooDeep(sh);
    defer command.restoreAliases(mark);
    const text = pipelineText(arena, commands, outcome.header) catch "pipeline";
    if (lastpipe) {
        sh.stdin_redirected = true;
        tail_owned = false;
        return runLastInShell(&stages, &commands[commands.len - 1], text, tail_pipe, outcome);
    }
    const expression_error = runtime.expression_error;
    if (background) return startBackground(sh, arena, list, text, expression_error);
    const statuses = arena.alloc(u8, list.len) catch return expression_error(sh, error.OutOfMemory);
    outcome.statuses = statuses;
    return waitStages(sh, arena, list, text, expression_error, statuses);
}

/// The forked stages of one pipeline, as they are prepared.
const Stages = struct {
    sh: *Shell,
    arena: std.mem.Allocator,
    runtime: *const Runtime,
    opened: *std.ArrayList(i32),
    named: *std.ArrayList(redirect.Named),
    list: std.ArrayList(proc.Stage) = .empty,
    /// Alias names stay suppressed until every stage has forked, so a body
    /// that mentions its own alias does not expand it again in the child.
    alias_names: std.ArrayList([]const u8) = .empty,

    /// Prepares `original` as the next stage. A status ends the pipeline
    /// before anything has forked.
    fn add(self: *Stages, original: *const ast.Command) ?u8 {
        const sh = self.sh;
        const arena = self.arena;
        var cmd = original.*;
        var resolved: command.Resolved = .{ .words = cmd.words };
        if (cmd.subshell == null and cmd.group == null and cmd.compound == null) {
            resolved = command.resolveAliases(sh, arena, cmd.words) catch return 1;
            if (resolved.body != null) {
                cmd.group = (command.aliasStatements(sh, arena, resolved) catch |err| return self.failed(err)) orelse return 2;
                cmd.words = &.{};
                self.alias_names.appendSlice(arena, resolved.names) catch return 1;
            }
        }
        if (runsAsCommand(&cmd)) strict.beforeCommand(sh, cmd.words);

        const substitutions = sh.substitutions;
        const scope = assign.enter(sh, arena, cmd.assigns) catch |err| return self.failed(err);
        defer scope.restore();

        const body = stageBody(arena, &cmd) catch |err| return self.failed(err);
        var argv: std.ArrayList([]const u8) = .empty;
        if (body == null) {
            if (expression.misuse(cmd.words)) |name| {
                expression.reportMisuse(sh, name);
                return 2;
            }
            expand_mod.expandCommand(sh, arena, resolved.words, &argv) catch |err| {
                // Bash expands each stage in its own process, so a failed
                // expansion ends that stage, not the shell.
                const exiting = sh.should_exit;
                const status = self.failed(err);
                if (!exiting) sh.should_exit = false;
                return status;
            };
        }
        // A stage with only redirections (`>f | cat`) still runs, as an empty
        // command in a child, so its files are created and its pipe is closed.
        const empty = body == null and argv.items.len == 0;

        const prepared = redirect.apply(sh, arena, cmd.redirects, self.opened, .stage) catch |err| {
            // As in Bash, the stage whose redirection fails reports it and
            // exits with that status; the others still run.
            const exiting = sh.should_exit;
            const status = self.failed(err);
            if (!exiting) sh.should_exit = false;
            const failed_stage = subshell.makeStatusStage(sh, arena, status, &.{}, scope, self.runtime.run_statements);
            self.list.append(arena, failed_stage catch |e| return self.failed(e)) catch return 1;
            return null;
        };
        keepNamed(arena, self.named, scope, prepared.named) catch {
            redirect.releaseNamed(sh, prepared.named);
            return 1;
        };
        const stage = if (empty)
            subshell.makeStatusStage(sh, arena, if (sh.substitutions != substitutions) sh.last_status else 0, prepared.redirects, scope, self.runtime.run_statements)
        else if (body) |statements|
            subshell.makeStage(sh, arena, statements, prepared.redirects, scope, self.runtime.run_statements)
        else stage: {
            strict.traceCommand(sh, argv.items);
            break :stage makeStage(sh, arena, argv.items, prepared.redirects, scope, self.runtime);
        };
        self.list.append(arena, stage catch |err| return self.failed(err)) catch return 1;
        return null;
    }

    fn failed(self: *Stages, err: anyerror) u8 {
        return self.runtime.expression_error(self.sh, err);
    }
};

/// The `lastpipe` tail of a pipeline: `forked` are forked with their output
/// joined to `pipe`, and `last` runs here with the pipe as its input. The
/// pipeline's status is the last command's.
fn runLastInShell(forked: *Stages, last: *const ast.Command, text: []const u8, pipe: [2]i32, outcome: *Outcome) u8 {
    const sh = forked.sh;
    const arena = forked.arena;
    const runtime = forked.runtime;
    const stages = forked.list.items;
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
    redirect.releaseNamed(sh, forked.named.items);
    forked.named.clearRetainingCapacity();
    sys.closeFd(pipe[1]);

    const saved_in = sh.default_in;
    sh.default_in = pipe[0];
    var inner: Outcome = .{};
    const last_status = runSingle(sh, arena, last, false, forked.opened, runtime, &inner);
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
    return pipelineStatus(sh, last_status, statuses);
}

pub fn makeStage(
    sh: *Shell,
    arena: std.mem.Allocator,
    argv: []const []const u8,
    redirects: []const proc.Redirection,
    scope: assign.State,
    runtime: *const Runtime,
) Error!proc.Stage {
    // A pipeline stage runs in a forked child, so an autoloaded file is
    // sourced there and never changes the parent shell while it is built.
    if (command.resolve(sh, argv[0]) != null or command.autoloadPath(sh, argv[0]) != null) {
        const payload = try arena.create(ChildPayload);
        payload.* = .{ .sh = sh, .argv = argv, .command_runtime = &runtime.command, .scope = scope, .stdin_redirected = sh.stdin_redirected };
        return .{
            .child_fn = childExecute,
            .child_ctx = payload,
            .stdio = .{ .in = sh.default_in, .out = sh.default_out, .err = sh.default_err },
            .redirects = redirects,
        };
    }
    return try launchStage(sh, arena, argv, redirects);
}

fn runSingle(
    sh: *Shell,
    arena: std.mem.Allocator,
    cmd: *const ast.Command,
    background: bool,
    opened: *std.ArrayList(i32),
    runtime: *const Runtime,
    outcome: *Outcome,
) u8 {
    if (cmd.coproc) |coproc_name| return runCoproc(sh, arena, cmd, coproc_name, opened, runtime);
    if (expression.misuse(cmd.words)) |name| {
        expression.reportMisuse(sh, name);
        return 2;
    }

    const resolved = command.resolveAliases(sh, arena, cmd.words) catch return 1;
    if (resolved.body == null) return runResolved(sh, arena, cmd, resolved.words, background, opened, runtime, outcome);
    return runAliasBody(sh, arena, cmd, resolved, background, opened, runtime, outcome);
}

/// Runs an alias whose body is more than plain words. It runs like
/// `{ body args; }` in the command's place, so the command's redirections and
/// assignments cover the whole body.
noinline fn runAliasBody(
    sh: *Shell,
    arena: std.mem.Allocator,
    cmd: *const ast.Command,
    resolved: command.Resolved,
    background: bool,
    opened: *std.ArrayList(i32),
    runtime: *const Runtime,
    outcome: *Outcome,
) u8 {
    var grouped = cmd.*;
    grouped.group = (command.aliasStatements(sh, arena, resolved) catch |err| return runtime.expression_error(sh, err)) orelse return 2;
    grouped.words = &.{};
    const mark = command.suppressAliases(resolved.names) catch return aliasTooDeep(sh);
    defer command.restoreAliases(mark);
    return runResolved(sh, arena, &grouped, &.{}, background, opened, runtime, outcome);
}

/// Runs one command whose leading aliases are already expanded into `words`.
/// This frame is on the stack once per nested command, so whatever only a
/// child process or a rare command needs is in a function of its own.
fn runResolved(
    sh: *Shell,
    arena: std.mem.Allocator,
    cmd: *const ast.Command,
    words: []const []const u8,
    background: bool,
    opened: *std.ArrayList(i32),
    runtime: *const Runtime,
    outcome: *Outcome,
) u8 {
    if (runsAsCommand(cmd)) strict.beforeCommand(sh, cmd.words);

    const substitutions = sh.substitutions;
    var argv: std.ArrayList([]const u8) = .empty;
    expand_mod.expandCommand(sh, arena, words, &argv) catch |err| return runtime.expression_error(sh, err);

    if (!background and argv.items.len > 0 and std.mem.eql(u8, argv.items[0], "exec")) return runExec(sh, arena, cmd, argv.items, runtime);

    const prepared = redirect.apply(sh, arena, cmd.redirects, opened, if (background) .background else .shell) catch |err| return runtime.expression_error(sh, err);
    const bare = argv.items.len == 0 and cmd.subshell == null and cmd.group == null and cmd.compound == null;
    // `x=1 &` and `>fifo &` run in a child, as in Bash: the assignment must
    // not reach the shell, and opening a FIFO waits for the other end.
    if (bare and !background) {
        // `NAME=value` on its own outlives the command line.
        assign.persist(sh, arena, cmd.assigns) catch |err| return runtime.expression_error(sh, err);
        // POSIX: the status of the last command substitution performed, else 0.
        return if (sh.substitutions != substitutions) sh.last_status else 0;
    }

    // Declared before the assignment scope so it runs after the scope's
    // restore: `enter` saved `v` holding the descriptor number `{v}` just
    // assigned, and putting that back last would leave `v` naming a closed
    // descriptor.
    var forked = false;
    defer if (forked) redirect.releaseNamed(sh, prepared.named);
    const scope = assign.enter(sh, arena, cmd.assigns) catch |err| return runtime.expression_error(sh, err);
    defer scope.restore();

    if ((cmd.group != null or cmd.compound != null) and !background) {
        outcome.grouped = if (cmd.compound) |compound| !compound.kind.isTest() else true;
        return inprocess.runGroup(sh, arena, cmd, &prepared, runtime);
    }
    if (cmd.subshell) |statements| {
        if (!background and cmd.redirects.len == 0 and inprocess.mayReuseSubshell(sh)) return inprocess.reuseSubshell(sh, statements, runtime);
    }

    if (!bare and !background and cmd.subshell == null) {
        strict.traceCommand(sh, argv.items);
        if (inprocess.runWithoutFork(sh, arena, argv.items, &prepared, runtime)) |status| return status;
        if (inprocess.isIdleCat(sh, argv.items, prepared.fds.in)) {
            sys.writeStr(prepared.fds.err, "wsh: cat: nothing to cat (name a file, or pipe something in)\n");
            sh.last_status = 1;
            return 1;
        }
    }
    // `x=$(exit 6) &` ends with the status of its substitution.
    const bare_status: ?u8 = if (!bare) null else if (sh.substitutions != substitutions) sh.last_status else 0;
    return runForked(sh, arena, cmd, argv.items, &prepared, scope, bare_status, background, runtime, outcome.header, &forked);
}

/// `exec`: its redirections change the shell's own descriptors for good.
noinline fn runExec(sh: *Shell, arena: std.mem.Allocator, cmd: *const ast.Command, argv: []const []const u8, runtime: *const Runtime) u8 {
    redirect.applyPersistent(sh, arena, cmd.redirects) catch |err| return runtime.expression_error(sh, err);
    const scope = assign.enter(sh, arena, cmd.assigns) catch |err| return runtime.expression_error(sh, err);
    defer scope.restore();
    return command.dispatch(sh, argv, &runtime.command);
}

/// Runs one prepared command in a child process. `bare_status` is given for a
/// command without words: the child only exits with it. `forked` is set once
/// the child is about to hold its own copy of the `{name}` descriptors, which
/// Bash never allocates in the shell.
noinline fn runForked(
    sh: *Shell,
    arena: std.mem.Allocator,
    cmd: *const ast.Command,
    argv: []const []const u8,
    prepared: *const redirect.Prepared,
    scope: assign.State,
    bare_status: ?u8,
    background: bool,
    runtime: *const Runtime,
    header: cmdtext.Header,
    forked: *bool,
) u8 {
    const stage = if (bare_status) |status|
        subshell.makeStatusStage(sh, arena, status, prepared.redirects, scope, runtime.run_statements)
    else if (stageBody(arena, cmd) catch |err| return runtime.expression_error(sh, err)) |statements|
        subshell.makeStage(sh, arena, statements, prepared.redirects, scope, runtime.run_statements)
    else stage: {
        // `name &` runs in a forked child, which sources an autoloaded file
        // itself (see makeStage), so the file cannot change this shell.
        if (background) strict.traceCommand(sh, argv);
        break :stage makeStage(sh, arena, argv, prepared.redirects, scope, runtime);
    };
    const stages = [_]proc.Stage{stage catch |err| return runtime.expression_error(sh, err)};
    forked.* = true;
    const text = pipelineText(arena, cmd[0..1], header) catch "pipeline";
    if (background) return startBackground(sh, arena, &stages, text, runtime.expression_error);
    return runForeground(sh, arena, &stages, text, runtime.expression_error);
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
/// `statuses`.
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
    return pipelineStatus(sh, outcome.status, statuses);
}

/// The last stage's status, or with `set -o pipefail` the last non-zero one.
fn pipelineStatus(sh: *Shell, last: u8, statuses: []const u8) u8 {
    if (!sh.options.pipefail) return last;
    var status: u8 = 0;
    for (statuses) |stage_status| {
        if (stage_status != 0) status = stage_status;
    }
    return status;
}

//! Execution: statements, pipelines, functions and expression evaluation.

const std = @import("std");
const stack = @import("../base/stack.zig");
const sys = @import("../base/sys.zig");
const ast = @import("../lang/ast.zig");
const parser_mod = @import("../lang/parser.zig");
const shellmod = @import("../shell/shell.zig");
const expand_mod = @import("../shell/expand.zig");
const arith = @import("../shell/arith.zig");
const proc = @import("../base/proc.zig");
const value = @import("../base/value.zig");
const glob = @import("../shell/glob.zig");
const completeness = @import("../lang/completeness.zig");
const substitution = @import("substitution.zig");
const command = @import("command.zig");
const expression = @import("expression.zig");
const function = @import("function.zig");
const pipeline = @import("pipeline.zig");
const strict = @import("../shell/strict.zig");
const procsub = @import("procsub.zig");
const conditional = @import("conditional.zig");
const errors = @import("exec/errors.zig");
const loops = @import("exec/loops.zig");

const Shell = shellmod.Shell;
const Value = value.Value;

/// True when `src` is a complete statement. The REPL uses this to decide
/// whether to keep reading with a continuation prompt.
///
/// This inspects the token stream rather than the parser's error position: the
/// input is unfinished when a bracket, paren or quote is still open, or when
/// the last token is an operator that needs a right-hand side. So `if x {`
/// keeps the prompt open while a genuine error like `alias ll` (missing its
/// `=`) is reported straight away.
pub const isComplete = completeness.isComplete;

const reportSyntaxError = errors.reportSyntaxError;
const setLine = errors.setLine;
const statementFailed = errors.statementFailed;
const nativeError = errors.nativeError;
const exprError = errors.exprError;
const reportReadonly = errors.reportReadonly;
const statusFromValue = errors.statusFromValue;
const arithFailed = errors.arithFailed;
const runFor = loops.runFor;
const runWhile = loops.runWhile;
const runSelect = loops.runSelect;
const runArithFor = loops.runArithFor;

pub const Error = expand_mod.Error || std.Io.Writer.Error || error{ CommandNotFound, ExecutionFailed };

/// Parses and runs `src`, returning the resulting status.
pub fn runSource(sh: *Shell, src: []const u8) u8 {
    return runSourceAt(sh, src, 1);
}

/// Defines the function an inherited `BASH_FUNC_name%%` entry carries. Only a
/// single function definition named `name` is accepted, and nothing in it runs.
pub fn importFunction(sh: *Shell, name: []const u8, definition: []const u8) bool {
    const arena = sh.scratch();
    const text = std.fmt.allocPrint(arena, "{s} {s}", .{ name, definition }) catch return false;
    var p = parser_mod.Parser.initAt(arena, text, 1);
    const program = p.parseProgram() catch return false;
    if (program.stmts.len != 1) return false;
    const decl = switch (program.stmts[0]) {
        .fn_decl => |d| d,
        else => return false,
    };
    if (!std.mem.eql(u8, decl.name, name)) return false;
    sh.defineFunc(name, decl.source) catch return false;
    return true;
}

/// `runSource` with `$LINENO` counting from `line`.
fn runSourceAt(sh: *Shell, src: []const u8, line: u32) u8 {
    const arena = sh.scratch();
    var p = parser_mod.Parser.initAt(arena, src, line);
    const program = p.parseProgram() catch {
        reportSyntaxError(sh, &p);
        sh.last_status = 2;
        return 2;
    };
    const status = runList(sh, program.stmts, program.tail);
    sh.last_status = status;
    // A `break`/`continue` with no enclosing loop must not leak into the next
    // command line.
    if (loops.loop_depth == 0) {
        sh.break_pending = false;
        sh.continue_pending = false;
        loops.break_level = 0;
        loops.continue_level = 0;
    }
    return status;
}

pub fn checkSource(sh: *Shell, src: []const u8) u8 {
    var p = parser_mod.Parser.init(sh.scratch(), src);
    _ = p.parseProgram() catch {
        reportSyntaxError(sh, &p);
        return 2;
    };
    return 0;
}

// --- statements -------------------------------------------------------------

pub fn runStmts(sh: *Shell, stmts: []const ast.Stmt) u8 {
    return runList(sh, stmts, null);
}

/// Runs `stmts`; `top` is given for the statements of a parsed source text
/// (`-c`, a script, a sourced file, `eval`, a trap, an interactive line).
fn runList(sh: *Shell, stmts: []const ast.Stmt, top: ?ast.Tail) u8 {
    // Functions, `eval`, `.`, traps and compound commands all nest through here.
    if (stack.nearlyFull()) {
        sys.writeStr(sh.default_err, "wsh: maximum function call depth reached\n");
        return 1;
    }
    var status: u8 = 0;
    var previous_line: u32 = 0;
    const top_level = top != null;
    // Only the text of `-c` itself, not an `eval`, `.` or function body in it.
    const exec_last = if (top) |tail| sh.exec_last and tail.at_end and !tail.after_amp else sh.subshell_exec;
    sh.exec_last = false;
    sh.subshell_exec = false;
    // A list run while the last command of `-c` is being prepared (a command
    // substitution in its words, a DEBUG trap) leaves it a candidate.
    const outer_candidate = sh.exec_candidate;
    sh.exec_candidate = false;
    defer sh.exec_candidate = outer_candidate;
    for (stmts, 0..) |*stmt, stmt_index| {
        if (sh.interrupted) return 130;
        sh.runPendingTraps();
        if (exec_last and stmt_index + 1 == stmts.len) sh.exec_candidate = forkFree(stmt, if (top) |tail| tail.starts_line else true, sh.subshell_process);
        // A coprocess that has exited loses its variables only where Bash
        // reaps jobs: before each top-level command of a parsed text, in
        // loops (`runFor`, `runWhile`, ...) and after waiting for a foreground
        // child (`Shell.waitJob`). Bash parses a `;` list as one command, so
        // in `coproc FOO { echo hi; }; read -u ${FOO[0]} l` the `read` still
        // sees `FOO` however quickly the coprocess exits; and it never reaps
        // between the commands of a function body, brace group or `if` body.
        // Each `runSource` call is a fresh text, as each top-level command of
        // a piped script is, so its first command reaps too, as `eval` and
        // `.` do in Bash.
        if (top_level) {
            const line = stmtLine(stmt);
            const end_line = stmtEndLine(stmt);
            if (end_line != 0) sh.notice_line = end_line;
            // This is also where a script drops the jobs `wait %N` reported,
            // so `wait %1; wait %1` on one line reports the status twice.
            if (stmt_index == 0 or (line != 0 and previous_line != 0 and line != previous_line)) {
                // Bash's `shell_getc` tells about jobs a signal killed each
                // time it reads a new line, before the line runs.
                if (line != 0) sh.current_line = line;
                sh.notifyKilledJobs();
                sh.reapCoprocs();
            }
            if (line != 0) previous_line = line;
        }
        // `set -n`: commands are read but not run (an interactive shell ignores it).
        if (sh.options.noexec and !sh.interactive) return status;
        status = runStmt(sh, stmt);
        sh.last_status = status;
        if (sh.directory_check) |check| check(sh);
        if (stopRequested(sh) or sh.break_pending or sh.continue_pending) break;
    }
    return status;
}

/// `exit`, `return` or Ctrl-C: the enclosing lists and loops unwind.
pub fn stopRequested(sh: *const Shell) bool {
    return sh.should_exit or sh.return_pending or sh.interrupted;
}

/// True when Bash would run `stmt`, the last command of `bash -c`, with
/// `exec` instead of a fork (`should_suppress_fork`): a single simple
/// command without redirects, `!` or `time`. When the statement starts its
/// line, the last command of an `&&`/`||` list counts too, as Bash execs the
/// second command of the last connection it parsed. The traps are checked
/// when the command runs (`pipeline.execAllowed`), as `trap ... && cmd` may
/// set one. `redirects_ok` is for a forked subshell, which may exec a command
/// that has redirections or run a nested `( ... )` in place.
fn forkFree(stmt: *const ast.Stmt, starts_line: bool, redirects_ok: bool) bool {
    const chain = switch (stmt.*) {
        .pipeline => |*p| p,
        else => return false,
    };
    if (chain.links.len != 0 and !starts_line) return false;
    const line = if (chain.links.len != 0) &chain.links[chain.links.len - 1].pipeline else chain;
    if (line.background or line.negate or line.time != .none) return false;
    if (line.commands.len != 1) return false;
    const cmd = &line.commands[0];
    if (redirects_ok and cmd.subshell != null) return cmd.redirects.len == 0;
    return cmd.subshell == null and cmd.group == null and cmd.compound == null and cmd.coproc == null and (redirects_ok or cmd.redirects.len == 0);
}

/// The line of a statement's last token, 0 when the parser did not record
/// one.
fn stmtEndLine(stmt: *const ast.Stmt) u32 {
    return switch (stmt.*) {
        .pipeline => |*chain| @max(chain.end_line, chain.line),
        else => stmtLine(stmt),
    };
}

/// The source line a statement starts on, or 0 when the parser did not
/// record one.
fn stmtLine(stmt: *const ast.Stmt) u32 {
    return switch (stmt.*) {
        .pipeline => |*chain| chain.line,
        .var_decl => |*decl| decl.line,
        .env_assign => |*assign| assign.line,
        .fn_decl => |*decl| decl.line,
        else => 0,
    };
}

fn runStmt(sh: *Shell, stmt: *const ast.Stmt) u8 {
    // The statements that nest no commands are `noinline`: their locals would
    // otherwise count in every level of a recursive function.
    switch (stmt.*) {
        .pipeline => |*chain| return pipeline.runChain(sh, chain, &pipeline_runtime),
        .var_decl => |*decl| return runVarDecl(sh, decl),
        .env_assign => |*assign| return runEnvAssign(sh, assign),
        .fn_decl => |*decl| return runFnDecl(sh, decl),
        .return_ => |maybe_expr| return runReturn(sh, maybe_expr),

        .break_ => |count| {
            sh.break_pending = true;
            loops.break_level = if (loops.loop_depth == 0) 1 else @min(count, loops.loop_depth);
            return 0;
        },

        .continue_ => |count| {
            sh.continue_pending = true;
            loops.continue_level = if (loops.loop_depth == 0) 1 else @min(count, loops.loop_depth);
            return 0;
        },

        .alias => |a| {
            sh.setAlias(a.name, a.value) catch return 1;
            return 0;
        },
    }
}

noinline fn runVarDecl(sh: *Shell, decl: *const ast.VarDecl) u8 {
    setLine(sh, decl.line);
    const v = evalExpr(sh, sh.scratch(), decl.value) catch |err| return statementFailed(sh, nativeError(sh, err));
    if (sh.isReadonly(decl.name)) {
        reportReadonly(sh, decl.name);
        return statementFailed(sh, 1);
    }
    sh.bindNative(decl.name, v) catch return statementFailed(sh, 1);
    return 0;
}

noinline fn runEnvAssign(sh: *Shell, assign: *const ast.EnvAssign) u8 {
    const arena = sh.scratch();
    setLine(sh, assign.line);
    const v = evalExpr(sh, arena, assign.value) catch |err| return statementFailed(sh, nativeError(sh, err));
    const text = v.renderAlloc(arena) catch return 1;
    const final = switch (assign.op) {
        .set => text,
        .append => blk: {
            const existing = sh.getEnv(assign.name) orelse "";
            break :blk std.fmt.allocPrint(arena, "{s}{s}", .{ existing, text }) catch return 1;
        },
    };
    sh.assignEnv(assign.name, final) catch |err| {
        if (err == error.ReadonlyVariable) reportReadonly(sh, assign.name);
        return statementFailed(sh, 1);
    };
    return 0;
}

noinline fn runFnDecl(sh: *Shell, decl: *const ast.FnDecl) u8 {
    setLine(sh, decl.line);
    sh.defineFunc(decl.name, decl.source) catch |err| {
        if (err == error.ReadonlyFunction) {
            const msg = std.fmt.allocPrint(sh.scratch(), "wsh: {s}: readonly function\n", .{decl.name}) catch return 1;
            sys.writeStr(sh.default_err, msg);
        }
        return statementFailed(sh, 1);
    };
    sh.setFuncOrigin(decl.name, decl.line, sh.source_file) catch return 1;
    return 0;
}

noinline fn runReturn(sh: *Shell, maybe_expr: ?*ast.Expr) u8 {
    if (maybe_expr) |e| {
        const v = evalExpr(sh, sh.scratch(), e) catch |err| return exprError(sh, err);
        sh.return_code = statusFromValue(v);
    } else {
        sh.return_code = sh.last_status;
    }
    sh.return_pending = true;
    return sh.return_code;
}

fn runIf(sh: *Shell, first: *const ast.If) u8 {
    var branch = first;
    while (true) {
        const passed = switch (testCondition(sh, &branch.cond)) {
            .failed => |code| return code,
            .passed => |passed| passed,
        };
        if (stopRequested(sh) or sh.break_pending or sh.continue_pending) return sh.last_status;
        if (passed) return runStmts(sh, branch.then.stmts);
        const else_block = branch.else_ orelse return 0;
        if (!branch.else_is_elif) return runStmts(sh, else_block.stmts);
        // An `elif` is walked here instead of run as a nested statement, so a
        // chain of thousands does not use the stack, as in Bash. What running
        // that statement would do is its line and the checks of `runList`;
        // an `if` is no command, so no DEBUG trap, ERR or `set -e` applies to it.
        const stmt = &else_block.stmts[0];
        if (sh.interrupted) return 130;
        sh.runPendingTraps();
        if (stmtLine(stmt) != 0) sh.current_line = stmtLine(stmt);
        branch = &stmt.pipeline.commands[0].compound.?.kind.if_;
    }
}

const TestResult = union(enum) {
    passed: bool,
    /// The expression could not be evaluated; this is the status.
    failed: u8,
};

/// Runs an `if`/`while`/`until` test where `set -e` does not apply.
pub fn testCondition(sh: *Shell, cond: *const ast.Condition) TestResult {
    sh.condition_depth += 1;
    defer sh.condition_depth -= 1;
    if (cond.expr) |expr| {
        if (cond.list == null or namesBound(sh, expr)) return testExpression(sh, expr);
    }
    return .{ .passed = runStmts(sh, cond.list orelse &.{}) == 0 };
}

noinline fn testExpression(sh: *Shell, expr: *const ast.Expr) TestResult {
    const result = evalExpr(sh, sh.scratch(), expr) catch |err| return .{ .failed = exprError(sh, err) };
    return .{ .passed = result.truthy() };
}

/// For a condition that is only bare names (`if ! ready {`): true when every
/// name is a variable, so it reads as an expression rather than commands.
fn namesBound(sh: *Shell, expr: *const ast.Expr) bool {
    return switch (expr.*) {
        .ident => |name| expression.isBound(sh, name),
        .un => |unary| namesBound(sh, unary.operand),
        .logic => |logic| namesBound(sh, logic.lhs) and namesBound(sh, logic.rhs),
        else => true,
    };
}

noinline fn runCase(sh: *Shell, case: *const ast.Case) u8 {
    // The header's line only stands while the construct runs; what follows
    // reports its own.
    const saved_notice = sh.notice_line;
    defer sh.notice_line = saved_notice;
    if (sh.current_line != 0) sh.notice_line = sh.current_line;
    const substitutions = procsub.mark();
    defer procsub.release(substitutions);
    const arena = sh.scratch();
    const subject = expand_mod.expandLiteral(sh, arena, case.word) catch |err| return exprError(sh, err);
    if (sh.options.xtrace) strict.traceText(sh, std.fmt.allocPrint(arena, "case {s} in", .{case.word}) catch "case");
    var status: u8 = 0;
    // Set by `;&`: the next body runs without testing its patterns.
    var fall_through = false;
    for (case.items) |*item| {
        if (!fall_through) {
            const matched = caseMatches(sh, arena, item.patterns, subject) catch |err| return exprError(sh, err);
            if (!matched) continue;
        }
        status = runStmts(sh, item.body);
        if (stopRequested(sh) or sh.break_pending or sh.continue_pending) return status;
        switch (item.next) {
            .stop => return status,
            .fallthrough => fall_through = true,
            .test_next => fall_through = false,
        }
    }
    return status;
}

fn caseMatches(sh: *Shell, arena: std.mem.Allocator, patterns: []const ast.Word, subject: []const u8) Error!bool {
    for (patterns) |word| {
        const pattern = try expand_mod.expandPattern(sh, arena, word);
        if (glob.matchSegmentWith(pattern, subject, .{ .nocase = sh.options.nocasematch })) return true;
    }
    return false;
}

fn runCompound(sh: *Shell, compound: *const ast.Compound) u8 {
    return switch (compound.kind) {
        .if_ => |*branch| runIf(sh, branch),
        .for_ => |*loop| runFor(sh, loop),
        .while_ => |*loop| runWhile(sh, loop),
        .case_ => |*case| runCase(sh, case),
        .select_ => |*loop| runSelect(sh, loop),
        .statement => |*stmt| runStmt(sh, stmt),
        .cond => |cond| runCond(sh, cond),
        .arith => |text| runArith(sh, text),
        .arith_for => |*loop| runArithFor(sh, loop),
    };
}

noinline fn runCond(sh: *Shell, cond: *const ast.Cond) u8 {
    // `[[ -s <(cmd) ]]` keeps the substitution open while the test runs.
    const substitutions = procsub.mark();
    defer procsub.release(substitutions);
    const passed = conditional.evaluate(sh, sh.scratch(), cond) catch |err| return switch (err) {
        error.BadRegex => 2,
        else => arithFailed(sh, "[[", err),
    };
    return if (passed) 0 else 1;
}

/// `(( expression ))`: 0 when the expression is non-zero.
noinline fn runArith(sh: *Shell, text: []const u8) u8 {
    const n = arithmetic(sh, text) catch |err| return arithFailed(sh, "((", err);
    return if (n != 0) 0 else 1;
}

pub fn isBlank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len == 0;
}

/// Expands and evaluates the text of `(( ))` or one part of `for (( ))`,
/// which `set -x` shows the way bash does.
pub fn arithmetic(sh: *Shell, text: []const u8) arith.Error!i64 {
    const arena = sh.scratch();
    const expanded = try arith.expandText(sh, arena, text);
    if (sh.options.xtrace) strict.traceText(sh, try std.fmt.allocPrint(arena, "(( {s} ))", .{expanded}));
    return arith.evaluateExpanded(sh, arena, expanded);
}

// --- expression evaluation --------------------------------------------------

fn evalExpr(sh: *Shell, arena: std.mem.Allocator, expr: *const ast.Expr) Error!Value {
    return expression.evaluate(sh, arena, expr, executeExpressionCall);
}

fn executeExpressionCall(sh: *Shell, arena: std.mem.Allocator, callee: []const u8, args: []const *ast.Expr) Error!Value {
    const argv = try arena.alloc([]const u8, args.len + 1);
    argv[0] = callee;
    for (args, 0..) |arg, index| {
        argv[index + 1] = try (try evalExpr(sh, arena, arg)).renderAlloc(arena);
    }
    // A call in an expression is a test whose result becomes a value, so a
    // failure is not an error.
    sh.condition_depth += 1;
    defer sh.condition_depth -= 1;

    var target = command.resolve(sh, callee);
    if (target == null) if (command.autoloadPath(sh, callee)) |path| {
        command.autoloadFunction(sh, callee, path, runSource);
        target = command.resolve(sh, callee);
    };
    // A file that ran `exit N` ends the shell with N; nothing else runs, as
    // in a pipeline stage.
    if (sh.should_exit) return error.ExecutionFailed;
    if (target) |found| return Value{ .boolean = command.runTarget(sh, found, argv, &command_runtime) == 0 };

    if (try proc.resolve(arena, callee, sh.pathEnv()) != null) {
        const stage = try pipeline.launchStage(sh, arena, argv, &.{});
        return Value{ .boolean = pipeline.runForeground(sh, arena, &.{stage}, callee, exprError) == 0 };
    }

    var buf: [160]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, "wsh: unknown function '{s}'\n", .{callee}) catch "wsh: unknown function\n";
    sys.writeStr(sh.default_err, message);
    return error.ExecutionFailed;
}

const command_runtime: command.Runtime = .{ .run_source = runSource, .run_function = runFunction };

const pipeline_runtime: pipeline.Runtime = .{
    .command = command_runtime,
    .run_statements = runStmts,
    .run_compound = runCompound,
    .expression_error = exprError,
};

const function_runtime: function.Runtime = .{
    .evaluate = evalExpr,
    .expression_error = exprError,
    .run_statements = runStmts,
};

fn runFunction(sh: *Shell, name: []const u8, called: *Shell.Function, argv: []const []const u8) u8 {
    return function.run(sh, name, called, argv, &function_runtime);
}

/// Calls the shell function `name` as an interactive hook. It runs apart from
/// any loop the caller is in, so a stray `break` in it cannot leak out.
/// Returns null when no such function is defined.
pub fn callFunction(sh: *Shell, name: []const u8, args: []const []const u8) ?u8 {
    const called = sh.funcs.get(name) orelse return null;
    const argv = sh.scratch().alloc([]const u8, args.len + 1) catch return 1;
    argv[0] = name;
    @memcpy(argv[1..], args);

    const saved = .{ loops.loop_depth, loops.break_level, loops.continue_level, sh.break_pending, sh.continue_pending };
    loops.loop_depth = 0;
    loops.break_level = 0;
    loops.continue_level = 0;
    sh.break_pending = false;
    sh.continue_pending = false;
    defer loops.loop_depth, loops.break_level, loops.continue_level, sh.break_pending, sh.continue_pending = saved;
    return runFunction(sh, name, called, argv);
}

// --- substitution -----------------------------------------------------------

pub fn substitutionRunner(sh: *Shell, src: []const u8, arena: std.mem.Allocator) anyerror![]const u8 {
    return substitution.run(sh, src, arena, runSource);
}

/// Called once at startup to wire command substitution into expansion.
pub fn install(sh: *Shell) void {
    sh.subst_runner = substitutionRunner;
    sh.trap_runner = runSourceAt;
    procsub.run_source = runSource;
    sh.procsub_opener = procsub.open;
}

test {
    _ = @import("exec/errors.zig");
    _ = @import("exec/loops.zig");
    _ = @import("exec/tests.zig");
}

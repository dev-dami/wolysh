//! `for`, `while`, `select`, and `break` and `continue` out of them.

const std = @import("std");
const sys = @import("../../base/sys.zig");
const ast = @import("../../lang/ast.zig");
const shellmod = @import("../../shell/shell.zig");
const expand_mod = @import("../../shell/expand.zig");
const strict = @import("../../shell/strict.zig");
const procsub = @import("../procsub.zig");
const exec = @import("../exec.zig");
const errors = @import("errors.zig");

const Shell = shellmod.Shell;

const Error = exec.Error;
const runStmts = exec.runStmts;
const stopRequested = exec.stopRequested;
const testCondition = exec.testCondition;
const isBlank = exec.isBlank;
const arithmetic = exec.arithmetic;
const install = exec.install;
const exprError = errors.exprError;
const arithFailed = errors.arithFailed;

/// How many loops are currently executing. `break N`/`continue N` count from
/// the innermost one.
pub var loop_depth: u32 = 0;
/// Enclosing loops a pending `break`/`continue` still has to reach.
pub var break_level: u32 = 0;
pub var continue_level: u32 = 0;

// --- statements -------------------------------------------------------------

/// What the loop boundary should do with a pending `break`/`continue`.
const LoopControl = enum {
    none,
    /// The innermost loop handles it.
    here,
    /// The count reaches further out: stop this loop and pass it upward.
    outer,
};

fn takeBreak(sh: *Shell) LoopControl {
    if (!sh.break_pending and break_level == 0) return .none;
    sh.break_pending = false;
    if (break_level > 1) {
        break_level -= 1;
        sh.break_pending = true;
        return .outer;
    }
    break_level = 0;
    return .here;
}

fn takeContinue(sh: *Shell) LoopControl {
    if (!sh.continue_pending and continue_level == 0) return .none;
    sh.continue_pending = false;
    if (continue_level > 1) {
        continue_level -= 1;
        sh.continue_pending = true;
        return .outer;
    }
    continue_level = 0;
    return .here;
}

/// What a loop does after its body ran once.
const AfterBody = enum { next, stop, leave };

/// Applies a pending `break`/`continue` and the stop conditions. `.leave`
/// means a count reaches an outer loop, which must stop too.
fn afterBody(sh: *Shell) AfterBody {
    const brk = takeBreak(sh);
    if (brk == .here) return .stop;
    if (brk == .outer) return .leave;
    const next = takeContinue(sh);
    if (next == .here) return .next;
    if (next == .outer) return .leave;
    if (stopRequested(sh)) return .stop;
    return .next;
}

/// A per-iteration arena installed as the shell's scratch allocator while a
/// loop runs, so long loops do not grow the line arena.
const LoopScope = struct {
    arena: std.heap.ArenaAllocator,
    saved: ?std.mem.Allocator,

    fn enter(sh: *Shell) LoopScope {
        loop_depth += 1;
        return .{ .arena = std.heap.ArenaAllocator.init(sh.gpa), .saved = sh.scratch_override };
    }

    fn install(self: *LoopScope, sh: *Shell) void {
        sh.scratch_override = self.arena.allocator();
    }

    fn nextIteration(self: *LoopScope) void {
        _ = self.arena.reset(.retain_capacity);
    }

    fn leave(self: *LoopScope, sh: *Shell) void {
        sh.scratch_override = self.saved;
        self.arena.deinit();
        loop_depth -= 1;
    }
};

/// Expands a `for`/`select` word list in the enclosing arena, so the items
/// survive the per-iteration resets.
fn expandItems(sh: *Shell, words: []const ast.Word) Error![]const []const u8 {
    const outer = sh.scratch();
    var items: std.ArrayList([]const u8) = .empty;
    for (words) |word| try expand_mod.expandWord(sh, outer, word, &items);
    return items.items;
}

pub noinline fn runFor(sh: *Shell, loop: *const ast.For) u8 {
    // Bash's reader line becomes the `for` line while the loop runs.
    // The header's line only stands while the construct runs; what follows
    // reports its own.
    const saved_notice = sh.notice_line;
    defer sh.notice_line = saved_notice;
    if (sh.current_line != 0) sh.notice_line = sh.current_line;
    // `for f in <(ls)` keeps the substitution open for the whole loop.
    const substitutions = procsub.mark();
    defer procsub.release(substitutions);
    const items = expandItems(sh, loop.items) catch |err| return exprError(sh, err);
    var scope = LoopScope.enter(sh);
    defer scope.leave(sh);
    scope.install(sh);

    // `set -x` shows `for NAME in WORDS`, as written, before each iteration,
    // as Bash does. Iterations reset the scratch arena, so this lives outside.
    const trace: []const u8 = if (sh.options.xtrace) blk: {
        const words = std.mem.join(sh.gpa, " ", loop.items) catch return 1;
        defer sh.gpa.free(words);
        break :blk std.fmt.allocPrint(sh.gpa, "for {s} in {s}", .{ loop.name, words }) catch return 1;
    } else "";
    defer if (trace.len != 0) sh.gpa.free(trace);

    var status: u8 = 0;
    for (items) |item| {
        if (sh.interrupted) break;
        scope.nextIteration();
        if (trace.len != 0) strict.traceText(sh, trace);
        sh.setVar(loop.name, .{ .string = item }) catch return 1;
        status = runStmts(sh, loop.body.stmts);
        sh.last_status = status;
        // Bash reaps finished jobs after each pass through a `for` or
        // `select` body, so an exited coprocess's variables go here.
        sh.reapCoprocs();
        switch (afterBody(sh)) {
            .next => {},
            .stop, .leave => break,
        }
    }
    return status;
}

pub noinline fn runWhile(sh: *Shell, loop: *const ast.While) u8 {
    var scope = LoopScope.enter(sh);
    defer scope.leave(sh);
    scope.install(sh);

    var status: u8 = 0;
    while (!sh.interrupted) {
        scope.nextIteration();
        const passed = switch (testCondition(sh, &loop.cond)) {
            .failed => |code| return code,
            .passed => |passed| passed,
        };
        // Bash reaps finished jobs after testing a `while` or `until`
        // condition, so an exited coprocess's variables go before the body.
        sh.reapCoprocs();
        if (afterBody(sh) != .next or passed == loop.until) break;
        status = runStmts(sh, loop.body.stmts);
        sh.last_status = status;
        switch (afterBody(sh)) {
            .next => {},
            .stop, .leave => break,
        }
    }
    return status;
}

/// `select NAME in WORDS`: prints a numbered menu on standard error, reads
/// a choice from standard input into `REPLY` and runs the body with NAME set
/// to the chosen word (empty for an invalid choice) until `break` or EOF.
pub noinline fn runSelect(sh: *Shell, loop: *const ast.For) u8 {
    // The header's line only stands while the construct runs; what follows
    // reports its own.
    const saved_notice = sh.notice_line;
    defer sh.notice_line = saved_notice;
    if (sh.current_line != 0) sh.notice_line = sh.current_line;
    const substitutions = procsub.mark();
    defer procsub.release(substitutions);
    const items = expandItems(sh, loop.items) catch |err| return exprError(sh, err);
    // An empty list means no menu and no prompt: the loop does not run, as
    // in Bash (`select x; do ...; done` with no positional parameters).
    if (items.len == 0) return 0;
    var scope = LoopScope.enter(sh);
    defer scope.leave(sh);
    scope.install(sh);

    var status: u8 = 0;
    var show_menu = true;
    while (!sh.interrupted) {
        scope.nextIteration();
        const arena = sh.scratch();
        if (show_menu) printMenu(sh, arena, items);
        show_menu = false;
        const prompt = if (sh.getVar("PS3")) |v| (v.renderAlloc(arena) catch "#? ") else sh.getEnv("PS3") orelse "#? ";
        sys.writeStr(sh.default_err, prompt);

        const line = readLine(sh, arena) orelse {
            sys.writeStr(sh.default_err, "\n");
            status = 1;
            break;
        };
        // An empty answer shows the menu again.
        if (line.len == 0) {
            show_menu = true;
            continue;
        }
        sh.setVar("REPLY", .{ .string = line }) catch return 1;
        const trimmed = std.mem.trim(u8, line, " \t");
        const choice = std.fmt.parseInt(usize, trimmed, 10) catch 0;
        const picked = if (choice >= 1 and choice <= items.len) items[choice - 1] else "";
        sh.setVar(loop.name, .{ .string = picked }) catch return 1;
        status = runStmts(sh, loop.body.stmts);
        sh.last_status = status;
        // Bash reaps finished jobs after each pass through a `for` or
        // `select` body, so an exited coprocess's variables go here.
        sh.reapCoprocs();
        switch (afterBody(sh)) {
            .next => {},
            .stop, .leave => break,
        }
    }
    return status;
}

fn printMenu(sh: *Shell, arena: std.mem.Allocator, items: []const []const u8) void {
    // Numbers are right-aligned to the widest one, like bash.
    const width = digitCount(items.len);
    var out: std.ArrayList(u8) = .empty;
    for (items, 1..) |item, index| {
        out.appendNTimes(arena, ' ', width - digitCount(index)) catch return;
        out.print(arena, "{d}) {s}\n", .{ index, item }) catch return;
    }
    sys.writeStr(sh.default_err, out.items);
}

fn digitCount(n: usize) usize {
    var count: usize = 1;
    var rest = n;
    while (rest >= 10) : (rest /= 10) count += 1;
    return count;
}

/// One line from the shell's standard input without its newline, or null at
/// end of input. Like Bash's `select`, a last line with no newline is end of
/// input, not a choice.
fn readLine(sh: *Shell, arena: std.mem.Allocator) ?[]const u8 {
    var line: std.ArrayList(u8) = .empty;
    while (sys.readByte(sh.default_in)) |c| {
        if (c == '\n') return line.items;
        line.append(arena, c) catch return null;
    }
    return null;
}

pub noinline fn runArithFor(sh: *Shell, loop: *const ast.ArithFor) u8 {
    if (!isBlank(loop.init)) _ = arithmetic(sh, loop.init) catch |err| return arithFailed(sh, "((", err);
    var scope = LoopScope.enter(sh);
    defer scope.leave(sh);
    scope.install(sh);

    var status: u8 = 0;
    while (!sh.interrupted) {
        scope.nextIteration();
        if (!isBlank(loop.cond)) {
            const n = arithmetic(sh, loop.cond) catch |err| return arithFailed(sh, "((", err);
            if (n == 0) break;
        }
        // As in Bash, an arithmetic `for` reaps finished jobs after its test.
        sh.reapCoprocs();
        status = runStmts(sh, loop.body.stmts);
        sh.last_status = status;
        switch (afterBody(sh)) {
            .next => {},
            .stop, .leave => break,
        }
        if (!isBlank(loop.step)) _ = arithmetic(sh, loop.step) catch |err| return arithFailed(sh, "((", err);
    }
    return status;
}

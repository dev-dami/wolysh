//! Commands that run in the shell's own process: groups, reused subshells,
//! functions and builtins, with their redirections in place.

const std = @import("std");
const ast = @import("../../lang/ast.zig");
const shellmod = @import("../../shell/shell.zig");
const sys = @import("../../base/sys.zig");
const command = @import("../command.zig");
const redirect = @import("../redirect.zig");
const strict = @import("../../shell/strict.zig");
const pipeline = @import("../pipeline.zig");

const Shell = shellmod.Shell;
const Error = pipeline.Error;
const Runtime = pipeline.Runtime;

/// The shell with a command's redirections in place of its own descriptors,
/// for a command that runs in this process.
const Redirected = struct {
    sh: *Shell,
    high: redirect.Saved,
    own: redirect.Fds,

    fn enter(sh: *Shell, arena: std.mem.Allocator, prepared: *const redirect.Prepared) Error!Redirected {
        const high = try prepared.enter(arena);
        const own: redirect.Fds = .{ .in = sh.default_in, .out = sh.default_out, .err = sh.default_err };
        sh.default_in = prepared.fds.in;
        sh.default_out = prepared.fds.out;
        sh.default_err = prepared.fds.err;
        return .{ .sh = sh, .high = high, .own = own };
    }

    fn leave(self: Redirected) void {
        self.sh.default_in = self.own.in;
        self.sh.default_out = self.own.out;
        self.sh.default_err = self.own.err;
        self.high.restore();
    }
};

/// Runs a `{ ...; }` group or compound command in this shell.
pub fn runGroup(sh: *Shell, arena: std.mem.Allocator, cmd: *const ast.Command, prepared: *const redirect.Prepared, runtime: *const Runtime) u8 {
    const redirected = Redirected.enter(sh, arena, prepared) catch |err| return runtime.expression_error(sh, err);
    defer redirected.leave();
    // A compound command's input redirection (`{ cat & wait; } <file`)
    // stays with its asynchronous commands, as Bash's `stdin_redir`.
    const stdin_was_redirected = sh.stdin_redirected;
    sh.stdin_redirected = sh.stdinRedirected(prepared.redirects);
    defer sh.stdin_redirected = stdin_was_redirected;
    if (cmd.compound) |compound| return runtime.run_compound(sh, compound);
    return runtime.run_statements(sh, cmd.group.?);
}

/// The last command of a subshell is a subshell too: Bash runs it in the same
/// process, so one process is killed and the notice shows the whole text,
/// `( ( cmd ) )`. Only when the inner subshell needs no boundary of its own:
/// an EXIT, ERR, DEBUG or RETURN trap the enclosing subshell set would be
/// replaced by the inner one's, where Bash runs both.
pub fn mayReuseSubshell(sh: *Shell) bool {
    return sh.exec_candidate and sh.subshell_process and !sh.hasScopedTraps();
}

pub fn reuseSubshell(sh: *Shell, statements: []const ast.Stmt, runtime: *const Runtime) u8 {
    sh.subshell_exec = true;
    // As a forked subshell starts: the logical depth goes up and the parent's
    // jobs are gone (`( sleep 1 & ( jobs ) )`).
    strict.enterSubshell(sh);
    sh.jobs.forgetAll();
    sh.coproc_list.clearRetainingCapacity();
    return runtime.run_statements(sh, statements);
}

/// Runs a function or builtin in this shell, autoloading the function first
/// when need be. Null when `argv` names a program, which needs a process.
pub fn runWithoutFork(
    sh: *Shell,
    arena: std.mem.Allocator,
    argv: []const []const u8,
    prepared: *const redirect.Prepared,
    runtime: *const Runtime,
) ?u8 {
    const name = argv[0];
    var target = command.resolve(sh, name);
    if (target == null) if (command.autoloadPath(sh, name)) |path| {
        if (autoload(sh, arena, name, path, prepared, runtime)) |status| return status;
        target = command.resolve(sh, name);
    };
    if (target) |found| {
        const redirected = Redirected.enter(sh, arena, prepared) catch |err| return runtime.expression_error(sh, err);
        defer redirected.leave();
        return command.runTarget(sh, found, argv, &runtime.command);
    }
    return null;
}

/// Loads the function `name`; a status means the command must not run.
noinline fn autoload(sh: *Shell, arena: std.mem.Allocator, name: []const u8, path: []const u8, prepared: *const redirect.Prepared, runtime: *const Runtime) ?u8 {
    // Inside the command's own redirections, so `f >out` sends what the
    // file prints while loading to `out`, as it would the body's output.
    // They are left again before the command itself runs.
    const redirected = Redirected.enter(sh, arena, prepared) catch |err| return runtime.expression_error(sh, err);
    command.autoloadFunction(sh, name, path, runtime.command.run_source);
    redirected.leave();
    return if (sh.should_exit) sh.exit_code else null;
}

/// Whether `argv` is a bare `cat` at the prompt, which would just sit waiting
/// for typed input.
pub fn isIdleCat(sh: *Shell, argv: []const []const u8, input: i32) bool {
    return sh.interactive and std.mem.eql(u8, argv[0], "cat") and command.resolve(sh, "cat") == null and
        catHasNothingToRead(argv[1..]) and sys.isTty(input);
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

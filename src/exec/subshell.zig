const std = @import("std");
const linux = @import("../base/os.zig").linux;
const ast = @import("../lang/ast.zig");
const proc = @import("../base/proc.zig");
const shellmod = @import("../shell/shell.zig");

const assign = @import("assign.zig");
const strict = @import("../shell/strict.zig");

const Shell = shellmod.Shell;

pub const RunStatements = *const fn (*Shell, []const ast.Stmt) u8;

const Payload = struct {
    sh: *Shell,
    scope: assign.State,
    statements: []ast.Stmt,
    run_statements: RunStatements,
    /// The subshell's standard input is not the shell's own (see
    /// `Shell.stdin_redirected`).
    stdin_redirected: bool,
    /// Set for a stage that runs nothing and just exits with this status.
    status: ?u8 = null,
};

fn child(ctx_ptr: *anyopaque) noreturn {
    const payload: *Payload = @ptrCast(@alignCast(ctx_ptr));
    const sh = payload.sh;
    sh.default_in = 0;
    sh.stdin_redirected = payload.stdin_redirected;
    sh.default_out = 1;
    sh.default_err = 2;
    sh.job_control = false;
    sh.tty_fd = -1;
    sh.should_exit = false;
    sh.quiet_notices = false;
    sh.subshell_exec = true;
    sh.subshell_process = true;
    sh.return_pending = false;
    sh.break_pending = false;
    sh.continue_pending = false;
    // `( jobs )`, `{ jobs; } | cat` and `$( (jobs) )` list nothing in
    // Bash: a subshell starts without the parent's jobs. A lone builtin in
    // a pipeline (`jobs | cat`) or `$(jobs)` still sees them, as in Bash.
    sh.jobs.forgetAll();
    // Its coprocesses' variables stay, but no longer follow the jobs.
    sh.coproc_list.clearRetainingCapacity();
    strict.enterSubshell(sh);
    payload.scope.apply() catch linux.exit(1);
    strict.exitChild(sh, payload.status orelse payload.run_statements(sh, payload.statements));
}

pub fn makeStage(
    sh: *Shell,
    arena: std.mem.Allocator,
    statements: []ast.Stmt,
    redirects: []const proc.Redirection,
    scope: assign.State,
    run_statements: RunStatements,
) !proc.Stage {
    const payload = try arena.create(Payload);
    payload.* = .{ .sh = sh, .scope = scope, .statements = statements, .run_statements = run_statements, .stdin_redirected = sh.stdinRedirected(redirects) };
    return .{
        .child_fn = child,
        .child_ctx = payload,
        .stdio = .{ .in = sh.default_in, .out = sh.default_out, .err = sh.default_err },
        .redirects = redirects,
    };
}

/// A stage with no command (`x=$(exit 3) | cat`, or one whose redirection
/// failed), which exits with `status`, as the same stage does in Bash.
pub fn makeStatusStage(
    sh: *Shell,
    arena: std.mem.Allocator,
    status: u8,
    redirects: []const proc.Redirection,
    scope: assign.State,
    run_statements: RunStatements,
) !proc.Stage {
    const stage = try makeStage(sh, arena, &.{}, redirects, scope, run_statements);
    const payload: *Payload = @ptrCast(@alignCast(stage.child_ctx.?));
    payload.status = status;
    return stage;
}

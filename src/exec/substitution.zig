const std = @import("std");
const linux = @import("../base/os.zig").linux;
const ast = @import("../lang/ast.zig");
const builtins = @import("builtin.zig");
const expand = @import("../shell/expand.zig");
const proc = @import("../base/proc.zig");
const pure = @import("pure.zig");
const shellmod = @import("../shell/shell.zig");
const sys = @import("../base/sys.zig");
const strict = @import("../shell/strict.zig");

const Shell = shellmod.Shell;
pub const RunSource = *const fn (*Shell, []const u8) u8;

const Payload = struct {
    sh: *Shell,
    src: []const u8,
    run_source: RunSource,
};

fn child(ctx_ptr: *anyopaque) noreturn {
    const payload: *Payload = @ptrCast(@alignCast(ctx_ptr));
    const sh = payload.sh;
    sh.default_in = 0;
    sh.default_out = 1;
    sh.default_err = 2;
    sh.job_control = false;
    sh.tty_fd = -1;
    sh.should_exit = false;
    sh.quiet_notices = true;
    strict.enterSubstitution(sh);
    strict.exitChild(sh, payload.run_source(sh, payload.src));
}

pub fn run(
    sh: *Shell,
    src: []const u8,
    arena: std.mem.Allocator,
    run_source: RunSource,
) anyerror![]const u8 {
    const out = if (pure.statements(sh, arena, src)) |stmts| blk: {
        sh.collectExits();
        break :blk try runInShell(sh, stmts, arena, run_source);
    } else try runForked(sh, src, arena, run_source);
    // Bash cleans up the jobs it has reported after waiting for a child, so
    // a script's `wait %1; x=$(...); wait %1` no longer finds the job.
    if (!sh.interactive) sh.jobs.sweep(sh.gpa);
    sh.substitutions +%= 1;
    return out;
}

/// Runs a body `pure.statements` accepted, leaving its status in `$?`. The
/// builtins are called directly: running the statements as the shell's own
/// would set `PIPESTATUS` and `BASH_COMMAND` and fire its traps.
fn runInShell(sh: *Shell, stmts: []const ast.Stmt, arena: std.mem.Allocator, run_source: RunSource) ![]const u8 {
    var out = sys.StringBuilder.init(arena);
    const outer = sys.capture;
    sys.capture = &out;
    defer sys.capture = outer;

    var status: u8 = 0;
    for (stmts) |stmt| {
        status = try runPure(sh, stmt.pipeline.commands[0], arena, run_source);
        for (stmt.pipeline.links) |link| {
            if ((status == 0) != (link.op == .and_)) continue;
            status = try runPure(sh, link.pipeline.commands[0], arena, run_source);
        }
    }
    return out.items();
}

fn runPure(sh: *Shell, cmd: ast.Command, arena: std.mem.Allocator, run_source: RunSource) !u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    try expand.expandCommand(sh, arena, cmd.words, &argv);
    sh.last_status = builtins.lookup(argv.items[0]).?.run(.{
        .sh = sh,
        .argv = argv.items,
        .stdin = sh.default_in,
        .stdout = sys.capture_fd,
        .stderr = sh.default_err,
        .run_source = run_source,
    });
    return sh.last_status;
}

fn runForked(sh: *Shell, src: []const u8, arena: std.mem.Allocator, run_source: RunSource) ![]const u8 {
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;

    const payload = try arena.create(Payload);
    payload.* = .{ .sh = sh, .src = src, .run_source = run_source };

    const stage = proc.Stage{
        .child_fn = child,
        .child_ctx = payload,
        .stdio = .{ .in = sh.default_in, .out = fds[1], .err = sh.default_err },
    };

    sh.collectExits();
    const launched = proc.launch(arena, &.{stage}, .{ .new_group = false }) catch |err| {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return err;
    };
    _ = linux.close(fds[1]);

    const out = readOutput(arena, fds[0]);
    _ = linux.close(fds[0]);

    if (proc.waitPid(launched.pids[0], 0)) |st| sh.last_status = st.exitCode();
    return out;
}

/// Reads a whole pipe-full at a time. Not inlined: a nested substitution runs
/// in a child forked from inside `run`, whose stack would otherwise carry one
/// of these buffers per level.
noinline fn readOutput(arena: std.mem.Allocator, fd: i32) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var buf: [64 * 1024]u8 = undefined;
    while (true) {
        const n = sys.readSome(fd, &buf) orelse break;
        if (n == 0) break;
        try out.appendSlice(arena, buf[0..n]);
    }
    return out.toOwnedSlice(arena);
}

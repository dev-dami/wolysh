//! `exit` and `exec`.

const std = @import("std");
const os = @import("../base/os.zig");
const proc = @import("../base/proc.zig");
const strict = @import("../shell/strict.zig");
const workspace = @import("../context/workspace.zig");
const builtins = @import("../exec/builtin.zig");
const testShell = @import("../testing.zig").shell;

const linux = os.linux;
const Ctx = builtins.Ctx;
const testing = std.testing;

// --- exit ------------------------------------------------------------------

pub fn builtinExit(ctx: Ctx) u8 {
    if (!strict.confirmExit(ctx.sh)) return 1;
    var args = ctx.argv[1..];
    if (args.len != 0 and std.mem.eql(u8, args[0], "--")) args = args[1..];
    var code = strict.exitTrapStatus() orelse ctx.sh.last_status;
    if (args.len != 0) {
        code = exitStatus(args[0]) orelse blk: {
            ctx.errFmt("wsh: exit: {s}: numeric argument required\n", .{args[0]});
            break :blk 2;
        };
        if (args.len > 1) ctx.err("wsh: exit: too many arguments\n");
    }
    ctx.sh.exit_code = code;
    ctx.sh.should_exit = true;
    return code;
}

/// `exit N` keeps the low eight bits, so `exit 256` is 0 and `exit -1` is 255.
fn exitStatus(text: []const u8) ?u8 {
    var digits = std.mem.trim(u8, text, " \t\n");
    var negative = false;
    if (digits.len != 0 and (digits[0] == '-' or digits[0] == '+')) {
        negative = digits[0] == '-';
        digits = digits[1..];
    }
    if (digits.len == 0) return null;
    var n: i64 = 0;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
        n = std.math.mul(i64, n, 10) catch return null;
        n = std.math.add(i64, n, c - '0') catch return null;
    }
    if (negative) n = -n;
    return @intCast(@mod(n, 256));
}

// --- exec -------------------------------------------------------------------

pub fn builtinExec(ctx: Ctx) u8 {
    // The executor has already made the redirections permanent; without a
    // command that is all `exec` does.
    var first: usize = 1;
    if (ctx.arg(1)) |option| {
        if (std.mem.eql(u8, option, "--")) {
            first = 2;
        } else if (option.len > 1 and option[0] == '-') {
            ctx.errFmt("wsh: exec: {s}: unsupported option\n", .{option});
            return 2;
        }
    }
    if (ctx.argv.len <= first) return 0;
    const command_argv = ctx.argv[first..];

    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const name = command_argv[0];
    const resolved = (proc.locate(arena, name, ctx.sh.pathEnv()) catch null) orelse {
        ctx.errFmt("wsh: exec: {s}: not found\n", .{name});
        return markExecFailure(ctx, 127);
    };
    const path = arena.dupeZ(u8, resolved) catch return 127;
    const argv = proc.buildArgv(arena, command_argv) catch return 127;
    const envp = ctx.sh.buildEnvp(arena) catch return 127;

    // Inside a redirected group or function the standard descriptors live
    // elsewhere; the new program must find them on 0, 1 and 2.
    const standard = [3]i32{ ctx.stdin, ctx.stdout, ctx.stderr };
    for (standard, 0..) |fd, target| {
        if (fd != target) _ = linux.dup3(fd, @intCast(target), 0);
    }

    // A `zig build` run Tab started would outlive the shell it belongs to,
    // unseen by the new program: end it first.
    workspace.stopSteps(ctx.sh.gpa);
    // Children get the default dispositions back; exec does not fork.
    proc.resetSignals();
    proc.ignoreTrappedChld();
    const err = linux.errno(linux.execve(path.ptr, argv, envp));
    // The script runner below, or this shell if it carries on, must read
    // its children's statuses.
    proc.unignoreTrappedChld();

    if (err == .NOEXEC) {
        const shell = ctx.sh.shellExecutable();
        const script_argv = arena.alloc([]const u8, command_argv.len + 1) catch return 127;
        script_argv[0] = shell;
        script_argv[1] = resolved;
        for (command_argv[1..], 0..) |argument, index| script_argv[index + 2] = argument;
        const shell_argv = proc.buildArgv(arena, script_argv) catch return 127;
        const shell_z = arena.dupeZ(u8, shell) catch return 127;
        _ = linux.execve(shell_z.ptr, shell_argv, envp);
    }

    // Still here: an interactive shell carries on with its own dispositions.
    if (ctx.sh.interactive) proc.shellSignals(&ctx.sh.interrupted);
    const buf = arena.alloc(u8, path.len + 512) catch return 127;
    const failure = proc.describeExecFailure(buf, path, err);
    ctx.err(failure.text);
    return markExecFailure(ctx, failure.status);
}

/// A failed `exec` is fatal to a non-interactive shell, as POSIX requires.
fn markExecFailure(ctx: Ctx, status: u8) u8 {
    if (!ctx.sh.interactive) {
        ctx.sh.should_exit = true;
        ctx.sh.exit_code = status;
    }
    return status;
}

test "exit keeps the low eight bits and rejects non-numbers" {
    try testing.expectEqual(@as(?u8, 0), exitStatus("256"));
    try testing.expectEqual(@as(?u8, 255), exitStatus("-1"));
    try testing.expectEqual(@as(?u8, 3), exitStatus(" 3 "));
    try testing.expectEqual(@as(?u8, 4), exitStatus("+4"));
    try testing.expectEqual(@as(?u8, null), exitStatus("abc"));
    try testing.expectEqual(@as(?u8, null), exitStatus("-"));
    try testing.expectEqual(@as(?u8, null), exitStatus("99999999999999999999"));

    var sh = try testShell();
    defer sh.deinit();
    const argv = [_][]const u8{ "exit", "nope" };
    try testing.expectEqual(@as(u8, 2), builtinExit(Ctx{ .sh = &sh, .argv = &argv, .stderr = -1 }));
    try testing.expect(sh.should_exit);
    try testing.expectEqual(@as(u8, 2), sh.exit_code);
}

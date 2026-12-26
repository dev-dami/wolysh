//! `coproc`: a command with pipes to and from the shell.

const std = @import("std");
const linux = @import("../../base/os.zig").linux;
const ast = @import("../../lang/ast.zig");
const expand_mod = @import("../../shell/expand.zig");
const proc = @import("../../base/proc.zig");
const shellmod = @import("../../shell/shell.zig");
const sys = @import("../../base/sys.zig");
const value = @import("../../base/value.zig");
const redirect = @import("../redirect.zig");
const subshell = @import("../subshell.zig");
const assign = @import("../assign.zig");
const strict = @import("../../shell/strict.zig");
const cmdtext = @import("../../lang/cmdtext.zig");
const pipeline = @import("../pipeline.zig");
const background_mod = @import("background.zig");

const pipelineText = cmdtext.pipelineText;
const Shell = shellmod.Shell;

const Runtime = pipeline.Runtime;
const stageBody = pipeline.stageBody;
const makeStage = pipeline.makeStage;
const trackLaunch = background_mod.trackLaunch;

/// Remembers the `{name}` descriptors of a forked stage for the pipeline to
/// release. A prefix assignment on the same stage has shadowed the variable
/// by then, and its restore runs before the release does: the value to give
/// back is the one from before the assignment.
pub fn keepNamed(arena: std.mem.Allocator, list: *std.ArrayList(redirect.Named), scope: assign.State, items: []const redirect.Named) std.mem.Allocator.Error!void {
    try list.ensureUnusedCapacity(arena, items.len);
    for (items) |item| {
        var entry = item;
        if (scope.shadowed(item.name)) |original| entry.previous = original;
        list.appendAssumeCapacity(entry);
    }
}

/// `coproc [NAME] command`: starts the command in the background with a pipe
/// to its input and another from its output. The shell's ends are left in
/// `NAME[1]` (to write to it) and `NAME[0]` (to read from it), and the
/// process id in `NAME_PID`.
pub noinline fn runCoproc(
    sh: *Shell,
    arena: std.mem.Allocator,
    cmd: *const ast.Command,
    name: []const u8,
    opened: *std.ArrayList(i32),
    runtime: *const Runtime,
) u8 {
    var inner = cmd.*;
    inner.coproc = null;

    var to_child: [2]i32 = undefined;
    var from_child: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&to_child, .{ .CLOEXEC = true })) != .SUCCESS) return 1;
    if (linux.errno(linux.pipe2(&from_child, .{ .CLOEXEC = true })) != .SUCCESS) {
        sys.closeFd(to_child[0]);
        sys.closeFd(to_child[1]);
        return 1;
    }

    const status = launchCoproc(sh, arena, &inner, name, to_child, from_child, opened, runtime);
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
    cmd: *const ast.Command,
    name: []const u8,
    to_child: [2]i32,
    from_child: [2]i32,
    opened: *std.ArrayList(i32),
    runtime: *const Runtime,
) u8 {
    const scope = assign.enter(sh, arena, cmd.assigns) catch |err| return runtime.expression_error(sh, err);
    defer scope.restore();
    const prepared = redirect.apply(sh, arena, cmd.redirects, opened, .stage) catch |err| return runtime.expression_error(sh, err);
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

    const text = jobText(arena, cmd, name);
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

    return bindCoproc(sh, name, pid, from_child[0], to_child[1]);
}

/// Bash's job text is `coproc NAME cmd`, the command as written.
fn jobText(arena: std.mem.Allocator, cmd: *const ast.Command, name: []const u8) []const u8 {
    const cmd_text = pipelineText(arena, cmd[0..1], .{}) catch return "coproc";
    return std.fmt.allocPrint(arena, "coproc {s} {s}", .{ name, cmd_text }) catch "coproc";
}

/// Sets `NAME` and `NAME_PID` and records the coprocess.
fn bindCoproc(sh: *Shell, name: []const u8, pid: i32, read_fd: i32, write_fd: i32) u8 {
    // The shell reads what the child writes (`NAME[0]`) and writes what the
    // child reads (`NAME[1]`).
    var pid_name_buf: [256]u8 = undefined;
    const pid_name = std.fmt.bufPrint(&pid_name_buf, "{s}_PID", .{name}) catch return 1;
    closeCoprocDescriptors(sh, name, pid_name);
    // These two are named by the script (`>&${NAME[1]}`), and redirections
    // only accept descriptors that are not close-on-exec.
    for ([_]i32{ read_fd, write_fd }) |fd| _ = linux.fcntl(fd, linux.F.SETFD, 0);
    const fds = [_]value.Value{ .{ .int = read_fd }, .{ .int = write_fd } };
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

//! The table of builtins, and the small ones. `exec/builtin.zig` says what a
//! builtin is and finds one by name.

const std = @import("std");
const os = @import("../base/os.zig");
const sys = @import("../base/sys.zig");
const autoload = @import("../shell/autoload.zig");
const proc = @import("../base/proc.zig");
const jobs = @import("../shell/jobs.zig");
const parallel = @import("../exec/parallel.zig");
const agent = @import("agent.zig");
const declare_builtin = @import("declare.zig");
const cd = @import("cd.zig");
const history_builtin = @import("history.zig");
const import_env = @import("import_env.zig");
const complete_builtin = @import("complete.zig");
const printf_builtin = @import("printf.zig");
const read_builtin = @import("read.zig");
const describe_builtin = @import("describe.zig");
const funcsave_builtin = @import("funcsave.zig");
const jobctl_builtin = @import("jobctl.zig");
const getopts_builtin = @import("getopts.zig");
const help_builtin = @import("help.zig");
const process_builtin = @import("process.zig");
const dirstack_builtin = @import("dirstack.zig");
const abbr_builtin = @import("abbr.zig");
const exports_builtin = @import("exports.zig");
const universal_builtin = @import("universal.zig");
const test_builtin = @import("test.zig");
const strict = @import("../shell/strict.zig");
const arith = @import("../shell/arith.zig");
const set_builtin = @import("set.zig");
const trap_builtin = @import("trap.zig");
const shopt = @import("shopt.zig");
const enable_builtin = @import("enable.zig");
const caller_builtin = @import("caller.zig");
const fc_builtin = @import("fc.zig");
const bind_builtin = @import("bind.zig");
const out_builtin = @import("out.zig");
const ports_builtin = @import("ports.zig");
const workspace_builtin = @import("workspace.zig");
const builtins = @import("../exec/builtin.zig");
const testShell = @import("../testing.zig").shell;
const echo = @import("echo.zig");
const names_mod = @import("names.zig");
const job_wait = @import("job_wait.zig");
const kill = @import("kill.zig");
const control = @import("control.zig");

const linux = os.linux;
const Ctx = builtins.Ctx;
const testing = std.testing;

const builtinEcho = echo.builtinEcho;
const builtinPrint = echo.builtinPrint;
const builtinUnset = names_mod.builtinUnset;
const builtinAlias = names_mod.builtinAlias;
const builtinUnalias = names_mod.builtinUnalias;
const builtinFg = job_wait.builtinFg;
const builtinBg = job_wait.builtinBg;
const builtinWait = job_wait.builtinWait;
const builtinKill = kill.builtinKill;
const builtinExit = control.builtinExit;
const builtinExec = control.builtinExec;

// --- output ----------------------------------------------------------------

fn builtinClear(ctx: Ctx) u8 {
    ctx.out("\x1b[2J\x1b[H");
    return 0;
}

fn builtinNoop(_: Ctx) u8 {
    return 0;
}

fn builtinTrue(_: Ctx) u8 {
    return 0;
}

fn builtinFalse(_: Ctx) u8 {
    return 1;
}

/// Bash's `let expr...`: each argument is an arithmetic expression, and the
/// status is 0 when the last one is non-zero. (`let NAME = value` with spaces
/// is wsh's own binding statement and never reaches here.)
fn builtinLet(ctx: Ctx) u8 {
    if (ctx.argv.len < 2) {
        ctx.err("wsh: let: expression expected\n");
        return 1;
    }
    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var last: i64 = 0;
    for (ctx.argv[1..]) |expr| {
        if (ctx.sh.options.xtrace) strict.traceText(ctx.sh, std.fmt.allocPrint(arena, "let {s}", .{expr}) catch expr);
        last = arith.evaluateExpanded(ctx.sh, arena, expr) catch |err| switch (err) {
            error.InvalidArithmetic, error.DivisionByZero => {
                ctx.errFmt("wsh: let: {s}\n", .{arith.takeErrorMessage() orelse "arithmetic syntax error"});
                return 1;
            },
            else => {
                ctx.err("wsh: let: evaluation failed\n");
                return 1;
            },
        };
    }
    return if (last != 0) 0 else 1;
}

// --- environment and variables ---------------------------------------------

fn builtinLocal(ctx: Ctx) u8 {
    return declare_builtin.local(ctx);
}

// --- lookup helpers --------------------------------------------------------

fn builtinWhich(ctx: Ctx) u8 {
    if (ctx.argv.len < 2) {
        ctx.err("wsh: which: expected a command name\n");
        return 1;
    }
    var status: u8 = 0;
    for (ctx.argv[1..]) |name| {
        if (builtins.lookup(name)) |b| {
            ctx.outFmt("{s}: shell builtin\n", .{name});
            _ = b;
            continue;
        }
        if (ctx.sh.getFunc(name) != null) {
            ctx.outFmt("{s}: shell function\n", .{name});
            continue;
        }
        if (ctx.sh.getAlias(name)) |text| {
            ctx.outFmt("{s}: aliased to {s}\n", .{ name, text });
            continue;
        }
        var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        if (autoload.find(ctx.sh, arena, name)) |path| {
            ctx.outFmt("{s}: shell function autoloaded from {s}\n", .{ name, path });
            continue;
        }
        const resolved = proc.resolve(arena, name, ctx.sh.pathEnv()) catch null;
        if (resolved) |path| {
            ctx.outFmt("{s}\n", .{path});
        } else {
            ctx.errFmt("wsh: which: {s}: not found\n", .{name});
            status = 1;
        }
    }
    return status;
}

fn builtinBuiltin(ctx: Ctx) u8 {
    if (ctx.argv.len < 2) {
        ctx.err("wsh: builtin: expected a builtin name\n");
        return 1;
    }
    const b = builtins.lookup(ctx.argv[1]) orelse {
        ctx.errFmt("wsh: builtin: {s}: not a shell builtin\n", .{ctx.argv[1]});
        return 1;
    };
    const inner = Ctx{
        .sh = ctx.sh,
        .argv = ctx.argv[1..],
        .stdin = ctx.stdin,
        .stdout = ctx.stdout,
        .stderr = ctx.stderr,
        .run_source = ctx.run_source,
    };
    return b.run(inner);
}

fn builtinAgent(ctx: Ctx) u8 {
    return agent.builtin(ctx.sh, ctx.argv, .{ ctx.stdin, ctx.stdout, ctx.stderr }, ctx.run_source);
}

fn builtinParallel(ctx: Ctx) u8 {
    const run_source = ctx.run_source orelse {
        ctx.err("wsh: parallel: executor unavailable\n");
        return 1;
    };
    return parallel.run(ctx.sh, ctx.argv, run_source);
}

// --- positional parameters --------------------------------------------------

fn builtinShift(ctx: Ctx) u8 {
    var count: usize = 1;
    if (ctx.arg(1)) |text| {
        count = std.fmt.parseInt(usize, text, 10) catch {
            ctx.errFmt("wsh: shift: {s}: numeric argument required\n", .{text});
            return 1;
        };
    }
    if (count > ctx.sh.positional.len) {
        // Bash fails quietly unless `shopt -s shift_verbose`.
        if (ctx.sh.options.shift_verbose) ctx.errFmt("wsh: shift: {d}: shift count out of range\n", .{count});
        return 1;
    }
    ctx.sh.positional = ctx.sh.positional[count..];
    return 0;
}

// --- exec -------------------------------------------------------------------

/// Hands the table to the executor. `main` calls this before anything else.
pub fn install() void {
    builtins.install(&table, indexOf);
}

fn indexOf(name: []const u8) ?usize {
    const index = index_by_name.get(name) orelse return null;
    return index;
}

/// Every command looks its name up here, so it is not a scan of the table. It
/// holds positions because `enable -n` changes the entries at run time.
const index_by_name = blk: {
    @setEvalBranchQuota(20_000);
    var entries: [definitions.len]struct { []const u8, u8 } = undefined;
    for (&entries, definitions, 0..) |*entry, definition, index| entry.* = .{ definition.name, index };
    break :blk std.StaticStringMap(u8).initComptime(entries);
};

var table = definitions;

const definitions = [_]builtins.Builtin{
    .{ .name = ":", .summary = "do nothing successfully", .run = builtinNoop },
    .{ .name = "cd", .summary = "change the working directory", .run = cd.builtinCd },
    .{ .name = "pwd", .summary = "print the working directory", .run = cd.builtinPwd },
    .{ .name = "pushd", .summary = "push a directory onto the stack", .run = dirstack_builtin.pushd },
    .{ .name = "popd", .summary = "pop a directory off the stack", .run = dirstack_builtin.popd },
    .{ .name = "dirs", .summary = "print the directory stack", .run = dirstack_builtin.dirs },
    .{ .name = "echo", .summary = "print arguments", .run = builtinEcho },
    .{ .name = "print", .summary = "print arguments", .run = builtinPrint },
    .{ .name = "printf", .summary = "format and print arguments", .run = printf_builtin.run },
    .{ .name = "exit", .summary = "exit the shell", .run = builtinExit },
    .{ .name = "export", .summary = "set an environment variable", .run = exports_builtin.exportBuiltin },
    .{ .name = "universal", .summary = "set variables that persist and are shared between shells", .run = universal_builtin.universal },
    .{ .name = "path", .summary = "add, remove and list PATH entries", .run = universal_builtin.path },
    .{ .name = "import-env", .summary = "import the environment a bash script exports", .run = import_env.run },
    .{ .name = "unset", .summary = "remove a variable", .run = builtinUnset },
    .{ .name = "set", .summary = "set shell options and positional parameters", .run = set_builtin.run },
    .{ .name = "local", .summary = "declare a function-local variable", .run = builtinLocal },
    .{ .name = "declare", .summary = "set variable attributes and arrays", .run = declare_builtin.declare },
    .{ .name = "typeset", .summary = "set variable attributes and arrays", .run = declare_builtin.declare },
    .{ .name = "readonly", .summary = "mark variables readonly", .run = exports_builtin.readonlyBuiltin },
    .{ .name = "alias", .summary = "define or list aliases", .run = builtinAlias },
    .{ .name = "abbr", .summary = "define fish-style abbreviations expanded as you type", .run = abbr_builtin.run },
    .{ .name = "unalias", .summary = "remove an alias", .run = builtinUnalias },
    .{ .name = "funcsave", .summary = "save functions to the autoload directory", .run = funcsave_builtin.run },
    .{ .name = "jobs", .summary = "list background jobs", .run = jobctl_builtin.jobsBuiltin },
    .{ .name = "wait", .summary = "wait for background jobs", .run = builtinWait },
    .{ .name = "parallel", .summary = "run commands with bounded concurrency", .run = builtinParallel },
    .{ .name = "run", .summary = "start, follow and stop background runs", .run = builtinAgent },
    .{ .name = "session", .summary = "keep named shells between calls", .run = builtinAgent },
    .{ .name = "out", .summary = "summarize, search and check command output within a byte budget", .run = out_builtin.run },
    .{ .name = "ports", .summary = "list listening TCP sockets and the processes holding them", .run = ports_builtin.run },
    .{ .name = "workspace", .summary = "show the project around the current directory", .run = workspace_builtin.run },
    .{ .name = "fg", .summary = "bring a job to the foreground", .run = builtinFg },
    .{ .name = "bg", .summary = "resume a job in the background", .run = builtinBg },
    .{ .name = "kill", .summary = "send a signal to a process or job", .run = builtinKill },
    .{ .name = "trap", .summary = "run commands on signals and shell events", .run = trap_builtin.run },
    .{ .name = "history", .summary = "show command history", .run = history_builtin.run },
    .{ .name = "which", .summary = "locate a command", .run = builtinWhich },
    .{ .name = "type", .summary = "describe how a name would be resolved", .run = describe_builtin.typeBuiltin },
    .{ .name = "command", .summary = "run a command bypassing functions", .run = describe_builtin.commandBuiltin },
    .{ .name = "builtin", .summary = "run a shell builtin directly", .run = builtinBuiltin },
    .{ .name = "read", .summary = "read a line into variables", .run = read_builtin.read },
    .{ .name = "shift", .summary = "shift positional parameters", .run = builtinShift },
    .{ .name = "umask", .summary = "get or set the file-creation mask", .run = process_builtin.umask },
    .{ .name = "exec", .summary = "replace the shell with a command", .run = builtinExec },
    .{ .name = "shopt", .summary = "set or list bash-style shell options", .run = shopt.run },
    .{ .name = "test", .summary = "evaluate a condition", .run = test_builtin.run },
    .{ .name = "[", .summary = "evaluate a condition", .run = test_builtin.runBracket },
    .{ .name = "let", .summary = "evaluate arithmetic expressions", .run = builtinLet },
    .{ .name = "true", .summary = "return success", .run = builtinTrue },
    .{ .name = "false", .summary = "return failure", .run = builtinFalse },
    .{ .name = "clear", .summary = "clear the screen", .run = builtinClear },
    .{ .name = "complete", .summary = "define how arguments of a command complete", .run = complete_builtin.runComplete },
    .{ .name = "compgen", .summary = "print completion candidates", .run = complete_builtin.runCompgen },
    .{ .name = "compopt", .summary = "change completion options", .run = complete_builtin.runCompopt },
    .{ .name = "mapfile", .summary = "read lines into an array", .run = read_builtin.mapfile },
    .{ .name = "readarray", .summary = "read lines into an array", .run = read_builtin.mapfile },
    .{ .name = "hash", .summary = "check where commands resolve in PATH", .run = describe_builtin.hashBuiltin },
    .{ .name = "disown", .summary = "remove jobs from the job table", .run = jobctl_builtin.disownBuiltin },
    .{ .name = "getopts", .summary = "parse positional options", .run = getopts_builtin.run },
    .{ .name = "help", .summary = "describe builtins and the language", .run = help_builtin.run },
    .{ .name = "ulimit", .summary = "get or set resource limits", .run = process_builtin.ulimit },
    .{ .name = "times", .summary = "print shell and child CPU times", .run = process_builtin.times },
    .{ .name = "logout", .summary = "exit a login shell", .run = process_builtin.logout },
    .{ .name = "suspend", .summary = "suspend the shell until it is continued", .run = process_builtin.suspendBuiltin },
    .{ .name = "caller", .summary = "print the call stack of the current function", .run = caller_builtin.run },
    .{ .name = "fc", .summary = "list, edit and re-run history commands", .run = fc_builtin.run },
    .{ .name = "enable", .summary = "enable and disable builtins", .run = enable_builtin.run },
    .{ .name = "bind", .summary = "show or change line editor key bindings", .run = bind_builtin.run },
};

/// Captures a builtin's stdout through a pipe.
const Capture = struct {
    read_fd: i32,
    write_fd: i32,

    fn open() !Capture {
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
        return .{ .read_fd = fds[0], .write_fd = fds[1] };
    }

    fn finish(self: Capture, allocator: std.mem.Allocator) ![]u8 {
        _ = linux.close(self.write_fd);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = sys.readSome(self.read_fd, &buf) orelse break;
            if (n == 0) break;
            try out.appendSlice(allocator, buf[0..n]);
        }
        _ = linux.close(self.read_fd);
        return out.toOwnedSlice(allocator);
    }
};

test "echo joins its arguments" {
    var sh = try testShell();
    defer sh.deinit();

    const cap = try Capture.open();
    const argv = [_][]const u8{ "echo", "hello", "world" };
    try testing.expectEqual(@as(u8, 0), builtinEcho(Ctx{ .sh = &sh, .argv = &argv, .stdout = cap.write_fd }));
    const out = try cap.finish(testing.allocator);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("hello world\n", out);

    // A closed descriptor is a write error, as in bash.
    try testing.expectEqual(@as(u8, 1), builtinEcho(Ctx{ .sh = &sh, .argv = &argv, .stdout = -1, .stderr = -1 }));
}

test "echo bundles flags and expands escapes" {
    var sh = try testShell();
    defer sh.deinit();

    {
        const cap = try Capture.open();
        const argv = [_][]const u8{ "echo", "-ne", "a\\tb" };
        const ctx = Ctx{ .sh = &sh, .argv = &argv, .stdout = cap.write_fd };
        try testing.expectEqual(@as(u8, 0), builtinEcho(ctx));
        const out = try cap.finish(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("a\tb", out);
    }
    {
        // `-x` is not a flag, so the whole word is printed literally.
        const cap = try Capture.open();
        const argv = [_][]const u8{ "echo", "-n", "-x" };
        const ctx = Ctx{ .sh = &sh, .argv = &argv, .stdout = cap.write_fd };
        try testing.expectEqual(@as(u8, 0), builtinEcho(ctx));
        const out = try cap.finish(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("-x", out);
    }
    {
        const cap = try Capture.open();
        const argv = [_][]const u8{ "echo", "-nE", "a\\tb", "c" };
        const ctx = Ctx{ .sh = &sh, .argv = &argv, .stdout = cap.write_fd };
        try testing.expectEqual(@as(u8, 0), builtinEcho(ctx));
        const out = try cap.finish(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("a\\tb c", out);
    }
    {
        // `\c` suppresses the rest of the output, including the newline.
        const cap = try Capture.open();
        const argv = [_][]const u8{ "echo", "-e", "stop\\chere" };
        const ctx = Ctx{ .sh = &sh, .argv = &argv, .stdout = cap.write_fd };
        try testing.expectEqual(@as(u8, 0), builtinEcho(ctx));
        const out = try cap.finish(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("stop", out);
    }
}

test "collecting an exit reaps the zombie but leaves the job running until applied" {
    // `reapJobs` applies the kept exit, and so does `waitJobEvent` (what
    // `wait -n` blocks in), which must not wait in the kernel for it.
    for ([_]bool{ false, true }) |via_wait| {
        var sh = try testShell();
        defer sh.deinit();

        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const exec = try arena.create(proc.Exec);
        exec.* = .{
            .path = "/bin/sh",
            .argv = try proc.buildArgv(arena, &.{ "sh", "-c", "exit 7" }),
            .envp = try proc.buildArgv(arena, &.{"PATH=/usr/bin:/bin"}),
        };
        const launched = try proc.launch(arena, &.{.{ .exec = exec }}, .{ .new_group = false });
        const job = try sh.jobs.add(testing.allocator, launched.pgid, launched.pids, "sh -c exit 7", false);

        var tries: usize = 0;
        while (job.exits[0] == null and tries < 500) : (tries += 1) {
            sh.collectExits();
            if (job.exits[0] == null) _ = linux.nanosleep(&.{ .sec = 0, .nsec = 10 * std.time.ns_per_ms }, null);
        }
        try testing.expect(job.exits[0] != null);
        // The zombie is gone, yet the job still counts as running.
        var wstatus: u32 = 0;
        try testing.expectEqual(linux.E.CHILD, linux.errno(linux.waitpid(launched.pids[0], &wstatus, linux.W.NOHANG)));
        try testing.expectEqual(jobs.State.running, job.state);

        if (via_wait) {
            try testing.expect(sh.waitJobEvent());
        } else {
            sh.reapJobs();
        }
        try testing.expectEqual(jobs.State.done, job.state);
        try testing.expectEqual(@as(u8, 7), job.status);
    }
}

test "builtin runs a shell builtin directly" {
    var sh = try testShell();
    defer sh.deinit();

    {
        const cap = try Capture.open();
        const argv = [_][]const u8{ "builtin", "echo", "hi" };
        try testing.expectEqual(@as(u8, 0), builtinBuiltin(Ctx{ .sh = &sh, .argv = &argv, .stdout = cap.write_fd }));
        const out = try cap.finish(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("hi\n", out);
    }
    {
        const argv = [_][]const u8{ "builtin", "definitely-not-real-xyz" };
        try testing.expectEqual(@as(u8, 1), builtinBuiltin(Ctx{ .sh = &sh, .argv = &argv, .stderr = -1 }));
    }
}

test "shift moves positional parameters" {
    var sh = try testShell();
    defer sh.deinit();
    sh.positional = &.{ "a", "b", "c" };

    const one = [_][]const u8{"shift"};
    try testing.expectEqual(@as(u8, 0), builtinShift(Ctx{ .sh = &sh, .argv = &one, .stderr = -1 }));
    try testing.expectEqual(@as(usize, 2), sh.positional.len);
    try testing.expectEqualStrings("b", sh.positional[0]);

    const two = [_][]const u8{ "shift", "2" };
    try testing.expectEqual(@as(u8, 0), builtinShift(Ctx{ .sh = &sh, .argv = &two, .stderr = -1 }));
    try testing.expectEqual(@as(usize, 0), sh.positional.len);

    const too_many = [_][]const u8{ "shift", "5" };
    try testing.expectEqual(@as(u8, 1), builtinShift(Ctx{ .sh = &sh, .argv = &too_many, .stderr = -1 }));

    const not_a_number = [_][]const u8{ "shift", "x" };
    try testing.expectEqual(@as(u8, 1), builtinShift(Ctx{ .sh = &sh, .argv = &not_a_number, .stderr = -1 }));
}

test "kill validates signals and targets" {
    var sh = try testShell();
    defer sh.deinit();

    const bad_signal = [_][]const u8{ "kill", "-s", "NOPE" };
    try testing.expectEqual(@as(u8, 1), builtinKill(Ctx{ .sh = &sh, .argv = &bad_signal, .stderr = -1 }));

    // A missing operand is a usage error, as in bash.
    const no_target = [_][]const u8{"kill"};
    try testing.expectEqual(@as(u8, 2), builtinKill(Ctx{ .sh = &sh, .argv = &no_target, .stderr = -1 }));

    const no_such_job = [_][]const u8{ "kill", "-TERM", "%9" };
    try testing.expectEqual(@as(u8, 1), builtinKill(Ctx{ .sh = &sh, .argv = &no_such_job, .stderr = -1 }));

    // A failed kill(2) is reported, not swallowed.
    const cap = try Capture.open();
    const no_such_process = [_][]const u8{ "kill", "2147483646" };
    try testing.expectEqual(@as(u8, 1), builtinKill(Ctx{ .sh = &sh, .argv = &no_such_process, .stderr = cap.write_fd }));
    const err = try cap.finish(testing.allocator);
    defer testing.allocator.free(err);
    try testing.expectEqualStrings("wsh: kill: (2147483646) - No such process\n", err);
}

test "kill -l names and numbers signals" {
    var sh = try testShell();
    defer sh.deinit();

    if (os.max_signal == 64) {
        const cap = try Capture.open();
        const argv = [_][]const u8{ "kill", "-l", "9", "137", "SIGTERM", "rtmin+1", "0" };
        try testing.expectEqual(@as(u8, 0), builtinKill(Ctx{ .sh = &sh, .argv = &argv, .stdout = cap.write_fd }));
        const out = try cap.finish(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expectEqualStrings("KILL\nKILL\n15\n35\nEXIT\n", out);
    }
    {
        const cap = try Capture.open();
        const argv = [_][]const u8{ "kill", "-L" };
        try testing.expectEqual(@as(u8, 0), builtinKill(Ctx{ .sh = &sh, .argv = &argv, .stdout = cap.write_fd }));
        const out = try cap.finish(testing.allocator);
        defer testing.allocator.free(out);
        try testing.expect(std.mem.startsWith(u8, out, " 1) SIGHUP\t 2) SIGINT\t 3) SIGQUIT\t 4) SIGILL\t 5) SIGTRAP\n"));
        if (os.max_signal == 64) {
            try testing.expect(std.mem.indexOf(u8, out, "31) SIGSYS\t34) SIGRTMIN\t") != null);
            try testing.expect(std.mem.endsWith(u8, out, "63) SIGRTMAX-1\t64) SIGRTMAX\t\n"));
        }
    }
    {
        const argv = [_][]const u8{ "kill", "-l", "200" };
        try testing.expectEqual(@as(u8, 1), builtinKill(Ctx{ .sh = &sh, .argv = &argv, .stdout = -1, .stderr = -1 }));
    }
}

test "local and readonly builtins" {
    var sh = try testShell();
    defer sh.deinit();

    {
        const argv = [_][]const u8{ "readonly", "PI=3" };
        try testing.expectEqual(@as(u8, 0), exports_builtin.readonlyBuiltin(Ctx{ .sh = &sh, .argv = &argv, .stderr = -1 }));
        try testing.expectEqualStrings("3", sh.getVar("PI").?.string);
        try testing.expect(sh.isReadonly("PI"));
    }
    {
        const argv = [_][]const u8{ "unset", "PI" };
        try testing.expectEqual(@as(u8, 1), builtinUnset(Ctx{ .sh = &sh, .argv = &argv, .stderr = -1 }));
        try testing.expect(sh.getVar("PI") != null);
    }

    try sh.setVar("outer", .{ .string = "one" });
    try sh.beginScope();
    {
        const argv = [_][]const u8{ "local", "outer=two", "fresh=3" };
        try testing.expectEqual(@as(u8, 0), builtinLocal(Ctx{ .sh = &sh, .argv = &argv, .stderr = -1 }));
    }
    try testing.expectEqualStrings("two", sh.getVar("outer").?.string);
    try testing.expectEqualStrings("3", sh.getVar("fresh").?.string);
    sh.endScope();
    try testing.expectEqualStrings("one", sh.getVar("outer").?.string);
    try testing.expect(sh.getVar("fresh") == null);
}

test "colon, exec and clear are well behaved" {
    var sh = try testShell();
    defer sh.deinit();

    const colon = [_][]const u8{ ":", "ignored" };
    try testing.expectEqual(@as(u8, 0), builtinNoop(Ctx{ .sh = &sh, .argv = &colon }));

    const no_args = [_][]const u8{"exec"};
    try testing.expectEqual(@as(u8, 0), builtinExec(Ctx{ .sh = &sh, .argv = &no_args, .stderr = -1 }));

    const missing = [_][]const u8{ "exec", "definitely-not-a-real-binary-xyz" };
    try testing.expectEqual(@as(u8, 127), builtinExec(Ctx{ .sh = &sh, .argv = &missing, .stderr = -1 }));
}

test "every builtin is found by its own name, and only by that" {
    for (definitions, 0..) |definition, index| {
        try testing.expectEqual(index, indexOf(definition.name));
    }
    for ([_][]const u8{ "", "ech", "echoo", "ECHO", "source", "not-a-builtin-at-all" }) |name| {
        try testing.expectEqual(null, indexOf(name));
    }
}

test {
    _ = @import("echo.zig");
    _ = @import("names.zig");
    _ = @import("job_wait.zig");
    _ = @import("kill.zig");
    _ = @import("control.zig");
}

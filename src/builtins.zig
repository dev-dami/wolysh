//! Shell builtins.
//!
//! A builtin receives explicit input/output descriptors rather than writing to
//! its own fds, so redirects (`echo hi > file`) work without the executor
//! having to temporarily rearrange the shell's own descriptors.

const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const autoload = @import("autoload.zig");
const shellmod = @import("shell.zig");
const value = @import("value.zig");
const fs = @import("fs.zig");
const proc = @import("proc.zig");
const glob = @import("glob.zig");
const jobs = @import("jobs.zig");
const parallel = @import("parallel.zig");
const agent = @import("agent/cli.zig");
const arrays = @import("arrays.zig");
const declare_builtin = @import("builtins/declare.zig");
const cd = @import("builtins/cd.zig");
const history_builtin = @import("builtins/history.zig");
const import_env = @import("builtins/import_env.zig");
const complete_builtin = @import("builtins/complete.zig");
const printf_builtin = @import("builtins/printf.zig");
const read_builtin = @import("builtins/read.zig");
const describe_builtin = @import("builtins/describe.zig");
const funcsave_builtin = @import("builtins/funcsave.zig");
const jobctl_builtin = @import("builtins/jobctl.zig");
const getopts_builtin = @import("builtins/getopts.zig");
const help_builtin = @import("builtins/help.zig");
const process_builtin = @import("builtins/process.zig");
const dirstack_builtin = @import("builtins/dirstack.zig");
const abbr_builtin = @import("builtins/abbr.zig");
const exports_builtin = @import("builtins/exports.zig");
const universal_builtin = @import("builtins/universal.zig");
const test_builtin = @import("builtins/test.zig");
const strict = @import("strict.zig");
const arith = @import("arith.zig");
const set_builtin = @import("builtins/set.zig");
const trap_builtin = @import("builtins/trap.zig");
const shopt = @import("builtins/shopt.zig");
const enable_builtin = @import("builtins/enable.zig");
const caller_builtin = @import("builtins/caller.zig");
const fc_builtin = @import("builtins/fc.zig");
const bind_builtin = @import("builtins/bind.zig");
const out_builtin = @import("builtins/out.zig");
const ports_builtin = @import("builtins/ports.zig");
const workspace_builtin = @import("builtins/workspace.zig");
const workspace = @import("workspace.zig");

const Shell = shellmod.Shell;

pub const Ctx = struct {
    sh: *Shell,
    /// Expanded arguments; `argv[0]` is the builtin name.
    argv: []const []const u8,
    stdin: i32 = 0,
    stdout: i32 = 1,
    stderr: i32 = 2,
    run_source: ?*const fn (*Shell, []const u8) u8 = null,

    pub fn arg(self: Ctx, index: usize) ?[]const u8 {
        if (index >= self.argv.len) return null;
        return self.argv[index];
    }

    pub fn out(self: Ctx, bytes: []const u8) void {
        sys.writeStr(self.stdout, bytes);
    }

    pub fn err(self: Ctx, bytes: []const u8) void {
        sys.writeStr(self.stderr, bytes);
    }

    pub fn errFmt(self: Ctx, comptime fmt: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
        self.err(text);
    }

    pub fn outFmt(self: Ctx, comptime fmt: []const u8, args: anytype) void {
        var buf: [1024]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt, args) catch return;
        self.out(text);
    }
};

pub const Builtin = struct {
    name: []const u8,
    summary: []const u8,
    run: *const fn (Ctx) u8,
};

/// Builtins turned off by `enable -n`, parallel to `table`.
var disabled = [_]bool{false} ** table.len;

/// The builtin called `name` unless `enable -n` turned it off.
pub fn lookup(name: []const u8) ?*const Builtin {
    for (&table, 0..) |*b, index| {
        if (std.mem.eql(u8, b.name, name)) return if (disabled[index]) null else b;
    }
    return null;
}

/// `enable` / `enable -n`. False when `name` is not a builtin.
pub fn setEnabled(name: []const u8, on: bool) bool {
    for (&table, 0..) |*b, index| {
        if (std.mem.eql(u8, b.name, name)) {
            disabled[index] = !on;
            return true;
        }
    }
    return false;
}

pub fn isEnabled(name: []const u8) bool {
    return lookup(name) != null;
}

pub fn isBuiltin(name: []const u8) bool {
    return lookup(name) != null;
}

pub fn all() []const Builtin {
    return &table;
}

// --- output ----------------------------------------------------------------

fn validEchoFlags(flags: []const u8) bool {
    for (flags) |c| {
        if (c != 'n' and c != 'e' and c != 'E') return false;
    }
    return true;
}

fn builtinEcho(ctx: Ctx) u8 {
    var newline = true;
    var escapes = false;

    // Leading flags only. As in Bash, `--` is not special: `echo -- -n`
    // prints both words.
    var start: usize = 1;
    while (start < ctx.argv.len) {
        const arg = ctx.argv[start];
        if (arg.len < 2 or arg[0] != '-' or !validEchoFlags(arg[1..])) break;
        for (arg[1..]) |c| {
            switch (c) {
                'n' => newline = false,
                'e' => escapes = true,
                'E' => escapes = false,
                else => {},
            }
        }
        start += 1;
    }

    // One write, so a pipe reader sees whole lines and failures are caught.
    var out = sys.StringBuilder.init(ctx.sh.gpa);
    defer out.deinit();
    var stopped = false;
    var i = start;
    while (i < ctx.argv.len) : (i += 1) {
        if (i != start) out.append(" ") catch return 1;
        if (escapes) {
            stopped = appendEscaped(&out, ctx.argv[i]) catch return 1;
            if (stopped) break;
        } else {
            out.append(ctx.argv[i]) catch return 1;
        }
    }
    if (newline and !stopped) out.append("\n") catch return 1;
    if (sys.writeAll(ctx.stdout, out.items()) != .ok) {
        ctx.errFmt("wsh: {s}: write error\n", .{ctx.argv[0]});
        return 1;
    }
    return 0;
}

/// Appends `text`, expanding backslash escapes. Returns true when `\c` asked
/// for the rest of the output to be suppressed.
fn appendEscaped(out: *sys.StringBuilder, text: []const u8) !bool {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '\\' or i + 1 >= text.len) {
            try out.appendByte(text[i]);
            i += 1;
            continue;
        }
        i += 1;
        switch (text[i]) {
            'a' => try out.appendByte(0x07),
            'b' => try out.appendByte(0x08),
            'e' => try out.appendByte(0x1b),
            'f' => try out.appendByte(0x0c),
            'n' => try out.appendByte('\n'),
            'r' => try out.appendByte('\r'),
            't' => try out.appendByte('\t'),
            'v' => try out.appendByte(0x0b),
            '\\' => try out.appendByte('\\'),
            'x', 'u', 'U' => |kind| {
                const max_digits: usize = switch (kind) {
                    'x' => 2,
                    'u' => 4,
                    else => 8,
                };
                var code: u32 = 0;
                var digits: usize = 0;
                var j = i + 1;
                while (digits < max_digits and j < text.len) : (j += 1) {
                    const digit = std.fmt.charToDigit(text[j], 16) catch break;
                    code = code *% 16 +% digit;
                    digits += 1;
                }
                if (digits == 0) {
                    try out.appendByte('\\');
                    try out.appendByte(kind);
                } else if (kind == 'x') {
                    try out.appendByte(@intCast(code));
                    i = j - 1;
                } else {
                    var encoded: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(@intCast(@min(code, 0x10ffff)), &encoded) catch 0;
                    if (len == 0) {
                        try out.appendByte('\\');
                        try out.appendByte(kind);
                    } else {
                        for (encoded[0..len]) |byte| try out.appendByte(byte);
                        i = j - 1;
                    }
                }
            },
            '0' => {
                var octal: u32 = 0;
                var digits: usize = 0;
                if (text[i] == '0') i += 1;
                while (digits < 3 and i < text.len and text[i] >= '0' and text[i] <= '7') {
                    octal = octal * 8 + (text[i] - '0');
                    i += 1;
                    digits += 1;
                }
                try out.appendByte(@intCast(octal & 0xff));
                i -= 1;
            },
            'c' => return true,
            else => {
                try out.appendByte('\\');
                try out.appendByte(text[i]);
            },
        }
        i += 1;
    }
    return false;
}

/// `name[subscript]` as the pieces of an array element reference, or null.
pub fn splitElementName(text: []const u8) ?struct { name: []const u8, subscript: []const u8 } {
    const open = std.mem.indexOfScalar(u8, text, '[') orelse return null;
    if (open == 0 or text.len < open + 3 or text[text.len - 1] != ']') return null;
    if (!validName(text[0..open])) return null;
    return .{ .name = text[0..open], .subscript = text[open + 1 .. text.len - 1] };
}

/// Stores `text` in the variable or array element that `target` names
/// (`name` or `name[subscript]`).
pub fn assignText(sh: *Shell, target: []const u8, text: []const u8) !void {
    if (splitElementName(target)) |element| {
        if (sh.isReadonly(element.name)) return error.ReadonlyVariable;
        return arrays.assignElement(sh, sh.scratch(), element.name, element.subscript, text, false);
    }
    return sh.assignVar(target, .{ .string = text });
}

fn builtinPrint(ctx: Ctx) u8 {
    // `print` is the scripting-language spelling: it also renders non-string
    // values, but by the time a builtin runs everything is already a string.
    return builtinEcho(ctx);
}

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

const UnsetMode = enum {
    /// No option: a variable, or else a function of that name (bash).
    either,
    variable,
    function,
    /// `unset -n`: the reference itself, not what it names.
    nameref,
};

/// `unset [-v|-f] [--] NAME...`.
fn builtinUnset(ctx: Ctx) u8 {
    var mode: UnsetMode = .either;
    var index: usize = 1;
    while (index < ctx.argv.len) : (index += 1) {
        const arg = ctx.argv[index];
        if (std.mem.eql(u8, arg, "--")) {
            index += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;
        for (arg[1..]) |flag| {
            switch (flag) {
                'v' => mode = .variable,
                'f' => mode = .function,
                'n' => mode = .nameref,
                else => {
                    ctx.errFmt("wsh: unset: -{c}: invalid option\nunset: usage: unset [-f] [-v] [-n] [name ...]\n", .{flag});
                    return 2;
                },
            }
        }
    }
    var status: u8 = 0;
    for (ctx.argv[index..]) |name| {
        const function_only = validName(name) and !ctx.sh.hasVar(name) and
            ctx.sh.getEnv(name) == null and ctx.sh.getFunc(name) != null;
        const ok = switch (mode) {
            .variable => unsetVariable(ctx, name),
            .nameref => if (ctx.sh.isNameref(name)) unsetNameref(ctx, name) else unsetVariable(ctx, name),
            .function => unsetFunction(ctx, name),
            .either => if (function_only) unsetFunction(ctx, name) else unsetVariable(ctx, name),
        };
        if (!ok) status = 1;
    }
    return status;
}

/// Removes a variable from the shell and the environment alike; an unset
/// name is not an error.
fn unsetVariable(ctx: Ctx, name: []const u8) bool {
    if (arrays.unsetElement(ctx.sh, name)) |element_status| return element_status == 0;
    if (!validName(name)) {
        ctx.errFmt("wsh: unset: `{s}': not a valid identifier\n", .{name});
        return false;
    }
    if (ctx.sh.isReadonly(name)) {
        ctx.errFmt("wsh: unset: {s}: cannot unset: readonly variable\n", .{name});
        return false;
    }
    _ = ctx.sh.unsetVar(name);
    _ = ctx.sh.unsetEnv(name);
    return true;
}

/// `unset -n NAME`: the reference itself, unless `declare -rn` locked it.
fn unsetNameref(ctx: Ctx, name: []const u8) bool {
    if (ctx.sh.readonly.contains(name)) {
        ctx.errFmt("wsh: unset: {s}: cannot unset: readonly variable\n", .{name});
        return false;
    }
    return ctx.sh.unsetNameref(name);
}

fn unsetFunction(ctx: Ctx, name: []const u8) bool {
    if (ctx.sh.isFuncReadonly(name)) {
        ctx.errFmt("wsh: unset: {s}: cannot unset: readonly function\n", .{name});
        return false;
    }
    ctx.sh.unexportFunc(name);
    if (ctx.sh.funcs.fetchRemove(name)) |kv| {
        ctx.sh.gpa.free(kv.key);
        ctx.sh.gpa.free(kv.value);
    }
    return true;
}

fn builtinLocal(ctx: Ctx) u8 {
    return declare_builtin.local(ctx);
}

fn builtinAlias(ctx: Ctx) u8 {
    if (ctx.argv.len >= 2 and std.mem.eql(u8, ctx.argv[1], "-p")) {
        if (exports_builtin.listAliases(ctx) != 0) return 1;
        if (ctx.argv.len == 2) return 0;
        var rest = ctx;
        rest.argv = ctx.argv[1..];
        return builtinAlias(rest);
    }
    if (ctx.argv.len == 1) {
        var it = ctx.sh.aliases.iterator();
        while (it.next()) |entry| {
            ctx.outFmt("{s} = {s}\n", .{ entry.key_ptr.*, entry.value_ptr.* });
        }
        return 0;
    }
    var i: usize = 1;
    while (i < ctx.argv.len) : (i += 1) {
        const spec = ctx.argv[i];
        if (std.mem.indexOfScalar(u8, spec, '=')) |at| {
            ctx.sh.setAlias(spec[0..at], spec[at + 1 ..]) catch return 1;
        } else if (ctx.sh.getAlias(spec)) |text| {
            ctx.outFmt("{s}\n", .{text});
        } else {
            ctx.errFmt("wsh: alias: {s}: not found\n", .{spec});
            return 1;
        }
    }
    return 0;
}

fn builtinUnalias(ctx: Ctx) u8 {
    if (ctx.argv.len >= 2 and std.mem.eql(u8, ctx.argv[1], "-a")) {
        var it = ctx.sh.aliases.iterator();
        while (it.next()) |entry| {
            ctx.sh.gpa.free(entry.key_ptr.*);
            ctx.sh.gpa.free(entry.value_ptr.*);
        }
        ctx.sh.aliases.clearRetainingCapacity();
        return 0;
    }
    if (ctx.argv.len < 2) {
        ctx.err("wsh: unalias: expected a name\n");
        return 1;
    }
    var status: u8 = 0;
    var i: usize = 1;
    while (i < ctx.argv.len) : (i += 1) {
        if (ctx.sh.aliases.fetchRemove(ctx.argv[i])) |kv| {
            ctx.sh.gpa.free(kv.key);
            ctx.sh.gpa.free(kv.value);
        } else {
            ctx.errFmt("wsh: unalias: {s}: not found\n", .{ctx.argv[i]});
            status = 1;
        }
    }
    return status;
}

// --- exit ------------------------------------------------------------------

fn builtinExit(ctx: Ctx) u8 {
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

// --- jobs ------------------------------------------------------------------

/// Resolves a job spec; no spec means the current job (`%+`).
fn resolveJob(ctx: Ctx, spec: ?[]const u8) ?*jobs.Job {
    const text = spec orelse "%+";
    return switch (ctx.sh.jobs.lookup(if (text.len == 0) "%+" else text)) {
        .found => |job| job,
        .none, .ambiguous => null,
    };
}

/// The job `fg` or `bg` acts on, reporting a missing one as Bash words it.
fn jobForResume(ctx: Ctx, builtin: []const u8) ?*jobs.Job {
    const spec = ctx.arg(1);
    if (resolveJob(ctx, spec)) |job| return job;
    ctx.errFmt("wsh: {s}: {s}: no such job\n", .{ builtin, spec orelse "current" });
    return null;
}

fn builtinFg(ctx: Ctx) u8 {
    // Without job control (a script or `-c`) Bash refuses `fg` and `bg`.
    if (!ctx.sh.job_control) {
        ctx.err("wsh: fg: no job control\n");
        return 1;
    }
    ctx.sh.reapJobs();
    const job = jobForResume(ctx, "fg") orelse return 1;
    ctx.outFmt("{s}\n", .{job.command});
    return resumeJob(ctx, job, true);
}

fn builtinBg(ctx: Ctx) u8 {
    if (!ctx.sh.job_control) {
        ctx.err("wsh: bg: no job control\n");
        return 1;
    }
    ctx.sh.reapJobs();
    const job = jobForResume(ctx, "bg") orelse return 1;
    if (job.state == .running) {
        ctx.errFmt("wsh: bg: job {d} already in background\n", .{job.id});
        return 0;
    }
    return resumeJob(ctx, job, false);
}

fn resumeJob(ctx: Ctx, job: *jobs.Job, foreground: bool) u8 {
    job.state = .running;
    job.notified = false;
    // `fg` makes the job current; `bg` leaves the marks alone and prints
    // the one the job has, `[1]+ sleep 10 &`, as Bash's `start_job` does.
    if (foreground) ctx.sh.jobs.setCurrent(job.id);
    // `fg` hands over the terminal before SIGCONT, as Bash's `start_job`
    // does: a job that reads the moment it resumes would otherwise still be
    // in the background and stop again on SIGTTIN.
    if (foreground) ctx.sh.giveTerminal(job.pgid);
    proc.signalGroup(job.pgid, .CONT);
    if (!foreground) {
        const mark = [1]u8{ctx.sh.jobs.marker(job)};
        const shown: []const u8 = if (mark[0] == ' ') "" else &mark;
        ctx.outFmt("[{d}]{s} {s} &\n", .{ job.id, shown, job.command });
        return 0;
    }
    job.foreground = true;
    const outcome = ctx.sh.waitForeground(job);
    if (outcome.stopped) {
        ctx.sh.reportStopped(job);
        return outcome.status;
    }
    ctx.sh.reportForegroundSignal(job);
    if (ctx.sh.jobs.indexOf(job)) |index| ctx.sh.jobs.removeAt(ctx.sh.gpa, index);
    return outcome.status;
}

// --- wait ------------------------------------------------------------------

fn isDigits(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

/// The job that owns `pid`, if any.
fn jobForPid(ctx: Ctx, pid: i32) ?*jobs.Job {
    for (ctx.sh.jobs.jobs.items) |*job| {
        if (job.last_pid == pid) return job;
        for (job.pids) |candidate| {
            if (candidate == pid) return job;
        }
    }
    return null;
}

/// True when every process of `job` still counted as running has an exit
/// `Shell.collectExits` already took from the kernel.
fn exitsCollected(job: *const jobs.Job) bool {
    if (job.state == .done or job.exits.len != job.pids.len) return false;
    var any = false;
    for (job.pids, job.exits) |pid, exit| {
        if (pid == 0) continue;
        if (exit == null) return false;
        any = true;
    }
    return any;
}

fn finishJob(ctx: Ctx, job: *jobs.Job) u8 {
    // A script tells about a job a signal killed when `wait` reports it,
    // as Bash does.
    if (job.state == .done) {
        if (!job.notified) ctx.sh.reportKilled(job);
        job.notified = true;
        return job.status;
    }
    const outcome = ctx.sh.waitForeground(job);
    if (outcome.stopped) ctx.sh.jobs.markStopped(job) else job.state = .done;
    job.status = outcome.status;
    if (!outcome.stopped and !job.notified) ctx.sh.reportKilled(job);
    job.notified = !outcome.stopped;
    return outcome.status;
}

/// `wait` for one job. A finished job it reports a second time (`wait %1;
/// wait %1`, or `jobs; wait %1`) leaves the table, as Bash's
/// `wait_for_job` deletes a job already marked notified, so a third
/// `wait %1` finds nothing. `wait $pid` still has the remembered status.
fn waitJob(ctx: Ctx, job: *jobs.Job) u8 {
    const reported = job.state == .done and job.notified;
    const status = finishJob(ctx, job);
    if (reported) {
        if (ctx.sh.jobs.indexOf(job)) |index| ctx.sh.jobs.removeAt(ctx.sh.gpa, index);
    }
    return status;
}

fn builtinWait(ctx: Ctx) u8 {
    ctx.sh.reapJobs();
    // A finished job stays until something forks or a `wait` reports it, as
    // in Bash: `wait -n %1; wait %2` still finds job 2's status. The forks
    // that drop jobs (`reapForCommandString`) cover `sleep 1; wait %1`.

    // `-n` returns the next job to finish; `-p VAR` stores the pid it waited
    // for; `-f` waits for termination, which is what plain `wait` does here.
    var next = false;
    var pid_var: ?[]const u8 = null;
    var index: usize = 1;
    while (index < ctx.argv.len) {
        const arg = ctx.argv[index];
        if (std.mem.eql(u8, arg, "--")) {
            index += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;
        index += 1;
        for (arg[1..], 0..) |flag, at| switch (flag) {
            'n' => next = true,
            'f' => {},
            'p' => {
                if (at + 2 < arg.len) {
                    pid_var = arg[at + 2 ..];
                } else if (index < ctx.argv.len) {
                    pid_var = ctx.argv[index];
                    index += 1;
                } else {
                    ctx.err("wsh: wait: -p: option requires an argument\n");
                    return 2;
                }
                break;
            },
            else => {
                ctx.errFmt("wsh: wait: -{c}: invalid option\nwait: usage: wait [-fn] [-p var] [id ...]\n", .{flag});
                return 2;
            },
        };
    }
    if (pid_var) |name| {
        if (!validName(name)) {
            ctx.errFmt("wsh: wait: `{s}': not a valid identifier\n", .{name});
            return 2;
        }
        _ = ctx.sh.unsetVar(name);
    }

    if (next) {
        var selected: std.ArrayList(u32) = .empty;
        const arena = ctx.sh.scratch();
        for (ctx.argv[index..]) |spec| {
            const job = if (isDigits(spec)) blk: {
                const number = std.fmt.parseInt(i32, spec, 10) catch break :blk null;
                if (number <= 0) break :blk null;
                break :blk jobForPid(ctx, number) orelse ctx.sh.jobs.findById(@intCast(number));
            } else resolveJob(ctx, spec);
            if (job == null) {
                ctx.errFmt("wsh: wait: {s}: no such job\n", .{spec});
                return 127;
            }
            selected.append(arena, job.?.id) catch return 1;
        }
        while (true) {
            ctx.sh.reapJobs();
            var running = false;
            for (ctx.sh.jobs.jobs.items) |*job| {
                if (selected.items.len != 0 and std.mem.indexOfScalar(u32, selected.items, job.id) == null) continue;
                if (job.state == .running) running = true;
                // A job already reported (by `wait %N` earlier on a script's
                // line) is skipped, as Bash skips notified jobs.
                if (job.state != .done or job.notified) continue;
                const status = job.status;
                if (pid_var) |name| ctx.sh.setVar(name, .{ .int = job.last_pid }) catch {};
                const job_index = ctx.sh.jobs.indexOf(job).?;
                ctx.sh.jobs.removeAt(ctx.sh.gpa, job_index);
                return status;
            }
            if (!running) return 127;
            if (!ctx.sh.waitJobEvent()) return if (ctx.sh.interrupted) 130 else 127;
        }
    }

    if (index >= ctx.argv.len) {
        // A bare `wait` discards the statuses of every finished job, as Bash
        // does (POSIX allows it): `wait $pid` afterwards reports 127. A
        // non-interactive shell keeps the `$!` job, unless it had already
        // been reported, so `wait $!` still works.
        for (ctx.sh.jobs.jobs.items) |*job| {
            const reported = job.notified;
            _ = finishJob(ctx, job);
            if (job.state != .done) continue;
            // A job a signal killed has had its notice and goes, as in Bash.
            job.notified = ctx.sh.interactive or reported or job.signal != null or job.last_pid != ctx.sh.last_bg_pid;
        }
        ctx.sh.jobs.sweepNow(ctx.sh.gpa);
        ctx.sh.jobs.forgetFinished();
        return 0;
    }

    var status: u8 = 0;
    while (index < ctx.argv.len) : (index += 1) {
        const spec = ctx.argv[index];

        // A bare number is always a pid (a job's or a raw child's), never a
        // job id: that takes `%N`, as in Bash.
        if (isDigits(spec)) {
            const number = std.fmt.parseInt(i32, spec, 10) catch {
                ctx.errFmt("wsh: wait: {s}: no such job\n", .{spec});
                status = 127;
                continue;
            };
            if (number <= 0) {
                ctx.errFmt("wsh: wait: {s}: not a child of this shell\n", .{spec});
                status = 127;
                continue;
            }
            if (pid_var) |name| ctx.sh.setVar(name, .{ .int = number }) catch {};
            if (jobForPid(ctx, number)) |job| {
                status = waitJob(ctx, job);
                continue;
            }
            if (std.mem.indexOfScalar(i32, ctx.sh.jobs.disowned.items, number) != null) {
                // Bash does not wait for a disowned job's process: 0 at once.
                status = 0;
            } else if (ctx.sh.jobs.finishedStatus(number)) |remembered| {
                status = remembered;
            } else if (proc.waitPid(number, 0)) |st| {
                status = st.exitCode();
            } else {
                ctx.errFmt("wsh: wait: pid {d} is not a child of this shell\n", .{number});
                status = 127;
            }
            continue;
        }

        const job = resolveJob(ctx, spec) orelse {
            ctx.errFmt("wsh: wait: {s}: no such job\n", .{spec});
            status = 127;
            continue;
        };
        if (pid_var) |name| ctx.sh.setVar(name, .{ .int = job.last_pid }) catch {};
        status = waitJob(ctx, job);
    }
    // A script keeps the jobs it waited for until the line ends (`runList`
    // sweeps them there), as Bash does; with `-c` or interactively they go now.
    if (ctx.sh.interactive or ctx.sh.command_string) ctx.sh.jobs.sweepNow(ctx.sh.gpa);
    return status;
}

// --- signals ---------------------------------------------------------------

const kill_usage = "wsh: kill: usage: kill [-s sigspec | -n signum | -sigspec] pid | jobspec ... or kill -l [sigspec]\n";

/// `kill [-s SIG | -n NUM | -SIG] TARGET...` and `kill -l|-L [SIG...]`. One
/// signal option ends option parsing, so `kill -9 -123` signals group 123.
/// Succeeds when at least one signal was delivered, as in bash.
fn builtinKill(ctx: Ctx) u8 {
    var sig: u32 = @intFromEnum(linux.SIG.TERM);
    var index: usize = 1;
    if (index < ctx.argv.len) {
        const arg = ctx.argv[index];
        if (std.mem.eql(u8, arg, "-l") or std.mem.eql(u8, arg, "-L")) return listSignals(ctx, ctx.argv[index + 1 ..]);
        if (std.mem.eql(u8, arg, "--")) {
            index += 1;
        } else if (std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "-n")) {
            const spec = ctx.arg(index + 1) orelse {
                ctx.errFmt("wsh: kill: {s}: option requires an argument\n", .{arg});
                return 1;
            };
            sig = signalNumber(spec) orelse return invalidSignal(ctx, spec);
            index += 2;
        } else if (arg.len >= 2 and arg[0] == '-') {
            sig = signalNumber(arg[1..]) orelse return invalidSignal(ctx, arg[1..]);
            index += 1;
            if (ctx.arg(index)) |next| {
                if (std.mem.eql(u8, next, "--")) index += 1;
            }
        }
    }

    if (index >= ctx.argv.len) {
        ctx.err(kill_usage);
        return 2;
    }

    var delivered = false;
    // Nothing is reaped or dropped first: with `-c` a job reaped earlier is
    // gone already (`(exit 3) & sleep 0.1; kill %1` fails), while one reaped
    // during `wait -n %1` is still there for `kill %2`, as in Bash.
    for (ctx.argv[index..]) |target| {
        if (target.len != 0 and target[0] == '%') {
            const job = resolveJob(ctx, target) orelse {
                ctx.errFmt("wsh: kill: {s}: no such job\n", .{target});
                continue;
            };
            // Bash's `kill_pid` marks the job unreported, so a script's
            // `jobs; kill %1; jobs` lists a finished job twice.
            job.notified = false;
            const err = proc.sendSignal(-job.pgid, sig);
            // A job whose exits were collected but not yet applied is, to
            // Bash, still in the table with its processes; signalling it
            // succeeds there, as it did while they were zombies. Without job
            // control Bash signals only the processes still running, so a
            // finished job succeeds too.
            const gone = exitsCollected(job) or (job.state == .done and !ctx.sh.job_control);
            if (err == .SUCCESS or (err == .SRCH and gone)) {
                delivered = true;
            } else {
                ctx.errFmt("wsh: kill: {s}: {s}\n", .{ target, proc.errorText(err) });
            }
            continue;
        }
        const pid = std.fmt.parseInt(i32, target, 10) catch {
            ctx.errFmt("wsh: kill: `{s}': not a pid or valid job spec\n", .{target});
            continue;
        };
        // Bash reaps a finished background child in its SIGCHLD handler, so
        // `kill -0 $!` stops succeeding once it exits. Take the kernel's
        // status of finished children here (the job and its status stay), or
        // a builtin-only `until ! kill -0 $!` loop would see a zombie forever.
        ctx.sh.collectExits();
        const err = proc.sendSignal(pid, sig);
        if (err == .SUCCESS) {
            delivered = true;
        } else {
            ctx.errFmt("wsh: kill: ({d}) - {s}\n", .{ pid, proc.errorText(err) });
        }
    }
    return if (delivered) 0 else 1;
}

fn invalidSignal(ctx: Ctx, spec: []const u8) u8 {
    ctx.errFmt("wsh: kill: {s}: invalid signal specification\n", .{spec});
    return 1;
}

/// `kill -l`: every signal as bash lays it out, five to a line. With
/// operands, a number (or an exit status above 128) prints its name and a
/// name prints its number.
fn listSignals(ctx: Ctx, specs: []const []const u8) u8 {
    var name_buf: [16]u8 = undefined;
    if (specs.len == 0) {
        var out = sys.StringBuilder.init(ctx.sh.gpa);
        defer out.deinit();
        var column: usize = 0;
        var n: u32 = 1;
        while (n <= Shell.max_signal) : (n += 1) {
            const name = signalLabel(n, &name_buf) orelse continue;
            out.print("{d: >2}) SIG{s}", .{ n, name }) catch return 1;
            column += 1;
            out.append(if (column % 5 == 0) "\n" else "\t") catch return 1;
        }
        if (column % 5 != 0) out.append("\n") catch return 1;
        ctx.out(out.items());
        return 0;
    }
    var status: u8 = 0;
    for (specs) |spec| {
        if (std.fmt.parseInt(u32, spec, 10)) |number| {
            if (number == 0) {
                ctx.out("EXIT\n");
                continue;
            }
            if (signalLabel(if (number > 128) number - 128 else number, &name_buf)) |name| {
                ctx.outFmt("{s}\n", .{name});
                continue;
            }
        } else |_| {
            if (signalNumber(spec)) |n| {
                ctx.outFmt("{d}\n", .{n});
                continue;
            }
        }
        _ = invalidSignal(ctx, spec);
        status = 1;
    }
    return status;
}

/// `KILL`, `SIGKILL`, `kill`, `9`, `RTMIN+1`: a signal number, 0 included.
fn signalNumber(spec: []const u8) ?u32 {
    if (spec.len != 0 and std.ascii.isDigit(spec[0])) {
        const n = std.fmt.parseInt(u32, spec, 10) catch return null;
        return if (n <= Shell.max_signal) n else null;
    }
    var upper_buf: [16]u8 = undefined;
    if (spec.len > upper_buf.len) return null;
    const upper = std.ascii.upperString(&upper_buf, spec);
    const wanted = if (std.mem.startsWith(u8, upper, "SIG")) upper[3..] else upper;
    var name_buf: [16]u8 = undefined;
    var n: u32 = 1;
    while (n <= Shell.max_signal) : (n += 1) {
        const name = signalLabel(n, &name_buf) orelse continue;
        if (std.mem.eql(u8, name, wanted)) return n;
    }
    return null;
}

/// Linux's name for signal `n` without the `SIG` prefix, numbering the
/// real-time signals the way bash and glibc do. Null for 32 and 33, which
/// glibc keeps for itself, and for anything out of range.
fn signalLabel(n: u32, buf: *[16]u8) ?[]const u8 {
    const named = [_][]const u8{
        "HUP",  "INT",    "QUIT", "ILL",   "TRAP", "ABRT", "BUS",  "FPE",
        "KILL", "USR1",   "SEGV", "USR2",  "PIPE", "ALRM", "TERM", "STKFLT",
        "CHLD", "CONT",   "STOP", "TSTP",  "TTIN", "TTOU", "URG",  "XCPU",
        "XFSZ", "VTALRM", "PROF", "WINCH", "IO",   "PWR",  "SYS",
    };
    const rtmin = 34;
    const rtmax = Shell.max_signal;
    if (n >= 1 and n <= named.len) return named[n - 1];
    if (n < rtmin or n > rtmax) return null;
    if (n == rtmin) return "RTMIN";
    if (n == rtmax) return "RTMAX";
    if (n - rtmin <= 15) return std.fmt.bufPrint(buf, "RTMIN+{d}", .{n - rtmin}) catch null;
    return std.fmt.bufPrint(buf, "RTMAX-{d}", .{rtmax - n}) catch null;
}

// --- lookup helpers --------------------------------------------------------

fn builtinWhich(ctx: Ctx) u8 {
    if (ctx.argv.len < 2) {
        ctx.err("wsh: which: expected a command name\n");
        return 1;
    }
    var status: u8 = 0;
    for (ctx.argv[1..]) |name| {
        if (lookup(name)) |b| {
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
    const b = lookup(ctx.argv[1]) orelse {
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

/// Forks and execs `argv` through `path_env`, waiting for it like a
/// foreground job. `command NAME` and the function-less path use this.
pub fn runExternal(ctx: Ctx, argv: []const []const u8, path_env: []const u8) u8 {
    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Like a plain command: `execve` failures are reported by the child.
    const resolved = (proc.locate(arena, argv[0], path_env) catch null) orelse {
        ctx.errFmt("wsh: {s}: command not found\n", .{argv[0]});
        return 127;
    };

    const exec = arena.create(proc.Exec) catch return 1;
    exec.* = .{
        .path = (arena.dupeZ(u8, resolved) catch return 1).ptr,
        .argv = proc.buildArgv(arena, argv) catch return 1,
        .envp = ctx.sh.buildEnvp(arena) catch return 1,
    };
    proc.addScriptFallback(arena, exec, ctx.sh.shellExecutable(), resolved, argv) catch return 1;

    const stage = proc.Stage{
        .exec = exec,
        .stdio = .{ .in = ctx.stdin, .out = ctx.stdout, .err = ctx.stderr },
    };
    // `command cmd` ending `-c` is exec'd like `cmd` (`Shell.mayExecInPlace`).
    if (ctx.sh.mayExecInPlace(stage)) return ctx.sh.execInPlace(stage);
    const launched = proc.launch(arena, &.{stage}, .{
        .new_group = ctx.sh.job_control,
        .terminal_fd = if (ctx.sh.job_control) ctx.sh.tty_fd else -1,
    }) catch return 1;
    const job = ctx.sh.jobs.add(ctx.sh.gpa, launched.pgid, launched.pids, argv[0], true) catch {
        proc.abortLaunch(launched.pids, launched.pgid, if (ctx.sh.job_control) ctx.sh.tty_fd else -1);
        return 1;
    };
    const outcome = ctx.sh.waitForeground(job);
    if (ctx.sh.jobs.indexOf(job)) |idx| ctx.sh.jobs.removeAt(ctx.sh.gpa, idx);
    return outcome.status;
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

fn builtinExec(ctx: Ctx) u8 {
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

pub fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

const table = [_]Builtin{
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

// --- tests -----------------------------------------------------------------

const testing = std.testing;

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
    var sh = try Shell.initBare(std.testing.allocator);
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
    var sh = try Shell.initBare(std.testing.allocator);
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

test "wait with no jobs succeeds and rejects unknown specs" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();

    const none = [_][]const u8{"wait"};
    try testing.expectEqual(@as(u8, 0), builtinWait(Ctx{ .sh = &sh, .argv = &none, .stderr = -1 }));

    // With nothing running `wait -n` reports 127, like the reference shells.
    const next = [_][]const u8{ "wait", "-n" };
    try testing.expectEqual(@as(u8, 127), builtinWait(Ctx{ .sh = &sh, .argv = &next, .stderr = -1 }));

    const missing = [_][]const u8{ "wait", "%9" };
    try testing.expectEqual(@as(u8, 127), builtinWait(Ctx{ .sh = &sh, .argv = &missing, .stderr = -1 }));

    const bogus_pid = [_][]const u8{ "wait", "2147483" };
    try testing.expectEqual(@as(u8, 127), builtinWait(Ctx{ .sh = &sh, .argv = &bogus_pid, .stderr = -1 }));

    // Out-of-range and group-wide numbers must never reach `waitpid(0, ...)`.
    const huge = [_][]const u8{ "wait", "99999999999" };
    try testing.expectEqual(@as(u8, 127), builtinWait(Ctx{ .sh = &sh, .argv = &huge, .stderr = -1 }));

    const zero = [_][]const u8{ "wait", "0" };
    try testing.expectEqual(@as(u8, 127), builtinWait(Ctx{ .sh = &sh, .argv = &zero, .stderr = -1 }));
}

test "wait blocks on a named job and reports its status" {
    // A script keeps the job `wait %1` reported until the line ends (where
    // `reapCoprocs` sweeps it); with `-c` it goes at once. A job that finished
    // before `wait` ran is still found (only a fork drops it), as in Bash.
    for ([_]bool{ false, true }) |command_string| {
        for ([_]bool{ false, true }) |pre_reap| {
            var sh = try Shell.initBare(std.testing.allocator);
            defer sh.deinit();
            sh.command_string = command_string;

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
            _ = try sh.jobs.add(testing.allocator, launched.pgid, launched.pids, "sh -c exit 7", false);

            if (pre_reap) {
                while (sh.jobs.findById(1).?.state != .done) {
                    try testing.expect(sh.waitJobEvent());
                }
            }
            const argv = [_][]const u8{ "wait", "%1" };
            const ctx = Ctx{ .sh = &sh, .argv = &argv, .stderr = -1 };
            if (command_string) {
                try testing.expectEqual(@as(u8, 7), builtinWait(ctx));
                try testing.expectEqual(@as(usize, 0), sh.jobs.count());
                continue;
            }
            // A script keeps the job after the first `wait %1`; the second
            // reports it again and drops it, as Bash does.
            try testing.expectEqual(@as(u8, 7), builtinWait(ctx));
            try testing.expectEqual(@as(usize, 1), sh.jobs.count());
            try testing.expectEqual(@as(u8, 7), builtinWait(ctx));
            try testing.expectEqual(@as(usize, 0), sh.jobs.count());
            try testing.expectEqual(@as(u8, 127), builtinWait(ctx));
        }
    }
}

test "collecting an exit reaps the zombie but leaves the job running until applied" {
    // `reapJobs` applies the kept exit, and so does `waitJobEvent` (what
    // `wait -n` blocks in), which must not wait in the kernel for it.
    for ([_]bool{ false, true }) |via_wait| {
        var sh = try Shell.initBare(std.testing.allocator);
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
    var sh = try Shell.initBare(std.testing.allocator);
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
    var sh = try Shell.initBare(std.testing.allocator);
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
    var sh = try Shell.initBare(std.testing.allocator);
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
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();

    {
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
        try testing.expect(std.mem.indexOf(u8, out, "31) SIGSYS\t34) SIGRTMIN\t") != null);
        try testing.expect(std.mem.endsWith(u8, out, "63) SIGRTMAX-1\t64) SIGRTMAX\t\n"));
    }
    {
        const argv = [_][]const u8{ "kill", "-l", "200" };
        try testing.expectEqual(@as(u8, 1), builtinKill(Ctx{ .sh = &sh, .argv = &argv, .stdout = -1, .stderr = -1 }));
    }
}

test "local and readonly builtins" {
    var sh = try Shell.initBare(std.testing.allocator);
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
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();

    const colon = [_][]const u8{ ":", "ignored" };
    try testing.expectEqual(@as(u8, 0), builtinNoop(Ctx{ .sh = &sh, .argv = &colon }));

    const no_args = [_][]const u8{"exec"};
    try testing.expectEqual(@as(u8, 0), builtinExec(Ctx{ .sh = &sh, .argv = &no_args, .stderr = -1 }));

    const missing = [_][]const u8{ "exec", "definitely-not-a-real-binary-xyz" };
    try testing.expectEqual(@as(u8, 127), builtinExec(Ctx{ .sh = &sh, .argv = &missing, .stderr = -1 }));
}

test "exit keeps the low eight bits and rejects non-numbers" {
    try testing.expectEqual(@as(?u8, 0), exitStatus("256"));
    try testing.expectEqual(@as(?u8, 255), exitStatus("-1"));
    try testing.expectEqual(@as(?u8, 3), exitStatus(" 3 "));
    try testing.expectEqual(@as(?u8, 4), exitStatus("+4"));
    try testing.expectEqual(@as(?u8, null), exitStatus("abc"));
    try testing.expectEqual(@as(?u8, null), exitStatus("-"));
    try testing.expectEqual(@as(?u8, null), exitStatus("99999999999999999999"));

    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    const argv = [_][]const u8{ "exit", "nope" };
    try testing.expectEqual(@as(u8, 2), builtinExit(Ctx{ .sh = &sh, .argv = &argv, .stderr = -1 }));
    try testing.expect(sh.should_exit);
    try testing.expectEqual(@as(u8, 2), sh.exit_code);
}

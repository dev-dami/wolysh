//! `fg`, `bg` and `wait`.

const std = @import("std");
const validName = @import("../base/names.zig").validName;
const proc = @import("../base/proc.zig");
const jobs = @import("../shell/jobs.zig");
const builtins = @import("../exec/builtin.zig");
const testShell = @import("../testing.zig").shell;

const common = @import("common.zig");
const Ctx = builtins.Ctx;
const testing = std.testing;

// --- jobs ------------------------------------------------------------------

/// Resolves a job spec; no spec means the current job (`%+`).
pub fn resolveJob(ctx: Ctx, spec: ?[]const u8) ?*jobs.Job {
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

pub fn builtinFg(ctx: Ctx) u8 {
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

pub fn builtinBg(ctx: Ctx) u8 {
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
pub fn exitsCollected(job: *const jobs.Job) bool {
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

/// What `wait` options left: `-n`, the `-p` variable and where the ids start.
const WaitArgs = struct {
    next: bool = false,
    pid_var: ?[]const u8 = null,
    first: usize = 1,
};

/// `-n` returns the next job to finish; `-p VAR` stores the pid it waited
/// for; `-f` waits for termination, which is what plain `wait` does here.
/// Null once an error has been reported (the status is in `status`).
fn parseWaitArgs(ctx: Ctx, status: *u8) ?WaitArgs {
    var parsed: WaitArgs = .{};
    while (parsed.first < ctx.argv.len) {
        const arg = ctx.argv[parsed.first];
        if (std.mem.eql(u8, arg, "--")) {
            parsed.first += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;
        parsed.first += 1;
        for (arg[1..], 0..) |flag, at| switch (flag) {
            'n' => parsed.next = true,
            'f' => {},
            'p' => {
                if (at + 2 < arg.len) {
                    parsed.pid_var = arg[at + 2 ..];
                } else if (parsed.first < ctx.argv.len) {
                    parsed.pid_var = ctx.argv[parsed.first];
                    parsed.first += 1;
                } else {
                    ctx.err("wsh: wait: -p: option requires an argument\n");
                    status.* = 2;
                    return null;
                }
                break;
            },
            else => {
                status.* = common.badOption(ctx, "wait", flag, "wait: usage: wait [-fn] [-p var] [id ...]\n");
                return null;
            },
        };
    }
    if (parsed.pid_var) |name| {
        if (!validName(name)) {
            ctx.errFmt("wsh: wait: `{s}': not a valid identifier\n", .{name});
            status.* = 2;
            return null;
        }
        _ = ctx.sh.unsetVar(name);
    }
    return parsed;
}

/// `wait -n [id ...]`: the status of the next of those jobs (any job without
/// ids) to finish, 127 when none is left.
fn waitNext(ctx: Ctx, specs: []const []const u8, pid_var: ?[]const u8) u8 {
    var selected: std.ArrayList(u32) = .empty;
    const arena = ctx.sh.scratch();
    for (specs) |spec| {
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

/// A bare `wait` discards the statuses of every finished job, as Bash does
/// (POSIX allows it): `wait $pid` afterwards reports 127. A non-interactive
/// shell keeps the `$!` job, unless it had already been reported, so
/// `wait $!` still works.
fn waitAll(ctx: Ctx) u8 {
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

/// `wait NUMBER`: a bare number is always a pid (a job's or a raw child's),
/// never a job id: that takes `%N`, as in Bash.
fn waitNumber(ctx: Ctx, spec: []const u8, pid_var: ?[]const u8) u8 {
    const number = std.fmt.parseInt(i32, spec, 10) catch {
        ctx.errFmt("wsh: wait: {s}: no such job\n", .{spec});
        return 127;
    };
    if (number <= 0) {
        ctx.errFmt("wsh: wait: {s}: not a child of this shell\n", .{spec});
        return 127;
    }
    if (pid_var) |name| ctx.sh.setVar(name, .{ .int = number }) catch {};
    if (jobForPid(ctx, number)) |job| return waitJob(ctx, job);
    // Bash does not wait for a disowned job's process: 0 at once.
    if (std.mem.indexOfScalar(i32, ctx.sh.jobs.disowned.items, number) != null) return 0;
    if (ctx.sh.jobs.finishedStatus(number)) |remembered| return remembered;
    if (proc.waitPid(number, 0)) |st| return st.exitCode();
    ctx.errFmt("wsh: wait: pid {d} is not a child of this shell\n", .{number});
    return 127;
}

pub fn builtinWait(ctx: Ctx) u8 {
    ctx.sh.reapJobs();
    // A finished job stays until something forks or a `wait` reports it, as
    // in Bash: `wait -n %1; wait %2` still finds job 2's status. The forks
    // that drop jobs (`reapForCommandString`) cover `sleep 1; wait %1`.
    var status: u8 = 0;
    const args = parseWaitArgs(ctx, &status) orelse return status;
    const specs = ctx.argv[args.first..];
    if (args.next) return waitNext(ctx, specs, args.pid_var);
    if (specs.len == 0) return waitAll(ctx);

    for (specs) |spec| {
        if (isDigits(spec)) {
            status = waitNumber(ctx, spec, args.pid_var);
            continue;
        }
        const job = resolveJob(ctx, spec) orelse {
            ctx.errFmt("wsh: wait: {s}: no such job\n", .{spec});
            status = 127;
            continue;
        };
        if (args.pid_var) |name| ctx.sh.setVar(name, .{ .int = job.last_pid }) catch {};
        status = waitJob(ctx, job);
    }
    // A script keeps the jobs it waited for until the line ends (`runList`
    // sweeps them there), as Bash does; with `-c` or interactively they go now.
    if (ctx.sh.interactive or ctx.sh.command_string) ctx.sh.jobs.sweepNow(ctx.sh.gpa);
    return status;
}

test "wait with no jobs succeeds and rejects unknown specs" {
    var sh = try testShell();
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
            var sh = try testShell();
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

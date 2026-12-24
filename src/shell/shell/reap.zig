//! Collects children that ended in the background, and reports them.

const std = @import("std");
const os = @import("../../base/os.zig");
const sys = @import("../../base/sys.zig");
const jobs = @import("../jobs.zig");
const proc = @import("../../base/proc.zig");
const shell = @import("../shell.zig");

const linux = os.linux;

const Shell = shell.Shell;

/// Reaps finished and stopped background jobs without blocking.
pub fn reapJobs(self: *Shell) void {
    self.reapJobStates(false);
    self.forgetFinishedCoprocs();
    self.reapDisowned();
}

/// Reaps the processes of disowned jobs that have exited, as Bash does.
pub fn reapDisowned(self: *Shell) void {
    const list = &self.jobs.disowned;
    var i: usize = 0;
    while (i < list.items.len) {
        const pid = list.items[i];
        var wstatus: u32 = 0;
        const rc = linux.waitpid(pid, &wstatus, linux.W.NOHANG);
        switch (linux.errno(rc)) {
            .INTR => continue,
            .SUCCESS => {
                if (rc == 0) {
                    i += 1;
                    continue;
                }
                // Bash runs the CHLD trap for this exit too.
                proc.countReaped(proc.decode(wstatus));
                // Bash keeps no status for a disowned job: `wait $pid`
                // reports 0, as it does while the process still runs.
                self.jobs.rememberPid(pid, 0);
            },
            // Reaped elsewhere (`wait $pid`) or not ours any more.
            else => {},
        }
        _ = list.swapRemove(i);
    }
}

/// `reapJobs` without the coprocess cleanup, optionally leaving the
/// foreground job to its own wait.
pub fn reapJobStates(self: *Shell, skip_foreground: bool) void {
    for (self.jobs.jobs.items) |*job| {
        if (job.state == .done or (skip_foreground and job.foreground)) continue;
        self.reapJobState(job);
    }
}

/// Collects whatever `job`'s processes have to report, without blocking.
pub fn reapJobState(self: *Shell, job: *jobs.Job) void {
    var any_stopped = false;

    for (job.pids, 0..) |pid, idx| {
        if (pid == 0) continue;
        const st = takeExit(job, idx, linux.W.NOHANG | self.stopReports()) orelse continue;
        switch (st.kind) {
            .exited, .signaled => endProcess(job, idx, st),
            .stopped => {
                any_stopped = true;
                job.signal = st.sig;
            },
            .continued => {},
        }
    }

    var all_gone = true;
    for (job.pids) |pid| {
        if (pid != 0) {
            all_gone = false;
            break;
        }
    }
    if (all_gone) {
        job.state = .done;
    } else if (any_stopped and job.state != .stopped) {
        self.jobs.markStopped(job);
    }
}

/// A shell without a terminal tells about a background job a signal
/// killed after its next foreground wait, as Bash's
/// `notify_of_job_status` does: `NAME: line N: 4242 Killed  sleep 5`.
/// The job is then marked reported, so it leaves the table at the next
/// sweep. Jobs that ended normally stay unreported, as in Bash.
pub fn notifyKilledJobs(self: *Shell) void {
    if (self.interactive or self.final_exec or self.quiet_notices or self.jobs.count() == 0) return;
    self.reapJobStates(true);
    for (self.jobs.jobs.items) |*job| {
        if (job.foreground or job.state != .done or job.notified or job.signal == null) continue;
        self.reportKilled(job);
    }
}

/// Reports one finished background job a signal killed, in a shell
/// without a terminal, and marks it reported. Bash says nothing for
/// SIGINT, SIGPIPE and SIGTERM, nor for a signal the shell traps.
pub fn reportKilled(self: *Shell, job: *jobs.Job) void {
    if (self.interactive) return;
    const sig = job.signal orelse return;
    job.notified = true;
    if (self.quiet_notices) return;
    if (sig == 2 or sig == 13 or sig == 15 or self.getTrap(sig) != null) return;
    self.writeKilledNotice(job);
}

/// Tells how a foreground job a signal killed ended, before it leaves
/// the table. Bash prints the bare signal name interactively, and for
/// SIGTERM or a trapped signal in a script; otherwise a script gets the
/// `NAME: line N: 4242 Killed  cmd` notice. SIGINT and SIGPIPE are
/// silent.
pub fn reportForegroundSignal(self: *Shell, job: *jobs.Job) void {
    const sig = job.signal orelse return;
    job.state = .done;
    // Bash exec'd this command, so its own parent reports the signal.
    if (sig == 2 or sig == 13 or self.final_exec or self.quiet_notices) return;
    if (self.interactive or sig == 15 or self.getTrap(sig) != null) {
        var buf: [64]u8 = undefined;
        const core: []const u8 = if (job.core) " (core dumped)" else "";
        const line = std.fmt.bufPrint(&buf, "{s}{s}\n", .{ jobs.signalDescription(sig), core }) catch return;
        sys.writeStr(self.default_err, line);
        return;
    }
    self.writeKilledNotice(job);
}

/// A script or `-c` text has run to its end: Bash reads past its last
/// line, so a pending notice names the line after it.
/// `exit` ends the shell without reading on, so it reports nothing.
pub fn notifyAtEnd(self: *Shell, text: []const u8) void {
    if (self.should_exit) return;
    var lines: usize = std.mem.count(u8, text, "\n");
    if (text.len != 0 and text[text.len - 1] != '\n') lines += 1;
    self.current_line = @intCast(@min(lines + 1, std.math.maxInt(u32)));
    self.notice_line = self.current_line;
    self.notifyKilledJobs();
}

pub fn writeKilledNotice(self: *Shell, job: *const jobs.Job) void {
    var buf: [4096]u8 = undefined;
    var name = if (self.script_name.len != 0) self.script_name else "wsh";
    // A function a `-c` text defines has no source file, and Bash names
    // it `environment` while one runs.
    if (self.command_string and self.call_depth > 0) name = "environment";
    // Bash does not print `0` for a line number.
    const prefix = std.fmt.bufPrint(&buf, "{s}: line {d}: ", .{ name, @max(if (self.notice_line != 0) self.notice_line else self.current_line, 1) }) catch return;
    const line = jobs.formatJob(buf[prefix.len..], job, ' ', .notice);
    sys.writeStr(self.default_err, buf[0 .. prefix.len + line.len]);
}

/// Takes the kernel's exit status of background processes that have
/// finished, so they do not stay zombies, but leaves the jobs as they
/// were: the status waits in `Job.exits` until `reapJobs` or a wait
/// applies it. Bash reaps in its SIGCHLD handler the same way and only
/// marks a job done, reports it and unsets a coprocess's variables at its
/// own later points, which stay where they are. Called before forks.
pub fn collectExits(self: *Shell) void {
    self.reapDisowned();
    for (self.jobs.jobs.items) |*job| {
        if (job.state == .done or job.foreground or job.exits.len != job.pids.len) continue;
        for (job.pids, job.exits) |pid, *slot| {
            if (pid == 0 or slot.* != null) continue;
            // No stop or continue reports: those stay for `reapJobs`.
            const st = proc.waitPid(pid, linux.W.NOHANG) orelse continue;
            slot.* = .{ .status = st.exitCode(), .signal = if (st.kind == .signaled) st.sig else null, .core = st.core };
        }
    }
}

/// Records that `job.pids[idx]` ended: the job's status when it is the
/// last process, and the process's own end for the long listings.
pub fn endProcess(job: *jobs.Job, idx: usize, st: proc.Status) void {
    const signal: ?u32 = if (st.kind == .signaled) st.sig else null;
    if (idx + 1 == job.pids.len) {
        job.status = st.exitCode();
        job.signal = signal;
        job.core = st.core;
    }
    if (idx < job.exits.len) job.exits[idx] = .{ .status = st.exitCode(), .signal = signal, .core = st.core };
    job.pids[idx] = 0;
}

/// The status of `job.pids[idx]`: the exit `collectExits` kept, else
/// what `waitpid` with `flags` returns.
pub fn takeExit(job: *jobs.Job, idx: usize, flags: u32) ?proc.Status {
    if (idx < job.exits.len) {
        if (job.exits[idx]) |kept| {
            job.exits[idx] = null;
            if (kept.signal) |sig| return .{ .kind = .signaled, .sig = sig, .core = kept.core };
            return .{ .kind = .exited, .code = kept.status };
        }
    }
    return proc.waitPid(job.pids[idx], flags);
}

/// `takeExit` for the foreground job this process just started: a
/// process the kernel already reaped counts as gone rather than as
/// still running, or the wait would never end.
pub fn takeForegroundExit(job: *jobs.Job, idx: usize, flags: u32) ?proc.Status {
    if (idx < job.exits.len and job.exits[idx] != null) return takeExit(job, idx, flags);
    return proc.waitOwnChild(job.pids[idx], flags);
}

/// An exit `collectExits` kept, as the event `waitpid(-1)` would give.
pub fn takeAnyExit(self: *Shell) ?proc.ChildEvent {
    for (self.jobs.jobs.items) |*job| {
        if (job.exits.len != job.pids.len) continue;
        for (job.exits, 0..) |slot, idx| {
            if (slot == null or job.pids[idx] == 0) continue;
            const pid = job.pids[idx];
            return .{ .pid = pid, .status = takeExit(job, idx, 0).? };
        }
    }
    return null;
}

/// With `-c` and no job control (`set -m`), Bash drops a finished job
/// from the table as soon as it is reaped, so `jobs`, `wait %N` and
/// `kill %N` no longer find it (a script file keeps it until it has been
/// reported). `wait $pid` still reports its remembered status. This reaps
/// and drops; the job builtins call it first, and pipelines and `$(...)`
/// call it before forking, since a forked stage cannot reap the shell's
/// children and would still see the finished jobs as running. Any other
/// shell only collects the exits there (`collectExits`).
pub fn reapForCommandString(self: *Shell) void {
    self.reapDisowned();
    if (self.jobs.count() == 0) return;
    if (!self.command_string or self.interactive or self.job_control) return self.collectExits();
    self.reapJobs();
    // A job a signal killed stays until its notice is printed.
    for (self.jobs.jobs.items) |*job| {
        if (job.state == .done and job.signal == null) job.notified = true;
    }
    self.jobs.sweep(self.gpa);
}

/// A coprocess that has exited loses its `NAME` and `NAME_PID` variables
/// and the shell's ends of its pipes, as in Bash.
pub fn forgetFinishedCoprocs(self: *Shell) void {
    var i: usize = 0;
    while (i < self.coproc_list.items.len) {
        const entry = self.coproc_list.items[i];
        if (self.coprocAlive(entry.pid)) {
            i += 1;
            continue;
        }
        _ = self.coproc_list.orderedRemove(i);
        defer self.gpa.free(entry.name);
        var buf: [256]u8 = undefined;
        const pid_name = std.fmt.bufPrint(&buf, "{s}_PID", .{entry.name}) catch continue;
        // A newer coprocess under the same name owns the variables now.
        const current = (self.vars.get(pid_name) orelse continue).asInt() orelse continue;
        if (current != entry.pid) continue;
        if (self.vars.get(entry.name)) |ends| switch (ends) {
            .list => |items| for (items) |item| {
                const number = item.asInt() orelse continue;
                if (number > 2) sys.closeFd(@intCast(number));
            },
            else => {},
        };
        _ = self.unsetVar(entry.name);
        _ = self.unsetVar(pid_name);
    }
}

/// Reaps finished jobs when a coprocess is running, so an exited one
/// drops its variables. Callers pick the points where Bash reaps. A
/// script also drops the jobs `wait %N` has reported here, as Bash's
/// `cleanup_dead_jobs` does, so they stay findable only until then.
pub fn reapCoprocs(self: *Shell) void {
    if (self.coproc_list.items.len != 0) self.reapJobs();
    if (!self.interactive) self.jobs.sweep(self.gpa);
}

pub fn coprocAlive(self: *const Shell, pid: i32) bool {
    for (self.jobs.jobs.items) |job| {
        if (job.last_pid == pid) return job.state != .done;
    }
    return false;
}

/// Remembers a coprocess so its variables go when it exits.
pub fn trackCoproc(self: *Shell, name: []const u8, pid: i32) !void {
    const owned = try self.gpa.dupe(u8, name);
    errdefer self.gpa.free(owned);
    try self.coproc_list.append(self.gpa, .{ .name = owned, .pid = pid });
}

/// Block in the kernel until a child changes state, preserving statuses
/// for jobs other than the one a caller is waiting for.
pub fn waitJobEvent(self: *Shell) bool {
    const continued: u32 = if (self.job_control) linux.W.CONTINUED else 0;
    const event = self.takeAnyExit() orelse proc.waitAny(self.stopReports() | continued) orelse return false;
    for (self.jobs.jobs.items) |*job| {
        for (job.pids, 0..) |*pid, index| {
            if (pid.* != event.pid) continue;
            const status = event.status;
            switch (status.kind) {
                .exited, .signaled => {
                    endProcess(job, index, status);
                    var alive = false;
                    for (job.pids) |candidate| {
                        if (candidate != 0) alive = true;
                    }
                    if (!alive) job.state = .done;
                },
                .stopped => {
                    job.signal = status.sig;
                    if (job.state != .stopped) self.jobs.markStopped(job);
                },
                .continued => job.state = .running,
            }
            return true;
        }
    }
    return true;
}

/// Prints a line for every job that finished since the last call, as
/// Bash does before a prompt: `[1]+  Done                    sleep 1`.
/// Every line is written before the reported jobs are dropped, so each
/// keeps the mark it had when it finished.
pub fn notifyFinishedJobs(self: *Shell, fd: i32) void {
    self.printFinishedJobs(fd, null);
    self.jobs.sweep(self.gpa);
}

/// The lines of `notifyFinishedJobs` for every job but `skip`, without
/// dropping any job, so pointers into the table stay valid.
pub fn printFinishedJobs(self: *Shell, fd: i32, skip: ?*const jobs.Job) void {
    for (self.jobs.jobs.items) |*job| {
        if (job.state != .done or job.notified or job == skip) continue;
        job.notified = true;
        var buf: [4096]u8 = undefined;
        sys.writeStr(fd, jobs.formatJob(&buf, job, self.jobs.marker(job), .short));
    }
}

/// `set -b` in an interactive shell with job control: a finished job is
/// reported as soon as the shell sees it end, not at the next prompt.
pub fn notifiesAtOnce(self: *const Shell) bool {
    return self.options.notify and self.interactive and self.job_control;
}

/// `set -b` while the editor waits for a key: reaps the jobs that ended
/// and tells whether any has a line `notifyFinishedJobs` would print.
pub fn finishedUnreported(self: *Shell) bool {
    if (!self.notifiesAtOnce()) return false;
    self.reapJobs();
    for (self.jobs.jobs.items) |job| {
        if (job.state == .done and !job.notified) return true;
    }
    return false;
}

/// Reports the jobs that ended before the foreground command was started:
/// `collectExits` has their status, so no wait will see them end.
pub fn reportCollected(self: *Shell, waited: *jobs.Job) void {
    var any = false;
    for (self.jobs.jobs.items) |*other| {
        if (other == waited or other.exits.len == 0) continue;
        const collected = for (other.exits) |slot| {
            if (slot != null) break true;
        } else false;
        if (!collected) continue;
        self.reapJobState(other);
        any = true;
    }
    if (any) self.printFinishedJobs(2, waited);
}

/// Blocks until any child changes state, leaving it unreaped (`WNOWAIT`)
/// unless it belongs to another job: then that job is reaped and, when
/// it is done, reported. False when the wait cannot tell (no children
/// left, or a child that no job owns), so the caller falls back to
/// waiting on its own pids alone.
pub fn awaitChildEvent(self: *Shell, waited: *jobs.Job) bool {
    var info = std.mem.zeroes(linux.siginfo_t);
    const stops: u32 = if (self.job_control) linux.W.STOPPED else 0;
    const rc = linux.waitid(.ALL, 0, &info, linux.W.EXITED | stops | linux.W.NOWAIT, null);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .INTR => return true,
        else => return false,
    }
    const pid = os.waitedPid(&info);
    if (std.mem.indexOfScalar(i32, waited.pids, pid) != null) return true;
    for (self.jobs.jobs.items) |*other| {
        if (other == waited or std.mem.indexOfScalar(i32, other.pids, pid) == null) continue;
        self.reapJobState(other);
        self.printFinishedJobs(2, waited);
        return true;
    }
    return false;
}

/// Records that a foreground job stopped and tells the user, as Bash
/// does on Ctrl-Z: `[1]+  Stopped                 sleep 10`.
pub fn reportStopped(self: *Shell, job: *jobs.Job) void {
    self.jobs.markStopped(job);
    job.notified = true;
    var buf: [4096]u8 = undefined;
    buf[0] = '\n';
    const line = jobs.formatJob(buf[1..], job, self.jobs.marker(job), .short);
    sys.writeStr(self.default_err, buf[0 .. line.len + 1]);
}

//! The terminal, and waiting for the command in front.

const os = @import("../../base/os.zig");
const sys = @import("../../base/sys.zig");
const jobs = @import("../jobs.zig");
const proc = @import("../../base/proc.zig");
const shell = @import("../shell.zig");
const reap = @import("reap.zig");

const linux = os.linux;

const err_trap = shell.Shell.err_trap;
const exit_trap = shell.Shell.exit_trap;
const max_signal = shell.Shell.max_signal;
const Shell = shell.Shell;
const endProcess = reap.endProcess;
const takeForegroundExit = reap.takeForegroundExit;

/// Puts the shell in its own process group and takes over the terminal.
pub fn setupJobControl(self: *Shell, tty_fd: i32) void {
    if (!sys.isTty(tty_fd)) return;
    self.tty_fd = tty_fd;
    self.job_control = true;

    while (true) {
        const fg = sys.tcgetpgrp(tty_fd) orelse break;
        const mine = sys.getpgid(0) orelse break;
        if (fg == mine) break;
        proc.signalGroup(mine, .TTOU);
    }
}

/// After a foreground job, as Bash's `wait_for`: a job that stopped or
/// died of a signal (an editor on Ctrl-Z, `stty raw` then `kill -9`)
/// may have left the terminal raw, so the saved modes go back; one that
/// exited normally changed them on purpose (`stty -echo`), so they are
/// read again and kept. `fg` does not give a job back its own modes,
/// as in Bash: the program sets them again on SIGCONT.
pub fn settleTerminalModes(self: *Shell, job: *const jobs.Job, abnormal: bool) void {
    if (!self.interactive or !self.job_control or self.tty_fd < 0 or !job.foreground) return;
    if (abnormal) {
        if (self.tty_modes) |modes| sys.tcsetattr(self.tty_fd, modes);
    } else {
        self.tty_modes = sys.tcgetattr(self.tty_fd);
    }
}

pub fn giveTerminal(self: *Shell, pgid: i32) void {
    if (!self.job_control or self.tty_fd < 0) return;
    sys.tcsetpgrp(self.tty_fd, pgid);
}

pub fn takeTerminal(self: *Shell) void {
    if (!self.job_control or self.tty_fd < 0) return;
    sys.tcsetpgrp(self.tty_fd, self.shell_pgid);
}

pub const WaitOutcome = struct {
    status: u8,
    signal: ?u32 = null,
    stopped: bool = false,
    stopped_signal: ?u32 = null,
};

/// Waits for every process in a foreground job, handing it the terminal
/// first. Pids are zeroed as they are reaped, so a stopped job can be
/// resumed without losing track of the survivors. `wait`, `fg`,
/// `command NAME` and `parallel` use it.
pub fn waitForeground(self: *Shell, job: *jobs.Job) WaitOutcome {
    return self.waitJob(job, null);
}

/// `waitForeground` that also records each process's status, in pipeline
/// order, for PIPESTATUS and `set -o pipefail`.
pub fn waitForegroundStages(self: *Shell, job: *jobs.Job, statuses: ?[]u8) WaitOutcome {
    return self.waitJob(job, statuses);
}

/// The `waitpid` flags that ask for stop reports. Only a shell with job
/// control asks, as in Bash: without it (a script, `-c`, a subshell, a
/// `parallel` worker) a stopped child just stays stopped and is waited
/// on until it exits, so `kill -CONT` lets it finish with its own status.
/// Reporting the stop would also make this process SIGSTOP a group it
/// shares with an interactive shell, stopping the job again right after
/// that shell's `fg` sent SIGCONT.
pub fn stopReports(self: *const Shell) u32 {
    return if (self.job_control) linux.W.UNTRACED else 0;
}

/// Reads the terminal's modes once, while the shell still owns it in its
/// cooked state. Call this before a foreground job launches: a child that
/// runs `stty raw` and dies at once would otherwise be snapshotted raw.
pub fn captureTerminalModes(self: *Shell) void {
    if (self.tty_modes == null and self.interactive and self.job_control and self.tty_fd >= 0) {
        self.tty_modes = sys.tcgetattr(self.tty_fd);
    }
}

pub fn waitJob(self: *Shell, job: *jobs.Job, statuses: ?[]u8) WaitOutcome {
    // The first foreground job finds the terminal as the shell started
    // with it (the editor has left raw mode), which Bash reads when job
    // control starts.
    if (job.foreground) self.captureTerminalModes();
    self.giveTerminal(job.pgid);

    var last_status: u8 = job.status;
    var last_signal: ?u32 = job.signal;
    var stopped_signal: ?u32 = null;
    // Any process of the job, not just the last, as Bash's
    // `job_signal_status`.
    var signaled = false;
    const wait_flags = self.stopReports();
    // With `set -b` the wait also wakes for the other jobs, so one that
    // finishes meanwhile is reported at once, as Bash does.
    var watching = self.notifiesAtOnce();
    if (watching) self.reportCollected(job);

    while (true) {
        var reaped_any = false;
        const flags = wait_flags | @as(u32, if (watching) linux.W.NOHANG else 0);
        for (job.pids, 0..) |pid, idx| {
            if (pid == 0) continue;
            const st = takeForegroundExit(job, idx, flags) orelse continue;
            reaped_any = true;
            switch (st.kind) {
                .exited, .signaled => {
                    if (st.kind == .signaled) signaled = true;
                    if (idx + 1 == job.pids.len) {
                        last_status = st.exitCode();
                        last_signal = if (st.kind == .signaled) st.sig else null;
                    }
                    if (statuses) |out| {
                        if (idx < out.len) out[idx] = st.exitCode();
                    }
                    endProcess(job, idx, st);
                },
                .stopped => {
                    stopped_signal = st.sig;
                },
                .continued => {},
            }
            break;
        }

        if (stopped_signal) |sig| {
            // Stop the rest of the pipeline too, so the job is coherent.
            proc.signalGroup(job.pgid, .STOP);
            self.takeTerminal();
            self.settleTerminalModes(job, true);
            const status = 128 +% @as(u8, @intCast(@min(sig, 127)));
            if (statuses) |out| {
                for (job.pids, 0..) |pid, idx| {
                    if (pid != 0 and idx < out.len) out[idx] = status;
                }
            }
            return .{
                .status = status,
                .stopped = true,
                .stopped_signal = sig,
            };
        }

        if (!reaped_any) {
            var all_gone = true;
            for (job.pids) |pid| {
                if (pid != 0) {
                    all_gone = false;
                    break;
                }
            }
            if (all_gone) break;
            if (watching) watching = self.awaitChildEvent(job);
        }
    }

    self.takeTerminal();
    self.settleTerminalModes(job, signaled);
    // Bash reaps every finished child while it waits for a foreground
    // one, so a coprocess that exited meanwhile loses its variables here.
    // The sweep of reported jobs waits for the caller: dropping a job
    // here would move `job` in the table under it.
    if (self.coproc_list.items.len != 0) self.reapJobs();
    self.notifyKilledJobs();
    // Ctrl-C reached the job, not the shell; stop the command line too,
    // unless the user trapped SIGINT.
    if (self.interactive and last_signal == @intFromEnum(linux.SIG.INT) and self.getTrap(@intFromEnum(linux.SIG.INT)) == null) {
        self.interrupted = true;
    }
    return .{ .status = last_status, .signal = last_signal };
}

/// True when the external command `stage`, the last command of `-c`
/// (`exec_candidate`), may replace the shell, as Bash decides in
/// `should_suppress_fork` once the command runs: no EXIT or ERR trap,
/// even an ignoring one, and no signal with a handler (a signal
/// `trap ''` ignores stays ignored across `execve`). The command must
/// run on the shell's own descriptors, as it has no redirections.
/// True when an asynchronous command with `redirects` keeps the shell's
/// standard input: job control is on, or the input is already a pipe or
/// a redirection (`{ cmd & } <file`, `cmd <file &`). Otherwise it reads
/// /dev/null, as POSIX asks and Bash does.
pub fn asyncKeepsStdin(self: *const Shell, redirects: []const proc.Redirection) bool {
    if (self.job_control or self.options.monitor) return true;
    return self.stdinRedirected(redirects);
}

/// Whether standard input, after `redirects`, differs from the input the
/// shell itself started with. A simple command's own redirection
/// (`f <file`, `eval 'cat &' <file`) sets `default_in` but does not
/// count, as in Bash, where only a compound command's redirection sets
/// `stdin_redir`: an asynchronous command inside `f` reads /dev/null and
/// leaves the file to `f`'s foreground readers.
pub fn stdinRedirected(self: *const Shell, redirects: []const proc.Redirection) bool {
    if (self.stdin_redirected) return true;
    for (redirects) |redirect| {
        if (redirect.target == 0) return true;
    }
    return false;
}

pub fn mayExecInPlace(self: *const Shell, stage: proc.Stage) bool {
    if (!self.exec_candidate) return false;
    // Bash execs even with background jobs still running, which leaves
    // them to a program that will never reap them: they stay zombies
    // once they exit. Keeping the fork lets this shell reap them.
    if (self.jobs.hasLiveProcesses()) return false;
    if (stage.exec == null or stage.child_fn != null) return false;
    if (stage.redirects.len != 0 and !self.subshell_process) return false;
    if (stage.stdio.in != 0 or stage.stdio.out != 1 or stage.stdio.err != 2) return false;
    if (self.traps[exit_trap] != null or self.traps[err_trap] != null) return false;
    for (self.traps[1 .. max_signal + 1]) |trap| {
        if (trap != null and trap.?.len != 0) return false;
    }
    return true;
}

/// Bash execs the last command of `-c` when it is an external one: the
/// program takes over the shell's process, so its parent sees its exit
/// or signal directly and its `$PPID` is the shell's parent. Returns
/// only when `execve` fails, with the status a child would have had.
pub fn execInPlace(self: *Shell, stage: proc.Stage) u8 {
    self.final_exec = true;
    return proc.execInPlace(stage);
}

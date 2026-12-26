//! One bounded runner for the helper programs the interactive layer asks for
//! text: the command-not-found handler, `zig build -l` and the option lists of
//! the generic completion helper. None of them may freeze the prompt or leave
//! a process behind.
//!
//! The child leads its own process group (`setpgid` in the child, via
//! `proc.launch`). Its output is read with `poll` until EOF, the size cap or
//! the deadline. Then the leader is waited for with `WNOHANG` until the
//! deadline, and the whole group is killed with SIGKILL and the leader reaped,
//! so a helper that closed stdout, flooded it, or exited and left a descendant
//! holding the pipe is still gone by the deadline. There is no blocking
//! `waitpid` before the kill.
//!
//! `Background` runs one the shell does not wait for at all (`zig build -l`
//! and `zig build --help` for Tab): see its comment.

const std = @import("std");
const os = @import("os.zig");
const linux = os.linux;
const proc = @import("proc.zig");
const sys = @import("sys.zig");

pub const Options = struct {
    /// Milliseconds the whole run may take.
    timeout_ms: i64,
    /// Output past this many bytes stops the read; the helper then has until
    /// the deadline to exit on its own.
    max_output: usize,
    /// Send stderr to the output rather than /dev/null.
    merge_stderr: bool = false,
};

pub fn monotonicMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

/// Runs `path` with `argv` and `envp`, stdin on /dev/null, and returns what it
/// printed, cut at `max_output`. Null when it cannot start or does not exit
/// by the deadline (it and its group are killed then).
pub fn run(
    arena: std.mem.Allocator,
    path: []const u8,
    argv: []const []const u8,
    envp: [*:null]const ?[*:0]const u8,
    options: Options,
) ?[]const u8 {
    // With SIGCHLD ignored (or SA_NOCLDWAIT set) the kernel reaps the leader
    // the moment it exits, so its pid, and the group id, would stop being
    // ours before the kill. Keep it a zombie for the whole call.
    var saved: linux.Sigaction = undefined;
    // A failed query leaves `saved` undefined, so return before any field of
    // it is read.
    if (!chld_query(&saved)) return null;
    const swapped = switch (prepareChld(
        true,
        saved.handler.handler == linux.SIG.IGN or saved.flags & linux.SA.NOCLDWAIT != 0,
        setChldDefault,
    )) {
        // Auto-reaping cannot be ruled out or switched off: launching would
        // let the kernel reap the leader before the kill, so the helper is
        // unavailable instead.
        .unavailable => return null,
        .unchanged => false,
        .swapped => true,
    };
    defer if (swapped) {
        _ = linux.sigaction(.CHLD, &saved, null);
    };
    return runLeader(arena, path, argv, envp, options);
}

/// Reads the current SIGCHLD action into `out`; false when the query fails.
/// A variable so a test can make the real query path fail.
var chld_query: *const fn (*linux.Sigaction) bool = queryChld;

fn queryChld(out: *linux.Sigaction) bool {
    return linux.errno(linux.sigaction(.CHLD, null, out)) == .SUCCESS;
}

const ChldPlan = enum { unchanged, swapped, unavailable };

/// Decides what to do about the SIGCHLD disposition: leave it when it is
/// known not to auto-reap, switch it to the default when it does, and give up
/// when it cannot be read or cannot be switched.
fn prepareChld(query_ok: bool, auto_reaps: bool, set_default: *const fn () bool) ChldPlan {
    if (!query_ok) return .unavailable;
    if (!auto_reaps) return .unchanged;
    return if (set_default()) .swapped else .unavailable;
}

fn setChldDefault() bool {
    var dfl = std.mem.zeroes(linux.Sigaction);
    dfl.handler = .{ .handler = linux.SIG.DFL };
    return linux.errno(linux.sigaction(.CHLD, &dfl, null)) == .SUCCESS;
}

fn runLeader(
    arena: std.mem.Allocator,
    path: []const u8,
    argv: []const []const u8,
    envp: [*:null]const ?[*:0]const u8,
    options: Options,
) ?[]const u8 {
    const null_fd = sys.openRead("/dev/null") orelse return null;
    defer sys.closeFd(null_fd);
    // stderr gets its own descriptor opened for writing: a helper that
    // prints diagnostics must not get EBADF from a read-only /dev/null.
    const err_fd = sys.openWrite("/dev/null", true) orelse return null;
    defer sys.closeFd(err_fd);
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return null;
    var read_open = true;
    defer if (read_open) sys.closeFd(fds[0]);

    const launched = startLeader(arena, path, argv, envp, .{
        .in = null_fd,
        .out = fds[1],
        .err = if (options.merge_stderr) fds[1] else err_fd,
    });
    sys.closeFd(fds[1]);
    const leader = launched orelse return null;

    const deadline = monotonicMs() + options.timeout_ms;
    var output: std.ArrayList(u8) = .empty;
    const stopped = readOutput(arena, fds[0], deadline, options.max_output, &output);
    sys.closeFd(fds[0]);
    read_open = false;

    const exited = waitBy(leader.pids[0], leader.pgid, deadline);
    if (!exited or !stopped) return null;
    return output.items;
}

/// Starts the helper in its own process group on `stdio`. Null when it
/// could not be started.
fn startLeader(
    arena: std.mem.Allocator,
    path: []const u8,
    argv: []const []const u8,
    envp: [*:null]const ?[*:0]const u8,
    stdio: proc.Stdio,
) ?proc.Launched {
    const exec = arena.create(proc.Exec) catch return null;
    exec.* = .{
        .path = (arena.dupeZ(u8, path) catch return null).ptr,
        .argv = proc.buildArgv(arena, argv) catch return null,
        .envp = envp,
    };
    return proc.launch(arena, &.{.{ .exec = exec, .stdio = stdio }}, .{ .new_group = true }) catch null;
}

/// Reads the helper's output from `fd` into `output` until it closes, the
/// output is full or `deadline` passes. True when it ended by closing or
/// filling up, not by running out of time.
fn readOutput(arena: std.mem.Allocator, fd: i32, deadline: i64, max_output: usize, output: *std.ArrayList(u8)) bool {
    var buf: [4096]u8 = undefined;
    while (true) {
        const remaining = deadline - monotonicMs();
        if (remaining <= 0) return false;
        var poll_fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const ready = linux.poll(&poll_fds, 1, @intCast(remaining));
        const err = linux.errno(ready);
        if (err == .INTR) continue;
        if (err != .SUCCESS) return false;
        if (ready == 0) continue;
        const n = sys.readSome(fd, &buf) orelse return false;
        if (n == 0) return true;
        // Keep what still fits of this chunk, then stop reading.
        const room = max_output -| output.items.len;
        output.appendSlice(arena, buf[0..@min(n, room)]) catch return false;
        if (n > room) return true;
    }
}

/// Waits for the leader `pid` with `WNOHANG` until `deadline` (monotonic ms).
/// Then the whole group `pgid` is killed, so a descendant that outlived the
/// leader goes too, and the leader is reaped. The leader is only reaped after
/// the kill, so its group id cannot have been reused. True when the leader
/// exited on its own in time.
///
/// `run` keeps SIGCHLD from auto-reaping the leader, so `.lost` is only a
/// fallback (another thread or a failed sigaction).
///
/// Ownership rule: the group is only signalled while the leader is proven
/// ours, that is still running or left as a zombie by `WNOWAIT` (its pid, and
/// so the group id, cannot be reused until we reap it). If `waitid` fails for
/// any other reason (ECHILD when SIGCHLD is ignored or `trap '' CHLD` made the
/// kernel auto-reap it), the leader is gone and the pid may already belong to
/// someone else, so nothing is signalled and nothing is reaped.
fn waitBy(pid: i32, pgid: i32, deadline: i64) bool {
    var exited = false;
    while (true) {
        switch (leaderState(pid)) {
            .lost => return true,
            .zombie => {
                exited = true;
                break;
            },
            .running => {},
        }
        if (monotonicMs() >= deadline) break;
        const nap = linux.timespec{ .sec = 0, .nsec = 2_000_000 };
        _ = linux.nanosleep(&nap, null);
    }
    proc.signalGroup(pgid, .KILL);
    proc.signalProcess(pid, .KILL);
    _ = proc.waitPid(pid, 0);
    return exited;
}

const LeaderState = enum { running, zombie, lost };

/// `.zombie` when `pid` has exited and is left unreaped (`WNOWAIT`, so still
/// ours); `.lost` when `waitid` fails for a reason other than EINTR.
fn leaderState(pid: i32) LeaderState {
    var info = std.mem.zeroes(linux.siginfo_t);
    while (true) {
        const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS) return .lost;
        return if (os.waitedPid(&info) != 0) .zombie else .running;
    }
}

// --- in the background --------------------------------------------------------

/// A helper that runs while the shell goes on: started by `start`, read a
/// little at a time by `poll`, and ended by `stop`. Tab uses it for answers
/// that can take seconds (`zig build -l` on a cold cache), so the editor
/// never waits on them.
///
/// It runs under a supervisor that is not the shell's child
/// (`proc.launchSupervised`, a double fork): `wait`, `wait -n`, job reaping
/// and `parallel` can neither reap it nor wait for it, `jobs` and `$!` never
/// show it, and init reaps it, so it never becomes the shell's zombie. Its
/// exit is seen on a pidfd, and the helper's exit status arrives as a trailer
/// after its output (`splitTrailer`). The shell never signals the group by
/// its id, which may be reused once the supervisor is gone: it sends SIGTERM
/// through the supervisor's pidfd, and the supervisor kills its own group.
/// The shell does that when it exits (`stop`); if the shell dies by SIGKILL,
/// the supervisor sees the `alive` pipe close and kills the group, and its
/// alarm does at the limit.
pub const Background = struct {
    /// The leader and its group; 0 once it is done with.
    pid: i32,
    pidfd: i32,
    /// The process that started it; a forked subshell must not touch it.
    owner: i32,
    out_fd: i32,
    /// The write end of the pipe the supervisor watches: its EOF means the
    /// shell is gone.
    alive_fd: i32,
    /// Monotonic ms after which the group is killed and the run failed.
    deadline: i64,
    max_output: usize,
    output: std.ArrayList(u8) = .empty,
    eof: bool = false,
    exited: bool = false,
    /// Once `.done`: the helper's exit status, or null when the supervisor
    /// wrote none (it was killed, or the output was cut at `max_output`).
    status: ?u8 = null,

    pub const State = enum { running, done, failed };

    /// Starts `path` with stdin and stderr on /dev/null and stdout on a pipe.
    /// Null when it cannot start.
    pub fn start(
        arena: std.mem.Allocator,
        path: []const u8,
        argv: []const []const u8,
        envp: [*:null]const ?[*:0]const u8,
        limit_ms: i64,
        max_output: usize,
    ) ?Background {
        const null_fd = sys.openRead("/dev/null") orelse return null;
        defer sys.closeFd(null_fd);
        const err_fd = sys.openWrite("/dev/null", true) orelse return null;
        defer sys.closeFd(err_fd);
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return null;
        defer sys.closeFd(fds[1]);
        // Only our end is non-blocking; the helper's stdout blocks as usual.
        _ = linux.fcntl(fds[1], linux.F.SETFL, 0);
        const exec = arena.create(proc.Exec) catch return closed(fds[0]);
        exec.* = .{
            .path = (arena.dupeZ(u8, path) catch return closed(fds[0])).ptr,
            .argv = proc.buildArgv(arena, argv) catch return closed(fds[0]),
            .envp = envp,
        };
        const stage = proc.Stage{ .exec = exec, .stdio = .{ .in = null_fd, .out = fds[1], .err = err_fd } };
        var alive: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&alive, .{ .CLOEXEC = true })) != .SUCCESS) return closed(fds[0]);
        defer sys.closeFd(alive[0]);
        // The supervisor's alarm is for when the shell is gone: while it
        // lives, `poll` kills the whole group at the same deadline.
        const launched = proc.launchSupervised(stage, alive[0], @intCast(@max(limit_ms, 0))) catch {
            sys.closeFd(alive[1]);
            return closed(fds[0]);
        };
        return .{
            .pid = launched.pid,
            .pidfd = launched.pidfd,
            .owner = linux.getpid(),
            .out_fd = fds[0],
            .alive_fd = alive[1],
            .deadline = monotonicMs() + limit_ms,
            .max_output = max_output,
        };
    }

    fn closed(fd: i32) ?Background {
        sys.closeFd(fd);
        return null;
    }

    /// Whether this process started it; only the owner may poll or stop it.
    pub fn owned(self: *const Background) bool {
        return self.owner == linux.getpid();
    }

    /// Reads what is ready, waiting up to `wait_ms` for the run to finish.
    /// `.done` once the output reached EOF (or the cap) and the leader exited;
    /// `output` holds what it printed. `.failed` once the deadline passed: the
    /// group is killed.
    pub fn poll(self: *Background, gpa: std.mem.Allocator, wait_ms: i64) State {
        const until = @min(monotonicMs() + wait_ms, self.deadline);
        while (true) {
            if (!self.eof) self.drain(gpa);
            if (!self.exited) self.exited = pidfdReady(self.pidfd, 0);
            if (self.eof and self.exited) {
                const split = splitTrailer(self.output.items);
                self.output.shrinkRetainingCapacity(split.body.len);
                self.status = split.status;
                self.finish(false);
                return .done;
            }
            const now = monotonicMs();
            if (now >= self.deadline) {
                self.finish(true);
                return .failed;
            }
            if (now >= until) return .running;
            var fds: [2]linux.pollfd = undefined;
            var count: usize = 0;
            if (!self.eof) {
                fds[count] = .{ .fd = self.out_fd, .events = linux.POLL.IN, .revents = 0 };
                count += 1;
            }
            if (!self.exited) {
                fds[count] = .{ .fd = self.pidfd, .events = linux.POLL.IN, .revents = 0 };
                count += 1;
            }
            _ = linux.poll(&fds, @intCast(count), @intCast(until - now));
        }
    }

    fn drain(self: *Background, gpa: std.mem.Allocator) void {
        var buf: [4096]u8 = undefined;
        while (true) {
            const rc = linux.read(self.out_fd, &buf, buf.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => return,
                else => return self.closeOutput(),
            }
            if (rc == 0) return self.closeOutput();
            // Room for the trailer past the cap, so a full listing keeps it.
            const room = (self.max_output + trailer_max) -| self.output.items.len;
            self.output.appendSlice(gpa, buf[0..@min(rc, room)]) catch return self.closeOutput();
            // Past the cap the rest is dropped: closing our end lets the
            // helper's next write fail, and it exits.
            if (rc > room) return self.closeOutput();
        }
    }

    fn closeOutput(self: *Background) void {
        if (self.eof) return;
        sys.closeFd(self.out_fd);
        self.eof = true;
    }

    /// With `kill`, asks the supervisor to kill its group, so a descendant
    /// that outlived the leader goes too. The request goes through the
    /// supervisor's pidfd, never to the group id: once the supervisor has
    /// exited that id may name an unrelated group, and the supervisor killed
    /// its own group on the way out. A supervisor that is gone gets nothing
    /// (ESRCH). Releases both descriptors.
    fn finish(self: *Background, kill: bool) void {
        if (kill) {
            _ = linux.pidfd_send_signal(self.pidfd, .TERM, null, 0);
            // The program may have stopped its whole group, supervisor
            // included: the pending request needs it running.
            _ = linux.pidfd_send_signal(self.pidfd, .CONT, null, 0);
        }
        self.closeOutput();
        sys.closeFd(self.pidfd);
        sys.closeFd(self.alive_fd);
        self.pid = 0;
    }

    /// Ends a run that is still going and releases everything it holds. In a
    /// process that did not start it (a forked subshell) only the copies of
    /// the descriptors and output are released.
    pub fn stop(self: *Background, gpa: std.mem.Allocator) void {
        if (self.pid != 0) {
            if (self.owned()) {
                self.finish(true);
            } else {
                self.closeOutput();
                if (os.pidfd_inherited) sys.closeFd(self.pidfd);
                sys.closeFd(self.alive_fd);
                self.pid = 0;
            }
        }
        self.output.deinit(gpa);
        self.output = .empty;
    }
};

/// The longest trailer `proc.supervisorTrailer` writes: a NUL and three
/// digits.
const trailer_max = 4;

pub const Split = struct { body: []const u8, status: ?u8 };

/// Splits a supervised run's output into what the helper printed and the
/// exit status its supervisor appended: a NUL and the status in decimal at
/// the very end. Without one (the supervisor was killed, the output was cut,
/// or something the helper left running wrote after it) the status is null
/// and the whole output is the body.
pub fn splitTrailer(output: []const u8) Split {
    const nul = std.mem.lastIndexOfScalar(u8, output, 0) orelse return .{ .body = output, .status = null };
    const digits = output[nul + 1 ..];
    if (digits.len == 0 or digits.len > trailer_max - 1) return .{ .body = output, .status = null };
    for (digits) |c| if (!std.ascii.isDigit(c)) return .{ .body = output, .status = null };
    const status = std.fmt.parseInt(u8, digits, 10) catch return .{ .body = output, .status = null };
    return .{ .body = output[0..nul], .status = status };
}

/// Whether `fd` (a pidfd) is readable, that is the process exited, within
/// `wait_ms`.
fn pidfdReady(fd: i32, wait_ms: i32) bool {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    while (true) {
        const rc = linux.poll(&fds, 1, wait_ms);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc > 0 and fds[0].revents != 0,
            .INTR => continue,
            // Cannot tell: treat it as exited, so nothing is signalled.
            else => return true,
        }
    }
}

// --- tests -----------------------------------------------------------------

const testing = std.testing;

fn testEnvp(arena: std.mem.Allocator) ![*:null]const ?[*:0]const u8 {
    const list = try arena.allocSentinel(?[*:0]const u8, 1, null);
    list[0] = "PATH=/usr/bin:/bin";
    return list.ptr;
}

fn scriptPath(arena: std.mem.Allocator, name: []const u8, text: []const u8) ![:0]const u8 {
    const path = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-helper-{d}-{s}", .{ linux.getpid(), name }, 0);
    const fs = @import("fs.zig");
    if (!fs.writeFile(path, text)) return error.WriteFailed;
    return path;
}

/// Test helper: fails unless `pid`, a process a killed helper started, exits.
///
/// `run` reaps the leader itself, so `expectNoChildren` checks it at once. A
/// descendant is not our child and cannot be checked at once: `run` has sent
/// it SIGKILL through the group, but the kernel only marks the signal pending
/// and wakes it, and it exits the next time the scheduler runs it. That is
/// often after `run` returns, idle machine or not (seen as state R, ppid 1,
/// SIGKILL in SigPnd), and then its new parent, init, reaps it, not us. So
/// wait for the exit itself on a pidfd, which turns readable once the process
/// has exited (zombie or reaped), instead of sampling `kill(pid, 0)`. The
/// bound only turns a real survivor, the `sleep 30` the tests start, into a
/// failure.
pub fn expectGone(pid: i32) !void {
    const rc = linux.pidfd_open(pid, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        // Already exited and reaped. EINVAL is the same for a reaped leader
        // whose number lives on as the group id of a member still dying: the
        // pid exists, but no process has it.
        .SRCH, .INVAL => return,
        else => return error.PidfdOpenFailed,
    }
    const fd: i32 = @intCast(rc);
    defer sys.closeFd(fd);
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    while (true) {
        const ready = linux.poll(&fds, 1, 10_000);
        switch (linux.errno(ready)) {
            .SUCCESS => break,
            .INTR => continue,
            else => return error.PollFailed,
        }
    }
    try testing.expect(fds[0].revents & linux.POLL.IN != 0);
}

/// Fails when the test process has any child left, running or zombie.
pub fn expectNoChildren() !void {
    var status: u32 = 0;
    const rc = linux.wait4(-1, &status, linux.W.NOHANG, null);
    try testing.expectEqual(linux.E.CHILD, linux.errno(rc));
}

fn readPid(path: [:0]const u8) !i32 {
    const fs = @import("fs.zig");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const text = (try fs.readFileAlloc(arena_state.allocator(), path, 64)) orelse return error.NoPid;
    return try std.fmt.parseInt(i32, std.mem.trim(u8, text, " \n"), 10);
}

fn replacePid(arena: std.mem.Allocator, text: []const u8, pidfile: []const u8) ![]const u8 {
    const at = std.mem.indexOf(u8, text, "%s").?;
    return std.fmt.allocPrint(arena, "{s}{s}{s}", .{ text[0..at], pidfile, text[at + 2 ..] });
}

/// Runs `script` under /bin/sh and checks it returns null by the deadline and
/// that the process whose pid the script wrote to `pidfile` is gone.
fn expectKilled(name: []const u8, script_text: []const u8, timeout_ms: i64) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pidfile = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-helper-{d}-{s}.pid", .{ linux.getpid(), name }, 0);
    defer _ = linux.unlink(pidfile.ptr);
    const body = try replacePid(arena, script_text, pidfile);
    const script = try scriptPath(arena, name, body);
    defer _ = linux.unlink(script.ptr);
    const started = monotonicMs();
    const out = run(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), .{ .timeout_ms = timeout_ms, .max_output = 4096 });
    try testing.expect(out == null);
    try testing.expect(monotonicMs() - started < timeout_ms + 1500);
    const pid = try readPid(pidfile);
    // The leader is reaped by `run`; a descendant exits on its own schedule
    // (see `expectGone`).
    try expectGone(pid);
    try expectNoChildren();
}

test "a helper that answers in time is read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = run(arena, "/bin/echo", &.{ "echo", "hi" }, try testEnvp(arena), .{ .timeout_ms = 2000, .max_output = 4096 });
    try testing.expectEqualStrings("hi\n", out.?);
    try expectNoChildren();
}

test "a helper that writes to stderr still returns its stdout" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try scriptPath(arena, "stderr", "echo diag >&2 || exit 9\necho out\n");
    defer _ = linux.unlink(script.ptr);
    const out = run(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), .{ .timeout_ms = 2000, .max_output = 4096 });
    try testing.expectEqualStrings("out\n", out.?);
    try expectNoChildren();
}

test "with SIGCHLD ignored the leader is still ours and the group is killed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pidfile = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-helper-{d}-lost.pid", .{linux.getpid()}, 0);
    defer _ = linux.unlink(pidfile.ptr);
    const body = try replacePid(arena, "sleep 30 &\necho $! > %s\nexit 0\n", pidfile);
    const script = try scriptPath(arena, "lost", body);
    defer _ = linux.unlink(script.ptr);

    var old: linux.Sigaction = undefined;
    var ign = std.mem.zeroes(linux.Sigaction);
    ign.handler = .{ .handler = linux.SIG.IGN };
    _ = linux.sigaction(.CHLD, &ign, &old);
    defer _ = linux.sigaction(.CHLD, &old, null);

    const started = monotonicMs();
    _ = run(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), .{ .timeout_ms = 400, .max_output = 4096 });
    try testing.expect(monotonicMs() - started < 2500);
    const pid = try readPid(pidfile);
    try expectGone(pid);
    // The leader was reaped by us, and the ignore is back.
    try expectNoChildren();
    var now: linux.Sigaction = undefined;
    _ = linux.sigaction(.CHLD, null, &now);
    try testing.expect(now.handler.handler == linux.SIG.IGN);
}

fn failSet() bool {
    return false;
}

fn okSet() bool {
    return true;
}

test "an unreadable or unswitchable SIGCHLD disposition makes the helper unavailable" {
    try testing.expectEqual(ChldPlan.unavailable, prepareChld(false, false, okSet));
    try testing.expectEqual(ChldPlan.unavailable, prepareChld(true, true, failSet));
    try testing.expectEqual(ChldPlan.swapped, prepareChld(true, true, okSet));
    try testing.expectEqual(ChldPlan.unchanged, prepareChld(true, false, failSet));
}

test "a failed SIGCHLD query returns null without launching or reading the saved action" {
    const Hook = struct {
        var calls: u32 = 0;
        fn fail(_: *linux.Sigaction) bool {
            calls += 1;
            return false;
        }
    };
    const real = chld_query;
    chld_query = Hook.fail;
    defer chld_query = real;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const envp: [*:null]const ?[*:0]const u8 = &.{null};
    const out = run(arena_state.allocator(), "/bin/echo", &.{ "echo", "hi" }, envp, .{ .timeout_ms = 2000, .max_output = 100 });
    try testing.expect(out == null);
    try testing.expectEqual(@as(u32, 1), Hook.calls);
}

test "a helper that closes stdout and keeps running is killed at the deadline" {
    // The `sleep` is recorded, not the leader: `expectNoChildren` already
    // covers the leader, and the group kill must reach the descendant too.
    try expectKilled("closer", "exec 1>&-\nsleep 30 &\necho $! > %s\nwait\n", 300);
}

test "a helper that floods its output is killed at the deadline" {
    try expectKilled("flood", "echo $$ > %s\ntrap '' PIPE\nwhile :; do echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx 2>/dev/null; done\n", 300);
}

test "a descendant holding the pipe after the leader exits is killed" {
    try expectKilled("orphan", "sleep 30 &\necho $! > %s\nexit 0\n", 300);
}

test "output past max_output is cut at the limit, not dropped with its chunk" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // One byte first, then a burst larger than the cap: the second read
    // crosses the limit, and the bytes that still fit must be kept.
    const script = try scriptPath(arena, "cap", "printf a\nsleep 0.3\nhead -c 8192 /dev/zero | tr '\\000' b\n");
    defer _ = linux.unlink(script.ptr);
    const out = run(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), .{ .timeout_ms = 3000, .max_output = 4096 });
    try testing.expectEqual(@as(usize, 4096), out.?.len);
    try testing.expectEqual(@as(u8, 'a'), out.?[0]);
    try testing.expectEqual(@as(u8, 'b'), out.?[4095]);
}

test "a background run outlives no shell: its supervisor ends the group at the limit unpolled" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pidfile = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-helper-{d}-alarm.pid", .{linux.getpid()}, 0);
    defer _ = linux.unlink(pidfile.ptr);
    const body = try replacePid(arena, "sleep 30 &\necho $! > %s\nwait\n", pidfile);
    const script = try scriptPath(arena, "alarm", body);
    defer _ = linux.unlink(script.ptr);
    const started = monotonicMs();
    const bg = Background.start(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), 300, 4096) orelse return error.NoStart;
    // Never polled or stopped, and `alive` kept open, as when the shell
    // hangs: only the supervisor's alarm can end it, and it must take the
    // program's child too.
    defer {
        sys.closeFd(bg.out_fd);
        sys.closeFd(bg.pidfd);
        sys.closeFd(bg.alive_fd);
    }
    try expectGone(bg.pid);
    try testing.expect(monotonicMs() - started < 300 + 2000);
    try expectGone(try readPidWithin(pidfile, 2000));
}

test "a background run whose shell is gone ends with its group" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pidfile = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-helper-{d}-orphaned.pid", .{linux.getpid()}, 0);
    defer _ = linux.unlink(pidfile.ptr);
    const body = try replacePid(arena, "sleep 30 &\necho $! > %s\nwait\n", pidfile);
    const script = try scriptPath(arena, "orphaned", body);
    defer _ = linux.unlink(script.ptr);
    const bg = Background.start(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), 60_000, 4096) orelse return error.NoStart;
    defer {
        sys.closeFd(bg.out_fd);
        sys.closeFd(bg.pidfd);
    }
    const child = try readPidWithin(pidfile, 2000);
    // What a shell killed by SIGKILL leaves: the `alive` pipe closes.
    sys.closeFd(bg.alive_fd);
    try expectGone(bg.pid);
    try expectGone(child);
}

test "stopping a background run ends its group through the supervisor" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pidfile = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-helper-{d}-stopped.pid", .{linux.getpid()}, 0);
    defer _ = linux.unlink(pidfile.ptr);
    const body = try replacePid(arena, "sleep 30 &\necho $! > %s\nwait\n", pidfile);
    const script = try scriptPath(arena, "stopped", body);
    defer _ = linux.unlink(script.ptr);
    var bg = Background.start(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), 60_000, 4096) orelse return error.NoStart;
    const supervisor = bg.pid;
    const child = try readPidWithin(pidfile, 2000);
    // A forked subshell's copy keeps `alive` open, so only the signal ends it.
    const copy: i32 = @intCast(linux.dup(bg.alive_fd));
    defer sys.closeFd(copy);
    bg.stop(testing.allocator);
    try expectGone(supervisor);
    try expectGone(child);
}

test "stopping a background run ends a group that stopped itself" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pidfile = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-helper-{d}-selfstop.pid", .{linux.getpid()}, 0);
    defer _ = linux.unlink(pidfile.ptr);
    const body = try replacePid(arena, "sleep 30 &\necho $! > %s\nkill -STOP 0\nwait\n", pidfile);
    const script = try scriptPath(arena, "selfstop", body);
    defer _ = linux.unlink(script.ptr);
    var bg = Background.start(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), 60_000, 4096) orelse return error.NoStart;
    const supervisor = bg.pid;
    const child = try readPidWithin(pidfile, 2000);
    // Give `kill -STOP 0` time to take the supervisor down with it.
    _ = linux.nanosleep(&.{ .sec = 0, .nsec = 200 * std.time.ns_per_ms }, null);
    bg.stop(testing.allocator);
    try expectGone(supervisor);
    try expectGone(child);
}

test "a background run reports its exit status after its output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const script = try scriptPath(arena, "status", "echo step\nexit 3\n");
    defer _ = linux.unlink(script.ptr);
    var bg = Background.start(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), 3000, 4096) orelse return error.NoStart;
    defer bg.stop(testing.allocator);
    try testing.expectEqual(Background.State.done, bg.poll(testing.allocator, 3000));
    try testing.expectEqualStrings("step\n", bg.output.items);
    try testing.expectEqual(@as(?u8, 3), bg.status);

    var ok = Background.start(arena, "/bin/echo", &.{ "echo", "hi" }, try testEnvp(arena), 3000, 4096) orelse return error.NoStart;
    defer ok.stop(testing.allocator);
    try testing.expectEqual(Background.State.done, ok.poll(testing.allocator, 3000));
    try testing.expectEqualStrings("hi\n", ok.output.items);
    try testing.expectEqual(@as(?u8, 0), ok.status);
}

test "a background run inherits an ignored SIGTERM" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    proc.installHandler(.TERM, linux.SIG.IGN);
    defer proc.installHandler(.TERM, linux.SIG.DFL);
    const script = try scriptPath(arena, "ignterm", "kill -TERM $$\necho ignored\n");
    defer _ = linux.unlink(script.ptr);
    var bg = Background.start(arena, "/bin/sh", &.{ "sh", script }, try testEnvp(arena), 3000, 4096) orelse return error.NoStart;
    defer bg.stop(testing.allocator);
    try testing.expectEqual(Background.State.done, bg.poll(testing.allocator, 3000));
    try testing.expectEqualStrings("ignored\n", bg.output.items);
}

test "a supervisor trailer is split from the output" {
    var buf: [8]u8 = undefined;
    const done = try std.fmt.allocPrint(testing.allocator, "install\nrun\n{s}", .{proc.supervisorTrailer(&buf, 0)});
    defer testing.allocator.free(done);
    const complete = splitTrailer(done);
    try testing.expectEqualStrings("install\nrun\n", complete.body);
    try testing.expectEqual(@as(?u8, 0), complete.status);

    const failed = splitTrailer("install\n\x00" ++ "1");
    try testing.expectEqualStrings("install\n", failed.body);
    try testing.expectEqual(@as(?u8, 1), failed.status);
    try testing.expectEqual(@as(?u8, 137), splitTrailer("\x00" ++ "137").status);

    // Killed before the trailer, or cut mid-way through it.
    const missing = splitTrailer("install\nru");
    try testing.expectEqualStrings("install\nru", missing.body);
    try testing.expectEqual(@as(?u8, null), missing.status);
    try testing.expectEqual(@as(?u8, null), splitTrailer("install\n\x00").status);
    try testing.expectEqual(@as(?u8, null), splitTrailer("").status);
    // Written after the trailer by something the helper left running.
    try testing.expectEqual(@as(?u8, null), splitTrailer("a\x00" ++ "0late\n").status);
    try testing.expectEqual(@as(?u8, null), splitTrailer("a\x00" ++ "999").status);
}

/// Waits up to `ms` for the script to write its pidfile.
fn readPidWithin(path: [:0]const u8, ms: i64) !i32 {
    const until = monotonicMs() + ms;
    while (true) {
        if (readPid(path)) |pid| return pid else |err| if (monotonicMs() >= until) return err;
        const ts = linux.timespec{ .sec = 0, .nsec = 20_000_000 };
        _ = linux.nanosleep(&ts, null);
    }
}

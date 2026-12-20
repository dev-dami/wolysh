//! Job table for wolysh.

const std = @import("std");

pub const State = enum {
    running,
    stopped,
    done,

    pub fn label(self: State) []const u8 {
        return switch (self) {
            .running => "Running",
            .stopped => "Stopped",
            .done => "Done",
        };
    }
};

pub const Job = struct {
    /// The number the user types as `%1`.
    id: u32,
    /// Process group of the whole pipeline.
    pgid: i32,
    /// Every process in the pipeline, in pipeline order.
    pids: []i32,
    /// Retained after reaping so `wait $!` can consume a completed job.
    last_pid: i32,
    state: State,
    /// Exit status of the last process in the pipeline.
    status: u8 = 0,
    /// Signal that killed or stopped the job, when applicable.
    signal: ?u32 = null,
    /// Original command text, shown by `jobs`.
    command: []const u8,
    foreground: bool = false,
    /// Set once the user has been told the job finished.
    notified: bool = false,
    /// True while this job owns the terminal.
    owns_terminal: bool = false,
    /// Set by `disown -h`: the shell does not forward SIGHUP to this job.
    no_hup: bool = false,
    /// Per process (parallel to `pids`): an exit the shell has already
    /// collected from the kernel, so the zombie is gone, but has not yet
    /// applied to the job. Bash reaps in its SIGCHLD handler yet changes the
    /// job only at its notification points; this is the space between.
    exits: []?Exit = &.{},
};

/// A process exit taken from the kernel and kept until the job applies it.
pub const Exit = struct {
    status: u8,
    signal: ?u32,
};

/// What `strsignal` says for a signal, which Bash prints for a job a
/// signal killed or stopped (`Terminated`, `Killed`, `Stopped`).
pub fn signalDescription(sig: u32) []const u8 {
    return switch (sig) {
        1 => "Hangup",
        2 => "Interrupt",
        3 => "Quit",
        4 => "Illegal instruction",
        5 => "Trace/breakpoint trap",
        6 => "Aborted",
        7 => "Bus error",
        8 => "Floating point exception",
        9 => "Killed",
        10 => "User defined signal 1",
        11 => "Segmentation fault",
        12 => "User defined signal 2",
        13 => "Broken pipe",
        14 => "Alarm clock",
        15 => "Terminated",
        16 => "Stack fault",
        17 => "Child exited",
        18 => "Continued",
        19 => "Stopped (signal)",
        20 => "Stopped",
        21 => "Stopped (tty input)",
        22 => "Stopped (tty output)",
        23 => "Urgent I/O condition",
        24 => "CPU time limit exceeded",
        25 => "File size limit exceeded",
        26 => "Virtual timer expired",
        27 => "Profiling timer expired",
        28 => "Window changed",
        29 => "I/O possible",
        30 => "Power failure",
        31 => "Bad system call",
        else => "Unknown signal",
    };
}

/// The state column of a job line, as Bash words it: `Running`, `Stopped`,
/// `Done`, `Exit N`, or the signal that killed the job. `jobs -l` names the
/// signal that stopped a job.
pub fn statusText(job: *const Job, long: bool, buf: []u8) []const u8 {
    return switch (job.state) {
        .running => "Running",
        .stopped => if (long and job.signal != null) signalDescription(job.signal.?) else "Stopped",
        .done => if (job.signal) |sig|
            signalDescription(sig)
        else if (job.status == 0)
            "Done"
        else
            std.fmt.bufPrint(buf, "Exit {d}", .{job.status}) catch "Exit",
    };
}

/// Bash pads the state column to the width of its longest signal name.
const state_width = 24;

/// Formats `job` the way Bash's `jobs` and its job notices do:
/// `[1]+  Running                 sleep 5 &`. With `pid` (`jobs -l`) each
/// process of a pipeline gets its own line, `     4242                       | cat`.
pub fn formatJob(buf: []u8, job: *const Job, mark: u8, pid: ?i32) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var status_buf: [32]u8 = undefined;
    const status = statusText(job, pid != null, &status_buf);
    const amp: []const u8 = if (job.state == .running and !job.foreground) " &" else "";
    // `jobs -l` lists each process of a running pipeline on its own line;
    // wsh keeps one command text, joined with ` | `, so split it back.
    var parts = std.mem.splitSequence(u8, job.command, " | ");
    const per_process = pid != null and job.pids.len > 1 and
        std.mem.count(u8, job.command, " | ") + 1 == job.pids.len and
        std.mem.indexOfScalar(i32, job.pids, 0) == null;
    if (pid) |leader| {
        w.print("[{d}]{c} {d:>5} ", .{ job.id, mark, if (per_process) job.pids[0] else leader }) catch {};
    } else {
        w.print("[{d}]{c}  ", .{ job.id, mark }) catch {};
    }
    w.writeAll(status) catch {};
    w.splatByteAll(' ', state_width -| status.len) catch {};
    if (!per_process) {
        w.print("{s}{s}\n", .{ job.command, amp }) catch {};
        return w.buffered();
    }
    w.print("{s}\n", .{parts.next().?}) catch {};
    var index: usize = 1;
    while (parts.next()) |part| : (index += 1) {
        const last = index + 1 == job.pids.len;
        w.print("     {d:>5} ", .{job.pids[index]}) catch {};
        w.splatByteAll(' ', state_width - 2) catch {};
        w.print("| {s}{s}\n", .{ part, if (last) amp else "" }) catch {};
    }
    return w.buffered();
}

pub const Table = struct {
    jobs: std.ArrayList(Job) = .empty,
    /// The jobs `jobs` marks `+` and `-`, tracked as Bash tracks them: a new
    /// background job or a newly stopped one becomes current, and a finished
    /// job keeps its mark until it is dropped from the table, so the notice
    /// for it reads `[1]+  Done`. 0 is no job.
    current_id: u32 = 0,
    previous_id: u32 = 0,
    /// Exit statuses of finished jobs already dropped from the table, by the
    /// pid of their last process, so `wait $pid` can still report one (Bash
    /// remembers them too). Oldest entries are overwritten.
    finished: [64]Finished = [_]Finished{.{}} ** 64,
    finished_next: usize = 0,

    pub const Finished = struct { pid: i32 = 0, status: u8 = 0 };

    /// The remembered status of a finished job's last process.
    pub fn finishedStatus(self: *const Table, pid: i32) ?u8 {
        if (pid <= 0) return null;
        for (self.finished) |entry| {
            if (entry.pid == pid) return entry.status;
        }
        return null;
    }

    /// Forgets every remembered status, as a bare `wait` does.
    pub fn forgetFinished(self: *Table) void {
        self.finished = [_]Finished{.{}} ** self.finished.len;
        self.finished_next = 0;
    }

    fn remember(self: *Table, job: Job) void {
        if (job.state != .done or job.last_pid <= 0) return;
        self.finished[self.finished_next] = .{ .pid = job.last_pid, .status = job.status };
        self.finished_next = (self.finished_next + 1) % self.finished.len;
    }

    /// Makes `id` the current job and picks the previous one, as Bash's
    /// `set_current_job` does: the old current job if it is stopped, else
    /// the newest stopped job older than a stopped current one, else the
    /// newest running job (older than the current one when that is running).
    pub fn setCurrent(self: *Table, id: u32) void {
        if (self.current_id != id) {
            self.previous_id = self.current_id;
            self.current_id = id;
        }
        if (self.previous_id != id) {
            if (self.findById(self.previous_id)) |job| {
                if (job.state == .stopped) return;
            }
        }
        const current_state = if (self.findById(id)) |job| job.state else State.done;
        if (current_state == .stopped) {
            if (self.newest(.stopped, id)) |job| {
                self.previous_id = job.id;
                return;
            }
        }
        const below: u32 = if (current_state == .running) id else std.math.maxInt(u32);
        self.previous_id = if (self.newest(.running, below)) |job| job.id else 0;
    }

    /// The newest job in `state` numbered below `below`.
    fn newest(self: *Table, state: State, below: u32) ?*Job {
        var found: ?*Job = null;
        for (self.jobs.items) |*job| {
            if (job.state != state or job.id >= below) continue;
            if (found == null or job.id > found.?.id) found = job;
        }
        return found;
    }

    /// Re-picks the current and previous jobs after one of them was dropped,
    /// as Bash's `reset_current` does: a stopped job first, else the newest
    /// running one.
    fn resetCurrent(self: *Table) void {
        var candidate: ?*Job = null;
        if (self.findById(self.current_id)) |job| {
            if (job.state == .stopped) candidate = job;
        }
        if (candidate == null) {
            if (self.findById(self.previous_id)) |job| {
                if (job.state == .stopped) candidate = job;
            }
        }
        if (candidate == null) candidate = self.newest(.stopped, std.math.maxInt(u32));
        if (candidate == null) candidate = self.newest(.running, std.math.maxInt(u32));
        if (candidate) |job| {
            self.setCurrent(job.id);
        } else {
            self.current_id = 0;
            self.previous_id = 0;
        }
    }

    fn dropped(self: *Table, id: u32) void {
        if (id == self.current_id or id == self.previous_id) self.resetCurrent();
    }

    /// `+`, `-` or a space: how `jobs` marks `job`.
    pub fn marker(self: *const Table, job: *const Job) u8 {
        if (job.id == self.current_id) return '+';
        if (job.id == self.previous_id) return '-';
        return ' ';
    }

    pub fn deinit(self: *Table, allocator: std.mem.Allocator) void {
        for (self.jobs.items) |job| {
            allocator.free(job.pids);
            allocator.free(job.exits);
            allocator.free(job.command);
        }
        self.jobs.deinit(allocator);
    }

    pub fn count(self: *const Table) usize {
        return self.jobs.items.len;
    }

    pub fn add(
        self: *Table,
        allocator: std.mem.Allocator,
        pgid: i32,
        pids: []const i32,
        command: []const u8,
        foreground: bool,
    ) std.mem.Allocator.Error!*Job {
        // Bash cleans up the jobs it has reported before it starts another,
        // so a script's `wait %1; true & wait %1` waits for the new job.
        self.sweep(allocator);
        const owned_pids = try allocator.dupe(i32, pids);
        errdefer allocator.free(owned_pids);
        const exits = try allocator.alloc(?Exit, pids.len);
        errdefer allocator.free(exits);
        @memset(exits, null);
        const owned_command = try allocator.dupe(u8, command);
        errdefer allocator.free(owned_command);
        // Like bash: one past the highest live job number, so numbers are
        // reused once earlier jobs finish.
        var id: u32 = 1;
        for (self.jobs.items) |job| id = @max(id, job.id + 1);
        try self.jobs.append(allocator, .{
            .id = id,
            .pgid = pgid,
            .pids = owned_pids,
            .exits = exits,
            .last_pid = if (pids.len != 0) pids[pids.len - 1] else 0,
            .state = .running,
            .command = owned_command,
            .foreground = foreground,
        });
        return &self.jobs.items[self.jobs.items.len - 1];
    }

    pub fn findByPgid(self: *Table, pgid: i32) ?*Job {
        for (self.jobs.items) |*job| {
            if (job.pgid == pgid) return job;
        }
        return null;
    }

    pub fn findById(self: *Table, id: u32) ?*Job {
        for (self.jobs.items) |*job| {
            if (job.id == id) return job;
        }
        return null;
    }

    pub fn findByCommandPrefix(self: *Table, prefix: []const u8) ?*Job {
        for (self.jobs.items) |*job| {
            if (std.mem.startsWith(u8, job.command, prefix)) return job;
        }
        return null;
    }

    pub fn indexOf(self: *Table, job: *const Job) ?usize {
        for (self.jobs.items, 0..) |*j, i| {
            if (j == job) return i;
        }
        return null;
    }

    pub fn removeAt(self: *Table, allocator: std.mem.Allocator, index: usize) void {
        self.remember(self.jobs.items[index]);
        allocator.free(self.jobs.items[index].pids);
        allocator.free(self.jobs.items[index].exits);
        allocator.free(self.jobs.items[index].command);
        _ = self.jobs.orderedRemove(index);
    }

    /// Drops jobs that finished and have already been reported.
    pub fn sweep(self: *Table, allocator: std.mem.Allocator) void {
        var i: usize = 0;
        while (i < self.jobs.items.len) {
            const job = &self.jobs.items[i];
            if (job.state == .done and job.notified) {
                self.removeAt(allocator, i);
                continue;
            }
            i += 1;
        }
    }

    /// The most recently added job, which is what a bare `fg`/`bg` targets.
    pub fn mostRecent(self: *Table) ?*Job {
        if (self.jobs.items.len == 0) return null;
        return &self.jobs.items[self.jobs.items.len - 1];
    }

    /// The job `fg`/`bg` act on by default (`%+`): the most recent job that
    /// has not finished.
    pub fn current(self: *Table) ?*Job {
        var index = self.jobs.items.len;
        while (index > 0) {
            index -= 1;
            if (self.jobs.items[index].state != .done) return &self.jobs.items[index];
        }
        return null;
    }

    /// The job before the current one (`%-`).
    pub fn previous(self: *Table) ?*Job {
        const top = self.current() orelse return null;
        var index = self.indexOf(top).?;
        while (index > 0) {
            index -= 1;
            if (self.jobs.items[index].state != .done) return &self.jobs.items[index];
        }
        return null;
    }

    pub const Lookup = union(enum) {
        found: *Job,
        none,
        /// More than one job matches a `%name` or `%?text` spec.
        ambiguous,
    };

    /// Resolves a job spec: `%N`, `%+`/`%%`/`%`, `%-`, `%name` (command
    /// prefix) and `%?text` (command substring). The leading `%` is optional
    /// for a number or a prefix.
    pub fn lookup(self: *Table, spec: []const u8) Lookup {
        if (spec.len == 0 or std.mem.eql(u8, spec, "%") or std.mem.eql(u8, spec, "%%") or std.mem.eql(u8, spec, "%+")) {
            return if (self.current()) |job| .{ .found = job } else .none;
        }
        if (std.mem.eql(u8, spec, "%-")) {
            return if (self.previous()) |job| .{ .found = job } else .none;
        }
        const bare = if (spec[0] == '%') spec[1..] else spec;
        if (std.fmt.parseInt(u32, bare, 10)) |id| {
            return if (self.findById(id)) |job| .{ .found = job } else .none;
        } else |_| {}
        const substring = bare.len != 0 and bare[0] == '?';
        const needle = if (substring) bare[1..] else bare;
        var match: ?*Job = null;
        for (self.jobs.items) |*job| {
            const hit = if (substring)
                std.mem.indexOf(u8, job.command, needle) != null
            else
                std.mem.startsWith(u8, job.command, needle);
            if (!hit) continue;
            if (match != null) return .ambiguous;
            match = job;
        }
        return if (match) |job| .{ .found = job } else .none;
    }

    pub fn hasRunning(self: *const Table) bool {
        for (self.jobs.items) |job| {
            if (job.state != .done) return true;
        }
        return false;
    }

    pub fn runningCount(self: *const Table) usize {
        var n: usize = 0;
        for (self.jobs.items) |job| {
            if (job.state != .done) n += 1;
        }
        return n;
    }
};

test "table add and lookup" {
    const a = std.testing.allocator;
    var table = Table{};
    defer table.deinit(a);

    const job = try table.add(a, 100, &.{ 100, 101 }, "sleep 10", false);
    try std.testing.expectEqual(@as(u32, 1), job.id);
    try std.testing.expectEqual(@as(i32, 100), job.pgid);
    try std.testing.expectEqual(@as(usize, 2), job.pids.len);
    try std.testing.expect(table.findByPgid(100) != null);
    try std.testing.expect(table.findById(1) != null);
    try std.testing.expect(table.findByCommandPrefix("sleep") != null);
    try std.testing.expect(table.hasRunning());

    job.state = .done;
    job.notified = true;
    table.sweep(a);
    try std.testing.expectEqual(@as(usize, 0), table.count());
}

test "job specs resolve current, previous, prefixes and substrings" {
    const a = std.testing.allocator;
    var table = Table{};
    defer table.deinit(a);

    _ = try table.add(a, 10, &.{10}, "sleep 5", false);
    _ = try table.add(a, 20, &.{20}, "sleep 6 | cat", false);
    _ = try table.add(a, 30, &.{30}, "vim notes", false);

    try std.testing.expectEqual(@as(u32, 3), table.lookup("%+").found.id);
    try std.testing.expectEqual(@as(u32, 3), table.lookup("%%").found.id);
    try std.testing.expectEqual(@as(u32, 2), table.lookup("%-").found.id);
    try std.testing.expectEqual(@as(u32, 1), table.lookup("%1").found.id);
    try std.testing.expectEqual(@as(u32, 3), table.lookup("%vim").found.id);
    try std.testing.expectEqual(@as(u32, 2), table.lookup("%?cat").found.id);
    try std.testing.expect(table.lookup("%sle") == .ambiguous);
    try std.testing.expect(table.lookup("%9") == .none);

    table.findById(3).?.state = .done;
    try std.testing.expectEqual(@as(u32, 2), table.current().?.id);
    try std.testing.expectEqual(@as(u32, 1), table.previous().?.id);
}

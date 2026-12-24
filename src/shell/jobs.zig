//! Job table for wolysh.

const std = @import("std");
const os = @import("../base/os.zig");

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
    /// Every process in the pipeline, in pipeline order. A reaped process
    /// is zeroed here.
    pids: []i32,
    /// The pipeline's pids as launched, kept after reaping so `jobs -l` and
    /// the job notices can still name each process of a finished job.
    pid_list: []const i32,
    /// Retained after reaping so `wait $!` can consume a completed job.
    last_pid: i32,
    state: State,
    /// Exit status of the last process in the pipeline.
    status: u8 = 0,
    /// Signal that killed or stopped the job, when applicable.
    signal: ?u32 = null,
    /// The signal that killed the last process left a core dump.
    core: bool = false,
    /// Original command text, shown by `jobs`.
    command: []const u8,
    foreground: bool = false,
    /// Set once the user has been told the job finished.
    notified: bool = false,
    /// True while this job owns the terminal.
    owns_terminal: bool = false,
    /// Set by `disown -h`: the shell does not forward SIGHUP to this job.
    no_hup: bool = false,
    /// Per process (parallel to `pids`). While the pid is still set: an exit
    /// the shell has already collected from the kernel, so the zombie is
    /// gone, but has not yet applied to the job. Bash reaps in its SIGCHLD
    /// handler yet changes the job only at its notification points; this is
    /// the space between. Once the pid is zeroed: how that process ended,
    /// which the long job listings show per process.
    exits: []?Exit = &.{},
};

/// A process exit taken from the kernel and kept until the job applies it.
pub const Exit = struct {
    status: u8,
    signal: ?u32,
    core: bool = false,
};

/// What `strsignal` says for a signal, which Bash prints for a job a
/// signal killed or stopped (`Terminated`, `Killed`, `Stopped`).
pub fn signalDescription(sig: u32) []const u8 {
    if (os.is_darwin) return darwinDescription(sig);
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

/// The same words under the numbers macOS gives its signals.
fn darwinDescription(sig: u32) []const u8 {
    return switch (sig) {
        1 => "Hangup",
        2 => "Interrupt",
        3 => "Quit",
        4 => "Illegal instruction",
        5 => "Trace/breakpoint trap",
        6 => "Aborted",
        7 => "EMT trap",
        8 => "Floating point exception",
        9 => "Killed",
        10 => "Bus error",
        11 => "Segmentation fault",
        12 => "Bad system call",
        13 => "Broken pipe",
        14 => "Alarm clock",
        15 => "Terminated",
        16 => "Urgent I/O condition",
        17 => "Stopped (signal)",
        18 => "Stopped",
        19 => "Continued",
        20 => "Child exited",
        21 => "Stopped (tty input)",
        22 => "Stopped (tty output)",
        23 => "I/O possible",
        24 => "CPU time limit exceeded",
        25 => "File size limit exceeded",
        26 => "Virtual timer expired",
        27 => "Profiling timer expired",
        28 => "Window changed",
        29 => "Information request",
        30 => "User defined signal 1",
        31 => "User defined signal 2",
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
        .done => exitText(.{ .status = job.status, .signal = job.signal }, buf),
    };
}

/// How one finished process ended: `Done`, `Exit N` or its signal.
pub fn exitText(exit: Exit, buf: []u8) []const u8 {
    if (exit.signal) |sig| return signalDescription(sig);
    if (exit.status == 0) return "Done";
    return std.fmt.bufPrint(buf, "Exit {d}", .{exit.status}) catch "Exit";
}

/// Bash pads the state column to the width of its longest signal name.
const state_width = 24;

/// How `formatJob` lays a job out: `jobs` (`[1]+  Running ...`), `jobs -l`
/// (`[1]+  4242 Running ...`, one line per process of a pipeline), or the
/// notice a script prints for a job a signal killed (`4242 Killed ...`,
/// Bash's `JLIST_NONINTERACTIVE`: the long form without the job number).
pub const Format = enum { short, long, notice };

/// Formats `job` the way Bash's `jobs` and its job notices do:
/// `[1]+  Running                 sleep 5 &`. The long forms list each
/// process of a pipeline on its own line, `     4242                       | cat`;
/// once the pipeline has finished, each line names how its own process
/// ended when that differs from the one before, as Bash's `print_pipeline`
/// does (`4242 Done    sleep 5` then `     4243 Killed    | cat`).
pub fn formatJob(buf: []u8, job: *const Job, mark: u8, format: Format) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    var status_buf: [32]u8 = undefined;
    const long = format != .short;
    const status = statusText(job, long, &status_buf);
    const core = job.state == .done and job.signal != null and job.core;
    const amp: []const u8 = if (job.state == .running and !job.foreground) " &" else "";
    // wsh keeps one command text, joined with ` | `, so split it back into
    // the processes when there is one part per pid.
    var parts = std.mem.splitSequence(u8, job.command, " | ");
    const per_process = long and job.pid_list.len > 1 and
        std.mem.count(u8, job.command, " | ") + 1 == job.pid_list.len;
    const leader = if (job.pid_list.len != 0) job.pid_list[0] else job.last_pid;
    switch (format) {
        .short => w.print("[{d}]{c}  ", .{ job.id, mark }) catch {},
        .long => w.print("[{d}]{c} {d:>5} ", .{ job.id, mark, unsigned(leader) }) catch {},
        .notice => w.print("{d:>5} ", .{unsigned(leader)}) catch {},
    }
    if (!per_process) {
        writeStatus(&w, status, core);
        w.print("{s}{s}\n", .{ job.command, amp }) catch {};
        return w.buffered();
    }
    const ends = job.state == .done and allEnded(job);
    if (ends) {
        writeStatus(&w, exitText(job.exits[0].?, &status_buf), job.exits[0].?.core);
    } else {
        writeStatus(&w, status, core);
    }
    w.print("{s}\n", .{parts.next().?}) catch {};
    var index: usize = 1;
    while (parts.next()) |part| : (index += 1) {
        const last = index + 1 == job.pid_list.len;
        w.print("     {d:>5} ", .{unsigned(job.pid_list[index])}) catch {};
        var this_buf: [32]u8 = undefined;
        var before_buf: [32]u8 = undefined;
        const this_text = if (ends) exitText(job.exits[index].?, &this_buf) else "";
        const before_text = if (ends) exitText(job.exits[index - 1].?, &before_buf) else "";
        // A core dump on one of two same-signal results still shows.
        const same_core = ends and job.exits[index].?.core == job.exits[index - 1].?.core;
        if (ends and !(std.mem.eql(u8, this_text, before_text) and same_core)) {
            writeStatus(&w, this_text, job.exits[index].?.core);
        } else {
            w.splatByteAll(' ', state_width - 2) catch {};
        }
        w.print("| {s}{s}\n", .{ part, if (last) amp else "" }) catch {};
    }
    return w.buffered();
}

/// The state column, padded, then Bash's `(core dumped) ` when the signal
/// left a core.
fn writeStatus(w: *std.Io.Writer, text: []const u8, core: bool) void {
    w.writeAll(text) catch {};
    w.splatByteAll(' ', state_width -| text.len) catch {};
    if (core) w.writeAll("(core dumped) ") catch {};
}

/// True when every process of `job` has its end recorded in `exits`.
fn allEnded(job: *const Job) bool {
    if (job.exits.len != job.pids.len or job.exits.len != job.pid_list.len) return false;
    for (job.pids, job.exits) |pid, exit| {
        if (pid != 0 or exit == null) return false;
    }
    return true;
}

/// A pid as an unsigned number, so a padded field prints no `+` sign.
fn unsigned(pid: i32) u32 {
    return @intCast(@max(pid, 0));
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
    /// Above 0 while a trap action runs: `sweep` keeps the jobs then, so a
    /// handler (`trap true CHLD`) does not drop a job the script has waited
    /// for and will wait for again. Bash drops them at its own points, not
    /// when a trap runs.
    sweep_held: u32 = 0,
    /// Processes of disowned jobs that may still be running. They are still
    /// this shell's children, so it keeps reaping them, as Bash does, or they
    /// would stay zombies; they show in neither `jobs` nor a bare `wait`.
    disowned: std.ArrayList(i32) = .empty,

    pub const Finished = struct { pid: i32 = 0, status: u8 = 0 };

    /// The remembered status of a finished job's last process.
    pub fn finishedStatus(self: *const Table, pid: i32) ?u8 {
        if (pid <= 0) return null;
        for (self.finished) |entry| {
            if (entry.pid == pid) return entry.status;
        }
        return null;
    }

    /// Empties the table in a forked subshell, which has no jobs of its own
    /// yet, as Bash's subshells start with none. The parent still owns the
    /// memory, so nothing is freed.
    pub fn forgetAll(self: *Table) void {
        self.jobs.clearRetainingCapacity();
        self.disowned.clearRetainingCapacity();
        self.current_id = 0;
        self.previous_id = 0;
        self.forgetFinished();
    }

    /// Forgets every remembered status, as a bare `wait` does.
    pub fn forgetFinished(self: *Table) void {
        self.finished = [_]Finished{.{}} ** self.finished.len;
        self.finished_next = 0;
    }

    fn remember(self: *Table, job: Job) void {
        if (job.state != .done) return;
        self.rememberPid(job.last_pid, job.status);
    }

    /// Keeps `status` for a finished `pid`, so `wait $pid` can report it.
    pub fn rememberPid(self: *Table, pid: i32, status: u8) void {
        if (pid <= 0) return;
        self.finished[self.finished_next] = .{ .pid = pid, .status = status };
        self.finished_next = (self.finished_next + 1) % self.finished.len;
    }

    /// `disown`: drops the job at `index` but keeps its live pids, so the
    /// shell still reaps them (see `disowned`).
    pub fn disownAt(self: *Table, allocator: std.mem.Allocator, index: usize) void {
        for (self.jobs.items[index].pids) |pid| {
            if (pid > 0) self.disowned.append(allocator, pid) catch {};
        }
        self.removeAt(allocator, index);
    }

    /// True while the shell has a background process that has not exited.
    pub fn hasLiveProcesses(self: *const Table) bool {
        if (self.disowned.items.len != 0) return true;
        for (self.jobs.items) |job| {
            if (job.state != .done) return true;
        }
        return false;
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

    /// Records that `job` stopped. A newly stopped job becomes the current
    /// one, as Bash's `stop_pipeline` and `waitchld` make it.
    pub fn markStopped(self: *Table, job: *Job) void {
        job.state = .stopped;
        job.foreground = false;
        self.setCurrent(job.id);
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
            allocator.free(job.pid_list);
            allocator.free(job.command);
        }
        self.jobs.deinit(allocator);
        self.disowned.deinit(allocator);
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
        const pid_list = try allocator.dupe(i32, pids);
        errdefer allocator.free(pid_list);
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
            .pid_list = pid_list,
            .last_pid = if (pids.len != 0) pids[pids.len - 1] else 0,
            .state = .running,
            .command = owned_command,
            .foreground = foreground,
        });
        // A background job becomes current unless a stopped job is current;
        // then it is previous unless that one is stopped too (Bash's
        // `stop_pipeline`). A foreground job is only marked once it stops.
        if (!foreground) {
            const current_stopped = if (self.findById(self.current_id)) |job| job.state == .stopped else false;
            const previous_stopped = if (self.findById(self.previous_id)) |job| job.state == .stopped else false;
            if (!current_stopped) {
                self.setCurrent(id);
            } else if (!previous_stopped) {
                self.previous_id = id;
            }
        }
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
        const job = self.jobs.items[index];
        self.remember(job);
        allocator.free(job.pids);
        allocator.free(job.exits);
        allocator.free(job.pid_list);
        allocator.free(job.command);
        _ = self.jobs.orderedRemove(index);
        self.dropped(job.id);
    }

    /// Drops jobs that finished and have already been reported.
    pub fn sweep(self: *Table, allocator: std.mem.Allocator) void {
        if (self.sweep_held != 0) return;
        self.sweepNow(allocator);
    }

    /// `sweep` for a job builtin (`wait`, `jobs`): the script asked for the
    /// cleanup, so a running trap action does not hold it back.
    pub fn sweepNow(self: *Table, allocator: std.mem.Allocator) void {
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

    /// The current job (`%+`), which `fg`, `bg` and `disown` act on by
    /// default.
    pub fn current(self: *Table) ?*Job {
        return self.findById(self.current_id);
    }

    /// The previous job (`%-`).
    pub fn previous(self: *Table) ?*Job {
        return self.findById(self.previous_id);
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

test "a subshell's table starts without the parent's jobs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var table = Table{};

    const done = try table.add(a, 10, &.{10}, "sleep 1", false);
    done.state = .done;
    done.notified = true;
    table.sweep(a);
    _ = try table.add(a, 20, &.{20}, "sleep 5", false);
    try std.testing.expect(table.finishedStatus(10) != null);

    table.forgetAll();
    try std.testing.expectEqual(@as(usize, 0), table.count());
    try std.testing.expect(table.lookup("%+") == .none);
    try std.testing.expect(table.finishedStatus(10) == null);
    // New jobs number from 1 again.
    try std.testing.expectEqual(@as(u32, 1), (try table.add(a, 30, &.{30}, "sleep 2", false)).id);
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

    // A finished job keeps its mark until it is dropped, as in Bash.
    table.findById(3).?.state = .done;
    try std.testing.expectEqual(@as(u32, 3), table.current().?.id);
    table.findById(3).?.notified = true;
    table.sweep(a);
    try std.testing.expectEqual(@as(u32, 2), table.current().?.id);
    try std.testing.expectEqual(@as(u32, 1), table.previous().?.id);
}

test "a stopped job stays current over new background jobs" {
    const a = std.testing.allocator;
    var table = Table{};
    defer table.deinit(a);

    const fg = try table.add(a, 10, &.{10}, "vim", true);
    try std.testing.expect(table.current() == null);
    table.markStopped(fg);
    try std.testing.expectEqual(@as(u32, 1), table.current().?.id);

    // The current job is stopped: the new one becomes previous.
    _ = try table.add(a, 20, &.{20}, "sleep 5", false);
    try std.testing.expectEqual(@as(u32, 1), table.current().?.id);
    try std.testing.expectEqual(@as(u32, 2), table.previous().?.id);

    // A second stopped job becomes current, the first one previous, and a
    // later background job takes neither mark.
    table.markStopped(table.findById(2).?);
    try std.testing.expectEqual(@as(u32, 2), table.current().?.id);
    try std.testing.expectEqual(@as(u32, 1), table.previous().?.id);
    _ = try table.add(a, 30, &.{30}, "sleep 6", false);
    try std.testing.expectEqual(@as(u32, 2), table.current().?.id);
    try std.testing.expectEqual(@as(u32, 1), table.previous().?.id);
    try std.testing.expectEqual(@as(u8, ' '), table.marker(table.findById(3).?));

    // Dropping the current job promotes the other stopped one.
    table.removeAt(a, table.indexOf(table.findById(2).?).?);
    try std.testing.expectEqual(@as(u32, 1), table.current().?.id);
    try std.testing.expectEqual(@as(u32, 3), table.previous().?.id);
    table.removeAt(a, table.indexOf(table.findById(1).?).?);
    try std.testing.expectEqual(@as(u32, 3), table.current().?.id);
    try std.testing.expect(table.previous() == null);
}

test "job lines follow Bash's layout" {
    const a = std.testing.allocator;
    var table = Table{};
    defer table.deinit(a);

    const job = try table.add(a, 4242, &.{ 4242, 4243 }, "sleep 1 | cat", false);
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        "[1]+  Running                 sleep 1 | cat &\n",
        formatJob(&buf, job, table.marker(job), .short),
    );
    try std.testing.expectEqualStrings(
        "[1]+  4242 Running                 sleep 1\n      4243                       | cat &\n",
        formatJob(&buf, job, '+', .long),
    );
    // The pids survive reaping, so a finished pipeline still splits.
    job.pids[0] = 0;
    job.pids[1] = 0;
    job.state = .done;
    job.signal = 9;
    try std.testing.expectEqualStrings(
        " 4242 Killed                  sleep 1\n      4243                       | cat\n",
        formatJob(&buf, job, ' ', .notice),
    );
    // With each process's end known, a line names its own when it differs.
    job.exits[0] = .{ .status = 0, .signal = null };
    job.exits[1] = .{ .status = 137, .signal = 9 };
    try std.testing.expectEqualStrings(
        " 4242 Done                    sleep 1\n      4243 Killed                  | cat\n",
        formatJob(&buf, job, ' ', .notice),
    );
    try std.testing.expectEqualStrings(
        "[1]+  Killed                  sleep 1 | cat\n",
        formatJob(&buf, job, '+', .short),
    );
    job.exits[0] = job.exits[1];
    try std.testing.expectEqualStrings(
        " 4242 Killed                  sleep 1\n      4243                       | cat\n",
        formatJob(&buf, job, ' ', .notice),
    );
    // A core dump follows the padded state column, as in Bash.
    job.signal = 11;
    job.core = true;
    try std.testing.expectEqualStrings(
        "[1]+  Segmentation fault      (core dumped) sleep 1 | cat\n",
        formatJob(&buf, job, '+', .short),
    );
}

test "a core dump on only the second of two same-signal processes still shows" {
    const a = std.testing.allocator;
    var table = Table{};
    defer table.deinit(a);

    const job = try table.add(a, 4242, &.{ 4242, 4243 }, "sleep 1 | cat", false);
    job.pids[0] = 0;
    job.pids[1] = 0;
    job.state = .done;
    job.signal = 11;
    job.exits[0] = .{ .status = 139, .signal = 11 };
    job.exits[1] = .{ .status = 139, .signal = 11, .core = true };
    var buf: [256]u8 = undefined;
    try std.testing.expectEqualStrings(
        " 4242 Segmentation fault      sleep 1\n      4243 Segmentation fault      (core dumped) | cat\n",
        formatJob(&buf, job, ' ', .notice),
    );
}

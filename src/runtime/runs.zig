//! `run`: background commands that outlive the caller and keep every byte
//! of their output.
//!
//! `run -d` needs no daemon. The caller forks a detached supervisor, which
//! forks the worker in its own process group with stdout and stderr on one
//! append-only `output.log`, writes `meta.json`, waits, and records the exit
//! status. The supervisor holds an exclusive `flock` on the run directory
//! for as long as it lives, so a reader can tell a running run from one whose
//! supervisor died (`lost`) without trusting a pid that may have been reused.
//! Only a supervisor ever holds that lock: sweeps and `run rm` serialise on
//! a lock on the runs directory and just probe a run's lock, so they never
//! make a dead run look live. `run kill` also checks that the supervisor in
//! the meta data is still that process before it signals the group.
//! Every other subcommand reads or signals through the files directly.

const std = @import("std");
const os = @import("../base/os.zig");
const linux = os.linux;
const sys = @import("../base/sys.zig");
const fs = @import("../base/fs.zig");
const proc = @import("../base/proc.zig");
const regex = @import("../base/regex.zig");
const strict = @import("../shell/strict.zig");
const clock = @import("../base/clock.zig");
const atomic_file = @import("../base/atomic_file.zig");
const state = @import("state.zig");
const wire = @import("wire.zig");
const pty = @import("pty.zig");
const out_builtin = @import("../builtins/out.zig");
const Shell = @import("../shell/shell.zig").Shell;

const Context = state.Context;

const usage =
    \\usage: run -d [--name NAME] [--tty] [--] command...
    \\       run status [NAME] [--json]
    \\       run wait NAME [--match TEXT] [--regex] [--timeout DURATION]
    \\       run logs NAME [--tail N | --head N | --since OFFSET] [--json]
    \\       run logs NAME [--budget N] [--find QUERY | --grep TEXT | --failures | --stats]
    \\                [--limit K] [--context C] [--json]
    \\       run kill NAME [--signal SIG]
    \\       run rm NAME...
    \\
;

/// Default lifetime of a finished run: 24 hours, or `WSH_RUN_TTL` seconds.
pub const default_ttl_s: i64 = 24 * 3600;

/// `meta.json`. Other tools read it, so field names are part of the format.
pub const Meta = struct {
    name: []const u8,
    command: []const u8,
    cwd: []const u8,
    pid: ?i32 = null,
    pgid: ?i32 = null,
    supervisor: ?i32 = null,
    /// The supervisor's start time (`/proc/<pid>/stat` field 22), so
    /// `run kill` can tell it from a later process that reused its pid.
    supervisor_start: ?u64 = null,
    /// The session holding every process of the run, background jobs too.
    sid: ?i32 = null,
    started_ms: i64 = 0,
    ended_ms: ?i64 = null,
    status: ?u8 = null,
    signal: ?[]const u8 = null,
    /// What the supervisor last wrote: `running`, `exited`, `killed` or
    /// `lost`. Readers trust the directory lock over a stale `running`.
    state: []const u8 = "running",
    session: ?[]const u8 = null,
    tty: bool = false,
};

pub const State = enum {
    running,
    exited,
    killed,
    lost,

    pub fn finished(self: State) bool {
        return self != .running;
    }
};

pub const Run = struct {
    meta: Meta,
    state: State,
    bytes: u64,
    dir: [:0]const u8,

    fn elapsedMs(self: Run, now: i64) i64 {
        const end = self.meta.ended_ms orelse if (self.state == .running) now else self.meta.started_ms;
        return end - self.meta.started_ms;
    }

    /// The status `run wait` returns: the exit status, or 128 + the signal.
    fn exitStatus(self: Run) u8 {
        return self.meta.status orelse 0;
    }
};

/// The state a run is in, from its meta data and whether its supervisor
/// still holds the directory lock.
fn deriveState(meta: Meta, supervisor_alive: bool) State {
    if (std.mem.eql(u8, meta.state, "lost")) return .lost;
    if (meta.status != null) return if (meta.signal != null) .killed else .exited;
    return if (supervisor_alive) .running else .lost;
}

fn encodeMeta(arena: std.mem.Allocator, meta: Meta) ![]u8 {
    var text = try std.json.Stringify.valueAlloc(arena, meta, .{});
    text = try arena.realloc(text, text.len + 1);
    text[text.len - 1] = '\n';
    return text;
}

fn decodeMeta(arena: std.mem.Allocator, bytes: []const u8) ?Meta {
    return wire.parseJson(Meta, arena, bytes);
}

fn writeMeta(arena: std.mem.Allocator, dir: []const u8, meta: Meta) bool {
    const path = std.fmt.allocPrint(arena, "{s}/meta.json", .{dir}) catch return false;
    const bytes = encodeMeta(arena, meta) catch return false;
    return atomic_file.publish(arena, path, bytes);
}

/// Loads `<runs>/<name>`. Null when the run does not exist or has not
/// written its meta data yet.
fn load(arena: std.mem.Allocator, runs: []const u8, name: []const u8) ?Run {
    const dir = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ runs, name }, 0) catch return null;
    const meta_path = std.fmt.allocPrintSentinel(arena, "{s}/meta.json", .{dir}, 0) catch return null;
    var meta = readMetaFile(arena, meta_path) orelse return null;
    var alive = false;
    if (meta.status == null) {
        if (state.openDirFd(dir)) |fd| {
            alive = state.lockHeld(fd);
            _ = linux.close(fd);
        }
        // The supervisor writes the final meta data before its exit frees
        // the lock, so a free lock means a fresh read is the final one.
        if (!alive) meta = readMetaFile(arena, meta_path) orelse return null;
    }
    const log_path = std.fmt.allocPrint(arena, "{s}/output.log", .{dir}) catch return null;
    return .{ .meta = meta, .state = deriveState(meta, alive), .bytes = state.fileSizeOr0(arena, log_path), .dir = dir };
}

fn readMetaFile(arena: std.mem.Allocator, path: [:0]const u8) ?Meta {
    const bytes = (fs.readFileAlloc(arena, path, 1 << 20) catch return null) orelse return null;
    return decodeMeta(arena, bytes);
}

/// The same through an open descriptor of the run's directory.
fn readMetaAt(arena: std.mem.Allocator, dir_fd: i32, name: [:0]const u8) ?Meta {
    const rc = linux.openat(dir_fd, name.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const bytes = fs.readFdAlloc(arena, fd, 1 << 20) catch return null;
    return decodeMeta(arena, bytes);
}

/// Every run with meta data, oldest first.
pub fn loadAll(arena: std.mem.Allocator, runs: [:0]const u8) []Run {
    var list: std.ArrayList(Run) = .empty;
    var dir = fs.openDir(runs) orelse return &.{};
    defer dir.close();
    while (dir.next()) |entry| {
        if (!state.validName(entry.name)) continue;
        const name = arena.dupe(u8, entry.name) catch break;
        const run = load(arena, runs, name) orelse continue;
        list.append(arena, run) catch break;
    }
    std.mem.sort(Run, list.items, {}, struct {
        fn lessThan(_: void, a: Run, b: Run) bool {
            if (a.meta.started_ms != b.meta.started_ms) return a.meta.started_ms < b.meta.started_ms;
            return std.mem.lessThan(u8, a.meta.name, b.meta.name);
        }
    }.lessThan);
    return list.items;
}

/// A finished run bound for a sweep or `run rm`, with its meta data reread
/// once its supervisor was seen to be gone. `fd` holds the runs directory's
/// lock; closing it releases the lock.
const Locked = struct { fd: i32, meta: Meta };

/// Binds an act on a previously loaded run to that run. Takes the runs
/// directory's lock, so no other sweep or `run rm` is acting, then opens the
/// run's directory and checks through it that the meta data still describes
/// `run` and that no supervisor holds the run's lock. It only probes that
/// lock: holding it would make the run look live to every reader, and `run
/// kill` would then signal a group nobody supervises. The meta data is read
/// once more after the probe, since a supervisor writes its final record
/// before its exit frees the lock. Null when the run is live, gone, or the
/// name now belongs to another run, so a stale load never deletes or rewrites
/// a successor. Nothing takes a freed run lock again, and a directory is only
/// replaced once removed, which needs the lock this holds. A new run holds
/// its lock before it writes meta data, so a directory with none yet is
/// skipped before the probe could get in the supervisor's way. The caller
/// acts on the returned meta data, not on the earlier load, then closes the fd.
/// With `block` false a busy runs directory lock gives null at once.
fn lockLoaded(arena: std.mem.Allocator, run: Run, block: bool) ?Locked {
    const runs = arena.dupeZ(u8, std.fs.path.dirname(run.dir) orelse return null) catch return null;
    const lock_fd = state.openDirFd(runs) orelse return null;
    if (if (block) state.lockWait(lock_fd) else state.tryLock(lock_fd)) {
        if (state.openDirFd(run.dir)) |fd| {
            defer _ = linux.close(fd);
            if (readMetaAt(arena, fd, "meta.json")) |first| {
                if (sameRun(run.meta, first) and !state.lockHeld(fd)) {
                    if (readMetaAt(arena, fd, "meta.json")) |now_meta| {
                        if (sameRun(run.meta, now_meta)) return .{ .fd = lock_fd, .meta = now_meta };
                    }
                }
            }
        }
    }
    _ = linux.close(lock_fd);
    return null;
}

/// Deletes `run`'s directory if it is still that run and not live.
fn removeLoaded(arena: std.mem.Allocator, run: Run, block: bool) bool {
    const held = lockLoaded(arena, run, block) orelse return false;
    defer _ = linux.close(held.fd);
    return fs.removeTree(arena, run.dir);
}

/// Deletes finished runs that ended at least `ttl_ms` ago, and records
/// `lost` for runs whose supervisor died without writing a status. A finished
/// run with no recorded end (its supervisor died, or its final publication
/// failed) is given one now and kept: neither its start nor its last output
/// says when it ended, and a quiet run must still be kept for the whole
/// interval. Returns the runs that are left, oldest first. With `block` false
/// (the daemon, whose event loop must not stall behind a paused CLI holding
/// the runs directory lock) a run whose lock is busy is left for a later pass.
pub fn sweep(arena: std.mem.Allocator, runs: [:0]const u8, ttl_ms: i64, block: bool) []Run {
    const now = clock.nowMs();
    const all = loadAll(arena, runs);
    var kept: usize = 0;
    for (all) |run| {
        if (run.state.finished()) {
            if (run.meta.ended_ms) |ended| {
                if (now - ended >= ttl_ms and removeLoaded(arena, run, block)) continue;
            } else recordEnd(arena, run, now, block);
        }
        all[kept] = run;
        kept += 1;
    }
    return all[0..kept];
}

/// Gives a finished `run` that had no recorded end the end `now`, and
/// `"state":"lost"` if no status was recorded either. The change is made to
/// the meta data reread under the lock, and only if that copy still has no
/// end, so a concurrent sweep's earlier stamp (or a supervisor's final record
/// that landed after the load) is kept. A failed write leaves the end
/// unknown, so a later sweep tries again rather than expiring the run.
fn recordEnd(arena: std.mem.Allocator, run: Run, now: i64, block: bool) void {
    const held = lockLoaded(arena, run, block) orelse return;
    defer _ = linux.close(held.fd);
    if (held.meta.ended_ms != null) return;
    var meta = held.meta;
    meta.ended_ms = now;
    if (meta.status == null) meta.state = "lost";
    _ = writeMeta(arena, run.dir, meta);
}

fn ttlMs(ctx: Context) i64 {
    return state.envSeconds(ctx.envp, "WSH_RUN_TTL", default_ttl_s) * 1000;
}

/// `run ...`: `argv[0]` is the command name.
pub fn command(ctx: Context, argv: []const []const u8) u8 {
    if (argv.len < 2) {
        ctx.err(usage);
        return 2;
    }
    const sub = argv[1];
    const rest = argv[2..];
    if (eql(sub, "--help") or eql(sub, "-h")) {
        ctx.out(usage);
        return 0;
    }
    if (eql(sub, "status")) return status(ctx, rest);
    if (eql(sub, "wait")) return wait(ctx, rest);
    if (eql(sub, "logs")) return logs(ctx, rest);
    if (eql(sub, "kill")) return kill(ctx, rest);
    if (eql(sub, "rm")) return remove(ctx, rest);
    if (sub.len != 0 and sub[0] == '-') return start(ctx, argv[1..]);
    ctx.errFmt("wsh: run: {s}: unknown subcommand\n", .{sub});
    ctx.err(usage);
    return 2;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn usageError(ctx: Context) u8 {
    ctx.err(usage);
    return 2;
}

/// `--name value` or `--name=value`. Advances `index` past a separate value.
fn optionValue(args: []const []const u8, index: *usize, long: []const u8) ?[]const u8 {
    const arg = args[index.*];
    if (arg.len > long.len and std.mem.startsWith(u8, arg, long) and arg[long.len] == '=') return arg[long.len + 1 ..];
    if (!eql(arg, long)) return null;
    if (index.* + 1 >= args.len) return null;
    index.* += 1;
    return args[index.*];
}

fn isOption(arg: []const u8, long: []const u8) bool {
    return eql(arg, long) or (std.mem.startsWith(u8, arg, long) and arg.len > long.len and arg[long.len] == '=');
}

/// The runs directory for a read-only command. Null when nothing was ever
/// started, which callers report as an unknown run.
fn runsDir(ctx: Context) ?[:0]const u8 {
    const root = state.dirPath(ctx.arena, ctx.envp) catch return null;
    return std.fmt.allocPrintSentinel(ctx.arena, "{s}/runs", .{root}, 0) catch null;
}

fn loadNamed(ctx: Context, name: []const u8) ?Run {
    if (!state.validName(name)) {
        ctx.errFmt("wsh: run: {s}: invalid run name\n", .{name});
        return null;
    }
    const runs = runsDir(ctx) orelse return null;
    return load(ctx.arena, runs, name) orelse {
        ctx.errFmt("wsh: run: {s}: no such run\n", .{name});
        return null;
    };
}

// --- start ---------------------------------------------------------------------

const StartOptions = struct {
    detach: bool = false,
    name: ?[]const u8 = null,
    tty: bool = false,
    words: []const []const u8 = &.{},
};

fn parseStart(args: []const []const u8) ?StartOptions {
    var options = StartOptions{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (eql(arg, "--")) {
            index += 1;
            break;
        }
        if (eql(arg, "-d") or eql(arg, "--detach")) {
            options.detach = true;
        } else if (eql(arg, "--tty") or eql(arg, "-t")) {
            options.tty = true;
        } else if (isOption(arg, "--name")) {
            options.name = optionValue(args, &index, "--name") orelse return null;
        } else if (arg.len > 1 and arg[0] == '-') {
            return null;
        } else break;
    }
    options.words = args[index..];
    if (options.words.len == 0) return null;
    return options;
}

/// Words are joined with spaces and run as one command line, as `ssh` does,
/// so `run -d -- cargo test` and `run -d -- 'make 2>&1 | tee log'` both work.
fn joinWords(arena: std.mem.Allocator, words: []const []const u8) ![]const u8 {
    return std.mem.join(arena, " ", words);
}

/// The next free `run-N`, one past the highest number in use.
fn nextAutoNumber(runs: [:0]const u8) u64 {
    var highest: u64 = 0;
    var dir = fs.openDir(runs) orelse return 1;
    defer dir.close();
    while (dir.next()) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "run-")) continue;
        const n = std.fmt.parseInt(u64, entry.name[4..], 10) catch continue;
        highest = @max(highest, n);
    }
    return highest + 1;
}

const Launch = struct {
    ctx: Context,
    name: []const u8,
    command: []const u8,
    dir: [:0]const u8,
    log_fd: i32,
    dir_fd: i32,
    ready_fd: i32,
    tty: bool,
    session: ?[]const u8,
    started_ms: i64,
};

fn start(ctx: Context, args: []const []const u8) u8 {
    const options = parseStart(args) orelse return usageError(ctx);
    if (!options.detach) {
        ctx.err("wsh: run: use -d to start a background run\n");
        return usageError(ctx);
    }
    if (options.name) |name| {
        if (!state.validName(name)) {
            ctx.errFmt("wsh: run: {s}: invalid run name\n", .{name});
            return 2;
        }
    }
    const arena = ctx.arena;
    const root = state.ensureDir(ctx, "run") orelse return 1;
    const runs = state.ensureSubdir(ctx, root, "runs", "run") orelse return 1;
    _ = sweep(arena, runs, ttlMs(ctx), true);

    const command_text = joinWords(arena, options.words) catch return 1;
    var name: []const u8 = undefined;
    var dir: [:0]const u8 = undefined;
    var attempt: u64 = if (options.name == null) nextAutoNumber(runs) else 0;
    while (true) : (attempt += 1) {
        name = options.name orelse (std.fmt.allocPrint(arena, "run-{d}", .{attempt}) catch return 1);
        dir = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ runs, name }, 0) catch return 1;
        switch (linux.errno(linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o700))) {
            .SUCCESS => break,
            .EXIST => if (options.name != null) {
                ctx.errFmt("wsh: run: {s}: already exists\n", .{name});
                return 1;
            },
            else => {
                ctx.errFmt("wsh: run: {s}: cannot create the run directory\n", .{dir});
                return 1;
            },
        }
    }

    const log_path = std.fmt.allocPrintSentinel(arena, "{s}/output.log", .{dir}, 0) catch return 1;
    const log_rc = linux.openat(linux.AT.FDCWD, log_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(log_rc) != .SUCCESS) {
        ctx.errFmt("wsh: run: {s}: cannot create the output log\n", .{log_path});
        _ = fs.removeTree(arena, dir);
        return 1;
    }
    const log_fd: i32 = @intCast(log_rc);
    defer _ = linux.close(log_fd);
    const dir_fd = state.openDirFd(dir) orelse return 1;
    defer _ = linux.close(dir_fd);

    var ready: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&ready, .{ .CLOEXEC = true })) != .SUCCESS) return 1;
    defer _ = linux.close(ready[0]);

    const launch = Launch{
        .ctx = ctx,
        .name = name,
        .command = command_text,
        .dir = dir,
        .log_fd = log_fd,
        .dir_fd = dir_fd,
        .ready_fd = ready[1],
        .tty = options.tty,
        .session = ctx.getEnv("WSH_SESSION"),
        .started_ms = clock.nowMs(),
    };
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) {
        _ = linux.close(ready[1]);
        ctx.err("wsh: run: cannot fork\n");
        _ = fs.removeTree(arena, dir);
        return 1;
    }
    if (rc == 0) detach(&launch);
    _ = linux.close(ready[1]);
    _ = proc.waitPid(@intCast(rc), 0);

    var byte: [1]u8 = undefined;
    if (sys.readAll(ready[0], &byte) != 1) {
        ctx.errFmt("wsh: run: {s}: the run did not start\n", .{name});
        _ = fs.removeTree(arena, dir);
        return 1;
    }
    ctx.outFmt("{s}\n", .{name});
    return 0;
}

/// The first child: leaves the caller's session so terminal hangups and
/// job-control signals do not reach the run, then forks the supervisor and
/// exits at once, so the caller never has a child to reap later.
fn detach(launch: *const Launch) noreturn {
    _ = sys.setsid();
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) linux.exit(1);
    if (rc == 0) supervise(launch);
    linux.exit(0);
}

/// Closes every descriptor above 2 except those in `keep`, so the run does
/// not hold the caller's pipes or terminal open.
pub fn keepOnly(keep: []const i32) void {
    var highest: i32 = 2;
    for (keep) |fd| highest = @max(highest, fd);
    var fd: i32 = 3;
    while (fd < highest) : (fd += 1) {
        if (std.mem.indexOfScalar(i32, keep, fd) == null) _ = linux.close(fd);
    }
    _ = linux.close_range(highest + 1, std.math.maxInt(i32), .{ .UNSHARE = false, .CLOEXEC = false });
}

fn supervise(launch: *const Launch) noreturn {
    proc.resetSignals();
    var ignore = std.mem.zeroes(linux.Sigaction);
    ignore.handler = .{ .handler = linux.SIG.IGN };
    _ = linux.sigaction(.PIPE, &ignore, null);
    state.nullStdio();

    const log_fd = launch.log_fd;
    const dir_fd = launch.dir_fd;
    const ready_fd = launch.ready_fd;
    keepOnly(&.{ log_fd, dir_fd, ready_fd });
    if (!state.tryLock(dir_fd)) linux.exit(1);

    const pair: ?pty.Pair = if (launch.tty) (pty.open(40, 120) orelse linux.exit(1)) else null;
    if (pair) |p| pty.plainNewlines(p.slave);
    var sync: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&sync, .{ .CLOEXEC = true })) != .SUCCESS) linux.exit(1);
    // The worker waits on `go` until the meta data is published, so a run
    // the launcher reports as not started never ran any of its command.
    var go: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&go, .{ .CLOEXEC = true })) != .SUCCESS) linux.exit(1);

    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) linux.exit(1);
    if (rc == 0) {
        _ = linux.close(sync[0]);
        _ = linux.close(go[1]);
        _ = linux.close(ready_fd);
        _ = linux.close(dir_fd);
        work(launch, log_fd, pair, sync[1], go[0]);
    }
    const pid: i32 = @intCast(rc);
    _ = linux.close(sync[1]);
    _ = linux.close(go[0]);
    if (pair == null) sys.setpgid(pid, pid);
    if (pair) |p| _ = linux.close(p.slave);
    // The worker reports once it leads its own group, so `run kill` cannot
    // race its setup.
    var byte: [1]u8 = undefined;
    _ = sys.readAll(sync[0], &byte);
    _ = linux.close(sync[0]);

    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const arena = arena_state.allocator();
    var meta = Meta{
        .name = launch.name,
        .command = launch.command,
        .cwd = launch.ctx.cwd,
        .pid = pid,
        .pgid = pid,
        .supervisor = linux.getpid(),
        .supervisor_start = if (state.processIds(linux.getpid())) |ids| ids.start else null,
        .sid = if (pair != null) pid else state.getsid(),
        .started_ms = launch.started_ms,
        .session = launch.session,
        .tty = launch.tty,
    };
    if (!writeMeta(arena, launch.dir, meta)) {
        // Closing `go` unwritten makes the worker exit before the command.
        proc.signalGroup(pid, .KILL);
        linux.exit(1);
    }
    _ = sys.writeAll(go[1], "g");
    _ = linux.close(go[1]);
    _ = sys.writeAll(ready_fd, "r");
    _ = linux.close(ready_fd);

    const outcome = if (pair) |p| relay(p.master, log_fd, pid) else proc.waitPid(pid, 0);
    meta.ended_ms = clock.nowMs();
    if (outcome) |st| {
        meta.status = st.exitCode();
        if (st.kind == .signaled) {
            meta.signal = proc.signalName(st.sig);
            meta.state = "killed";
        } else meta.state = "exited";
    } else meta.state = "lost";
    _ = writeMeta(arena, launch.dir, meta);
    linux.exit(0);
}

/// Copies the terminal's output into the log until the worker has exited
/// and nothing more is buffered. Background children may keep the terminal
/// open, so the worker's exit, not end of file, ends the run.
fn relay(master: i32, log_fd: i32, pid: i32) ?proc.Status {
    var buf: [65536]u8 = undefined;
    var finished: ?proc.Status = null;
    while (true) {
        var fds = [_]linux.pollfd{.{ .fd = master, .events = linux.POLL.IN, .revents = 0 }};
        const ready = linux.poll(&fds, 1, if (finished != null) 0 else 100);
        if (linux.errno(ready) == .SUCCESS and ready > 0 and fds[0].revents & (linux.POLL.IN | linux.POLL.HUP) != 0) {
            const n = sys.readSome(master, &buf) orelse break;
            if (n == 0) break;
            _ = sys.writeAll(log_fd, buf[0..n]);
            continue;
        }
        if (finished != null) break;
        finished = proc.waitPid(pid, linux.W.NOHANG);
    }
    return finished orelse proc.waitPid(pid, 0);
}

fn work(launch: *const Launch, log_fd: i32, pair: ?pty.Pair, sync_fd: i32, go_fd: i32) noreturn {
    if (pair) |p| {
        _ = sys.setsid();
        _ = pty.makeControlling(p.slave);
        for ([_]i32{ 0, 1, 2 }) |target| _ = linux.dup3(p.slave, target, 0);
        _ = linux.close(p.master);
        _ = linux.close(p.slave);
    } else {
        sys.setpgid(0, 0);
        state.nullStdio();
        _ = linux.dup3(log_fd, 1, 0);
        _ = linux.dup3(log_fd, 2, 0);
    }
    _ = linux.close(log_fd);
    _ = sys.writeAll(sync_fd, "w");
    _ = linux.close(sync_fd);
    // End of file instead of a byte means the meta data was not published
    // and the launcher reports that the run did not start, so nothing runs.
    var go: [1]u8 = undefined;
    if (sys.readAll(go_fd, &go) != 1) linux.exit(1);
    _ = linux.close(go_fd);
    proc.resetSignals();

    const ctx = launch.ctx;
    if (ctx.sh) |sh| {
        // As a builtin, the run inherits the shell's functions and variables,
        // like a `parallel` task.
        sh.jobs = .{};
        sh.pid = linux.getpid();
        sh.interactive = false;
        sh.job_control = false;
        sh.tty_fd = -1;
        sh.default_in = 0;
        sh.default_out = 1;
        sh.default_err = 2;
        sh.last_bg_pid = 0;
        sh.should_exit = false;
        sh.return_pending = false;
        sh.break_pending = false;
        sh.continue_pending = false;
        sh.setEnv("WSH_RUN", launch.name) catch {};
        strict.enterSubshell(sh);
        strict.exitChild(sh, ctx.run_source.?(sh, launch.command));
    }
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    const arena = arena_state.allocator();
    const argv = proc.buildArgv(arena, &.{ "wsh", "-c", launch.command }) catch linux.exit(126);
    const envp = withEnv(arena, ctx.envp, "WSH_RUN", launch.name) catch linux.exit(126);
    const err = linux.errno(os.execSelf(argv, envp));
    var buf: [256]u8 = undefined;
    sys.writeStr(2, std.fmt.bufPrint(&buf, "wsh: run: cannot execute the shell: {s}\n", .{proc.errorText(err)}) catch "wsh: run: cannot execute the shell\n");
    linux.exit(126);
}

/// `envp` with `name=value` in place of any existing entry for `name`.
fn withEnv(arena: std.mem.Allocator, envp: [*:null]const ?[*:0]const u8, name: []const u8, value: []const u8) ![*:null]const ?[*:0]const u8 {
    var list: std.ArrayList(?[*:0]const u8) = .empty;
    var index: usize = 0;
    while (envp[index]) |entry| : (index += 1) {
        const text = std.mem.span(entry);
        if (text.len > name.len and text[name.len] == '=' and std.mem.eql(u8, text[0..name.len], name)) continue;
        try list.append(arena, entry);
    }
    try list.append(arena, (try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{ name, value }, 0)).ptr);
    try list.append(arena, null);
    return @ptrCast(list.items.ptr);
}

// --- status --------------------------------------------------------------------

fn status(ctx: Context, args: []const []const u8) u8 {
    var json = false;
    var name: ?[]const u8 = null;
    for (args) |arg| {
        if (eql(arg, "--json")) {
            json = true;
        } else if (arg.len != 0 and arg[0] == '-') {
            return usageError(ctx);
        } else if (name == null) {
            name = arg;
        } else return usageError(ctx);
    }
    const now = clock.nowMs();
    if (name) |one| {
        const run = loadNamed(ctx, one) orelse return 1;
        if (json) printJson(ctx, run, now) else printRow(ctx, run, now);
        return 0;
    }
    const runs = runsDir(ctx) orelse return 0;
    const all = sweep(ctx.arena, runs, ttlMs(ctx), true);
    if (!json and all.len != 0) ctx.out("NAME             STATE    STATUS  ELAPSED        BYTES  COMMAND\n");
    for (all) |run| {
        if (json) printJson(ctx, run, now) else printRow(ctx, run, now);
    }
    return 0;
}

fn printRow(ctx: Context, run: Run, now: i64) void {
    var elapsed_buf: [32]u8 = undefined;
    var status_buf: [8]u8 = undefined;
    const status_text = if (run.meta.status) |code| std.fmt.bufPrint(&status_buf, "{d}", .{code}) catch "?" else "-";
    ctx.outFmt("{s: <16} {s: <8} {s: <6}  {s: <8} {d: >10}  {s}\n", .{
        run.meta.name,
        @tagName(run.state),
        status_text,
        state.formatElapsed(&elapsed_buf, run.elapsedMs(now)),
        run.bytes,
        run.meta.command,
    });
}

fn printJson(ctx: Context, run: Run, now: i64) void {
    const text = std.json.Stringify.valueAlloc(ctx.arena, .{
        .name = run.meta.name,
        .state = @tagName(run.state),
        .status = run.meta.status,
        .signal = run.meta.signal,
        .pid = run.meta.pid,
        .pgid = run.meta.pgid,
        .started_ms = run.meta.started_ms,
        .ended_ms = run.meta.ended_ms,
        .elapsed_ms = run.elapsedMs(now),
        .bytes = run.bytes,
        .command = run.meta.command,
        .cwd = run.meta.cwd,
        .session = run.meta.session,
        .tty = run.meta.tty,
    }, .{}) catch return;
    ctx.outFmt("{s}\n", .{text});
}

// --- wait ----------------------------------------------------------------------

/// `run wait` status when the time limit passes first, as in `timeout(1)`.
const timeout_status: u8 = 124;
/// `run wait` status for a run whose supervisor died: its status is unknown.
const lost_status: u8 = 125;

const Matcher = struct {
    text: []const u8,
    compiled: ?regex.Regex,

    fn matches(self: *const Matcher, line: []const u8) bool {
        if (self.compiled) |*re| return (re.match(line) catch null) != null;
        return std.mem.indexOf(u8, line, self.text) != null;
    }
};

/// Scans `output.log` for a matching line, reading only what is new.
const LineScanner = struct {
    fd: i32,
    offset: u64 = 0,
    /// The current line so far, which has no newline yet.
    partial: std.ArrayList(u8) = .empty,

    const max_partial = 1 << 20;

    /// The first matching line in the new output, if any. `at_end` also
    /// tries a last line without a newline.
    fn scan(self: *LineScanner, arena: std.mem.Allocator, matcher: *const Matcher, at_end: bool) ?[]const u8 {
        var buf: [65536]u8 = undefined;
        while (true) {
            const rc = linux.pread(self.fd, &buf, buf.len, @intCast(self.offset));
            if (linux.errno(rc) != .SUCCESS or rc == 0) break;
            const chunk = buf[0..rc];
            self.offset += rc;
            var rest: []const u8 = chunk;
            while (std.mem.indexOfScalar(u8, rest, '\n')) |newline| {
                const piece = rest[0..newline];
                rest = rest[newline + 1 ..];
                const line = if (self.partial.items.len == 0) piece else blk: {
                    self.partial.appendSlice(arena, piece) catch {};
                    break :blk self.partial.items;
                };
                if (matcher.matches(line)) return arena.dupe(u8, line) catch line;
                self.partial.clearRetainingCapacity();
            }
            // Only whole lines match, so the line printed is the one the
            // program wrote (`READY on 8080`, not `READY on `); a last line
            // without a newline is tried once the run has ended.
            if (self.partial.items.len + rest.len <= max_partial) self.partial.appendSlice(arena, rest) catch {};
        }
        if (at_end and self.partial.items.len != 0 and matcher.matches(self.partial.items)) return self.partial.items;
        return null;
    }
};

fn wait(ctx: Context, args: []const []const u8) u8 {
    var name: ?[]const u8 = null;
    var pattern: ?[]const u8 = null;
    var use_regex = false;
    var timeout_ms: ?i64 = null;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (isOption(arg, "--match")) {
            pattern = optionValue(args, &index, "--match") orelse return usageError(ctx);
        } else if (isOption(arg, "--timeout")) {
            const text = optionValue(args, &index, "--timeout") orelse return usageError(ctx);
            timeout_ms = state.parseDuration(text) orelse {
                ctx.errFmt("wsh: run: {s}: invalid duration\n", .{text});
                return 2;
            };
        } else if (eql(arg, "--regex")) {
            use_regex = true;
        } else if (arg.len != 0 and arg[0] == '-') {
            return usageError(ctx);
        } else if (name == null) {
            name = arg;
        } else return usageError(ctx);
    }
    const run_name = name orelse return usageError(ctx);
    var run = loadNamed(ctx, run_name) orelse return 1;
    const arena = ctx.arena;

    var matcher: ?Matcher = null;
    if (pattern) |text| {
        matcher = .{ .text = text, .compiled = null };
        if (use_regex) {
            matcher.?.compiled = regex.compile(arena, text) catch |e| {
                ctx.errFmt("wsh: run: {s}: {s}\n", .{ text, regex.errorMessage(e) });
                return 2;
            };
        }
    }
    const log_path = std.fmt.allocPrintSentinel(arena, "{s}/output.log", .{run.dir}, 0) catch return 1;
    var scanner = LineScanner{ .fd = sys.openRead(log_path) orelse -1 };
    defer if (scanner.fd >= 0) sys.closeFd(scanner.fd);
    const runs = runsDir(ctx) orelse return 1;
    // The log is opened by name after the meta data was read, so the run
    // may have expired and its name been reused in between. A run's meta
    // data is never rewritten under another directory, so if a fresh read
    // still names the same run, the log opened before it is that run's.
    if (matcher != null and scanner.fd >= 0) {
        const check = load(arena, runs, run_name) orelse {
            ctx.errFmt("wsh: run: {s}: removed while waiting\n", .{run_name});
            return 1;
        };
        if (!sameRun(run.meta, check.meta)) {
            ctx.errFmt("wsh: run: {s}: removed while waiting\n", .{run_name});
            return 1;
        }
        run = check;
    }

    // inotify wakes the wait on new output or a rewritten `meta.json`; the
    // poll timeout still catches a supervisor that dies without writing. The
    // watch is made only when the wait has to sleep: tearing it down costs
    // the exiting process about 15 ms in the kernel.
    var notify: i32 = -1;
    var watch_tried = false;
    defer if (notify >= 0) sys.closeFd(notify);

    const deadline = if (timeout_ms) |ms| clock.deadlineAfterMs(ms) else null;
    while (true) {
        if (matcher) |*m| {
            if (scanner.fd >= 0) {
                if (scanner.scan(arena, m, false)) |line| {
                    ctx.outFmt("{s}\n", .{line});
                    return 0;
                }
            }
        }
        if (run.state.finished()) break;
        var wait_ms: i64 = 500;
        if (deadline) |limit| {
            const left = limit - clock.monotonicMs();
            if (left <= 0) {
                ctx.errFmt("wsh: run: {s}: timed out\n", .{run_name});
                return timeout_status;
            }
            wait_ms = @min(wait_ms, left);
        }
        if (!watch_tried) {
            // Look again before the first sleep: anything written before the
            // watch existed raises no event.
            watch_tried = true;
            // Without inotify (macOS) the wait below polls.
            if (os.is_darwin) continue;
            const rc = linux.inotify_init1(linux.IN.CLOEXEC | linux.IN.NONBLOCK);
            if (linux.errno(rc) == .SUCCESS) {
                notify = @intCast(rc);
                _ = linux.inotify_add_watch(notify, run.dir.ptr, linux.IN.MODIFY | linux.IN.MOVED_TO | linux.IN.DELETE_SELF);
            }
        } else if (notify >= 0) {
            var fds = [_]linux.pollfd{.{ .fd = notify, .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&fds, 1, @intCast(wait_ms));
            var events: [4096]u8 align(8) = undefined;
            while (sys.readSome(notify, &events)) |n| {
                if (n == 0) break;
            }
        } else clock.sleepMs(@intCast(@min(wait_ms, 50)));
        if (interrupted(ctx)) return 130;
        const next = load(arena, runs, run_name) orelse {
            ctx.errFmt("wsh: run: {s}: removed while waiting\n", .{run_name});
            return 1;
        };
        // The run may expire and its name be reused while this waits: the
        // replacement's status and end say nothing about the run waited for.
        if (!sameRun(run.meta, next.meta)) {
            ctx.errFmt("wsh: run: {s}: removed while waiting\n", .{run_name});
            return 1;
        }
        run = next;
    }

    if (matcher) |*m| {
        if (scanner.fd >= 0) {
            if (scanner.scan(arena, m, true)) |line| {
                ctx.outFmt("{s}\n", .{line});
                return 0;
            }
        }
    }
    if (run.state == .lost) {
        ctx.errFmt("wsh: run: {s}: lost; its supervisor ended without recording a status\n", .{run_name});
        return lost_status;
    }
    if (matcher != null) {
        ctx.errFmt("wsh: run: {s}: ended with status {d} before a line matched\n", .{ run_name, run.exitStatus() });
        return if (run.exitStatus() != 0) run.exitStatus() else 1;
    }
    return run.exitStatus();
}

/// True when two reads of a run's meta data describe the same run: a run
/// keeps its start time and supervisor for life, and a new run under the
/// same name gets new ones.
fn sameRun(a: Meta, b: Meta) bool {
    return a.started_ms == b.started_ms and std.meta.eql(a.supervisor, b.supervisor);
}

/// Ctrl-C in an interactive shell ends a blocking `run wait`.
fn interrupted(ctx: Context) bool {
    const sh = ctx.sh orelse return false;
    return sh.interrupted;
}

// --- logs ----------------------------------------------------------------------

const LogsMode = union(enum) { all, head: u64, tail: u64, since: u64 };

fn logs(ctx: Context, args: []const []const u8) u8 {
    var name: ?[]const u8 = null;
    var mode: LogsMode = .all;
    var json = false;
    var query: Query = .{};
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (eql(arg, "--json")) {
            json = true;
            continue;
        }
        if (query.take(args, &index)) |taken| {
            if (!taken) return usageError(ctx);
            continue;
        }
        const kinds = [_][]const u8{ "--tail", "--head", "--since" };
        const kind = for (kinds, 0..) |long, k| {
            if (isOption(arg, long)) break k;
        } else null;
        if (kind) |k| {
            if (std.meta.activeTag(mode) != .all) return usageError(ctx);
            const text = optionValue(args, &index, kinds[k]) orelse return usageError(ctx);
            const n = std.fmt.parseInt(u64, text, 10) catch {
                ctx.errFmt("wsh: run: {s}: invalid number\n", .{text});
                return 2;
            };
            mode = switch (k) {
                0 => .{ .tail = n },
                1 => .{ .head = n },
                else => .{ .since = n },
            };
            continue;
        }
        if (arg.len != 0 and arg[0] == '-') return usageError(ctx);
        if (name != null) return usageError(ctx);
        name = arg;
    }
    const run_name = name orelse return usageError(ctx);
    const run = loadNamed(ctx, run_name) orelse return 1;
    const arena = ctx.arena;
    const log_path = std.fmt.allocPrintSentinel(arena, "{s}/output.log", .{run.dir}, 0) catch return 1;
    if (query.wanted()) {
        // Questions about the whole log; a byte range would cut lines apart.
        if (std.meta.activeTag(mode) != .all) return usageError(ctx);
        return query.answer(ctx, log_path, json);
    }
    const fd = sys.openRead(log_path) orelse {
        ctx.errFmt("wsh: run: {s}: cannot read the output log\n", .{run_name});
        return 1;
    };
    defer sys.closeFd(fd);
    const size = run.bytes;

    const range: struct { start: u64, end: u64 } = switch (mode) {
        .all => .{ .start = 0, .end = size },
        .since => |offset| .{ .start = @min(offset, size), .end = size },
        .head => |lines| .{ .start = 0, .end = headEnd(fd, size, lines) },
        .tail => |lines| .{ .start = tailStart(fd, size, lines), .end = size },
    };
    if (json) {
        const data = arena.alloc(u8, range.end - range.start) catch return 1;
        const n = preadAll(fd, data, range.start);
        const text = std.json.Stringify.valueAlloc(arena, .{
            .name = run.meta.name,
            .state = @tagName(run.state),
            .offset = range.start,
            .next_offset = range.start + n,
            .data = validUtf8(arena, data[0..n]) catch return 1,
        }, .{}) catch return 1;
        ctx.outFmt("{s}\n", .{text});
        return 0;
    }
    var buf: [65536]u8 = undefined;
    var offset = range.start;
    while (offset < range.end) {
        const want: usize = @intCast(@min(buf.len, range.end - offset));
        const n = preadAll(fd, buf[0..want], offset);
        if (n == 0) break;
        if (sys.writeAll(ctx.stdout, buf[0..n]) != .ok) return 1;
        offset += n;
    }
    if (std.meta.activeTag(mode) == .since) ctx.errFmt("next_offset={d}\n", .{offset});
    return 0;
}

/// `run logs --budget/--find/--grep/--failures/--stats`: the log is handed
/// to the `out` builtin, which answers within a byte budget.
const Query = struct {
    budget: ?[]const u8 = null,
    find: ?[]const u8 = null,
    grep: ?[]const u8 = null,
    failures: bool = false,
    stats: bool = false,
    limit: ?[]const u8 = null,
    context: ?[]const u8 = null,

    /// Consumes a query option at `args[index.*]`: null when it is not one,
    /// false when it is malformed or repeats another question.
    fn take(self: *Query, args: []const []const u8, index: *usize) ?bool {
        const arg = args[index.*];
        if (eql(arg, "--failures") or eql(arg, "--stats")) {
            if (self.question() != null) return false;
            if (eql(arg, "--failures")) self.failures = true else self.stats = true;
            return true;
        }
        const options = [_][]const u8{ "--budget", "--find", "--grep", "--limit", "--context" };
        for (options, 0..) |long, k| {
            if (!isOption(arg, long)) continue;
            const value = optionValue(args, index, long) orelse return false;
            switch (k) {
                0 => self.budget = value,
                3 => self.limit = value,
                4 => self.context = value,
                1 => {
                    if (self.question() != null) return false;
                    self.find = value;
                },
                else => {
                    if (self.question() != null) return false;
                    self.grep = value;
                },
            }
            return true;
        }
        return null;
    }

    fn question(self: Query) ?[]const u8 {
        if (self.find != null) return "find";
        if (self.grep != null) return "grep";
        if (self.failures) return "failures";
        if (self.stats) return "stats";
        return null;
    }

    fn wanted(self: Query) bool {
        return self.budget != null or self.question() != null;
    }

    fn answer(self: Query, ctx: Context, log_path: [:0]const u8, json: bool) u8 {
        const arena = ctx.arena;
        var argv: std.ArrayList([]const u8) = .empty;
        const subcommand = self.question() orelse "budget";
        argv.appendSlice(arena, &.{ "out", subcommand }) catch return 1;
        if (self.find) |text| argv.append(arena, text) catch return 1;
        if (self.grep) |text| argv.append(arena, text) catch return 1;
        if (self.budget) |size| {
            if (self.question() == null) {
                argv.append(arena, size) catch return 1;
            } else {
                argv.appendSlice(arena, &.{ "--budget", size }) catch return 1;
            }
        }
        if (self.limit) |n| argv.appendSlice(arena, &.{ "--limit", n }) catch return 1;
        if (self.context) |n| argv.appendSlice(arena, &.{ "--context", n }) catch return 1;
        if (json) argv.append(arena, "--json") catch return 1;
        argv.appendSlice(arena, &.{ "--file", log_path }) catch return 1;

        // On the CLI fast path there is no shell; `out` only needs one for
        // its allocator and environment, so a bare one will do.
        var bare: ?Shell = null;
        defer if (bare) |*sh| sh.deinit();
        const sh = ctx.sh orelse blk: {
            bare = Shell.initBare(ctx.gpa) catch return 1;
            break :blk &bare.?;
        };
        return out_builtin.run(.{ .sh = sh, .argv = argv.items, .stdin = ctx.stdin, .stdout = ctx.stdout, .stderr = ctx.stderr });
    }
};

fn preadAll(fd: i32, buf: []u8, offset: u64) usize {
    var total: usize = 0;
    while (total < buf.len) {
        const rc = linux.pread(fd, buf[total..].ptr, buf.len - total, @intCast(offset + total));
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                total += rc;
            },
            .INTR => continue,
            else => break,
        }
    }
    return total;
}

/// The offset just past the `lines`-th newline, or `size`.
fn headEnd(fd: i32, size: u64, lines: u64) u64 {
    if (lines == 0) return 0;
    var buf: [65536]u8 = undefined;
    var offset: u64 = 0;
    var seen: u64 = 0;
    while (offset < size) {
        const n = preadAll(fd, buf[0..@intCast(@min(buf.len, size - offset))], offset);
        if (n == 0) break;
        for (buf[0..n], 0..) |c, i| {
            if (c != '\n') continue;
            seen += 1;
            if (seen == lines) return offset + i + 1;
        }
        offset += n;
    }
    return size;
}

/// The offset where the last `lines` lines begin. A final line without a
/// newline counts as a line.
fn tailStart(fd: i32, size: u64, lines: u64) u64 {
    if (lines == 0 or size == 0) return size;
    var buf: [65536]u8 = undefined;
    var end = size;
    var seen: u64 = 0;
    var last_byte: [1]u8 = undefined;
    // A trailing newline ends the last line rather than starting a new one.
    const skip_final = preadAll(fd, &last_byte, size - 1) == 1 and last_byte[0] == '\n';
    while (end > 0) {
        const len: usize = @intCast(@min(buf.len, end));
        const begin = end - len;
        const n = preadAll(fd, buf[0..len], begin);
        if (n != len) return 0;
        var i = len;
        while (i > 0) {
            i -= 1;
            if (buf[i] != '\n') continue;
            if (skip_final and begin + i == size - 1) continue;
            seen += 1;
            if (seen == lines) return begin + i + 1;
        }
        end = begin;
    }
    return 0;
}

/// `bytes` with each invalid UTF-8 sequence replaced by U+FFFD, so JSON
/// output always carries a string.
fn validUtf8(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            try out.appendSlice(arena, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + len])) {
            try out.appendSlice(arena, bytes[i .. i + len]);
            i += len;
        } else {
            try out.appendSlice(arena, "\u{FFFD}");
            i += 1;
        }
    }
    return out.items;
}

// --- kill and rm ----------------------------------------------------------------

fn kill(ctx: Context, args: []const []const u8) u8 {
    var name: ?[]const u8 = null;
    var sig: u32 = @intFromEnum(linux.SIG.TERM);
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        const spec: ?[]const u8 = if (isOption(arg, "--signal"))
            optionValue(args, &index, "--signal") orelse return usageError(ctx)
        else if (eql(arg, "-s")) blk: {
            index += 1;
            if (index >= args.len) return usageError(ctx);
            break :blk args[index];
        } else if (arg.len > 1 and arg[0] == '-') arg[1..] else null;
        if (spec) |text| {
            sig = @intFromEnum(proc.signalFromName(text) orelse {
                ctx.errFmt("wsh: run: {s}: invalid signal specification\n", .{text});
                return 2;
            });
        } else if (name == null) {
            name = arg;
        } else return usageError(ctx);
    }
    const run_name = name orelse return usageError(ctx);
    const run = loadNamed(ctx, run_name) orelse return 1;
    if (run.state != .running) {
        ctx.errFmt("wsh: run: {s}: not running\n", .{run_name});
        return 1;
    }
    const pgid = liveGroup(run.meta) orelse {
        ctx.errFmt("wsh: run: {s}: not running; its supervisor is gone\n", .{run_name});
        return 1;
    };
    // Listed before anything is signalled: a run that ends half-stopped can no
    // longer be named.
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const known = state.listProcesses(arena_state.allocator()) orelse {
        ctx.errFmt("wsh: run: {s}: not signalled; its background jobs could not be listed\n", .{run_name});
        return 1;
    };
    const err = proc.sendSignal(-pgid, sig);
    if (err != .SUCCESS) {
        ctx.errFmt("wsh: run: {s}: {s}\n", .{ run_name, proc.errorText(err) });
        return 1;
    }
    // Background jobs of the run sit in process groups of their own. Listed
    // again, for one started meanwhile; `known` keeps this from failing.
    if (run.meta.sid) |sid| _ = state.signalSession(sid, run.meta.supervisor orelse 0, pgid, sig, known);
    return 0;
}

/// The process group of a running run, or null unless the supervisor named
/// in `meta` is still the process that started the run. A held run lock alone
/// does not prove that, and a pid or group id may have been reused since. A
/// pidfd pins the supervisor while `/proc` is read: if it is still alive
/// afterwards, what was read was its. The group leader need not be alive: a
/// `--tty` worker can exit while a descendant still writes, and the leader is
/// then a zombie, or reaped while the supervisor drains the output. A group
/// id is not reused while any process is in that group, so only a live
/// leader that is not the supervisor's child (a reused pid) is refused.
/// Where pidfds are unavailable (ENOSYS, or EPERM under a sandbox), the
/// held run lock is taken as proof of life, as before pidfds were used.
fn liveGroup(meta: Meta) ?i32 {
    const supervisor = meta.supervisor orelse return null;
    const pgid = meta.pgid orelse return null;
    if (supervisor <= 0 or pgid <= 0) return null;
    const rc = linux.pidfd_open(supervisor, 0);
    const pidfd: ?i32 = switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .NOSYS, .PERM => null,
        else => return null,
    };
    defer if (pidfd) |fd| {
        _ = linux.close(fd);
    };
    const ids = state.processIds(supervisor) orelse return null;
    if (meta.supervisor_start) |recorded| {
        if (ids.start != recorded) return null;
    }
    if (state.processStat(pgid)) |leader| {
        if (leader.parent != supervisor or leader.group != pgid) return null;
    }
    if (pidfd) |fd| {
        // Signal 0 checks that the pinned supervisor has not exited meanwhile.
        const alive = os.pidfdProbe(fd);
        switch (linux.errno(alive)) {
            .SUCCESS, .NOSYS, .PERM => {},
            else => return null,
        }
    }
    return pgid;
}

fn remove(ctx: Context, args: []const []const u8) u8 {
    if (args.len == 0) return usageError(ctx);
    var result: u8 = 0;
    for (args) |name| {
        const run = loadNamed(ctx, name) orelse {
            result = 1;
            continue;
        };
        // The probe of the run's lock proves no supervisor is left, and the
        // reload proves the name still belongs to the run just loaded.
        const held = lockLoaded(ctx.arena, run, true) orelse {
            ctx.errFmt("wsh: run: {s}: still running or replaced; use `run kill {s}` first\n", .{ name, name });
            result = 1;
            continue;
        };
        defer _ = linux.close(held.fd);
        if (!fs.removeTree(ctx.arena, run.dir)) {
            ctx.errFmt("wsh: run: {s}: cannot remove {s}\n", .{ name, run.dir });
            result = 1;
        }
    }
    return result;
}

const testing = std.testing;

test "meta data round-trips and tolerates unknown and missing fields" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const meta = Meta{ .name = "test", .command = "cargo test", .cwd = "/src", .pid = 41, .pgid = 41, .started_ms = 1000, .ended_ms = 2500, .status = 143, .signal = "TERM", .state = "killed" };
    const bytes = try encodeMeta(arena, meta);
    try testing.expect(std.mem.endsWith(u8, bytes, "}\n"));
    try testing.expect(std.mem.indexOf(u8, bytes, "\"session\":null") != null);
    const back = decodeMeta(arena, bytes).?;
    try testing.expectEqualStrings("cargo test", back.command);
    try testing.expectEqual(@as(?u8, 143), back.status);
    try testing.expectEqualStrings("TERM", back.signal.?);
    try testing.expectEqual(State.killed, deriveState(back, false));

    const minimal = decodeMeta(arena, "{\"name\":\"x\",\"command\":\"true\",\"cwd\":\"/\",\"future\":[1,2]}").?;
    try testing.expect(minimal.status == null and minimal.ended_ms == null);
    try testing.expectEqual(State.running, deriveState(minimal, true));
    try testing.expectEqual(State.lost, deriveState(minimal, false));
    try testing.expect(decodeMeta(arena, "{\"name\":1}") == null);
    try testing.expect(decodeMeta(arena, "not json") == null);
}

test "start options and command words" {
    const options = parseStart(&.{ "-d", "--name", "test", "--", "cargo", "test" }).?;
    try testing.expect(options.detach);
    try testing.expectEqualStrings("test", options.name.?);
    try testing.expectEqual(@as(usize, 2), options.words.len);
    const joined = try joinWords(testing.allocator, options.words);
    defer testing.allocator.free(joined);
    try testing.expectEqualStrings("cargo test", joined);

    const inline_name = parseStart(&.{ "-d", "--name=x", "--tty", "make" }).?;
    try testing.expectEqualStrings("x", inline_name.name.?);
    try testing.expect(inline_name.tty);
    try testing.expect(parseStart(&.{"-d"}) == null);
    try testing.expect(parseStart(&.{ "-d", "--name" }) == null);
    try testing.expect(parseStart(&.{ "-d", "--bogus", "x" }) == null);
}

test "invalid UTF-8 is replaced for JSON output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("ok é", try validUtf8(arena, "ok é"));
    try testing.expectEqualStrings("a\u{FFFD}b", try validUtf8(arena, "a\xffb"));
}

test "line scanner matches lines across reads" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fd_rc = linux.memfd_create("wsh-test", linux.MFD.CLOEXEC);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(fd_rc));
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);

    var scanner = LineScanner{ .fd = fd };
    const matcher = Matcher{ .text = "ready on", .compiled = null };
    try testing.expectEqual(sys.WriteResult.ok, sys.writeAll(fd, "booting\nrea"));
    try testing.expect(scanner.scan(arena, &matcher, false) == null);
    try testing.expectEqual(sys.WriteResult.ok, sys.writeAll(fd, "dy on 8080\nmore\n"));
    try testing.expectEqualStrings("ready on 8080", scanner.scan(arena, &matcher, false).?);

    const anchored = Matcher{ .text = "^done$", .compiled = try regex.compile(arena, "^done$") };
    var second = LineScanner{ .fd = fd, .offset = scanner.offset };
    try testing.expectEqual(sys.WriteResult.ok, sys.writeAll(fd, "not done\ndone"));
    try testing.expect(second.scan(arena, &anchored, false) == null);
    try testing.expectEqualStrings("done", second.scan(arena, &anchored, true).?);
}

test "head and tail find line boundaries" {
    const fd_rc = linux.memfd_create("wsh-test", linux.MFD.CLOEXEC);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(fd_rc));
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    try testing.expectEqual(sys.WriteResult.ok, sys.writeAll(fd, "one\ntwo\nthree\n"));
    try testing.expectEqual(@as(u64, 4), headEnd(fd, 14, 1));
    try testing.expectEqual(@as(u64, 14), headEnd(fd, 14, 9));
    try testing.expectEqual(@as(u64, 8), tailStart(fd, 14, 1));
    try testing.expectEqual(@as(u64, 4), tailStart(fd, 14, 2));
    try testing.expectEqual(@as(u64, 0), tailStart(fd, 14, 5));
    try testing.expectEqual(@as(u64, 8), tailStart(fd, 13, 1));
}

test "a finished run without an end time is kept for the whole interval" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const runs = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-runs-{d}-endms", .{linux.getpid()}, 0);
    _ = fs.removeTree(arena, runs);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, runs.ptr, 0o700)));
    defer _ = fs.removeTree(arena, runs);
    const dir = try std.fmt.allocPrintSentinel(arena, "{s}/quiet", .{runs}, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o700)));
    const now = clock.nowMs();
    // Started a day ago, wrote nothing, and its final record never landed:
    // the supervisor is gone (no lock), so the run is lost.
    const meta = Meta{ .name = "quiet", .command = "x", .cwd = "/", .pid = 1, .pgid = 1, .started_ms = now - 86_400_000 };
    try std.testing.expect(writeMeta(arena, dir, meta));
    try std.testing.expectEqual(@as(usize, 1), sweep(arena, runs, 3_600_000, true).len);
    const after = load(arena, runs, "quiet").?;
    try std.testing.expect(after.meta.ended_ms.? >= now);
    try std.testing.expectEqualStrings("lost", after.meta.state);
    // Its end is now recorded, so expiry counts from there.
    try std.testing.expectEqual(@as(usize, 1), sweep(arena, runs, 3_600_000, true).len);
    try std.testing.expectEqual(@as(usize, 0), sweep(arena, runs, 0, true).len);
}

test "a sweep leaves a run alone when its directory now holds a different run" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const runs = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-runs-{d}-reuse", .{linux.getpid()}, 0);
    _ = fs.removeTree(arena, runs);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, runs.ptr, 0o700)));
    defer _ = fs.removeTree(arena, runs);
    const dir = try std.fmt.allocPrintSentinel(arena, "{s}/job", .{runs}, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o700)));
    const old = Meta{ .name = "job", .command = "x", .cwd = "/", .pid = 1, .pgid = 1, .supervisor = 1, .started_ms = 1000, .ended_ms = 2000, .status = 0, .state = "exited" };
    try std.testing.expect(writeMeta(arena, dir, old));
    const loaded = loadAll(arena, runs);
    try std.testing.expectEqual(@as(usize, 1), loaded.len);
    // Another actor removes that run and a new one takes the name.
    try std.testing.expect(fs.removeTree(arena, dir));
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o700)));
    // A directory with no meta data yet (a run being created) is skipped.
    try std.testing.expect(!removeLoaded(arena, loaded[0], true));
    var fresh = old;
    fresh.started_ms = 5000;
    fresh.supervisor = 2;
    fresh.ended_ms = null;
    fresh.status = null;
    fresh.state = "running";
    try std.testing.expect(writeMeta(arena, dir, fresh));
    try std.testing.expect(!removeLoaded(arena, loaded[0], true));
    try std.testing.expect(lockLoaded(arena, loaded[0], true) == null);
    const after = load(arena, runs, "job").?;
    try std.testing.expectEqual(@as(i64, 5000), after.meta.started_ms);
    try std.testing.expect(after.meta.ended_ms == null);
}

test "a sweep keeps an end another sweep recorded after its load" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const runs = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-runs-{d}-race", .{linux.getpid()}, 0);
    _ = fs.removeTree(arena, runs);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, runs.ptr, 0o700)));
    defer _ = fs.removeTree(arena, runs);
    const dir = try std.fmt.allocPrintSentinel(arena, "{s}/orphan", .{runs}, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o700)));
    const meta = Meta{ .name = "orphan", .command = "x", .cwd = "/", .pid = 1, .pgid = 1, .supervisor = 1, .started_ms = 1000 };
    try std.testing.expect(writeMeta(arena, dir, meta));
    // Two sweeps both load the run with no end.
    const first = load(arena, runs, "orphan").?;
    const second = load(arena, runs, "orphan").?;
    try std.testing.expect(first.meta.ended_ms == null and second.meta.ended_ms == null);
    recordEnd(arena, first, 5000, true);
    // The second, with its stale load and a later clock, keeps the first end.
    recordEnd(arena, second, 9000, true);
    const after = load(arena, runs, "orphan").?;
    try std.testing.expectEqual(@as(i64, 5000), after.meta.ended_ms.?);
    try std.testing.expectEqualStrings("lost", after.meta.state);
}

test "a sweep acting on an orphan never makes it look running" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const runs = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-runs-{d}-probe", .{linux.getpid()}, 0);
    _ = fs.removeTree(arena, runs);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, runs.ptr, 0o700)));
    defer _ = fs.removeTree(arena, runs);
    const dir = try std.fmt.allocPrintSentinel(arena, "{s}/orphan", .{runs}, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o700)));
    // Its supervisor died before recording a status.
    const meta = Meta{ .name = "orphan", .command = "x", .cwd = "/", .pid = 1, .pgid = 1, .supervisor = 1, .started_ms = 1000 };
    try std.testing.expect(writeMeta(arena, dir, meta));
    const loaded = load(arena, runs, "orphan").?;
    try std.testing.expectEqual(State.lost, loaded.state);
    // While a sweep holds the run, a concurrent reader still sees it lost.
    const held = lockLoaded(arena, loaded, true).?;
    try std.testing.expectEqual(State.lost, load(arena, runs, "orphan").?.state);
    _ = linux.close(held.fd);
    // A run whose lock is held (as by its supervisor) is left alone.
    const dir_fd = state.openDirFd(dir).?;
    defer _ = linux.close(dir_fd);
    try std.testing.expect(state.tryLock(dir_fd));
    try std.testing.expectEqual(State.running, load(arena, runs, "orphan").?.state);
    try std.testing.expect(lockLoaded(arena, loaded, true) == null);
}

test "run kill signals a group only through its live supervisor" {
    const self_pid = linux.getpid();
    const self_start = state.processIds(self_pid).?.start.?;
    const base = Meta{ .name = "k", .command = "x", .cwd = "/", .started_ms = 1 };
    const child_rc = linux.fork();
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(child_rc));
    if (child_rc == 0) {
        sys.setpgid(0, 0);
        while (true) _ = linux.pause();
    }
    const child: i32 = @intCast(child_rc);
    defer {
        _ = linux.kill(child, .KILL);
        _ = proc.waitPid(child, 0);
    }
    sys.setpgid(child, child);

    var live = base;
    live.supervisor = self_pid;
    live.supervisor_start = self_start;
    live.pgid = child;
    try std.testing.expectEqual(@as(?i32, child), liveGroup(live));
    // A supervisor pid now held by another process (a different start).
    var reused = live;
    reused.supervisor_start = self_start + 1;
    try std.testing.expect(liveGroup(reused) == null);
    // A group whose leader is not the supervisor's child.
    var stranger = live;
    stranger.pgid = self_pid;
    try std.testing.expect(liveGroup(stranger) == null);
    // A supervisor that no longer exists.
    var gone = live;
    gone.supervisor = std.math.maxInt(i32);
    gone.supervisor_start = null;
    try std.testing.expect(liveGroup(gone) == null);
    try std.testing.expect(liveGroup(base) == null);
}

test "run kill accepts a zombie or reaped leader while its supervisor lives" {
    const self_pid = linux.getpid();
    const child_rc = linux.fork();
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(child_rc));
    if (child_rc == 0) {
        // The leader leaves a member of its group behind and exits.
        sys.setpgid(0, 0);
        if (linux.fork() == 0) {
            while (true) _ = linux.pause();
        }
        linux.exit(0);
    }
    const child: i32 = @intCast(child_rc);
    sys.setpgid(child, child);
    var reaped = false;
    defer {
        _ = linux.kill(-child, .KILL);
        if (!reaped) _ = proc.waitPid(child, 0);
    }
    var tries: usize = 0;
    while (tries < 2000) : (tries += 1) {
        if (state.processStat(child)) |ids| {
            if (ids.zombie) break;
        }
        clock.sleepMs(1);
    }
    try std.testing.expect(state.processStat(child).?.zombie);
    var meta = Meta{ .name = "k", .command = "x", .cwd = "/", .started_ms = 1 };
    meta.supervisor = self_pid;
    meta.supervisor_start = state.processIds(self_pid).?.start;
    meta.pgid = child;
    try std.testing.expectEqual(@as(?i32, child), liveGroup(meta));
    _ = proc.waitPid(child, 0);
    reaped = true;
    try std.testing.expectEqual(@as(?i32, child), liveGroup(meta));
}

test "a sweep that must not wait skips runs while another actor holds the lock" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const runs = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-runs-{d}-nowait", .{linux.getpid()}, 0);
    _ = fs.removeTree(arena, runs);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, runs.ptr, 0o700)));
    defer _ = fs.removeTree(arena, runs);
    const dir = try std.fmt.allocPrintSentinel(arena, "{s}/done", .{runs}, 0);
    try std.testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o700)));
    const meta = Meta{ .name = "done", .command = "x", .cwd = "/", .pid = 1, .pgid = 1, .started_ms = 1000, .ended_ms = 2000, .status = 0, .state = "exited" };
    try std.testing.expect(writeMeta(arena, dir, meta));
    // A paused `run rm` or CLI sweep holds the runs directory lock.
    const busy = state.openDirFd(runs).?;
    try std.testing.expect(state.tryLock(busy));
    try std.testing.expectEqual(@as(usize, 1), sweep(arena, runs, 0, false).len);
    _ = linux.close(busy);
    try std.testing.expectEqual(@as(usize, 0), sweep(arena, runs, 0, false).len);
}

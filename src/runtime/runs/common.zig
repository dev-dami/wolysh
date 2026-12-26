//! A run on disk: its metadata, its lock, and the sweep that expires it.

const std = @import("std");
const os = @import("../../base/os.zig");
const fs = @import("../../base/fs.zig");
const clock = @import("../../base/clock.zig");
const atomic_file = @import("../../base/atomic_file.zig");
const state = @import("../state.zig");
const wire = @import("../wire.zig");
const sort = @import("../../base/sort.zig");

const linux = os.linux;
const Context = state.Context;
const testing = std.testing;

pub const usage =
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

    pub fn elapsedMs(self: Run, now: i64) i64 {
        const end = self.meta.ended_ms orelse if (self.state == .running) now else self.meta.started_ms;
        return end - self.meta.started_ms;
    }

    /// The status `run wait` returns: the exit status, or 128 + the signal.
    pub fn exitStatus(self: Run) u8 {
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

pub fn writeMeta(arena: std.mem.Allocator, dir: []const u8, meta: Meta) bool {
    const path = std.fmt.allocPrint(arena, "{s}/meta.json", .{dir}) catch return false;
    const bytes = encodeMeta(arena, meta) catch return false;
    return atomic_file.publish(arena, path, bytes);
}

/// Loads `<runs>/<name>`. Null when the run does not exist or has not
/// written its meta data yet.
pub fn load(arena: std.mem.Allocator, runs: []const u8, name: []const u8) ?Run {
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
    sort.stable(Run, arena, list.items, struct {
        fn lessThan(a: Run, b: Run) bool {
            if (a.meta.started_ms != b.meta.started_ms) return a.meta.started_ms < b.meta.started_ms;
            return std.mem.lessThan(u8, a.meta.name, b.meta.name);
        }
    }.lessThan) catch {};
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
pub fn lockLoaded(arena: std.mem.Allocator, run: Run, block: bool) ?Locked {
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

pub fn ttlMs(ctx: Context) i64 {
    return state.envSeconds(ctx.envp, "WSH_RUN_TTL", default_ttl_s) * 1000;
}

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn usageError(ctx: Context) u8 {
    ctx.err(usage);
    return 2;
}

/// `--name value` or `--name=value`. Advances `index` past a separate value.
pub fn optionValue(args: []const []const u8, index: *usize, long: []const u8) ?[]const u8 {
    const arg = args[index.*];
    if (arg.len > long.len and std.mem.startsWith(u8, arg, long) and arg[long.len] == '=') return arg[long.len + 1 ..];
    if (!eql(arg, long)) return null;
    if (index.* + 1 >= args.len) return null;
    index.* += 1;
    return args[index.*];
}

pub fn isOption(arg: []const u8, long: []const u8) bool {
    return eql(arg, long) or (std.mem.startsWith(u8, arg, long) and arg.len > long.len and arg[long.len] == '=');
}

/// The runs directory for a read-only command. Null when nothing was ever
/// started, which callers report as an unknown run.
pub fn runsDir(ctx: Context) ?[:0]const u8 {
    const root = state.dirPath(ctx.arena, ctx.envp) catch return null;
    return std.fmt.allocPrintSentinel(ctx.arena, "{s}/runs", .{root}, 0) catch null;
}

pub fn loadNamed(ctx: Context, name: []const u8) ?Run {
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

// --- wait ----------------------------------------------------------------------

/// `run wait` status for a run whose supervisor died: its status is unknown.
pub const lost_status: u8 = 125;

/// True when two reads of a run's meta data describe the same run: a run
/// keeps its start time and supervisor for life, and a new run under the
/// same name gets new ones.
pub fn sameRun(a: Meta, b: Meta) bool {
    return a.started_ms == b.started_ms and std.meta.eql(a.supervisor, b.supervisor);
}

// --- kill and rm ----------------------------------------------------------------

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

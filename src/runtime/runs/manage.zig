//! `run ls`, `run kill` and `run rm`.

const std = @import("std");
const os = @import("../../base/os.zig");
const sys = @import("../../base/sys.zig");
const fs = @import("../../base/fs.zig");
const proc = @import("../../base/proc.zig");
const clock = @import("../../base/clock.zig");
const state = @import("../state.zig");
const common = @import("common.zig");

const linux = os.linux;
const Context = state.Context;

const Meta = common.Meta;
const Run = common.Run;
const lockLoaded = common.lockLoaded;
const sweep = common.sweep;
const ttlMs = common.ttlMs;
const usageError = common.usageError;
const optionValue = common.optionValue;
const isOption = common.isOption;
const runsDir = common.runsDir;
const loadNamed = common.loadNamed;

// --- status --------------------------------------------------------------------

pub fn status(ctx: Context, args: []const []const u8) u8 {
    var json = false;
    var name: ?[]const u8 = null;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--json")) {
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

// --- kill and rm ----------------------------------------------------------------

pub fn kill(ctx: Context, args: []const []const u8) u8 {
    var name: ?[]const u8 = null;
    var sig: u32 = @intFromEnum(linux.SIG.TERM);
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        const spec: ?[]const u8 = if (isOption(arg, "--signal"))
            optionValue(args, &index, "--signal") orelse return usageError(ctx)
        else if (std.mem.eql(u8, arg, "-s")) blk: {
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

pub fn remove(ctx: Context, args: []const []const u8) u8 {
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

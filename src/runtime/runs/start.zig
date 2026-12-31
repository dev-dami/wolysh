//! Starts a run: the caller forks a supervisor, which starts the command.

const std = @import("std");
const os = @import("../../base/os.zig");
const sys = @import("../../base/sys.zig");
const fs = @import("../../base/fs.zig");
const proc = @import("../../base/proc.zig");
const strict = @import("../../shell/strict.zig");
const clock = @import("../../base/clock.zig");
const state = @import("../state.zig");
const pty = @import("../pty.zig");
const common = @import("common.zig");

const linux = os.linux;
const Context = state.Context;
const testing = std.testing;

const Meta = common.Meta;
const writeMeta = common.writeMeta;
const sweep = common.sweep;
const ttlMs = common.ttlMs;
const usageError = common.usageError;
const optionValue = common.optionValue;
const isOption = common.isOption;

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
        if (std.mem.eql(u8, arg, "--")) {
            index += 1;
            break;
        }
        if (std.mem.eql(u8, arg, "-d") or std.mem.eql(u8, arg, "--detach")) {
            options.detach = true;
        } else if (std.mem.eql(u8, arg, "--tty") or std.mem.eql(u8, arg, "-t")) {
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

const RunDir = struct { name: []const u8, dir: [:0]const u8 };

/// Makes the run's directory: `name` if given (it must be new), else the
/// next free `run-N`.
fn createRunDir(ctx: Context, runs: [:0]const u8, given: ?[]const u8) ?RunDir {
    const arena = ctx.arena;
    var attempt: u64 = if (given == null) nextAutoNumber(runs) else 0;
    var swept = false;
    while (true) : (attempt += 1) {
        const name = given orelse (std.fmt.allocPrint(arena, "run-{d}", .{attempt}) catch return null);
        const dir = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ runs, name }, 0) catch return null;
        switch (linux.errno(linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o700))) {
            .SUCCESS => return .{ .name = name, .dir = dir },
            .EXIST => if (given != null) {
                // The name may belong to a run that has expired.
                if (!swept) {
                    _ = sweep(arena, runs, ttlMs(ctx), true);
                    swept = true;
                    continue;
                }
                ctx.errFmt("wsh: run: {s}: already exists\n", .{name});
                return null;
            },
            else => {
                ctx.errFmt("wsh: run: {s}: cannot create the run directory\n", .{dir});
                return null;
            },
        }
    }
}

/// Opens the run's `output.log` for appending; removes the run directory
/// and reports when that fails.
fn openLog(ctx: Context, dir: [:0]const u8) ?i32 {
    const log_path = std.fmt.allocPrintSentinel(ctx.arena, "{s}/output.log", .{dir}, 0) catch return null;
    const rc = linux.openat(linux.AT.FDCWD, log_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(rc) != .SUCCESS) {
        ctx.errFmt("wsh: run: {s}: cannot create the output log\n", .{log_path});
        _ = fs.removeTree(ctx.arena, dir);
        return null;
    }
    return @intCast(rc);
}

pub fn start(ctx: Context, args: []const []const u8) u8 {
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
    const command_text = joinWords(arena, options.words) catch return 1;
    const created = createRunDir(ctx, runs, options.name) orelse return 1;
    const name = created.name;
    const dir = created.dir;
    const log_fd = openLog(ctx, dir) orelse return 1;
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
    sweepAside(ctx, runs);
    return 0;
}

/// Sweeps expired runs in a process of its own, so `run -d` does not wait
/// while every stored run is read. A sweep that cannot fork is skipped: a
/// later one does the same work.
fn sweepAside(ctx: Context, runs: [:0]const u8) void {
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return;
    if (rc != 0) {
        _ = proc.waitPid(@intCast(rc), 0);
        return;
    }
    _ = sys.setsid();
    const second = linux.fork();
    if (linux.errno(second) != .SUCCESS or second != 0) linux.exit(0);
    proc.defaultSignals();
    state.nullStdio();
    keepOnly(&.{});
    _ = sweep(ctx.arena, runs, ttlMs(ctx), true);
    linux.exit(0);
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

/// Fills in how the run ended; no status at all means it was lost.
fn recordOutcome(meta: *Meta, outcome: ?proc.Status) void {
    meta.ended_ms = clock.nowMs();
    if (outcome) |st| {
        meta.status = st.exitCode();
        if (st.kind == .signaled) {
            meta.signal = proc.signalName(st.sig);
            meta.state = "killed";
        } else meta.state = "exited";
    } else meta.state = "lost";
}

fn supervise(launch: *const Launch) noreturn {
    proc.defaultSignals();
    proc.setHandler(.PIPE, linux.SIG.IGN);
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
    recordOutcome(&meta, outcome);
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

// --- kill and rm ----------------------------------------------------------------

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

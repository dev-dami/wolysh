//! The caller's side: `session new`, `ls`, `exec`, `attach` and `kill`.

const std = @import("std");
const os = @import("../../base/os.zig");
const sys = @import("../../base/sys.zig");
const proc = @import("../../base/proc.zig");
const term = @import("../../base/term.zig");
const clock = @import("../../base/clock.zig");
const state = @import("../state.zig");
const wire = @import("../wire.zig");
const runs = @import("../runs.zig");
const common = @import("common.zig");
const frames = @import("frames.zig");

const linux = os.linux;
const Context = state.Context;
const Request = wire.Request;
const Reply = wire.Reply;

const eql = common.eql;
const usageError = common.usageError;
const sendInput = frames.sendInput;
const sendSize = frames.sendSize;

/// Status of `session exec` when the session ended before replying.
const ended_status: u8 = 125;

/// Ctrl-\ followed by `d` detaches from `session attach`.
const detach_prefix: u8 = 0x1c;

fn checkName(ctx: Context, name: []const u8) bool {
    if (state.validName(name)) return true;
    ctx.errFmt("wsh: session: {s}: invalid session name\n", .{name});
    return false;
}

// --- talking to the daemon -----------------------------------------------------

/// Connects to the daemon. With `spawn`, starts one when none answers;
/// without, a missing daemon means there are no sessions.
fn connect(ctx: Context, spawn: bool) ?i32 {
    const root = if (spawn) (state.ensureDir(ctx, "session") orelse return null) else (state.dirPath(ctx.arena, ctx.envp) catch return null);
    const path = std.fmt.allocPrint(ctx.arena, "{s}/daemon.sock", .{root}) catch return null;
    if (wire.connect(path)) |fd| return fd else |e| switch (e) {
        error.NoDaemon => if (!spawn) return null,
        error.PathTooLong => {
            ctx.errFmt("wsh: session: {s}: socket path too long\n", .{path});
            return null;
        },
        error.SocketFailed => {
            ctx.err("wsh: session: cannot create a socket\n");
            return null;
        },
    }
    spawnDaemon(ctx);
    // The daemon binds its socket within milliseconds of starting.
    var delay: u64 = 1;
    var waited: u64 = 0;
    while (waited < 5000) : (waited += delay) {
        clock.sleepMs(delay);
        if (wire.connect(path)) |fd| return fd else |_| {}
        delay = @min(delay * 2, 50);
    }
    ctx.err("wsh: session: cannot start the daemon\n");
    return null;
}

/// Starts `wsh --daemon` detached: in its own session, with no terminal
/// and none of the caller's descriptors.
fn spawnDaemon(ctx: Context) void {
    const argv = proc.buildArgv(ctx.arena, &.{ "wsh", "--daemon" }) catch return;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return;
    if (rc == 0) {
        _ = sys.setsid();
        const grandchild = linux.fork();
        if (grandchild == 0) {
            proc.defaultSignals();
            runs.keepOnly(&.{});
            state.nullStdio();
            _ = os.execSelf(argv, ctx.envp);
            linux.exit(127);
        }
        linux.exit(0);
    }
    _ = proc.waitPid(@intCast(rc), 0);
}

/// Sends one request and reads its reply.
fn roundTrip(ctx: Context, fd: i32, req: Request, fds: []const i32) ?Reply {
    if (!wire.sendJson(fd, ctx.arena, req, fds)) {
        ctx.err("wsh: session: the daemon closed the connection\n");
        return null;
    }
    return readReply(ctx, fd);
}

fn readReply(ctx: Context, fd: i32) ?Reply {
    const frame = (wire.recv(fd, ctx.arena) catch null) orelse return null;
    return wire.parseJson(Reply, ctx.arena, frame.body);
}

/// Prints a refused request as `wsh: session: NAME: reason`.
fn refused(ctx: Context, name: []const u8, reply: Reply) u8 {
    ctx.errFmt("wsh: session: {s}: {s}\n", .{ name, reply.@"error" orelse "request failed" });
    return 1;
}

fn envList(ctx: Context) []const []const u8 {
    var entries: std.ArrayList([]const u8) = .empty;
    var index: usize = 0;
    while (ctx.envp[index]) |entry| : (index += 1) entries.append(ctx.arena, std.mem.span(entry)) catch break;
    return entries.items;
}

// --- client commands -----------------------------------------------------------

pub fn new(ctx: Context, args: []const []const u8) u8 {
    if (args.len != 1) return usageError(ctx);
    const name = args[0];
    if (!checkName(ctx, name)) return 2;
    const fd = connect(ctx, true) orelse return 1;
    defer sys.closeFd(fd);
    const reply = roundTrip(ctx, fd, .{ .op = "new", .name = name, .cwd = ctx.cwd, .env = envList(ctx) }, &.{}) orelse return 1;
    if (!reply.ok) return refused(ctx, name, reply);
    return 0;
}

pub fn list(ctx: Context, args: []const []const u8) u8 {
    var json = false;
    for (args) |arg| {
        if (eql(arg, "--json")) json = true else return usageError(ctx);
    }
    const fd = connect(ctx, false) orelse return 0;
    defer sys.closeFd(fd);
    const reply = roundTrip(ctx, fd, .{ .op = "ls" }, &.{}) orelse return 1;
    if (!reply.ok) {
        ctx.errFmt("wsh: session: {s}\n", .{reply.@"error" orelse "request failed"});
        return 1;
    }
    const all = reply.sessions orelse &.{};
    const now = clock.nowMs();
    if (!json and all.len != 0) ctx.out("NAME             PID      STATE  IDLE      CWD\n");
    for (all) |info| {
        if (json) {
            const text = std.json.Stringify.valueAlloc(ctx.arena, info, .{}) catch continue;
            ctx.outFmt("{s}\n", .{text});
            continue;
        }
        var idle_buf: [32]u8 = undefined;
        ctx.outFmt("{s: <16} {d: <8} {s: <6} {s: <9} {s}\n", .{
            info.name,
            @as(u32, @intCast(@max(info.pid, 0))),
            if (info.busy) "busy" else "idle",
            state.formatElapsed(&idle_buf, now - info.last_used_ms),
            info.cwd,
        });
    }
    return 0;
}

pub fn killSession(ctx: Context, args: []const []const u8) u8 {
    if (args.len != 1) return usageError(ctx);
    const name = args[0];
    if (!checkName(ctx, name)) return 2;
    const fd = connect(ctx, false) orelse {
        ctx.errFmt("wsh: session: {s}: no such session\n", .{name});
        return 1;
    };
    defer sys.closeFd(fd);
    const reply = roundTrip(ctx, fd, .{ .op = "kill", .name = name }, &.{}) orelse return 1;
    if (!reply.ok) return refused(ctx, name, reply);
    return 0;
}

var client_interrupted = std.atomic.Value(bool).init(false);

fn onClientInterrupt(_: linux.SIG) callconv(.c) void {
    client_interrupted.store(true, .monotonic);
}

pub fn execIn(ctx: Context, args: []const []const u8) u8 {
    if (args.len < 2) return usageError(ctx);
    const name = args[0];
    if (!checkName(ctx, name)) return 2;
    const words = if (eql(args[1], "--")) args[2..] else args[1..];
    if (words.len == 0) return usageError(ctx);
    const source = std.mem.join(ctx.arena, " ", words) catch return 1;

    const fd = connect(ctx, false) orelse {
        ctx.errFmt("wsh: session: {s}: no such session\n", .{name});
        return 1;
    };
    defer sys.closeFd(fd);
    if (!wire.sendJson(fd, ctx.arena, Request{ .op = "exec", .name = name, .source = source }, &.{ ctx.stdin, ctx.stdout, ctx.stderr })) {
        ctx.err("wsh: session: the daemon closed the connection\n");
        return 1;
    }

    // Ctrl-C reaches this client, not the session: pass it on as SIGINT to
    // the session's process group and keep waiting for the status.
    var previous: linux.Sigaction = undefined;
    if (ctx.sh == null) {
        var act = std.mem.zeroes(linux.Sigaction);
        act.handler = .{ .handler = onClientInterrupt };
        _ = linux.sigaction(.INT, &act, &previous);
    }
    defer if (ctx.sh == null) {
        _ = linux.sigaction(.INT, &previous, null);
    };
    while (true) {
        var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
        const rc = linux.poll(&fds, 1, -1);
        if (linux.errno(rc) == .INTR) {
            const pending = client_interrupted.swap(false, .monotonic) or (if (ctx.sh) |sh| sh.interrupted else false);
            if (ctx.sh) |sh| sh.interrupted = false;
            if (pending) forwardSignal(ctx, name, "INT");
            continue;
        }
        break;
    }
    const reply = readReply(ctx, fd) orelse {
        ctx.errFmt("wsh: session: {s}: the session ended before the command finished\n", .{name});
        return ended_status;
    };
    if (!reply.ok) return refused(ctx, name, reply);
    return reply.status orelse 0;
}

fn forwardSignal(ctx: Context, name: []const u8, signal: []const u8) void {
    const fd = connect(ctx, false) orelse return;
    defer sys.closeFd(fd);
    _ = roundTrip(ctx, fd, .{ .op = "signal", .name = name, .signal = signal }, &.{});
}

var client_resized = std.atomic.Value(bool).init(false);

fn onClientResize(_: linux.SIG) callconv(.c) void {
    client_resized.store(true, .monotonic);
}

/// Copies the keys typed to the session and its output to the terminal,
/// until either side ends; true when the user typed the detach chord.
fn relayTerminal(ctx: Context, fd: i32) bool {
    var buf: [65536]u8 = undefined;
    var prefix_seen = false;
    while (true) {
        if (client_resized.swap(false, .monotonic)) {
            if (sys.windowSize(ctx.stdout)) |now| {
                if (!sendSize(fd, now)) return false;
            }
        }
        var fds = [_]linux.pollfd{
            .{ .fd = ctx.stdin, .events = linux.POLL.IN, .revents = 0 },
            .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
        };
        const rc = linux.poll(&fds, 2, -1);
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) return false;
        if (fds[1].revents != 0) {
            const n = sys.readSome(fd, &buf) orelse return false;
            if (n == 0) return false;
            if (sys.writeAll(ctx.stdout, buf[0..n]) != .ok) return false;
        }
        if (fds[0].revents != 0) {
            const n = sys.readSome(ctx.stdin, &buf) orelse return false;
            if (n == 0) return false;
            var out: [65536 + 1]u8 = undefined;
            var detached = false;
            const len = filterInput(buf[0..n], &prefix_seen, &out, &detached);
            if (detached) {
                _ = sendInput(fd, .bytes, out[0..len]);
                return true;
            }
            if (len != 0 and !sendInput(fd, .bytes, out[0..len])) return false;
        }
    }
}

/// Bytes go through unchanged except the detach chord; the prefix typed
/// twice sends one literal prefix byte. Stops at the chord's `d`, setting
/// `detached`; returns how many bytes of `out` to send.
fn filterInput(input: []const u8, prefix_seen: *bool, out: []u8, detached: *bool) usize {
    var len: usize = 0;
    for (input) |c| {
        if (prefix_seen.*) {
            prefix_seen.* = false;
            if (c == 'd') {
                detached.* = true;
                return len;
            }
            out[len] = detach_prefix;
            len += 1;
            if (c == detach_prefix) continue;
        } else if (c == detach_prefix) {
            prefix_seen.* = true;
            continue;
        }
        out[len] = c;
        len += 1;
    }
    return len;
}

pub fn attach(ctx: Context, args: []const []const u8) u8 {
    if (args.len != 1) return usageError(ctx);
    const name = args[0];
    if (!checkName(ctx, name)) return 2;
    if (!sys.isTty(ctx.stdin)) {
        ctx.err("wsh: session: attach needs a terminal on standard input\n");
        return 1;
    }
    const size = sys.windowSize(ctx.stdout) orelse sys.WinSize{ .cols = 80, .rows = 24 };
    const fd = connect(ctx, false) orelse {
        ctx.errFmt("wsh: session: {s}: no such session\n", .{name});
        return 1;
    };
    defer sys.closeFd(fd);
    const reply = roundTrip(ctx, fd, .{ .op = "attach", .name = name, .rows = size.rows, .cols = size.cols }, &.{}) orelse {
        ctx.errFmt("wsh: session: {s}: the session ended\n", .{name});
        return 1;
    };
    if (!reply.ok) return refused(ctx, name, reply);

    var raw = term.RawMode.enable(ctx.stdin) orelse {
        ctx.err("wsh: session: cannot switch the terminal to raw mode\n");
        return 1;
    };
    defer raw.disable();
    // A resize interrupts the wait below; the new size goes to the session.
    var act = std.mem.zeroes(linux.Sigaction);
    act.handler = .{ .handler = onClientResize };
    var previous: linux.Sigaction = undefined;
    _ = linux.sigaction(.WINCH, &act, &previous);
    defer _ = linux.sigaction(.WINCH, &previous, null);

    const detached = relayTerminal(ctx, fd);
    raw.disable();
    ctx.errFmt("\r\n[{s} {s}]\r\n", .{ if (detached) "detached from session" else "left session", name });
    return 0;
}

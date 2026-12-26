//! The session process: a shell that runs requests from the daemon.

const std = @import("std");
const os = @import("../../base/os.zig");
const sys = @import("../../base/sys.zig");
const fs = @import("../../base/fs.zig");
const proc = @import("../../base/proc.zig");
const exec = @import("../../exec/exec.zig");
const strict = @import("../../shell/strict.zig");
const Shell = @import("../../shell/shell.zig").Shell;
const term = @import("../../base/term.zig");
const state = @import("../state.zig");
const wire = @import("../wire.zig");
const pty = @import("../pty.zig");
const common = @import("common.zig");
const relay_mod = @import("relay.zig");

const linux = os.linux;
const Request = wire.Request;
const Reply = wire.Reply;

const default_stall_ms = relay_mod.default_stall_ms;
const relay = relay_mod.relay;

/// The line editor of a session's terminal. It is a layer up, so `main`
/// installs it (see `interactive/attached.zig`).
pub const Prompt = struct {
    /// Starts editing on `tty`. The editor lasts as long as the terminal, so a
    /// line typed when a request interrupts the prompt comes back after it.
    open: *const fn (sh: *Shell, tty: i32) void,
    /// Shows the prompt of session `name` and reads one command.
    read: *const fn (sh: *Shell, name: []const u8) Input,
    close: *const fn () void,

    pub const Input = union(enum) {
        command: []const u8,
        /// An empty line, or one given up with Ctrl-C.
        nothing,
        /// A request from the daemon is waiting.
        woken,
        /// Ctrl-D on an empty line, or the terminal is gone.
        end,
    };
};

pub var prompt: ?Prompt = null;

// --- the session host ----------------------------------------------------------

/// The session process: a shell that runs requests from the daemon, one at a
/// time, until the daemon goes away, the session is killed or a command
/// runs `exit`. `ctl` is its end of the daemon's socket pair. After the
/// first attach it also keeps a terminal and a prompt on it for the rest of
/// its life; requests from the daemon interrupt the prompt.
/// The session's environment: the caller's, with `WSH_SESSION` set to the
/// session's own name.
fn sessionEnviron(arena: std.mem.Allocator, name: []const u8, env: []const []const u8) ?[:null]const ?[*:0]const u8 {
    var entries: std.ArrayList(?[*:0]const u8) = .empty;
    for (env) |entry| {
        if (std.mem.startsWith(u8, entry, "WSH_SESSION=")) continue;
        entries.append(arena, (arena.dupeZ(u8, entry) catch return null).ptr) catch return null;
    }
    entries.append(arena, (std.fmt.allocPrintSentinel(arena, "WSH_SESSION={s}", .{name}, 0) catch return null).ptr) catch return null;
    entries.append(arena, null) catch return null;
    return entries.items[0 .. entries.items.len - 1 :null];
}

pub fn host(gpa: std.mem.Allocator, ctl: i32, name: []const u8, cwd: []const u8, env: []const []const u8) noreturn {
    const editing = prompt orelse linux.exit(1);
    _ = sys.setsid();
    state.nullStdio();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    const setup = arena_state.allocator();
    const cwd_z = setup.dupeZ(u8, cwd) catch linux.exit(1);
    _ = fs.chdir(cwd_z);

    const block = sessionEnviron(setup, name, env) orelse linux.exit(1);

    var sh: Shell = undefined;
    sh.init(gpa, .{ .environ = .{ .block = .{ .slice = block } }, .args = .{ .vector = &.{} } }) catch linux.exit(1);
    exec.install(&sh);
    sh.interactive = false;
    sh.job_control = false;
    // Like an interactive shell: SIGINT, forwarded from a client's Ctrl-C,
    // stops the command line instead of killing the session. SIGHUP is
    // ignored because `session kill` hangs up the whole process group.
    proc.shellSignals(&sh.interrupted);
    proc.setHandler(.HUP, linux.SIG.IGN);
    term.wake_fd = ctl;

    var tty: i32 = -1;
    while (!sh.should_exit) {
        if (tty >= 0) {
            if (repl(&sh, editing, tty, name, ctl) == .hangup) {
                closeTerminal(&sh, editing, tty);
                tty = -1;
            }
            if (sh.should_exit) break;
        }
        var request_arena = std.heap.ArenaAllocator.init(gpa);
        defer request_arena.deinit();
        const arena = request_arena.allocator();
        var frame = (wire.recv(ctl, arena) catch break) orelse break;
        defer frame.closeFds();
        const req = wire.parseJson(Request, arena, frame.body);
        const op = if (req) |r| r.op else "";
        if (std.mem.eql(u8, op, "exec") and frame.fd_count == 4) {
            hostExec(&sh, arena, ctl, frame.passed(), req.?.source orelse "", tty);
        } else if (std.mem.eql(u8, op, "attach") and frame.fd_count >= 1) {
            // The relay of an older terminal is gone, or the daemon would
            // have sent the attach there.
            if (tty >= 0) closeTerminal(&sh, editing, tty);
            tty = openTerminal(&sh, arena, ctl, frame.fds[0], req.?.rows orelse 24, req.?.cols orelse 80);
            if (tty >= 0) editing.open(&sh, tty);
            reportDone(&sh, arena, ctl);
        } else reportDone(&sh, arena, ctl);
    }
    // Jobs left running belong to the session; hang them up with it.
    _ = state.signalSession(linux.getpid(), linux.getpid(), null, @intFromEnum(linux.SIG.HUP), null);
    linux.exit(sh.exit_code);
}

/// Tells the daemon a request is finished, with the directory it left.
fn reportDone(sh: *Shell, arena: std.mem.Allocator, ctl: i32) void {
    _ = wire.sendJson(ctl, arena, wire.HostMessage{ .op = "done", .cwd = sh.cwd }, &.{});
}

fn hostExec(sh: *Shell, arena: std.mem.Allocator, ctl: i32, fds: []const i32, source: []const u8, tty: i32) void {
    const conn = fds[0];
    // The command runs on the caller's descriptors, never as a job of the
    // attached terminal.
    const was_interactive = sh.interactive;
    const had_job_control = sh.job_control;
    sh.interactive = false;
    sh.job_control = false;
    for (fds[1..], 0..) |fd, target| _ = linux.dup3(fd, @intCast(target), 0);
    sh.interrupted = false;
    var status = exec.runSource(sh, source);
    sh.reapJobs();
    if (sh.should_exit) status = strict.finish(sh, status);
    sh.interactive = was_interactive;
    sh.job_control = had_job_control;
    restoreStdio(tty);
    // The daemon hears of the new directory before the caller hears the
    // status, so a `session ls` right after shows it.
    reportDone(sh, arena, ctl);
    _ = wire.sendJson(conn, arena, Reply{ .ok = true, .status = status }, &.{});
}

fn restoreStdio(tty: i32) void {
    if (tty < 0) return state.nullStdio();
    for ([_]i32{ 0, 1, 2 }) |target| _ = linux.dup3(tty, target, 0);
}

/// Gives the session a terminal for good: a relay copies between it and the
/// client, keeps the output while no client is attached, and takes later
/// attaches, which the daemon routes to it. Returns the terminal, or -1.
fn openTerminal(sh: *Shell, arena: std.mem.Allocator, ctl: i32, conn: i32, rows: u16, cols: u16) i32 {
    const pair = pty.open(rows, cols) orelse {
        _ = wire.sendJson(conn, arena, Reply{ .ok = false, .@"error" = "cannot open a terminal" }, &.{});
        return -1;
    };
    var channel: [2]i32 = undefined;
    if (linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &channel)) != .SUCCESS or
        !wire.sendJson(conn, arena, Reply{ .ok = true }, &.{}))
    {
        _ = linux.close(pair.master);
        _ = linux.close(pair.slave);
        return -1;
    }
    const stall_text = std.mem.trim(u8, sh.getEnv("WSH_ATTACH_STALL_MS") orelse "", " ");
    const stall_ms = @max(std.fmt.parseInt(i64, stall_text, 10) catch default_stall_ms, 0);
    const rc = linux.fork();
    if (rc == 0) {
        // A grandchild nobody has to reap.
        if (linux.fork() == 0) relay(channel[1], pair.master, conn, stall_ms);
        linux.exit(0);
    }
    if (linux.errno(rc) == .SUCCESS) _ = proc.waitPid(@intCast(rc), 0);
    _ = linux.close(pair.master);
    _ = linux.close(channel[1]);
    _ = wire.sendJson(ctl, arena, wire.HostMessage{ .op = "relay" }, &.{channel[0]});
    _ = linux.close(channel[0]);

    const controlling = pty.makeControlling(pair.slave);
    for ([_]i32{ 0, 1, 2 }) |target| _ = linux.dup3(pair.slave, target, 0);
    const tty = sys.duplicateAbove(pair.slave, 255) orelse pair.slave;
    if (tty != pair.slave) _ = linux.close(pair.slave);
    sh.interactive = true;
    if (controlling) {
        sh.tty_fd = tty;
        sh.job_control = true;
        sh.shell_pgid = sys.getpgid(0) orelse sh.pid;
        sys.tcsetpgrp(tty, sh.shell_pgid);
    }
    return tty;
}

fn closeTerminal(sh: *Shell, editing: Prompt, tty: i32) void {
    editing.close();
    if (sh.job_control) pty.releaseControlling(tty);
    sh.interactive = false;
    sh.job_control = false;
    sh.tty_fd = -1;
    _ = linux.close(tty);
    state.nullStdio();
}

const ReplEnd = enum { request, hangup };

/// The attached shell's prompt loop. It returns when the daemon has a
/// request (the prompt comes back after it), when the terminal is gone, or
/// when a command runs `exit`.
fn repl(sh: *Shell, editing: Prompt, tty: i32, name: []const u8, ctl: i32) ReplEnd {
    while (!sh.should_exit) {
        sh.resetLineArena();
        sh.reapJobs();
        sh.notifyFinishedJobs(2);
        sh.interrupted = false;
        const source = switch (editing.read(sh, name)) {
            .command => |line| line,
            .nothing => continue,
            .woken => return .request,
            .end => {
                if (hungUp(tty)) return .hangup;
                // Ctrl-D on an empty line: the session stays, as it does when
                // the client detaches.
                sys.writeStr(2, "wsh: session: type `exit` to end the session, or Ctrl-\\ then d to detach\n");
                continue;
            },
        };
        _ = sh.hist.record(sh.gpa, source, .{}) catch null;
        // A command typed at the terminal keeps the session busy, so idle
        // cleanup never stops it, even after the client detaches.
        var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
        defer arena_state.deinit();
        _ = wire.sendJson(ctl, arena_state.allocator(), wire.HostMessage{ .op = "busy" }, &.{});
        _ = exec.runSource(sh, source);
        if (sh.interrupted) {
            sh.last_status = 130;
            sys.writeStr(2, "\n");
        }
        _ = wire.sendJson(ctl, arena_state.allocator(), wire.HostMessage{ .op = "done", .cwd = sh.cwd }, &.{});
    }
    _ = strict.finish(sh, sh.exit_code);
    return .request;
}

fn hungUp(tty: i32) bool {
    var fds = [_]linux.pollfd{.{ .fd = tty, .events = linux.POLL.IN, .revents = 0 }};
    return linux.poll(&fds, 1, 0) == 1 and fds[0].revents & linux.POLL.HUP != 0;
}

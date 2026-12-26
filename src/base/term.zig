//! Terminal raw mode, bracketed paste, and resize and child notification.

const std = @import("std");
const linux = @import("os.zig").linux;
const posix = std.posix;
const sys = @import("sys.zig");
const proc = @import("proc.zig");

/// Bracketed paste: the terminal wraps pasted text in `ESC[200~ ... ESC[201~`.
pub const paste_on = "\x1b[?2004h";
pub const paste_off = "\x1b[?2004l";
pub const paste_end = "\x1b[201~";

var resized = std.atomic.Value(bool).init(false);
var previous_action: linux.Sigaction = undefined;
/// A `trap ... WINCH` handler that was installed before the editor's.
var chained: ?linux.Sigaction.handler_fn = null;

fn onResize(sig: linux.SIG) callconv(.c) void {
    resized.store(true, .monotonic);
    if (chained) |handler| handler(sig);
}

/// Routes SIGWINCH to a flag while the editor runs, then puts the previous
/// disposition back. The handler is installed without SA_RESTART, so a
/// blocked key read fails with EINTR and the editor redraws at the new width
/// immediately.
pub fn watchResize(enable: bool) void {
    if (!enable) {
        _ = linux.sigaction(.WINCH, &previous_action, null);
        chained = null;
        return;
    }
    var act = std.mem.zeroes(linux.Sigaction);
    act.handler = .{ .handler = onResize };
    _ = linux.sigaction(.WINCH, &act, &previous_action);
    const handler = previous_action.handler.handler;
    chained = if (handler == linux.SIG.DFL or handler == linux.SIG.IGN or handler == onResize or
        previous_action.flags & linux.SA.SIGINFO != 0) null else handler;
}

/// True once per window-size change.
pub fn takeResize() bool {
    return resized.swap(false, .monotonic);
}

var child_changed = std.atomic.Value(bool).init(false);
/// A `trap ... CHLD` handler that was installed before the editor's, and the
/// disposition it had, so it can be put back.
var chained_child: ?linux.Sigaction = null;

fn onChild(sig: linux.SIG) callconv(.c) void {
    child_changed.store(true, .monotonic);
    // The user's trap still records its signal for the shell to run later.
    if (chained_child) |previous| previous.handler.handler.?(sig);
}

fn childHandler() ?linux.Sigaction.handler_fn {
    var current: linux.Sigaction = undefined;
    if (linux.errno(linux.sigaction(.CHLD, null, &current)) != .SUCCESS) return onChild;
    return current.handler.handler;
}

/// `set -b`: catches SIGCHLD while the editor waits for a key, so a job that
/// ends interrupts the wait and is reported at once, as Bash does. A
/// `trap ... CHLD` handler stays installed behind the editor's, which calls
/// it, so a signal that lands while the prompt is drawn still sets the wake
/// flag. Disabling puts the previous disposition back, only if this handler
/// is still the one installed.
pub fn watchChildren(enable: bool) void {
    const handler = childHandler();
    if (enable) {
        if (handler == onChild or handler == linux.SIG.IGN) return;
        var act = std.mem.zeroes(linux.Sigaction);
        if (handler != linux.SIG.DFL) {
            var previous: linux.Sigaction = undefined;
            if (linux.errno(linux.sigaction(.CHLD, null, &previous)) != .SUCCESS) return;
            chained_child = previous;
            act.flags = previous.flags;
        }
        act.handler = .{ .handler = onChild };
        act.flags |= linux.SA.RESTART;
        _ = linux.sigaction(.CHLD, &act, null);
        proc.noteHandler(.CHLD, onChild);
        return;
    }
    child_changed.store(false, .monotonic);
    defer chained_child = null;
    if (handler != onChild) return;
    if (chained_child) |previous| {
        _ = linux.sigaction(.CHLD, &previous, null);
        return;
    }
    var act = std.mem.zeroes(linux.Sigaction);
    act.handler = .{ .handler = linux.SIG.DFL };
    _ = linux.sigaction(.CHLD, &act, null);
}

/// True once after a SIGCHLD the `watchChildren` handler caught.
pub fn takeChild() bool {
    return child_changed.swap(false, .monotonic);
}

pub const ReadResult = union(enum) { byte: u8, eof, interrupted };

/// A descriptor whose readability also ends a key wait, or -1. A session
/// host sets it to its daemon socket, so a request can interrupt the
/// attached prompt.
pub var wake_fd: i32 = -1;

/// True when `wake_fd` has something to read.
pub fn wakePending() bool {
    if (wake_fd < 0) return false;
    var fds = [_]linux.pollfd{.{ .fd = wake_fd, .events = linux.POLL.IN, .revents = 0 }};
    return linux.poll(&fds, 1, 0) == 1;
}

/// True when `fd` already has input to read, so a read would not wait.
pub fn inputWaiting(fd: i32) bool {
    var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
    return linux.poll(&fds, 1, 0) == 1 and fds[0].revents & linux.POLL.IN != 0;
}

/// Reads one byte, reporting EINTR instead of retrying it. SIGHUP, SIGWINCH
/// and SIGCHLD stay blocked until `ppoll` unblocks them atomically, so one
/// that arrived while the prompt was drawn interrupts the wait instead of
/// being missed.
pub fn readByteInterruptible(fd: i32) ReadResult {
    var watched = linux.sigemptyset();
    linux.sigaddset(&watched, .HUP);
    linux.sigaddset(&watched, .WINCH);
    linux.sigaddset(&watched, .CHLD);
    var previous: linux.sigset_t = undefined;
    _ = linux.sigprocmask(linux.SIG.BLOCK, &watched, &previous);
    defer _ = linux.sigprocmask(linux.SIG.SETMASK, &previous, null);
    if (proc.hangupPending() or resized.load(.monotonic) or child_changed.load(.monotonic)) return .interrupted;
    var fds = [_]linux.pollfd{
        .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
        .{ .fd = wake_fd, .events = linux.POLL.IN, .revents = 0 },
    };
    switch (linux.errno(linux.ppoll(&fds, fds.len, null, &previous))) {
        .SUCCESS => {},
        .INTR => return .interrupted,
        // No wait to rely on: the read below must not hold signals back.
        else => _ = linux.sigprocmask(linux.SIG.SETMASK, &previous, null),
    }
    if (fds[1].revents != 0) return .interrupted;

    var b: [1]u8 = undefined;
    const rc = linux.read(fd, &b, 1);
    return switch (linux.errno(rc)) {
        .SUCCESS => if (rc == 0) .eof else .{ .byte = b[0] },
        .INTR => .interrupted,
        else => .eof,
    };
}

pub const RawMode = struct {
    fd: i32,
    saved: posix.termios,
    active: bool = false,

    /// Switches the terminal into raw mode. Returns null when `fd` is not a
    /// terminal, so callers can fall back to a plain line reader.
    pub fn enable(fd: i32) ?RawMode {
        const saved = sys.tcgetattr(fd) orelse return null;

        var raw = saved;
        // Input: no line editing, no echo, no signal generation, no flow control.
        raw.iflag.ICRNL = false;
        raw.iflag.IXON = false;
        raw.iflag.BRKINT = false;
        raw.iflag.INPCK = false;
        raw.iflag.ISTRIP = false;
        // Output: keep OPOST so `\n` still moves the carriage as expected.
        raw.lflag.ICANON = false;
        raw.lflag.ECHO = false;
        raw.lflag.ISIG = false;
        raw.lflag.IEXTEN = false;
        raw.cc[@intFromEnum(posix.V.MIN)] = 1;
        raw.cc[@intFromEnum(posix.V.TIME)] = 0;

        if (!sys.tcsetattrNow(fd, .NOW, raw)) return null;
        return .{ .fd = fd, .saved = saved, .active = true };
    }

    pub fn disable(self: *RawMode) void {
        if (!self.active) return;
        _ = sys.tcsetattrNow(self.fd, .NOW, self.saved);
        self.active = false;
    }
};

/// Reads one byte, blocking until it arrives. A SIGHUP ends the wait like end
/// of input, so the shell can hang up instead of waiting for a key.
pub fn readByte(fd: i32) ?u8 {
    var b: [1]u8 = undefined;
    while (!proc.hangupPending()) {
        const rc = @import("os.zig").linux.read(fd, &b, 1);
        switch (@import("os.zig").linux.errno(rc)) {
            .SUCCESS => return if (rc == 0) null else b[0],
            .INTR => continue,
            else => return null,
        }
    }
    return null;
}

/// Reads a byte with a short timeout (100 ms), used to tell a bare ESC from an
/// escape sequence.
pub fn readByteTimeout(fd: i32, ms: i32) ?u8 {
    var fds = [_]posix.pollfd{.{ .fd = fd, .events = posix.POLL.IN, .revents = 0 }};
    const ready = posix.poll(&fds, ms) catch return null;
    if (ready == 0) return null;
    return readByte(fd);
}

test "raw mode is refused on a non-terminal" {
    // A pipe is never a terminal, so this must return null rather than fail.
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{})) != .SUCCESS) return error.SkipZigTest;
    defer {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
    }
    try std.testing.expect(RawMode.enable(fds[0]) == null);
}

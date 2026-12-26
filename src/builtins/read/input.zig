//! Reads a record from a descriptor, with a time limit and the terminal's mode.

const std = @import("std");
const linux = @import("../../base/os.zig").linux;
const Ctx = @import("../../exec/builtin.zig").Ctx;
const shellmod = @import("../../shell/shell.zig");
const sys = @import("../../base/sys.zig");
const common = @import("../common.zig");
const read = @import("../read.zig");

const posix = std.posix;
const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;

const Line = read.Line;

/// Status of a read that hit its `-t` deadline: 128 + SIGALRM, as in bash.
const timeout_status: u8 = 142;
pub const interrupt_status: u8 = 130;

const Event = union(enum) {
    byte: u8,
    eof,
    timeout,
    interrupted,
    failed: linux.E,
};

pub const Input = struct {
    sh: *Shell,
    fd: i32,
    /// The descriptor number an error names: what the script asked for (0, or
    /// the `-u` number), not the shell's stand-in when that one is closed.
    shown: i32 = 0,
    /// Monotonic deadline in nanoseconds for `-t`.
    deadline: ?i128 = null,
    /// Seekable descriptors may be over-read because the excess is given
    /// back; `greedy` allows it for a pipe when the caller drains it anyway.
    seekable: bool,
    greedy: bool = false,
    buf: [4096]u8 = undefined,
    start: usize = 0,
    end: usize = 0,

    pub fn init(sh: *Shell, fd: i32) Input {
        const rc = linux.lseek(fd, 0, linux.SEEK.CUR);
        return .{ .sh = sh, .fd = fd, .seekable = linux.errno(rc) == .SUCCESS };
    }

    pub fn next(self: *Input) Event {
        if (self.start < self.end) {
            defer self.start += 1;
            return .{ .byte = self.buf[self.start] };
        }
        if (self.deadline) |deadline| {
            switch (self.waitReadable(deadline)) {
                .ready => {},
                .timeout => return .timeout,
                .interrupted => return .interrupted,
            }
        }
        const want: usize = if (self.seekable or self.greedy) self.buf.len else 1;
        while (true) {
            const rc = linux.read(self.fd, &self.buf, want);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return .eof;
                    self.start = 1;
                    self.end = rc;
                    return .{ .byte = self.buf[0] };
                },
                .INTR => if (self.sh.interrupted) return .interrupted,
                .AGAIN => switch (self.waitReadable(self.deadline)) {
                    .ready => {},
                    .timeout => return .timeout,
                    .interrupted => return .interrupted,
                },
                else => |e| return .{ .failed = e },
            }
        }
    }

    const Wait = enum { ready, timeout, interrupted };

    fn waitReadable(self: *Input, deadline: ?i128) Wait {
        while (true) {
            var timeout_ms: i32 = -1;
            if (deadline) |d| {
                const left = d - now();
                if (left <= 0) return .timeout;
                timeout_ms = @intCast(@min(@divTrunc(left + std.time.ns_per_ms - 1, std.time.ns_per_ms), std.math.maxInt(i32)));
            }
            var fds = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
            const rc = linux.poll(&fds, 1, timeout_ms);
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc != 0) return .ready,
                .INTR => if (self.sh.interrupted) return .interrupted,
                else => return .ready,
            }
        }
    }

    /// Hands back whatever was read past the point the caller stopped at.
    pub fn finish(self: *Input) void {
        if (self.seekable and self.end > self.start) {
            const back: i64 = @intCast(self.end - self.start);
            _ = linux.lseek(self.fd, -back, linux.SEEK.CUR);
        }
        self.start = self.end;
    }
};

pub fn now() i128 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i128, ts.sec) * std.time.ns_per_s + ts.nsec;
}

fn validFd(fd: i32) bool {
    return linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)) == .SUCCESS;
}

/// Parses the `-u` operand; reports and returns null when it is unusable.
pub fn parseFd(ctx: Ctx, name: []const u8, text: []const u8) ?i32 {
    const fd = std.fmt.parseInt(i32, text, 10) catch {
        ctx.errFmt("wsh: {s}: {s}: invalid file descriptor specification\n", .{ name, text });
        return null;
    };
    if (fd < 0 or !validFd(fd)) {
        ctx.errFmt("wsh: {s}: {s}: invalid file descriptor: Bad file descriptor\n", .{ name, text });
        return null;
    }
    return fd;
}

/// `-t` accepts a non-negative decimal number of seconds, fractions allowed.
pub fn parseTimeout(text: []const u8) ?i128 {
    if (text.len == 0) return null;
    var seconds: i128 = 0;
    var i: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
        seconds = @min(seconds * 10 + (text[i] - '0'), std.math.maxInt(u32));
    }
    var nanos: i128 = 0;
    if (i < text.len and text[i] == '.') {
        i += 1;
        var scale: i128 = std.time.ns_per_s / 10;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) {
            nanos += (text[i] - '0') * scale;
            scale = @divTrunc(scale, 10);
        }
    }
    if (i != text.len or std.mem.eql(u8, text, ".")) return null;
    return seconds * std.time.ns_per_s + nanos;
}

/// Puts a terminal into the mode `read -s`/`-n` need and restores it.
pub const TerminalMode = struct {
    fd: i32,
    saved: ?posix.termios = null,

    pub fn enter(fd: i32, silent: bool, char_mode: bool) TerminalMode {
        var mode = TerminalMode{ .fd = fd };
        if (!silent and !char_mode) return mode;
        const original = sys.tcgetattr(fd) orelse return mode;
        var changed = original;
        if (silent) {
            changed.lflag.ECHO = false;
            changed.lflag.ECHOK = false;
            changed.lflag.ECHONL = false;
        }
        if (char_mode) {
            changed.lflag.ICANON = false;
            changed.cc[@intFromEnum(posix.V.MIN)] = 1;
            changed.cc[@intFromEnum(posix.V.TIME)] = 0;
        }
        if (!sys.tcsetattrNow(fd, .NOW, changed)) return mode;
        mode.saved = original;
        return mode;
    }

    pub fn leave(self: TerminalMode) void {
        if (self.saved) |original| _ = sys.tcsetattrNow(self.fd, .NOW, original);
    }
};

// --- read --------------------------------------------------------------------

const RecordOptions = struct {
    raw: bool,
    delim: u8,
    nchars: ?usize,
    exact: bool,
};

/// The text Bash prints after `read error: N:` (its strerror).
pub fn readErrorText(e: linux.E) []const u8 {
    return switch (e) {
        .BADF => "Bad file descriptor",
        .ISDIR => "Is a directory",
        .IO => "Input/output error",
        else => @tagName(e),
    };
}

/// Reads one record into `line`. Returns 0 when the delimiter (or the
/// character count) ended it, 1 at end of input, `timeout_status` or
/// `interrupt_status`, and 2 after reporting a read error.
pub fn readRecord(ctx: Ctx, input: *Input, arena: Allocator, line: *Line, opts: RecordOptions) Allocator.Error!u8 {
    var count: usize = 0;
    var escape_pending = false;
    // Continuation bytes still owed to the last multibyte character.
    var continuation: usize = 0;
    while (true) {
        if (continuation == 0) {
            if (opts.nchars) |limit| {
                if (count >= limit) return 0;
            }
        }
        const c = switch (input.next()) {
            .byte => |b| b,
            .eof => return 1,
            .timeout => return timeout_status,
            .interrupted => return interrupt_status,
            .failed => |e| {
                ctx.errFmt("wsh: read: read error: {d}: {s}\n", .{ input.shown, readErrorText(e) });
                return 2;
            },
        };
        if (continuation != 0) {
            continuation -= 1;
            try line.append(arena, c, escape_pending);
            continue;
        }
        if (escape_pending) {
            escape_pending = false;
            // A backslash-newline pair is a line continuation.
            if (c == '\n') continue;
            try line.append(arena, c, true);
            count += 1;
            continuation = utf8Continuations(c);
            continue;
        }
        if (!opts.raw and c == '\\') {
            escape_pending = true;
            continue;
        }
        if (c == opts.delim and !opts.exact) return 0;
        if (c == 0) continue;
        try line.append(arena, c, false);
        count += 1;
        continuation = utf8Continuations(c);
    }
}

fn utf8Continuations(lead: u8) usize {
    if (lead < 0xc0) return 0;
    const len = std.unicode.utf8ByteSequenceLength(lead) catch return 0;
    return len - 1;
}

// --- mapfile -----------------------------------------------------------------

pub fn outOfMemory(ctx: Ctx, input: *Input) u8 {
    input.finish();
    return common.outOfMemory(ctx);
}

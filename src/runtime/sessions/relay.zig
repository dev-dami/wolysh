//! Copies bytes between a session's terminal and whoever is attached.

const std = @import("std");
const os = @import("../../base/os.zig");
const sys = @import("../../base/sys.zig");
const proc = @import("../../base/proc.zig");
const clock = @import("../../base/clock.zig");
const state = @import("../state.zig");
const wire = @import("../wire.zig");
const pty = @import("../pty.zig");
const runs = @import("../runs.zig");
const frames = @import("frames.zig");

const linux = os.linux;
const Request = wire.Request;
const Reply = wire.Reply;

const InputParser = frames.InputParser;
const Ring = frames.Ring;
const Backlog = frames.Backlog;

/// Unread client output above which the relay stops reading the terminal
/// until the client has caught up to half of it. The session's programs then
/// wait on their output, as under tmux.
const pause_backlog = 1 << 20;

/// How long a client may accept nothing while output waits for it before
/// it is dropped: 5 seconds, or `WSH_ATTACH_STALL_MS`.
pub const default_stall_ms: i64 = 5000;

/// The terminal relay's state. The relay itself never blocks: it writes to
/// the client and the terminal without waiting and uses poll for the rest.
const Relay = struct {
    gpa: std.mem.Allocator,
    channel: i32,
    master: i32,
    client: i32,
    stall_ms: i64,
    ring: Ring = .{},
    parser: InputParser = .{},
    /// Output for the client.
    out: Backlog = .{},
    /// When the client last accepted bytes, or when output began to wait.
    progress_ms: i64 = 0,
    /// Set while the client is too far behind: the terminal is not read.
    paused: bool = false,
    /// Keystrokes for the terminal. While any wait, the relay stops reading
    /// the client, so a program that does not read its input slows the
    /// client down instead of filling memory.
    input: Backlog = .{},

    fn dropClient(self: *Relay) void {
        if (self.client >= 0) _ = linux.close(self.client);
        self.client = -1;
        self.out.clear();
        // Nobody to wait for: the terminal drains into the replay buffer.
        self.paused = false;
    }

    /// Sends `data` to the client after what is already waiting.
    fn toClient(self: *Relay, data: []const u8) void {
        if (self.client < 0) return;
        var rest = data;
        if (self.out.len() == 0) {
            const n = wire.sendNow(self.client, rest, &.{}) catch |e| switch (e) {
                error.WouldBlock => 0,
                error.Failed => return self.dropClient(),
            };
            rest = rest[n..];
            // The stall clock starts when output begins to wait.
            self.progress_ms = clock.monotonicMs();
        }
        if (rest.len == 0) return;
        self.out.push(self.gpa, rest) catch return self.dropClient();
        if (self.out.len() > pause_backlog) self.paused = true;
    }

    fn flushClient(self: *Relay) void {
        while (self.client >= 0 and self.out.len() != 0) {
            const n = wire.sendNow(self.client, self.out.pending(), &.{}) catch |e| switch (e) {
                error.WouldBlock => break,
                error.Failed => return self.dropClient(),
            };
            self.out.consume(n);
            self.progress_ms = clock.monotonicMs();
        }
        if (self.paused and self.out.len() < pause_backlog / 2) self.paused = false;
    }

    /// Milliseconds until a client that accepts nothing is dropped; -1 when
    /// no output waits.
    fn stallTimeout(self: *const Relay) i32 {
        if (self.client < 0 or self.out.len() == 0) return -1;
        return @intCast(std.math.clamp(self.progress_ms + self.stall_ms - clock.monotonicMs(), 0, std.math.maxInt(i32)));
    }

    fn flushInput(self: *Relay) void {
        while (self.input.len() != 0) {
            const pending_input = self.input.pending();
            const rc = linux.write(self.master, pending_input.ptr, pending_input.len);
            switch (linux.errno(rc)) {
                .SUCCESS => self.input.consume(rc),
                .INTR => continue,
                .AGAIN => return,
                else => return self.input.clear(),
            }
        }
    }

    /// A new client from the daemon replaces the old one and first gets the
    /// replay buffer.
    fn takeClient(self: *Relay, arena: std.mem.Allocator, frame: *wire.Frame) void {
        const conn = frame.fds[0];
        frame.fds[0] = -1;
        frame.closeFds();
        self.dropClient();
        self.client = conn;
        self.parser = .{};
        if (wire.parseJson(Request, arena, frame.body)) |req| pty.setSize(self.master, req.rows orelse 24, req.cols orelse 80);
        const body = std.json.Stringify.valueAlloc(arena, Reply{ .ok = true }, .{}) catch return self.dropClient();
        self.toClient(wire.encodeFrame(arena, body) catch return self.dropClient());
        const replay = self.ring.pieces();
        self.toClient(replay[0]);
        self.toClient(replay[1]);
    }

    /// False when the terminal is gone.
    fn readMaster(self: *Relay, buf: []u8) bool {
        const rc = linux.read(self.master, buf.ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return false;
                self.ring.append(buf[0..rc]);
                self.toClient(buf[0..rc]);
                return true;
            },
            .INTR, .AGAIN => return true,
            else => return false,
        }
    }

    fn readClient(self: *Relay, buf: []u8) void {
        const n = sys.readSome(self.client, buf) orelse 0;
        // End of input: detached. The terminal and its programs carry on.
        if (n == 0) return self.dropClient();
        var rest: []const u8 = buf[0..n];
        while (self.parser.next(&rest)) |event| switch (event) {
            .bytes => |bytes| self.input.push(self.gpa, bytes) catch {},
            .resize => |size| pty.setSize(self.master, size.rows, size.cols),
        };
        self.flushInput();
    }
};

/// Owns the terminal's master side for the session's life. It copies output
/// to the attached client and into the replay buffer, passes keystrokes and
/// resizes to the terminal, and takes new clients from the daemon on
/// `channel`; a new client replaces the old one. The relay exits with the
/// host, which hangs up its session, or when the daemon goes away.
pub fn relay(channel: i32, master: i32, first: i32, stall_ms: i64) noreturn {
    proc.resetSignals();
    var ignore = std.mem.zeroes(linux.Sigaction);
    ignore.handler = .{ .handler = linux.SIG.IGN };
    // A client that vanishes mid-write must not take the relay with it.
    _ = linux.sigaction(.PIPE, &ignore, null);
    // Out of the foreground group, so Ctrl-C on the terminal never hits it.
    sys.setpgid(0, 0);
    runs.keepOnly(&.{ channel, master, first });
    state.nullStdio();
    const flags = linux.fcntl(master, linux.F.GETFL, 0);
    const nonblock: u32 = @bitCast(linux.O{ .NONBLOCK = true });
    _ = linux.fcntl(master, linux.F.SETFL, flags | nonblock);

    var self = Relay{ .gpa = std.heap.page_allocator, .channel = channel, .master = master, .client = first, .stall_ms = stall_ms };
    var buf: [65536]u8 = undefined;
    while (true) {
        const polled_client = self.client;
        const waiting_input = self.input.len() != 0;
        var fds = [_]linux.pollfd{
            .{ .fd = channel, .events = linux.POLL.IN, .revents = 0 },
            .{
                .fd = master,
                .events = (if (self.paused) 0 else @as(i16, linux.POLL.IN)) | (if (waiting_input) @as(i16, linux.POLL.OUT) else 0),
                .revents = 0,
            },
            .{
                .fd = self.client,
                .events = (if (waiting_input) 0 else @as(i16, linux.POLL.IN)) | (if (self.out.len() != 0) @as(i16, linux.POLL.OUT) else 0),
                .revents = 0,
            },
        };
        const rc = linux.poll(&fds, fds.len, self.stallTimeout());
        if (linux.errno(rc) == .INTR) continue;
        if (linux.errno(rc) != .SUCCESS) break;
        if (fds[0].revents != 0) {
            var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer arena_state.deinit();
            var frame = (wire.recv(channel, arena_state.allocator()) catch break) orelse break;
            if (frame.fd_count != 0) self.takeClient(arena_state.allocator(), &frame);
        }
        if (fds[1].revents & linux.POLL.OUT != 0) self.flushInput();
        if (fds[1].revents & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR) != 0 and !self.readMaster(&buf)) break;
        if (self.client >= 0 and self.client == polled_client) {
            const client_events = fds[2].revents;
            if (client_events & linux.POLL.OUT != 0) self.flushClient();
            if (self.client >= 0 and client_events & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR) != 0) {
                if (self.input.len() == 0) self.readClient(&buf) else if (client_events & linux.POLL.IN == 0) self.dropClient();
            }
        }
        // A client that took nothing for the whole stall time goes, so the
        // session is never stuck behind it.
        if (self.stallTimeout() == 0) self.dropClient();
    }
    linux.exit(0);
}

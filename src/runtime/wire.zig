//! Framed messages over Unix sockets, with descriptor passing.
//!
//! A frame is a 4-byte little-endian length followed by that many bytes of
//! JSON. Descriptors (`SCM_RIGHTS`) ride on the first byte of a frame, so one
//! `recvmsg` of the header collects them.

const std = @import("std");
const os = @import("../base/os.zig");
const linux = os.linux;
const sys = @import("../base/sys.zig");

/// Requests carry command text; 16 MiB is far beyond any real script.
pub const max_frame: u32 = 16 << 20;
/// The most descriptors one frame carries: a connection and three stdio.
pub const max_fds = 4;

/// A request from a client. Which fields matter depends on `op`.
pub const Request = struct {
    op: []const u8,
    name: ?[]const u8 = null,
    source: ?[]const u8 = null,
    cwd: ?[]const u8 = null,
    env: ?[]const []const u8 = null,
    rows: ?u16 = null,
    cols: ?u16 = null,
    signal: ?[]const u8 = null,
};

pub const SessionInfo = struct {
    name: []const u8,
    pid: i32,
    cwd: []const u8,
    created_ms: i64,
    last_used_ms: i64,
    busy: bool,
};

pub const Reply = struct {
    ok: bool,
    @"error": ?[]const u8 = null,
    status: ?u8 = null,
    sessions: ?[]const SessionInfo = null,
};

/// A message from a host to the daemon. `done` ends a routed request or a
/// command typed at the attached terminal (which `busy` starts), `cwd`
/// reports a new directory, and `relay` brings the socket of the session's
/// terminal relay, which takes later attaches. Every message refreshes the
/// session's idle clock.
pub const HostMessage = struct {
    op: []const u8,
    cwd: ?[]const u8 = null,
};

pub const FrameError = error{ FrameTooLarge, Truncated, ReadFailed } || std.mem.Allocator.Error;

fn header(len: usize) [4]u8 {
    var bytes: [4]u8 = undefined;
    std.mem.writeInt(u32, &bytes, @intCast(len), .little);
    return bytes;
}

/// The body length a header announces.
fn frameLength(bytes: [4]u8) error{FrameTooLarge}!u32 {
    const len = std.mem.readInt(u32, &bytes, .little);
    if (len > max_frame) return error.FrameTooLarge;
    return len;
}

const cmsg_header_len = @sizeOf(linux.cmsghdr);
/// Control messages are padded to a word on Linux and to 4 bytes on macOS.
const cmsg_align = if (os.is_darwin) 4 else @sizeOf(usize);
const control_len = cmsg_header_len + std.mem.alignForward(usize, max_fds * @sizeOf(i32), cmsg_align);

/// Sends one frame, passing `fds` along with it. False when the peer is gone.
pub fn send(fd: i32, body: []const u8, fds: []const i32) bool {
    std.debug.assert(fds.len <= max_fds);
    if (body.len > max_frame) return false;
    const head = header(body.len);
    const iov = [_]std.posix.iovec_const{
        .{ .base = &head, .len = head.len },
        .{ .base = body.ptr, .len = body.len },
    };
    var control: [control_len]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var msg = linux.msghdr_const{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = iov.len,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    attachRights(&msg, &control, fds);
    var sent: usize = 0;
    while (true) {
        const rc = linux.sendmsg(fd, &msg, linux.MSG.NOSIGNAL);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                sent = rc;
                break;
            },
            .INTR => continue,
            else => return false,
        }
    }
    // The descriptors went with the first bytes; the rest is plain data.
    const total = head.len + body.len;
    if (sent < head.len) {
        if (sys.writeAll(fd, head[sent..]) != .ok) return false;
        sent = head.len;
    }
    if (sent < total) return sys.writeAll(fd, body[sent - head.len ..]) == .ok;
    return true;
}

fn attachRights(msg: *linux.msghdr_const, control: *align(@alignOf(linux.cmsghdr)) [control_len]u8, fds: []const i32) void {
    if (fds.len == 0) return;
    const data_len = fds.len * @sizeOf(i32);
    const cmsg: *linux.cmsghdr = @ptrCast(control);
    cmsg.* = .{ .len = @intCast(cmsg_header_len + data_len), .level = linux.SOL.SOCKET, .type = linux.SCM.RIGHTS };
    @memcpy(control[cmsg_header_len..][0..data_len], std.mem.sliceAsBytes(fds));
    msg.control = control;
    msg.controllen = @intCast(cmsg_header_len + std.mem.alignForward(usize, data_len, cmsg_align));
}

/// A whole frame, header and body, for callers that send it in pieces.
pub fn encodeFrame(allocator: std.mem.Allocator, body: []const u8) ![]u8 {
    if (body.len > max_frame) return error.FrameTooLarge;
    const bytes = try allocator.alloc(u8, 4 + body.len);
    bytes[0..4].* = header(body.len);
    @memcpy(bytes[4..], body);
    return bytes;
}

/// One `sendmsg` that never blocks: returns how many bytes the socket took,
/// with `fds` riding on the first of them. `WouldBlock` means the socket is
/// full; `Failed` means the peer is gone.
pub fn sendNow(fd: i32, bytes: []const u8, fds: []const i32) error{ WouldBlock, Failed }!usize {
    std.debug.assert(fds.len <= max_fds);
    const iov = [_]std.posix.iovec_const{.{ .base = bytes.ptr, .len = bytes.len }};
    var control: [control_len]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var msg = linux.msghdr_const{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = iov.len,
        .control = null,
        .controllen = 0,
        .flags = 0,
    };
    attachRights(&msg, &control, fds);
    while (true) {
        const rc = linux.sendmsg(fd, &msg, linux.MSG.NOSIGNAL | linux.MSG.DONTWAIT);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            .AGAIN => return error.WouldBlock,
            else => return error.Failed,
        }
    }
}

pub const Frame = struct {
    body: []u8,
    fds: [max_fds]i32 = undefined,
    fd_count: usize = 0,

    pub fn passed(self: *const Frame) []const i32 {
        return self.fds[0..self.fd_count];
    }

    /// Closes every descriptor the frame brought.
    pub fn closeFds(self: *Frame) void {
        for (self.fds[0..self.fd_count]) |fd| _ = linux.close(fd);
        self.fd_count = 0;
    }
};

/// Receives one frame. Null on a clean end of stream before a header.
/// Received descriptors are close-on-exec.
pub fn recv(fd: i32, arena: std.mem.Allocator) FrameError!?Frame {
    var head: [4]u8 = undefined;
    var control: [control_len]u8 align(@alignOf(linux.cmsghdr)) = undefined;
    var iov = [_]std.posix.iovec{.{ .base = &head, .len = head.len }};
    var msg = linux.msghdr{
        .name = null,
        .namelen = 0,
        .iov = &iov,
        .iovlen = 1,
        .control = &control,
        .controllen = control.len,
        .flags = 0,
    };
    var got: usize = 0;
    while (true) {
        const rc = linux.recvmsg(fd, &msg, linux.MSG.CMSG_CLOEXEC);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                got = rc;
                break;
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
    var frame = Frame{ .body = &.{} };
    collectFds(&msg, &frame);
    errdefer frame.closeFds();
    if (got == 0) {
        frame.closeFds();
        return null;
    }
    if (msg.flags & linux.MSG.CTRUNC != 0) return error.Truncated;
    if (got < head.len and sys.readAll(fd, head[got..]) != head.len - got) return error.Truncated;
    const len = try frameLength(head);
    frame.body = try arena.alloc(u8, len);
    if (sys.readAll(fd, frame.body) != len) return error.Truncated;
    return frame;
}

fn collectFds(msg: *const linux.msghdr, frame: *Frame) void {
    const control: [*]const u8 = @ptrCast(msg.control orelse return);
    var offset: usize = 0;
    while (offset + cmsg_header_len <= msg.controllen) {
        const cmsg: *align(1) const linux.cmsghdr = @ptrCast(control + offset);
        if (cmsg.len < cmsg_header_len or offset + cmsg.len > msg.controllen) return;
        if (cmsg.level == linux.SOL.SOCKET and cmsg.type == linux.SCM.RIGHTS) {
            const count = (cmsg.len - cmsg_header_len) / @sizeOf(i32);
            for (0..count) |index| {
                var fd: i32 = undefined;
                @memcpy(std.mem.asBytes(&fd), (control + offset + cmsg_header_len + index * @sizeOf(i32))[0..@sizeOf(i32)]);
                if (frame.fd_count < max_fds) {
                    frame.fds[frame.fd_count] = fd;
                    frame.fd_count += 1;
                } else _ = linux.close(fd);
            }
        }
        offset += std.mem.alignForward(usize, cmsg.len, cmsg_align);
    }
}

/// Serialises `value` as JSON and sends it as one frame.
pub fn sendJson(fd: i32, arena: std.mem.Allocator, value: anytype, fds: []const i32) bool {
    const body = std.json.Stringify.valueAlloc(arena, value, .{}) catch return false;
    return send(fd, body, fds);
}

/// Parses a frame body, ignoring fields this version does not know.
pub fn parseJson(comptime T: type, arena: std.mem.Allocator, body: []const u8) ?T {
    return std.json.parseFromSliceLeaky(T, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
}

/// A socket address for `path`. `sun_path` holds only 107 bytes (103 on
/// macOS), so a longer path (a deep `XDG_RUNTIME_DIR`) is reached through an
/// open descriptor of its directory as `/proc/self/fd/N/NAME`; the caller
/// closes `dir_fd` once the socket is bound or connected. macOS cannot walk
/// through a descriptor, so there the shell stands in the directory until
/// `release`, and `dir_fd` is the way back.
const UnixAddress = struct {
    addr: linux.sockaddr.un,
    dir_fd: ?i32 = null,

    /// False when the shell could not get back to its directory.
    fn release(self: UnixAddress) bool {
        const fd = self.dir_fd orelse return true;
        const back = !os.is_darwin or linux.errno(linux.fchdir(fd)) == .SUCCESS;
        _ = linux.close(fd);
        return back;
    }
};

fn unixAddress(path: []const u8) ?UnixAddress {
    var addr = linux.sockaddr.un{ .path = undefined };
    @memset(&addr.path, 0);
    if (path.len < addr.path.len) {
        @memcpy(addr.path[0..path.len], path);
        return .{ .addr = addr };
    }
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return null;
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    if (slash >= dir_buf.len) return null;
    @memcpy(dir_buf[0..slash], path[0..slash]);
    dir_buf[slash] = 0;
    if (os.is_darwin) {
        const name = path[slash + 1 ..];
        if (name.len >= addr.path.len) return null;
        const back = linux.openat(linux.AT.FDCWD, ".", .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (linux.errno(back) != .SUCCESS) return null;
        if (linux.errno(linux.chdir(@ptrCast(&dir_buf))) != .SUCCESS) {
            _ = linux.close(@intCast(back));
            return null;
        }
        @memcpy(addr.path[0..name.len], name);
        return .{ .addr = addr, .dir_fd = @intCast(back) };
    }
    const rc = linux.openat(linux.AT.FDCWD, @ptrCast(&dir_buf), .{ .PATH = true, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const dir_fd: i32 = @intCast(rc);
    const short = std.fmt.bufPrint(&addr.path, "/proc/self/fd/{d}/{s}", .{ dir_fd, path[slash + 1 ..] }) catch {
        _ = linux.close(dir_fd);
        return null;
    };
    if (short.len >= addr.path.len) {
        _ = linux.close(dir_fd);
        return null;
    }
    return .{ .addr = addr, .dir_fd = dir_fd };
}

pub const ConnectError = error{ NoDaemon, PathTooLong, SocketFailed };

/// Connects a stream socket to `path`. `NoDaemon` covers a missing socket
/// file and one nobody listens on.
pub fn connect(path: []const u8) ConnectError!i32 {
    const address = unixAddress(path) orelse return error.PathTooLong;
    const connected = connectTo(&address.addr);
    if (address.release()) return connected;
    if (connected) |fd| _ = linux.close(fd) else |_| {}
    return error.SocketFailed;
}

fn connectTo(addr: *const linux.sockaddr.un) ConnectError!i32 {
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SocketFailed;
    const fd: i32 = @intCast(rc);
    while (true) {
        switch (linux.errno(linux.connect(fd, addr, @sizeOf(linux.sockaddr.un)))) {
            .SUCCESS => return fd,
            .INTR => continue,
            else => {
                _ = linux.close(fd);
                return error.NoDaemon;
            },
        }
    }
}

/// A listening stream socket at `path`, mode 0600. A stale file must be
/// removed first.
pub fn listen(path: [:0]const u8) ?i32 {
    const address = unixAddress(path) orelse return null;
    const listening = listenAt(&address.addr);
    if (address.release()) return listening;
    if (listening) |fd| _ = linux.close(fd);
    return null;
}

fn listenAt(addr: *const linux.sockaddr.un) ?i32 {
    const rc = linux.socket(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    // The umask decides the socket file's mode at bind time.
    const previous = sys.umask(0o177);
    const bound = linux.errno(linux.bind(fd, @ptrCast(addr), @sizeOf(linux.sockaddr.un))) == .SUCCESS;
    _ = sys.umask(previous);
    if (!bound or linux.errno(linux.listen(fd, 64)) != .SUCCESS) {
        _ = linux.close(fd);
        return null;
    }
    return fd;
}

const Ucred = extern struct { pid: i32, uid: u32, gid: u32 };

/// The uid of the process at the other end of a Unix socket.
pub fn peerUid(fd: i32) ?u32 {
    if (os.is_darwin) return linux.peerUid(fd);
    var cred: Ucred = undefined;
    var len: linux.socklen_t = @sizeOf(Ucred);
    const rc = linux.getsockopt(fd, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&cred), &len);
    if (linux.errno(rc) != .SUCCESS or len != @sizeOf(Ucred)) return null;
    return cred.uid;
}

/// Bounds how long a read on `fd` may block, so one stalled client cannot
/// hold up the daemon.
pub fn setReceiveTimeout(fd: i32, ms: u32) void {
    const tv = linux.timeval{ .sec = @intCast(ms / 1000), .usec = @intCast((ms % 1000) * 1000) };
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&tv), @sizeOf(linux.timeval));
}

const testing = std.testing;

test "frame headers carry a bounded length" {
    try testing.expectEqual(@as(u32, 5), try frameLength(header(5)));
    try testing.expectEqualSlices(u8, &.{ 0x05, 0x01, 0, 0 }, &header(261));
    try testing.expectEqual(@as(u32, max_frame), try frameLength(header(max_frame)));
    var too_big: [4]u8 = undefined;
    std.mem.writeInt(u32, &too_big, max_frame + 1, .little);
    try testing.expectError(error.FrameTooLarge, frameLength(too_big));
}

test "frames and descriptors cross a socket pair" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pair: [2]i32 = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)));
    defer _ = linux.close(pair[0]);
    defer _ = linux.close(pair[1]);
    var pipe: [2]i32 = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })));
    defer _ = linux.close(pipe[0]);

    try testing.expect(sendJson(pair[0], arena, .{ .op = "exec", .name = "w" }, &.{pipe[1]}));
    _ = linux.close(pipe[1]);
    try testing.expect(send(pair[0], "second", &.{}));

    var first = (try recv(pair[1], arena)).?;
    try testing.expectEqual(@as(usize, 1), first.fd_count);
    const Sample = struct { op: []const u8, name: ?[]const u8 = null, source: ?[]const u8 = null };
    const request = parseJson(Sample, arena, first.body).?;
    try testing.expectEqualStrings("exec", request.op);
    try testing.expectEqualStrings("w", request.name.?);
    try testing.expect(request.source == null);

    // The passed descriptor is the pipe's write end.
    try testing.expectEqual(sys.WriteResult.ok, sys.writeAll(first.fds[0], "via fd"));
    first.closeFds();
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("via fd", buf[0..sys.readAll(pipe[0], &buf)]);

    const second = (try recv(pair[1], arena)).?;
    try testing.expectEqual(@as(usize, 0), second.fd_count);
    try testing.expectEqualStrings("second", second.body);

    _ = linux.shutdown(pair[0], linux.SHUT.WR);
    try testing.expect((try recv(pair[1], arena)) == null);
}

test "a truncated frame is an error" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var pair: [2]i32 = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.socketpair(linux.AF.UNIX, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0, &pair)));
    defer _ = linux.close(pair[1]);
    const head = header(10);
    try testing.expectEqual(sys.WriteResult.ok, sys.writeAll(pair[0], &head));
    try testing.expectEqual(sys.WriteResult.ok, sys.writeAll(pair[0], "abc"));
    _ = linux.close(pair[0]);
    try testing.expectError(error.Truncated, recv(pair[1], arena_state.allocator()));
}

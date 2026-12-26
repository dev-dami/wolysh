//! The TCP sockets in LISTEN state, with the process holding each.
//!
//! Everything comes from `/proc`: the socket table from `/proc/net/tcp` and
//! `/proc/net/tcp6`, and the owning process from the `socket:[inode]` link of
//! its descriptors. On macOS both come from `libproc`. The `ports` builtin
//! prints the table, and `recover.zig` reads it after a command that named a busy
//! port failed.

const std = @import("std");
const os = @import("../base/os.zig");
const linux = os.linux;
const fs = @import("../base/fs.zig");
const sort = @import("../base/sort.zig");

/// A socket in LISTEN state: the local port and the socket inode that
/// `/proc/PID/fd` names in its links.
pub const Socket = struct {
    port: u16,
    inode: u64,
    /// The bound local address in network byte order. IPv4 fills the first
    /// four bytes.
    addr: [16]u8 = @splat(0),
    v6: bool = false,
};

/// A listening socket and the process holding it. `pid` is 0 when no process
/// the shell can inspect holds it: another user's, or a socket already gone.
pub const Listener = struct {
    port: u16,
    pid: i32 = 0,
    /// `comm` of `pid`; empty when it is not known.
    comm: []const u8 = "",
    /// The bound address as text (`*` for every address); empty when unknown.
    addr: []const u8 = "",
};

/// One row of a `/proc/net/tcp` file, or null for the header and for every row
/// that is not listening. The address reads `HEX_IP:HEX_PORT` and `st` is
/// `0A` for LISTEN; the inode is the tenth field.
pub fn parseNetTcpLine(line: []const u8) ?Socket {
    var fields = std.mem.tokenizeAny(u8, line, " \t");
    _ = fields.next() orelse return null; // `sl:`
    const local = fields.next() orelse return null;
    _ = fields.next() orelse return null; // remote address
    const state = fields.next() orelse return null;
    if (!std.mem.eql(u8, state, "0A")) return null;

    // Skipped: tx:rx, tr:when, retrnsmt, uid and timeout.
    var skipped: usize = 0;
    while (skipped < 5) : (skipped += 1) _ = fields.next() orelse return null;
    const inode_text = fields.next() orelse return null;
    const inode = std.fmt.parseInt(u64, inode_text, 10) catch return null;

    const colon = std.mem.lastIndexOfScalar(u8, local, ':') orelse return null;
    const port = std.fmt.parseInt(u16, local[colon + 1 ..], 16) catch return null;
    if (port == 0) return null;
    var socket: Socket = .{ .port = port, .inode = inode };
    // Each 32-bit word is printed in host (little-endian) order.
    const host = local[0..colon];
    if (host.len == 8 or host.len == 32) {
        socket.v6 = host.len == 32;
        var at: usize = 0;
        while (at < host.len) : (at += 8) {
            const word = std.fmt.parseInt(u32, host[at .. at + 8], 16) catch return .{ .port = port, .inode = inode };
            std.mem.writeInt(u32, socket.addr[at / 2 ..][0..4], word, .little);
        }
    }
    return socket;
}

/// The bound address as text: `*` for the wildcard, dotted for IPv4 and for
/// IPv4-mapped IPv6, `::1` for IPv6 loopback and hex groups otherwise.
pub fn addrText(arena: std.mem.Allocator, socket: Socket) ![]const u8 {
    const zero: [16]u8 = @splat(0);
    const a = socket.addr;
    if (std.mem.eql(u8, &a, &zero)) return "*";
    var four = a[0..4].*;
    if (socket.v6) {
        var loopback = zero;
        loopback[15] = 1;
        if (std.mem.eql(u8, &a, &loopback)) return "::1";
        const mapped = std.mem.eql(u8, a[0..10], zero[0..10]) and a[10] == 0xff and a[11] == 0xff;
        if (!mapped) {
            var out: std.ArrayList(u8) = .empty;
            var group: usize = 0;
            while (group < 8) : (group += 1) {
                if (group != 0) try out.append(arena, ':');
                try out.print(arena, "{x}", .{std.mem.readInt(u16, a[group * 2 ..][0..2], .big)});
            }
            return out.items;
        }
        four = a[12..16].*;
    }
    return std.fmt.allocPrint(arena, "{d}.{d}.{d}.{d}", .{ four[0], four[1], four[2], four[3] });
}

/// Appends every LISTEN socket of one `/proc/net/tcp` file; the header and
/// the established sockets are skipped.
pub fn parseNetTcp(arena: std.mem.Allocator, out: *std.ArrayList(Socket), text: []const u8) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const socket = parseNetTcpLine(line) orelse continue;
        try out.append(arena, socket);
    }
}

/// Every listening socket of both address families, as `/proc` lists them.
pub fn sockets(arena: std.mem.Allocator) ![]Socket {
    var out: std.ArrayList(Socket) = .empty;
    for ([_][:0]const u8{ "/proc/net/tcp", "/proc/net/tcp6" }) |path| {
        const text = (fs.readFileAlloc(arena, path, 1 << 20) catch continue) orelse continue;
        parseNetTcp(arena, &out, text) catch continue;
    }
    return out.items;
}

/// The inode of the socket a descriptor points at, if it points at one.
fn descriptorInode(buf: *[64]u8, pid: []const u8, descriptor: []const u8) ?u64 {
    const path = std.fmt.bufPrintSentinel(buf, "/proc/{s}/fd/{s}", .{ pid, descriptor }, 0) catch return null;
    var target: [64]u8 = undefined;
    const rc = linux.readlink(path, &target, target.len);
    if (linux.errno(rc) != .SUCCESS) return null;
    const link = target[0..rc];
    const prefix = "socket:[";
    if (link.len <= prefix.len or !std.mem.startsWith(u8, link, prefix) or link[link.len - 1] != ']') return null;
    return std.fmt.parseInt(u64, link[prefix.len .. link.len - 1], 10) catch null;
}

/// The `comm` of a process, without its trailing newline and with any other
/// control byte shown as `\xNN`.
fn processName(arena: std.mem.Allocator, pid: []const u8) []const u8 {
    var buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "/proc/{s}/comm", .{pid}, 0) catch return "";
    const text = (fs.readFileAlloc(arena, path, 64) catch return "") orelse return "";
    // The kernel ends the file with one newline; any other control byte is
    // the process's own, so show it escaped rather than let a name forge a
    // row or drive the terminal.
    const name = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text;
    // Node 24 names its main thread, and so its whole process, `MainThread`.
    // The program's file still says what it is.
    if (std.mem.eql(u8, name, "MainThread")) {
        if (executableName(arena, pid)) |program| return program;
    }
    return escapeControls(arena, name);
}

/// The file name of the program a process runs, or null when it can't be read.
fn executableName(arena: std.mem.Allocator, pid: []const u8) ?[]const u8 {
    var buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "/proc/{s}/exe", .{pid}, 0) catch return null;
    var target: [4096]u8 = undefined;
    const rc = linux.readlink(path, &target, target.len);
    if (linux.errno(rc) != .SUCCESS) return null;
    // The kernel marks a program that was replaced while it runs.
    const deleted = " (deleted)";
    const link = target[0..rc];
    const file = if (std.mem.endsWith(u8, link, deleted)) link[0 .. link.len - deleted.len] else link;
    const name = std.fs.path.basename(file);
    if (name.len == 0) return null;
    return escapeControls(arena, arena.dupe(u8, name) catch return null);
}

fn escapeControls(arena: std.mem.Allocator, text: []const u8) []const u8 {
    var extra: usize = 0;
    for (text) |c| {
        if (c < 0x20 or c == 0x7f) extra += 3;
    }
    if (extra == 0) return text;
    const out = arena.alloc(u8, text.len + extra) catch return "";
    var at: usize = 0;
    for (text) |c| {
        if (c < 0x20 or c == 0x7f) {
            _ = std.fmt.bufPrint(out[at..], "\\x{x:0>2}", .{c}) catch unreachable;
            at += 4;
        } else {
            out[at] = c;
            at += 1;
        }
    }
    return out;
}

/// Fills in the process holding each of `list`. One pass over `/proc`, and the
/// walk stops early once every socket has been accounted for.
pub fn withOwners(arena: std.mem.Allocator, list: []const Socket) ![]Listener {
    const out = try arena.alloc(Listener, list.len);
    for (list, 0..) |socket, index| out[index] = .{ .port = socket.port, .addr = try addrText(arena, socket) };

    var unresolved = list.len;
    var procs = fs.openDir("/proc") orelse return out;
    defer procs.close();
    while (procs.next()) |entry| {
        if (unresolved == 0) break;
        const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        var dir_buf: [64]u8 = undefined;
        const dir_path = std.fmt.bufPrintSentinel(&dir_buf, "/proc/{s}/fd", .{entry.name}, 0) catch continue;
        {
            var descriptors = fs.openDir(dir_path) orelse continue;
            defer descriptors.close();
            while (descriptors.next()) |descriptor| {
                var link_buf: [64]u8 = undefined;
                const inode = descriptorInode(&link_buf, entry.name, descriptor.name) orelse continue;
                for (list, 0..) |socket, index| {
                    if (socket.inode != inode or out[index].pid != 0) continue;
                    out[index].pid = pid;
                    out[index].comm = processName(arena, entry.name);
                    unresolved -= 1;
                }
            }
        }
    }
    return out;
}

fn lessThanPort(a: Listener, b: Listener) bool {
    return a.port < b.port;
}

/// The listening sockets in port order. A dual-stack server answers on IPv4
/// and IPv6 and is in both tables; one process holding a port on several
/// addresses is reported once. Different processes (or unknown holders on
/// different addresses) on one port stay separate rows, so nobody is blamed
/// arbitrarily.
pub fn listeners(arena: std.mem.Allocator) ![]Listener {
    if (os.is_darwin) return mergeListeners(arena, try darwinListeners(arena));
    return mergeListeners(arena, try withOwners(arena, try sockets(arena)));
}

/// macOS has no table of sockets to read without root, only each process's
/// own descriptors: a port another user's process holds is not listed.
fn darwinListeners(arena: std.mem.Allocator) ![]Listener {
    var out: std.ArrayList(Listener) = .empty;
    for (try linux.processes(arena)) |process| {
        if (process.pid <= 0 or process.zombie) continue;
        var found: std.ArrayList(linux.ListenSocket) = .empty;
        try linux.listenSockets(arena, process.pid, &found);
        for (found.items) |socket| try out.append(arena, .{
            .port = socket.port,
            .pid = process.pid,
            .comm = escapeControls(arena, try arena.dupe(u8, process.comm())),
            .addr = try addrText(arena, .{ .port = socket.port, .inode = 0, .addr = socket.addr, .v6 = socket.v6 }),
        });
    }
    return out.items;
}

/// The dedupe and ordering step of `listeners`, apart from the `/proc` reads.
pub fn mergeListeners(arena: std.mem.Allocator, all: []const Listener) ![]Listener {
    var out: std.ArrayList(Listener) = .empty;
    for (all) |listener| {
        var seen = false;
        for (out.items) |existing| {
            if (existing.port != listener.port) continue;
            if (listener.pid != 0 and existing.pid == listener.pid) seen = true;
            if (listener.pid == 0 and existing.pid == 0 and std.mem.eql(u8, existing.addr, listener.addr)) seen = true;
            if (seen) break;
        }
        if (seen) continue;
        try out.append(arena, listener);
    }
    try sort.stable(Listener, arena, out.items, lessThanPort);
    return out.items;
}

/// The process listening on `port`, or null when nothing is.
pub fn holder(arena: std.mem.Allocator, port: u16) !?Listener {
    for (try listeners(arena)) |listener| {
        if (listener.port == port) return listener;
    }
    return null;
}

// --- tests -----------------------------------------------------------------

const testing = std.testing;

test "the tcp table parser keeps listening sockets only" {
    // Two rows from a real /proc/net/tcp, with the columns that matter.
    const table =
        "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt   uid  timeout inode\n" ++
        "   0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000  1000        0 12345 1\n" ++
        "   1: 0100007F:D431 0100007F:1F90 01 00000000:00000000 00:00000000 00000000  1000        0 6789 1\n" ++
        "   2: 00000000:0016 00000000:0000 0A 00000000:00000000 00:00000000 00000000     0        0 42 1\n";

    var out: std.ArrayList(Socket) = .empty;
    defer out.deinit(testing.allocator);
    try parseNetTcp(testing.allocator, &out, table);

    try testing.expectEqual(@as(usize, 2), out.items.len);
    try testing.expectEqual(@as(u16, 8080), out.items[0].port);
    try testing.expectEqual(@as(u64, 12345), out.items[0].inode);
    try testing.expectEqual(@as(u16, 22), out.items[1].port);
}

test "the tcp table parser skips what it cannot read" {
    try testing.expect(parseNetTcpLine("") == null);
    try testing.expect(parseNetTcpLine("   0: 0100007F:1F90") == null);
    try testing.expect(parseNetTcpLine("   0: 0100007F:ZZZZ 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 7 1") == null);
    try testing.expect(parseNetTcpLine("   0: 00000000:0000 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 7 1") == null);
}

test "a dual-stack listener is reported once" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out: std.ArrayList(Socket) = .empty;
    defer out.deinit(testing.allocator);
    try parseNetTcp(testing.allocator, &out, " 0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 1 1\n");
    try parseNetTcp(testing.allocator, &out, " 0: 0000000000000000000000000100007F:1F90 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 2 1\n");
    const owned = try withOwners(arena, out.items);
    try testing.expectEqual(@as(usize, 2), owned.len);
    try testing.expectEqual(@as(u16, 8080), owned[0].port);
    try testing.expectEqual(@as(u16, 8080), owned[1].port);
}

test "the address of a socket reads as text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const rows = [_]struct { line: []const u8, text: []const u8 }{
        .{ .line = " 0: 0100007F:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 1 1", .text = "127.0.0.1" },
        .{ .line = " 0: 00000000:1F90 00000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 1 1", .text = "*" },
        .{ .line = " 0: 00000000000000000000000001000000:1F90 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 1 1", .text = "::1" },
        .{ .line = " 0: 00000000000000000000000000000000:1F90 00000000000000000000000000000000:0000 0A 00000000:00000000 00:00000000 00000000 1000 0 1 1", .text = "*" },
    };
    for (rows) |row| {
        const socket = parseNetTcpLine(row.line).?;
        try testing.expectEqualStrings(row.text, try addrText(arena, socket));
    }
}

test "one process on two addresses is one listener, two processes are two" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const merged = try mergeListeners(arena, &.{
        .{ .port = 3000, .pid = 1, .comm = "node", .addr = "127.0.0.1" },
        .{ .port = 3000, .pid = 1, .comm = "node", .addr = "::1" },
        .{ .port = 3000, .pid = 2, .comm = "python3", .addr = "*" },
        .{ .port = 22, .pid = 9, .comm = "sshd", .addr = "*" },
    });
    try testing.expectEqual(@as(usize, 3), merged.len);
    try testing.expectEqual(@as(u16, 22), merged[0].port);
    try testing.expectEqual(@as(i32, 1), merged[1].pid);
    try testing.expectEqual(@as(i32, 2), merged[2].pid);
}

test "a process name with control bytes is shown escaped" {
    if (os.is_darwin) return error.SkipZigTest; // The name is set with prctl.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved: [16:0]u8 = @splat(0);
    _ = linux.prctl(@intFromEnum(linux.PR.GET_NAME), @intFromPtr(&saved), 0, 0, 0);
    defer _ = linux.prctl(@intFromEnum(linux.PR.SET_NAME), @intFromPtr(&saved), 0, 0, 0);
    const forged = "a\n80 x\x1b[2J\x7f";
    var name: [16:0]u8 = @splat(0);
    @memcpy(name[0..forged.len], forged);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.prctl(@intFromEnum(linux.PR.SET_NAME), @intFromPtr(&name), 0, 0, 0)));
    var pid_buf: [16]u8 = undefined;
    const pid = try std.fmt.bufPrint(&pid_buf, "{d}", .{linux.getpid()});
    const shown = processName(arena, pid);
    for (shown) |c| try testing.expect(c >= 0x20 and c != 0x7f);
    try testing.expectEqualStrings("a\\x0a80 x\\x1b[2J\\x7f", shown);
}

test "a process that calls itself MainThread is named after its program" {
    if (os.is_darwin) return error.SkipZigTest; // The name is set with prctl.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var saved: [16:0]u8 = @splat(0);
    _ = linux.prctl(@intFromEnum(linux.PR.GET_NAME), @intFromPtr(&saved), 0, 0, 0);
    defer _ = linux.prctl(@intFromEnum(linux.PR.SET_NAME), @intFromPtr(&saved), 0, 0, 0);
    const node: [:0]const u8 = "MainThread";
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.prctl(@intFromEnum(linux.PR.SET_NAME), @intFromPtr(node.ptr), 0, 0, 0)));
    var pid_buf: [16]u8 = undefined;
    const pid = try std.fmt.bufPrint(&pid_buf, "{d}", .{linux.getpid()});
    var target: [4096]u8 = undefined;
    const rc = linux.readlink("/proc/self/exe", &target, target.len);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(rc));
    try testing.expectEqualStrings(std.fs.path.basename(target[0..rc]), processName(arena, pid));
}

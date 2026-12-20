//! `ports`: the TCP sockets in LISTEN state, with the process holding each.
//!
//! Everything comes from `/proc`: the socket table from `/proc/net/tcp` and
//! `/proc/net/tcp6`, and the owning process from the `socket:[inode]` link of
//! its descriptors. `recover.zig` reads the same table after a command that
//! named a busy port failed.

const std = @import("std");
const linux = std.os.linux;
const builtins = @import("../builtins.zig");
const fs = @import("../fs.zig");
const sys = @import("../sys.zig");

const Ctx = builtins.Ctx;

/// A socket in LISTEN state: the local port and the socket inode that
/// `/proc/PID/fd` names in its links.
pub const Socket = struct {
    port: u16,
    inode: u64,
};

/// A listening socket and the process holding it. `pid` is 0 when no process
/// the shell can inspect holds it: another user's, or a socket already gone.
pub const Listener = struct {
    port: u16,
    pid: i32 = 0,
    /// `comm` of `pid`; empty when it is not known.
    comm: []const u8 = "",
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
    return .{ .port = port, .inode = inode };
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

/// The `comm` of a process, without its trailing newline.
fn processName(arena: std.mem.Allocator, pid: []const u8) []const u8 {
    var buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&buf, "/proc/{s}/comm", .{pid}, 0) catch return "";
    const text = (fs.readFileAlloc(arena, path, 64) catch return "") orelse return "";
    return std.mem.trimEnd(u8, text, "\r\n");
}

/// Fills in the process holding each of `list`. One pass over `/proc`, and the
/// walk stops early once every socket has been accounted for.
pub fn withOwners(arena: std.mem.Allocator, list: []const Socket) ![]Listener {
    const out = try arena.alloc(Listener, list.len);
    for (list, 0..) |socket, index| out[index] = .{ .port = socket.port };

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

fn lessThanPort(_: void, a: Listener, b: Listener) bool {
    return a.port < b.port;
}

/// The listening sockets, one row per port in port order. A dual-stack server
/// answers on IPv4 and IPv6 and is in both tables; it is reported once.
pub fn listeners(arena: std.mem.Allocator) ![]Listener {
    const all = try withOwners(arena, try sockets(arena));
    var out: std.ArrayList(Listener) = .empty;
    for (all) |listener| {
        var seen = false;
        for (out.items) |existing| {
            if (existing.port != listener.port) continue;
            seen = true;
            break;
        }
        if (seen) continue;
        try out.append(arena, listener);
    }
    std.mem.sort(Listener, out.items, {}, lessThanPort);
    return out.items;
}

/// The process listening on `port`, or null when nothing is.
pub fn holder(arena: std.mem.Allocator, port: u16) !?Listener {
    for (try listeners(arena)) |listener| {
        if (listener.port == port) return listener;
    }
    return null;
}

fn writeRow(ctx: Ctx, listener: Listener) void {
    var buf: [256]u8 = undefined;
    var pid_text_buf: [16]u8 = undefined;
    const pid_text = if (listener.pid == 0) "?" else std.fmt.bufPrint(&pid_text_buf, "{d}", .{listener.pid}) catch "?";
    const name = if (listener.comm.len == 0) "?" else listener.comm;
    const row = std.fmt.bufPrint(&buf, "{d: <6}{s: <8}{s}\n", .{ listener.port, pid_text, name }) catch return;
    ctx.out(row);
}

/// `ports [PORT...]`: every listening socket, or only the ports named. A port
/// that names nothing listening exits 1, so `ports 3000` is a usable test.
pub fn run(ctx: Ctx) u8 {
    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const listening = listeners(arena) catch {
        ctx.err("wsh: ports: cannot read the socket table\n");
        return 1;
    };

    if (ctx.argv.len == 1) {
        for (listening) |listener| writeRow(ctx, listener);
        return 0;
    }

    var any = false;
    for (ctx.argv[1..]) |argument| {
        const port = std.fmt.parseInt(u16, argument, 10) catch {
            ctx.errFmt("wsh: ports: {s}: not a port\n", .{argument});
            return 2;
        };
        for (listening) |listener| {
            if (listener.port != port) continue;
            writeRow(ctx, listener);
            any = true;
        }
    }
    return if (any) 0 else 1;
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

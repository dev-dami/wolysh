//! Which processes belong to a session, and signalling all of them.

const std = @import("std");
const os = @import("../../base/os.zig");
const sys = @import("../../base/sys.zig");
const fs = @import("../../base/fs.zig");

const linux = os.linux;
const testing = std.testing;

/// The session id of the calling process.
pub fn getsid() i32 {
    return @intCast(os.getsid(0));
}

/// Sends `sig` to every live process in session `sid` except `skip` and
/// the members of group `skip_group`, which the caller signals itself.
/// Background jobs get process groups of their own, so the session, which a
/// run or a session host starts with `setsid`, is what holds all of them.
/// False when macOS would not list the processes, so none was signalled;
/// `known`, a list from `listProcesses`, then stands in if there is one.
pub fn signalSession(sid: i32, skip: i32, skip_group: ?i32, sig: u32, known: ?[]const i32) bool {
    if (os.is_darwin) return signalSessionDarwin(sid, skip, skip_group, sig, known);
    // A system without `/proc` never has one: refusing there would leave the
    // caller with a session it can never stop.
    var dir = fs.openDir("/proc") orelse return true;
    defer dir.close();
    while (dir.next()) |entry| {
        const pid = std.fmt.parseInt(i32, entry.name, 10) catch continue;
        if (pid == skip) continue;
        const ids = processIds(pid) orelse continue;
        if (ids.session != sid or (skip_group != null and ids.group == skip_group.?)) continue;
        _ = os.kill(pid, sig);
    }
    return true;
}

/// The processes there are now, for `signalSession` to fall back on; null
/// when macOS would not list them. Linux needs no list, so it is empty there.
pub fn listProcesses(arena: std.mem.Allocator) ?[]const i32 {
    if (!os.is_darwin) return &.{};
    return linux.processIds(arena) catch null;
}

fn signalSessionDarwin(sid: i32, skip: i32, skip_group: ?i32, sig: u32, known: ?[]const i32) bool {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const list = listProcesses(arena_state.allocator()) orelse known orelse return false;
    for (list) |pid| {
        if (pid <= 0 or pid == skip) continue;
        // Fails for a process that is gone, a zombie included.
        const session = linux.getsid(pid);
        if (linux.errno(session) != .SUCCESS or session != @as(usize, @intCast(sid))) continue;
        if (skip_group) |group| {
            const own = linux.getpgid(pid);
            if (linux.errno(own) == .SUCCESS and own == @as(usize, @intCast(group))) continue;
        }
        _ = os.kill(pid, sig);
    }
    return true;
}

pub const ProcessIds = struct {
    parent: i32,
    group: i32,
    session: i32,
    /// When it started (field 22, clock ticks after boot; on macOS
    /// microseconds since the epoch): with the pid it names one process,
    /// since a pid reused later has a later start. Null if not readable.
    start: ?u64 = null,
    zombie: bool = false,
};

/// The parent, group, session and start time of `pid` from
/// `/proc/<pid>/stat` (on macOS, `sysctl`), or null for a zombie or a process that is gone.
pub fn processIds(pid: i32) ?ProcessIds {
    const ids = processStat(pid) orelse return null;
    return if (ids.zombie) null else ids;
}

/// Like `processIds`, but a zombie is returned too, with `zombie` set: its
/// parent and group still say whose child it was until it is reaped.
pub fn processStat(pid: i32) ?ProcessIds {
    if (os.is_darwin) {
        const process = linux.process(pid) orelse return null;
        // A zombie has left its session already.
        const session = linux.getsid(pid);
        return .{
            .parent = process.parent,
            .group = process.group,
            .session = if (linux.errno(session) == .SUCCESS) @intCast(session) else 0,
            .start = process.start,
            .zombie = process.zombie,
        };
    }
    var path_buf: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buf, "/proc/{d}/stat", .{pid}, 0) catch return null;
    const fd = sys.openRead(path) orelse return null;
    defer sys.closeFd(fd);
    var buf: [512]u8 = undefined;
    const n = sys.readAll(fd, &buf);
    return parseStatAny(buf[0..n]);
}

/// The fields after the command name start: state, ppid, pgrp, session,
/// then (as field 22 of the line) the start time.
fn parseStat(stat: []const u8) ?ProcessIds {
    const ids = parseStatAny(stat) orelse return null;
    return if (ids.zombie) null else ids;
}

fn parseStatAny(stat: []const u8) ?ProcessIds {
    const close = std.mem.lastIndexOfScalar(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    const run_state = fields.next() orelse return null;
    const parent = std.fmt.parseInt(i32, fields.next() orelse return null, 10) catch return null;
    const group = std.fmt.parseInt(i32, fields.next() orelse return null, 10) catch return null;
    const session = std.fmt.parseInt(i32, fields.next() orelse return null, 10) catch return null;
    var ids: ProcessIds = .{ .parent = parent, .group = group, .session = session, .zombie = std.mem.eql(u8, run_state, "Z") };
    // Fields 7 to 21 lie between the session and the start time.
    for (0..15) |_| _ = fields.next() orelse return ids;
    ids.start = std.fmt.parseInt(u64, fields.next() orelse return ids, 10) catch null;
    return ids;
}

test "the session id comes from the end of /proc stat" {
    const ids = parseStat("12 (a) b) c) S 1 70 77 0 -1").?;
    try testing.expectEqual(@as(i32, 70), ids.group);
    try testing.expectEqual(@as(i32, 77), ids.session);
    try testing.expectEqual(@as(i32, 1), ids.parent);
    try testing.expect(ids.start == null);
    const full = parseStat("12 (x) S 1 70 77 0 -1 4194560 100 0 0 0 1 2 0 0 20 0 1 0 98765 1000 50").?;
    try testing.expectEqual(@as(?u64, 98765), full.start);
    try testing.expect(processIds(linux.getpid()).?.start != null);
    try testing.expect(parseStat("12 (gone) Z 1 70 77 0") == null);
    const zombie = parseStatAny("12 (gone) Z 1 70 77 0").?;
    try testing.expect(zombie.zombie);
    try testing.expectEqual(@as(i32, 70), zombie.group);
    try testing.expect(parseStat("garbage") == null);
    try testing.expectEqual(getsid(), processIds(linux.getpid()).?.session);
}

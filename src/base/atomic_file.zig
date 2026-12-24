//! Replaces a file in one step, so a reader sees the old content or the new
//! and never part of it.

const std = @import("std");
const builtin = @import("builtin");
const os = @import("../os.zig");
const linux = os.linux;
const sys = @import("../sys.zig");
const fs = @import("../fs.zig");

/// Writes `bytes` to `path` through a temporary file and `rename(2)`, so a
/// reader sees either the old content or the new, never a partial file. The
/// file is private (0600).
pub fn writeAtomic(arena: std.mem.Allocator, path: []const u8, bytes: []const u8) bool {
    return writeAtomicMode(arena, path, bytes, 0o600);
}

/// Test hook: the step of `writeAtomicMode` to fail on purpose.
const Fault = enum { none, write, fchmod, fsync, close };
var fault: Fault = .none;

fn injected(step: Fault) bool {
    return builtin.is_test and fault == step;
}

/// `umask(2)`: sets the mask and returns the previous one.
pub fn setUmask(mask: linux.mode_t) linux.mode_t {
    return @intCast(os.umask(mask));
}

/// The permission bits `writeAtomicMode` gives the file at `path`: those of an
/// existing regular file, so a rewrite never widens access; else `mode` with
/// the process umask applied. Reading the umask means setting it and putting
/// it back, which is safe here because the shell is single-threaded.
fn resultingMode(path: [:0]const u8, mode: linux.mode_t) linux.mode_t {
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path.ptr, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true }, &st);
    if (linux.errno(rc) == .SUCCESS and (st.mode & linux.S.IFMT) == linux.S.IFREG) return st.mode & 0o7777;
    const old = setUmask(0);
    _ = setUmask(old);
    return mode & ~old;
}

/// `writeAtomic` with an explicit creation mode. The temporary file has a
/// random, bounded name (not derived from `path`, whose basename may already
/// be near `NAME_MAX`) and is created with `O_EXCL | O_NOFOLLOW`, so a planted file or
/// symlink at a guessable name is never written through. `rename(2)` replaces
/// a symlinked `path` itself rather than following it. The file keeps the mode
/// of an existing `path`; a new one gets `mode` less the umask. Any failure of
/// the write, `fchmod`, `fsync` or `close` removes the temporary file and
/// leaves `path` untouched.
pub fn writeAtomicMode(arena: std.mem.Allocator, path: []const u8, bytes: []const u8, mode: linux.mode_t) bool {
    return writeAtomicSync(arena, path, bytes, mode, true);
}

/// Publishes a record that must not be lost to a failed `fsync`, such as the
/// final meta data of a run: the durable write first, then (the durability
/// step having failed) the same atomic write without `fsync`, which is what
/// readers need and what the shell did before it insisted on durability. A
/// reader still never sees a partial file. False only when even that fails.
pub fn publish(arena: std.mem.Allocator, path: []const u8, bytes: []const u8) bool {
    return writeAtomicSync(arena, path, bytes, 0o600, true) or writeAtomicSync(arena, path, bytes, 0o600, false);
}

/// Publishes a record that only has to be atomic, not survive a power loss,
/// such as a session's, which ends with the machine anyway. The daemon's
/// event loop uses it, because an `fsync` there would stall every session.
pub fn publishUnsynced(arena: std.mem.Allocator, path: []const u8, bytes: []const u8) bool {
    return writeAtomicSync(arena, path, bytes, 0o600, false);
}

fn writeAtomicSync(arena: std.mem.Allocator, path: []const u8, bytes: []const u8, mode: linux.mode_t, sync: bool) bool {
    // A bare filename lives in the current directory, as `history -w backup`
    // does in Bash.
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const dir: []const u8 = if (slash) |i| path[0..i] else ".";
    const final = arena.dupeZ(u8, path) catch return false;
    const want = resultingMode(final, mode);
    var attempt: u8 = 0;
    while (attempt < 8) : (attempt += 1) {
        var rnd: [8]u8 = undefined;
        if (linux.errno(linux.getrandom(&rnd, rnd.len, 0)) != .SUCCESS) return false;
        const tmp = std.fmt.allocPrintSentinel(arena, "{s}/.wsh-tmp.{x}", .{ dir, std.mem.readInt(u64, &rnd, .little) }, 0) catch return false;
        // Created private, then set to the wanted mode, so it is never wider
        // than that.
        const rc = linux.openat(linux.AT.FDCWD, tmp.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .NOFOLLOW = true, .CLOEXEC = true }, 0o600);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .EXIST => continue,
            else => return false,
        }
        const fd: i32 = @intCast(rc);
        var ok = sys.writeAll(fd, bytes) == .ok and !injected(.write);
        if (ok) ok = linux.errno(linux.fchmod(fd, want)) == .SUCCESS and !injected(.fchmod);
        if (ok and sync) ok = linux.errno(linux.fsync(fd)) == .SUCCESS and !injected(.fsync);
        // close can report a deferred write error, so it counts.
        const closed = linux.errno(linux.close(fd)) == .SUCCESS and !injected(.close);
        if (!ok or !closed or linux.errno(linux.renameat(linux.AT.FDCWD, tmp.ptr, linux.AT.FDCWD, final.ptr)) != .SUCCESS) {
            _ = linux.unlinkat(linux.AT.FDCWD, tmp.ptr, 0);
            return false;
        }
        // The rename is a directory change: sync it too, or a crash can keep
        // the old entry. A failure here is not a write failure (`path` is
        // already replaced), so it is ignored.
        if (sync) syncDir(arena, dir);
        return true;
    }
    return false;
}

fn syncDir(arena: std.mem.Allocator, dir: []const u8) void {
    const z = arena.dupeZ(u8, if (dir.len == 0) "/" else dir) catch return;
    const rc = linux.openat(linux.AT.FDCWD, z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: i32 = @intCast(rc);
    _ = linux.fsync(fd);
    _ = linux.close(fd);
}

const testing = std.testing;

/// A fresh directory under /tmp for one test.
fn testDir(arena: std.mem.Allocator, name: []const u8) ![:0]const u8 {
    const dir = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-atomic-{d}-{s}", .{ linux.getpid(), name }, 0);
    _ = fs.removeTree(arena, dir);
    if (linux.errno(linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o700)) != .SUCCESS) return error.MkdirFailed;
    return dir;
}

test "a failed write, fchmod, fsync or close never replaces the original" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try testDir(arena, "fault");
    defer _ = fs.removeTree(arena, dir);
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/f", .{dir}, 0);
    try testing.expect(writeAtomic(arena, path, "old\n"));
    for ([_]Fault{ .write, .fchmod, .fsync, .close }) |f| {
        fault = f;
        defer fault = .none;
        try testing.expect(!writeAtomic(arena, path, "new\n"));
        const text = (try fs.readFileAlloc(arena, path, 100)) orelse return error.ReadFailed;
        try testing.expectEqualStrings("old\n", text);
        // No temporary file is left behind.
        var d = fs.openDir(dir) orelse return error.OpenFailed;
        defer d.close();
        var count: usize = 0;
        while (d.next()) |_| count += 1;
        try testing.expectEqual(@as(usize, 1), count);
    }
    try testing.expect(writeAtomic(arena, path, "new\n"));
}

test "publish falls back to an unsynced atomic write when only fsync fails" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try testDir(arena, "publish");
    defer _ = fs.removeTree(arena, dir);
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/f", .{dir}, 0);
    try testing.expect(writeAtomic(arena, path, "old\n"));
    fault = .fsync;
    defer fault = .none;
    try testing.expect(publish(arena, path, "new\n"));
    try testing.expectEqualStrings("new\n", (try fs.readFileAlloc(arena, path, 100)) orelse return error.ReadFailed);
    // A write failure is not papered over: the original stays.
    fault = .write;
    try testing.expect(!publish(arena, path, "newer\n"));
    try testing.expectEqualStrings("new\n", (try fs.readFileAlloc(arena, path, 100)) orelse return error.ReadFailed);
}

test "an existing file keeps its mode and a new one honours the umask" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try testDir(arena, "mode");
    defer _ = fs.removeTree(arena, dir);
    const old_umask = setUmask(0o077);
    defer _ = setUmask(old_umask);
    const fresh = try std.fmt.allocPrintSentinel(arena, "{s}/fresh", .{dir}, 0);
    try testing.expect(writeAtomicMode(arena, fresh, "x", 0o644));
    try testing.expectEqual(@as(linux.mode_t, 0o600), modeOf(fresh));
    _ = setUmask(0o022);
    const fresh2 = try std.fmt.allocPrintSentinel(arena, "{s}/fresh2", .{dir}, 0);
    try testing.expect(writeAtomicMode(arena, fresh2, "x", 0o644));
    try testing.expectEqual(@as(linux.mode_t, 0o644), modeOf(fresh2));
    // An existing private file stays private under a permissive request.
    _ = linux.chmod(fresh2.ptr, 0o600);
    try testing.expect(writeAtomicMode(arena, fresh2, "y", 0o644));
    try testing.expectEqual(@as(linux.mode_t, 0o600), modeOf(fresh2));
}

test "a bare filename is written in the current directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const name = "wsh-bare-name-test.tmp";
    defer _ = linux.unlink(name);
    try testing.expect(writeAtomic(arena, name, "bare\n"));
    try testing.expectEqual(@as(u64, 5), (sys.fileSize(name) orelse 0));
}

fn modeOf(path: [:0]const u8) linux.mode_t {
    var st: linux.Statx = undefined;
    _ = linux.statx(linux.AT.FDCWD, path.ptr, 0, .{ .MODE = true }, &st);
    return st.mode & 0o7777;
}

test "a destination basename near NAME_MAX still gets an atomic write" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const dir = try testDir(arena, "longname");
    defer _ = fs.removeTree(arena, dir);
    const name = try arena.alloc(u8, 240);
    @memset(name, 'n');
    const path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, name }, 0);
    try testing.expect(writeAtomicMode(arena, path, "long\n", 0o600));
    try testing.expect(publish(arena, path, "again\n"));
    try testing.expectEqual(@as(u64, 6), (sys.fileSize(path) orelse 0));
}

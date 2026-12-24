//! Filesystem helpers built on raw Linux syscalls (`statx`, `getdents64`,
//! `readlink`, `chdir`). wolysh needs direct, allocation-light access here
//! because globbing and completion walk directories on every keystroke.

const std = @import("std");
const os = @import("os.zig");
const linux = os.linux;
const sys = @import("sys.zig");
const builtin = @import("builtin");

pub const Kind = enum { file, dir, symlink, other, unknown };

pub const Entry = struct {
    name: []const u8,
    kind: Kind,
};

pub fn kindFromMode(mode: u16) Kind {
    return switch (mode & linux.S.IFMT) {
        linux.S.IFDIR => .dir,
        linux.S.IFREG => .file,
        linux.S.IFLNK => .symlink,
        else => .other,
    };
}

fn kindFromDirent(t: u8) Kind {
    return switch (t) {
        linux.DT.DIR => .dir,
        linux.DT.REG => .file,
        linux.DT.LNK => .symlink,
        linux.DT.UNKNOWN => .unknown,
        else => .other,
    };
}

/// A directory being walked. `name` slices returned by `next` point into the
/// internal buffer and stay valid until the next call.
pub const Dir = struct {
    fd: i32,
    buf: [4096]u8 = undefined,
    len: usize = 0,
    pos: usize = 0,

    pub fn open(path: [:0]const u8) ?Dir {
        const rc = linux.openat(linux.AT.FDCWD, path.ptr, .{
            .ACCMODE = .RDONLY,
            .DIRECTORY = true,
            .CLOEXEC = true,
        }, 0);
        if (linux.errno(rc) != .SUCCESS) return null;
        return .{ .fd = @intCast(rc) };
    }

    pub fn close(self: *Dir) void {
        _ = linux.close(self.fd);
    }

    pub fn next(self: *Dir) ?Entry {
        while (true) {
            if (self.pos >= self.len) {
                const rc = linux.getdents64(self.fd, &self.buf, self.buf.len);
                if (linux.errno(rc) != .SUCCESS) return null;
                self.len = @intCast(rc);
                self.pos = 0;
                if (self.len == 0) return null;
            }
            const rec: *align(1) const linux.dirent64 = @ptrCast(&self.buf[self.pos]);
            const reclen: usize = rec.reclen;
            if (reclen < 19 or self.pos + reclen > self.len) return null;
            const base = self.pos;
            self.pos += reclen;
            // A deleted entry still in its block on macOS.
            if (os.is_darwin and rec.ino == 0) continue;
            const name_ptr: [*:0]const u8 = @ptrCast(&self.buf[base + @offsetOf(linux.dirent64, "name")]);
            const name = std.mem.span(name_ptr);
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            return .{ .name = name, .kind = kindFromDirent(rec.type) };
        }
    }
};

pub fn openDir(path: [:0]const u8) ?Dir {
    return Dir.open(path);
}

/// Kind of a path, or null when it does not exist.
pub fn kind(path: [:0]const u8) ?Kind {
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path.ptr, 0, .{ .TYPE = true, .MODE = true }, &st);
    if (linux.errno(rc) != .SUCCESS) return null;
    return kindFromMode(st.mode);
}

/// The `st_mode` of a path itself, without following a final symlink, or
/// null when it does not exist.
pub fn linkMode(path: [:0]const u8) ?u16 {
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path.ptr, linux.AT.SYMLINK_NOFOLLOW, .{ .TYPE = true, .MODE = true }, &st);
    if (linux.errno(rc) != .SUCCESS) return null;
    return st.mode;
}

/// Kind of a path, following symlinks and reporting `.symlink` only when the
/// target itself is missing.
pub fn kindFollow(path: [:0]const u8) ?Kind {
    return kind(path);
}

pub fn isDir(path: [:0]const u8) bool {
    return kind(path) == .dir;
}

/// Modification time of a path in nanoseconds since the epoch, or null when
/// it does not exist. Cache invalidation compares these, so a project file
/// that changed is re-read and one that did not is not.
pub fn mtime(path: [:0]const u8) ?i128 {
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path.ptr, 0, .{ .MTIME = true }, &st);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @as(i128, st.mtime.sec) * std.time.ns_per_s + @as(i128, st.mtime.nsec);
}

pub fn exists(path: [:0]const u8) bool {
    return kind(path) != null;
}

pub fn isExecutable(path: [:0]const u8) bool {
    if (kind(path) != .file) return false;
    const rc = linux.access(path.ptr, 1); // X_OK
    return linux.errno(rc) == .SUCCESS;
}

/// Reads the current working directory into `allocator`. The result is not
/// null-terminated.
pub fn getCwd(allocator: std.mem.Allocator) !?[]u8 {
    var buf: [linux.PATH_MAX]u8 = undefined;
    const rc = linux.getcwd(&buf, buf.len);
    if (linux.errno(rc) != .SUCCESS) return null;
    const n: usize = @intCast(rc);
    const len = if (n > 0 and buf[n - 1] == 0) n - 1 else n;
    return try allocator.dupe(u8, buf[0..len]);
}

pub fn chdir(path: [:0]const u8) bool {
    const rc = linux.chdir(path.ptr);
    return linux.errno(rc) == .SUCCESS;
}

/// Resolves a symlink; returns null when the path is not a symlink.
pub fn readLink(allocator: std.mem.Allocator, path: [:0]const u8) !?[]u8 {
    var buf: [linux.PATH_MAX]u8 = undefined;
    const rc = linux.readlink(path.ptr, &buf, buf.len);
    if (linux.errno(rc) != .SUCCESS) return null;
    const n: usize = @intCast(rc);
    return try allocator.dupe(u8, buf[0..n]);
}

/// Reads a whole file, up to `max` bytes.
pub fn readFileAlloc(allocator: std.mem.Allocator, path: [:0]const u8, max: usize) !?[]u8 {
    const fd = sys.openRead(path.ptr) orelse return null;
    defer _ = linux.close(fd);
    return try readFdAlloc(allocator, fd, max);
}

/// `readFileAlloc` for a descriptor that is already open.
pub fn readFdAlloc(allocator: std.mem.Allocator, fd: sys.fd_t, max: usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [8192]u8 = undefined;
    while (out.items.len < max) {
        const n = sys.readSome(fd, &buf) orelse break;
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return try out.toOwnedSlice(allocator);
}

/// Like `readFileAlloc`, but only for a regular file: the open is
/// non-blocking and the descriptor's `statx` must say regular before anything is read, so a
/// FIFO or device named like a project marker cannot stall the caller. Null
/// for anything else. Never returns more than `max` bytes: a longer file is
/// `error.TooLarge`, and a read error, even after some data, is
/// `error.Unreadable`, so a prefix is never taken for the whole file.
pub fn readRegularAlloc(allocator: std.mem.Allocator, path: [:0]const u8, max: usize) (std.mem.Allocator.Error || error{ TooLarge, Unreadable })!?[]u8 {
    const rc = linux.openat(linux.AT.FDCWD, path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: sys.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true }, &st)) != .SUCCESS) return null;
    if (kindFromMode(st.mode) != .file) return null;

    const data: []u8 = try readBounded(allocator, fd, max);
    return data;
}

/// Reads `fd` to EOF into a new slice, never more than `max` bytes: a longer
/// stream is `TooLarge`, and a read error, even after some data, is
/// `Unreadable`. One byte past `max` shows the stream is longer, and no read
/// brings in more than that remaining capacity.
fn readBounded(allocator: std.mem.Allocator, fd: sys.fd_t, max: usize) error{ OutOfMemory, Unreadable, TooLarge }![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [8192]u8 = undefined;
    while (true) {
        var want = @min(buf.len, (max +| 1) - out.items.len);
        if (builtin.is_test) {
            if (test_read_error_after) |after| {
                if (out.items.len >= after) return error.Unreadable;
                want = @min(want, after - out.items.len);
            }
        }
        const n = sys.readSome(fd, buf[0..want]) orelse return error.Unreadable;
        if (n == 0) break;
        if (n > max -| out.items.len) return error.TooLarge;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

/// Test hook: after this many bytes, the next read in `readRegularAlloc` fails.
var test_read_error_after: ?usize = null;

pub const ReadError = error{ OutOfMemory, Unreadable, TooLarge };

/// Reads a whole file that a caller is about to rewrite. A missing file is an
/// empty one; any other open or read failure (a directory, no permission, an
/// I/O error) or a file over `max` is an error, so the caller never replaces
/// content it could not see in full.
pub fn readFileChecked(allocator: std.mem.Allocator, path: [:0]const u8, max: usize) ReadError![]u8 {
    const rc = linux.openat(linux.AT.FDCWD, path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .NOENT => return allocator.alloc(u8, 0),
        else => return error.Unreadable,
    }
    const fd: sys.fd_t = @intCast(rc);
    defer _ = linux.close(fd);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = sys.readSome(fd, &buf) orelse return error.Unreadable;
        if (n == 0) break;
        if (out.items.len + n > max) return error.TooLarge;
        try out.appendSlice(allocator, buf[0..n]);
    }
    return out.toOwnedSlice(allocator);
}

pub const RegularError = error{ OutOfMemory, Unreadable, TooLarge, NotRegular };

/// Like `readFileChecked`, but safe for a path the user controls: it opens
/// with `O_NONBLOCK` so a FIFO cannot stall the open, and refuses anything
/// that is not a regular file (`NotRegular`) before reading. A missing file is
/// an empty one; a read error, or a file over `max`, is an error, so a caller
/// never works from a partial read.
pub fn readRegularChecked(allocator: std.mem.Allocator, path: [:0]const u8, max: usize) RegularError![]u8 {
    const rc = linux.openat(linux.AT.FDCWD, path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .NOENT => return allocator.alloc(u8, 0),
        else => return error.Unreadable,
    }
    const fd: sys.fd_t = @intCast(rc);
    defer _ = linux.close(fd);

    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true }, &st)) != .SUCCESS) return error.Unreadable;
    if (kindFromMode(st.mode) != .file) return error.NotRegular;

    return readBounded(allocator, fd, max);
}

pub fn writeFile(path: [:0]const u8, bytes: []const u8) bool {
    const fd = sys.openWrite(path.ptr, false) orelse return false;
    defer _ = linux.close(fd);
    return sys.writeAll(fd, bytes) == .ok;
}

pub fn removeFile(path: [:0]const u8) bool {
    const rc = linux.unlinkat(linux.AT.FDCWD, path.ptr, 0);
    return linux.errno(rc) == .SUCCESS;
}

/// Deletes `path` and the files directly inside it.
pub fn removeTree(arena: std.mem.Allocator, path: [:0]const u8) bool {
    var dir = openDir(path) orelse return false;
    defer dir.close();
    while (dir.next()) |entry| {
        const child = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ path, entry.name }, 0) catch return false;
        _ = linux.unlinkat(linux.AT.FDCWD, child.ptr, 0);
    }
    return linux.errno(linux.unlinkat(linux.AT.FDCWD, path.ptr, linux.AT.REMOVEDIR)) == .SUCCESS;
}

pub fn appendFile(path: [:0]const u8, bytes: []const u8) bool {
    const fd = sys.openWrite(path.ptr, true) orelse return false;
    defer _ = linux.close(fd);
    return sys.writeAll(fd, bytes) == .ok;
}

test "cwd is readable" {
    const a = std.testing.allocator;
    const cwd = (try getCwd(a)) orelse return error.SkipZigTest;
    defer a.free(cwd);
    try std.testing.expect(cwd.len > 0);
    const z = try a.dupeZ(u8, cwd);
    defer a.free(z);
    try std.testing.expect(isDir(z));
}

fn writeTemp(name: []const u8, bytes: []const u8) ![:0]const u8 {
    const path = try std.fmt.allocPrintSentinel(std.testing.allocator, "/tmp/wsh-fs-{d}-{s}", .{ linux.getpid(), name }, 0);
    errdefer std.testing.allocator.free(path);
    if (!writeFile(path, bytes)) return error.WriteFailed;
    return path;
}

test "readRegularAlloc never returns more than max" {
    const a = std.testing.allocator;
    const big = try a.alloc(u8, 8192);
    defer a.free(big);
    @memset(big, 'x');
    const path = try writeTemp("big", big);
    defer a.free(path);
    defer _ = linux.unlink(path.ptr);
    try std.testing.expectError(error.TooLarge, readRegularAlloc(a, path, 256));
    // Exactly max is fine; one more byte is not.
    const exact = (try readRegularAlloc(a, path, 8192)).?;
    defer a.free(exact);
    try std.testing.expectEqual(@as(usize, 8192), exact.len);
    try std.testing.expectError(error.TooLarge, readRegularAlloc(a, path, 8191));
}

test "readRegularAlloc treats a read error after data as an error" {
    const a = std.testing.allocator;
    const big = try a.alloc(u8, 100);
    defer a.free(big);
    @memset(big, 'y');
    const path = try writeTemp("rderr", big);
    defer a.free(path);
    defer _ = linux.unlink(path.ptr);
    test_read_error_after = 10;
    defer test_read_error_after = null;
    try std.testing.expectError(error.Unreadable, readRegularAlloc(a, path, 4096));
}

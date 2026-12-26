//! The git branch checked out in a directory, read from the repository
//! without running git.
//!
//! `Cache.refresh` walks up from the directory to the first `.git`: a
//! directory, or a file holding `gitdir: PATH` as in a linked worktree or a
//! submodule. Its `HEAD` is `ref: refs/heads/NAME` on a branch; anything else
//! (a bare hash on a detached HEAD, a ref outside `refs/heads`) has no branch.
//! The cache remembers the `HEAD` it read and what that file looked like
//! (mtime, size, inode), so `Cache.current` costs one `statx` per call while
//! the directory stays the same, and re-reads HEAD only when it changed. Git
//! replaces HEAD by renaming a lock file over it, which changes the inode, so
//! a switch is seen even within one mtime tick.

const std = @import("std");
const linux = @import("os.zig").linux;
const fs = @import("fs.zig");

/// Longest directory and `HEAD` path the cache holds; a deeper directory has no
/// branch rather than an allocation.
const path_max = 4096;
/// Longest branch name kept. Longer ones (git allows more) count as none.
const branch_max = 255;
/// Largest `.git` file or `HEAD` that is read.
const read_max = 1024;

const Stamp = struct {
    mtime_sec: i64 = 0,
    mtime_nsec: u32 = 0,
    size: u64 = 0,
    ino: u64 = 0,

    fn of(path: [:0]const u8) ?Stamp {
        var st: linux.Statx = undefined;
        const rc = linux.statx(linux.AT.FDCWD, path.ptr, 0, .{ .MTIME = true, .SIZE = true, .INO = true }, &st);
        if (linux.errno(rc) != .SUCCESS) return null;
        return .{ .mtime_sec = st.mtime.sec, .mtime_nsec = st.mtime.nsec, .size = st.size, .ino = st.ino };
    }

    fn eql(a: Stamp, b: Stamp) bool {
        return a.mtime_sec == b.mtime_sec and a.mtime_nsec == b.mtime_nsec and a.size == b.size and a.ino == b.ino;
    }
};

pub const Cache = struct {
    cwd_buf: [path_max]u8 = undefined,
    cwd_len: usize = 0,
    /// A directory is cached; `head_len == 0` then means it is in no repository.
    valid: bool = false,
    head_buf: [path_max + 1]u8 = undefined,
    head_len: usize = 0,
    stamp: Stamp = .{},
    branch_buf: [branch_max]u8 = undefined,
    branch_len: usize = 0,

    /// The branch checked out in `cwd`, empty when none. The slice is valid
    /// until the next call. A directory seen before costs one `statx`, or none
    /// when it is in no repository; use `refresh` to look again.
    pub fn current(self: *Cache, cwd: []const u8) []const u8 {
        if (!self.valid or !std.mem.eql(u8, self.cwd_buf[0..self.cwd_len], cwd)) return self.refresh(cwd);
        if (self.head_len == 0) return "";
        const head = self.head_buf[0..self.head_len :0];
        const stamp = Stamp.of(head) orelse return self.refresh(cwd);
        if (!stamp.eql(self.stamp)) {
            self.stamp = stamp;
            self.readHead(head);
        }
        return self.branch_buf[0..self.branch_len];
    }

    /// The `HEAD` file of the repository `cwd` is in, or null when there is
    /// none. Walks up only when `cwd` is not the directory last looked at, so
    /// a caller that just ran `refresh` for it does not walk twice.
    pub fn headFile(self: *Cache, cwd: []const u8) ?[:0]const u8 {
        if (!self.valid or !std.mem.eql(u8, self.cwd_buf[0..self.cwd_len], cwd)) _ = self.refresh(cwd);
        if (self.head_len == 0) return null;
        return self.head_buf[0..self.head_len :0];
    }

    /// `current` after walking up from `cwd` again, to notice a repository
    /// that appeared or moved.
    pub fn refresh(self: *Cache, cwd: []const u8) []const u8 {
        self.valid = false;
        self.head_len = 0;
        self.branch_len = 0;
        if (cwd.len == 0 or cwd.len > self.cwd_buf.len or cwd[0] != '/') return "";
        @memcpy(self.cwd_buf[0..cwd.len], cwd);
        self.cwd_len = cwd.len;
        self.valid = true;
        self.head_len = findHead(cwd, &self.head_buf) orelse 0;
        if (self.head_len == 0) return "";
        const head = self.head_buf[0..self.head_len :0];
        self.stamp = Stamp.of(head) orelse Stamp{};
        self.readHead(head);
        return self.branch_buf[0..self.branch_len];
    }

    fn readHead(self: *Cache, head: [:0]const u8) void {
        self.branch_len = 0;
        var mem: [read_max + 64]u8 = undefined;
        var fba = std.heap.FixedBufferAllocator.init(&mem);
        const text = fs.readRegularChecked(fba.allocator(), head, read_max) catch return;
        const name = branchOf(text) orelse return;
        @memcpy(self.branch_buf[0..name.len], name);
        self.branch_len = name.len;
    }
};

/// The branch a `HEAD` file's text names, or null.
pub fn branchOf(text: []const u8) ?[]const u8 {
    const line = std.mem.trim(u8, text, " \t\r\n");
    const prefix = "ref: refs/heads/";
    if (!std.mem.startsWith(u8, line, prefix)) return null;
    const name = line[prefix.len..];
    if (name.len == 0 or name.len > branch_max or std.mem.indexOfScalar(u8, name, '\n') != null) return null;
    return name;
}

/// Writes the path of the `HEAD` file of the repository `cwd` is in to `out`
/// and returns its length, or null when there is none.
fn findHead(cwd: []const u8, out: *[path_max + 1]u8) ?usize {
    var dir = cwd;
    while (true) {
        if (dir.len == 0) return null;
        if (headIn(dir, out)) |len| return len;
        if (dir.len == 1) return null;
        const slash = std.mem.lastIndexOfScalar(u8, dir, '/') orelse return null;
        dir = if (slash == 0) "/" else dir[0..slash];
    }
}

/// `HEAD` of the repository whose `.git` is directly in `dir`.
fn headIn(dir: []const u8, out: *[path_max + 1]u8) ?usize {
    const base = if (std.mem.eql(u8, dir, "/")) "" else dir;
    var git_buf: [path_max + 1]u8 = undefined;
    const git = std.fmt.bufPrintZ(&git_buf, "{s}/.git", .{base}) catch return null;
    switch (fs.kind(git) orelse return null) {
        .dir => {
            const head = std.fmt.bufPrint(out, "{s}/HEAD", .{git}) catch return null;
            out[head.len] = 0;
            return head.len;
        },
        .file => {
            var mem: [read_max + 64]u8 = undefined;
            var fba = std.heap.FixedBufferAllocator.init(&mem);
            const text = fs.readRegularChecked(fba.allocator(), git, read_max) catch return null;
            const line = std.mem.trim(u8, text, " \t\r\n");
            const prefix = "gitdir:";
            if (!std.mem.startsWith(u8, line, prefix)) return null;
            const target = std.mem.trim(u8, line[prefix.len..], " \t");
            if (target.len == 0) return null;
            // A relative gitdir is relative to the directory holding the file.
            const head = if (target[0] == '/')
                std.fmt.bufPrint(out, "{s}/HEAD", .{target}) catch return null
            else
                std.fmt.bufPrint(out, "{s}/{s}/HEAD", .{ base, target }) catch return null;
            out[head.len] = 0;
            return head.len;
        },
        else => return null,
    }
}

fn tmpDir(buf: []u8, name: []const u8) ![:0]u8 {
    return std.fmt.bufPrintZ(buf, "zig-cache-gitbranch-{s}-{d}", .{ name, linux.getpid() });
}

fn makeDir(path: []const u8) !void {
    var buf: [512]u8 = undefined;
    const z = try std.fmt.bufPrintZ(&buf, "{s}", .{path});
    const rc = linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o755);
    if (linux.errno(rc) != .SUCCESS and linux.errno(rc) != .EXIST) return error.MakeDirFailed;
}

fn put(path: []const u8, bytes: []const u8) !void {
    var buf: [512]u8 = undefined;
    const z = try std.fmt.bufPrintZ(&buf, "{s}", .{path});
    // Through a lock file renamed into place, as git does, so the new file is
    // a new inode.
    var lock_buf: [520]u8 = undefined;
    const lock = try std.fmt.bufPrintZ(&lock_buf, "{s}.lock", .{path});
    if (!fs.writeFile(lock, bytes)) return error.WriteFailed;
    if (linux.errno(linux.renameat(linux.AT.FDCWD, lock.ptr, linux.AT.FDCWD, z.ptr)) != .SUCCESS) return error.WriteFailed;
}

test "branchOf reads a branch, not a hash or another ref" {
    try std.testing.expectEqualStrings("main", branchOf("ref: refs/heads/main\n").?);
    try std.testing.expectEqualStrings("feat/x y", branchOf("ref: refs/heads/feat/x y\n").?);
    try std.testing.expect(branchOf("0123456789abcdef0123456789abcdef01234567\n") == null);
    try std.testing.expect(branchOf("ref: refs/remotes/origin/main\n") == null);
    try std.testing.expect(branchOf("ref: refs/heads/\n") == null);
    try std.testing.expect(branchOf("") == null);
}

test "the branch comes from HEAD: normal, switched, detached and outside a repository" {
    var base_buf: [128]u8 = undefined;
    const base = try tmpDir(&base_buf, "head");
    var path_buf: [512]u8 = undefined;
    const sub = try std.fmt.bufPrint(&path_buf, "{s}/sub", .{base});
    var git_buf: [512]u8 = undefined;
    const git = try std.fmt.bufPrint(&git_buf, "{s}/.git", .{base});
    var head_buf: [512]u8 = undefined;
    const head = try std.fmt.bufPrint(&head_buf, "{s}/.git/HEAD", .{base});
    try makeDir(base);
    try makeDir(sub);
    try makeDir(git);
    defer {
        var b: [512]u8 = undefined;
        for ([_][]const u8{ head, git, sub, base }) |p| {
            const z = std.fmt.bufPrintZ(&b, "{s}", .{p}) catch continue;
            if (!fs.removeFile(z)) _ = linux.unlinkat(linux.AT.FDCWD, z.ptr, linux.AT.REMOVEDIR);
        }
    }

    var cwd_buf: [512]u8 = undefined;
    const real = try std.fmt.bufPrint(&cwd_buf, "{s}", .{(try realPath(base))});
    var sub_buf: [600]u8 = undefined;
    const real_sub = try std.fmt.bufPrint(&sub_buf, "{s}/sub", .{real});

    var cache = Cache{};
    // No HEAD yet: a `.git` directory without one has no branch.
    try std.testing.expectEqualStrings("", cache.refresh(real_sub));
    try put(head, "ref: refs/heads/main\n");
    try std.testing.expectEqualStrings("main", cache.refresh(real_sub));
    try std.testing.expectEqualStrings("main", cache.current(real_sub));
    // Switching branches is seen by the cheap call.
    try put(head, "ref: refs/heads/feature/long-name\n");
    try std.testing.expectEqualStrings("feature/long-name", cache.current(real_sub));
    try put(head, "ref: refs/heads/other-name-x\n");
    try std.testing.expectEqualStrings("other-name-x", cache.current(real_sub));
    // Detached.
    try put(head, "0123456789abcdef0123456789abcdef01234567\n");
    try std.testing.expectEqualStrings("", cache.current(real_sub));
    // A different directory is looked up afresh.
    try put(head, "ref: refs/heads/main\n");
    try std.testing.expectEqualStrings("main", cache.current(real));
    try std.testing.expectEqualStrings("", cache.current("/proc/self/fd"));

    // `headFile` names the file for the directory it was last asked about and
    // walks again for another one.
    var want_buf: [600]u8 = undefined;
    const want = try std.fmt.bufPrint(&want_buf, "{s}/.git/HEAD", .{real});
    try std.testing.expect(cache.headFile(real_sub).?.ptr == cache.head_buf[0..].ptr);
    try std.testing.expectEqualStrings(want, cache.headFile(real_sub).?);
    try std.testing.expect(cache.headFile("/proc/self/fd") == null);
    try std.testing.expectEqualStrings(want, cache.headFile(real).?);
}

test "a linked worktree's .git file points at its own HEAD" {
    var base_buf: [128]u8 = undefined;
    const base = try tmpDir(&base_buf, "wt");
    var b1: [512]u8 = undefined;
    const main_git = try std.fmt.bufPrint(&b1, "{s}/main", .{base});
    var b2: [512]u8 = undefined;
    const wt = try std.fmt.bufPrint(&b2, "{s}/wt", .{base});
    var b3: [512]u8 = undefined;
    const admin = try std.fmt.bufPrint(&b3, "{s}/admin", .{base});
    var b4: [512]u8 = undefined;
    const admin_head = try std.fmt.bufPrint(&b4, "{s}/admin/HEAD", .{base});
    var b5: [512]u8 = undefined;
    const dot_git = try std.fmt.bufPrint(&b5, "{s}/wt/.git", .{base});
    try makeDir(base);
    try makeDir(main_git);
    try makeDir(wt);
    try makeDir(admin);
    defer {
        var b: [512]u8 = undefined;
        for ([_][]const u8{ admin_head, dot_git, admin, wt, main_git, base }) |p| {
            const z = std.fmt.bufPrintZ(&b, "{s}", .{p}) catch continue;
            if (!fs.removeFile(z)) _ = linux.unlinkat(linux.AT.FDCWD, z.ptr, linux.AT.REMOVEDIR);
        }
    }
    try put(admin_head, "ref: refs/heads/wt-branch\n");

    var real_buf: [512]u8 = undefined;
    const real = try std.fmt.bufPrint(&real_buf, "{s}", .{try realPath(wt)});
    var abs_buf: [700]u8 = undefined;
    const absolute = try std.fmt.bufPrint(&abs_buf, "gitdir: {s}/../admin\n", .{real});
    try put(dot_git, absolute);
    var cache = Cache{};
    try std.testing.expectEqualStrings("wt-branch", cache.refresh(real));

    // A relative gitdir is taken from the directory holding the file.
    try put(dot_git, "gitdir: ../admin\n");
    try std.testing.expectEqualStrings("wt-branch", cache.refresh(real));
    try put(dot_git, "not a gitdir file\n");
    // An unreadable `.git` file is skipped, and the walk goes on upward.
    try std.testing.expect(!std.mem.eql(u8, "wt-branch", cache.refresh(real)));
}

var real_storage: [std.fs.max_path_bytes]u8 = undefined;

/// The absolute form of a path relative to the working directory.
fn realPath(rel: []const u8) ![]const u8 {
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rc = linux.getcwd(&cwd_buf, cwd_buf.len);
    if (linux.errno(rc) != .SUCCESS) return error.NoCwd;
    const cwd = std.mem.sliceTo(&cwd_buf, 0);
    return std.fmt.bufPrint(&real_storage, "{s}/{s}", .{ cwd, rel });
}

//! The working directory, the directory stack, and how paths are shown.

const std = @import("std");
const os = @import("../../base/os.zig");
const fs = @import("../../base/fs.zig");
const shell = @import("../shell.zig");

const linux = os.linux;

const max_dirs = shell.Shell.max_dirs;
const Shell = shell.Shell;

/// `pushd <dir>`: remembers the current directory, then changes to `dir`.
pub fn pushDir(self: *Shell, path: [:0]const u8) !bool {
    const previous = try self.currentDir(self.gpa);
    errdefer self.gpa.free(previous);
    if (!try self.setCwd(path)) {
        self.gpa.free(previous);
        return false;
    }
    if (self.dir_stack.items.len >= max_dirs) {
        const oldest = self.dir_stack.orderedRemove(self.dir_stack.items.len - 1);
        self.gpa.free(oldest);
    }
    try self.dir_stack.insert(self.gpa, 0, previous);
    return true;
}

/// `pushd` with no argument: swaps the current directory with the top.
pub fn swapDirs(self: *Shell) !bool {
    if (self.dir_stack.items.len == 0) return false;
    const top = self.dir_stack.items[0];
    const z = try self.gpa.dupeZ(u8, top);
    defer self.gpa.free(z);
    const previous = try self.currentDir(self.gpa);
    errdefer self.gpa.free(previous);
    if (!try self.setCwd(z)) {
        self.gpa.free(previous);
        return false;
    }
    self.gpa.free(self.dir_stack.items[0]);
    self.dir_stack.items[0] = previous;
    return true;
}

/// `popd`: drops the top of the stack and changes to it.
pub fn popDir(self: *Shell) !bool {
    if (self.dir_stack.items.len == 0) return false;
    const top = self.dir_stack.orderedRemove(0);
    defer self.gpa.free(top);
    const z = try self.gpa.dupeZ(u8, top);
    defer self.gpa.free(z);
    return self.setCwd(z);
}

/// Replaces a leading `$HOME` with `~`, for `dirs` and the prompt.
pub fn shortenHome(self: *const Shell, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const home = self.getEnv("HOME") orelse return path;
    if (home.len == 0) return path;
    if (std.mem.eql(u8, path, home)) return "~";
    if (path.len > home.len and std.mem.startsWith(u8, path, home) and path[home.len] == '/') {
        return std.fmt.allocPrint(arena, "~{s}", .{path[home.len..]});
    }
    return path;
}

/// Re-reads the process working directory and keeps `PWD` in sync.
pub fn updateCwd(self: *Shell) !void {
    const cwd = (try fs.getCwd(self.gpa)) orelse return;
    self.gpa.free(self.cwd);
    self.cwd = cwd;
    try self.setEnv("PWD", cwd);
}

/// Changes directory the way `cd` does and returns the `chdir` error.
/// Logical by default: `path` is resolved against `cwd` as text, so `..`
/// drops the last component even after following a symlink. `physical`
/// (`cd -P`) resolves symlinks and takes `PWD` from `getcwd`. On success
/// `OLDPWD` holds the previous directory.
pub fn changeDir(self: *Shell, path: []const u8, physical: bool) !linux.E {
    var arena_state = std.heap.ArenaAllocator.init(self.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const previous = try self.currentDir(arena);

    if (!physical) {
        if (try self.logicalPath(arena, path)) |logical| {
            if (chdirError(try arena.dupeZ(u8, logical)) == .SUCCESS) {
                try self.setLogicalCwd(logical);
                try self.setEnv("OLDPWD", previous);
                return .SUCCESS;
            }
        }
    }
    // `-P`, or the logical path did not work out: bash then tries the
    // path as given.
    const err = chdirError(try arena.dupeZ(u8, path));
    if (err != .SUCCESS) return err;
    try self.updateCwd();
    try self.setEnv("OLDPWD", previous);
    return .SUCCESS;
}

pub fn setCwd(self: *Shell, path: [:0]const u8) !bool {
    return try self.changeDir(path, false) == .SUCCESS;
}

/// The logical working directory, or `getcwd` when `cwd` is not absolute
/// (a bare test shell).
pub fn currentDir(self: *const Shell, allocator: std.mem.Allocator) ![]const u8 {
    if (self.cwd.len != 0 and self.cwd[0] == '/') return allocator.dupe(u8, self.cwd);
    return (try fs.getCwd(allocator)) orelse try allocator.dupe(u8, self.cwd);
}

pub fn setLogicalCwd(self: *Shell, path: []const u8) !void {
    const owned = try self.gpa.dupe(u8, path);
    self.gpa.free(self.cwd);
    self.cwd = owned;
    try self.setEnv("PWD", owned);
}

/// `path` resolved against the logical working directory without reading
/// symlinks: empty and `.` components drop and `..` removes the component
/// before it. Null when that component is not a directory, where bash
/// refuses the logical path (`cd missing/..` fails).
pub fn logicalPath(self: *const Shell, arena: std.mem.Allocator, path: []const u8) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (path.len == 0 or path[0] != '/') {
        const base = try self.currentDir(arena);
        if (base.len == 0 or base[0] != '/') return null;
        try out.appendSlice(arena, std.mem.trimEnd(u8, base, "/"));
    }
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            const here = if (out.items.len == 0) "/" else out.items;
            if (!fs.isDir(try arena.dupeZ(u8, here))) return null;
            out.shrinkRetainingCapacity(std.mem.lastIndexOfScalar(u8, out.items, '/') orelse 0);
            continue;
        }
        try out.append(arena, '/');
        try out.appendSlice(arena, part);
    }
    if (out.items.len == 0) return "/";
    return out.items;
}

/// `~/src` -> `<HOME>/src`, leaving other paths untouched.
pub fn tildeExpand(self: *const Shell, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    if (path.len == 0 or path[0] != '~') return path;
    if (path.len == 1 or path[1] == '/') {
        const home = self.getEnv("HOME") orelse return path;
        if (path.len == 1) return home;
        return std.fmt.allocPrint(arena, "{s}{s}", .{ home, path[1..] });
    }
    return path;
}

/// The path shown in the prompt, with `$HOME` collapsed to `~`.
pub fn shortCwd(self: *const Shell, arena: std.mem.Allocator) ![]const u8 {
    const cwd = self.cwd;
    const home = self.getEnv("HOME");

    // Prefer `~` for the home directory or anything beneath it.
    if (home) |h| {
        if (cwd.len == h.len and std.mem.eql(u8, cwd, h)) return arena.dupe(u8, "~");
        if (cwd.len > h.len and std.mem.startsWith(u8, cwd, h) and cwd[h.len] == '/') {
            return std.fmt.allocPrint(arena, "~{s}", .{cwd[h.len..]});
        }
    }

    // Otherwise show the trailing components when the path is deep.
    const parts = [_][]const u8{ "/", "tmp", "usr", "var", "opt", "home", "dev", "etc" };
    for (parts) |p| {
        if (cwd.len == p.len + 1 and cwd[0] == '/' and std.mem.eql(u8, cwd[1..], p)) {
            return std.fmt.allocPrint(arena, "/{s}", .{p});
        }
    }

    var depth: usize = 0;
    for (cwd) |c| {
        if (c == '/') depth += 1;
    }
    if (depth >= 3) {
        const last = std.mem.lastIndexOfScalar(u8, cwd, '/').?;
        const prev = std.mem.lastIndexOfScalar(u8, cwd[0..last], '/') orelse 0;
        return std.fmt.allocPrint(arena, "…{s}", .{cwd[prev..]});
    }
    return arena.dupe(u8, cwd);
}

/// Name of the current git branch, or null when not inside a repository.
/// Reads `.git/HEAD` directly so no `git` process is needed.
pub fn gitBranch(self: *const Shell, arena: std.mem.Allocator) !?[]const u8 {
    var current: []const u8 = self.cwd;

    var levels: usize = 0;
    while (levels < 32) : (levels += 1) {
        const head = (try readGitHead(arena, current)) orelse {
            // `dirname` returns a prefix of its argument, so no copy is needed.
            const parent = std.fs.path.dirname(current) orelse return null;
            if (parent.len == 0 or std.mem.eql(u8, parent, current)) return null;
            current = parent;
            continue;
        };
        const trimmed = std.mem.trim(u8, head, " \t\r\n");
        const prefix = "ref: refs/heads/";
        if (std.mem.startsWith(u8, trimmed, prefix)) {
            return try arena.dupe(u8, trimmed[prefix.len..]);
        }
        if (trimmed.len >= 7) return try arena.dupe(u8, trimmed[0..7]);
        return null;
    }
    return null;
}

fn chdirError(path: [:0]const u8) linux.E {
    return linux.errno(linux.chdir(path.ptr));
}

/// An inherited `PWD` is kept when it is absolute, has no `.` or `..`
/// components and still names the current directory, as in bash; that keeps
/// a symlinked path across `wsh` invocations.
pub fn inheritedPwd(pwd: []const u8) bool {
    if (pwd.len == 0 or pwd[0] != '/') return false;
    if (std.mem.indexOf(u8, pwd, "//") != null or (pwd.len > 1 and pwd[pwd.len - 1] == '/')) return false;
    var it = std.mem.splitScalar(u8, pwd, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    var buf: [linux.PATH_MAX]u8 = undefined;
    if (pwd.len >= buf.len) return false;
    @memcpy(buf[0..pwd.len], pwd);
    buf[pwd.len] = 0;
    return sameFile(buf[0..pwd.len :0], ".");
}

fn sameFile(a: [:0]const u8, b: [:0]const u8) bool {
    var sa: linux.Statx = undefined;
    var sb: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, a.ptr, 0, .{ .INO = true }, &sa)) != .SUCCESS) return false;
    if (linux.errno(linux.statx(linux.AT.FDCWD, b.ptr, 0, .{ .INO = true }, &sb)) != .SUCCESS) return false;
    return sa.ino == sb.ino and sa.dev_major == sb.dev_major and sa.dev_minor == sb.dev_minor;
}

/// The HEAD file of the repository rooted at `dir`, following the `gitdir:`
/// pointer a worktree or submodule keeps in a `.git` file.
fn readGitHead(arena: std.mem.Allocator, dir: []const u8) !?[]const u8 {
    // One look at `.git` settles it: most directories on the way up have none.
    const dot_git = try std.fmt.allocPrintSentinel(arena, "{s}/.git", .{dir}, 0);
    switch (fs.kind(dot_git) orelse return null) {
        .dir => {
            const head_path = try std.fmt.allocPrintSentinel(arena, "{s}/HEAD", .{dot_git}, 0);
            return fs.readFileAlloc(arena, head_path, 4096);
        },
        .file => {},
        else => return null,
    }
    const pointer = (try fs.readFileAlloc(arena, dot_git, 4096)) orelse return null;
    const line = std.mem.trim(u8, pointer, " \t\r\n");
    const marker = "gitdir: ";
    if (!std.mem.startsWith(u8, line, marker)) return null;
    const target = line[marker.len..];
    const git_dir = if (std.fs.path.isAbsolute(target)) target else try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, target });
    const worktree_head = try std.fmt.allocPrintSentinel(arena, "{s}/HEAD", .{git_dir}, 0);
    return fs.readFileAlloc(arena, worktree_head, 4096);
}

test "shortenHome collapses the home prefix" {
    const a = std.testing.allocator;
    var sh = try Shell.initBare(a);
    defer sh.deinit();
    try sh.setEnv("HOME", "/home/dev");

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("~", try sh.shortenHome(arena, "/home/dev"));
    try std.testing.expectEqualStrings("~/src", try sh.shortenHome(arena, "/home/dev/src"));
    try std.testing.expectEqualStrings("/home/devother", try sh.shortenHome(arena, "/home/devother"));
}

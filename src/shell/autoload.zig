//! Autoloaded functions, as fish has them: a command that is not a function,
//! builtin or alias is looked up as `NAME.wsh` in each directory of
//! `$wsh_function_path` (default `$XDG_CONFIG_HOME/wsh/functions`, else
//! `~/.config/wsh/functions`) before `PATH` is searched.
//!
//! This module owns the lookup and its cache; sourcing the file is the
//! command executor's job (`exec/command.zig`). Lookup runs for every
//! command that is not internal, so it stays allocation-free on the common
//! path: one `statx` per directory, and a directory is listed again only when
//! its mtime changes. A name that was tried once and did not become a function
//! is remembered, so a file that defines something else is sourced once, not
//! on every call.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const fs = @import("../base/fs.zig");

const Shell = @import("shell.zig").Shell;

const extension = ".wsh";
const max_name = 255;

const Dir = struct {
    path: []u8,
    /// Modification time the listing was read at; `exists` is false while the
    /// directory is missing.
    mtime_sec: i64 = 0,
    mtime_nsec: u32 = 0,
    /// Which directory the listing came from: a relative path such as
    /// `functions` names a different directory after `cd`, possibly with the
    /// same mtime.
    dev: u64 = 0,
    ino: u64 = 0,
    exists: bool = false,
    /// Names (without `.wsh`) of the files in the directory.
    names: std.StringHashMapUnmanaged(void) = .empty,

    fn clearNames(self: *Dir, gpa: std.mem.Allocator) void {
        var it = self.names.keyIterator();
        while (it.next()) |key| gpa.free(key.*);
        self.names.clearRetainingCapacity();
    }

    fn deinit(self: *Dir, gpa: std.mem.Allocator) void {
        self.clearNames(gpa);
        self.names.deinit(gpa);
        gpa.free(self.path);
    }
};

/// Per-shell cache, owned by `Shell.autoload`.
pub const State = struct {
    /// The directory list the `dirs` entries were built from.
    spec: []u8 = &.{},
    dirs: std.ArrayList(Dir) = .empty,
    /// Names already sourced (or tried) that did not leave a function behind.
    tried: std.StringHashMapUnmanaged(void) = .empty,

    pub fn deinit(self: *State, gpa: std.mem.Allocator) void {
        self.reset(gpa);
        self.dirs.deinit(gpa);
        self.tried.deinit(gpa);
        if (self.spec.len != 0) gpa.free(self.spec);
    }

    fn reset(self: *State, gpa: std.mem.Allocator) void {
        for (self.dirs.items) |*dir| dir.deinit(gpa);
        self.dirs.clearRetainingCapacity();
        self.clearTried(gpa);
    }

    fn clearTried(self: *State, gpa: std.mem.Allocator) void {
        var it = self.tried.keyIterator();
        while (it.next()) |key| gpa.free(key.*);
        self.tried.clearRetainingCapacity();
    }

    /// Forgets listings and misses, after the shell itself wrote into a dir.
    pub fn invalidate(self: *State, gpa: std.mem.Allocator) void {
        for (self.dirs.items) |*dir| dir.mtime_sec = -1;
        self.clearTried(gpa);
    }
};

/// The directory list as one `:`-separated string, in `buf`. Null when there
/// is none (no variable and no home).
pub fn pathSpec(sh: *const Shell, buf: []u8) ?[]const u8 {
    if (sh.getVar("wsh_function_path")) |v| switch (v) {
        .string => |text| return if (text.len <= buf.len) copyInto(buf, text) else null,
        else => {},
    };
    if (sh.getEnv("wsh_function_path")) |text| {
        return if (text.len <= buf.len) copyInto(buf, text) else null;
    }
    if (sh.getEnv("XDG_CONFIG_HOME")) |dir| {
        if (dir.len != 0) return std.fmt.bufPrint(buf, "{s}/wsh/functions", .{dir}) catch null;
    }
    const home = sh.getEnv("HOME") orelse return null;
    if (home.len == 0) return null;
    return std.fmt.bufPrint(buf, "{s}/.config/wsh/functions", .{home}) catch null;
}

fn copyInto(buf: []u8, text: []const u8) []const u8 {
    @memcpy(buf[0..text.len], text);
    return buf[0..text.len];
}

/// The first directory, where `funcsave` writes. Allocated in `arena`.
pub fn firstDir(sh: *const Shell, arena: std.mem.Allocator) !?[]const u8 {
    var buf: [4096]u8 = undefined;
    const spec = pathSpec(sh, &buf) orelse return null;
    var it = std.mem.splitScalar(u8, spec, ':');
    while (it.next()) |dir| {
        if (dir.len != 0) return try arena.dupe(u8, dir);
    }
    return null;
}

fn validName(name: []const u8) bool {
    if (name.len == 0 or name.len > max_name or name[0] == '.') return false;
    return std.mem.indexOfScalar(u8, name, '/') == null;
}

const Stamp = struct { sec: i64, nsec: u32, dev: u64, ino: u64 };

fn mtimeOf(path: [:0]const u8) ?Stamp {
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path.ptr, 0, .{ .MTIME = true, .TYPE = true, .INO = true }, &st);
    if (linux.errno(rc) != .SUCCESS) return null;
    const dev = (@as(u64, st.dev_major) << 32) | st.dev_minor;
    return .{ .sec = st.mtime.sec, .nsec = st.mtime.nsec, .dev = dev, .ino = st.ino };
}

/// Whether lookup runs: at an interactive prompt, or when a script opts in
/// with `wsh_autoload=1`. Scripts and `-c` otherwise behave as Bash does,
/// where a file in a config directory never turns an unknown command into a
/// function.
pub fn enabled(sh: *const Shell) bool {
    if (sh.interactive) return true;
    if (sh.getVar("wsh_autoload")) |v| switch (v) {
        .string => |text| return std.mem.eql(u8, text, "1"),
        else => {},
    };
    if (sh.getEnv("wsh_autoload")) |text| return std.mem.eql(u8, text, "1");
    return false;
}

/// Brings the cache in line with the variable and the directories.
fn refresh(sh: *Shell) void {
    const state = &sh.autoload;
    var buf: [4096]u8 = undefined;
    const spec = pathSpec(sh, &buf) orelse {
        if (state.dirs.items.len != 0 or state.spec.len != 0) {
            state.reset(sh.gpa);
            if (state.spec.len != 0) sh.gpa.free(state.spec);
            state.spec = &.{};
        }
        return;
    };
    if (!std.mem.eql(u8, spec, state.spec)) {
        state.reset(sh.gpa);
        const owned = sh.gpa.dupe(u8, spec) catch return;
        if (state.spec.len != 0) sh.gpa.free(state.spec);
        state.spec = owned;
        var it = std.mem.splitScalar(u8, owned, ':');
        while (it.next()) |dir| {
            if (dir.len == 0 or dir.len >= linux.PATH_MAX) continue;
            const path = sh.gpa.dupe(u8, dir) catch continue;
            state.dirs.append(sh.gpa, .{ .path = path }) catch sh.gpa.free(path);
        }
    }

    var changed = false;
    for (state.dirs.items) |*dir| {
        var path_buf: [linux.PATH_MAX]u8 = undefined;
        @memcpy(path_buf[0..dir.path.len], dir.path);
        path_buf[dir.path.len] = 0;
        const z: [:0]const u8 = path_buf[0..dir.path.len :0];
        const stamp = mtimeOf(z) orelse {
            if (dir.exists) {
                dir.clearNames(sh.gpa);
                dir.exists = false;
                changed = true;
            }
            continue;
        };
        if (dir.exists and dir.mtime_sec == stamp.sec and dir.mtime_nsec == stamp.nsec and
            dir.dev == stamp.dev and dir.ino == stamp.ino) continue;
        list(sh, dir, z);
        dir.exists = true;
        dir.mtime_sec = stamp.sec;
        dir.mtime_nsec = stamp.nsec;
        dir.dev = stamp.dev;
        dir.ino = stamp.ino;
        changed = true;
    }
    // A new file may now define a name that missed before.
    if (changed) state.clearTried(sh.gpa);
}

fn list(sh: *Shell, dir: *Dir, z: [:0]const u8) void {
    dir.clearNames(sh.gpa);
    var handle = fs.openDir(z) orelse return;
    defer handle.close();
    while (handle.next()) |entry| {
        if (entry.kind != .file and entry.kind != .symlink and entry.kind != .unknown) continue;
        if (!std.mem.endsWith(u8, entry.name, extension)) continue;
        const stem = entry.name[0 .. entry.name.len - extension.len];
        if (!validName(stem)) continue;
        const owned = sh.gpa.dupe(u8, stem) catch continue;
        dir.names.put(sh.gpa, owned, {}) catch sh.gpa.free(owned);
    }
}

/// The path of the `NAME.wsh` that autoloads `name`, in `arena`; null when no
/// directory has one or it was already tried.
pub fn find(sh: *Shell, arena: std.mem.Allocator, name: []const u8) ?[]const u8 {
    if (!enabled(sh) or !validName(name)) return null;
    refresh(sh);
    if (sh.autoload.tried.contains(name)) return null;
    for (sh.autoload.dirs.items) |dir| {
        if (!dir.names.contains(name)) continue;
        return std.fmt.allocPrint(arena, "{s}/{s}{s}", .{ dir.path, name, extension }) catch null;
    }
    return null;
}

/// Records that `name` was sourced, so a file that does not define it is not
/// sourced again.
pub fn markTried(sh: *Shell, name: []const u8) void {
    const owned = sh.gpa.dupe(u8, name) catch return;
    sh.autoload.tried.put(sh.gpa, owned, {}) catch sh.gpa.free(owned);
}

/// Appends every autoloadable name starting with `prefix` to `out`.
pub fn names(
    sh: *Shell,
    arena: std.mem.Allocator,
    prefix: []const u8,
    out: *std.ArrayList([]const u8),
) !void {
    refresh(sh);
    for (sh.autoload.dirs.items) |dir| {
        var it = dir.names.keyIterator();
        while (it.next()) |key| {
            if (!std.mem.startsWith(u8, key.*, prefix)) continue;
            if (sh.autoload.tried.contains(key.*)) continue;
            try out.append(arena, try arena.dupe(u8, key.*));
        }
    }
}

const testing = std.testing;

fn tmpDir(buf: []u8) ![:0]const u8 {
    const path = try std.fmt.bufPrintZ(buf, "/tmp/wsh-autoload-test-{d}", .{linux.getpid()});
    _ = linux.mkdir(path.ptr, 0o700);
    return path;
}

test "find lists a directory once and honours misses" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    sh.interactive = true; // lookup is off outside an interactive shell
    var dir_buf: [128]u8 = undefined;
    const dir = try tmpDir(&dir_buf);
    defer {
        var f: [160]u8 = undefined;
        _ = linux.unlink((std.fmt.bufPrintZ(&f, "{s}/hello.wsh", .{dir}) catch unreachable).ptr);
        _ = linux.rmdir(dir.ptr);
    }
    var file_buf: [160]u8 = undefined;
    const file = try std.fmt.bufPrintZ(&file_buf, "{s}/hello.wsh", .{dir});
    try testing.expect(fs.writeFile(file, "hello() { echo hi; }\n"));
    try sh.setEnv("wsh_function_path", dir);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(find(&sh, arena, "nothing") == null);
    const found = find(&sh, arena, "hello") orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings(file, found);
    markTried(&sh, "hello");
    try testing.expect(find(&sh, arena, "hello") == null);

    var list_out: std.ArrayList([]const u8) = .empty;
    try names(&sh, arena, "h", &list_out);
    try testing.expectEqual(@as(usize, 0), list_out.items.len);
}

test "an unset path with no home finds nothing" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try testing.expect(find(&sh, arena_state.allocator(), "x") == null);
}

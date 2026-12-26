//! Universal variables, as fish has them: variables that outlive the shell and
//! are shared by every interactive shell of the user. The `universal` builtin
//! writes them and `path add` keeps `wsh_user_paths` in them.
//!
//! Store: `$XDG_CONFIG_HOME/wsh/universal`, else `~/.config/wsh/universal`,
//! mode 0600, replaced atomically (temp file and `rename(2)`). One variable
//! per line, `FLAG<TAB>NAME<TAB>VALUE`, where FLAG is `x` for an exported
//! variable and `-` for a shell variable. In VALUE a backslash is `\\`, a
//! newline `\n` and a carriage return `\r`; every other byte is literal.
//! Lines starting with `#` are comments.
//!
//! An interactive shell loads the store before its configuration file, so the
//! configuration can override it, and checks the file's identity (one
//! `statx`) before each prompt, so a variable set in one terminal appears in
//! the others. Only a variable whose stored value changed is applied then,
//! which leaves a value the user set by hand in this shell alone until the
//! stored one changes.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const posix = std.posix;
const validName = @import("../base/names.zig").validName;
const sys = @import("../base/sys.zig");
const Shell = @import("shell.zig").Shell;
const fs = @import("../base/fs.zig");
const atomic_file = @import("../base/atomic_file.zig");
const history = @import("history.zig");
const timed_lock = @import("../base/timed_lock.zig");
const strict = @import("strict.zig");
const sort = @import("../base/sort.zig");

const Allocator = std.mem.Allocator;

/// The variable `path add` persists; its dirs are put on PATH at startup.
pub const user_paths_name = "wsh_user_paths";

pub const Entry = struct {
    name: []const u8,
    value: []const u8,
    exported: bool,
};

/// Where the store lives, or null when neither XDG_CONFIG_HOME nor HOME is set.
/// An interactive shell pins the location when it loads the store, so
/// `universal -x XDG_CONFIG_HOME=...` cannot make later reads, writes, locks
/// and refreshes look at another file.
pub fn storePath(sh: *const Shell, arena: Allocator) ?[]const u8 {
    if (pinned) |path| return path;
    return resolvePath(sh, arena);
}

fn resolvePath(sh: *const Shell, arena: Allocator) ?[]const u8 {
    if (sh.getEnv("XDG_CONFIG_HOME")) |dir| {
        if (dir.len != 0) return std.fmt.allocPrint(arena, "{s}/wsh/universal", .{dir}) catch null;
    }
    const home = sh.getEnv("HOME") orelse return null;
    if (home.len == 0) return null;
    return std.fmt.allocPrint(arena, "{s}/.config/wsh/universal", .{home}) catch null;
}

// --- file format -------------------------------------------------------------

fn escapeInto(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    for (text) |c| switch (c) {
        '\\' => try out.appendSlice(arena, "\\\\"),
        '\n' => try out.appendSlice(arena, "\\n"),
        '\r' => try out.appendSlice(arena, "\\r"),
        else => try out.append(arena, c),
    };
}

fn unescape(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\\') == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 1;
            switch (text[i]) {
                'n' => try out.append(arena, '\n'),
                'r' => try out.append(arena, '\r'),
                else => |c| try out.append(arena, c),
            }
        } else {
            try out.append(arena, text[i]);
        }
    }
    return out.items;
}

fn lessThan(a: Entry, b: Entry) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn indexOf(entries: []const Entry, name: []const u8) ?usize {
    for (entries, 0..) |e, i| if (std.mem.eql(u8, e.name, name)) return i;
    return null;
}

/// Parses the file's text. Malformed lines are skipped, and a name that
/// appears twice keeps its last value.
pub fn parse(arena: Allocator, data: []const u8) Allocator.Error![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or line[0] == '#') continue;
        const first = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
        const second = std.mem.indexOfScalarPos(u8, line, first + 1, '\t') orelse continue;
        if (first != 1 or (line[0] != 'x' and line[0] != '-')) continue;
        const name = line[first + 1 .. second];
        if (!validName(name)) continue;
        const entry: Entry = .{ .name = name, .value = try unescape(arena, line[second + 1 ..]), .exported = line[0] == 'x' };
        if (indexOf(entries.items, name)) |i| {
            entries.items[i] = entry;
        } else {
            try entries.append(arena, entry);
        }
    }
    return entries.items;
}

/// The file's text for `entries`, sorted by name.
pub fn serialize(arena: Allocator, entries: []Entry) Allocator.Error![]const u8 {
    sort.stable(Entry, arena, entries, lessThan);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "# wsh universal variables: FLAG<TAB>NAME<TAB>VALUE. Edit with `universal`.\n");
    for (entries) |e| {
        try out.append(arena, if (e.exported) 'x' else '-');
        try out.append(arena, '\t');
        try out.appendSlice(arena, e.name);
        try out.append(arena, '\t');
        try escapeInto(arena, &out, e.value);
        try out.append(arena, '\n');
    }
    return out.items;
}

/// The largest store `readEntries` reads in full. `writeEntries` refuses to
/// write more, so a store this shell wrote can always be read back.
pub const max_store_bytes: usize = 8 << 20;

pub const ReadError = error{ OutOfMemory, StoreUnreadable };

/// The stored variables; none when the file is missing. A file that exists
/// but cannot be read in full is an error, so a write never replaces a store
/// it could not see.
pub fn readEntries(sh: *const Shell, arena: Allocator) ReadError![]Entry {
    const path = storePath(sh, arena) orelse return &.{};
    const z = try arena.dupeZ(u8, path);
    // A FIFO or device must not stall the prompt: refuse it unread.
    const data = fs.readRegularChecked(arena, z, max_store_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable, error.TooLarge, error.NotRegular => return error.StoreUnreadable,
    };
    return parse(arena, data);
}

/// Writes the whole store. Refuses, leaving the store as it is, when the
/// result would be over `max_store_bytes`.
pub fn writeEntries(sh: *const Shell, arena: Allocator, entries: []Entry) error{ CannotWrite, StoreTooLarge }!void {
    const path = storePath(sh, arena) orelse return error.CannotWrite;
    history.makeParents(arena, path) catch return error.CannotWrite;
    const text = serialize(arena, entries) catch return error.CannotWrite;
    if (text.len > max_store_bytes) return error.StoreTooLarge;
    if (!atomic_file.writeAtomic(arena, path, text)) return error.CannotWrite;
}

// --- shell state -------------------------------------------------------------

/// What the store held when this shell last looked.
const Loaded = struct { value: []u8, exported: bool };
var loaded: std.StringHashMapUnmanaged(Loaded) = .empty;

const Stamp = struct { present: bool = false, ino: u64 = 0, size: u64 = 0, sec: i64 = 0, nsec: u32 = 0 };
var stamp: Stamp = .{};
var have_stamp = false;
/// The shell keeps itself in line with the store (an interactive one). Set
/// before the first read, so a store that could not be read at startup is
/// tried again before a later prompt.
var syncing = false;
var pinned: ?[]u8 = null;

/// Frees the bookkeeping; tests call it, a shell never needs to.
pub fn reset(gpa: Allocator) void {
    var it = loaded.iterator();
    while (it.next()) |kv| {
        gpa.free(kv.key_ptr.*);
        gpa.free(kv.value_ptr.value);
    }
    loaded.deinit(gpa);
    loaded = .empty;
    stamp = .{};
    have_stamp = false;
    syncing = false;
    if (pinned) |path| gpa.free(path);
    pinned = null;
}

fn currentStamp(sh: *const Shell, arena: Allocator) Stamp {
    const path = storePath(sh, arena) orelse return .{};
    const z = arena.dupeZ(u8, path) catch return .{};
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, z.ptr, 0, .{ .MTIME = true, .SIZE = true, .INO = true }, &st);
    if (linux.errno(rc) != .SUCCESS) return .{};
    return .{ .present = true, .ino = st.ino, .size = st.size, .sec = st.mtime.sec, .nsec = st.mtime.nsec };
}

fn applyEntry(sh: *Shell, e: Entry) void {
    if (sh.isReadonly(e.name)) return;
    sh.setVar(e.name, .{ .string = e.value }) catch return;
    if (e.exported) {
        sh.setEnv(e.name, e.value) catch {};
    } else {
        // Also an entry inherited from the parent's environment: the store
        // says this variable is not exported.
        _ = sh.unsetEnv(e.name);
    }
}

fn remember(sh: *Shell, e: Entry) Allocator.Error!void {
    const gpa = sh.gpa;
    const value = try gpa.dupe(u8, e.value);
    errdefer gpa.free(value);
    const gop = try loaded.getOrPut(gpa, e.name);
    if (gop.found_existing) {
        gpa.free(gop.value_ptr.value);
    } else {
        gop.key_ptr.* = gpa.dupe(u8, e.name) catch |err| {
            _ = loaded.remove(e.name);
            return err;
        };
    }
    gop.value_ptr.* = .{ .value = value, .exported = e.exported };
}

fn forget(sh: *Shell, name: []const u8) void {
    if (loaded.fetchRemove(name)) |kv| {
        sh.gpa.free(kv.key);
        sh.gpa.free(kv.value.value);
    }
}

/// Brings the shell in line with the store: new and changed variables are
/// applied, variables erased elsewhere are erased here, and `wsh_user_paths`
/// is put on PATH.
pub fn sync(sh: *Shell) void {
    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    syncing = true;
    if (!have_stamp and pinned == null) {
        if (resolvePath(sh, arena)) |path| pinned = sh.gpa.dupe(u8, path) catch null;
    }
    // Taken first: a write racing with the read below is seen next time.
    const seen = currentStamp(sh, arena);
    const entries = readEntries(sh, arena) catch return;
    stamp = seen;
    have_stamp = true;

    for (entries) |e| {
        const old = loaded.get(e.name);
        if (old) |o| if (o.exported == e.exported and std.mem.eql(u8, o.value, e.value)) continue;
        const old_value = if (old) |o| arena.dupe(u8, o.value) catch "" else "";
        applyEntry(sh, e);
        remember(sh, e) catch continue;
        if (std.mem.eql(u8, e.name, user_paths_name)) applyUserPaths(sh, arena, old_value, e.value);
    }

    var gone: std.ArrayList([]const u8) = .empty;
    var it = loaded.keyIterator();
    while (it.next()) |name| {
        if (indexOf(entries, name.*) == null) gone.append(arena, arena.dupe(u8, name.*) catch continue) catch {};
    }
    for (gone.items) |name| {
        const old_value = if (loaded.get(name)) |o| arena.dupe(u8, o.value) catch "" else "";
        if (!sh.isReadonly(name)) {
            _ = sh.unsetVar(name);
            _ = sh.unsetEnv(name);
        }
        forget(sh, name);
        if (std.mem.eql(u8, name, user_paths_name)) applyUserPaths(sh, arena, old_value, "");
    }
}

/// True when the loaded store keeps `dir` on PATH (`path add`).
pub fn isUserPath(arena: Allocator, dir: []const u8) bool {
    const stored = loaded.get(user_paths_name) orelse return false;
    const dirs = splitList(arena, stored.value) catch return false;
    for (dirs) |d| if (std.mem.eql(u8, d, dir)) return true;
    return false;
}

/// After a write: bring this shell's copy of the store up to date, but only
/// when it already loaded the store (an interactive shell). A script that runs
/// `universal` must not import every other stored variable and
/// `wsh_user_paths` into itself.
pub fn resyncIfLoaded(sh: *Shell) void {
    if (syncing) sync(sh);
}

/// Before a prompt: one `statx`, and a reload only when the store changed.
/// Until a first read succeeds, every prompt tries again.
pub fn refresh(sh: *Shell) void {
    if (!syncing) return;
    if (!have_stamp) return sync(sh);
    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const now = currentStamp(sh, arena_state.allocator());
    if (std.meta.eql(now, stamp)) return;
    sync(sh);
}

pub const StoreError = error{ ReadonlyVariable, CannotWrite, StoreUnreadable, StoreBusy, LockUnavailable, StoreTooLarge, Interrupted };

fn readFailure(err: ReadError) StoreError {
    return switch (err) {
        error.OutOfMemory => error.CannotWrite,
        error.StoreUnreadable => error.StoreUnreadable,
    };
}

// --- lock ----------------------------------------------------------------------

/// The lock file's descriptor and how many holders (nested calls) use it.
/// One descriptor serves nested `acquire` calls, because a second `flock`
/// through another descriptor of this process would block against the first.
var lock_fd: i32 = -1;
var lock_depth: u32 = 0;

/// How long a writer waits for another shell's lock before it asks whether
/// anyone is getting through, so a stuck holder cannot hang this shell. The
/// wait is in the kernel (see `timed_lock.zig`), so the waiter is woken on
/// unlock instead of racing a shell that releases and re-takes the lock in a
/// burst of writes. Even so, with many shells saving at once on a busy disk a
/// waiter can be passed over for longer than this. So when the wait ends and
/// the store file has changed meanwhile (every save replaces it), others are
/// making progress and the wait starts again; it gives up only after a whole
/// wait with the store untouched, or after `lock_cap_ms` in all.
const lock_wait_ms = 8000;
const lock_cap_ms = 60_000;

/// Held while the store is read, changed and written back, so concurrent
/// shells do not lose each other's changes.
pub const Lock = struct {
    pub fn release(_: Lock) void {
        if (lock_depth == 0) return;
        lock_depth -= 1;
        if (lock_depth != 0) return;
        _ = linux.flock(lock_fd, posix.LOCK.UN);
        sys.closeFd(lock_fd);
        lock_fd = -1;
    }
};

/// Why the last `acquire` gave up for a reason other than contention: what
/// it was doing and the errno, for the message.
var lock_failed_at: []const u8 = "";
var lock_failed_errno: linux.E = .SUCCESS;

fn lockFailed(what: []const u8, e: linux.E) error{LockUnavailable} {
    lock_failed_at = what;
    lock_failed_errno = e;
    return error.LockUnavailable;
}

/// Names the cause of the last `LockUnavailable`, such as
/// `cannot open the lock file (ENOTDIR)`. The text is valid until the next
/// `acquire` and is allocated from `arena`.
pub fn lockFailure(arena: Allocator) []const u8 {
    return std.fmt.allocPrint(arena, "cannot {s} ({s})", .{ lock_failed_at, @tagName(lock_failed_errno) }) catch "cannot take the store lock";
}

/// Takes an exclusive `flock` on a lock file beside the store. Never blocks
/// for long: when another shell holds it, it waits in the kernel (see `lock_wait_ms`),
/// then fails with `StoreBusy` so the caller reports an error and writes
/// nothing. Any other failure (the lock file cannot be created, a permission
/// or read-only error, `ENOLCK`) is not contention: it fails at once with
/// `LockUnavailable`, and `lockFailure` says why. With no store location
/// there is nothing to protect, and the lock is a no-op.
pub fn acquire(sh: *const Shell, arena: Allocator) error{ StoreBusy, LockUnavailable, Interrupted }!Lock {
    if (lock_depth > 0) {
        lock_depth += 1;
        return .{};
    }
    const path = storePath(sh, arena) orelse return .{};
    const lock_path = std.fmt.allocPrintSentinel(arena, "{s}.lock", .{path}, 0) catch return lockFailed("allocate the lock path", .NOMEM);
    history.makeParents(arena, lock_path) catch return lockFailed("create the store directory", .NOMEM);
    const rc = linux.openat(linux.AT.FDCWD, lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true }, 0o600);
    const open_err = linux.errno(rc);
    if (open_err != .SUCCESS) return lockFailed("open the lock file", open_err);
    const fd: i32 = @intCast(rc);
    const path_z = arena.dupeZ(u8, path) catch {
        sys.closeFd(fd);
        return lockFailed("allocate the store path", .NOMEM);
    };
    // Ctrl-C ends the wait at once, as it interrupts any other builtin.
    switch (timed_lock.lockWhileProgress(fd, lock_wait_ms, lock_cap_ms, strict.interruptRequested, path_z.ptr)) {
        .acquired => {
            lock_fd = fd;
            lock_depth = 1;
            return .{};
        },
        .timeout => {
            sys.closeFd(fd);
            return error.StoreBusy;
        },
        .interrupted => {
            sys.closeFd(fd);
            return error.Interrupted;
        },
        .failed => |err| {
            sys.closeFd(fd);
            return lockFailed("lock the store", err);
        },
    }
}

/// Sets a stored variable and the shell's copy. `exported` null keeps the
/// variable's present export state. `to_path` false skips the PATH update
/// for `wsh_user_paths`, for `path add` which has already done it.
pub fn set(sh: *Shell, name: []const u8, value: []const u8, exported: ?bool, to_path: bool) StoreError!void {
    if (sh.isReadonly(name)) return error.ReadonlyVariable;
    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lock = try acquire(sh, arena);
    defer lock.release();
    const entries = readEntries(sh, arena) catch |err| return readFailure(err);
    var list: std.ArrayList(Entry) = .fromOwnedSlice(entries);
    var export_now = exported orelse false;
    if (indexOf(list.items, name)) |i| {
        if (exported == null) export_now = list.items[i].exported;
        list.items[i] = .{ .name = name, .value = value, .exported = export_now };
    } else {
        list.append(arena, .{ .name = name, .value = value, .exported = export_now }) catch return error.CannotWrite;
    }
    try writeEntries(sh, arena, list.items);

    const entry: Entry = .{ .name = name, .value = value, .exported = export_now };
    const old = loaded.get(name);
    const old_value = if (old) |o| arena.dupe(u8, o.value) catch "" else "";
    applyEntry(sh, entry);
    remember(sh, entry) catch {};
    if (to_path and std.mem.eql(u8, name, user_paths_name)) applyUserPaths(sh, arena, old_value, value);
    resyncIfLoaded(sh);
}

/// Erases a stored variable and the shell's copy. False when the store has no
/// such variable (the shell's copy is erased anyway).
pub fn erase(sh: *Shell, name: []const u8, to_path: bool) StoreError!bool {
    if (sh.isReadonly(name)) return error.ReadonlyVariable;
    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const lock = try acquire(sh, arena);
    defer lock.release();
    const entries = readEntries(sh, arena) catch |err| return readFailure(err);
    var list: std.ArrayList(Entry) = .empty;
    var found = false;
    for (entries) |e| {
        if (std.mem.eql(u8, e.name, name)) {
            found = true;
        } else list.append(arena, e) catch return error.CannotWrite;
    }
    if (found) try writeEntries(sh, arena, list.items);
    const old_value = if (loaded.get(name)) |o| arena.dupe(u8, o.value) catch "" else "";
    _ = sh.unsetVar(name);
    _ = sh.unsetEnv(name);
    forget(sh, name);
    if (to_path and std.mem.eql(u8, name, user_paths_name)) applyUserPaths(sh, arena, old_value, "");
    resyncIfLoaded(sh);
    return found;
}

// --- PATH --------------------------------------------------------------------

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

/// Splits a colon list, dropping empty parts.
pub fn splitList(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, ':');
    while (it.next()) |part| if (part.len != 0) try out.append(arena, part);
    return out.items;
}

/// Splits a PATH value, keeping empty parts (they mean the working directory).
pub fn splitPath(arena: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (text.len == 0) return out.items;
    var it = std.mem.splitScalar(u8, text, ':');
    while (it.next()) |part| try out.append(arena, part);
    return out.items;
}

pub fn joinList(arena: Allocator, parts: []const []const u8) Allocator.Error![]const u8 {
    return std.mem.join(arena, ":", parts);
}

/// Puts the dirs of `new` first on PATH unless PATH has them, and takes the
/// dirs of `old` that `new` dropped off it, as fish does for fish_user_paths.
pub fn applyUserPaths(sh: *Shell, arena: Allocator, old: []const u8, new: []const u8) void {
    const old_dirs = splitList(arena, old) catch return;
    const new_dirs = splitList(arena, new) catch return;
    const current = splitPath(arena, sh.pathEnv()) catch return;
    var result: std.ArrayList([]const u8) = .empty;
    for (new_dirs) |d| {
        if (contains(result.items, d) or contains(current, d)) continue;
        result.append(arena, d) catch return;
    }
    for (current) |d| {
        if (contains(old_dirs, d) and !contains(new_dirs, d)) continue;
        result.append(arena, d) catch return;
    }
    const joined = joinList(arena, result.items) catch return;
    if (std.mem.eql(u8, joined, sh.pathEnv())) return;
    sh.setEnv("PATH", joined) catch {};
}

// --- tests -------------------------------------------------------------------

const testing = std.testing;

test "the file format round-trips awkward values" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var entries = [_]Entry{
        .{ .name = "b", .value = "two\nlines\\and\ttab\r", .exported = true },
        .{ .name = "a", .value = "", .exported = false },
    };
    const text = try serialize(arena, &entries);
    try testing.expectEqualStrings("# wsh universal variables: FLAG<TAB>NAME<TAB>VALUE. Edit with `universal`.\n-\ta\t\nx\tb\ttwo\\nlines\\\\and\ttab\\r\n", text);
    const back = try parse(arena, text);
    try testing.expectEqual(@as(usize, 2), back.len);
    try testing.expectEqualStrings("a", back[0].name);
    try testing.expect(!back[0].exported);
    try testing.expectEqualStrings("two\nlines\\and\ttab\r", back[1].value);
    try testing.expect(back[1].exported);
}

test "parse skips comments and malformed lines, last duplicate wins" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const back = try parse(arena, "# c\nnonsense\n?\tA\t1\nx\t1bad\t1\nx\tA\t1\n-\tA\t2\n");
    try testing.expectEqual(@as(usize, 1), back.len);
    try testing.expectEqualStrings("2", back[0].value);
    try testing.expect(!back[0].exported);
}

test "user paths go first, are not duplicated and are taken off when dropped" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try sh.setEnv("PATH", "/usr/bin:/bin");
    applyUserPaths(&sh, arena, "", "/a:/usr/bin:/b");
    try testing.expectEqualStrings("/a:/b:/usr/bin:/bin", sh.getEnv("PATH").?);
    applyUserPaths(&sh, arena, "/a:/usr/bin:/b", "/b:/c");
    try testing.expectEqualStrings("/c:/b:/bin", sh.getEnv("PATH").?);
}

fn testHome(buf: []u8) ![:0]const u8 {
    const dir = try std.fmt.bufPrintZ(buf, "/tmp/wsh-universal-test-{d}", .{linux.getpid()});
    _ = linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o700);
    return dir;
}

fn cleanHome(dir: [:0]const u8) void {
    var buf: [256]u8 = undefined;
    const file = std.fmt.bufPrintZ(&buf, "{s}/wsh/universal", .{dir}) catch return;
    _ = linux.unlinkat(linux.AT.FDCWD, file.ptr, 0);
    const sub = std.fmt.bufPrintZ(&buf, "{s}/wsh", .{dir}) catch return;
    _ = linux.unlinkat(linux.AT.FDCWD, sub.ptr, linux.AT.REMOVEDIR);
    _ = linux.unlinkat(linux.AT.FDCWD, dir.ptr, linux.AT.REMOVEDIR);
}

test "set, reload from another shell, refresh and erase" {
    var home_buf: [128]u8 = undefined;
    const home = try testHome(&home_buf);
    defer cleanHome(home);
    defer reset(testing.allocator);

    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.setEnv("XDG_CONFIG_HOME", home);

    try set(&sh, "GREETING", "hi there", true, true);
    try testing.expectEqualStrings("hi there", sh.getVar("GREETING").?.string);
    try testing.expectEqualStrings("hi there", sh.getEnv("GREETING").?);
    // Without a flag the export state stays.
    try set(&sh, "GREETING", "again", null, true);
    try testing.expectEqualStrings("again", sh.getEnv("GREETING").?);
    try set(&sh, "QUIET", "q", false, true);
    try testing.expect(sh.getEnv("QUIET") == null);

    // A second shell loads what the first stored.
    var other = try Shell.initBare(testing.allocator);
    defer other.deinit();
    try other.setEnv("XDG_CONFIG_HOME", home);
    const first_stamp = stamp;
    const saved = loaded;
    loaded = .empty;
    have_stamp = false;
    sync(&other);
    try testing.expectEqualStrings("again", other.getEnv("GREETING").?);
    try testing.expectEqualStrings("q", other.getVar("QUIET").?.string);
    reset(testing.allocator);
    loaded = saved;
    stamp = first_stamp;
    have_stamp = true;

    // The first shell erases; a refresh of the second would remove it, and
    // the file no longer lists it.
    try testing.expect(try erase(&sh, "GREETING", true));
    try testing.expect(sh.getVar("GREETING") == null);
    try testing.expect(sh.getEnv("GREETING") == null);
    try testing.expect(!(try erase(&sh, "GREETING", true)));
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const left = try readEntries(&sh, arena_state.allocator());
    try testing.expectEqual(@as(usize, 1), left.len);
    try testing.expectEqualStrings("QUIET", left[0].name);
}

test "the store location stays where the shell first found it" {
    var home_buf: [128]u8 = undefined;
    const home = try testHome(&home_buf);
    defer cleanHome(home);
    defer reset(testing.allocator);

    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.setEnv("XDG_CONFIG_HOME", home);
    sync(&sh); // an interactive shell loads the store at startup
    try set(&sh, "KEPT", "1", false, true);
    // Moving XDG_CONFIG_HOME afterwards must not read as "everything erased".
    try set(&sh, "XDG_CONFIG_HOME", "/nonexistent-wsh-dir", true, true);
    try testing.expectEqualStrings("/nonexistent-wsh-dir", sh.getVar("XDG_CONFIG_HOME").?.string);
    try testing.expectEqualStrings("1", sh.getVar("KEPT").?.string);
    try testing.expect(sh.getEnv("XDG_CONFIG_HOME") != null);
}

test "a store unreadable at startup is loaded by a later refresh" {
    var home_buf: [128]u8 = undefined;
    const home = try testHome(&home_buf);
    defer cleanHome(home);
    defer reset(testing.allocator);

    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.setEnv("XDG_CONFIG_HOME", home);
    var dir_buf: [256]u8 = undefined;
    const dir = try std.fmt.bufPrintZ(&dir_buf, "{s}/wsh", .{home});
    _ = linux.mkdir(dir.ptr, 0o700);
    var buf: [256]u8 = undefined;
    const store = try std.fmt.bufPrintZ(&buf, "{s}/wsh/universal", .{home});
    // A directory in the store's place cannot be read.
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.mkdir(store.ptr, 0o700)));
    sync(&sh);
    try testing.expect(!have_stamp);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.rmdir(store.ptr)));
    // Another shell writes the store; this one picks it up before a prompt.
    var entries = [_]Entry{.{ .name = "LATER", .value = "yes", .exported = false }};
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    try writeEntries(&sh, arena_state.allocator(), &entries);
    try testing.expect(sh.getVar("LATER") == null);
    refresh(&sh);
    try testing.expect(have_stamp);
    try testing.expectEqualStrings("yes", sh.getVar("LATER").?.string);
}

test "an inherited exported variable is unexported by a non-exported store entry" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.setEnv("PLAIN", "old");
    applyEntry(&sh, .{ .name = "PLAIN", .value = "new", .exported = false });
    try testing.expect(sh.getEnv("PLAIN") == null);
    try testing.expectEqualStrings("new", sh.getVar("PLAIN").?.string);
}

test "PATH editing keeps empty components" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const parts = try splitPath(arena, ":/usr/bin:");
    try testing.expectEqual(@as(usize, 3), parts.len);
    try testing.expectEqualStrings(":/usr/bin:", try joinList(arena, parts));
    try testing.expectEqual(@as(usize, 0), (try splitPath(arena, "")).len);
}

//! Reads and writes history files, under a lock, so that shells can share one.

const std = @import("std");
const linux = @import("../../base/os.zig").linux;
const fs = @import("../../base/fs.zig");
const sys = @import("../../base/sys.zig");
const atomic_file = @import("../../base/atomic_file.zig");
const timed_lock = @import("../../base/timed_lock.zig");
const format_mod = @import("format.zig");

const header = format_mod.header;
const header_v4 = format_mod.header_v4;
const header_v2 = format_mod.header_v2;
const writeEntryLine = format_mod.writeEntryLine;
const splitEntry = format_mod.splitEntry;
const v4LineAsV3 = format_mod.v4LineAsV3;
const entryText = format_mod.entryText;
const Lines = format_mod.Lines;
const formatOf = format_mod.formatOf;

pub const Error = std.mem.Allocator.Error || error{HistoryFileUnwritable};

pub fn fileLines(allocator: std.mem.Allocator, data: []const u8) !Lines {
    var lines = Lines{ .format = formatOf(data) };
    errdefer lines.deinit(allocator);
    // v3, v4: entry index by tag, to pair status lines with their entries.
    var tags: std.StringHashMapUnmanaged(usize) = .empty;
    defer tags.deinit(allocator);
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        switch (lines.format) {
            .plain => {},
            // Shells racing to create the file can each write a header.
            .v2 => if (std.mem.eql(u8, line, header_v2)) continue,
            .v3, .v4 => {
                if (std.mem.eql(u8, line, if (lines.format == .v4) header_v4 else header)) continue;
                if (line[0] == '=') {
                    const tab = std.mem.indexOfScalar(u8, line, '\t') orelse continue;
                    const tag = line[1..tab];
                    // A branch side line pairs with its entry by tag, as a
                    // status line does; a v4 file has none.
                    if (tag.len != 0 and tag[0] == '@') {
                        if (lines.format == .v3) if (tags.get(tag[1..])) |index| {
                            lines.branch.items[index] = line[tab + 1 ..];
                        };
                        continue;
                    }
                    // An untagged status line belongs to the entry just before it.
                    const target: ?usize = if (tag.len == 0)
                        (if (lines.list.items.len == 0) null else lines.list.items.len - 1)
                    else
                        tags.get(tag);
                    // A status whose entry was trimmed away is dropped.
                    if (target) |index| lines.status.items[index] = line;
                    continue;
                }
                const fields = splitEntry(line, lines.format);
                if (fields.tag.len != 0) try tags.put(allocator, fields.tag, lines.list.items.len);
                try lines.status.append(allocator, null);
                try lines.branch.append(allocator, fields.branch);
            },
        }
        try lines.list.append(allocator, line);
    }
    return lines;
}

/// The whole file, or null when it does not exist or cannot be read.
pub fn readFile(allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
    const z = try allocator.dupeZ(u8, path);
    defer allocator.free(z);
    return fs.readFileAlloc(allocator, z, std.math.maxInt(usize));
}

/// Creates the directories leading to `path`, private to the user as the XDG
/// base directory specification asks.
pub fn makeParents(allocator: std.mem.Allocator, path: []const u8) !void {
    const parent = std.fs.path.dirname(path) orelse return;
    const z = try allocator.dupeZ(u8, parent);
    defer allocator.free(z);
    if (fs.isDir(z)) return;
    // The deepest directory first: nearly always only the last one is
    // missing. Walk up only while a parent is missing (ENOENT), then back down.
    var end: usize = z.len;
    while (linux.errno(linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o700)) == .NOENT) {
        end = std.mem.lastIndexOfScalar(u8, z[0..end], '/') orelse break;
        if (end == 0) break;
        z[end] = 0;
    }
    while (end < z.len) {
        z[end] = '/';
        // The next cut is the next byte zeroed on the way up.
        end = std.mem.indexOfScalarPos(u8, z, end + 1, 0) orelse z.len;
        _ = linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o700);
    }
}

pub fn openHistory(z: [:0]const u8, flags: linux.O) ?i32 {
    const rc = linux.openat(linux.AT.FDCWD, z.ptr, flags, 0o600);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

/// Appends already formatted v3 lines with one `O_APPEND` write, upgrading
/// an older file first so formats never mix.
pub fn appendRaw(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) Error!void {
    if (bytes.len == 0) return;
    const z = try allocator.dupeZ(u8, path);
    defer allocator.free(z);
    // Under the lock, the format check and an upgrade's read and replace
    // cannot interleave with another shell's append.
    const lock = lockFor(allocator, path);
    defer unlock(lock);

    var converted = false;
    while (true) {
        const fd = openHistory(z, .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true, .CLOEXEC = true }) orelse
            return error.HistoryFileUnwritable;
        defer _ = linux.close(fd);

        const end = linux.lseek(fd, 0, linux.SEEK.END);
        if (linux.errno(end) != .SUCCESS) return error.HistoryFileUnwritable;
        var start: [header.len + 1]u8 = undefined;
        const empty = end == 0;
        if (!empty) {
            const got = linux.pread(fd, &start, start.len, 0);
            if (linux.errno(got) != .SUCCESS) return error.HistoryFileUnwritable;
            if (formatOf(start[0..got]) != .v3) {
                if (converted) return error.HistoryFileUnwritable;
                try upgrade(allocator, path);
                converted = true;
                continue;
            }
        }

        if (empty) {
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(allocator);
            try out.appendSlice(allocator, header ++ "\n");
            try out.appendSlice(allocator, bytes);
            if (sys.writeAll(fd, out.items) != .ok) return error.HistoryFileUnwritable;
        } else if (sys.writeAll(fd, bytes) != .ok) return error.HistoryFileUnwritable;
        return;
    }
}

/// Appends plain entries, without metadata, to a history file.
pub fn appendEntries(allocator: std.mem.Allocator, path: []const u8, entries: []const []const u8) Error!void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (entries) |entry| try writeEntryLine(allocator, &out, entry, .{});
    try appendRaw(allocator, path, out.items);
}

/// Rewrites a v4, v2 or plain file as v3. The caller holds the lock.
fn upgrade(allocator: std.mem.Allocator, path: []const u8) Error!void {
    const data = (readFile(allocator, path) catch return error.HistoryFileUnwritable) orelse return;
    defer allocator.free(data);
    var lines = try fileLines(allocator, data);
    defer lines.deinit(allocator);
    try rewriteLines(allocator, path, &lines, 0, null);
}

/// Drops the newest occurrence of each of `texts` from the history file,
/// with its status line, and returns how many entries the file keeps.
pub fn forgetInFile(allocator: std.mem.Allocator, path: []const u8, texts: []const []const u8) Error!usize {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lock = lockFor(allocator, path);
    defer unlock(lock);
    const data = (readFile(arena, path) catch return error.HistoryFileUnwritable) orelse return 0;
    var lines = try fileLines(arena, data);
    const total = lines.list.items.len;
    var decoded = try arena.alloc([]const u8, total);
    for (0..total) |index| decoded[index] = try entryText(arena, &lines, index);
    const dropped = try arena.alloc(bool, total);
    @memset(dropped, false);
    var kept = total;
    for (texts) |text| {
        var i = total;
        while (i > 0) {
            i -= 1;
            if (dropped[i] or !std.mem.eql(u8, decoded[i], text)) continue;
            dropped[i] = true;
            kept -= 1;
            break;
        }
    }
    if (kept != total) try rewriteLines(allocator, path, &lines, 0, dropped);
    return kept;
}

/// Replaces the history file with `entries` (plain, unencoded text).
pub fn writeEntries(allocator: std.mem.Allocator, path: []const u8, entries: []const []const u8) Error!void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, header ++ "\n");
    for (entries) |entry| try writeEntryLine(allocator, &out, entry, .{});
    const lock = lockFor(allocator, path);
    defer unlock(lock);
    try replaceFile(allocator, path, out.items);
}

/// Replaces the file with the entries of `lines` from `start` on, minus any
/// marked in `dropped`, as v3. v3 and v4 lines keep their metadata, branch and
/// status lines.
pub fn rewriteLines(allocator: std.mem.Allocator, path: []const u8, lines: *const Lines, start: usize, dropped: ?[]const bool) Error!void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, header ++ "\n");
    for (start..lines.list.items.len) |index| {
        if (dropped) |marks| if (marks[index]) continue;
        if (lines.format.hasMeta()) {
            const line = lines.list.items[index];
            if (lines.format == .v4) {
                try v4LineAsV3(allocator, &out, line);
            } else try out.appendSlice(allocator, line);
            try out.append(allocator, '\n');
            const tag = splitEntry(line, lines.format).tag;
            if (tag.len != 0 and lines.branch.items[index].len != 0) {
                try out.print(allocator, "=@{s}\t{s}\n", .{ tag, lines.branch.items[index] });
            }
            if (lines.status.items[index]) |status| {
                try out.appendSlice(allocator, status);
                try out.append(allocator, '\n');
            }
        } else {
            const text = try entryText(allocator, lines, index);
            defer allocator.free(text);
            try writeEntryLine(allocator, &out, text, .{});
        }
    }
    try replaceFile(allocator, path, out.items);
}

/// Takes an exclusive `flock` on the directory holding the history file at
/// `path`, so shells change the file one at a time: appends, upgrades and
/// rewrites all go through it, and a rewrite cannot drop an entry another
/// shell appended after the rewrite read the file. The directory is locked
/// rather than the file, which a rewrite replaces, or a lock file, which
/// would litter the directory. Null when it cannot be locked; the caller
/// goes on unlocked, as before.
pub fn lockFor(allocator: std.mem.Allocator, path: []const u8) ?i32 {
    return lockForMode(allocator, path);
}

/// `lockFor` that waits for at most `wait_ms` and then gives up rather than
/// wait for a shell that holds the lock (a stopped one would freeze
/// editing). The wait is woken on unlock (see `timed_lock.zig`), so a shell
/// writing in a burst cannot starve it.
pub fn lockForNb(allocator: std.mem.Allocator, path: []const u8, wait_ms: u64) ?i32 {
    const dir = std.fs.path.dirname(path) orelse ".";
    const z = allocator.dupeZ(u8, dir) catch return null;
    defer allocator.free(z);
    const rc = linux.openat(linux.AT.FDCWD, z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    switch (timed_lock.lockExclusive(fd, wait_ms, null)) {
        .acquired => return fd,
        else => {
            _ = linux.close(fd);
            return null;
        },
    }
}

fn lockForMode(allocator: std.mem.Allocator, path: []const u8) ?i32 {
    const dir = std.fs.path.dirname(path) orelse ".";
    const z = allocator.dupeZ(u8, dir) catch return null;
    defer allocator.free(z);
    const rc = linux.openat(linux.AT.FDCWD, z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: i32 = @intCast(rc);
    while (true) switch (linux.errno(linux.flock(fd, std.posix.LOCK.EX))) {
        .SUCCESS => return fd,
        .INTR => continue,
        else => {
            _ = linux.close(fd);
            return null;
        },
    };
}

pub fn unlock(lock: ?i32) void {
    if (lock) |fd| _ = linux.close(fd);
}

/// Replaces the file through a temporary file and `rename`, so readers and a
/// crash only ever see the old or the new history.
pub fn replaceFile(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) Error!void {
    // `writeAtomic` names the temporary file randomly and creates it with
    // O_EXCL | O_NOFOLLOW, so a planted file or symlink is never written through.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    if (!atomic_file.writeAtomic(arena.allocator(), path, bytes)) return error.HistoryFileUnwritable;
}

test "makeParents creates the missing directories, deepest first" {
    var buf: [160]u8 = undefined;
    const top = try std.fmt.bufPrintZ(&buf, "zig-cache-parents-{d}", .{sys.getpid()});
    var deep: [200]u8 = undefined;
    const file = try std.fmt.bufPrint(&deep, "{s}/a/b/c/file", .{top});
    try makeParents(std.testing.allocator, file);
    defer for ([_][]const u8{ "a/b/c", "a/b", "a", "" }) |sub| {
        var p: [220]u8 = undefined;
        const z = std.fmt.bufPrintZ(&p, "{s}/{s}", .{ top, sub }) catch continue;
        _ = linux.unlinkat(linux.AT.FDCWD, z.ptr, linux.AT.REMOVEDIR);
    };
    var dir: [200]u8 = undefined;
    const leaf = try std.fmt.bufPrintZ(&dir, "{s}/a/b/c", .{top});
    try std.testing.expect(fs.isDir(leaf));
    // A second call, with everything there, changes nothing.
    try makeParents(std.testing.allocator, file);
}

//! Which suggestions were taken or refused, kept in a file beside the history.

const std = @import("std");
const linux = @import("../../base/os.zig").linux;
const fs = @import("../../base/fs.zig");
const sys = @import("../../base/sys.zig");
const atomic_file = @import("../../base/atomic_file.zig");
const history = @import("../history.zig");
const format_mod = @import("format.zig");
const store = @import("store.zig");
const fixtures = @import("fixture.zig");
const rank = @import("rank.zig");

const History = history.History;
const fingerprint = format_mod.fingerprint;
const Error = store.Error;
const readFile = store.readFile;
const makeParents = store.makeParents;
const openHistory = store.openHistory;
const lockFor = store.lockFor;
const lockForNb = store.lockForNb;
const unlock = store.unlock;
const TestDir = fixtures.TestDir;
const testMillis = fixtures.testMillis;
const weights = rank.weights;
const nowSeconds = rank.nowSeconds;

/// One `noteAccepted` / `noteRejected` tally, by the prefix the suggestion was
/// shown for and the command it was about. Fingerprints, so a collision only
/// nudges the wrong command.
pub const Feedback = struct {
    prefix: u32 = 0,
    text: u32 = 0,
    net: i32 = 0,
    time: i64 = 0,
};

/// Feedback records kept in memory; the oldest is dropped past this.
pub const feedback_slots = 64;

/// The user took the suggestion for entry `index` while the prefix it was
/// shown for was being typed: that command gains score there.
pub fn noteAccepted(self: *History, index: usize) void {
    self.noteFeedback(index, 1);
}

/// The user ran something else instead of the suggestion for entry
/// `index`: that command loses score for the prefix it was shown for.
pub fn noteRejected(self: *History, index: usize) void {
    self.noteFeedback(index, -1);
}

pub fn noteFeedback(self: *History, index: usize, delta: i32) void {
    if (self.prefix_fp == 0 or index >= self.entries.items.len) return;
    const text = fingerprint(self.entries.items[index]);
    const stamp = nowSeconds();
    const f = self.feedbackFor(self.prefix_fp, text, stamp);
    f.net += delta;
    f.time = stamp;
    self.appendFeedback(self.prefix_fp, text, delta, stamp);
}

/// Points the net accepts of command `text` are worth for `prefix`.
pub fn feedbackPoints(self: *const History, prefix: u32, text: u32) i32 {
    for (self.feedback[0..self.feedback_len]) |f| {
        if (f.prefix != prefix or f.text != text) continue;
        const points = f.net * weights.feedback;
        return @min(@max(points, -weights.feedback_max), weights.feedback_max);
    }
    return 0;
}

/// The record for `prefix` and `text`, made when there is none, dropping
/// the oldest record once the table is full.
pub fn feedbackFor(self: *History, prefix: u32, text: u32, stamp: i64) *Feedback {
    return tableFor(&self.feedback, &self.feedback_len, prefix, text, stamp);
}

/// Reads the feedback sidecar at `path` and rewrites it with one line per
/// record, so it stays small. A missing file is no feedback. The shell
/// owns `path`. Only the last `feedback_read_max` bytes are read.
pub fn loadFeedback(self: *History, allocator: std.mem.Allocator, path: []const u8) !void {
    self.feedback_path = path;
    if (path.len == 0) return;
    // The shell's own directory; a sidecar nobody can read is no feedback.
    makeParents(allocator, path) catch return;
    // Read and rewrite under one lock, so a note another shell appends in
    // between is not lost to the replace. Feedback is optional: when the
    // lock is not free the sidecar is read as it is and never rewritten,
    // so a shell holding the lock (a stopped one, say) never stalls startup.
    const lock = lockForNb(allocator, path, feedback_load_wait_ms);
    defer unlock(lock);
    const data = (try readTail(allocator, path, feedback_read_max)) orelse return;
    defer allocator.free(data);
    const lines = foldFeedback(data, &self.feedback, &self.feedback_len);
    if (lock != null and lines > self.feedback_len) self.saveFeedback(allocator) catch {};
}

/// Appends one delta to the sidecar, for the next session. Once the file
/// outgrows `feedback_compact_bytes` it is folded to one line per record.
pub fn appendFeedback(self: *History, prefix: u32, text: u32, delta: i32, stamp: i64) void {
    if (self.feedback_path.len == 0) return;
    var line_buf: [96]u8 = undefined;
    const line = std.fmt.bufPrint(&line_buf, "+{d}\t{d}\t{x}\t{x}\n", .{ stamp, delta, prefix, text }) catch return;
    var path_buf: [512]u8 = undefined;
    if (self.feedback_path.len + 1 > path_buf.len) return;
    @memcpy(path_buf[0..self.feedback_path.len], self.feedback_path);
    path_buf[self.feedback_path.len] = 0;
    const z: [:0]const u8 = path_buf[0..self.feedback_path.len :0];
    // Appends and compaction take the directory lock, so a compaction
    // never replaces the file under a note appended after it read it.
    var lock_mem: [1024]u8 = undefined;
    var lock_alloc = std.heap.FixedBufferAllocator.init(&lock_mem);
    // The note is optional: wait only briefly for the lock. Without it the
    // note stays in memory only, so an append never races a compaction
    // another shell is renaming into place.
    const lock = lockForNb(lock_alloc.allocator(), self.feedback_path, feedback_note_wait_ms) orelse return;
    defer unlock(lock);
    const fd = openHistory(z, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }) orelse return;
    defer _ = linux.close(fd);
    _ = sys.writeAll(fd, line);
    const size = linux.lseek(fd, 0, linux.SEEK.END);
    if (linux.errno(size) == .SUCCESS and size > feedback_compact_bytes) self.compactFeedback();
}

/// Folds the sidecar to one line per record. The caller holds the lock.
pub fn compactFeedback(self: *History) void {
    const allocator = std.heap.page_allocator;
    const data = (readTail(allocator, self.feedback_path, feedback_read_max) catch return) orelse return;
    defer allocator.free(data);
    var table: [feedback_slots]Feedback = [_]Feedback{.{}} ** feedback_slots;
    var len: usize = 0;
    _ = foldFeedback(data, &table, &len);
    writeFeedbackTable(allocator, self.feedback_path, table[0..len]) catch {};
}

/// Replaces the sidecar with one line per record; their `net` holds the
/// sum of the deltas the file had, so nothing is lost.
pub fn saveFeedback(self: *History, allocator: std.mem.Allocator) Error!void {
    if (self.feedback_path.len == 0) return;
    try writeFeedbackTable(allocator, self.feedback_path, self.feedback[0..self.feedback_len]);
}

/// The sidecar is read from its tail, at most this many bytes.
const feedback_read_max = 1024 * 1024;
/// A sidecar past this size is compacted by the next append (about 256 lines,
/// four times the table).
const feedback_compact_bytes = 8 * 1024;

/// The record for `prefix` and `text` in a table of `feedback_slots`, made
/// when there is none, dropping the oldest once it is full.
fn tableFor(table: *[feedback_slots]Feedback, len: *usize, prefix: u32, text: u32, stamp: i64) *Feedback {
    for (table[0..len.*]) |*f| {
        if (f.prefix == prefix and f.text == text) return f;
    }
    var slot = len.*;
    if (slot == feedback_slots) {
        slot = 0;
        for (table, 0..) |f, at| {
            if (f.time < table[slot].time) slot = at;
        }
    } else {
        len.* += 1;
    }
    table[slot] = .{ .prefix = prefix, .text = text, .time = stamp };
    return &table[slot];
}

/// Adds every line of the sidecar text `data` to `table`. Returns the number
/// of lines that parsed.
fn foldFeedback(data: []const u8, table: *[feedback_slots]Feedback, len: *usize) usize {
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, data, '\n');
    while (it.next()) |line| {
        const read = parseFeedback(line) orelse continue;
        lines += 1;
        const f = tableFor(table, len, read.prefix, read.text, read.time);
        f.net += read.net;
        f.time = @max(f.time, read.time);
    }
    return lines;
}

fn writeFeedbackTable(allocator: std.mem.Allocator, path: []const u8, records: []const Feedback) Error!void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(allocator);
    for (records) |f| {
        try out.print(allocator, "+{d}\t{d}\t{x}\t{x}\n", .{ f.time, f.net, f.prefix, f.text });
    }
    // Atomic but not synced: losing the notes to a power cut costs nothing,
    // and an `fsync` here would hold up the first prompt.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    if (!atomic_file.publishUnsynced(arena.allocator(), path, out.items)) return error.HistoryFileUnwritable;
}

/// The last `max` bytes of the file, starting at a line boundary. Null when
/// the file is missing.
fn readTail(allocator: std.mem.Allocator, path: []const u8, max: usize) !?[]u8 {
    const z = try allocator.dupeZ(u8, path);
    defer allocator.free(z);
    const fd = openHistory(z, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }) orelse return null;
    defer _ = linux.close(fd);
    const end = linux.lseek(fd, 0, linux.SEEK.END);
    if (linux.errno(end) != .SUCCESS) return null;
    const start: usize = if (end > max) end - max else 0;
    _ = linux.lseek(fd, @intCast(start), linux.SEEK.SET);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var buf: [8192]u8 = undefined;
    while (out.items.len < max) {
        const n = sys.readSome(fd, &buf) orelse break;
        if (n == 0) break;
        try out.appendSlice(allocator, buf[0..n]);
    }
    if (start == 0) return try out.toOwnedSlice(allocator);
    // The cut usually lands inside a line; drop that partial line.
    const skip = if (std.mem.indexOfScalar(u8, out.items, '\n')) |nl| nl + 1 else out.items.len;
    const tail = try allocator.dupe(u8, out.items[skip..]);
    out.deinit(allocator);
    return tail;
}

/// One `+TIME<TAB>NET<TAB>PREFIX<TAB>TEXT` line of the feedback file.
fn parseFeedback(line: []const u8) ?Feedback {
    if (line.len == 0 or line[0] != '+') return null;
    var fields = std.mem.splitScalar(u8, line[1..], '\t');
    const time = std.fmt.parseInt(i64, fields.next() orelse return null, 10) catch return null;
    const net = std.fmt.parseInt(i32, fields.next() orelse return null, 10) catch return null;
    const prefix = std.fmt.parseInt(u32, fields.next() orelse return null, 16) catch return null;
    const text = std.fmt.parseInt(u32, fields.next() orelse return null, 16) catch return null;
    return .{ .prefix = prefix, .text = text, .net = net, .time = time };
}

/// How long the feedback writers wait for the directory lock. A note is
/// written while a suggestion is accepted, on the keystroke path, so it
/// waits only a few milliseconds and is otherwise kept in memory; the
/// startup load can afford longer, and without the lock it only skips the
/// sidecar's rewrite.
const feedback_note_wait_ms = 4;
const feedback_load_wait_ms = 250;

test "feedback moves a suggestion down and back up for its prefix" {
    const a = std.testing.allocator;
    var h = History{};
    defer h.deinit(a);
    _ = try h.recordEntered(a, "make test", .{}, "/w");
    _ = try h.recordEntered(a, "make tidy", .{}, "/w");

    // Nothing but recency separates them, so the newer one wins.
    const tidy = h.suggest("make t", "/w", .context).?;
    try std.testing.expectEqualStrings("make tidy", h.get(tidy));

    // Turned down while that prefix was typed, it drops below `make test`.
    h.noteRejected(tidy);
    try std.testing.expectEqualStrings("make test", h.get(h.suggest("make t", "/w", .context).?));

    // Taken once and again, it takes the place back, and the record stops
    // growing there so enthusiasm cannot own the ranking.
    h.noteAccepted(tidy);
    try std.testing.expectEqualStrings("make tidy", h.get(h.suggest("make t", "/w", .context).?));
    h.noteAccepted(tidy);
    h.noteAccepted(tidy);
    const tidy_fp = fingerprint("make tidy");
    try std.testing.expectEqual(weights.feedback_max, h.feedbackPoints(h.prefix_fp, tidy_fp));

    // Rejected as often as it was taken, it is demoted as far as it goes.
    h.noteRejected(tidy);
    h.noteRejected(tidy);
    h.noteRejected(tidy);
    h.noteRejected(tidy);
    try std.testing.expectEqual(-weights.feedback_max, h.feedbackPoints(h.prefix_fp, tidy_fp));
    try std.testing.expectEqualStrings("make test", h.get(h.suggest("make t", "/w", .context).?));

    // Another prefix is another opinion: feedback for what was typed here
    // says nothing about the same command elsewhere.
    try std.testing.expectEqual(@as(i32, 0), h.feedbackPoints(fingerprint("make "), tidy_fp));
}

test "feedback outlives the session in a compacted sidecar" {
    const a = std.testing.allocator;
    var t = TestDir{};
    try t.init("feedback");
    defer t.deinit(&.{"history.feedback"});
    const path = try a.dupe(u8, try t.file("history.feedback"));
    defer a.free(path);

    var first = History{};
    defer first.deinit(a);
    // No sidecar yet: nothing to read, and nothing to fail on.
    try first.loadFeedback(a, path);
    _ = try first.recordEntered(a, "make test", .{}, "/w");
    _ = try first.recordEntered(a, "make tidy", .{}, "/w");
    const tidy = first.suggest("make t", "/w", .context).?;
    try std.testing.expectEqualStrings("make tidy", first.get(tidy));
    first.noteRejected(tidy);
    first.noteRejected(tidy);

    const appended = (try readFile(a, path)).?;
    defer a.free(appended);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, appended, "\n"));

    // The next session folds both lines into one record and rewrites the file.
    var second = History{};
    defer second.deinit(a);
    try second.loadFeedback(a, path);
    try std.testing.expectEqual(@as(usize, 1), second.feedback_len);
    try std.testing.expectEqual(@as(i32, -2), second.feedback[0].net);
    const compacted = (try readFile(a, path)).?;
    defer a.free(compacted);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, compacted, "\n"));

    // And the same entries rank the rejected command down for it.
    _ = try second.recordEntered(a, "make test", .{}, "/w");
    _ = try second.recordEntered(a, "make tidy", .{}, "/w");
    try std.testing.expectEqualStrings("make test", second.get(second.suggest("make t", "/w", .context).?));
}

test "an older history file and no sidecar still rank" {
    const a = std.testing.allocator;
    var t = TestDir{};
    try t.init("oldformat");
    defer t.deinit(&.{ "history", "feedback" });
    const path = try a.dupe(u8, try t.file("history"));
    defer a.free(path);
    const sidecar = try a.dupe(u8, try t.file("feedback"));
    defer a.free(sidecar);
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);

    // The plain format: one raw line per entry, no metadata and no branch.
    try std.testing.expect(fs.writeFile(path_z, "make test\nmake tidy\nmake test\n"));
    var h = History{};
    defer h.deinit(a);
    try h.load(a, path);
    try std.testing.expectEqual(@as(usize, 3), h.count());
    try h.loadFeedback(a, sidecar);
    try std.testing.expectEqual(@as(usize, 0), h.feedback_len);

    // What the plain format has is recency and frequency, and the command
    // entered twice wins on those.
    try std.testing.expectEqualStrings("make test", h.get(h.suggest("make t", "/w", .context).?));
    // A refused suggestion still writes a sidecar for the next session.
    h.noteRejected(h.suggest("make t", "/w", .context).?);
    const written = (try readFile(a, sidecar)).?;
    defer a.free(written);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, written, "\n"));
}

test "the feedback sidecar stays bounded however many notes are made" {
    const a = std.testing.allocator;
    var t = TestDir{};
    try t.init("feedbackbound");
    defer t.deinit(&.{"history.feedback"});
    const path = try a.dupe(u8, try t.file("history.feedback"));
    defer a.free(path);

    var h = History{};
    defer h.deinit(a);
    try h.loadFeedback(a, path);
    _ = try h.recordEntered(a, "make test", .{}, "/w");
    _ = try h.recordEntered(a, "make tidy", .{}, "/w");
    const tidy = h.suggest("make t", "/w", .context).?;
    var i: usize = 0;
    while (i < 1000) : (i += 1) {
        if (i % 2 == 0) h.noteAccepted(tidy) else h.noteRejected(tidy);
        if (i == 0) h.noteAccepted(tidy);
    }
    // 500 accepts + 1 extra, 500 rejects: net +1.
    const data = (try readFile(a, path)).?;
    defer a.free(data);
    try std.testing.expect(data.len <= 16 * 1024);

    var again = History{};
    defer again.deinit(a);
    try again.loadFeedback(a, path);
    try std.testing.expectEqual(@as(usize, 1), again.feedback_len);
    try std.testing.expectEqual(@as(i32, 1), again.feedback[0].net);
}

/// A sidecar just past `feedback_compact_bytes`, so the next note compacts it.
fn bigSidecar(path: []const u8) !void {
    var buf: [feedback_compact_bytes + 512]u8 = undefined;
    var len: usize = 0;
    var i: u32 = 0;
    while (len < feedback_compact_bytes + 64) : (i += 1) {
        const line = try std.fmt.bufPrint(buf[len..], "+{d}\t1\t{x}\t{x}\n", .{ 1000 + i, i % 7, i % 5 });
        len += line.len;
    }
    var z_buf: [256]u8 = undefined;
    try std.testing.expect(fs.writeFile(try std.fmt.bufPrintZ(&z_buf, "{s}", .{path}), buf[0..len]));
}

test "a note made while another shell holds the lock neither waits nor compacts" {
    const a = std.testing.allocator;
    var t = TestDir{};
    try t.init("feedbacklocked");
    defer t.deinit(&.{"history.feedback"});
    const path = try a.dupe(u8, try t.file("history.feedback"));
    defer a.free(path);
    try bigSidecar(path);

    var h = History{};
    defer h.deinit(a);
    h.feedback_path = path;
    _ = try h.recordEntered(a, "make test", .{}, "/w");
    _ = try h.recordEntered(a, "make tidy", .{}, "/w");
    const tidy = h.suggest("make t", "/w", .context).?;

    // Another shell (a stopped one, say) holds the directory lock.
    const held = lockFor(a, path).?;
    const before = testMillis();
    h.noteAccepted(tidy);
    // Accepting a suggestion is a keystroke: a few milliseconds at most, not
    // the longer wait the startup load may take.
    try std.testing.expect(testMillis() - before < feedback_load_wait_ms / 2);
    // Without the lock the file is not replaced: still past the threshold.
    const unlocked = (try readFile(a, path)).?;
    defer a.free(unlocked);
    try std.testing.expect(unlocked.len > feedback_compact_bytes);
    unlock(held);

    // With the lock free again, the next note compacts as before.
    h.noteAccepted(tidy);
    const compacted = (try readFile(a, path)).?;
    defer a.free(compacted);
    try std.testing.expect(compacted.len < feedback_compact_bytes);
}

test "a held directory lock leaves the feedback sidecar untouched" {
    const a = std.testing.allocator;
    var t = TestDir{};
    try t.init("feedbackheld");
    defer t.deinit(&.{"history.feedback"});
    const path = try a.dupe(u8, try t.file("history.feedback"));
    defer a.free(path);
    const seed = "+1\t1\t1\t2\n+2\t1\t1\t2\n";
    const pathz = try a.dupeZ(u8, path);
    defer a.free(pathz);
    try std.testing.expect(fs.writeFile(pathz, seed));

    const held = lockFor(a, path).?;
    defer unlock(held);
    // Startup with the lock held loads read-only: no compaction.
    var h = History{};
    defer h.deinit(a);
    try h.loadFeedback(a, path);
    {
        const now = (try readFile(a, path)).?;
        defer a.free(now);
        try std.testing.expectEqualStrings(seed, now);
    }
    // A note while the lock is held stays in memory only.
    _ = try h.recordEntered(a, "make test", .{}, "/w");
    _ = try h.recordEntered(a, "make tidy", .{}, "/w");
    const tidy = h.suggest("make t", "/w", .context).?;
    h.noteAccepted(tidy);
    const after = (try readFile(a, path)).?;
    defer a.free(after);
    try std.testing.expectEqualStrings(seed, after);
}

test "compaction does not write through a file planted at a temporary name" {
    const a = std.testing.allocator;
    var t = TestDir{};
    try t.init("feedbackplant");
    var pid_name: [64]u8 = undefined;
    const planted = try std.fmt.bufPrint(&pid_name, "history.feedback.{d}.tmp", .{sys.getpid()});
    defer t.deinit(&.{ "history.feedback", planted, "victim" });
    const path = try a.dupe(u8, try t.file("history.feedback"));
    defer a.free(path);
    const victim = try a.dupeZ(u8, try t.file("victim"));
    defer a.free(victim);
    try std.testing.expect(fs.writeFile(victim, "keep me\n"));
    const link = try a.dupeZ(u8, try t.file(planted));
    defer a.free(link);
    _ = linux.symlinkat("victim", linux.AT.FDCWD, link.ptr);
    try bigSidecar(path);

    var h = History{};
    defer h.deinit(a);
    h.feedback_path = path;
    _ = try h.recordEntered(a, "make test", .{}, "/w");
    _ = try h.recordEntered(a, "make tidy", .{}, "/w");
    h.noteAccepted(h.suggest("make t", "/w", .context).?);

    const kept = (try readFile(a, victim)).?;
    defer a.free(kept);
    try std.testing.expectEqualStrings("keep me\n", kept);
    const compacted = (try readFile(a, path)).?;
    defer a.free(compacted);
    try std.testing.expect(compacted.len < feedback_compact_bytes);
}

test "compaction keeps notes another shell appended" {
    const a = std.testing.allocator;
    var t = TestDir{};
    try t.init("feedbackconc");
    defer t.deinit(&.{"history.feedback"});
    const path = try a.dupe(u8, try t.file("history.feedback"));
    defer a.free(path);

    var one = History{};
    defer one.deinit(a);
    var two = History{};
    defer two.deinit(a);
    try one.loadFeedback(a, path);
    try two.loadFeedback(a, path);
    for ([_]*History{ &one, &two }) |h| {
        _ = try h.recordEntered(a, "make test", .{}, "/w");
        _ = try h.recordEntered(a, "make tidy", .{}, "/w");
        _ = h.suggest("make t", "/w", .context);
    }
    const tidy = one.suggest("make t", "/w", .context).?;
    const tidy2 = two.suggest("make t", "/w", .context).?;
    var i: usize = 0;
    while (i < 600) : (i += 1) {
        one.noteAccepted(tidy);
        two.noteAccepted(tidy2);
    }
    var third = History{};
    defer third.deinit(a);
    try third.loadFeedback(a, path);
    try std.testing.expectEqual(@as(i32, 1200), third.feedback[0].net);
}

test "an oversized sidecar is read from its tail only" {
    const a = std.testing.allocator;
    var t = TestDir{};
    try t.init("feedbackbig");
    defer t.deinit(&.{"history.feedback"});
    const path = try a.dupe(u8, try t.file("history.feedback"));
    defer a.free(path);
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);

    var big: std.ArrayList(u8) = .empty;
    defer big.deinit(a);
    var i: usize = 0;
    while (big.items.len < 3 * 1024 * 1024) : (i += 1) {
        try big.print(a, "+{d}\t1\t{x}\t{x}\n", .{ 1000 + i, i % 7, 99 });
    }
    try std.testing.expect(fs.writeFile(path_z, big.items));

    var h = History{};
    defer h.deinit(a);
    try h.loadFeedback(a, path);
    try std.testing.expect(h.feedback_len > 0);
    // Only the last megabyte counted: well under all `i` lines.
    var total: i64 = 0;
    for (h.feedback[0..h.feedback_len]) |f| total += f.net;
    try std.testing.expect(total > 0 and total < @as(i64, @intCast(i * 3 / 4)));
    const after = (try readFile(a, path)).?;
    defer a.free(after);
    try std.testing.expect(after.len < 1024);
}

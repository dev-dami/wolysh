//! Persistent, searchable command history.
//!
//! The history file starts with `header`. In format v3 every entry is one
//! line, `+TIME<TAB>TAG<TAB>PREV<TAB>CWD<TAB>COMMAND`: when it was entered,
//! the entering shell's tag (`pid.seq`, hex), a fingerprint of the command
//! that shell ran before it, the working directory, and the command with `\`
//! and newline escaped so multi-line commands survive a restart. When the
//! command finishes, the shell appends a status line, `=TAG<TAB>STATUS<TAB>MS`.
//! The git branch checked out in the directory (empty outside a repository or
//! on a detached HEAD, see `gitbranch.zig`) goes in a second side line,
//! `=@TAG<TAB>BRANCH`, with tab, `\` and newline escaped. A v3 reader looks a
//! status line's tag up among the entries and drops the line when none has it,
//! and no entry's tag starts with `@`, so an older wsh skips the branch line
//! and can append to the file; it only loses the branches when it trims,
//! forgets or runs `history -w`, as it rewrites the file from the lines it understands. (A v4 header
//! once existed, with the branch inside the entry line; it made an older wsh
//! treat the file as plain and rewrite every line as a command. Such a file
//! still loads and is rewritten as v3 on the next append.)
//! Suggestions are ranked by frecency and context: how recently and how often
//! a command was entered, whether it was entered in this directory or the same
//! project (and, in a project, on the branch now checked out), whether it
//! followed the command this shell ran last, whether it succeeded, and how the
//! user reacted to it the last time it was offered (see `suggest`,
//! `noteAccepted` and `noteRejected`). Two branches of one checkout are
//! therefore told apart, which the directory alone cannot do.
//!
//! Entries are appended as they are entered (`appendToFile`), so a crash or a
//! closed terminal loses nothing and concurrent shells keep each other's
//! entries; an entry whose status line never arrives counts as successful.
//! Older files (v2, which is the command field alone, and the plain format,
//! one raw entry per line) load unchanged, their entries having no metadata,
//! and are rewritten as v3 on the first append; v2 binaries cannot read v3.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const fs = @import("../base/fs.zig");
const sys = @import("../base/sys.zig");
const gitbranch = @import("../base/gitbranch.zig");
const format_mod = @import("history/format.zig");
const store = @import("history/store.zig");
const feedback = @import("history/feedback.zig");
const fixtures = @import("history/fixture.zig");
const rank = @import("history/rank.zig");

const header_v4 = format_mod.header_v4;
const header_v2 = format_mod.header_v2;
const freeCwd = format_mod.freeCwd;
const writeEntryLine = format_mod.writeEntryLine;
const parseMeta = format_mod.parseMeta;
const entryText = format_mod.entryText;
const Lines = format_mod.Lines;
const fileLines = store.fileLines;
const readFile = store.readFile;
const appendRaw = store.appendRaw;
const rewriteLines = store.rewriteLines;
const lockFor = store.lockFor;
const unlock = store.unlock;
const replaceFile = store.replaceFile;
const Feedback = feedback.Feedback;
const feedback_slots = feedback.feedback_slots;
const TestDir = fixtures.TestDir;
const weights = rank.weights;
const nowSeconds = rank.nowSeconds;

pub const header = format_mod.header;
pub const Meta = format_mod.Meta;
pub const fingerprint = format_mod.fingerprint;
pub const encode = format_mod.encode;
pub const decode = format_mod.decode;
pub const Error = store.Error;
pub const makeParents = store.makeParents;
pub const appendEntries = store.appendEntries;
pub const forgetInFile = store.forgetInFile;
pub const writeEntries = store.writeEntries;
pub const Rank = rank.Rank;

/// `HISTCONTROL`: which entered lines are kept.
pub const Control = struct {
    ignorespace: bool = false,
    ignoredups: bool = true,
    erasedups: bool = false,

    /// Parses a colon-separated `HISTCONTROL`. Unset keeps wsh's default of
    /// skipping immediate repeats; once set, only the listed words apply.
    pub fn parse(text: ?[]const u8) Control {
        const value = text orelse return .{};
        var control = Control{ .ignoredups = false };
        var words = std.mem.splitScalar(u8, value, ':');
        while (words.next()) |word| {
            if (std.mem.eql(u8, word, "ignorespace")) {
                control.ignorespace = true;
            } else if (std.mem.eql(u8, word, "ignoredups")) {
                control.ignoredups = true;
            } else if (std.mem.eql(u8, word, "ignoreboth")) {
                control.ignorespace = true;
                control.ignoredups = true;
            } else if (std.mem.eql(u8, word, "erasedups")) {
                control.erasedups = true;
            }
        }
        return control;
    }
};

comptime {
    const others = weights.recency + weights.frequency_max + weights.same_cwd +
        weights.same_project + weights.same_prev + weights.same_branch + weights.feedback_max;
    // Feedback is signed: a success can carry -feedback_max against a failure's
    // +feedback_max, so the other factors count the clamp a second time.
    if (weights.success <= others + weights.feedback_max) @compileError("a success must outweigh every other factor");
}

/// What `recordEntered` did with a line: `entry` is the stored entry to pass
/// to `finishEntered`; it is `fresh` when the line was added rather than
/// matched to the entry it repeats.
pub const Entered = struct { entry: []const u8, fresh: bool };

pub const History = struct {
    /// Oldest first, like the history file.
    entries: std.ArrayList([]u8) = .empty,
    /// One per entry. Entries read from an older file carry the time they
    /// were read, as Bash shows entries saved without a timestamp.
    meta: std.ArrayList(Meta) = .empty,
    limit: usize = 5000,
    /// Entries the history file is known to hold. Once it is well past
    /// `limit`, `appendToFile` rewrites the file with the newest `limit`.
    file_entries: usize = 0,
    /// First entry `history -a` has not written yet.
    unsaved: usize = 0,
    /// `fingerprint` of the last line this shell entered; 0 before the first.
    last_fp: u32 = 0,
    /// Last `Meta.seq` handed out.
    last_seq: u32 = 0,
    /// Feedback for suggestions, oldest first.
    feedback: [feedback_slots]Feedback = [_]Feedback{.{}} ** feedback_slots,
    feedback_len: usize = 0,
    /// `$XDG_DATA_HOME/wsh/history.feedback` when the shell has one, so
    /// feedback outlives the session; owned by the shell.
    feedback_path: []const u8 = "",
    /// `fingerprint` of the prefix a suggestion was last shown for, which is
    /// what `noteAccepted` and `noteRejected` credit.
    prefix_fp: u32 = 0,
    /// Entries the last `suggest` looked at, so a test can bound the work.
    scan_count: usize = 0,
    /// Bumped by every change to `entries` (add, remove, clear, load), so a
    /// caller holding an index or a slice of an entry knows to drop it.
    generation: u64 = 0,
    /// The branch checked out in the directory the shell is in.
    branches: gitbranch.Cache = .{},

    pub fn deinit(self: *History, allocator: std.mem.Allocator) void {
        for (self.entries.items) |entry| allocator.free(entry);
        for (self.meta.items) |m| freeCwd(allocator, m);
        self.entries.deinit(allocator);
        self.meta.deinit(allocator);
    }

    /// When entry `index` was added, in Unix seconds.
    pub fn time(self: *const History, index: usize) i64 {
        return if (index < self.meta.items.len) self.meta.items[index].time else 0;
    }

    fn appendEntry(self: *History, allocator: std.mem.Allocator, entry: []u8) !void {
        try self.meta.ensureUnusedCapacity(allocator, 1);
        try self.entries.append(allocator, entry);
        self.meta.appendAssumeCapacity(.{ .time = nowSeconds() });
        self.generation +%= 1;
    }

    pub fn count(self: *const History) usize {
        return self.entries.items.len;
    }

    pub fn get(self: *const History, index: usize) []const u8 {
        return self.entries.items[index];
    }

    /// Appends a line, skipping blanks and immediate duplicates.
    pub fn add(self: *History, allocator: std.mem.Allocator, line: []const u8) !void {
        _ = try self.record(allocator, line, .{});
    }

    /// Adds an entered line under `control`. Returns the stored entry, or null
    /// when the line is not kept.
    pub fn record(self: *History, allocator: std.mem.Allocator, line: []const u8, control: Control) !?[]const u8 {
        if (control.ignorespace and line.len != 0 and (line[0] == ' ' or line[0] == '\t')) return null;
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        if (trimmed.len == 0) return null;
        if (control.ignoredups and self.entries.items.len > 0) {
            if (std.mem.eql(u8, self.entries.items[self.entries.items.len - 1], trimmed)) return null;
        }
        if (control.erasedups) {
            var index = self.entries.items.len;
            while (index > 0) {
                index -= 1;
                if (std.mem.eql(u8, self.entries.items[index], trimmed)) self.remove(allocator, index);
            }
        }
        const owned = try allocator.dupe(u8, trimmed);
        errdefer allocator.free(owned);
        try self.appendEntry(allocator, owned);
        while (self.entries.items.len > self.limit) self.remove(allocator, 0);
        return owned;
    }

    /// `record` for a line the user entered in `cwd`: the entry also gets
    /// the directory, the previous command's fingerprint and a sequence
    /// number for its status line. A line that is not kept still becomes the
    /// previous command.
    pub fn recordEntered(self: *History, allocator: std.mem.Allocator, line: []const u8, control: Control, cwd: []const u8) !?Entered {
        const prev = self.last_fp;
        self.last_fp = fingerprint(std.mem.trim(u8, line, " \t\r\n"));
        const entry = (try self.record(allocator, line, control)) orelse {
            // An immediate repeat that `ignoredups` skipped still ran: its
            // status goes to the entry it repeats, as `load` lets a repeat in
            // the file stand for its latest run.
            if (!self.isRepeat(line, control)) return null;
            return .{ .entry = self.entries.items[self.entries.items.len - 1], .fresh = false };
        };
        const m = &self.meta.items[self.meta.items.len - 1];
        m.cwd = if (cwd.len == 0) "" else try allocator.dupe(u8, cwd);
        // A fresh look at the repository: the command that was just entered
        // may be the one that moved HEAD's directory or made the repository.
        const branch = if (cwd.len == 0) "" else self.branches.refresh(cwd);
        m.branch = if (branch.len == 0) "" else allocator.dupe(u8, branch) catch "";
        m.prev = prev;
        self.last_seq +%= 1;
        if (self.last_seq == 0) self.last_seq = 1;
        m.seq = self.last_seq;
        return .{ .entry = entry, .fresh = true };
    }

    /// Looks at the repository of `cwd` afresh, once per prompt, so that one
    /// created or switched by the last command is seen by the suggestions
    /// while typing, which only `stat` the cached `HEAD`.
    pub fn refreshBranch(self: *History, cwd: []const u8) void {
        if (cwd.len != 0) _ = self.branches.refresh(cwd);
    }

    /// True when `record` skipped `line` only because it repeats the newest
    /// entry.
    fn isRepeat(self: *const History, line: []const u8, control: Control) bool {
        if (!control.ignoredups or self.entries.items.len == 0) return false;
        if (control.ignorespace and line.len != 0 and (line[0] == ' ' or line[0] == '\t')) return false;
        const trimmed = std.mem.trim(u8, line, " \t\r\n");
        return trimmed.len != 0 and std.mem.eql(u8, self.entries.items[self.entries.items.len - 1], trimmed);
    }

    /// Notes how the entered `entry` ended and, when it went to the history
    /// file, appends its status line there.
    pub fn finishEntered(self: *History, allocator: std.mem.Allocator, path: []const u8, entry: []const u8, status: u8, millis: u64) Error!void {
        const index = self.indexOf(entry) orelse return;
        const m = &self.meta.items[index];
        m.failed = status != 0;
        if (path.len == 0 or m.seq == 0) return;
        var line: std.ArrayList(u8) = .empty;
        defer line.deinit(allocator);
        try line.print(allocator, "={x}.{x}\t{d}\t{d}\n", .{ sys.getpid(), m.seq, status, millis });
        try appendRaw(allocator, path, line.items);
    }

    /// The index of the stored entry `entry` (the slice `record` returned),
    /// looking from the newest, or null once it is gone.
    fn indexOf(self: *const History, entry: []const u8) ?usize {
        var i = self.entries.items.len;
        while (i > 0) {
            i -= 1;
            if (self.entries.items[i].ptr == entry.ptr) return i;
        }
        return null;
    }

    pub fn remove(self: *History, allocator: std.mem.Allocator, index: usize) void {
        self.generation +%= 1;
        allocator.free(self.entries.orderedRemove(index));
        if (index < self.meta.items.len) freeCwd(allocator, self.meta.orderedRemove(index));
        if (self.unsaved > index) self.unsaved -= 1;
    }

    pub fn clear(self: *History, allocator: std.mem.Allocator) void {
        self.generation +%= 1;
        for (self.entries.items) |entry| allocator.free(entry);
        for (self.meta.items) |m| freeCwd(allocator, m);
        self.entries.clearRetainingCapacity();
        self.meta.clearRetainingCapacity();
        self.unsaved = 0;
    }

    /// Gives the newest entry the metadata read from a file line. Its time is
    /// kept when the file has none.
    fn adoptMeta(self: *History, allocator: std.mem.Allocator, lines: *const Lines, index: usize) !void {
        if (!lines.format.hasMeta()) return;
        const m = &self.meta.items[self.meta.items.len - 1];
        const read = try parseMeta(allocator, lines.list.items[index], lines.status.items[index], lines.branch.items[index], lines.format);
        freeCwd(allocator, m.*);
        const keep_time = m.time;
        m.* = read;
        if (m.time == 0) m.time = keep_time;
    }

    /// Loads the whole history file, keeping its newest `limit` entries. A
    /// missing file is an empty history.
    pub fn load(self: *History, allocator: std.mem.Allocator, path: []const u8) !void {
        const data = (try readFile(allocator, path)) orelse return;
        defer allocator.free(data);
        var lines = try fileLines(allocator, data);
        defer lines.deinit(allocator);

        self.file_entries = lines.list.items.len;
        const start = lines.list.items.len -| self.limit;
        for (start..lines.list.items.len) |index| {
            const entry = try entryText(allocator, &lines, index);
            if (self.entries.items.len > 0 and std.mem.eql(u8, self.entries.items[self.entries.items.len - 1], entry)) {
                // A repeat stands for its latest run.
                allocator.free(entry);
                try self.adoptMeta(allocator, &lines, index);
                continue;
            }
            self.appendEntry(allocator, entry) catch |err| {
                allocator.free(entry);
                return err;
            };
            try self.adoptMeta(allocator, &lines, index);
        }
        while (self.entries.items.len > self.limit) self.remove(allocator, 0);
        self.unsaved = self.entries.items.len;
    }

    /// Adds every entry of another history file, for `history -r`.
    pub fn readFrom(self: *History, allocator: std.mem.Allocator, path: []const u8) !bool {
        const data = (try readFile(allocator, path)) orelse return false;
        defer allocator.free(data);
        var lines = try fileLines(allocator, data);
        defer lines.deinit(allocator);
        try self.recordLines(allocator, &lines, 0);
        return true;
    }

    /// Adds the entries of a history file after its first `skip`, for
    /// `history -n`. Returns how many entries the file holds, or null when it
    /// does not exist.
    pub fn readNewFrom(self: *History, allocator: std.mem.Allocator, path: []const u8, skip_entries: usize) !?usize {
        const data = (try readFile(allocator, path)) orelse return null;
        defer allocator.free(data);
        var lines = try fileLines(allocator, data);
        defer lines.deinit(allocator);
        try self.recordLines(allocator, &lines, @min(skip_entries, lines.list.items.len));
        return lines.list.items.len;
    }

    fn recordLines(self: *History, allocator: std.mem.Allocator, lines: *const Lines, skip: usize) !void {
        for (skip..lines.list.items.len) |index| {
            const entry = try entryText(allocator, lines, index);
            defer allocator.free(entry);
            if (try self.record(allocator, entry, .{ .ignoredups = false }) != null) try self.adoptMeta(allocator, lines, index);
        }
    }

    /// Appends one entry to the history file with a single `O_APPEND` write,
    /// so concurrent shells interleave whole entries. An entry this history
    /// holds is written with its metadata. The file is trimmed to `limit`
    /// once it has grown well past it.
    pub fn appendToFile(self: *History, allocator: std.mem.Allocator, path: []const u8, entry: []const u8) Error!void {
        // The history file's directory is the shell's own to create; a file
        // named to `history -a` or `-w` is not.
        makeParents(allocator, path) catch {};
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        const m: Meta = if (self.indexOf(entry)) |index| self.meta.items[index] else .{ .time = nowSeconds() };
        try writeEntryLine(allocator, &out, entry, m);
        try appendRaw(allocator, path, out.items);
        self.file_entries += 1;
        if (self.file_entries > self.limit + trimSlack(self.limit)) try self.trimFile(allocator, path);
    }

    /// Appends the entries from `start` on to another file, for `history -a`.
    pub fn appendRangeToFile(self: *const History, allocator: std.mem.Allocator, path: []const u8, start: usize) Error!void {
        if (start >= self.entries.items.len) return;
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        for (start..self.entries.items.len) |index| try self.writeCopy(allocator, &out, index);
        try appendRaw(allocator, path, out.items);
    }

    /// Replaces a file with this whole history, for `history -w`.
    pub fn writeFile(self: *const History, allocator: std.mem.Allocator, path: []const u8) Error!void {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(allocator);
        try out.appendSlice(allocator, header ++ "\n");
        for (0..self.entries.items.len) |index| try self.writeCopy(allocator, &out, index);
        const lock = lockFor(allocator, path);
        defer unlock(lock);
        try replaceFile(allocator, path, out.items);
    }

    /// Entry `index` for a copy of the history: its line, tag included so the
    /// status of a command still running finds it (`history -w; false`),
    /// then a known failure as an untagged status line. Only the failure is
    /// kept, as that is all ranking uses.
    fn writeCopy(self: *const History, allocator: std.mem.Allocator, out: *std.ArrayList(u8), index: usize) !void {
        var m = self.meta.items[index];
        // A branch hangs on a tag, and an entry loaded from the file has
        // none (`seq` is this session's counter). Give it one from the top
        // half of the sequence space, which a live session never reaches, so
        // `history -w` keeps the branch of every entry it copies.
        if (m.seq == 0 and m.branch.len != 0) m.seq = 0x8000_0000 | @as(u32, @intCast(@min(index + 1, 0x7fff_ffff)));
        try writeEntryLine(allocator, out, self.entries.items[index], m);
        if (m.failed) try out.appendSlice(allocator, "=\t1\t0\n");
    }

    /// Rewrites the file with its newest `limit` entries, re-reading it first
    /// so entries other shells appended are kept.
    pub fn trimFile(self: *History, allocator: std.mem.Allocator, path: []const u8) Error!void {
        const lock = lockFor(allocator, path);
        defer unlock(lock);
        const data = (readFile(allocator, path) catch return error.HistoryFileUnwritable) orelse return;
        defer allocator.free(data);
        var lines = try fileLines(allocator, data);
        defer lines.deinit(allocator);
        const start = lines.list.items.len -| self.limit;
        try rewriteLines(allocator, path, &lines, start, null);
        self.file_entries = lines.list.items.len - start;
    }

    /// Index of the newest entry at or before `before` that starts with
    /// `prefix`, or null. Used for prefix history search.
    pub fn searchBackward(self: *const History, before: usize, prefix: []const u8) ?usize {
        if (self.entries.items.len == 0) return null;
        var i = @min(before, self.entries.items.len);
        while (i > 0) {
            i -= 1;
            if (prefix.len == 0 or std.mem.startsWith(u8, self.entries.items[i], prefix)) return i;
        }
        return null;
    }

    /// Index of the newest entry that *contains* `needle`.
    pub fn searchBackwardContains(self: *const History, before: usize, needle: []const u8) ?usize {
        if (self.entries.items.len == 0) return null;
        var i = @min(before, self.entries.items.len);
        while (i > 0) {
            i -= 1;
            if (needle.len == 0 or std.mem.indexOf(u8, self.entries.items[i], needle) != null) return i;
        }
        return null;
    }

    pub const suggest = rank.suggest;
    pub const rankedMatch = rank.rankedMatch;
    pub const contextPoints = rank.contextPoints;
    pub const noteAccepted = feedback.noteAccepted;
    pub const noteRejected = feedback.noteRejected;
    pub const noteFeedback = feedback.noteFeedback;
    pub const feedbackPoints = feedback.feedbackPoints;
    pub const feedbackFor = feedback.feedbackFor;
    pub const loadFeedback = feedback.loadFeedback;
    pub const appendFeedback = feedback.appendFeedback;
    pub const compactFeedback = feedback.compactFeedback;
    pub const saveFeedback = feedback.saveFeedback;
};

/// How far past `limit` the file may grow before it is rewritten; rewriting
/// on every command would make appends as costly as the old full saves.
fn trimSlack(limit: usize) usize {
    return @max(limit / 2, 100);
}

test "history add, dedupe and search" {
    const a = std.testing.allocator;
    var h = History{};
    defer h.deinit(a);

    try h.add(a, "ls -la");
    try h.add(a, "ls -la"); // duplicate is ignored
    try h.add(a, "");
    try h.add(a, "git status");
    try std.testing.expectEqual(@as(usize, 2), h.count());

    try std.testing.expectEqual(@as(?usize, 1), h.searchBackward(h.count(), "git"));
    try std.testing.expectEqual(@as(?usize, 0), h.searchBackward(h.count(), "ls"));
    try std.testing.expectEqual(@as(?usize, null), h.searchBackward(h.count(), "cargo"));
}

test "HISTCONTROL words" {
    const a = std.testing.allocator;
    var h = History{};
    defer h.deinit(a);

    const both = Control.parse("ignoreboth");
    try std.testing.expect(try h.record(a, " secret", both) == null);
    try std.testing.expect(try h.record(a, "ls", both) != null);
    try std.testing.expect(try h.record(a, "ls", both) == null);

    const keep = Control.parse("ignorespace");
    try std.testing.expect(try h.record(a, "ls", keep) != null);
    try std.testing.expectEqual(@as(usize, 2), h.count());

    _ = try h.record(a, "pwd", keep);
    _ = try h.record(a, "ls", Control.parse("erasedups"));
    try std.testing.expectEqual(@as(usize, 2), h.count());
    try std.testing.expectEqualStrings("pwd", h.get(0));
    try std.testing.expectEqualStrings("ls", h.get(1));
}

test "history file appends, loads multi-line entries and trims" {
    const a = std.testing.allocator;
    var dir_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "zig-cache-history-test-{d}", .{sys.getpid()});
    var path_buf: [192]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/sub/history", .{dir});
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);
    defer {
        _ = fs.removeFile(path_z);
        var sub_buf: [160]u8 = undefined;
        if (std.fmt.bufPrintZ(&sub_buf, "{s}/sub", .{dir})) |sub| _ = linux.unlinkat(linux.AT.FDCWD, sub.ptr, linux.AT.REMOVEDIR) else |_| {}
        if (std.fmt.bufPrintZ(&sub_buf, "{s}", .{dir})) |top| _ = linux.unlinkat(linux.AT.FDCWD, top.ptr, linux.AT.REMOVEDIR) else |_| {}
    }

    // An older plain file loads line by line, backslashes untouched.
    try makeParents(a, path);
    try std.testing.expect(fs.writeFile(path_z, "echo one\nprintf 'a\\nb'\n"));
    var plain = History{};
    defer plain.deinit(a);
    try plain.load(a, path);
    try std.testing.expectEqual(@as(usize, 2), plain.count());
    try std.testing.expectEqualStrings("printf 'a\\nb'", plain.get(1));

    // Appending converts it, and a multi-line entry survives a reload.
    var writer = History{ .limit = 3 };
    defer writer.deinit(a);
    try writer.load(a, path);
    try writer.appendToFile(a, path, "if true {\n  echo hi\n}");
    var reader = History{};
    defer reader.deinit(a);
    try reader.load(a, path);
    try std.testing.expectEqual(@as(usize, 3), reader.count());
    try std.testing.expectEqualStrings("printf 'a\\nb'", reader.get(1));
    try std.testing.expectEqualStrings("if true {\n  echo hi\n}", reader.get(2));

    // Well past the limit the file is cut back to the newest entries.
    var i: usize = 0;
    while (i < 110) : (i += 1) {
        var buf: [32]u8 = undefined;
        try writer.appendToFile(a, path, try std.fmt.bufPrint(&buf, "echo {d}", .{i}));
    }
    var trimmed = History{ .limit = 1000 };
    defer trimmed.deinit(a);
    try trimmed.load(a, path);
    try std.testing.expect(trimmed.count() < 110);
    try std.testing.expectEqualStrings("echo 109", trimmed.get(trimmed.count() - 1));
}

test "v3 history keeps metadata and status lines across rewrites" {
    const a = std.testing.allocator;
    var dir_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "zig-cache-history-v3-{d}", .{sys.getpid()});
    var path_buf: [192]u8 = undefined;
    const path = try std.fmt.bufPrint(&path_buf, "{s}/history", .{dir});
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);
    defer {
        _ = fs.removeFile(path_z);
        var top_buf: [160]u8 = undefined;
        if (std.fmt.bufPrintZ(&top_buf, "{s}", .{dir})) |top| _ = linux.unlinkat(linux.AT.FDCWD, top.ptr, linux.AT.REMOVEDIR) else |_| {}
    }

    // A v2 file is upgraded on the first append and its entries kept.
    try makeParents(a, path);
    try std.testing.expect(fs.writeFile(path_z, header_v2 ++ "\nold one\nprintf 'a\\nb'\n"));
    var w = History{};
    defer w.deinit(a);
    try w.load(a, path);
    const entry = (try w.recordEntered(a, "make\ttest", .{}, "/a\tdir")).?.entry;
    try w.appendToFile(a, path, entry);
    try w.finishEntered(a, path, entry, 2, 40);
    const done = (try w.recordEntered(a, "echo done", .{}, "/b")).?.entry;
    try w.appendToFile(a, path, done);

    var r = History{};
    defer r.deinit(a);
    try r.load(a, path);
    try std.testing.expectEqual(@as(usize, 4), r.count());
    try std.testing.expectEqualStrings("printf 'a\nb'", r.get(1));
    try std.testing.expectEqualStrings("make\ttest", r.get(2));
    try std.testing.expectEqualStrings("/a\tdir", r.meta.items[2].cwd);
    try std.testing.expect(r.meta.items[2].failed);
    try std.testing.expect(r.meta.items[2].time != 0);
    try std.testing.expect(!r.meta.items[3].failed);
    try std.testing.expectEqual(fingerprint("make\ttest"), r.meta.items[3].prev);

    // Forgetting an entry keeps the others' metadata and status.
    try std.testing.expectEqual(@as(usize, 3), try forgetInFile(a, path, &.{"echo done"}));
    var f = History{};
    defer f.deinit(a);
    try f.load(a, path);
    try std.testing.expectEqual(@as(usize, 3), f.count());
    try std.testing.expect(f.meta.items[2].failed);

    // `history -w` keeps a known failure.
    try f.writeFile(a, path);
    var again = History{};
    defer again.deinit(a);
    try again.load(a, path);
    try std.testing.expect(again.meta.items[2].failed);
    try std.testing.expectEqualStrings("/a\tdir", again.meta.items[2].cwd);
}

test "history records the branch in a side line and round-trips it, tabs included" {
    const a = std.testing.allocator;
    var dir: TestDir = .{};
    try dir.init("branchline");
    const path = try dir.file("history");
    defer dir.deinit(&.{"history"});

    var w = History{};
    defer w.deinit(a);
    const entry = (try w.recordEntered(a, "make test", .{}, "/w")).?.entry;
    // The shell is not in a repository here; give the entry a branch as a
    // repository would, with a tab to prove the field is escaped.
    w.meta.items[0].branch = try a.dupe(u8, "feat/we\tird");
    try w.appendToFile(a, path, entry);
    const plain = (try w.recordEntered(a, "ls", .{}, "/w")).?.entry;
    try w.appendToFile(a, path, plain);

    const raw = (try readFile(a, path)).?;
    defer a.free(raw);
    try std.testing.expect(std.mem.startsWith(u8, raw, "#wsh-history v3\n"));
    try std.testing.expect(std.mem.indexOf(u8, raw, "\t/w\tmake test\n=@") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\tfeat/we\\tird\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, raw, "\t/w\tls\n") != null);
    // Only the one entry has a side line.
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, raw, "\n=@"));

    var r = History{};
    defer r.deinit(a);
    try r.load(a, path);
    try std.testing.expectEqual(@as(usize, 2), r.count());
    try std.testing.expectEqualStrings("make test", r.get(0));
    try std.testing.expectEqualStrings("feat/we\tird", r.meta.items[0].branch);
    try std.testing.expectEqualStrings("", r.meta.items[1].branch);
    try std.testing.expectEqualStrings("/w", r.meta.items[1].cwd);
}

test "history -w keeps the branch of entries loaded from the file" {
    const a = std.testing.allocator;
    var dir: TestDir = .{};
    try dir.init("wbranch");
    // `file` reuses one buffer, so the first path needs its own copy.
    const path = try a.dupe(u8, try dir.file("history"));
    defer a.free(path);
    const copy = try dir.file("copy");
    defer dir.deinit(&.{ "history", "copy" });
    var w = History{};
    defer w.deinit(a);
    const entry = (try w.recordEntered(a, "make test", .{}, "/w")).?.entry;
    w.meta.items[0].branch = try a.dupe(u8, "feat/x");
    try w.appendToFile(a, path, entry);

    var loaded = History{};
    defer loaded.deinit(a);
    try loaded.load(a, path);
    try loaded.writeFile(a, copy);

    var again = History{};
    defer again.deinit(a);
    try again.load(a, copy);
    try std.testing.expectEqual(@as(usize, 1), again.count());
    try std.testing.expectEqualStrings("make test", again.get(0));
    try std.testing.expectEqualStrings("feat/x", again.meta.items[0].branch);
}

test "a v4 file loads with its branch and becomes v3 with side lines on the first append" {
    const a = std.testing.allocator;
    var dir: TestDir = .{};
    try dir.init("v4up");
    const path = try dir.file("history");
    defer dir.deinit(&.{"history"});
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);

    try std.testing.expect(fs.writeFile(path_z, header_v4 ++ "\n+100\tab.1\t0\t/w\tfeat/x\tmake one\n=ab.1\t3\t7\n+200\t\t0\t\t\tbare\\nline\nplain bare\n"));
    var h = History{};
    defer h.deinit(a);
    try h.load(a, path);
    try std.testing.expectEqual(@as(usize, 3), h.count());
    try std.testing.expectEqualStrings("make one", h.get(0));
    try std.testing.expectEqualStrings("/w", h.meta.items[0].cwd);
    try std.testing.expectEqualStrings("feat/x", h.meta.items[0].branch);
    try std.testing.expect(h.meta.items[0].failed);
    try std.testing.expectEqualStrings("bare\nline", h.get(1));

    const entry = (try h.recordEntered(a, "echo new", .{}, "/w")).?.entry;
    try h.appendToFile(a, path, entry);
    const raw = (try readFile(a, path)).?;
    defer a.free(raw);
    try std.testing.expect(std.mem.startsWith(u8, raw, "#wsh-history v3\n+100\tab.1\t0\t/w\tmake one\n=@ab.1\tfeat/x\n=ab.1\t3\t7\n+200\t\t0\t\tbare\\nline\n"));
    try std.testing.expect(std.mem.indexOf(u8, raw, "echo new\n") != null);
    var again = History{};
    defer again.deinit(a);
    try again.load(a, path);
    try std.testing.expectEqual(@as(usize, 4), again.count());
    try std.testing.expect(again.meta.items[0].failed);
    try std.testing.expectEqualStrings("make one", again.get(0));
    try std.testing.expectEqualStrings("feat/x", again.meta.items[0].branch);
}

test "a skipped repeat still records how it ended" {
    const a = std.testing.allocator;
    var t = TestDir{};
    try t.init("repeat");
    defer t.deinit(&.{"history"});
    const path = try a.dupe(u8, try t.file("history"));
    defer a.free(path);

    var h = History{};
    defer h.deinit(a);
    const first = (try h.recordEntered(a, "make", .{}, "/w")).?;
    try std.testing.expect(first.fresh);
    try h.appendToFile(a, path, first.entry);
    try h.finishEntered(a, path, first.entry, 0, 1);
    // The repeat is not stored again, but its failure counts.
    const repeat = (try h.recordEntered(a, "make", .{}, "/w")).?;
    try std.testing.expect(!repeat.fresh);
    try std.testing.expectEqual(@as(usize, 1), h.count());
    try h.finishEntered(a, path, repeat.entry, 2, 1);
    try std.testing.expect(h.meta.items[0].failed);

    var r = History{};
    defer r.deinit(a);
    try r.load(a, path);
    try std.testing.expectEqual(@as(usize, 1), r.count());
    try std.testing.expect(r.meta.items[0].failed);
}

test "copies of the history keep failures and the live entry's tag" {
    const a = std.testing.allocator;
    var t = TestDir{};
    try t.init("copies");
    defer t.deinit(&.{ "history", "backup" });
    const path = try a.dupe(u8, try t.file("history"));
    defer a.free(path);
    const backup = try a.dupe(u8, try t.file("backup"));
    defer a.free(backup);

    var h = History{};
    defer h.deinit(a);
    const bad = (try h.recordEntered(a, "false", .{}, "/w")).?;
    try h.appendToFile(a, path, bad.entry);
    try h.finishEntered(a, path, bad.entry, 1, 1);

    // `history -a backup` keeps the failure.
    try h.appendRangeToFile(a, backup, 0);
    var b = History{};
    defer b.deinit(a);
    try b.load(a, backup);
    try std.testing.expect(b.meta.items[0].failed);

    // `history -w; false`: the line is rewritten while it runs, and its
    // status still finds it.
    const live = (try h.recordEntered(a, "history -w; false", .{}, "/w")).?;
    try h.appendToFile(a, path, live.entry);
    try h.writeFile(a, path);
    try h.finishEntered(a, path, live.entry, 1, 1);
    var r = History{};
    defer r.deinit(a);
    try r.load(a, path);
    try std.testing.expectEqual(@as(usize, 2), r.count());
    try std.testing.expect(r.meta.items[0].failed);
    try std.testing.expect(r.meta.items[1].failed);
}

test "shells appending while the file is upgraded lose nothing" {
    const a = std.testing.allocator;
    var t = TestDir{};
    try t.init("race");
    defer t.deinit(&.{"history"});
    const path = try a.dupe(u8, try t.file("history"));
    defer a.free(path);
    const path_z = try a.dupeZ(u8, path);
    defer a.free(path_z);

    const shells = 8;
    const each = 40;
    var round: usize = 0;
    while (round < 5) : (round += 1) {
        // A big v2 file makes the upgrade's read and replace slow enough to
        // race with the other shells' appends.
        var seed: std.ArrayList(u8) = .empty;
        defer seed.deinit(a);
        try seed.appendSlice(a, header_v2 ++ "\n");
        for (0..2000) |n| try seed.print(a, "seed {d}\n", .{n});
        try std.testing.expect(fs.writeFile(path_z, seed.items));

        var pids: [shells]linux.pid_t = undefined;
        for (&pids, 0..) |*pid, s| {
            const rc = linux.fork();
            if (rc == 0) {
                var h = History{ .limit = 1_000_000 };
                var ok = true;
                for (0..each) |n| {
                    var buf: [32]u8 = undefined;
                    const line = std.fmt.bufPrint(&buf, "shell {d} {d}", .{ s, n }) catch unreachable;
                    h.appendToFile(std.heap.page_allocator, path, line) catch {
                        ok = false;
                    };
                }
                linux.exit(if (ok) 0 else 1);
            }
            pid.* = @intCast(rc);
        }
        for (pids) |pid| {
            var status: u32 = 0;
            _ = linux.wait4(pid, &status, 0, null);
            try std.testing.expectEqual(@as(u32, 0), status);
        }

        var r = History{ .limit = 1_000_000 };
        defer r.deinit(a);
        try r.load(a, path);
        try std.testing.expectEqual(@as(usize, 2000 + shells * each), r.count());
    }
}

test {
    _ = @import("history/format.zig");
    _ = @import("history/store.zig");
    _ = @import("history/feedback.zig");
    _ = @import("history/rank.zig");
}

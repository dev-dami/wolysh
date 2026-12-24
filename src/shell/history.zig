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
const atomic_file = @import("../base/atomic_file.zig");
const gitbranch = @import("../base/gitbranch.zig");
const timed_lock = @import("../base/timed_lock.zig");

pub const header = "#wsh-history v3";
const header_v4 = "#wsh-history v4";
const header_v2 = "#wsh-history v2";

pub const Error = std.mem.Allocator.Error || error{HistoryFileUnwritable};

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

/// What the history knows about an entry besides its text.
pub const Meta = struct {
    /// When it was entered, in Unix seconds; 0 when unknown.
    time: i64 = 0,
    /// The directory it was entered in, owned by the history; empty when
    /// unknown.
    cwd: []const u8 = "",
    /// The git branch checked out in `cwd` when it was entered, owned by the
    /// history; empty outside a repository, on a detached HEAD or when unknown.
    branch: []const u8 = "",
    /// `fingerprint` of the command the same shell ran before it; 0 for none.
    prev: u32 = 0,
    /// This shell's sequence number for it, which tags its status line in
    /// the file; 0 when it gets none.
    seq: u32 = 0,
    /// Its run exited non-zero.
    failed: bool = false,
};

/// How suggestions are picked: `let suggest = "recent"` is the newest prefix
/// match, the default `context` ranks matches as `suggest` describes.
pub const Rank = enum { context, recent };

/// What a `.context` suggestion scores for each thing it has in common with
/// the line being typed. The highest total wins; ties go to the newest entry.
const weights = struct {
    /// Full for a command entered just now, halving every `recency_half_life`.
    const recency: i32 = 1000;
    /// Per doubling of how many times the command was entered.
    const frequency: i32 = 200;
    const frequency_max: i32 = 1000;
    /// Entered in this directory.
    const same_cwd: i32 = 400;
    /// Entered in a directory under this one, or above it, which is the same
    /// project as far as the history can tell.
    const same_project: i32 = 250;
    /// Entered right after the command this shell ran last, in this
    /// directory: a workflow is a place and a sequence together.
    const same_prev: i32 = 500;
    /// Entered on the branch now checked out, in this project: two branches of
    /// one checkout are different work, which the directory cannot tell.
    const same_branch: i32 = 300;
    /// Its latest run exited zero; more than every other factor together, with
    /// room for feedback to differ by `2 * feedback_max` between two commands,
    /// so a command that keeps failing stays below one that works.
    const success: i32 = 8192;
    /// Per net accept of this command for this prefix, clamped to
    /// `feedback_max` either way.
    const feedback: i32 = 300;
    const feedback_max: i32 = 600;
};

comptime {
    const others = weights.recency + weights.frequency_max + weights.same_cwd +
        weights.same_project + weights.same_prev + weights.same_branch + weights.feedback_max;
    // Feedback is signed: a success can carry -feedback_max against a failure's
    // +feedback_max, so the other factors count the clamp a second time.
    if (weights.success <= others + weights.feedback_max) @compileError("a success must outweigh every other factor");
}

/// Half-life of the recency score: a command entered a week ago is worth half
/// as much as one entered now.
const recency_half_life: i64 = 7 * 24 * 60 * 60;

/// The newest entries a `.context` ranking looks at. A 50k-entry history is
/// walked 10k deep at most, which keeps a suggestion well under 2 ms.
const scan_window = 10_000;

/// Distinct matching commands a ranking can weigh at once; a prefix matching
/// more stops the scan, as the rest are older and would rarely win.
const candidate_slots = 512;

/// One matching command during a ranking. Copies score alike except for the
/// context that differs between runs, so the best copy stands for them all,
/// and the newest copy decides whether the command failed.
const Candidate = struct {
    text: []const u8 = "",
    fp: u32 = 0,
    count: u32 = 0,
    failed: bool = false,
    best: usize = 0,
    best_points: i32 = 0,
};

/// One `noteAccepted` / `noteRejected` tally, by the prefix the suggestion was
/// shown for and the command it was about. Fingerprints, so a collision only
/// nudges the wrong command.
const Feedback = struct {
    prefix: u32 = 0,
    text: u32 = 0,
    net: i32 = 0,
    time: i64 = 0,
};

/// Feedback records kept in memory; the oldest is dropped past this.
const feedback_slots = 64;

/// A short, stable hash of a command, for `Meta.prev`. Never 0.
pub fn fingerprint(text: []const u8) u32 {
    const hash: u32 = @truncate(std.hash.Wyhash.hash(0, text));
    return if (hash == 0) 1 else hash;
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

    /// The entry to suggest for a typed `prefix`: one that starts with it and
    /// is longer. `recent` takes the newest match. `context` scores every
    /// match in the newest `scan_window` entries by frecency and context (see
    /// `weights`) and takes the highest, the newest entry on a tie. A command
    /// whose latest run failed stays below one that works. Both ranks are
    /// linear in the entries they look at.
    pub fn suggest(self: *History, prefix: []const u8, cwd: []const u8, rank: Rank) ?usize {
        self.scan_count = 0;
        if (prefix.len == 0) return null;
        const found = self.rankedMatch(prefix, cwd, rank);
        // Feedback credits the prefix a suggestion was last shown for, not the
        // longer line the user has typed since.
        if (found != null) self.prefix_fp = fingerprint(prefix);
        return found;
    }

    fn rankedMatch(self: *History, prefix: []const u8, cwd: []const u8, rank: Rank) ?usize {
        var i = self.entries.items.len;
        if (rank == .recent) {
            while (i > 0) {
                i -= 1;
                const entry = self.entries.items[i];
                if (entry.len > prefix.len and std.mem.startsWith(u8, entry, prefix)) return i;
            }
            return null;
        }

        const prefix_fp = fingerprint(prefix);
        const now = nowSeconds();
        const branch = if (cwd.len == 0) "" else self.branches.current(cwd);
        var candidates = [_]Candidate{.{}} ** candidate_slots;
        var scanned: usize = 0;
        while (i > 0 and scanned < scan_window) {
            i -= 1;
            scanned += 1;
            const entry = self.entries.items[i];
            if (entry.len <= prefix.len or !std.mem.startsWith(u8, entry, prefix)) continue;
            const fp = fingerprint(entry);
            const slot = candidateSlot(&candidates, entry, fp) orelse break;
            const c = &candidates[slot];
            if (c.count == 0) {
                // The newest copy decides whether the command failed.
                c.* = .{
                    .text = entry,
                    .fp = fp,
                    .count = 1,
                    .failed = self.meta.items[i].failed,
                    .best = i,
                    .best_points = std.math.minInt(i32),
                };
            } else {
                c.count += 1;
            }
            const points = self.contextPoints(self.meta.items[i], cwd, branch, now);
            if (points > c.best_points) {
                c.best_points = points;
                c.best = i;
            }
        }
        self.scan_count = scanned;

        var best: ?usize = null;
        var best_score: i32 = std.math.minInt(i32);
        for (candidates) |c| {
            if (c.count == 0) continue;
            var score = c.best_points + frequencyPoints(c.count) + self.feedbackPoints(prefix_fp, c.fp);
            if (!c.failed) score += weights.success;
            // Equal scores keep the newest entry, whatever order the slots
            // happen to come out in.
            if (score > best_score or (score == best_score and (best == null or c.best > best.?))) {
                best_score = score;
                best = c.best;
            }
        }
        return best;
    }

    /// What one entry scores for its context, without the factors every copy
    /// of the same command shares.
    fn contextPoints(self: *const History, m: Meta, cwd: []const u8, branch: []const u8, now: i64) i32 {
        var points = recencyPoints(m.time, now);
        if (m.cwd.len != 0 and cwd.len != 0) {
            if (std.mem.eql(u8, m.cwd, cwd)) {
                points += weights.same_cwd;
                if (self.last_fp != 0 and m.prev == self.last_fp) points += weights.same_prev;
            } else if (sameProject(m.cwd, cwd)) {
                points += weights.same_project;
            } else return points;
            // Only a recorded branch counts: an entry from outside a
            // repository says nothing either way.
            if (branch.len != 0 and std.mem.eql(u8, m.branch, branch)) points += weights.same_branch;
        }
        return points;
    }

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

    fn noteFeedback(self: *History, index: usize, delta: i32) void {
        if (self.prefix_fp == 0 or index >= self.entries.items.len) return;
        const text = fingerprint(self.entries.items[index]);
        const stamp = nowSeconds();
        const f = self.feedbackFor(self.prefix_fp, text, stamp);
        f.net += delta;
        f.time = stamp;
        self.appendFeedback(self.prefix_fp, text, delta, stamp);
    }

    /// Points the net accepts of command `text` are worth for `prefix`.
    fn feedbackPoints(self: *const History, prefix: u32, text: u32) i32 {
        for (self.feedback[0..self.feedback_len]) |f| {
            if (f.prefix != prefix or f.text != text) continue;
            const points = f.net * weights.feedback;
            return @min(@max(points, -weights.feedback_max), weights.feedback_max);
        }
        return 0;
    }

    /// The record for `prefix` and `text`, made when there is none, dropping
    /// the oldest record once the table is full.
    fn feedbackFor(self: *History, prefix: u32, text: u32, stamp: i64) *Feedback {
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
    fn appendFeedback(self: *History, prefix: u32, text: u32, delta: i32, stamp: i64) void {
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
    fn compactFeedback(self: *History) void {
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
    fn saveFeedback(self: *History, allocator: std.mem.Allocator) Error!void {
        if (self.feedback_path.len == 0) return;
        try writeFeedbackTable(allocator, self.feedback_path, self.feedback[0..self.feedback_len]);
    }
};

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

/// The candidate slot for `entry`, or a free one for it; null once every slot
/// is taken, which ends a ranking.
fn candidateSlot(candidates: []Candidate, entry: []const u8, fp: u32) ?usize {
    var slot = fp & (candidate_slots - 1);
    var probes: usize = 0;
    while (probes < candidate_slots) : (probes += 1) {
        const c = &candidates[slot];
        if (c.count == 0) return slot;
        if (c.fp == fp and std.mem.eql(u8, c.text, entry)) return slot;
        slot = (slot + 1) % candidate_slots;
    }
    return null;
}

/// `weights.recency` for an entry entered at `time`, halving every
/// `recency_half_life`. An entry with no time scores nothing.
fn recencyPoints(time: i64, now: i64) i32 {
    if (time <= 0) return 0;
    const age: i64 = if (now > time) now - time else 0;
    const halves = @divTrunc(age, recency_half_life);
    const rest = @rem(age, recency_half_life);
    const base: i64 = if (halves >= 10) 0 else @as(i64, weights.recency) >> @intCast(halves);
    // Between two halvings the score falls from `base` to half of it.
    return @intCast(base - @divTrunc(base * rest, 2 * recency_half_life));
}

/// `weights.frequency` per doubling of `count`, capped at
/// `weights.frequency_max`.
fn frequencyPoints(count: u32) i32 {
    var points: i32 = 0;
    var left = count;
    while (left > 1 and points < weights.frequency_max) : (left >>= 1) points += weights.frequency;
    return points;
}

/// True when one path is the other or lies under it, so the two directories
/// are the same project as far as paths can tell.
fn sameProject(a: []const u8, b: []const u8) bool {
    return pathUnder(a, b) or pathUnder(b, a);
}

fn pathUnder(short: []const u8, long: []const u8) bool {
    // The root is nobody's project.
    if (short.len <= 1 or long.len <= short.len) return false;
    if (!std.mem.startsWith(u8, long, short)) return false;
    return short[short.len - 1] == '/' or long[short.len] == '/';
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

fn freeCwd(allocator: std.mem.Allocator, m: Meta) void {
    if (m.cwd.len != 0) allocator.free(m.cwd);
    if (m.branch.len != 0) allocator.free(m.branch);
}

fn nowSeconds() i64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.REALTIME, &ts)) != .SUCCESS) return 0;
    return ts.sec;
}

/// How far past `limit` the file may grow before it is rewritten; rewriting
/// on every command would make appends as costly as the old full saves.
fn trimSlack(limit: usize) usize {
    return @max(limit / 2, 100);
}

/// Escapes `\` and newline so an entry fits on one line.
pub fn encode(allocator: std.mem.Allocator, out: *std.ArrayList(u8), entry: []const u8) !void {
    for (entry) |c| switch (c) {
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        else => try out.append(allocator, c),
    };
}

/// `encode` that also escapes tab, for a v3 or v4 field other than the last.
fn encodeField(allocator: std.mem.Allocator, out: *std.ArrayList(u8), field: []const u8) !void {
    for (field) |c| switch (c) {
        '\t' => try out.appendSlice(allocator, "\\t"),
        else => try encode(allocator, out, &.{c}),
    };
}

/// Reverses `encode`. Any other backslash is kept as written.
pub fn decode(allocator: std.mem.Allocator, line: []const u8) ![]u8 {
    return decodeWith(allocator, line, false);
}

fn decodeWith(allocator: std.mem.Allocator, line: []const u8, tabs: bool) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, line.len);
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            const next = line[i + 1];
            if (next == 'n' or next == '\\' or (tabs and next == 't')) {
                out.appendAssumeCapacity(switch (next) {
                    'n' => '\n',
                    't' => '\t',
                    else => '\\',
                });
                i += 1;
                continue;
            }
        }
        out.appendAssumeCapacity(line[i]);
    }
    return out.toOwnedSlice(allocator);
}

/// One v3 entry line and, for a tagged entry on a branch, its branch side
/// line, newlines included.
fn writeEntryLine(allocator: std.mem.Allocator, out: *std.ArrayList(u8), entry: []const u8, m: Meta) !void {
    try out.print(allocator, "+{d}\t", .{m.time});
    if (m.seq != 0) try out.print(allocator, "{x}.{x}", .{ sys.getpid(), m.seq });
    try out.print(allocator, "\t{x}\t", .{m.prev});
    try encodeField(allocator, out, m.cwd);
    try out.append(allocator, '\t');
    try encode(allocator, out, entry);
    try out.append(allocator, '\n');
    if (m.seq != 0 and m.branch.len != 0) {
        try out.print(allocator, "=@{x}.{x}\t", .{ sys.getpid(), m.seq });
        try encodeField(allocator, out, m.branch);
        try out.append(allocator, '\n');
    }
}

/// The fields of a v3 or v4 entry line: time, tag, prev, cwd, (v4: branch,)
/// command. A line without the `+` marker is a bare command.
const EntryFields = struct { time: []const u8 = "", tag: []const u8 = "", prev: []const u8 = "", cwd: []const u8 = "", branch: []const u8 = "", command: []const u8 };

fn splitEntry(line: []const u8, format: Format) EntryFields {
    if (line.len == 0 or line[0] != '+') return .{ .command = line };
    var fields: [5][]const u8 = .{""} ** 5;
    const wanted: usize = if (format == .v4) 5 else 4;
    var rest = line[1..];
    for (fields[0..wanted]) |*field| {
        const tab = std.mem.indexOfScalar(u8, rest, '\t') orelse return .{ .command = line };
        field.* = rest[0..tab];
        rest = rest[tab + 1 ..];
    }
    return .{ .time = fields[0], .tag = fields[1], .prev = fields[2], .cwd = fields[3], .branch = fields[4], .command = rest };
}

/// A v4 entry line as v3: the same fields without the branch after the
/// directory. Anything that is not a full v4 entry is returned as it is.
fn v4LineAsV3(allocator: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8) !void {
    if (line.len != 0 and line[0] == '+') {
        var at: usize = 0;
        var tabs: usize = 0;
        var branch_start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, line, at, '\t')) |tab| {
            tabs += 1;
            at = tab + 1;
            if (tabs == 4) branch_start = at;
            if (tabs == 5) {
                try out.appendSlice(allocator, line[0..branch_start]);
                try out.appendSlice(allocator, line[at..]);
                return;
            }
        }
    }
    try out.appendSlice(allocator, line);
}

fn parseMeta(allocator: std.mem.Allocator, line: []const u8, status_line: ?[]const u8, branch: []const u8, format: Format) !Meta {
    const fields = splitEntry(line, format);
    var m = Meta{
        .time = std.fmt.parseInt(i64, fields.time, 10) catch 0,
        .prev = std.fmt.parseInt(u32, fields.prev, 16) catch 0,
    };
    if (status_line) |status| {
        // `=TAG<TAB>STATUS<TAB>MS`
        var parts = std.mem.splitScalar(u8, status, '\t');
        _ = parts.next();
        const code = std.fmt.parseInt(u32, parts.next() orelse "0", 10) catch 0;
        m.failed = code != 0;
    }
    if (fields.cwd.len != 0) m.cwd = try decodeWith(allocator, fields.cwd, true);
    errdefer freeCwd(allocator, m);
    if (branch.len != 0) m.branch = try decodeWith(allocator, branch, true);
    return m;
}

/// The text of entry `index` of a parsed file, owned by the caller.
fn entryText(allocator: std.mem.Allocator, lines: *const Lines, index: usize) ![]u8 {
    const line = lines.list.items[index];
    return switch (lines.format) {
        .plain => allocator.dupe(u8, line),
        .v2 => decode(allocator, line),
        .v3, .v4 => decode(allocator, splitEntry(line, lines.format).command),
    };
}

const Format = enum {
    plain,
    v2,
    v3,
    v4,

    /// Entries carry time, directory and so on, and status lines.
    fn hasMeta(self: Format) bool {
        return self == .v3 or self == .v4;
    }
};

const Lines = struct {
    /// Slices into the file data, one per entry, still encoded unless plain.
    list: std.ArrayList([]const u8) = .empty,
    /// v3 and v4: each entry's status line, when one was found.
    status: std.ArrayList(?[]const u8) = .empty,
    /// v3 and v4: each entry's branch, still encoded, or empty. In v3 it comes
    /// from the `=@TAG` side line, in v4 from the entry line itself.
    branch: std.ArrayList([]const u8) = .empty,
    format: Format = .plain,

    fn deinit(self: *Lines, allocator: std.mem.Allocator) void {
        self.list.deinit(allocator);
        self.status.deinit(allocator);
        self.branch.deinit(allocator);
    }
};

fn startsWithHeader(data: []const u8, text: []const u8) bool {
    if (!std.mem.startsWith(u8, data, text)) return false;
    return data.len == text.len or data[text.len] == '\n';
}

fn formatOf(data: []const u8) Format {
    if (startsWithHeader(data, header)) return .v3;
    if (startsWithHeader(data, header_v4)) return .v4;
    if (startsWithHeader(data, header_v2)) return .v2;
    return .plain;
}

fn fileLines(allocator: std.mem.Allocator, data: []const u8) !Lines {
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
fn readFile(allocator: std.mem.Allocator, path: []const u8) !?[]u8 {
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
    var end: usize = 1;
    while (end < z.len) : (end += 1) {
        if (z[end] != '/') continue;
        z[end] = 0;
        _ = linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o700);
        z[end] = '/';
    }
    _ = linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o700);
}

fn openHistory(z: [:0]const u8, flags: linux.O) ?i32 {
    const rc = linux.openat(linux.AT.FDCWD, z.ptr, flags, 0o600);
    if (linux.errno(rc) != .SUCCESS) return null;
    return @intCast(rc);
}

/// Appends already formatted v3 lines with one `O_APPEND` write, upgrading
/// an older file first so formats never mix.
fn appendRaw(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) Error!void {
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
fn rewriteLines(allocator: std.mem.Allocator, path: []const u8, lines: *const Lines, start: usize, dropped: ?[]const bool) Error!void {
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
fn lockFor(allocator: std.mem.Allocator, path: []const u8) ?i32 {
    return lockForMode(allocator, path);
}

/// How long the feedback writers wait for the directory lock. A note is
/// written while a suggestion is accepted, on the keystroke path, so it
/// waits only a few milliseconds and is otherwise kept in memory; the
/// startup load can afford longer, and without the lock it only skips the
/// sidecar's rewrite.
const feedback_note_wait_ms = 4;
const feedback_load_wait_ms = 250;

/// `lockFor` that waits for at most `wait_ms` and then gives up rather than
/// wait for a shell that holds the lock (a stopped one would freeze
/// editing). The wait is woken on unlock (see `timed_lock.zig`), so a shell
/// writing in a burst cannot starve it.
fn lockForNb(allocator: std.mem.Allocator, path: []const u8, wait_ms: u64) ?i32 {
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

fn unlock(lock: ?i32) void {
    if (lock) |fd| _ = linux.close(fd);
}

/// Replaces the file through a temporary file and `rename`, so readers and a
/// crash only ever see the old or the new history.
fn replaceFile(allocator: std.mem.Allocator, path: []const u8, bytes: []const u8) Error!void {
    // `writeAtomic` names the temporary file randomly and creates it with
    // O_EXCL | O_NOFOLLOW, so a planted file or symlink is never written through.
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    if (!atomic_file.writeAtomic(arena.allocator(), path, bytes)) return error.HistoryFileUnwritable;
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

test "encoding round-trips backslashes and newlines" {
    const a = std.testing.allocator;
    const entry = "if true {\n  printf 'a\\nb\\\\'\n}";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try encode(a, &out, entry);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.items, '\n') == null);
    const back = try decode(a, out.items);
    defer a.free(back);
    try std.testing.expectEqualStrings(entry, back);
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

test "suggestions rank by directory, previous command and status" {
    const a = std.testing.allocator;
    var h = History{};
    defer h.deinit(a);

    // Entered in /srv after `cd /srv`, in /srv after something else, and in /tmp.
    _ = try h.recordEntered(a, "cd /srv", .{}, "/home");
    const after_cd = (try h.recordEntered(a, "make deploy", .{}, "/srv")).?.entry;
    try h.finishEntered(a, "", after_cd, 0, 5);
    _ = try h.recordEntered(a, "ls", .{}, "/srv");
    _ = try h.recordEntered(a, "make test", .{}, "/srv");
    _ = try h.recordEntered(a, "make clean", .{}, "/tmp");

    // Recency alone takes the newest match.
    try std.testing.expectEqualStrings("make clean", h.get(h.suggest("make", "/srv", .recent).?));
    // In /srv the directory wins over recency.
    try std.testing.expectEqualStrings("make test", h.get(h.suggest("make", "/srv", .context).?));
    // Right after `cd /srv`, the command that followed it there wins.
    _ = try h.recordEntered(a, "cd /srv", .{}, "/home");
    try std.testing.expectEqualStrings("make deploy", h.get(h.suggest("make", "/srv", .context).?));
    // Elsewhere, only recency is left.
    try std.testing.expectEqualStrings("make clean", h.get(h.suggest("make", "/opt", .context).?));
    // A suggestion must add something.
    try std.testing.expect(h.suggest("make clean", "/tmp", .context) == null);
    try std.testing.expect(h.suggest("", "/tmp", .context) == null);
}

test "a command whose latest run failed is suggested last" {
    const a = std.testing.allocator;
    var h = History{};
    defer h.deinit(a);

    const ok = (try h.recordEntered(a, "git push origin", .{}, "/r")).?.entry;
    try h.finishEntered(a, "", ok, 0, 1);
    const typo = (try h.recordEntered(a, "git psuh", .{}, "/r")).?.entry;
    try h.finishEntered(a, "", typo, 1, 1);
    try std.testing.expectEqualStrings("git push origin", h.get(h.suggest("git p", "/r", .context).?));
    // Failed but alone: still offered.
    try std.testing.expectEqualStrings("git psuh", h.get(h.suggest("git ps", "/r", .context).?));

    // An older successful copy follows the newest run's failure.
    var g = History{};
    defer g.deinit(a);
    const first = (try g.recordEntered(a, "npm test", .{}, "/w")).?.entry;
    try g.finishEntered(a, "", first, 0, 1);
    _ = try g.recordEntered(a, "npm install", .{}, "/x");
    const again = (try g.recordEntered(a, "npm test", .{}, "/w")).?.entry;
    try g.finishEntered(a, "", again, 1, 1);
    try std.testing.expectEqualStrings("npm install", g.get(g.suggest("npm ", "/w", .context).?));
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

test "an entry from the branch now checked out outranks a newer one from another" {
    const a = std.testing.allocator;
    var dir: TestDir = .{};
    try dir.init("branch");
    const cwd = (try fs.getCwd(a)).?;
    defer a.free(cwd);
    var root_buf: [512]u8 = undefined;
    const root = try std.fmt.bufPrint(&root_buf, "{s}/{s}", .{ cwd, dir.dir });
    var git_buf: [600]u8 = undefined;
    const git = try std.fmt.bufPrintZ(&git_buf, "{s}/.git", .{root});
    var head_buf: [620]u8 = undefined;
    const head = try std.fmt.bufPrintZ(&head_buf, "{s}/.git/HEAD", .{root});
    _ = linux.mkdirat(linux.AT.FDCWD, git.ptr, 0o700);
    defer {
        _ = fs.removeFile(head);
        _ = linux.unlinkat(linux.AT.FDCWD, git.ptr, linux.AT.REMOVEDIR);
        dir.deinit(&.{});
    }

    var h = History{};
    defer h.deinit(a);
    try checkout(head, "feat-b");
    _ = try h.recordEntered(a, "make deploy-b", .{}, root);
    try checkout(head, "feat-a");
    _ = try h.recordEntered(a, "make deploy-a", .{}, root);
    try std.testing.expectEqualStrings("feat-a", h.meta.items[1].branch);

    // The newest entry wins on the branch it came from, and loses to the
    // older one once the other branch is checked out.
    try std.testing.expectEqualStrings("make deploy-a", h.get(h.suggest("make deploy", root, .context).?));
    try checkout(head, "feat-b");
    try std.testing.expectEqualStrings("make deploy-b", h.get(h.suggest("make deploy", root, .context).?));
    // A branch neither entry came from favours neither: newest again.
    try checkout(head, "feat-c");
    try std.testing.expectEqualStrings("make deploy-a", h.get(h.suggest("make deploy", root, .context).?));
    // Detached, there is no branch to match.
    try checkout(head, "");
    try std.testing.expectEqualStrings("make deploy-a", h.get(h.suggest("make deploy", root, .context).?));
}

/// Points a test repository's HEAD at `branch` (detached when empty), through
/// a new file as git does.
fn checkout(head: [:0]const u8, branch: []const u8) !void {
    var buf: [128]u8 = undefined;
    const text = if (branch.len == 0)
        try std.fmt.bufPrint(&buf, "0123456789abcdef0123456789abcdef01234567\n", .{})
    else
        try std.fmt.bufPrint(&buf, "ref: refs/heads/{s}\n", .{branch});
    var lock_buf: [640]u8 = undefined;
    const lock = try std.fmt.bufPrintZ(&lock_buf, "{s}.lock", .{head});
    if (!fs.writeFile(lock, text)) return error.WriteFailed;
    if (linux.errno(linux.renameat(linux.AT.FDCWD, lock.ptr, linux.AT.FDCWD, head.ptr)) != .SUCCESS) return error.WriteFailed;
}

/// A scratch directory for a file test, removed with its files.
const TestDir = struct {
    dir_buf: [128]u8 = undefined,
    path_buf: [192]u8 = undefined,
    dir: []const u8 = "",

    fn init(self: *TestDir, name: []const u8) !void {
        self.dir = try std.fmt.bufPrint(&self.dir_buf, "zig-cache-history-{s}-{d}", .{ name, sys.getpid() });
        var z_buf: [160]u8 = undefined;
        const z = try std.fmt.bufPrintZ(&z_buf, "{s}", .{self.dir});
        _ = linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o700);
    }

    fn file(self: *TestDir, name: []const u8) ![]const u8 {
        return std.fmt.bufPrint(&self.path_buf, "{s}/{s}", .{ self.dir, name });
    }

    fn deinit(self: *TestDir, names: []const []const u8) void {
        var buf: [192]u8 = undefined;
        for (names) |name| if (std.fmt.bufPrintZ(&buf, "{s}/{s}", .{ self.dir, name })) |p| {
            _ = fs.removeFile(p);
        } else |_| {};
        if (std.fmt.bufPrintZ(&buf, "{s}", .{self.dir})) |top| _ = linux.unlinkat(linux.AT.FDCWD, top.ptr, linux.AT.REMOVEDIR) else |_| {}
    }
};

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

test "a command's latest failure counts however many other matches are newer" {
    const a = std.testing.allocator;
    var h = History{};
    defer h.deinit(a);

    const ok = (try h.recordEntered(a, "c ok", .{}, "/w")).?;
    try h.finishEntered(a, "", ok.entry, 0, 1);
    _ = try h.recordEntered(a, "ls", .{}, "/x");
    const bad = (try h.recordEntered(a, "c ok", .{}, "/x")).?;
    try h.finishEntered(a, "", bad.entry, 1, 1);
    var i: usize = 0;
    while (i < 70) : (i += 1) {
        var buf: [32]u8 = undefined;
        const e = (try h.recordEntered(a, try std.fmt.bufPrint(&buf, "c {d}", .{i}), .{}, "/z")).?;
        try h.finishEntered(a, "", e.entry, 0, 1);
    }
    try std.testing.expectEqualStrings("c 69", h.get(h.suggest("c ", "/w", .context).?));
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

test "recency halves every half-life and ignores unknown times" {
    const now: i64 = 1_700_000_000;
    try std.testing.expectEqual(weights.recency, recencyPoints(now, now));
    try std.testing.expectEqual(@as(i32, weights.recency / 2), recencyPoints(now - recency_half_life, now));
    try std.testing.expectEqual(@as(i32, weights.recency / 4), recencyPoints(now - 2 * recency_half_life, now));
    // Between two halvings the score keeps falling.
    const a_week = recencyPoints(now - recency_half_life, now);
    const half_a_week = recencyPoints(now - recency_half_life / 2, now);
    try std.testing.expect(half_a_week > a_week and half_a_week < weights.recency);
    // Ten half-lives is nothing left, and a clock that ran backwards is fresh.
    try std.testing.expectEqual(@as(i32, 0), recencyPoints(now - 10 * recency_half_life, now));
    try std.testing.expectEqual(@as(i32, 0), recencyPoints(0, now));
    try std.testing.expectEqual(weights.recency, recencyPoints(now + 60, now));
}

test "frequency scores each doubling up to its cap" {
    try std.testing.expectEqual(@as(i32, 0), frequencyPoints(0));
    try std.testing.expectEqual(@as(i32, 0), frequencyPoints(1));
    try std.testing.expectEqual(weights.frequency, frequencyPoints(2));
    try std.testing.expectEqual(2 * weights.frequency, frequencyPoints(4));
    try std.testing.expectEqual(3 * weights.frequency, frequencyPoints(8));
    try std.testing.expectEqual(weights.frequency_max, frequencyPoints(1000));
}

test "a project and its subdirectories are one place" {
    try std.testing.expect(sameProject("/srv/app", "/srv/app/src"));
    try std.testing.expect(sameProject("/srv/app/src", "/srv/app"));
    // Only whole path components count, and the root is nobody's project.
    try std.testing.expect(!sameProject("/srv/app", "/srv/application"));
    try std.testing.expect(!sameProject("/srv/app", ""));
    try std.testing.expect(!sameProject("/", "/srv"));
}

test "directory, project, sequence and success each decide a suggestion" {
    const a = std.testing.allocator;

    // Here beats elsewhere, even when elsewhere is newer.
    var dir = History{};
    defer dir.deinit(a);
    _ = try dir.recordEntered(a, "npm run lint", .{}, "/w");
    _ = try dir.recordEntered(a, "npm run serve", .{}, "/elsewhere");
    try std.testing.expectEqualStrings("npm run lint", dir.get(dir.suggest("npm run ", "/w", .context).?));

    // A subdirectory of this one is closer than a stranger's directory.
    var project = History{};
    defer project.deinit(a);
    _ = try project.recordEntered(a, "cargo bench", .{}, "/w/crates/core");
    _ = try project.recordEntered(a, "cargo build", .{}, "/stranger");
    try std.testing.expectEqualStrings("cargo bench", project.get(project.suggest("cargo b", "/w", .context).?));

    // After `git commit`, the command that always followed it here wins.
    var sequence = History{};
    defer sequence.deinit(a);
    _ = try sequence.recordEntered(a, "git commit -m wip", .{}, "/w");
    _ = try sequence.recordEntered(a, "git push", .{}, "/w");
    _ = try sequence.recordEntered(a, "git stash", .{}, "/w");
    _ = try sequence.recordEntered(a, "git commit -m wip", .{}, "/w");
    try std.testing.expectEqualStrings("git push", sequence.get(sequence.suggest("git ", "/w", .context).?));

    // The command that works beats the one that does not.
    var success = History{};
    defer success.deinit(a);
    const broken = (try success.recordEntered(a, "zig build", .{}, "/w")).?.entry;
    try success.finishEntered(a, "", broken, 1, 1);
    _ = try success.recordEntered(a, "zig build test", .{}, "/w");
    try std.testing.expectEqualStrings("zig build test", success.get(success.suggest("zig bu", "/w", .context).?));
}

test "a repeated workflow outranks a one-off typed last" {
    const a = std.testing.allocator;
    var h = History{};
    defer h.deinit(a);

    // `zig fmt`, then `zig build test`, again and again: the shape of a
    // session in this repository. Then a one-off, which is the newest.
    var round: usize = 0;
    while (round < 4) : (round += 1) {
        _ = try h.recordEntered(a, "zig fmt src", .{}, "/w");
        _ = try h.recordEntered(a, "zig build test", .{}, "/w");
    }
    _ = try h.recordEntered(a, "zig build-exe weird", .{}, "/w");
    try std.testing.expectEqualStrings("zig build test", h.get(h.suggest("zig build", "/w", .context).?));
    // And a sequence that is still in progress wins over both: the same
    // command is what comes next after `zig fmt`.
    _ = try h.recordEntered(a, "zig fmt src", .{}, "/w");
    try std.testing.expectEqualStrings("zig build test", h.get(h.suggest("zig b", "/w", .context).?));
}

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

test "ranking looks at no more than its scan window" {
    const a = std.testing.allocator;
    var h = History{ .limit = 100_000 };
    defer h.deinit(a);

    var i: usize = 0;
    while (i < 50_000) : (i += 1) {
        var buf: [48]u8 = undefined;
        const line = try std.fmt.bufPrint(&buf, "cmd {d} --flag", .{i});
        _ = try h.recordEntered(a, line, .{}, "/w");
    }
    // 50k entries, 10k looked at: the work a suggestion does is bounded by the
    // window, not by the history.
    try std.testing.expectEqualStrings("cmd 49999 --flag", h.get(h.suggest("cmd 499", "/w", .context).?));
    try std.testing.expectEqual(@as(usize, scan_window), h.scan_count);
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

fn testMillis() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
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

test "a success beats a failure even at the extremes of every other factor" {
    // Feedback is signed: the worst success carries -feedback_max, the best
    // failure +feedback_max, so the gap must cover twice the clamp.
    const worst_success = weights.success - weights.feedback_max;
    const best_failure = weights.recency + weights.frequency_max +
        @max(weights.same_cwd, weights.same_project) + weights.same_prev + weights.feedback_max;
    try std.testing.expect(worst_success > best_failure);
}

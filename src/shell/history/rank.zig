//! Picks the entry to suggest for what is typed.

const std = @import("std");
const linux = @import("../../base/os.zig").linux;
const fs = @import("../../base/fs.zig");
const history = @import("../history.zig");
const format_mod = @import("format.zig");
const fixtures = @import("fixture.zig");

const History = history.History;
const Meta = format_mod.Meta;
const fingerprint = format_mod.fingerprint;
const checkout = fixtures.checkout;
const TestDir = fixtures.TestDir;

/// How suggestions are picked: `let suggest = "recent"` is the newest prefix
/// match, the default `context` ranks matches as `suggest` describes.
pub const Rank = enum { context, recent };

/// What a `.context` suggestion scores for each thing it has in common with
/// the line being typed. The highest total wins; ties go to the newest entry.
pub const weights = struct {
    /// Full for a command entered just now, halving every `recency_half_life`.
    pub const recency: i32 = 1000;
    /// Per doubling of how many times the command was entered.
    const frequency: i32 = 200;
    pub const frequency_max: i32 = 1000;
    /// Entered in this directory.
    pub const same_cwd: i32 = 400;
    /// Entered in a directory under this one, or above it, which is the same
    /// project as far as the history can tell.
    pub const same_project: i32 = 250;
    /// Entered right after the command this shell ran last, in this
    /// directory: a workflow is a place and a sequence together.
    pub const same_prev: i32 = 500;
    /// Entered on the branch now checked out, in this project: two branches of
    /// one checkout are different work, which the directory cannot tell.
    pub const same_branch: i32 = 300;
    /// Its latest run exited zero; more than every other factor together, with
    /// room for feedback to differ by `2 * feedback_max` between two commands,
    /// so a command that keeps failing stays below one that works.
    pub const success: i32 = 8192;
    /// Per net accept of this command for this prefix, clamped to
    /// `feedback_max` either way.
    pub const feedback: i32 = 300;
    pub const feedback_max: i32 = 600;
};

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

pub fn rankedMatch(self: *History, prefix: []const u8, cwd: []const u8, rank: Rank) ?usize {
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
pub fn contextPoints(self: *const History, m: Meta, cwd: []const u8, branch: []const u8, now: i64) i32 {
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

pub fn nowSeconds() i64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.REALTIME, &ts)) != .SUCCESS) return 0;
    return ts.sec;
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

test "a success beats a failure even at the extremes of every other factor" {
    // Feedback is signed: the worst success carries -feedback_max, the best
    // failure +feedback_max, so the gap must cover twice the clamp.
    const worst_success = weights.success - weights.feedback_max;
    const best_failure = weights.recency + weights.frequency_max +
        @max(weights.same_cwd, weights.same_project) + weights.same_prev + weights.feedback_max;
    try std.testing.expect(worst_success > best_failure);
}

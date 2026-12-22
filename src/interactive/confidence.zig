//! How much of the completion candidates to show while typing, by
//! confidence (`let autocomplete = "auto"`). Showing everything the shell
//! knows is noise, so each keystroke's candidate set, which the editor
//! already built, is put into one of four tiers:
//!
//! - `high`: one candidate, or one clearly dominates. Only the inline dim
//!   suggestion shows, with no list.
//! - `medium`: a handful of plausible candidates. A compact list shows.
//! - `low`: too many to be useful, or a one-character word. Nothing shows
//!   until Tab, which opens the full menu as always.
//! - `none`: no candidates. Silent.
//!
//! The decision is a pure function of the candidates, the typed word and
//! whether the list was already showing for this word, so it is
//! deterministic and costs nothing beyond one pass over the candidates.

const std = @import("std");
const complete = @import("complete.zig");

pub const Tier = enum { high, medium, low, none };

/// A set whose candidates all share at least this many bytes beyond the
/// typed word has an obvious next step: the inline suggestion covers it.
pub const long_extension = 4;

/// Dominance, in order:
/// 1. One candidate that extends the typed word (the inline hint shows it).
/// 2. The history-ranked line (`ranked`, computed by `historyDominates`)
///    completes into one of the candidates: the editor shows that history
///    line inline.
/// 3. Every candidate extends the typed word and they share at least
///    `long_extension` bytes beyond it.
///
/// Otherwise the count decides. A word of one character starts a list only
/// when nothing is known about it, so it stays quiet until Tab. With `rows`
/// = N, a list starts at up to 2N candidates and, once showing for the word,
/// stays until the count passes 3N, so it does not flicker in and out as
/// the count wobbles around one threshold while typing and deleting.
pub fn classify(items: []const []const u8, typed: []const u8, ranked: bool, rows: usize, was_shown: bool) Tier {
    if (items.len == 0) return .none;
    const prefixed = allExtend(items, typed);
    if (items.len == 1 and prefixed) return .high;
    if (ranked) return .high;
    if (prefixed and complete.commonPrefix(items) >= typed.len + long_extension) return .high;
    const n = @max(rows, 1);
    if (was_shown) return if (items.len <= 3 * n) .medium else .low;
    if (typed.len < 2) return .low;
    return if (items.len <= 2 * n) .medium else .low;
}

fn allExtend(items: []const []const u8, typed: []const u8) bool {
    for (items) |item| {
        if (!std.mem.startsWith(u8, item, typed)) return false;
    }
    return true;
}

/// Whether the history suggestion `full` (a whole earlier line that begins
/// with the typed line) completes the word at `start` into one of `items`:
/// then history already ranks that candidate first and the inline
/// suggestion shows it, so no list is needed.
pub fn historyDominates(items: []const []const u8, line: []const u8, start: usize, full: []const u8) bool {
    if (start > line.len or !std.mem.startsWith(u8, full, line)) return false;
    const rest = full[start..];
    for (items) |item| {
        const word = std.mem.trimEnd(u8, item, " ");
        if (word.len == 0 or !std.mem.startsWith(u8, rest, word)) continue;
        if (rest.len == word.len or word[word.len - 1] == '/' or rest[word.len] == ' ') return true;
    }
    return false;
}

test "no candidates is silent" {
    try std.testing.expectEqual(Tier.none, classify(&.{}, "ab", false, 4, false));
}

test "one extending candidate is high" {
    try std.testing.expectEqual(Tier.high, classify(&.{"checkout "}, "ch", false, 4, false));
}

test "one candidate that only contains the word is listed" {
    try std.testing.expectEqual(Tier.medium, classify(&.{"my_file "}, "fi", false, 4, false));
}

test "a long shared extension is high" {
    const items = [_][]const u8{ "checkout-a ", "checkout-b ", "checkout-c " };
    try std.testing.expectEqual(Tier.high, classify(&items, "ch", false, 4, false));
}

test "a short shared extension is medium" {
    const items = [_][]const u8{ "cherry ", "chery ", "chew " };
    try std.testing.expectEqual(Tier.medium, classify(&items, "ch", false, 4, false));
}

test "a ranked candidate dominates" {
    const items = [_][]const u8{ "checkout ", "cherry-pick ", "chunk " };
    try std.testing.expectEqual(Tier.medium, classify(&items, "ch", false, 4, false));
    try std.testing.expectEqual(Tier.high, classify(&items, "ch", true, 4, false));
}

test "many candidates without a signal are low" {
    const items = [_][]const u8{ "aa", "ab", "ac", "ad", "ae", "af", "ag", "ah", "ai" };
    try std.testing.expectEqual(Tier.low, classify(&items, "a", false, 4, false));
    try std.testing.expectEqual(Tier.low, classify(&items, "", false, 4, false));
}

test "a one character word is low even with few candidates" {
    const items = [_][]const u8{ "ab ", "ac " };
    try std.testing.expectEqual(Tier.low, classify(&items, "a", false, 4, false));
    try std.testing.expectEqual(Tier.medium, classify(&items, "a", false, 4, true));
}

test "the list starts at 2N and stays to 3N" {
    const names = [_][]const u8{ "xa", "xb", "xc", "xd", "xe", "xf", "xg", "xh", "xi", "xj", "xk", "xl", "xm" };
    try std.testing.expectEqual(Tier.medium, classify(names[0..8], "x", false, 4, true));
    try std.testing.expectEqual(Tier.medium, classify(names[0..8], "xz", false, 4, false));
    try std.testing.expectEqual(Tier.low, classify(names[0..9], "xz", false, 4, false));
    try std.testing.expectEqual(Tier.medium, classify(names[0..9], "xz", false, 4, true));
    try std.testing.expectEqual(Tier.medium, classify(names[0..12], "xz", false, 4, true));
    try std.testing.expectEqual(Tier.low, classify(names[0..13], "xz", false, 4, true));
}

test "history dominance needs the history line to complete a candidate" {
    const items = [_][]const u8{ "checkout ", "cherry-pick " };
    try std.testing.expect(historyDominates(&items, "git ch", 4, "git checkout main"));
    try std.testing.expect(historyDominates(&items, "git ch", 4, "git checkout"));
    try std.testing.expect(!historyDominates(&items, "git ch", 4, "git chart"));
    try std.testing.expect(!historyDominates(&items, "git ch", 4, "svn checkout"));
    const dirs = [_][]const u8{"src/ "};
    try std.testing.expect(historyDominates(&dirs, "ls s", 3, "ls src/lib"));
}

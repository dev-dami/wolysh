//! The pieces of a test framework's line: names, counts, locations.

const std = @import("std");
const text_mod = @import("text.zig");
const format = @import("format.zig");
const failure = @import("failure.zig");

const startsWith = text_mod.startsWith;
const endsWith = text_mod.endsWith;
const trim = text_mod.trim;
const find = text_mod.find;
const findPos = text_mod.findPos;
const findLast = text_mod.findLast;
const parseNumber = format.parseNumber;
const Counts = failure.Counts;

/// `N word` pairs anywhere in `text`, mapped onto passed, failed and skipped.
/// A total ("4 total", "3 examples", "3 tests completed") fills in passed
/// when no pass count is given.
pub noinline fn parseCounts(text: []const u8) Counts {
    var counts = Counts{};
    var total: ?u64 = null;
    var i: usize = 0;
    while (i < text.len) {
        if (!std.ascii.isDigit(text[i]) or (i > 0 and (std.ascii.isAlphanumeric(text[i - 1]) or text[i - 1] == '.' or text[i - 1] == '/'))) {
            i += 1;
            continue;
        }
        var n: u64 = 0;
        while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) n = n *| 10 +| (text[i] - '0');
        if (i >= text.len or text[i] != ' ') continue;
        const word_start = i + 1;
        var end = word_start;
        while (end < text.len and std.ascii.isAlphabetic(text[end])) end += 1;
        const word = text[word_start..end];
        const words = struct {
            const passed = [_][]const u8{ "passed", "passing", "pass" };
            const failed = [_][]const u8{ "failed", "failing", "failures", "failure", "fail", "errors", "error" };
            const skipped = [_][]const u8{ "skipped", "skip", "ignored", "pending", "todo" };
            const totals = [_][]const u8{ "total", "examples", "example", "tests" };
        };
        if (inList(word, &words.passed)) {
            counts.passed = (counts.passed orelse 0) + n;
        } else if (inList(word, &words.failed)) {
            counts.failed = (counts.failed orelse 0) + n;
        } else if (inList(word, &words.skipped)) {
            counts.skipped = (counts.skipped orelse 0) + n;
        } else if (inList(word, &words.totals)) {
            total = n;
        }
        i = end;
    }
    if (counts.passed == null) {
        if (total) |n| counts.passed = n -| ((counts.failed orelse 0) + (counts.skipped orelse 0));
    }
    if (counts.failed == null and (counts.passed != null)) counts.failed = 0;
    return counts;
}

fn inList(word: []const u8, list: []const []const u8) bool {
    for (list) |candidate| {
        if (std.mem.eql(u8, word, candidate)) return true;
    }
    return false;
}

/// pytest's closing line: counts, then ` in 0.02s`.
pub noinline fn isPytestSummary(inner: []const u8) bool {
    if (startsWith(inner, "no tests ran in ")) return true;
    const at = findLast(inner, " in ") orelse return false;
    if (at == 0 or !std.ascii.isDigit(inner[0])) return false;
    const time = inner[at + 4 ..];
    if (time.len == 0 or !std.ascii.isDigit(time[0])) return false;
    const counts = parseCounts(inner[0..at]);
    return counts.passed != null or counts.failed != null or counts.skipped != null;
}

/// The number after `key` in `text` ("failures=2"), or 0.
pub noinline fn keyedCount(text: []const u8, key: []const u8) u64 {
    const at = find(text, key) orelse return 0;
    return leadingNumber(text[at + key.len ..]) orelse 0;
}

pub noinline fn leadingNumber(text: []const u8) ?u64 {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == 0) return null;
    return parseNumber(text[0..end]);
}

/// `add_test.go:5: expected 4, got 3`.
pub noinline fn parseGoLog(t: []const u8) ?struct { location: []const u8, message: []const u8 } {
    const go = find(t, ".go:") orelse return null;
    if (std.mem.indexOfScalar(u8, t[0..go], ' ') != null) return null;
    var i = go + 4;
    const digits = i;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    if (i == digits or !startsWith(t[i..], ": ")) return null;
    return .{ .location = t[0..i], .message = t[i + 2 ..] };
}

/// `  File "/x/test_mod.py", line 5, in test_add`.
pub noinline fn parsePythonFrame(t: []const u8) ?struct { path: []const u8, line: []const u8 } {
    const rest = t["File \"".len..];
    const close = find(rest, "\", line ") orelse return null;
    const after = rest[close + "\", line ".len ..];
    var end: usize = 0;
    while (end < after.len and std.ascii.isDigit(after[end])) end += 1;
    if (end == 0) return null;
    return .{ .path = rest[0..close], .line = after[0..end] };
}

/// `2/3 main.test.fails...FAIL (TestExpectedEqual)`.
pub noinline fn parseZigHeader(t: []const u8) ?struct { name: []const u8, rest: []const u8 } {
    var i: usize = 0;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    if (i == 0 or i >= t.len or t[i] != '/') return null;
    i += 1;
    const total = i;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    if (i == total or i >= t.len or t[i] != ' ') return null;
    const name_start = i + 1;
    const dots = findPos(t, name_start, "...") orelse return null;
    return .{ .name = t[name_start..dots], .rest = t[dots + 3 ..] };
}

pub noinline fn parenthesised(t: []const u8) []const u8 {
    const open = std.mem.indexOfScalar(u8, t, '(') orelse return t;
    const close = std.mem.lastIndexOfScalar(u8, t, ')') orelse return t[open + 1 ..];
    return if (close > open) t[open + 1 .. close] else t[open + 1 ..];
}

/// `  1) Array` → `Array`.
pub noinline fn numberedEntry(t: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < t.len and std.ascii.isDigit(t[i])) i += 1;
    if (i == 0 or !startsWith(t[i..], ") ")) return null;
    return trim(t[i + 2 ..]);
}

/// Drops a trailing duration: ` (5 ms)`, ` (5ms)`, ` 15ms`, ` 1.2s`.
pub noinline fn stripDuration(name: []const u8) []const u8 {
    const t = trim(name);
    if (endsWith(t, ")")) {
        if (findLast(t, " (")) |open| {
            if (isDuration(std.mem.trim(u8, t[open + 2 .. t.len - 1], " "))) return t[0..open];
        }
    }
    if (std.mem.lastIndexOfScalar(u8, t, ' ')) |space| {
        if (isDuration(t[space + 1 ..])) return t[0..space];
    }
    return t;
}

fn isDuration(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) i += 1;
    if (i == 0) return false;
    const unit = std.mem.trim(u8, s[i..], " ");
    return std.mem.eql(u8, unit, "ms") or std.mem.eql(u8, unit, "s");
}

/// A test file path: something with a slash or an extension.
pub noinline fn looksLikePath(s: []const u8) bool {
    const word_end = std.mem.indexOfScalar(u8, s, ' ') orelse s.len;
    const word = s[0..word_end];
    return word.len > 0 and (std.mem.indexOfScalar(u8, word, '/') != null or std.mem.indexOfScalar(u8, word, '.') != null);
}

/// `path:line` or `path:line:column`, without spaces.
pub noinline fn looksLikeLocation(s: []const u8) bool {
    if (s.len < 3 or std.mem.indexOfAny(u8, s, " \t") != null) return false;
    const colon = std.mem.indexOfScalar(u8, s, ':') orelse return false;
    if (colon == 0) return false;
    const rest = s[colon + 1 ..];
    if (rest.len == 0) return false;
    for (rest) |c| {
        if (!std.ascii.isDigit(c) and c != ':') return false;
    }
    return std.ascii.isDigit(rest[0]);
}

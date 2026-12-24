//! Tells what a line of output is: an error, a failure, a warning, a summary.

const std = @import("std");
const text_mod = @import("text.zig");

const testing = std.testing;

const startsWith = text_mod.startsWith;
const endsWith = text_mod.endsWith;
const trimLeft = text_mod.trimLeft;
const find = text_mod.find;

// --- classification ------------------------------------------------------------

/// How much a line matters to someone skimming output, in increasing order.
pub const Kind = enum(u3) {
    plain,
    warning,
    /// Counts and totals ("3 passed; 0 failed", "Ran 12 tests").
    summary,
    failure,
    @"error",

    /// Errors and failures: the lines a summary must keep.
    pub fn important(self: Kind) bool {
        return self == .failure or self == .@"error";
    }
};

const word_byte: [256]bool = blk: {
    var table = [_]bool{false} ** 256;
    for (0..256) |byte| table[byte] = std.ascii.isAlphanumeric(byte) or byte == '_' or byte >= 0x80;
    break :blk table;
};

/// The first two letters (lowercase) of every keyword `keywordAt` knows,
/// as bit `second - 'a'` of entry `first - 'a'`.
const keyword_pairs: [26]u32 = blk: {
    var table = [_]u32{0} ** 26;
    const words = [_][]const u8{
        "error",    "exception", "exit",  "fail", "fatal",     "panic", "pass", "traceback", "warn",
        "segfault", "summary",   "abort", "not",  "undefined", "core",  "ran",
    };
    for (words) |word| table[word[0] - 'a'] |= @as(u32, 1) << (word[1] - 'a');
    break :blk table;
};

const Lane = @Vector(16, u8);

/// Bit i set where `pred` holds for byte i of the 16 bytes.
inline fn laneMask(pred: @Vector(16, bool)) u16 {
    return @bitCast(pred);
}

/// Classifies one cleaned line by the words in it: errors, panics, failures,
/// warnings, and test summaries. A keyword must start a word (or a CamelCase
/// part, so `TypeError` counts) and must not run on into lowercase letters
/// (so `failover` does not). A count of zero ("0 failed", "errors=0", "no
/// warnings") makes a summary instead. Constant work per byte; no allocation.
pub fn classify(line: []const u8) Kind {
    if (isPassLine(line)) return .plain;
    var kind: Kind = markerKind(line);
    if (line.len < 16) {
        for (0..line.len) |at| {
            const byte = line[at];
            if (!std.ascii.isAlphabetic(byte)) continue;
            if (at > 0) {
                const prev = line[at - 1];
                if (word_byte[prev] and !(std.ascii.isLower(prev) and std.ascii.isUpper(byte))) continue;
            }
            if (keywordAt(line, at)) |found| kind = higher(kind, found);
        }
        return kind;
    }
    // Word starts are found sixteen bytes at a time; only those whose first
    // two letters begin some keyword are looked at more closely. The last
    // window overlaps the one before it rather than reading past the line.
    var done: usize = 0;
    while (done < line.len) {
        const window = @min(done, line.len - 16);
        const v: Lane = line[window..][0..16].*;
        const lower = laneMask(v >= @as(Lane, @splat('a'))) & laneMask(v <= @as(Lane, @splat('z')));
        const upper = laneMask(v >= @as(Lane, @splat('A'))) & laneMask(v <= @as(Lane, @splat('Z')));
        const digit = laneMask(v >= @as(Lane, @splat('0'))) & laneMask(v <= @as(Lane, @splat('9')));
        const word = lower | upper | digit | laneMask(v == @as(Lane, @splat('_'))) | laneMask(v >= @as(Lane, @splat(0x80)));
        const before: u8 = if (window > 0) line[window - 1] else ' ';
        const prev_word = (word << 1) | @intFromBool(word_byte[before]);
        const prev_lower = (lower << 1) | @intFromBool(std.ascii.isLower(before));
        // A letter after a non-word byte, or an uppercase letter after a
        // lowercase one (`TypeError`); bytes an earlier window covered are
        // skipped.
        var starts = (lower | upper) & (~prev_word | (upper & prev_lower));
        starts &= ~@as(u16, 0) << @intCast(done - window);
        while (starts != 0) : (starts &= starts - 1) {
            const at = window + @ctz(starts);
            if (at + 1 >= line.len) break;
            const first = (line[at] | 0x20) - 'a';
            const second = line[at + 1] | 0x20;
            if (second < 'a' or second > 'z' or keyword_pairs[first] & (@as(u32, 1) << @intCast(second - 'a')) == 0) continue;
            const found = keywordAt(line, at) orelse continue;
            kind = higher(kind, found);
            if (kind == .@"error") return kind;
        }
        done = window + 16;
    }
    return kind;
}

fn higher(a: Kind, b: Kind) Kind {
    return if (@intFromEnum(b) > @intFromEnum(a)) b else a;
}

/// Lines that report a pass, which can contain alarming words in test names
/// (`test parser::error_recovery ... ok`).
fn isPassLine(line: []const u8) bool {
    if (endsWith(line, " ... ok") or endsWith(line, " ... ignored") or
        endsWith(line, "...OK") or endsWith(line, "...SKIP")) return true;
    const t = trimLeft(line);
    if (startsWith(t, "--- PASS") or startsWith(t, "--- SKIP") or
        startsWith(t, "=== RUN") or startsWith(t, "✓ ") or
        startsWith(t, "✔ ") or startsWith(t, "PASS ")) return true;
    if (endsWith(t, "%]") and (find(t, " PASSED") != null or find(t, " SKIPPED") != null)) return true;
    return false;
}

/// Failure marks that test runners put in front of a test name.
fn markerKind(line: []const u8) Kind {
    const t = trimLeft(line);
    const marks = [_][]const u8{ "✕ ", "✗ ", "✘ ", "× " };
    inline for (marks) |mark| {
        if (startsWith(t, mark)) return .failure;
    }
    if (startsWith(t, "● ") and !startsWith(t, "● Console")) return .failure;
    return .plain;
}

/// The keyword starting at `line[at]`, if any.
fn keywordAt(line: []const u8, at: usize) ?Kind {
    const rest = line[at..];
    switch (std.ascii.toLower(line[at])) {
        'e' => {
            if (wordWith(line, at, "error", &.{ "s", "" })) |end| return zeroed(line, at, end, .@"error");
            if (wordWith(line, at, "exception", &.{ "s", "" }) != null) return .@"error";
            if (std.ascii.startsWithIgnoreCase(rest, "exit")) return exitStatusKind(line, at);
        },
        'f' => {
            if (wordWith(line, at, "fail", &.{ "ures", "ure", "ing", "ed", "s", "" })) |end| return zeroed(line, at, end, .failure);
            if (wordWith(line, at, "fatal", &.{""}) != null) return .@"error";
        },
        'p' => {
            if (wordWith(line, at, "panic", &.{ "ked", "s", "" }) != null) return .@"error";
            if (wordWith(line, at, "pass", &.{ "ed", "ing" }) != null and countBefore(line, at)) return .summary;
        },
        't' => if (wordWith(line, at, "traceback", &.{""}) != null) return .@"error",
        'w' => if (wordWith(line, at, "warn", &.{ "ings", "ing", "s", "" })) |end| return zeroed(line, at, end, .warning),
        's' => {
            if (std.ascii.startsWithIgnoreCase(rest, "segmentation fault") or wordWith(line, at, "segfault", &.{ "ed", "" }) != null) return .@"error";
            if (wordWith(line, at, "summary", &.{""}) != null) return .summary;
        },
        'a' => if (wordWith(line, at, "abort", &.{ "ed", "" }) != null) return .@"error",
        'n' => if (startsWith(rest, "not ok ")) return .failure,
        'u' => if (std.ascii.startsWithIgnoreCase(rest, "undefined reference")) return .@"error",
        'c' => if (std.ascii.startsWithIgnoreCase(rest, "core dumped")) return .@"error",
        'r' => if (startsWith(rest, "Ran ") and rest.len > 4 and std.ascii.isDigit(rest[4])) return .summary,
        else => {},
    }
    return null;
}

/// When `line[at..]` is `word` plus one of `suffixes` (case-insensitively)
/// and not followed by a lowercase letter or `_`, the index just past it.
fn wordWith(line: []const u8, at: usize, word: []const u8, suffixes: []const []const u8) ?usize {
    const rest = line[at..];
    if (!std.ascii.startsWithIgnoreCase(rest, word)) return null;
    for (suffixes) |suffix| {
        if (!std.ascii.startsWithIgnoreCase(rest[word.len..], suffix)) continue;
        const end = at + word.len + suffix.len;
        if (end < line.len and (std.ascii.isLower(line[end]) or line[end] == '_')) continue;
        return end;
    }
    return null;
}

/// `kind`, or `.summary` when the keyword at `line[at..end]` is counted as
/// zero: "0 failed", "no errors", "Failures: 0", "errors=0".
noinline fn zeroed(line: []const u8, at: usize, end: usize, kind: Kind) Kind {
    if (at >= 2 and line[at - 1] == ' ' and line[at - 2] == '0' and (at < 3 or !std.ascii.isDigit(line[at - 3]))) return .summary;
    if (at >= 3 and std.ascii.eqlIgnoreCase(line[at - 3 .. at], "no ") and (at < 4 or !word_byte[line[at - 4]])) return .summary;
    var i = end;
    if (i < line.len and (line[i] == ':' or line[i] == '=')) i += 1;
    while (i < line.len and line[i] == ' ') i += 1;
    if (i > end and i < line.len and line[i] == '0') {
        const after = if (i + 1 < line.len) line[i + 1] else ' ';
        if (!std.ascii.isDigit(after) and after != 'x') return .summary;
    }
    return kind;
}

/// "N passed", "N passing": a count right before the word.
fn countBefore(line: []const u8, at: usize) bool {
    return at >= 2 and line[at - 1] == ' ' and std.ascii.isDigit(line[at - 2]);
}

/// "exit status 1", "exit code: 2", "exited with code 0", "returned non-zero
/// exit status 1": an error unless the status is 0.
noinline fn exitStatusKind(line: []const u8, at: usize) ?Kind {
    var i = at + 4;
    if (std.ascii.startsWithIgnoreCase(line[i..], "ed with")) i += 7;
    if (std.ascii.startsWithIgnoreCase(line[i..], " code")) {
        i += 5;
    } else if (std.ascii.startsWithIgnoreCase(line[i..], " status")) {
        i += 7;
    } else return null;
    if (i < line.len and (line[i] == ':' or line[i] == '=')) i += 1;
    while (i < line.len and line[i] == ' ') i += 1;
    const digits_start = i;
    var value: u64 = 0;
    while (i < line.len and std.ascii.isDigit(line[i])) : (i += 1) value = value *| 10 +| (line[i] - '0');
    if (i == digits_start) return null;
    return if (value == 0) .summary else .@"error";
}

test "classification finds errors, failures, warnings and summaries" {
    const cases = [_]struct { []const u8, Kind }{
        .{ "error[E0308]: mismatched types", .@"error" },
        .{ "src/main.c:10:5: error: expected ';' before '}' token", .@"error" },
        .{ "ValueError: invalid literal for int()", .@"error" },
        .{ "Traceback (most recent call last):", .@"error" },
        .{ "thread 'main' panicked at src/main.rs:2:5:", .@"error" },
        .{ "fatal: not a git repository", .@"error" },
        .{ "Segmentation fault (core dumped)", .@"error" },
        .{ "make: *** [Makefile:3: all] Error 2", .@"error" },
        .{ "Command exited with code 3", .@"error" },
        .{ "subprocess.CalledProcessError: returned non-zero exit status 1.", .@"error" },
        .{ "test tests::it_fails ... FAILED", .failure },
        .{ "--- FAIL: TestAdd (0.00s)", .failure },
        .{ "not ok 3 - parses input", .failure },
        .{ "    ✕ adds 1 + 2 (5 ms)", .failure },
        .{ "  ● sum › adds", .failure },
        .{ "warning: unused variable: `x`", .warning },
        .{ "WARN deprecated flag", .warning },
        .{ "test result: ok. 3 passed; 0 failed; 0 ignored", .summary },
        .{ "Tests run: 3, Failures: 0, Errors: 0, Skipped: 0", .summary },
        .{ "Build finished with no errors", .summary },
        .{ "Ran 12 tests in 0.004s", .summary },
        .{ "exit status 0", .summary },
        .{ "test parser::error_recovery ... ok", .plain },
        .{ "--- PASS: TestErrorPath (0.00s)", .plain },
        .{ "Compiling failover v0.1.0", .plain },
        .{ "   1: core::panicking::panic_fmt", .plain },
        .{ "errno is fine; terrors are not errors_", .plain },
        .{ "everything is fine", .plain },
    };
    for (cases) |case| {
        testing.expectEqual(case[1], classify(case[0])) catch |err| {
            std.debug.print("classify({s})\n", .{case[0]});
            return err;
        };
    }
}

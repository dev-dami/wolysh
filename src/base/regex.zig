//! POSIX extended regular expressions, for `[[ string =~ regex ]]`.
//!
//! Matching runs a Pike VM: all threads advance over the text in lock step, so
//! time is linear in the text for a given pattern and nothing backtracks. The
//! overall match is the leftmost, then the longest, as POSIX requires. Among
//! equally good matches the captures follow the earlier alternative and greedy
//! repetition, which is also what glibc reports. Beyond POSIX, the GNU escapes
//! `\w \W \s \S \b \B \< \> \` \'` are understood. A pattern with a
//! back-reference (`\1`) cannot be matched in linear time, so it runs on a
//! backtracking matcher instead, which tries every path for the longest match
//! and gives up (no match) after a fixed amount of work.
//!
//! Text and pattern are read as UTF-8, so `.` and bracket expressions match
//! whole characters and ranges use code point order. Character classes and
//! case folding cover ASCII.

const std = @import("std");
const chars = @import("regex/chars.zig");
const parse = @import("regex/parse.zig");
const compile_mod = @import("regex/compile.zig");
const vm_mod = @import("regex/vm.zig");
const backtrack = @import("regex/backtrack.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

const Set = chars.Set;
const Parser = parse.Parser;
const Inst = compile_mod.Inst;
const Compiler = compile_mod.Compiler;
const Vm = vm_mod.Vm;
const Backtracker = backtrack.Backtracker;

pub const Error = error{
    BadRepetition,
    UnmatchedBrace,
    BadInterval,
    UnmatchedParen,
    UnmatchedBracket,
    BadClass,
    BadCollation,
    BadRange,
    TrailingBackslash,
    TooBig,
    BadBackReference,
} || Allocator.Error;

/// glibc's wording for each compile error.
pub fn errorMessage(err: Error) []const u8 {
    return switch (err) {
        error.BadRepetition => "Invalid preceding regular expression",
        error.UnmatchedBrace => "Unmatched \\{",
        error.BadInterval => "Invalid content of \\{\\}",
        error.UnmatchedParen => "Unmatched ( or \\(",
        error.UnmatchedBracket => "Unmatched [, [^, [:, [., or [=",
        error.BadClass => "Invalid character class name",
        error.BadCollation => "Invalid collation character",
        error.BadRange => "Invalid range end",
        error.TrailingBackslash => "Trailing backslash",
        error.TooBig => "Regular expression too big",
        error.BadBackReference => "Invalid back reference",
        error.OutOfMemory => "Memory exhausted",
    };
}

pub const Options = struct {
    /// Case-insensitive matching, for `shopt -s nocasematch`.
    icase: bool = false,
};

pub const Span = struct {
    start: usize,
    end: usize,
};

pub const Match = struct {
    /// `groups[0]` is the whole match and `groups[n]` the nth parenthesised
    /// group; null for a group that took no part in the match.
    groups: []const ?Span,
};

pub const Regex = struct {
    /// Holds the program, and the result of every `match`.
    allocator: Allocator,
    insts: []const Inst,
    sets: []const Set,
    /// Number of parenthesised groups.
    groups: usize,
    /// Per-thread state: two capture slots per group (group 0 is the whole
    /// match), then two progress-check slots per nullable loop.
    slots: usize,
    icase: bool,
    /// The pattern has a back-reference, which needs the backtracking matcher.
    backrefs: bool = false,

    /// The leftmost-longest match anywhere in `text`, or null.
    pub fn match(self: *const Regex, text: []const u8) Allocator.Error!?Match {
        if (self.backrefs) {
            var bt = try Backtracker.init(self, text);
            defer bt.deinit();
            return bt.run();
        }
        var vm = try Vm.init(self, text);
        defer vm.deinit();
        return vm.run();
    }
};

pub fn compile(arena: Allocator, pattern: []const u8) Error!Regex {
    return compileOptions(arena, pattern, .{});
}

pub fn compileOptions(arena: Allocator, pattern: []const u8, options: Options) Error!Regex {
    var parser = Parser{ .arena = arena, .src = pattern };
    const root = try parser.parseAlternation();
    // Outside a group an unmatched `)` is a literal, so nothing is left over.
    std.debug.assert(parser.pos == pattern.len);

    var compiler = Compiler{ .arena = arena, .loop_base = 2 * (parser.groups + 1) };
    _ = try compiler.emit(.{ .save = 0 });
    try compiler.gen(root);
    _ = try compiler.emit(.{ .save = 1 });
    _ = try compiler.emit(.match);
    return .{
        .allocator = arena,
        .insts = compiler.insts.items,
        .sets = parser.sets.items,
        .groups = parser.groups,
        .slots = compiler.loop_base + 2 * parser.loops,
        .icase = options.icase,
        .backrefs = parser.backrefs,
    };
}

/// Matches `pattern` against `text` and renders the result like bash's
/// BASH_REMATCH: the groups joined by `|`, an unset group as `-`, or null for
/// no match.
fn render(arena: Allocator, pattern: []const u8, text: []const u8, options: Options) !?[]const u8 {
    const re = try compileOptions(arena, pattern, options);
    const m = (try re.match(text)) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    for (m.groups, 0..) |group, i| {
        if (i != 0) try out.append(arena, '|');
        if (group) |span| {
            try out.appendSlice(arena, text[span.start..span.end]);
        } else {
            try out.append(arena, '-');
        }
    }
    return out.items;
}

fn expectMatch(pattern: []const u8, text: []const u8, want: ?[]const u8) !void {
    return expectMatchOptions(pattern, text, want, .{});
}

fn expectMatchOptions(pattern: []const u8, text: []const u8, want: ?[]const u8, options: Options) !void {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const got = try render(state.allocator(), pattern, text, options);
    if (want) |w| {
        if (got == null or !std.mem.eql(u8, got.?, w)) {
            std.debug.print("/{s}/ on \"{s}\": got {?s}, want {s}\n", .{ pattern, text, got, w });
            return error.TestUnexpectedResult;
        }
    } else if (got) |g| {
        std.debug.print("/{s}/ on \"{s}\": got {s}, want no match\n", .{ pattern, text, g });
        return error.TestUnexpectedResult;
    }
}

fn expectCompileError(pattern: []const u8, want: Error) !void {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    try testing.expectError(want, compile(state.allocator(), pattern));
}

test "literals, dot, anchors and alternation" {
    try expectMatch("abc", "xxabcxx", "abc");
    try expectMatch("abc", "ab", null);
    try expectMatch("a.c", "abc", "abc");
    try expectMatch("a.c", "a\nc", "a\nc");
    try expectMatch("^ab", "ab", "ab");
    try expectMatch("^ab", "cab", null);
    try expectMatch("ab$", "cab", "ab");
    try expectMatch("ab$", "abc", null);
    try expectMatch("^$", "", "");
    try expectMatch("a^b", "a^b", null);
    try expectMatch("a$b", "a$b", null);
    try expectMatch("(^a|b)", "ba", "b|b");
    try expectMatch("cat|dog", "hotdog", "dog");
    try expectMatch("a||b", "b", "b");
    try expectMatch("a|", "b", "");
    try expectMatch("(|a)b", "ab", "ab|a");
    try expectMatch("x*", "abc", "");
    try expectMatch("a)", "a)", "a)");
}

test "leftmost then longest" {
    try expectMatch("b*|abc", "abc", "abc");
    try expectMatch("a|ab|abc", "abcd", "abc");
    try expectMatch("abcd|c", "abcd", "abcd");
    try expectMatch("(a|ab)(c|bcd)(d*)", "abcd", "abcd|a|bcd|");
    try expectMatch("(a|ab)(bc|c)", "abc", "abc|a|bc");
    try expectMatch("(ab|a)(bc|c)?", "abc", "abc|ab|c");
    try expectMatch("(a*)(a*)", "aa", "aa|aa|");
    try expectMatch("(.*)-(.*)", "a-b-c", "a-b-c|a-b|c");
    try expectMatch("([0-9]+)\\.([0-9]+)", "v10.20.3", "10.20|10|20");
    try expectMatch("(a|(b))*", "ba", "ba|a|b");
    try expectMatch("(a){2,3}", "aaaa", "aaa|a");
    try expectMatch("(a)|b", "b", "b|-");
    try expectMatch("(a)(b)?", "a", "a|a|-");
    try expectMatch("()", "x", "|");
    try expectMatch("(^)*", "b", "|");
    try expectMatch("(a*)*", "b", "|");
    try expectMatch("(a*)*", "aa", "aa|aa");
    try expectMatch("(a|b)*c", "abac", "abac|a");
    try expectMatch("(a|)+", "aa", "aa|a");
    try expectMatch("(a?)*", "ab", "a|a");
    try expectMatch("(a*)*b", "aab", "aab|aa");
    try expectMatch("(a*){0,3}", "b", "|");
    try expectMatch("(b|a*)*", "ab", "ab|b");
    try expectMatch("((a)|b)*", "ab", "ab|b|a");
    try expectMatch("(a*)+", "aab", "aa|aa");
}

test "repetition" {
    try expectMatch("a*", "aaa", "aaa");
    try expectMatch("a+", "baaa", "aaa");
    try expectMatch("ba?c", "bc", "bc");
    try expectMatch("a**", "aaa", "aaa");
    try expectMatch("a+?", "aaa", "aaa");
    try expectMatch("a{3}", "aaaa", "aaa");
    try expectMatch("a{2,}", "aaaa", "aaaa");
    try expectMatch("a{1,2}", "aaa", "aa");
    try expectMatch("a{,2}", "aaa", "aa");
    try expectMatch("a{,}", "aaa", "aaa");
    try expectMatch("a{0}b", "ab", "b");
    try expectMatch("(a{0})b", "ab", "b|");
    try expectMatch("a{1,2}{2}", "aaaa", "aaaa");
    try expectMatch("a{1,2}?", "aaa", "aa");
    try expectMatch("a\\{2\\}", "a{2}", "a{2}");
}

test "bracket expressions" {
    try expectMatch("[abc]+", "xxbcay", "bca");
    try expectMatch("[^abc]+", "abxyc", "xy");
    try expectMatch("[a-c]+", "xabcd", "abc");
    try expectMatch("[]a]+", "x]a]", "]a]");
    try expectMatch("[^]a]+", "]xy", "xy");
    try expectMatch("[a-]+", "x-a-", "-a-");
    try expectMatch("[%--]", "+", "+");
    try expectMatch("[\\n]", "\\", "\\");
    try expectMatch("[a\\]]+", "a\\]", "\\]");
    try expectMatch("[[:alpha:][:digit:]]+", "--a1b2--", "a1b2");
    try expectMatch("[[:space:]]+", "a \t\nb", " \t\n");
    try expectMatch("[[:upper:][:punct:]]+", "aB!c", "B!");
    try expectMatch("[[:xdigit:]]+", "xyzBEEF", "BEEF");
    try expectMatch("[[.-.]]", "-", "-");
    try expectMatch("[[=a=]]", "a", "a");
    try expectMatch("[^a]", "\n", "\n");
    try expectMatch("[é]", "xé", "é");
    try expectMatch("^.$", "é", "é");
    try expectMatch("[^a]", "é", "é");
}

test "escapes" {
    try expectMatch("\\.", "a.b", ".");
    try expectMatch("\\n", "n", "n");
    try expectMatch("\\x", "x", "x");
    try expectMatch("a\\|b", "a|b", "a|b");
    try expectMatch("\\(a\\)", "(a)", "(a)");
    try expectMatch("\\w+", "  ab_1 ", "ab_1");
    try expectMatch("\\W+", "ab, cd", ", ");
    try expectMatch("\\s\\S", "a b", " b");
    try expectMatch("\\bb", "ab b", "b");
    try expectMatch("\\<b\\>", "ab b", "b");
    try expectMatch("\\B", "ab", "");
    try expectMatch("a\\'", "ba", "a");
    try expectMatch("\\`a", "ba", null);
    try expectMatch("\\>a", "a", null);
    try expectMatch("\\*", "a*", "*");
}

test "case-insensitive matching" {
    try expectMatchOptions("A", "xa", "a", .{ .icase = true });
    try expectMatchOptions("[B-D]+", "abcde", "bcd", .{ .icase = true });
    try expectMatchOptions("[[:upper:]]+", "abC", "abC", .{ .icase = true });
    try expectMatchOptions("[^a]", "A", null, .{ .icase = true });
    try expectMatch("A", "a", null);
}

test "invalid patterns" {
    try expectCompileError("*a", error.BadRepetition);
    try expectCompileError("+a", error.BadRepetition);
    try expectCompileError("a|*b", error.BadRepetition);
    try expectCompileError("(*b)", error.BadRepetition);
    try expectCompileError("^*b", error.BadRepetition);
    try expectCompileError("$*", error.BadRepetition);
    try expectCompileError("\\b*", error.BadRepetition);
    try expectCompileError("{a}", error.BadRepetition);
    try expectCompileError("a{", error.UnmatchedBrace);
    try expectCompileError("a{1", error.UnmatchedBrace);
    try expectCompileError("a{1x", error.UnmatchedBrace);
    try expectCompileError("a{x}", error.BadInterval);
    try expectCompileError("a{}", error.BadInterval);
    try expectCompileError("a{2,1}", error.BadInterval);
    try expectCompileError("a{1,2,3}", error.BadInterval);
    try expectCompileError("a{32768}", error.TooBig);
    try expectCompileError("(a", error.UnmatchedParen);
    try expectCompileError("[a", error.UnmatchedBracket);
    try expectCompileError("[]", error.UnmatchedBracket);
    try expectCompileError("[[:alpha:]", error.UnmatchedBracket);
    try expectCompileError("[[:alpha", error.UnmatchedBracket);
    try expectCompileError("[[:foo:]]", error.BadClass);
    try expectCompileError("[[.space.]]", error.BadCollation);
    try expectCompileError("[z-a]", error.BadRange);
    try expectCompileError("[a-c-e]", error.BadRange);
    try expectCompileError("[[:alpha:]-z]", error.BadRange);
    try expectCompileError("[a-[:alpha:]]", error.BadRange);
    try expectCompileError("\\", error.TrailingBackslash);
    try expectCompileError("\\1", error.BadBackReference);
    try expectCompileError("(a)\\2", error.BadBackReference);
    try expectCompileError("(((a{100}){100}){100})", error.TooBig);
    try testing.expectEqualStrings("Unmatched ( or \\(", errorMessage(error.UnmatchedParen));
}

test "back-references" {
    try expectMatch("(a)\\1", "xaay", "aa|a");
    try expectMatch("(a+)b\\1", "aabaa", "aabaa|aa");
    try expectMatch("(.)(.)\\2\\1", "xabbay", "abba|a|b");
    try expectMatch("^(a|b)\\1$", "ab", null);
    try expectMatch("(a*)\\1", "aaaa", "aaaa|aa");
    try expectMatchOptions("(a)\\1", "aA", "aA|a", .{ .icase = true });
}

test "matching time is linear in the text" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    // Exponential for a backtracking matcher.
    const text = try arena.alloc(u8, 5000);
    @memset(text, 'a');
    const re = try compile(arena, "(a*)*(a|aa)*b");
    try testing.expect((try re.match(text)) == null);
    const nested = try compile(arena, "^(a+)+$");
    const m = (try nested.match(text)).?;
    try testing.expectEqual(@as(usize, 5000), m.groups[0].?.end);
}

test "invalid UTF-8 bytes match only themselves" {
    try expectMatch("\xff", "a\xffb", "\xff");
    try expectMatch(".", "\xff", "\xff");
    try expectMatch("[^a]", "\xfe", "\xfe");
    try expectMatch("\xff", "\xfe", null);
}

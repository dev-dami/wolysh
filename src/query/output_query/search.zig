//! Fuzzy find and grep over the lines of a text.

const std = @import("std");
const fuzzy = @import("../../base/fuzzy.zig");
const regex = @import("../../base/regex.zig");
const lines_mod = @import("lines.zig");
const text_mod = @import("text.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

const Line = lines_mod.Line;
const LineIterator = lines_mod.LineIterator;
const Cleaner = text_mod.Cleaner;
const cleanAlloc = text_mod.cleanAlloc;
const findSubstring = text_mod.findSubstring;

// --- fuzzy find ------------------------------------------------------------------

pub const FindMatch = struct {
    line: Line,
    /// The cleaned line, which `positions` index.
    text: []const u8,
    score: i32,
    /// Byte offsets in `text` of the matched query characters, ascending.
    positions: []const u32,
};

pub const FindResult = struct {
    /// Best first; equal scores keep their original order.
    matches: []const FindMatch,
    /// How many lines matched at all.
    total: u64,
};

/// The `limit` lines that best match `query`, scored like fzf: every
/// space-separated term must appear in the line as a subsequence, scores add
/// up, and consecutive characters and word starts score higher. Smart case:
/// case-insensitive unless the query has an uppercase letter.
pub fn fuzzyFind(arena: Allocator, text: []const u8, query: []const u8, limit: usize) Allocator.Error!FindResult {
    const case_sensitive = fuzzy.hasUpper(query);
    var terms: std.ArrayList([]const u8) = .empty;
    var words = std.mem.tokenizeScalar(u8, query, ' ');
    while (words.next()) |word| {
        try terms.append(arena, if (case_sensitive) word else try std.ascii.allocLowerString(arena, word));
    }
    if (terms.items.len == 0) return .{ .matches = &.{}, .total = 0 };

    const Candidate = struct { score: i32, line: Line };
    const Queue = std.PriorityQueue(Candidate, void, struct {
        // Worst first: lower score, then the later line.
        fn order(_: void, a: Candidate, b: Candidate) std.math.Order {
            if (a.score != b.score) return std.math.order(a.score, b.score);
            return std.math.order(b.line.number, a.line.number);
        }
    }.order);
    var best: Queue = .empty;
    var matcher = fuzzy.Matcher.init(arena);
    var cleaner = Cleaner.init(arena);
    var total: u64 = 0;

    var it = LineIterator.init(text);
    lines: while (it.next()) |line| {
        const cleaned = try cleaner.cleanLine(text, line);
        var score: i32 = 0;
        for (terms.items) |term| {
            score += (try matcher.match(cleaned, term, case_sensitive, null)) orelse continue :lines;
        }
        total += 1;
        if (limit == 0) continue;
        const candidate = Candidate{ .score = score, .line = line };
        if (best.count() < limit) {
            try best.push(arena, candidate);
        } else if (best.peek().?.score < score) {
            // Equal scores never displace: the earlier line already won.
            _ = best.pop();
            try best.push(arena, candidate);
        }
    }

    const winners = try arena.alloc(FindMatch, best.count());
    var index = winners.len;
    while (best.pop()) |candidate| {
        index -= 1;
        const cleaned = try cleanAlloc(arena, candidate.line.bytes(text));
        var positions: std.ArrayList(u32) = .empty;
        for (terms.items) |term| _ = try matcher.match(cleaned, term, case_sensitive, &positions);
        std.sort.heap(u32, positions.items, {}, std.sort.asc(u32));
        winners[index] = .{
            .line = candidate.line,
            .text = cleaned,
            .score = candidate.score,
            .positions = dedupeSorted(positions.items),
        };
    }
    return .{ .matches = winners, .total = total };
}

fn dedupeSorted(items: []u32) []u32 {
    if (items.len == 0) return items;
    var kept: usize = 1;
    for (items[1..]) |item| {
        if (item != items[kept - 1]) {
            items[kept] = item;
            kept += 1;
        }
    }
    return items[0..kept];
}

// --- grep ------------------------------------------------------------------------

pub const GrepOptions = struct {
    /// Treat the pattern as a POSIX extended regex (see `regex.zig`).
    regex: bool = false,
    ignore_case: bool = false,
    /// Matches kept; later ones are only counted.
    limit: usize = 100,
};

pub const Span = struct { start: u32, end: u32 };

pub const GrepMatch = struct {
    line: Line,
    /// The cleaned line, which `spans` index.
    text: []const u8,
    spans: []const Span,
};

pub const GrepResult = struct {
    /// In line order.
    matches: []const GrepMatch,
    /// How many lines matched at all.
    total: u64,
};

/// Lines containing `pattern`, as a substring or a regex, with the matched
/// spans. A substring search reports every occurrence on a line; a regex
/// reports its leftmost-longest match.
pub fn grep(arena: Allocator, text: []const u8, pattern: []const u8, options: GrepOptions) (Allocator.Error || regex.Error)!GrepResult {
    var compiled: ?regex.Regex = null;
    // The regex matcher allocates per call; a scratch arena reset for every
    // line keeps a large input from accumulating that.
    var scratch_state = std.heap.ArenaAllocator.init(arena);
    defer scratch_state.deinit();
    if (options.regex) {
        compiled = try regex.compileOptions(arena, pattern, .{ .icase = options.ignore_case });
        compiled.?.allocator = scratch_state.allocator();
    }
    const needle = if (options.ignore_case and !options.regex) try std.ascii.allocLowerString(arena, pattern) else pattern;

    var matches: std.ArrayList(GrepMatch) = .empty;
    var spans: std.ArrayList(Span) = .empty;
    var cleaner = Cleaner.init(arena);
    var total: u64 = 0;
    // A plain line reads the same raw and cleaned, so one search through the
    // whole text finds the next plain line worth looking at; the lines in
    // between cost only their splitting.
    const skip_ahead = !options.regex and needle.len != 0 and std.mem.indexOfAny(u8, needle, "\r\n") == null;
    var next_hit: ?usize = if (skip_ahead) findSubstring(text, needle, 0, options.ignore_case) else null;
    var it = LineIterator.init(text);
    while (it.next()) |line| {
        if (skip_ahead and line.plain) {
            if (next_hit) |hit| {
                if (hit < line.start) next_hit = findSubstring(text, needle, line.start, options.ignore_case);
            }
            const hit = next_hit orelse continue;
            if (hit >= line.end) continue;
        }
        const cleaned = try cleaner.cleanLine(text, line);
        spans.clearRetainingCapacity();
        if (compiled) |*re| {
            _ = scratch_state.reset(.retain_capacity);
            const found = (try re.match(cleaned)) orelse continue;
            const whole = found.groups[0] orelse continue;
            try spans.append(arena, .{ .start = @intCast(whole.start), .end = @intCast(whole.end) });
        } else {
            if (needle.len == 0) {
                try spans.append(arena, .{ .start = 0, .end = 0 });
            } else {
                var from: usize = 0;
                while (findSubstring(cleaned, needle, from, options.ignore_case)) |at| {
                    try spans.append(arena, .{ .start = @intCast(at), .end = @intCast(at + needle.len) });
                    from = at + needle.len;
                }
            }
            if (spans.items.len == 0) continue;
        }
        total += 1;
        if (matches.items.len < options.limit) {
            try matches.append(arena, .{
                .line = line,
                .text = if (cleaned.ptr == line.bytes(text).ptr) cleaned else try arena.dupe(u8, cleaned),
                .spans = try arena.dupe(Span, spans.items),
            });
        }
    }
    return .{ .matches = matches.items, .total = total };
}

test "fuzzy find ranks word matches first, keeps ties in order, and reports positions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text =
        \\cargo build finished
        \\error: connection refused by peer
        \\recon nection was re fused
        \\ConnectionRefused (uppercase)
        \\nothing here
        \\error: connection refused by peer
    ;
    const result = try fuzzyFind(arena, text, "connection refused", 10);
    try testing.expectEqual(@as(u64, 4), result.total);
    // Smart case: lowercase matches either case; the exact phrase wins and
    // identical lines keep their order.
    try testing.expectEqual(@as(u64, 2), result.matches[0].line.number);
    try testing.expectEqual(@as(u64, 6), result.matches[1].line.number);
    try testing.expectEqual(@as(u64, 3), result.matches[result.matches.len - 1].line.number);
    try testing.expect(result.matches[0].score > result.matches[result.matches.len - 1].score);
    const first = result.matches[0];
    try testing.expectEqual(@as(usize, "connectionrefused".len), first.positions.len);
    for (first.positions) |pos| try testing.expect(first.text[pos] != ' ');
    try testing.expectEqualStrings("connection", first.text[first.positions[0] .. first.positions[0] + 10]);

    // An uppercase letter makes the search case-sensitive.
    const upper = try fuzzyFind(arena, text, "Refused", 10);
    try testing.expectEqual(@as(u64, 1), upper.total);
    try testing.expectEqual(@as(u64, 4), upper.matches[0].line.number);

    // Every term must match; the limit keeps the best.
    try testing.expectEqual(@as(u64, 0), (try fuzzyFind(arena, text, "connection zebra", 10)).total);
    const best = try fuzzyFind(arena, text, "refused", 1);
    try testing.expectEqual(@as(usize, 1), best.matches.len);
    try testing.expectEqual(@as(u64, 4), best.total);
}

test "fuzzy find matches through ANSI escapes and CRLF" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "plain\r\n\x1b[31mtimeout\x1b[0m after 30s\r\nother\r\n";
    const result = try fuzzyFind(arena, text, "timeout", 5);
    try testing.expectEqual(@as(usize, 1), result.matches.len);
    try testing.expectEqualStrings("timeout after 30s", result.matches[0].text);
    try testing.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 5, 6 }, result.matches[0].positions);
}

test "grep finds substrings, ignores case on request, and runs regexes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "abc abc\nABC\n\x1b[1mab\x1b[0mc\nnone\r\nx abc\n";
    const plain = try grep(arena, text, "abc", .{});
    try testing.expectEqual(@as(u64, 3), plain.total);
    try testing.expectEqual(@as(usize, 2), plain.matches[0].spans.len);
    try testing.expectEqual(Span{ .start = 4, .end = 7 }, plain.matches[0].spans[1]);
    try testing.expectEqual(@as(u64, 3), plain.matches[1].line.number);
    try testing.expectEqualStrings("abc", plain.matches[1].text);

    const folded = try grep(arena, text, "ABC", .{ .ignore_case = true, .limit = 2 });
    try testing.expectEqual(@as(u64, 4), folded.total);
    try testing.expectEqual(@as(usize, 2), folded.matches.len);

    const re = try grep(arena, text, "^x a.c$", .{ .regex = true });
    try testing.expectEqual(@as(u64, 1), re.total);
    try testing.expectEqual(@as(u64, 5), re.matches[0].line.number);
    try testing.expectError(error.UnmatchedParen, grep(arena, text, "(", .{ .regex = true }));
}

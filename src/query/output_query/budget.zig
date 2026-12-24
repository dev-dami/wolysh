//! Cuts a text to a number of bytes, keeping the lines that matter most.

const std = @import("std");
const lines_mod = @import("lines.zig");
const text_mod = @import("text.zig");
const classify_mod = @import("classify.zig");
const format = @import("format.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const testing = std.testing;

const Error = lines_mod.Error;
const Line = lines_mod.Line;
const LineIterator = lines_mod.LineIterator;
const countLines = lines_mod.countLines;
const lineAt = lines_mod.lineAt;
const Cleaner = text_mod.Cleaner;
const cleanAlloc = text_mod.cleanAlloc;
const trim = text_mod.trim;
const classify = classify_mod.classify;
const writeJsonString = format.writeJsonString;
const jsonStringLen = format.jsonStringLen;
const utf8Prefix = format.utf8Prefix;
const put = format.put;
const putByte = format.putByte;
const writeNumber = format.writeNumber;
const writeGrouped = format.writeGrouped;
const digitCount = format.digitCount;

// --- budget --------------------------------------------------------------------

pub const Format = enum { text, json };

pub const BudgetOptions = struct {
    format: Format = .text,
    /// Show lines as they were, escapes and all; matching still ignores them.
    raw: bool = false,
    /// Leading and trailing lines worth keeping for orientation.
    head: usize = 3,
    tail: usize = 5,
    /// Lines kept around each error or failure, when there is room.
    context_before: usize = 2,
    context_after: usize = 2,
    /// Longer lines are cut, with a note of how much was dropped.
    max_line_bytes: usize = 512,
};

/// Priority tiers of the candidate lines, highest first.
const tier_important = 0;
const tier_summary = 1;
const tier_context = 2;
const tier_warning = 3;
const tier_count = 4;

const max_context = 16;

/// Candidate lines of one priority: the first `cap` and, once more arrive,
/// the last `cap`. Selection takes lines alternately from both ends, so
/// nothing in between could be chosen anyway.
const Tier = struct {
    first: std.ArrayList(Line) = .empty,
    /// Ring of the latest lines past `first`, allocated on overflow.
    last: []Line = &.{},
    overflow: u64 = 0,

    fn keep(self: *Tier, arena: Allocator, line: Line, cap: usize) Allocator.Error!void {
        if (self.first.items.len < cap) return self.first.append(arena, line);
        if (self.last.len == 0) self.last = try arena.alloc(Line, cap);
        self.last[@intCast(self.overflow % self.last.len)] = line;
        self.overflow += 1;
    }

    /// The kept lines, in order.
    fn lines(self: *const Tier, arena: Allocator) Allocator.Error![]const Line {
        if (self.overflow == 0) return self.first.items;
        const n: usize = @intCast(@min(self.overflow, self.last.len));
        const all = try arena.alloc(Line, self.first.items.len + n);
        @memcpy(all[0..self.first.items.len], self.first.items);
        const oldest = self.overflow - n;
        for (0..n) |k| all[self.first.items.len + k] = self.last[@intCast((oldest + k) % self.last.len)];
        return all;
    }
};

/// A summary of `text` that never exceeds `max_bytes`. If the whole text
/// fits it is returned as is (cleaned unless `options.raw`). Otherwise the
/// result keeps, in original order and as room allows: the first and last
/// lines, the last few and first few lines, error and failure lines, summary
/// lines, a little context around the errors, then warnings. Each run of
/// dropped lines becomes one marker naming its exact line range and size,
/// `[… 9,812 lines (1,203,331 bytes) elided; lines 41–9852 …]`, so the
/// caller can ask for exactly that range. Among equally important lines the
/// first and last are taken before the ones in the middle, so both the first
/// error and the closing summary survive a small budget. With `.json` the result is JSON lines,
/// `{"type":"line","line":N,"text":"…"}` and
/// `{"type":"elided","from":A,"to":B,"lines":K,"bytes":X}`, and the budget
/// covers that encoding.
pub fn budget(arena: Allocator, text: []const u8, max_bytes: usize, options: BudgetOptions) Error![]u8 {
    var b = try Budgeter.init(arena, text, max_bytes, options);
    try b.scan();
    var out: Writer.Allocating = .init(arena);
    if (b.whole_cost <= max_bytes) {
        try b.renderAll(&out.writer);
    } else {
        try b.select();
        try b.renderSelected(&out.writer);
    }
    var result = out.written();
    if (result.len > max_bytes) {
        // Only when not even one elision marker fits.
        result = result[0..if (options.format == .json) 0 else utf8Prefix(result, max_bytes).len];
    }
    return result;
}

const Budgeter = struct {
    arena: Allocator,
    text: []const u8,
    max_bytes: usize,
    options: BudgetOptions,
    max_line: usize,
    cleaner: Cleaner,

    tiers: [tier_count]Tier = .{ .{}, .{}, .{}, .{} },
    head: std.ArrayList(Line) = .empty,
    /// Ring of the last `options.tail` lines.
    tail: []Line,
    tail_count: u64 = 0,
    first: ?Line = null,
    last: ?Line = null,
    total_lines: u64 = 0,
    whole_cost: usize = 0,

    selected: std.ArrayList(Line) = .empty,
    chosen: std.DynamicBitSetUnmanaged = .{},
    used: usize = 0,
    marker_max: usize = 0,

    fn init(arena: Allocator, text: []const u8, max_bytes: usize, options: BudgetOptions) Allocator.Error!Budgeter {
        var opts = options;
        opts.context_before = @min(opts.context_before, max_context);
        return .{
            .arena = arena,
            .text = text,
            .max_bytes = max_bytes,
            .options = opts,
            .max_line = @min(options.max_line_bytes, @max(80, max_bytes / 4)),
            .cleaner = Cleaner.init(arena),
            .tail = try arena.alloc(Line, options.tail),
        };
    }

    fn scan(self: *Budgeter) Error!void {
        // A tier never needs more lines than could fit: each costs at least
        // two bytes. Later lines of a full tier would lose to earlier ones.
        const cap = self.max_bytes / 2 + 1;
        // Ring of the last `context_before` non-blank lines.
        var before: [max_context]Line = undefined;
        var before_start: usize = 0;
        var before_len: usize = 0;
        var pending_after: usize = 0;
        var it = LineIterator.init(self.text);
        while (it.next()) |line| {
            const raw = line.bytes(self.text);
            const cleaned = try self.cleaner.cleanLine(self.text, line);
            const shown = if (self.options.raw) raw else cleaned;
            self.whole_cost +|= self.lineCost(line.number, shown, false);
            if (self.first == null) self.first = line;
            self.last = line;
            // Blank lines are never worth a byte on their own; they only
            // show up to fill a gap that a marker would cost more to describe.
            if (trim(cleaned).len == 0) continue;
            if (line.number <= self.options.head) try self.head.append(self.arena, line);
            if (self.tail.len != 0) self.tail[@intCast(self.tail_count % self.tail.len)] = line;
            self.tail_count += 1;

            const kind = classify(cleaned);
            if (kind.important()) {
                try self.keep(tier_important, line, cap);
                for (0..before_len) |k| try self.keep(tier_context, before[(before_start + k) % max_context], cap);
                pending_after = self.options.context_after;
            } else {
                if (kind == .summary) try self.keep(tier_summary, line, cap);
                if (kind == .warning) try self.keep(tier_warning, line, cap);
                if (pending_after > 0) {
                    try self.keep(tier_context, line, cap);
                    pending_after -= 1;
                }
            }
            if (self.options.context_before > 0) {
                if (before_len == self.options.context_before) {
                    before[(before_start + before_len) % max_context] = line;
                    before_start = (before_start + 1) % max_context;
                } else {
                    before[(before_start + before_len) % max_context] = line;
                    before_len += 1;
                }
            }
        }
        self.total_lines = it.number;
    }

    fn keep(self: *Budgeter, tier: usize, line: Line, cap: usize) Allocator.Error!void {
        try self.tiers[tier].keep(self.arena, line, cap);
    }

    /// Bytes one shown line costs; `cut` applies the long-line limit.
    fn lineCost(self: *const Budgeter, number: u64, shown: []const u8, cut: bool) usize {
        var len = shown.len;
        var suffix: usize = 0;
        if (cut and shown.len > self.max_line) {
            len = utf8Prefix(shown, self.max_line).len;
            suffix = cutSuffixLen(shown.len - len);
        }
        return switch (self.options.format) {
            .text => len + suffix + 1,
            .json => blk: {
                const body = if (cut and suffix != 0) jsonStringLen(utf8Prefix(shown, self.max_line)) + suffix else jsonStringLen(shown);
                break :blk "{\"type\":\"line\",\"line\":".len + digitCount(number) + ",\"text\":".len + body + "}\n".len;
            },
        };
    }

    /// What showing `line` costs, cut to the long-line limit. Selection
    /// asks this from several places, so it is one shared call.
    noinline fn shownCost(self: *Budgeter, line: Line) Allocator.Error!usize {
        return self.lineCost(line.number, try self.shownText(line), true);
    }

    fn shownText(self: *Budgeter, line: Line) Allocator.Error![]const u8 {
        const raw = line.bytes(self.text);
        return if (self.options.raw) raw else self.cleaner.cleanLine(self.text, line);
    }

    noinline fn select(self: *Budgeter) Error!void {
        const n = self.total_lines;
        self.chosen = try std.DynamicBitSetUnmanaged.initEmpty(self.arena, @intCast(n + 2));
        // Virtual lines 0 and n+1 bound the text, so a gap at either end
        // still costs one marker.
        self.chosen.set(0);
        self.chosen.set(@intCast(n + 1));
        self.marker_max = try self.markerBound();
        self.used = self.marker_max;

        if (self.first) |line| _ = try self.tryAdd(line);
        if (self.last) |line| _ = try self.tryAdd(line);
        // Orientation lines first, but with at most a third of the budget,
        // so they cannot crowd out the errors.
        try self.addEdges(self.max_bytes / 3);
        try self.addTier(tier_important);
        try self.addTier(tier_summary);
        try self.addEdges(self.max_bytes);
        try self.addTier(tier_context);
        try self.addTier(tier_warning);
        try self.fillShortGaps();
    }

    /// The tier's lines alternately from the front and the back.
    noinline fn addTier(self: *Budgeter, tier: usize) Error!void {
        const lines = try self.tiers[tier].lines(self.arena);
        var front: usize = 0;
        var back = lines.len;
        while (front < back) {
            _ = try self.tryAdd(lines[front]);
            front += 1;
            if (front == back) break;
            back -= 1;
            _ = try self.tryAdd(lines[back]);
        }
    }

    /// A gap of a few short lines can cost less shown than described: two
    /// blank lines are two bytes, their marker about sixty. Such gaps are
    /// filled in, which only ever lowers the total.
    noinline fn fillShortGaps(self: *Budgeter) Error!void {
        const kept = try self.arena.dupe(Line, self.selected.items);
        std.sort.heap(Line, kept, {}, lessByNumber);
        var prev_number: u64 = 0;
        var prev_next: usize = 0;
        for (0..kept.len + 1) |i| {
            const number = if (i < kept.len) kept[i].number else self.total_lines + 1;
            const gap = number - prev_number - 1;
            if (gap >= 1 and gap <= 4) {
                var cost: usize = 0;
                var it = LineIterator.initAt(self.text, prev_next, prev_number);
                for (0..@intCast(gap)) |_| cost += try self.shownCost(it.next().?);
                if (cost <= self.marker_max) {
                    it = LineIterator.initAt(self.text, prev_next, prev_number);
                    for (0..@intCast(gap)) |_| {
                        const line = it.next().?;
                        self.chosen.set(@intCast(line.number));
                        try self.selected.append(self.arena, line);
                    }
                    self.used = self.used + cost - self.marker_max;
                }
            }
            if (i < kept.len) {
                prev_number = kept[i].number;
                prev_next = kept[i].next;
            }
        }
    }

    /// The tail (newest first), then the head, while `used` stays within `limit`.
    noinline fn addEdges(self: *Budgeter, limit: usize) Error!void {
        const kept = @min(self.tail_count, self.tail.len);
        var i: u64 = 0;
        while (i < kept) : (i += 1) {
            const slot = (self.tail_count - 1 - i) % self.tail.len;
            if (!try self.addEdge(self.tail[@intCast(slot)], limit)) break;
        }
        for (self.head.items) |line| {
            if (!try self.addEdge(line, limit)) break;
        }
    }

    /// False once `line` would take `used` past `limit`; edges stop there
    /// so that they stay contiguous.
    fn addEdge(self: *Budgeter, line: Line, limit: usize) Error!bool {
        if (self.chosen.isSet(@intCast(line.number))) return true;
        if (self.used + try self.shownCost(line) > limit) return false;
        _ = try self.tryAdd(line);
        return true;
    }

    /// Selects `line` if its cost, including any change in the number of
    /// markers, still fits.
    fn tryAdd(self: *Budgeter, line: Line) Error!bool {
        const index: usize = @intCast(line.number);
        if (self.chosen.isSet(index)) return true;
        const cost = try self.shownCost(line);
        const left = self.chosen.isSet(index - 1);
        const right = self.chosen.isSet(index + 1);
        // Taking a line out of the middle of a gap splits it in two; taking
        // the only line of a gap removes its marker.
        var next = self.used + cost;
        if (!left and !right) next += self.marker_max;
        if (left and right) next -= self.marker_max;
        if (next > self.max_bytes) return false;
        self.chosen.set(index);
        self.used = next;
        try self.selected.append(self.arena, line);
        return true;
    }

    /// The longest a marker can be: every number at its largest.
    noinline fn markerBound(self: *Budgeter) Writer.Error!usize {
        var buf: [256]u8 = undefined;
        var w: Writer = .fixed(&buf);
        try self.writeMarker(&w, 1, @max(self.total_lines, 2), self.text.len);
        // The `from` field takes the largest line number too.
        return w.end + digitCount(self.total_lines);
    }

    noinline fn writeMarker(self: *const Budgeter, w: *Writer, from: u64, to: u64, bytes: usize) Writer.Error!void {
        const count = to - from + 1;
        switch (self.options.format) {
            .text => {
                try put(w, "[… ");
                try writeGrouped(w, count);
                try put(w, if (count == 1) " line (" else " lines (");
                try writeGrouped(w, bytes);
                try put(w, if (bytes == 1) " byte) elided; " else " bytes) elided; ");
                try put(w, if (count == 1) "line " else "lines ");
                try writeNumber(w, from);
                if (count != 1) {
                    try put(w, "–");
                    try writeNumber(w, to);
                }
                try put(w, " …]\n");
            },
            .json => {
                try put(w, "{\"type\":\"elided\",\"from\":");
                try writeNumber(w, from);
                try put(w, ",\"to\":");
                try writeNumber(w, to);
                try put(w, ",\"lines\":");
                try writeNumber(w, count);
                try put(w, ",\"bytes\":");
                try writeNumber(w, bytes);
                try put(w, "}\n");
            },
        }
    }

    noinline fn writeLine(self: *Budgeter, w: *Writer, line: Line, cut: bool) Error!void {
        const shown = try self.shownText(line);
        const head = if (cut) utf8Prefix(shown, self.max_line) else shown;
        const dropped = shown.len - head.len;
        switch (self.options.format) {
            .text => {
                try put(w, head);
                if (dropped != 0) try writeCutSuffix(w, dropped);
                try putByte(w, '\n');
            },
            .json => {
                try put(w, "{\"type\":\"line\",\"line\":");
                try writeNumber(w, line.number);
                try put(w, ",\"text\":");
                if (dropped == 0) {
                    try writeJsonString(w, head);
                } else {
                    // The suffix is plain ASCII plus U+2026, so it needs no
                    // escaping; splice it inside the closing quote.
                    var buf: [64]u8 = undefined;
                    var sw: Writer = .fixed(&buf);
                    try writeCutSuffix(&sw, dropped);
                    var tmp: Writer.Allocating = .init(self.arena);
                    try writeJsonString(&tmp.writer, head);
                    const quoted = tmp.written();
                    try put(w, quoted[0 .. quoted.len - 1]);
                    try put(w, sw.buffered());
                    try putByte(w, '"');
                }
                try put(w, "}\n");
            },
        }
    }

    noinline fn renderAll(self: *Budgeter, w: *Writer) Error!void {
        var it = LineIterator.init(self.text);
        while (it.next()) |line| try self.writeLine(w, line, false);
    }

    noinline fn renderSelected(self: *Budgeter, w: *Writer) Error!void {
        const lines = self.selected.items;
        // Heap sort: no extra memory, and a fraction of the code of the
        // stable block sort behind `std.mem.sort`; line numbers are unique.
        std.sort.heap(Line, lines, {}, lessByNumber);
        var prev_number: u64 = 0;
        var prev_next: usize = 0;
        for (lines) |line| {
            if (line.number > prev_number + 1) try self.writeMarker(w, prev_number + 1, line.number - 1, line.start - prev_next);
            try self.writeLine(w, line, true);
            prev_number = line.number;
            prev_next = line.next;
        }
        if (prev_number < self.total_lines) try self.writeMarker(w, prev_number + 1, self.total_lines, self.text.len - prev_next);
    }
};

fn lessByNumber(_: void, a: Line, b: Line) bool {
    return a.number < b.number;
}

fn cutSuffixLen(dropped: usize) usize {
    // " … [+N bytes]"
    return " … [+".len + digitCount(dropped) + " bytes]".len;
}

fn writeCutSuffix(w: *Writer, dropped: usize) Writer.Error!void {
    try put(w, " … [+");
    try writeNumber(w, dropped);
    try put(w, " bytes]");
}

/// A cargo-like log: a header, many passing tests, a warning, failures with
/// panics, and a summary. ANSI colour on some lines and a few long lines.
fn sampleLog(allocator: Allocator, tests: usize) ![]u8 {
    var out: Writer.Allocating = .init(allocator);
    errdefer out.deinit();
    const w = &out.writer;
    try w.writeAll("   Compiling demo v0.1.0 (/src/demo)\n    Finished `test` profile in 1.2s\n\nrunning tests\n");
    for (0..tests) |i| {
        if (i == tests / 3) try w.writeAll("warning: unused variable: `x`\n");
        if (i == tests / 2 or i == tests - 2) {
            try w.print("test suite::case_{d} ... \x1b[31mFAILED\x1b[0m\n", .{i});
        } else if (i % 7 == 0) {
            try w.print("test suite::case_{d} ... \x1b[32mok\x1b[0m\n", .{i});
        } else {
            try w.print("test suite::case_{d} ... ok\n", .{i});
        }
        if (i % 97 == 0) try w.print("note: {s}\n", .{"x" ** 200});
    }
    try w.writeAll("\nfailures:\n\n");
    try w.print("thread 'suite::case_{d}' panicked at src/lib.rs:9:5:\nconnection refused\n", .{tests / 2});
    try w.print("\ntest result: FAILED. {d} passed; 2 failed; 0 ignored\r\n", .{tests - 2});
    return out.toOwnedSlice();
}

fn parseGroupedNumber(text: []const u8) !u64 {
    var n: u64 = 0;
    for (text) |c| {
        if (c == ',') continue;
        if (!std.ascii.isDigit(c)) return error.NotANumber;
        n = n * 10 + (c - '0');
    }
    return n;
}

/// Checks that every line of a text-format summary is either the next kept
/// line of `text` (cleaned, possibly cut) or a marker whose numbers describe
/// exactly the lines it replaces.
fn verifySummary(text: []const u8, summary: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var expected: u64 = 1;
    var rest = summary;
    while (rest.len != 0) {
        const nl = std.mem.indexOfScalar(u8, rest, '\n') orelse return error.UnterminatedLine;
        const shown = rest[0..nl];
        rest = rest[nl + 1 ..];
        if (std.mem.startsWith(u8, shown, "[… ")) {
            // [… 4 lines (74 bytes) elided; lines 4–7 …]
            var parts = std.mem.tokenizeAny(u8, shown["[… ".len..], " ();–");
            const count = try parseGroupedNumber(parts.next().?);
            _ = parts.next(); // line(s)
            const bytes = try parseGroupedNumber(parts.next().?);
            _ = parts.next(); // byte(s)
            _ = parts.next(); // elided
            _ = parts.next(); // line(s)
            const from = try parseGroupedNumber(parts.next().?);
            const to = if (count == 1) from else try parseGroupedNumber(parts.next().?);
            try testing.expectEqual(expected, from);
            try testing.expectEqual(count, to - from + 1);
            const first = lineAt(text, from).?;
            const after = if (lineAt(text, to + 1)) |l| l.start else text.len;
            try testing.expectEqual(@as(u64, after - first.start), bytes);
            expected = to + 1;
            continue;
        }
        const line = lineAt(text, expected) orelse return error.LinePastEnd;
        const want = try cleanAlloc(arena, line.bytes(text));
        if (std.mem.indexOf(u8, shown, " … [+")) |cut| {
            try testing.expect(std.mem.startsWith(u8, want, shown[0..cut]));
        } else {
            try testing.expectEqualStrings(want, shown);
        }
        expected += 1;
    }
    try testing.expectEqual(countLines(text) + 1, expected);
}

test "budget returns the whole text when it fits" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "one\r\n\x1b[1mtwo\x1b[0m\nthree";
    try testing.expectEqualStrings("one\ntwo\nthree\n", try budget(arena, text, 4096, .{}));
    try testing.expectEqualStrings("one\n\x1b[1mtwo\x1b[0m\nthree\n", try budget(arena, text, 4096, .{ .raw = true }));
    try testing.expectEqualStrings("", try budget(arena, "", 10, .{}));
}

test "budget never exceeds its limit and its markers are exact" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try sampleLog(arena, 3000);
    const limits = [_]usize{ 0, 10, 60, 100, 200, 512, 1000, 1500, 2048, 4096, 10_000, 65_536 };
    for (limits) |limit| {
        const summary = try budget(arena, text, limit, .{});
        try testing.expect(summary.len <= limit);
        if (limit >= 512) try verifySummary(text, summary);

        const json = try budget(arena, text, limit, .{ .format = .json });
        try testing.expect(json.len <= limit);
        var lines = std.mem.tokenizeScalar(u8, json, '\n');
        while (lines.next()) |record| {
            const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, record, .{});
            try testing.expect(parsed.object.get("type") != null);
        }
    }
}

test "budget keeps the first and last lines, failures and the summary" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try sampleLog(arena, 3000);
    const summary = try budget(arena, text, 2048, .{});
    const wanted = [_][]const u8{
        "   Compiling demo v0.1.0 (/src/demo)\n",
        "test suite::case_1500 ... FAILED\n",
        "test suite::case_2998 ... FAILED\n",
        "thread 'suite::case_1500' panicked at src/lib.rs:9:5:\n",
        "connection refused\n",
        "test result: FAILED. 2998 passed; 2 failed; 0 ignored\n",
    };
    for (wanted) |line| {
        testing.expect(std.mem.indexOf(u8, summary, line) != null) catch |err| {
            std.debug.print("missing {s} in:\n{s}\n", .{ line, summary });
            return err;
        };
    }
    try testing.expect(std.mem.indexOf(u8, summary, "\x1b") == null);
    try testing.expect(std.mem.indexOf(u8, summary, " elided; lines ") != null);
}

test "budget cuts long lines and says how much was cut" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const long = "error: " ++ "y" ** 2000;
    const text = "start\n" ++ ("filler line\n" ** 400) ++ long ++ "\nend\n";
    const summary = try budget(arena, text, 1000, .{});
    try testing.expect(summary.len <= 1000);
    try testing.expect(std.mem.indexOf(u8, summary, " … [+") != null);
    try verifySummary(text, summary);
}

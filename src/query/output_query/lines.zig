//! Finds the lines of a text, counting them many bytes at a time.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const testing = std.testing;

pub const Error = Allocator.Error || Writer.Error;

// --- lines -------------------------------------------------------------------

pub const Line = struct {
    /// One-based line number.
    number: u64,
    /// Offset of the line's first byte.
    start: usize,
    /// Offset just past its content, before `\r\n` or `\n`.
    end: usize,
    /// Offset of the following line (or the end of the text).
    next: usize,
    /// No escape or carriage return inside, so cleaning cannot change it.
    /// False only means "look closer".
    plain: bool = false,

    pub fn bytes(self: Line, text: []const u8) []const u8 {
        return text[self.start..self.end];
    }
};

// Lines are split 64 bytes at a time: one vector comparison per byte value
// gives a bit mask of the newlines in a block, and others the bytes that make
// a line need cleaning, so a line costs a few bit operations rather than a
// scan of its own.
const block_len = 64;
const Block = @Vector(block_len, u8);

const Masks = struct { newlines: u64, specials: u64 };

/// Newlines, and escapes or carriage returns that do not end a CRLF line, in
/// the 64 bytes at `base` (zero past the end of `text`). A carriage return in
/// the last position might end a CRLF line too, but its newline is in the
/// next block, so it counts: the cleaner then looks closer.
fn blockMasks(text: []const u8, base: usize) Masks {
    var padded: [block_len]u8 = undefined;
    const bytes: *const [block_len]u8 = if (base + block_len <= text.len) text[base..][0..block_len] else blk: {
        @memset(&padded, 0);
        @memcpy(padded[0 .. text.len - base], text[base..]);
        break :blk &padded;
    };
    const v: Block = bytes.*;
    const newlines: u64 = @bitCast(v == @as(Block, @splat('\n')));
    const escapes: u64 = @bitCast(v == @as(Block, @splat(0x1b)));
    const returns: u64 = @bitCast(v == @as(Block, @splat('\r')));
    return .{ .newlines = newlines, .specials = escapes | (returns & ~(newlines >> 1)) };
}

pub const LineIterator = struct {
    text: []const u8,
    pos: usize = 0,
    /// Number of the line most recently returned.
    number: u64 = 0,
    /// The block whose masks are loaded.
    base: usize = no_block,
    masks: Masks = .{ .newlines = 0, .specials = 0 },

    const no_block = std.math.maxInt(usize);

    pub fn init(text: []const u8) LineIterator {
        return .{ .text = text };
    }

    /// Resumes at `offset`, which must start a line numbered `number + 1`.
    pub fn initAt(text: []const u8, offset: usize, number: u64) LineIterator {
        return .{ .text = text, .pos = offset, .number = number };
    }

    /// The next line, or null at the end of the text.
    pub fn next(self: *LineIterator) ?Line {
        const len = self.text.len;
        if (self.pos >= len) return null;
        const start = self.pos;
        var plain = true;
        var newline: ?usize = null;
        var base = start - start % block_len;
        while (base < len) : (base += block_len) {
            if (self.base != base) {
                self.masks = blockMasks(self.text, base);
                self.base = base;
            }
            const live: u64 = if (start > base) ~@as(u64, 0) << @intCast(start - base) else ~@as(u64, 0);
            const found = self.masks.newlines & live;
            if (found != 0) {
                const at = @ctz(found);
                const before = (@as(u64, 1) << @intCast(at)) - 1;
                if (self.masks.specials & live & before != 0) plain = false;
                newline = base + at;
                break;
            }
            if (self.masks.specials & live != 0) plain = false;
        }
        var end = newline orelse len;
        self.pos = if (newline) |at| at + 1 else len;
        if (end > start and self.text[end - 1] == '\r') end -= 1;
        self.number += 1;
        return .{ .number = self.number, .start = start, .end = end, .next = self.pos, .plain = plain };
    }
};

/// Number of lines; a final line without a newline counts.
pub fn countLines(text: []const u8) u64 {
    var count: u64 = 0;
    var base: usize = 0;
    while (base < text.len) : (base += block_len) count += @popCount(blockMasks(text, base).newlines);
    return if (text.len > 0 and text[text.len - 1] != '\n') count + 1 else count;
}

/// The line numbered `number` (one-based), or null past the end.
pub fn lineAt(text: []const u8, number: u64) ?Line {
    if (number == 0) return null;
    // Skip whole blocks by counting their newlines.
    var wanted = number - 1;
    var start: usize = 0;
    var base: usize = 0;
    while (wanted > 0) : (base += block_len) {
        if (base >= text.len) return null;
        var newlines = blockMasks(text, base).newlines;
        const count = @popCount(newlines);
        if (count < wanted) {
            wanted -= count;
            continue;
        }
        while (wanted > 1) : (wanted -= 1) newlines &= newlines - 1;
        start = base + @ctz(newlines) + 1;
        break;
    }
    var it = LineIterator.initAt(text, start, number - 1);
    return it.next();
}

/// `line` with up to `before` lines in front of it and `after` behind it, in
/// order.
pub fn context(arena: Allocator, text: []const u8, line: Line, before: usize, after: usize) Allocator.Error![]Line {
    var lines: std.ArrayList(Line) = .empty;
    // Walk back over the newlines that end the preceding lines.
    var first = line.start;
    var number = line.number;
    var taken: usize = 0;
    while (taken < before and first > 0) : (taken += 1) {
        const prev_end = first - 1; // the `\n` ending the previous line
        first = if (std.mem.lastIndexOfScalar(u8, text[0..prev_end], '\n')) |at| at + 1 else 0;
        number -= 1;
    }
    var it = LineIterator.initAt(text, first, number - 1);
    const last = line.number + after;
    while (it.next()) |l| {
        try lines.append(arena, l);
        if (l.number >= last) break;
    }
    return lines.toOwnedSlice(arena);
}

fn expectLine(it: *LineIterator, text: []const u8, want: []const u8, plain: bool) !void {
    const line = it.next() orelse return error.TestExpectedLine;
    try testing.expectEqualStrings(want, line.bytes(text));
    try testing.expectEqual(plain, line.plain);
}

test "lines split on LF and CRLF, with or without a final newline" {
    const text = "one\r\ntwo\n\nthree";
    var it = LineIterator.init(text);
    try expectLine(&it, text, "one", true);
    try expectLine(&it, text, "two", true);
    try expectLine(&it, text, "", true);
    try expectLine(&it, text, "three", true);
    try testing.expect(it.next() == null);
    try testing.expectEqual(@as(u64, 4), countLines(text));
    try testing.expectEqual(@as(u64, 2), countLines("a\nb\n"));
    try testing.expectEqual(@as(u64, 0), countLines(""));
    try testing.expectEqualStrings("three", lineAt(text, 4).?.bytes(text));
    try testing.expect(lineAt(text, 5) == null);
    try testing.expect(lineAt(text, 0) == null);
}

test "line splitting agrees with a byte-by-byte split across block boundaries" {
    var prng = std.Random.DefaultPrng.init(0x5eed);
    const random = prng.random();
    var buf: [3000]u8 = undefined;
    for (0..200) |_| {
        const len = random.uintLessThan(usize, buf.len);
        for (buf[0..len]) |*byte| {
            byte.* = switch (random.uintLessThan(u8, 12)) {
                0 => '\n',
                1 => '\r',
                2 => 0x1b,
                else => 'a' + random.uintLessThan(u8, 26),
            };
        }
        const text = buf[0..len];
        var it = LineIterator.init(text);
        var start: usize = 0;
        var number: u64 = 0;
        while (start < text.len) {
            const nl = std.mem.indexOfScalarPos(u8, text, start, '\n');
            var end = nl orelse text.len;
            if (end > start and text[end - 1] == '\r') end -= 1;
            number += 1;
            const line = it.next().?;
            try testing.expectEqual(number, line.number);
            try testing.expectEqual(start, line.start);
            try testing.expectEqual(end, line.end);
            const dirty = std.mem.indexOfAny(u8, text[start..end], "\x1b\r") != null;
            // `plain` may only err on the side of looking closer.
            if (dirty) try testing.expect(!line.plain);
            const at = lineAt(text, number).?;
            try testing.expectEqual(start, at.start);
            start = if (nl) |n| n + 1 else text.len;
        }
        try testing.expect(it.next() == null);
        try testing.expectEqual(number, countLines(text));
    }
}

test "context returns the lines around a line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "1\n2\n3\n4\n5\n";
    const around = try context(arena, text, lineAt(text, 3).?, 5, 1);
    try testing.expectEqual(@as(usize, 4), around.len);
    try testing.expectEqual(@as(u64, 1), around[0].number);
    try testing.expectEqualStrings("4", around[3].bytes(text));
}

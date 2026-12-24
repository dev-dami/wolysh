//! Line cleaning (escapes and redrawn progress lines) and byte searches.

const std = @import("std");
const fuzzy = @import("../../base/fuzzy.zig");
const lines_mod = @import("lines.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

const Line = lines_mod.Line;

// --- cleaning ----------------------------------------------------------------

/// Turns a raw line into what a terminal would show: ANSI escape sequences
/// removed and, for a line redrawn with carriage returns, its last non-empty
/// segment. Lines with neither come back unchanged without copying; the
/// others are rebuilt in one buffer that each call reuses, so the result is
/// only valid until the next call.
pub const Cleaner = struct {
    allocator: Allocator,
    buf: std.ArrayList(u8) = .empty,

    pub fn init(allocator: Allocator) Cleaner {
        return .{ .allocator = allocator };
    }

    pub fn deinit(self: *Cleaner) void {
        self.buf.deinit(self.allocator);
    }

    /// `line` of `text` as a terminal would show it.
    pub fn cleanLine(self: *Cleaner, text: []const u8, line: Line) Allocator.Error![]const u8 {
        const raw = line.bytes(text);
        return if (line.plain) raw else self.clean(raw);
    }

    /// `line` (without its terminator) as a terminal would show it.
    pub fn clean(self: *Cleaner, line: []const u8) Allocator.Error![]const u8 {
        if (std.mem.indexOfScalar(u8, line, 0x1b) == null and std.mem.indexOfScalar(u8, line, '\r') == null) return line;
        self.buf.clearRetainingCapacity();
        try self.buf.ensureTotalCapacity(self.allocator, line.len);
        var segment: usize = 0;
        var previous: ?[2]usize = null;
        var i: usize = 0;
        while (i < line.len) {
            // Copy the run up to the next escape or carriage return at once.
            var stop = i;
            while (stop < line.len and line[stop] != 0x1b and line[stop] != '\r') stop += 1;
            self.buf.appendSliceAssumeCapacity(line[i..stop]);
            i = stop;
            if (i == line.len) break;
            if (line[i] == 0x1b) {
                i = skipEscape(line, i);
            } else {
                if (self.buf.items.len > segment) {
                    previous = .{ segment, self.buf.items.len };
                    segment = self.buf.items.len;
                }
                i += 1;
            }
        }
        const items = self.buf.items;
        if (items.len > segment) return items[segment..];
        if (previous) |span| return items[span[0]..span[1]];
        return items[0..0];
    }
};

/// Index just past the escape sequence starting at `line[at]` (an ESC).
fn skipEscape(line: []const u8, at: usize) usize {
    if (at + 1 >= line.len) return line.len;
    var i = at + 2;
    switch (line[at + 1]) {
        // CSI: parameters, intermediates, one final byte.
        '[' => {
            while (i < line.len and line[i] >= 0x30 and line[i] <= 0x3f) i += 1;
            while (i < line.len and line[i] >= 0x20 and line[i] <= 0x2f) i += 1;
            if (i < line.len and line[i] >= 0x40 and line[i] <= 0x7e) i += 1;
            return i;
        },
        // OSC, DCS, APC, PM, SOS: up to BEL or ST (`ESC \`).
        ']', 'P', '_', '^', 'X' => {
            while (i < line.len) : (i += 1) {
                if (line[i] == 0x07) return i + 1;
                if (line[i] == 0x1b and i + 1 < line.len and line[i + 1] == '\\') return i + 2;
            }
            return line.len;
        },
        // Character set designations take one more byte.
        '(', ')', '*', '+', '-', '.', '/', '#', '%' => return @min(i + 1, line.len),
        else => return i,
    }
}

/// `line` without ANSI escapes or carriage-return redraws, allocated in
/// `arena`.
pub fn cleanAlloc(arena: Allocator, line: []const u8) Allocator.Error![]const u8 {
    var cleaner = Cleaner.init(arena);
    const cleaned = try cleaner.clean(line);
    return if (cleaned.ptr == line.ptr) line else arena.dupe(u8, cleaned);
}

// --- classification ------------------------------------------------------------

/// `std.mem.startsWith` for a literal prefix. The recognisers make a dozen
/// such checks on every line, so the first eight bytes are compared inline
/// as one integer, which is both fast and compact at each of the hundred
/// call sites; longer literals compare the rest through one shared call.
pub inline fn startsWith(s: []const u8, comptime prefix: []const u8) bool {
    const n: usize = @min(prefix.len, 8);
    const T = std.meta.Int(.unsigned, n * 8);
    if (s.len < prefix.len) return false;
    if (std.mem.readInt(T, s[0..n], .little) != comptime std.mem.readInt(T, prefix[0..n], .little)) return false;
    return prefix.len <= 8 or sameBytes(s[8..].ptr, prefix[8..]);
}

/// Like `startsWith`, comparing the last eight bytes, where lines differ.
pub inline fn endsWith(s: []const u8, comptime suffix: []const u8) bool {
    const n: usize = @min(suffix.len, 8);
    const T = std.meta.Int(.unsigned, n * 8);
    if (s.len < suffix.len) return false;
    if (std.mem.readInt(T, s[s.len - n ..][0..n], .little) != comptime std.mem.readInt(T, suffix[suffix.len - n ..][0..n], .little)) return false;
    return suffix.len <= 8 or sameBytes(s[s.len - suffix.len ..].ptr, suffix[0 .. suffix.len - 8]);
}

/// Whether the `want.len` bytes at `at` are `want`; the caller has checked
/// the length.
noinline fn sameBytes(at: [*]const u8, want: []const u8) bool {
    for (want, 0..) |byte, i| {
        if (at[i] != byte) return false;
    }
    return true;
}

// `std.mem.trim` looks each byte up in its strip set with `indexOfScalar`,
// a call per byte; these run on every line, so they compare directly.

pub fn trimLeft(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and (s[i] == ' ' or s[i] == '\t')) i += 1;
    return s[i..];
}

pub fn trim(s: []const u8) []const u8 {
    const left = trimLeft(s);
    var end = left.len;
    while (end > 0 and (left[end - 1] == ' ' or left[end - 1] == '\t')) end -= 1;
    return left[0..end];
}

// --- grep ------------------------------------------------------------------------

/// Rough frequency of each byte in program output, higher for more common:
/// spaces and lowercase letters in English order, then digits and the usual
/// punctuation, uppercase letters, and everything else.
const byte_frequency: [256]u8 = blk: {
    var table = [_]u8{1} ** 256;
    for ("etaoinsrhldcumfpgwybvkxjqz", 0..) |letter, rank| {
        table[letter] = 200 - rank * 6;
        table[std.ascii.toUpper(letter)] = 60 - rank * 2;
    }
    for ("0123456789") |digit| table[digit] = 120;
    for ("_:./-=,()[]'\"") |punct| table[punct] = 90;
    table[' '] = 255;
    break :blk table;
};

/// Next index of `needle` in `hay` at or after `from`; with `ignore_case`,
/// `needle` must be lowercase. The scan is a vectorised search for the
/// needle's rarest byte, so a long text is mostly skipped over, and each
/// candidate is checked in full.
pub fn findSubstring(hay: []const u8, needle: []const u8, from: usize, ignore_case: bool) ?usize {
    if (needle.len > hay.len) return null;
    const last = hay.len - needle.len;
    var anchor: usize = 0;
    for (needle, 0..) |byte, i| {
        if (byte_frequency[byte] < byte_frequency[needle[anchor]]) anchor = i;
    }
    // The anchor byte of a match starting at `last` sits at `last + anchor`.
    const region = hay[0 .. last + anchor + 1];
    var at = from + anchor;
    while (at < region.len) {
        at = (if (ignore_case) fuzzy.indexOfFolded(region, at, needle[anchor]) else std.mem.indexOfScalarPos(u8, region, at, needle[anchor])) orelse return null;
        const start = at - anchor;
        const candidate = hay[start..][0..needle.len];
        if (if (ignore_case) std.ascii.eqlIgnoreCase(candidate, needle) else std.mem.eql(u8, candidate, needle)) return start;
        at += 1;
    }
    return null;
}

// `std.mem.indexOf` builds a 256-entry skip table on every call once the
// haystack passes 52 bytes, which on millions of short lines costs more than
// the search. These search the way `findSubstring` does.

pub fn find(hay: []const u8, needle: []const u8) ?usize {
    return findSubstring(hay, needle, 0, false);
}

pub fn findPos(hay: []const u8, from: usize, needle: []const u8) ?usize {
    return findSubstring(hay, needle, from, false);
}

pub fn findLast(hay: []const u8, needle: []const u8) ?usize {
    if (needle.len > hay.len) return null;
    var at = hay.len - needle.len + 1;
    while (at > 0) {
        at -= 1;
        if (std.mem.eql(u8, hay[at..][0..needle.len], needle)) return at;
    }
    return null;
}

test "cleaning removes ANSI escapes and keeps the last redraw" {
    var cleaner = Cleaner.init(testing.allocator);
    defer cleaner.deinit();
    try testing.expectEqualStrings("test x ... FAILED", try cleaner.clean("test x ... \x1b[31mFAILED\x1b[0m"));
    try testing.expectEqualStrings("bold title", try cleaner.clean("\x1b[1;4mbold\x1b[22m title\x1b[K"));
    try testing.expectEqualStrings("link", try cleaner.clean("\x1b]8;;http://x\x07link\x1b]8;;\x1b\\"));
    try testing.expectEqualStrings("100%", try cleaner.clean(" 10%\r 50%\r100%"));
    // A redraw that ends by clearing the line still shows its last text.
    try testing.expectEqualStrings("done", try cleaner.clean("done\r\x1b[K"));
    try testing.expectEqualStrings("(B", try cleaner.clean("\x1b(B(B"));
    const plain = "nothing to do";
    try testing.expect((try cleaner.clean(plain)).ptr == plain.ptr);
}

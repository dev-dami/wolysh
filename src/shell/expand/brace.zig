//! Reads brace words: `{a,b}` and `{1..9}`.

const std = @import("std");
const scan = @import("scan.zig");

const findMatching = scan.findMatching;
const skipSingle = scan.skipSingle;
const skipDouble = scan.skipDouble;
const skipBacktick = scan.skipBacktick;
const skipExpansion = scan.skipExpansion;

pub const max_brace_depth = 32;
/// Words one brace expansion may generate. bash has no limit short of memory;
/// this covers `{1..1000000}` with room to spare and fails loudly past it.
pub const max_brace_values = 1 << 22;

pub const BraceGroup = struct {
    open: usize,
    close: usize,
};

/// The first brace group in `word` that stands for more than one word: a
/// top-level comma list or a `..` range. Quoted, escaped and `$`-substitution
/// braces are skipped.
pub fn findBrace(word: []const u8) ?BraceGroup {
    var i: usize = 0;
    while (i < word.len) {
        const c = word[i];
        if (c == '\\') {
            i += 2;
            continue;
        }
        if (c == '\'') {
            i = skipSingle(word, i + 1);
            continue;
        }
        if (c == '"') {
            i = skipDouble(word, i + 1);
            continue;
        }
        if (c == '`') {
            i = skipBacktick(word, i + 1);
            continue;
        }
        if (c == '$') {
            i = skipExpansion(word, i) orelse i + 1;
            continue;
        }
        if ((c == '<' or c == '>') and i + 1 < word.len and word[i + 1] == '(') {
            // The list of a process substitution is expanded when it runs.
            i = (findMatching(word, i + 1, '(', ')') orelse return null) + 1;
            continue;
        }
        if (c == '{') {
            if (findMatching(word, i, '{', '}')) |close| {
                const content = word[i + 1 .. close];
                if (hasTopLevelComma(content) or parseRange(content) != null) {
                    return .{ .open = i, .close = close };
                }
            }
            i += 1;
            continue;
        }
        i += 1;
    }
    return null;
}

/// True when a brace body carries a comma that separates alternatives.
pub fn hasTopLevelComma(content: []const u8) bool {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < content.len) {
        const c = content[i];
        if (c == '\\') {
            i += 2;
            continue;
        }
        if (c == '\'') {
            i = skipSingle(content, i + 1);
            continue;
        }
        if (c == '"') {
            i = skipDouble(content, i + 1);
            continue;
        }
        if (c == '$') {
            i = skipExpansion(content, i) orelse i + 1;
            continue;
        }
        if (c == '{') {
            depth += 1;
        } else if (c == '}') {
            if (depth > 0) depth -= 1;
        } else if (c == ',' and depth == 0) {
            return true;
        }
        i += 1;
    }
    return false;
}

pub fn splitTopLevel(arena: std.mem.Allocator, content: []const u8, out: *std.ArrayList([]const u8)) !void {
    var depth: usize = 0;
    var start: usize = 0;
    var i: usize = 0;
    while (i < content.len) {
        const c = content[i];
        if (c == '\\') {
            i += 2;
            continue;
        }
        if (c == '\'') {
            i = skipSingle(content, i + 1);
            continue;
        }
        if (c == '"') {
            i = skipDouble(content, i + 1);
            continue;
        }
        if (c == '$') {
            i = skipExpansion(content, i) orelse i + 1;
            continue;
        }
        if (c == '{') {
            depth += 1;
        } else if (c == '}') {
            if (depth > 0) depth -= 1;
        } else if (c == ',' and depth == 0) {
            try out.append(arena, content[start..i]);
            start = i + 1;
        }
        i += 1;
    }
    try out.append(arena, content[start..]);
}

/// A `{lo..hi}` or `{lo..hi..step}` sequence. Letter ranges keep the
/// endpoints' byte values in `lo`/`hi`.
const Range = struct {
    lo: i64,
    hi: i64,
    /// Always at least 1; the direction comes from the endpoints.
    step: u64 = 1,
    /// Zero-padded width of every number, or 0 for none.
    width: usize = 0,
    letters: bool = false,

    pub fn count(self: Range) u64 {
        return rangeLength(self.lo, self.hi) / self.step +| 1;
    }

    /// Appends the `index`th element, counting from `lo` toward `hi`.
    pub fn render(self: Range, arena: std.mem.Allocator, out: *std.ArrayList(u8), index: u64) !void {
        const offset = @as(i128, index) * @as(i128, self.step);
        const n: i128 = if (self.lo <= self.hi) self.lo + offset else self.lo - offset;
        if (self.letters) return out.append(arena, @intCast(n));
        // printf's `%0*d`: the sign counts toward the width.
        var buf: [24]u8 = undefined;
        const digits = std.fmt.bufPrint(&buf, "{d}", .{@abs(n)}) catch unreachable;
        const used = digits.len + @intFromBool(n < 0);
        if (n < 0) try out.append(arena, '-');
        if (self.width > used) @memset(try out.addManyAsSlice(arena, self.width - used), '0');
        try out.appendSlice(arena, digits);
    }
};

fn rangeLength(lo: i64, hi: i64) u64 {
    const a: u64 = @bitCast(lo);
    const b: u64 = @bitCast(hi);
    return if (lo <= hi) b -% a else a -% b;
}

/// Parses a brace body as a sequence the way bash does: integer endpoints
/// (zero-padded when either has a leading zero, as in `{01..10}`) or single
/// letters, and an optional step whose sign is ignored.
pub fn parseRange(content: []const u8) ?Range {
    var parts: [3][]const u8 = undefined;
    var len: usize = 0;
    var it = std.mem.splitSequence(u8, content, "..");
    while (it.next()) |part| {
        if (len == parts.len) return null;
        parts[len] = part;
        len += 1;
    }
    if (len < 2) return null;

    var step: u64 = 1;
    if (len == 3) {
        const raw = braceInteger(parts[2]) orelse return null;
        if (raw == std.math.minInt(i64)) return null;
        step = @max(@abs(raw), 1);
    }

    if (braceInteger(parts[0])) |lo| {
        const hi = braceInteger(parts[1]) orelse return null;
        const padded = zeroPadded(parts[0]) or zeroPadded(parts[1]);
        return .{ .lo = lo, .hi = hi, .step = step, .width = if (padded) @max(parts[0].len, parts[1].len) else 0 };
    }
    const a = parts[0];
    const b = parts[1];
    if (a.len == 1 and b.len == 1 and std.ascii.isAlphabetic(a[0]) and std.ascii.isAlphabetic(b[0])) {
        return .{ .lo = a[0], .hi = b[0], .step = step, .letters = true };
    }
    return null;
}

/// An optional sign and decimal digits, within `i64`.
fn braceInteger(text: []const u8) ?i64 {
    const digits = if (text.len > 0 and (text[0] == '-' or text[0] == '+')) text[1..] else text;
    if (digits.len == 0) return null;
    for (digits) |c| {
        if (!std.ascii.isDigit(c)) return null;
    }
    return std.fmt.parseInt(i64, text, 10) catch null;
}

/// `01` and `-01` ask for padding; `0`, `-0` and `+01` do not.
fn zeroPadded(text: []const u8) bool {
    if (text.len > 1 and text[0] == '0') return true;
    return text.len > 2 and text[0] == '-' and text[1] == '0';
}

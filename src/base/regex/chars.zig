//! Characters, classes and sets of them.

const std = @import("std");

pub const Assert = enum { start, end, word_boundary, not_word_boundary, word_start, word_end };

pub const Class = enum { alpha, digit, alnum, upper, lower, space, blank, punct, print, graph, cntrl, xdigit, word };

pub const class_names = [_]struct { []const u8, Class }{
    .{ "alpha", .alpha }, .{ "digit", .digit }, .{ "alnum", .alnum }, .{ "upper", .upper },
    .{ "lower", .lower }, .{ "space", .space }, .{ "blank", .blank }, .{ "punct", .punct },
    .{ "print", .print }, .{ "graph", .graph }, .{ "cntrl", .cntrl }, .{ "xdigit", .xdigit },
};

pub const Range = struct { lo: u21, hi: u21 };

pub const Set = struct {
    ranges: []const Range,
    classes: std.EnumSet(Class) = .initEmpty(),
    negated: bool = false,

    fn contains(self: Set, c: u21) bool {
        for (self.ranges) |r| {
            if (c >= r.lo and c <= r.hi) return true;
        }
        var it = self.classes.iterator();
        while (it.next()) |class| {
            if (classContains(class, c)) return true;
        }
        return false;
    }

    pub fn matches(self: Set, c: u21, icase: bool) bool {
        var hit = self.contains(c);
        if (!hit and icase) hit = self.contains(foldLower(c)) or self.contains(foldUpper(c));
        return hit != self.negated;
    }
};

fn classContains(class: Class, c: u21) bool {
    if (c > 0x7f) return false;
    const b: u8 = @intCast(c);
    return switch (class) {
        .alpha => std.ascii.isAlphabetic(b),
        .digit => std.ascii.isDigit(b),
        .alnum => std.ascii.isAlphanumeric(b),
        .upper => std.ascii.isUpper(b),
        .lower => std.ascii.isLower(b),
        .space => std.ascii.isWhitespace(b),
        .blank => b == ' ' or b == '\t',
        .punct => std.ascii.isPunctuation(b),
        .print => std.ascii.isPrint(b),
        .graph => std.ascii.isGraphical(b),
        .cntrl => std.ascii.isControl(b),
        .xdigit => std.ascii.isHex(b),
        .word => std.ascii.isAlphanumeric(b) or b == '_',
    };
}

pub fn foldLower(c: u21) u21 {
    return if (c >= 'A' and c <= 'Z') c + 32 else c;
}

fn foldUpper(c: u21) u21 {
    return if (c >= 'a' and c <= 'z') c - 32 else c;
}

pub const Char = struct { cp: u21, len: usize };

/// The character at `pos`. A byte that does not start valid UTF-8 stands for
/// itself, mapped above the Unicode range so it only equals the same byte.
pub fn decodeAt(s: []const u8, pos: usize) Char {
    const b = s[pos];
    if (b < 0x80) return .{ .cp = b, .len = 1 };
    const raw = Char{ .cp = 0x110000 + @as(u21, b), .len = 1 };
    const n = std.unicode.utf8ByteSequenceLength(b) catch return raw;
    if (pos + n > s.len) return raw;
    const cp = std.unicode.utf8Decode(s[pos..][0..n]) catch return raw;
    return .{ .cp = cp, .len = n };
}

// --- matching ------------------------------------------------------------------

pub const unset = std.math.maxInt(usize);

fn isWordByte(b: u8) bool {
    return std.ascii.isAlphanumeric(b) or b == '_';
}

pub fn assertHolds(a: Assert, text: []const u8, pos: usize) bool {
    const before = pos > 0 and isWordByte(text[pos - 1]);
    const after = pos < text.len and isWordByte(text[pos]);
    return switch (a) {
        .start => pos == 0,
        .end => pos == text.len,
        .word_boundary => before != after,
        .not_word_boundary => before == after,
        .word_start => !before and after,
        .word_end => before and !after,
    };
}

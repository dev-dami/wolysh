//! Reads the numbers in arguments.

const std = @import("std");

/// What C's `long double` holds, and so what Bash reads a number into: 80 bits
/// on x86-64, no more than a `double` on Apple silicon.
pub const LongDouble = if (@bitSizeOf(c_longdouble) == 64) f64 else f80;

// --- numbers -----------------------------------------------------------------

/// `'c` and `"c` give the code of the character after the quote.
pub fn charCode(text: []const u8) ?i64 {
    if (text.len == 0 or (text[0] != '\'' and text[0] != '"')) return null;
    if (text.len == 1) return 0;
    const rest = text[1..];
    if (std.unicode.utf8ByteSequenceLength(rest[0])) |len| {
        if (len <= rest.len) {
            if (std.unicode.utf8Decode(rest[0..len])) |cp| return cp else |_| {}
        }
    } else |_| {}
    return rest[0];
}

const ParsedInteger = struct {
    magnitude: u64 = 0,
    negative: bool = false,
    /// True when at least one digit was read.
    digits: bool = false,
    overflow: bool = false,
    /// Index just past the parsed prefix.
    end: usize = 0,
};

fn isCSpace(c: u8) bool {
    return c == ' ' or (c >= '\t' and c <= '\r');
}

/// Parses a leading integer like `strtoimax(text, &end, 0)`: optional
/// whitespace and sign, then hex (`0x`), octal (leading `0`) or decimal.
pub fn parseInteger(text: []const u8) ParsedInteger {
    var result = ParsedInteger{};
    var i: usize = 0;
    while (i < text.len and isCSpace(text[i])) i += 1;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) {
        result.negative = text[i] == '-';
        i += 1;
    }
    var base: u8 = 10;
    if (i + 2 < text.len and text[i] == '0' and (text[i + 1] == 'x' or text[i + 1] == 'X') and std.ascii.isHex(text[i + 2])) {
        base = 16;
        i += 2;
    } else if (i < text.len and text[i] == '0') {
        base = 8;
    }
    while (i < text.len) : (i += 1) {
        const digit = std.fmt.charToDigit(text[i], base) catch break;
        result.digits = true;
        const shifted = @mulWithOverflow(result.magnitude, base);
        const added = @addWithOverflow(shifted[0], digit);
        if (shifted[1] != 0 or added[1] != 0) result.overflow = true;
        result.magnitude = added[0];
    }
    result.end = if (result.digits) i else 0;
    return result;
}

const ScannedFloat = struct { end: usize };

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    return text.len >= prefix.len and std.ascii.eqlIgnoreCase(text[0..prefix.len], prefix);
}

/// Finds the longest prefix `strtold` would accept. `end` is 0 when there is
/// no number at all.
pub fn scanFloat(text: []const u8) ScannedFloat {
    var i: usize = 0;
    while (i < text.len and isCSpace(text[i])) i += 1;
    if (i < text.len and (text[i] == '+' or text[i] == '-')) i += 1;
    const rest = text[i..];
    if (startsWithIgnoreCase(rest, "infinity")) return .{ .end = i + 8 };
    if (startsWithIgnoreCase(rest, "inf") or startsWithIgnoreCase(rest, "nan")) return .{ .end = i + 3 };

    const hex = rest.len > 2 and rest[0] == '0' and (rest[1] == 'x' or rest[1] == 'X') and
        (std.ascii.isHex(rest[2]) or (rest[2] == '.' and rest.len > 3 and std.ascii.isHex(rest[3])));
    const base: u8 = if (hex) 16 else 10;
    if (hex) i += 2;

    var digits = false;
    while (i < text.len and (std.fmt.charToDigit(text[i], base) catch null) != null) : (i += 1) digits = true;
    if (i < text.len and text[i] == '.') {
        var j = i + 1;
        var fraction = false;
        while (j < text.len and (std.fmt.charToDigit(text[j], base) catch null) != null) : (j += 1) fraction = true;
        if (digits or fraction) {
            digits = true;
            i = j;
        }
    }
    if (!digits) return .{ .end = 0 };

    const exp_char: u8 = if (hex) 'p' else 'e';
    if (i < text.len and std.ascii.toLower(text[i]) == exp_char) {
        var j = i + 1;
        if (j < text.len and (text[j] == '+' or text[j] == '-')) j += 1;
        if (j < text.len and std.ascii.isDigit(text[j])) {
            while (j < text.len and std.ascii.isDigit(text[j])) j += 1;
            i = j;
        }
    }
    return .{ .end = i };
}

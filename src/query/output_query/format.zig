//! Writes JSON strings and numbers without the formatting code of `print`.

const std = @import("std");

const Writer = std.Io.Writer;
const testing = std.testing;

// --- JSON ----------------------------------------------------------------------

/// Writes `s` as a JSON string. Invalid UTF-8 becomes U+FFFD, so the output
/// is always valid JSON whatever the input bytes were.
pub fn writeJsonString(w: *Writer, s: []const u8) Writer.Error!void {
    try w.writeByte('"');
    var i: usize = 0;
    while (i < s.len) {
        const byte = s[i];
        if (byte < 0x80) {
            switch (byte) {
                '"' => try w.writeAll("\\\""),
                '\\' => try w.writeAll("\\\\"),
                '\n' => try w.writeAll("\\n"),
                '\r' => try w.writeAll("\\r"),
                '\t' => try w.writeAll("\\t"),
                0x08 => try w.writeAll("\\b"),
                0x0c => try w.writeAll("\\f"),
                0...0x07, 0x0b, 0x0e...0x1f, 0x7f => {
                    try w.writeAll("\\u00");
                    try w.writeByte("0123456789abcdef"[byte >> 4]);
                    try w.writeByte("0123456789abcdef"[byte & 15]);
                },
                else => try w.writeByte(byte),
            }
            i += 1;
            continue;
        }
        const n = utf8Length(s[i..]);
        if (n == 0) {
            try w.writeAll("\u{fffd}");
            i += 1;
        } else {
            try w.writeAll(s[i .. i + n]);
            i += n;
        }
    }
    try w.writeByte('"');
}

/// Bytes `writeJsonString` writes for `s`.
pub fn jsonStringLen(s: []const u8) usize {
    var total: usize = 2;
    var i: usize = 0;
    while (i < s.len) {
        const byte = s[i];
        if (byte < 0x80) {
            total += switch (byte) {
                '"', '\\', '\n', '\r', '\t', 0x08, 0x0c => 2,
                0...0x07, 0x0b, 0x0e...0x1f, 0x7f => 6,
                else => 1,
            };
            i += 1;
            continue;
        }
        const n = utf8Length(s[i..]);
        if (n == 0) {
            total += 3;
            i += 1;
        } else {
            total += n;
            i += n;
        }
    }
    return total;
}

/// Length of the valid UTF-8 sequence at the start of `s`, or 0.
fn utf8Length(s: []const u8) usize {
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return 0;
    if (n > s.len) return 0;
    _ = std.unicode.utf8Decode(s[0..n]) catch return 0;
    return n;
}

/// The longest prefix of `s` no longer than `max` that does not split a
/// UTF-8 sequence.
pub noinline fn utf8Prefix(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var cut = max;
    while (cut > 0 and (s[cut] & 0xc0) == 0x80) cut -= 1;
    return s[0..cut];
}

// Output is assembled from `writeAll` and these number writers rather than
// `print`: every distinct format string instantiates its own formatting
// code, and the builtin has dozens of them.

/// `w.writeAll(bytes)` as one call. Writer's fast path would otherwise be
/// inlined at each of the hundreds of places output is assembled.
pub noinline fn put(w: *Writer, bytes: []const u8) Writer.Error!void {
    return w.writeAll(bytes);
}

/// `w.writeByte(byte)` as one call, for the same reason as `put`.
pub noinline fn putByte(w: *Writer, byte: u8) Writer.Error!void {
    return w.writeByte(byte);
}

/// The decimal digits of `n`, written at the end of `buf`.
pub fn formatNumber(buf: *[20]u8, n: u64) []const u8 {
    var i: usize = buf.len;
    var rest = n;
    while (true) {
        i -= 1;
        buf[i] = '0' + @as(u8, @intCast(rest % 10));
        rest /= 10;
        if (rest == 0) break;
    }
    return buf[i..];
}

/// Writes `n` in decimal.
pub fn writeNumber(w: *Writer, n: u64) Writer.Error!void {
    var buf: [20]u8 = undefined;
    try put(w, formatNumber(&buf, n));
}

/// Writes `n` in decimal, with a minus sign when negative.
pub fn writeSigned(w: *Writer, n: i64) Writer.Error!void {
    if (n < 0) try putByte(w, '-');
    try writeNumber(w, @abs(n));
}

/// `n` with thousands separators: 1203331 is "1,203,331".
pub fn writeGrouped(w: *Writer, n: u64) Writer.Error!void {
    var buf: [20]u8 = undefined;
    const text = formatNumber(&buf, n);
    for (text, 0..) |digit, i| {
        if (i != 0 and (text.len - i) % 3 == 0) try putByte(w, ',');
        try putByte(w, digit);
    }
}

/// `text` as an unsigned decimal number: digits only, no overflow.
pub fn parseNumber(text: []const u8) ?u64 {
    if (text.len == 0) return null;
    var n: u64 = 0;
    for (text) |c| {
        if (!std.ascii.isDigit(c)) return null;
        const times = @mulWithOverflow(n, 10);
        const plus = @addWithOverflow(times[0], c - '0');
        if (times[1] != 0 or plus[1] != 0) return null;
        n = plus[0];
    }
    return n;
}

pub fn digitCount(n: u64) usize {
    var count: usize = 1;
    var rest = n;
    while (rest >= 10) : (rest /= 10) count += 1;
    return count;
}

test "JSON strings escape controls and replace invalid UTF-8" {
    var out: Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    const input = "a\"b\\c\n\t\x01é\xff\x1b[0m";
    try writeJsonString(&out.writer, input);
    try testing.expectEqualStrings("\"a\\\"b\\\\c\\n\\t\\u0001é\u{fffd}\\u001b[0m\"", out.written());
    try testing.expectEqual(out.written().len, jsonStringLen(input));

    var prng = std.Random.DefaultPrng.init(42);
    var buf: [64]u8 = undefined;
    for (0..500) |_| {
        prng.random().bytes(&buf);
        out.clearRetainingCapacity();
        try writeJsonString(&out.writer, &buf);
        try testing.expectEqual(out.written().len, jsonStringLen(&buf));
        try testing.expect(std.unicode.utf8ValidateSlice(out.written()));
    }
}

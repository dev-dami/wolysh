//! Quotes text so that the shell reads it back, for `%q`.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// Quotes `text` so the shell reads it back as one word, the way bash's
/// `printf %q` does: `$'...'` when it holds unprintable bytes, backslashes
/// before special characters otherwise.
pub fn quote(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    if (text.len == 0) return out.appendSlice(arena, "''");
    if (needsAnsiQuote(text)) return ansiQuote(arena, out, text);
    for (text, 0..) |c, i| {
        const special = switch (c) {
            ' ', '\t', '\n', '\'', '"', '\\', '|', '&', ';', '(', ')', '<', '>', '!', '{', '}', '*', '[', '?', ']', '^', '$', '`', ',' => true,
            '#', '~' => i == 0,
            else => false,
        };
        if (special) try out.append(arena, '\\');
        try out.append(arena, c);
    }
}

/// Length of the printable UTF-8 character at the start of `text`, or null
/// for a control character or an invalid sequence.
fn printableLen(text: []const u8) ?usize {
    const c = text[0];
    if (c < 0x80) return if (c >= 0x20 and c != 0x7f) 1 else null;
    const len = std.unicode.utf8ByteSequenceLength(c) catch return null;
    if (len > text.len) return null;
    const cp = std.unicode.utf8Decode(text[0..len]) catch return null;
    // C1 controls are not printable.
    if (cp < 0xa0) return null;
    return len;
}

pub fn needsAnsiQuote(text: []const u8) bool {
    var i: usize = 0;
    while (i < text.len) {
        i += printableLen(text[i..]) orelse return true;
    }
    return false;
}

pub fn ansiQuote(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    try out.appendSlice(arena, "$'");
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        const escape: ?u8 = switch (c) {
            0x1b => 'E',
            0x07 => 'a',
            0x0b => 'v',
            0x08 => 'b',
            0x0c => 'f',
            '\n' => 'n',
            '\r' => 'r',
            '\t' => 't',
            '\\' => '\\',
            '\'' => '\'',
            else => null,
        };
        if (escape) |e| {
            try out.appendSlice(arena, &.{ '\\', e });
            i += 1;
        } else if (printableLen(text[i..])) |len| {
            try out.appendSlice(arena, text[i .. i + len]);
            i += len;
        } else {
            try out.print(arena, "\\{o:0>3}", .{c});
            i += 1;
        }
    }
    try out.append(arena, '\'');
}

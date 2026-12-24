//! Backslash escapes.

const std = @import("std");
const Ctx = @import("../../exec/builtin.zig").Ctx;

const Allocator = std.mem.Allocator;

pub fn isOctal(c: u8) bool {
    return c >= '0' and c <= '7';
}

/// Single-character escapes shared by the format string and `%b`.
pub fn simpleEscape(arena: Allocator, out: *std.ArrayList(u8), c: u8) Allocator.Error!bool {
    const byte: u8 = switch (c) {
        'a' => 0x07,
        'b' => 0x08,
        'e', 'E' => 0x1b,
        'f' => 0x0c,
        'n' => '\n',
        'r' => '\r',
        't' => '\t',
        'v' => 0x0b,
        '\\' => '\\',
        else => return false,
    };
    try out.append(arena, byte);
    return true;
}

/// `\xHH`, `\uHHHH` and `\UHHHHHHHH`. Returns the index past the digits.
pub fn hexEscape(arena: Allocator, out: *std.ArrayList(u8), text: []const u8, start: usize, kind: u8, ctx: Ctx) Allocator.Error!usize {
    const max_digits: usize = switch (kind) {
        'x' => 2,
        'u' => 4,
        else => 8,
    };
    var i = start;
    var value: u32 = 0;
    while (i - start < max_digits and i < text.len and std.ascii.isHex(text[i])) : (i += 1) {
        value = value * 16 + (std.fmt.charToDigit(text[i], 16) catch unreachable);
    }
    if (i == start) {
        if (kind == 'x') {
            ctx.err("wsh: printf: missing hex digit for \\x\n");
        } else {
            ctx.errFmt("wsh: printf: missing unicode digit for \\{c}\n", .{kind});
        }
        try out.appendSlice(arena, &.{ '\\', kind });
        return i;
    }
    if (kind == 'x') {
        try out.append(arena, @truncate(value));
        return i;
    }
    var buf: [4]u8 = undefined;
    const cp = std.math.cast(u21, value) orelse {
        try out.appendSlice(arena, text[start - 2 .. i]);
        return i;
    };
    const len = std.unicode.utf8Encode(cp, &buf) catch {
        try out.appendSlice(arena, text[start - 2 .. i]);
        return i;
    };
    try out.appendSlice(arena, buf[0..len]);
    return i;
}

/// Expands the escapes `%b` and `echo -e` understand. Returns true when `\c`
/// asked for all further output to be suppressed.
pub fn expandEscapes(arena: Allocator, out: *std.ArrayList(u8), text: []const u8, ctx: Ctx) Allocator.Error!bool {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '\\' or i + 1 >= text.len) {
            try out.append(arena, text[i]);
            i += 1;
            continue;
        }
        const c = text[i + 1];
        i += 2;
        switch (c) {
            'c' => return true,
            '0'...'7' => {
                // `\0nnn` takes up to three digits after the zero; `\nnn` up
                // to three in total.
                var value: u32 = 0;
                var digits: usize = 0;
                const limit: usize = if (c == '0') 3 else 2;
                if (c != '0') value = c - '0';
                while (digits < limit and i < text.len and isOctal(text[i])) : (digits += 1) {
                    value = value * 8 + (text[i] - '0');
                    i += 1;
                }
                try out.append(arena, @truncate(value));
            },
            else => {
                if (try simpleEscape(arena, out, c)) continue;
                if (c == 'x' or c == 'u' or c == 'U') {
                    i = try hexEscape(arena, out, text, i, c, ctx);
                    continue;
                }
                try out.appendSlice(arena, &.{ '\\', c });
            },
        }
    }
    return false;
}

//! `echo` and `print`.

const std = @import("std");
const sys = @import("../base/sys.zig");
const builtins = @import("../exec/builtin.zig");

const Ctx = builtins.Ctx;

fn validEchoFlags(flags: []const u8) bool {
    for (flags) |c| {
        if (c != 'n' and c != 'e' and c != 'E') return false;
    }
    return true;
}

pub fn builtinEcho(ctx: Ctx) u8 {
    var newline = true;
    var escapes = false;

    // Leading flags only. As in Bash, `--` is not special: `echo -- -n`
    // prints both words.
    var start: usize = 1;
    while (start < ctx.argv.len) {
        const arg = ctx.argv[start];
        if (arg.len < 2 or arg[0] != '-' or !validEchoFlags(arg[1..])) break;
        for (arg[1..]) |c| {
            switch (c) {
                'n' => newline = false,
                'e' => escapes = true,
                'E' => escapes = false,
                else => {},
            }
        }
        start += 1;
    }

    // One write, so a pipe reader sees whole lines and failures are caught.
    var out = sys.StringBuilder.init(ctx.sh.gpa);
    defer out.deinit();
    var stopped = false;
    var i = start;
    while (i < ctx.argv.len) : (i += 1) {
        if (i != start) out.append(" ") catch return 1;
        if (escapes) {
            stopped = appendEscaped(&out, ctx.argv[i]) catch return 1;
            if (stopped) break;
        } else {
            out.append(ctx.argv[i]) catch return 1;
        }
    }
    if (newline and !stopped) out.append("\n") catch return 1;
    if (sys.writeAll(ctx.stdout, out.items()) != .ok) {
        ctx.errFmt("wsh: {s}: write error\n", .{ctx.argv[0]});
        return 1;
    }
    return 0;
}

/// Appends `text`, expanding backslash escapes. Returns true when `\c` asked
/// for the rest of the output to be suppressed.
fn appendEscaped(out: *sys.StringBuilder, text: []const u8) !bool {
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != '\\' or i + 1 >= text.len) {
            try out.appendByte(text[i]);
            i += 1;
            continue;
        }
        i += 1;
        switch (text[i]) {
            'a' => try out.appendByte(0x07),
            'b' => try out.appendByte(0x08),
            'e' => try out.appendByte(0x1b),
            'f' => try out.appendByte(0x0c),
            'n' => try out.appendByte('\n'),
            'r' => try out.appendByte('\r'),
            't' => try out.appendByte('\t'),
            'v' => try out.appendByte(0x0b),
            '\\' => try out.appendByte('\\'),
            'x', 'u', 'U' => |kind| {
                const max_digits: usize = switch (kind) {
                    'x' => 2,
                    'u' => 4,
                    else => 8,
                };
                var code: u32 = 0;
                var digits: usize = 0;
                var j = i + 1;
                while (digits < max_digits and j < text.len) : (j += 1) {
                    const digit = std.fmt.charToDigit(text[j], 16) catch break;
                    code = code *% 16 +% digit;
                    digits += 1;
                }
                if (digits == 0) {
                    try out.appendByte('\\');
                    try out.appendByte(kind);
                } else if (kind == 'x') {
                    try out.appendByte(@intCast(code));
                    i = j - 1;
                } else {
                    var encoded: [4]u8 = undefined;
                    const len = std.unicode.utf8Encode(@intCast(@min(code, 0x10ffff)), &encoded) catch 0;
                    if (len == 0) {
                        try out.appendByte('\\');
                        try out.appendByte(kind);
                    } else {
                        for (encoded[0..len]) |byte| try out.appendByte(byte);
                        i = j - 1;
                    }
                }
            },
            '0' => {
                var octal: u32 = 0;
                var digits: usize = 0;
                if (text[i] == '0') i += 1;
                while (digits < 3 and i < text.len and text[i] >= '0' and text[i] <= '7') {
                    octal = octal * 8 + (text[i] - '0');
                    i += 1;
                    digits += 1;
                }
                try out.appendByte(@intCast(octal & 0xff));
                i -= 1;
            },
            'c' => return true,
            else => {
                try out.appendByte('\\');
                try out.appendByte(text[i]);
            },
        }
        i += 1;
    }
    return false;
}

pub fn builtinPrint(ctx: Ctx) u8 {
    // `print` is the scripting-language spelling: it also renders non-string
    // values, but by the time a builtin runs everything is already a string.
    return builtinEcho(ctx);
}

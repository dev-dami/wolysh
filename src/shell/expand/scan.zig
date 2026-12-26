//! Finds where a quote, an expansion or a word ends, and decodes `$'...'`.

const std = @import("std");
const lexer = @import("../../lang/lexer.zig");

pub const Error = error{
    UnterminatedSubstitution,
    SubstitutionFailed,
    InvalidArithmetic,
    DivisionByZero,
    BraceExpansionTooLarge,
    /// Already reported to the user (`failglob`, a failed `<(...)`); the
    /// command does not run and the status is 1.
    ExecutionFailed,
    /// A malformed or failed `${...}`; the message has been printed.
    BadSubstitution,
    /// `set -u` met an unset parameter, or `${name?word}` fired; the message
    /// has been printed.
    UnboundVariable,
} || std.mem.Allocator.Error;

pub fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

pub fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// Where the run of bytes outside `stops` that starts at `from` ends.
pub fn runEnd(s: []const u8, from: usize, comptime stops: []const u8) usize {
    const stop = comptime table: {
        var t = [_]bool{false} ** 256;
        for (stops) |c| t[c] = true;
        break :table t;
    };
    var i = from;
    while (i < s.len and !stop[s[i]]) i += 1;
    return i;
}

/// The first `target` outside quotes, escapes, substitutions and parentheses.
pub fn findTopLevel(s: []const u8, target: u8) ?usize {
    var depth: usize = 0;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        switch (c) {
            '\\' => i += 2,
            '\'' => i = skipSingle(s, i + 1),
            '"' => i = skipDouble(s, i + 1),
            '`' => i = skipBacktick(s, i + 1),
            '$' => i = skipExpansion(s, i) orelse i + 1,
            else => {
                if (c == target and depth == 0) return i;
                if (c == '(') depth += 1;
                if (c == ')') depth -|= 1;
                i += 1;
            },
        }
    }
    return null;
}

/// The file word of a substitution that is only an input redirection,
/// `$(< file)` or `$(0< file)`.
pub fn inputRedirectOnly(src: []const u8) ?[]const u8 {
    var rest = src;
    if (rest.len > 0 and rest[0] == '0') rest = rest[1..];
    if (rest.len < 2 or rest[0] != '<' or rest[1] == '<' or rest[1] == '(' or rest[1] == '>') return null;
    var lx = lexer.Lexer.init(rest[1..]);
    const word = lx.next();
    if (word.tag != .word or lx.next().tag != .eof) return null;
    return word.text;
}

/// Where the value of an assignment-shaped word (`NAME=value`) starts.
pub fn assignmentValueStart(word: []const u8) ?usize {
    if (word.len == 0 or !isIdentStart(word[0])) return null;
    var i: usize = 1;
    while (i < word.len and isIdentChar(word[i])) i += 1;
    if (i < word.len and word[i] == '=') return i + 1;
    return null;
}

/// The quote closing a `$'...'` string whose body starts at `from`.
pub fn ansiCEnd(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\') {
            i += 1;
            continue;
        }
        if (s[i] == '\'') return i;
    }
    return s.len;
}

/// Decodes the body of `$'...'`. Unknown escapes keep their backslash, and a
/// NUL byte ends the string, as in bash.
pub fn decodeAnsiC(arena: std.mem.Allocator, body: []const u8) Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < body.len) {
        const c = body[i];
        if (c != '\\' or i + 1 >= body.len) {
            try out.append(arena, c);
            i += 1;
            continue;
        }
        const escape = body[i + 1];
        const start = i;
        i += 2;
        const byte: u8 = switch (escape) {
            'a' => 0x07,
            'b' => 0x08,
            'e', 'E' => 0x1b,
            'f' => 0x0c,
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'v' => 0x0b,
            '\\', '\'', '"', '?' => escape,
            '0'...'7' => blk: {
                var code: u32 = escape - '0';
                var digits: usize = 1;
                while (digits < 3 and i < body.len and body[i] >= '0' and body[i] <= '7') : (digits += 1) {
                    code = code * 8 + (body[i] - '0');
                    i += 1;
                }
                break :blk @truncate(code);
            },
            'x' => blk: {
                const code = hexValue(body, &i, 2) orelse {
                    try out.appendSlice(arena, body[start..i]);
                    continue;
                };
                break :blk @truncate(code);
            },
            'u', 'U' => {
                const code = hexValue(body, &i, if (escape == 'u') 4 else 8) orelse {
                    try out.appendSlice(arena, body[start..i]);
                    continue;
                };
                if (code == 0) break;
                var utf8: [4]u8 = undefined;
                const point = std.math.cast(u21, code) orelse {
                    try out.appendSlice(arena, body[start..i]);
                    continue;
                };
                const n = std.unicode.utf8Encode(point, &utf8) catch {
                    try out.appendSlice(arena, body[start..i]);
                    continue;
                };
                try out.appendSlice(arena, utf8[0..n]);
                continue;
            },
            'c' => blk: {
                if (i >= body.len) {
                    try out.appendSlice(arena, body[start..i]);
                    continue;
                }
                const control = body[i];
                i += 1;
                break :blk if (control == '?') 0x7f else std.ascii.toUpper(control) & 0x1f;
            },
            else => {
                try out.appendSlice(arena, body[start..i]);
                continue;
            },
        };
        if (byte == 0) break;
        try out.append(arena, byte);
    }
    return out.toOwnedSlice(arena);
}

/// Up to `max` hex digits at `i.*`, advancing past them; null when there are
/// none.
fn hexValue(s: []const u8, i: *usize, max: usize) ?u32 {
    var code: u32 = 0;
    var digits: usize = 0;
    while (digits < max and i.* < s.len) : (digits += 1) {
        const d = std.fmt.charToDigit(s[i.*], 16) catch break;
        code = code * 16 + d;
        i.* += 1;
    }
    return if (digits == 0) null else code;
}

pub fn findClosingDouble(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len) {
            i += 2;
            continue;
        }
        if (c == '"') return i;
        // A substitution opens its own quoting scope, so quotes inside it do
        // not close this string: "$(echo "hi")" is one word.
        if (c == '$' and i + 1 < s.len and (s[i + 1] == '(' or s[i + 1] == '{')) {
            const close: u8 = if (s[i + 1] == '(') ')' else '}';
            const end = findMatching(s, i + 1, s[i + 1], close) orelse return s.len;
            i = end + 1;
            continue;
        }
        i += 1;
    }
    return s.len;
}

/// Finds the delimiter matching the opener at `open_index`, skipping quoted
/// regions and nested openers.
pub fn findMatching(s: []const u8, open_index: usize, open: u8, close: u8) ?usize {
    // `$(...)` may hold a `case`, whose patterns end in an unmatched `)`.
    if (open == '(' and open_index > 0 and s[open_index - 1] == '$') return lexer.closingParen(s, open_index);
    var depth: usize = 0;
    var i = open_index;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '\\' and i + 1 < s.len) {
            i += 1;
            continue;
        }
        if (c == '$' and i + 1 < s.len and s[i + 1] == '\'') {
            // The loop's increment steps past the closing quote.
            i = ansiCEnd(s, i + 2);
            continue;
        }
        if (c == '\'') {
            i += 1;
            while (i < s.len and s[i] != '\'') i += 1;
            continue;
        }
        if (c == '"') {
            i += 1;
            while (i < s.len and s[i] != '"') {
                if (s[i] == '\\' and i + 1 < s.len) i += 1;
                i += 1;
            }
            continue;
        }
        if (c == open) depth += 1;
        if (c == close) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

/// The backtick closing a command substitution, skipping escaped backticks.
pub fn findClosingBacktick(s: []const u8, from: usize) usize {
    var i = from;
    while (i < s.len) : (i += 1) {
        if (s[i] == '\\' and i + 1 < s.len) {
            i += 1;
            continue;
        }
        if (s[i] == '`') return i;
    }
    return s.len;
}

pub fn skipSingle(s: []const u8, from: usize) usize {
    const end = std.mem.indexOfScalarPos(u8, s, from, '\'') orelse return s.len;
    return end + 1;
}

pub fn skipDouble(s: []const u8, from: usize) usize {
    const end = findClosingDouble(s, from);
    return if (end < s.len) end + 1 else s.len;
}

pub fn skipBacktick(s: []const u8, from: usize) usize {
    const end = findClosingBacktick(s, from);
    return if (end < s.len) end + 1 else s.len;
}

/// Steps past a `${...}` or `$(...)` group, or null at anything else.
pub fn skipExpansion(s: []const u8, i: usize) ?usize {
    if (i + 1 >= s.len or (s[i + 1] != '{' and s[i + 1] != '(')) return null;
    const close: u8 = if (s[i + 1] == '{') '}' else ')';
    const end = findMatching(s, i + 1, s[i + 1], close) orelse return s.len;
    return if (end < s.len) end + 1 else s.len;
}

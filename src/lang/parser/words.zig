//! What a single word means to the parser: keywords, names, assignments.

const std = @import("std");
const lexer = @import("../lexer.zig");
const ast = @import("../ast.zig");
const compound_assign = @import("../../base/compound.zig");

pub const keywords = [_][]const u8{ "let", "fn", "return", "alias", "env", "break", "continue" };

/// Words that close a POSIX command list; a statement never starts with one.
pub const list_terminators = [_][]const u8{ "then", "elif", "else", "fi", "do", "done", "esac" };

/// Names an expression gives a meaning of its own, so a condition that uses
/// one is never read as a command.
pub const expression_words = [_][]const u8{ "not", "and", "or", "true", "false", "null" };

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn oneOf(text: []const u8, options: []const []const u8) bool {
    for (options) |option| {
        if (eql(text, option)) return true;
    }
    return false;
}

pub fn lineOf(t: lexer.Token) u32 {
    return std.math.cast(u32, t.line) orelse std.math.maxInt(u32);
}

/// Like bash, a function name may be almost any plain word (`0x0`, `a-b`,
/// `x/y`), but never one with quotes, expansions or `=`, nor a reserved word.
pub fn validFunctionName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '-') return false;
    for (name) |c| {
        switch (c) {
            '\'', '"', '`', '$', '\\', '=', '(', ')', '{', '}', '[', ']', '*', '?', '~', '#' => return false,
            else => {},
        }
    }
    return !oneOf(name, &list_terminators) and !oneOf(name, &compound_keywords) and !oneOf(name, &.{ "function", "time", "in", "!" });
}

pub const compound_keywords = [_][]const u8{ "if", "while", "until", "for", "select", "case" };

pub fn isIdentifier(s: []const u8) bool {
    if (s.len == 0) return false;
    if (!std.ascii.isAlphabetic(s[0]) and s[0] != '_') return false;
    for (s[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

/// True when the word is a bare, unquoted keyword (quoted words keep their
/// quote characters, so they never compare equal to a keyword).
pub fn isKeyword(t: lexer.Token, kw: []const u8) bool {
    return t.tag == .word and eql(t.text, kw);
}

pub fn isCaseTerminator(tag: lexer.Tag) bool {
    return tag == .dsemi or tag == .semi_amp or tag == .dsemi_amp;
}

/// A descriptor number such as `3` in `3>file` or `10` in `10>file`.
fn parseFdNumber(text: []const u8) ?i32 {
    if (text.len == 0 or text.len > 9) return null;
    var value: i32 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

/// What may precede a redirect operator: a number, or `{name}` asking the
/// shell to allocate a descriptor and store it in `name`.
pub const RedirectFd = struct { fd: i32 = -1, name: []const u8 = "" };

pub fn redirectFdWord(text: []const u8) ?RedirectFd {
    if (text.len > 2 and text[0] == '{' and text[text.len - 1] == '}') {
        const name = text[1 .. text.len - 1];
        return if (isIdentifier(name)) .{ .name = name } else null;
    }
    return .{ .fd = parseFdNumber(text) orelse return null };
}

/// Splits `NAME=value`, `NAME+=value` and `NAME[subscript]=value` when NAME
/// is a plain identifier. A quoted or otherwise non-identifier left-hand side
/// is an ordinary word.
pub fn parseAssignment(word: []const u8) ?ast.PrefixAssign {
    var i: usize = 0;
    while (i < word.len and (std.ascii.isAlphanumeric(word[i]) or word[i] == '_')) i += 1;
    const name = word[0..i];
    if (!isIdentifier(name)) return null;
    var index: ?[]const u8 = null;
    if (i < word.len and word[i] == '[') {
        const close = compound_assign.closeBracket(word, i) orelse return null;
        index = word[i + 1 .. close];
        i = close + 1;
    }
    var append = false;
    if (i < word.len and word[i] == '+') {
        append = true;
        i += 1;
    }
    if (i >= word.len or word[i] != '=') return null;
    return .{ .name = name, .value = word[i + 1 ..], .index = index, .append = append };
}

/// Commands whose `NAME=(...)` arguments are array assignments.
pub fn isDeclaration(word: []const u8) bool {
    return eql(word, "declare") or eql(word, "typeset") or eql(word, "local");
}

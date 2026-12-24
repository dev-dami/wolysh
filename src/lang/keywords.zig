//! The reserved words, for listing and completing them.

const std = @import("std");

/// Reserved words of the language, including the POSIX ones.
pub const keywords = [_][]const u8{
    "let",   "if",       "else",   "for",  "while", "fn", "return", "alias", "env",
    "break", "continue", "then",   "elif", "fi",    "do", "done",   "case",  "esac",
    "until", "function", "select", "time", "in",    "[[", "]]",     "{",     "}",
    "!",     "coproc",
};

pub fn isKeyword(name: []const u8) bool {
    for (keywords) |word| {
        if (std.mem.eql(u8, word, name)) return true;
    }
    return false;
}

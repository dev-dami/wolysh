//! Scanning the text of an arithmetic expression for `$` expansions: where one
//! ends, and the delimiter closing a `(` or `{`.

const std = @import("std");

pub fn isIdentStart(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '_';
}

pub fn isIdentChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// End of the expansion or backtick substitution starting at `i`, or null when
/// its closing delimiter is missing. A `$` that starts nothing ends at `i + 1`.
pub fn expansionEnd(s: []const u8, i: usize) ?usize {
    if (s[i] == '`') {
        var j = i + 1;
        while (j < s.len) : (j += 1) {
            if (s[j] == '\\') {
                j += 1;
            } else if (s[j] == '`') {
                return j + 1;
            }
        }
        return null;
    }
    if (i + 1 >= s.len) return i + 1;
    const c = s[i + 1];
    if (c == '{' or c == '(') {
        const close = matchingClose(s, i + 1) orelse return null;
        return close + 1;
    }
    if (isIdentStart(c)) {
        var j = i + 2;
        while (j < s.len and isIdentChar(s[j])) j += 1;
        return j;
    }
    if (std.ascii.isDigit(c) or std.mem.indexOfScalar(u8, "?$!#@*-", c) != null) return i + 2;
    return i + 1;
}

/// Index of the delimiter closing the `(` or `{` at `open`, skipping quoted
/// text and nested pairs.
fn matchingClose(s: []const u8, open: usize) ?usize {
    const open_c = s[open];
    const close_c: u8 = if (open_c == '(') ')' else '}';
    var depth: usize = 0;
    var i = open;
    while (i < s.len) : (i += 1) {
        const c = s[i];
        if (c == '\\') {
            i += 1;
        } else if (c == '\'') {
            i = std.mem.indexOfScalarPos(u8, s, i + 1, '\'') orelse return null;
        } else if (c == '"') {
            i += 1;
            while (i < s.len and s[i] != '"') : (i += 1) {
                if (s[i] == '\\') i += 1;
            }
            if (i >= s.len) return null;
        } else if (c == open_c) {
            depth += 1;
        } else if (c == close_c) {
            depth -= 1;
            if (depth == 0) return i;
        }
    }
    return null;
}

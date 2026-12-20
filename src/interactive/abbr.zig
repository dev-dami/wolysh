//! Finds the abbreviation (see `builtins/abbr.zig`) that the line editor
//! should expand.
//!
//! Only a bare word in command position qualifies: the first word of the
//! line, or the first after `|`, `&&`, `||`, `;`, `&`, `(`, a newline, or a
//! leading keyword such as `then` and `do`. A word with any quote or
//! backslash in it never expands, as in fish. The scan is a light lexer, not
//! the real parser, because the line is usually unfinished when you type it.

const std = @import("std");
const shellmod = @import("../shell.zig");

const Shell = shellmod.Shell;

pub const Match = struct {
    start: usize,
    end: usize,
    expansion: []const u8,
};

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isOperator(c: u8) bool {
    return switch (c) {
        '|', '&', ';', '(', ')', '\n', '<', '>' => true,
        else => false,
    };
}

fn allDigits(word: []const u8) bool {
    if (word.len == 0) return false;
    for (word) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// True when `text[i]` begins a redirection operator: `<`, `>`, or `&>`.
fn isRedirectStart(text: []const u8, i: usize) bool {
    return switch (text[i]) {
        '<', '>' => true,
        '&' => i + 1 < text.len and text[i + 1] == '>',
        else => false,
    };
}

fn isAssignment(word: []const u8) bool {
    if (word.len == 0 or !(std.ascii.isAlphabetic(word[0]) or word[0] == '_')) return false;
    for (word, 0..) |c, i| {
        if (c == '=') return i > 0;
        if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    }
    return false;
}

fn keepsCommandPosition(word: []const u8) bool {
    const words = [_][]const u8{ "then", "else", "do", "time", "!", "elif", "if", "while", "until" };
    for (words) |w| {
        if (std.mem.eql(u8, w, word)) return true;
    }
    return isAssignment(word);
}

/// The abbreviation ending exactly at `cursor`, if the word there is in
/// command position, unquoted, and defined.
pub fn find(sh: *const Shell, buf: []const u8, cursor: usize) ?Match {
    if (cursor > buf.len) return null;
    // The cursor must be at the end of a word, not inside one.
    if (cursor < buf.len and !isBlank(buf[cursor]) and !isOperator(buf[cursor])) return null;
    const text = buf[0..cursor];

    var i: usize = 0;
    var command = true;
    // Set after a redirection operator: the next word is its target, which is
    // never a command and does not change command position (`> out cmd` is
    // parsed by Bash as a redirection followed by the command `cmd`).
    var redir_target = false;
    while (i < text.len) {
        const c = text[i];
        if (isBlank(c)) {
            i += 1;
            continue;
        }
        if (isRedirectStart(text, i)) {
            // `<`, `>`, `&>` and friends start a redirection, whose target is
            // not a command.
            if (c == '&') i += 1;
            while (i < text.len and (text[i] == '<' or text[i] == '>' or text[i] == '&' or text[i] == '|')) : (i += 1) {
                // `>&` and `>|` belong to the operator, but `>` after `&`
                // already did.
            }
            redir_target = true;
            continue;
        }
        if (isOperator(c)) {
            command = true;
            redir_target = false;
            i += 1;
            continue;
        }
        const start = i;
        var quoted = false;
        while (i < text.len and !isBlank(text[i]) and !isOperator(text[i])) : (i += 1) {
            switch (text[i]) {
                '\\' => {
                    quoted = true;
                    i += 1;
                },
                '\'' => {
                    quoted = true;
                    i += 1;
                    while (i < text.len and text[i] != '\'') i += 1;
                },
                '"' => {
                    quoted = true;
                    i += 1;
                    while (i < text.len and text[i] != '"') : (i += 1) {
                        if (text[i] == '\\') i += 1;
                    }
                },
                else => {},
            }
        }
        if (i > text.len) i = text.len;
        const word = text[start..i];
        if (redir_target) {
            if (i == text.len) return null;
            redir_target = false;
            continue;
        }
        // A file descriptor number in front of a redirection (`2> err`).
        if (!quoted and i < text.len and (text[i] == '<' or text[i] == '>') and allDigits(word)) continue;
        if (i == text.len) {
            if (!command or quoted) return null;
            const expansion = sh.getAbbr(word) orelse return null;
            return .{ .start = start, .end = i, .expansion = expansion };
        }
        if (!quoted) {
            command = command and keepsCommandPosition(word);
        } else {
            command = false;
        }
    }
    return null;
}

fn testShell() !Shell {
    var sh = try Shell.initBare(std.testing.allocator);
    try sh.setAbbr("gco", "git checkout");
    return sh;
}

test "abbreviations expand only in command position" {
    var sh = try testShell();
    defer sh.deinit();
    const m = find(&sh, "gco", 3).?;
    try std.testing.expectEqual(@as(usize, 0), m.start);
    try std.testing.expectEqualStrings("git checkout", m.expansion);
    try std.testing.expect(find(&sh, "  gco", 5) != null);
    try std.testing.expect(find(&sh, "ls | gco", 8) != null);
    try std.testing.expect(find(&sh, "a && gco", 8) != null);
    try std.testing.expect(find(&sh, "a || gco", 8) != null);
    try std.testing.expect(find(&sh, "a; gco", 6) != null);
    try std.testing.expect(find(&sh, "FOO=1 gco", 9) != null);
    try std.testing.expect(find(&sh, "echo gco", 8) == null);
    try std.testing.expect(find(&sh, "ls > gco", 8) == null);
    try std.testing.expect(find(&sh, "xgco", 4) == null);
    try std.testing.expect(find(&sh, "gc", 2) == null);
}

test "a redirection target is never a command and keeps command position" {
    var sh = try testShell();
    defer sh.deinit();
    // The word after a redirection operator is a file name.
    try std.testing.expect(find(&sh, "> gco", 5) == null);
    try std.testing.expect(find(&sh, ">> gco", 6) == null);
    try std.testing.expect(find(&sh, "< gco", 5) == null);
    try std.testing.expect(find(&sh, "2> gco", 6) == null);
    try std.testing.expect(find(&sh, "&> gco", 6) == null);
    try std.testing.expect(find(&sh, "cat <<< gco", 11) == null);
    try std.testing.expect(find(&sh, "ls 2>&1 > gco", 13) == null);
    // A leading redirection leaves the next real word in command position.
    try std.testing.expect(find(&sh, "> out gco", 9) != null);
    try std.testing.expect(find(&sh, "2> err gco", 10) != null);
    try std.testing.expect(find(&sh, ">out gco", 8) != null);
    // After a command it stays out of command position.
    try std.testing.expect(find(&sh, "echo > out gco", 14) == null);
    try std.testing.expect(find(&sh, "echo >out; gco", 14) != null);
}

test "quoted or escaped words and mid-word cursors do not expand" {
    var sh = try testShell();
    defer sh.deinit();
    try std.testing.expect(find(&sh, "'gco'", 5) == null);
    try std.testing.expect(find(&sh, "\"gco\"", 5) == null);
    try std.testing.expect(find(&sh, "\\gco", 4) == null);
    try std.testing.expect(find(&sh, "gco", 2) == null);
    try std.testing.expect(find(&sh, "echo 'a | gco", 13) == null);
}

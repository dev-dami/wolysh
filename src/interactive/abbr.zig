//! Finds the abbreviation (see `builtins/abbr.zig`) that the line editor
//! should expand.
//!
//! Only a bare word in command position qualifies: the first word of the
//! line, or the first after `|`, `&&`, `||`, `;`, `&`, `(`, a newline, or a
//! leading keyword such as `then` and `do`. A word with any quote or
//! backslash in it never expands, as in fish. An extended glob group such as
//! `@(a|b)` and an array literal such as `x=(a b)` hold plain words, not
//! commands, but a `$(...)` inside one does start a command. The scan is a
//! light lexer, not the real parser, because the line is usually unfinished
//! when you type it.

const std = @import("std");
const shellmod = @import("../shell/shell.zig");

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

/// True when `c` opens an extended glob group when it directly precedes a
/// `(`: `@(a|b)`, `!(x)`, `?(a)`, `*(a)`, `+(a)`.
fn isExtglobOpener(c: u8) bool {
    return c == '?' or c == '*' or c == '+' or c == '@' or c == '!';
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
        if (c == '+' and i > 0 and i + 1 < word.len and word[i + 1] == '=') return true;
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

const max_docs = 8;
const max_depth = 32;

const HereDoc = struct {
    /// The delimiter word as written, a slice of the scanned text.
    raw: []const u8 = "",
    dash: bool = false,
};

/// An open `(` and what its `)` returns to.
const Group = struct {
    kind: Kind,
    /// Command position of the word around the group, restored by its `)`.
    command: bool,

    const Kind = enum {
        /// `( ... )`: holds commands and is not part of a word.
        subshell,
        /// `$( ... )`, `<( ... )`, `>( ... )`: holds commands inside a word.
        subst,
        /// `@(a|b)` and friends: part of a word, every operator is literal.
        glob,
        /// `x=(a b)`: plain words inside an assignment.
        array,
    };
};

/// True when `line` equals the here-document delimiter `raw` after quote
/// removal, done as the parser does: a quote pair is dropped and keeps its
/// contents (so `<<'a"b'` is `a"b`), and a backslash outside single quotes
/// quotes the next character (inside double quotes only before `$`, a
/// backtick, `"` or `\`). Comparing here avoids a fixed-size copy.
fn delimMatches(raw: []const u8, line: []const u8) bool {
    var n: usize = 0;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        var emit: ?u8 = null;
        if (c == '\\' and quote != '\'' and i + 1 < raw.len) {
            const next = raw[i + 1];
            if (next == '\n') {
                i += 2;
                continue;
            }
            if (quote != '"' or next == '$' or next == '`' or next == '"' or next == '\\') {
                emit = next;
                i += 2;
            }
        }
        if (emit == null) {
            if (quote != 0) {
                if (c == quote) quote = 0 else emit = c;
            } else if (c == '\'' or c == '"') {
                quote = c;
            } else emit = c;
            i += 1;
        }
        if (emit) |e| {
            if (n >= line.len or line[n] != e) return false;
            n += 1;
        }
    }
    return n == line.len;
}

/// Index just past the here-document bodies that start at `i`, or
/// `text.len` when the text ends inside one (the cursor is in a body).
fn skipBodies(text: []const u8, start: usize, docs: []const HereDoc) usize {
    var i = start;
    for (docs) |doc| {
        while (true) {
            if (i >= text.len) return text.len;
            const eol = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse return text.len;
            var line = text[i..eol];
            if (doc.dash) line = std.mem.trimStart(u8, line, "\t");
            i = eol + 1;
            if (delimMatches(doc.raw, line)) break;
        }
    }
    return i;
}

/// The abbreviation ending exactly at `cursor`, if the word there is in
/// command position, unquoted, and defined.
pub fn find(sh: *const Shell, buf: []const u8, cursor: usize) ?Match {
    if (cursor > buf.len) return null;
    // The cursor must be at the end of a word, not inside one.
    if (cursor < buf.len and !isBlank(buf[cursor]) and !isOperator(buf[cursor])) return null;
    var scan: Scan = .{ .sh = sh, .text = buf[0..cursor] };
    while (scan.i < scan.text.len) {
        if (!scan.step()) break;
    }
    return scan.found;
}

/// The state of reading a command line up to the cursor, token by token.
const Scan = struct {
    sh: *const Shell,
    text: []const u8,
    i: usize = 0,
    command: bool = true,
    /// Set after a redirection operator: the next word is its target, which is
    /// never a command and does not change command position (`> out cmd` is
    /// parsed by Bash as a redirection followed by the command `cmd`).
    redir_target: bool = false,
    /// Here-documents opened on the current line. Their bodies start after the
    /// next newline and run to a line equal to the delimiter, and nothing in a
    /// body is a command, as in Bash.
    docs: [max_docs]HereDoc = undefined,
    ndocs: usize = 0,
    /// Set while the next word is a delimiter; true for `<<-`.
    heredoc_op: ?bool = null,
    /// Open `(` groups, so a `)` that ends a group inside a word can restore
    /// the command position of that word. Plain `( ... )` subshells restore
    /// nothing.
    stack: [max_depth]Group = undefined,
    depth: usize = 0,
    /// What the `(` at `i` opens, when the text before it already decided.
    next_group: Group.Kind = .subshell,
    /// Where the last group inside a word ended. Text right there continues
    /// that word (`X=$(pwd)@(x)`, `$(pwd)#x`): it is neither a new word nor a
    /// comment, as in Bash.
    word_end: usize = std.math.maxInt(usize),
    /// Where the last assignment word stopped, for `X=<(cmd)`.
    assign_end: usize = std.math.maxInt(usize),
    /// The abbreviation at the end of the text, once found.
    found: ?Match = null,

    /// Reads one token. False when the answer is settled: `found` holds it.
    fn step(self: *Scan) bool {
        const c = self.text[self.i];
        const inside: Group.Kind = if (self.depth > 0) self.stack[self.depth - 1].kind else .subshell;
        if (isBlank(c)) {
            self.i += 1;
        } else if (inside == .glob and isOperator(c) and c != '(' and c != ')') {
            self.i += 1;
        } else if (isRedirectStart(self.text, self.i)) {
            self.redirection(c);
        } else if (c == '#' and self.i != self.word_end and inside != .glob) {
            // A `#` at the start of a word begins a comment that runs to the
            // newline, which still ends the command. A `#` inside a word
            // (`a#b`) or in quotes never gets here.
            while (self.i < self.text.len and self.text[self.i] != '\n') self.i += 1;
        } else if (isOperator(c)) {
            return self.operator(c, inside);
        } else {
            return self.readWord();
        }
        return true;
    }

    /// `<`, `>`, `&>` and friends start a redirection, whose target is not a
    /// command.
    fn redirection(self: *Scan, c: u8) void {
        const text = self.text;
        if (c == '&') self.i += 1;
        const op_start = self.i;
        // `>&` and `>|` belong to the operator, but `>` after `&` already did.
        while (self.i < text.len and (text[self.i] == '<' or text[self.i] == '>' or text[self.i] == '&' or text[self.i] == '|')) self.i += 1;
        self.heredoc_op = null;
        if (std.mem.eql(u8, text[op_start..self.i], "<<")) {
            self.heredoc_op = false;
            if (self.i < text.len and text[self.i] == '-') {
                self.heredoc_op = true;
                self.i += 1;
            }
        }
        const op = text[op_start..self.i];
        if (c != '&' and op.len == 1 and self.i < text.len and text[self.i] == '(') {
            // `<(` and `>(` are a word of their own, so what follows is an
            // argument, unless they are the target of a redirection
            // (`> >(tee log) cmd`) or continue a word (`X=<(cmd)`).
            self.next_group = .subst;
            const attached = op_start == self.assign_end or op_start == self.word_end;
            self.command = self.command and (self.redir_target or attached);
        }
        self.redir_target = true;
    }

    fn operator(self: *Scan, c: u8, inside: Group.Kind) bool {
        self.i += 1;
        const literal = inside == .glob or inside == .array;
        if (c == '(') {
            const kind = if (self.next_group == .subshell and literal) inside else self.next_group;
            // Nested too deep to know what an operator means.
            if (self.depth == max_depth) return false;
            self.stack[self.depth] = .{ .kind = kind, .command = self.command };
            self.depth += 1;
            self.command = kind == .subshell or kind == .subst;
        } else if (c == ')' and self.depth > 0) {
            self.depth -= 1;
            self.command = true;
            if (self.stack[self.depth].kind != .subshell) {
                self.command = self.stack[self.depth].command;
                self.word_end = self.i;
            }
        } else self.command = !literal;
        self.next_group = .subshell;
        self.redir_target = false;
        self.heredoc_op = null;
        if (c == '\n' and self.ndocs > 0) {
            self.i = skipBodies(self.text, self.i, self.docs[0..self.ndocs]);
            self.ndocs = 0;
        }
        return true;
    }

    /// Reads a word and settles what it means for the command position.
    fn readWord(self: *Scan) bool {
        const text = self.text;
        const start = self.i;
        var quoted = false;
        var i = start;
        while (i < text.len) {
            if (isBlank(text[i]) or isOperator(text[i])) break;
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
            i += 1;
        }
        if (i > text.len) i = text.len;
        self.i = i;
        const word = text[start..i];
        const continues = start == self.word_end;
        self.next_group = .subshell;
        if (i < text.len and text[i] == '(') {
            const last = word[word.len - 1];
            if (last == '$' and !(word.len >= 2 and word[word.len - 2] == '\\')) {
                self.next_group = .subst;
            } else if (isExtglobOpener(last)) {
                self.next_group = .glob;
            } else if (last == '=' and !continues and isAssignment(word)) {
                self.next_group = .array;
            }
        }
        if (self.redir_target) {
            if (i == text.len) return false;
            self.redir_target = false;
            if (self.heredoc_op) |dash| {
                if (self.ndocs < max_docs) {
                    self.docs[self.ndocs] = .{ .raw = word, .dash = dash };
                    self.ndocs += 1;
                }
                self.heredoc_op = null;
            }
            return true;
        }
        // A file descriptor number in front of a redirection (`2> err`).
        if (!quoted and i < text.len and (text[i] == '<' or text[i] == '>') and allDigits(word)) return true;
        if (i == text.len) {
            if (!self.command or quoted or continues) return false;
            const expansion = self.sh.getAbbr(word) orelse return false;
            self.found = .{ .start = start, .end = i, .expansion = expansion };
            return false;
        }
        // The first part of the word already settled its role.
        if (continues) return true;
        // `X="a b"` is an assignment, but a quoted keyword is a plain word, and
        // so is the `!` of `!(x)`.
        const keeps = if (quoted or self.next_group == .glob) isAssignment(word) else keepsCommandPosition(word);
        if (isAssignment(word)) self.assign_end = i;
        self.command = self.command and keeps;
        return true;
    }
};

fn findEnd(sh: *const Shell, buf: []const u8) ?Match {
    return find(sh, buf, buf.len);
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

test "here-document bodies are not command position" {
    var sh = try testShell();
    defer sh.deinit();
    try std.testing.expect(findEnd(&sh, "cat <<EOF\ngco") == null);
    try std.testing.expect(findEnd(&sh, "cat <<EOF\nfoo\ngco") == null);
    try std.testing.expect(findEnd(&sh, "cat <<-EOF\n\tEOF\ngco") != null);
    try std.testing.expect(findEnd(&sh, "cat <<'EOF'\ngco") == null);
    try std.testing.expect(findEnd(&sh, "cat <<\"E O\"\nE O\ngco") != null);
    try std.testing.expect(findEnd(&sh, "cat <<EOF\nx\nEOF\ngco") != null);
    try std.testing.expect(findEnd(&sh, "cat <<EOF\nEOF\ngco") != null);
    // Two here-documents on one line, and a partial delimiter line.
    try std.testing.expect(findEnd(&sh, "cat <<A <<B\na\nA\ngco") == null);
    try std.testing.expect(findEnd(&sh, "cat <<A <<B\na\nA\nb\nB\ngco") != null);
    try std.testing.expect(findEnd(&sh, "cat <<EOF\nEOFX\ngco") == null);
    // `<<<` is a here-string, not a here-document.
    try std.testing.expect(findEnd(&sh, "cat <<< x\ngco") != null);
    // Same line: the command before the heredoc operator still counts.
    try std.testing.expect(findEnd(&sh, "cat <<EOF; gco") != null);
}

test "a comment does not open a here-document" {
    var sh = try testShell();
    defer sh.deinit();
    try std.testing.expect(findEnd(&sh, "# cat <<EOF\ngco") != null);
    try std.testing.expect(findEnd(&sh, "echo x # <<EOF\ngco") != null);
    // A `#` inside a word is not a comment.
    try std.testing.expect(findEnd(&sh, "cat a#b <<EOF\ngco") == null);
    try std.testing.expect(findEnd(&sh, "# note") == null);
}

test "long and quoted here-document delimiters compare in full" {
    var sh = try testShell();
    defer sh.deinit();
    const long = "A" ** 70;
    const long2 = "A" ** 64 ++ "B" ** 6;
    // A line equal only to the first 64 bytes does not close the body.
    try std.testing.expect(findEnd(&sh, "cat <<" ++ long ++ "\n" ++ "A" ** 64 ++ "\ngco") == null);
    try std.testing.expect(findEnd(&sh, "cat <<" ++ long2 ++ "\n" ++ long ++ "\ngco") == null);
    try std.testing.expect(findEnd(&sh, "cat <<" ++ long ++ "\n" ++ long ++ "\ngco") != null);
    // Only syntactic quotes are removed: `<<'a"b'` is `a"b`.
    try std.testing.expect(findEnd(&sh, "cat <<'a\"b'\na\"b\ngco") != null);
    try std.testing.expect(findEnd(&sh, "cat <<'a\"b'\nab\ngco") == null);
    try std.testing.expect(findEnd(&sh, "cat <<\"a'b\"\na'b\ngco") != null);
    try std.testing.expect(findEnd(&sh, "cat <<a\\ b\na b\ngco") != null);
}

test "a parenthesis closing a substitution restores command position" {
    var sh = try testShell();
    defer sh.deinit();
    try std.testing.expect(findEnd(&sh, "echo $(pwd) gco") == null);
    try std.testing.expect(findEnd(&sh, "echo $(echo $(pwd) x) gco") == null);
    try std.testing.expect(findEnd(&sh, "echo $(gco") != null);
    try std.testing.expect(findEnd(&sh, "echo x$(pwd) gco") == null);
    try std.testing.expect(findEnd(&sh, "X=$(pwd) gco") != null);
    try std.testing.expect(findEnd(&sh, "echo > $(pwd) gco") == null);
    // A plain subshell keeps its behaviour.
    try std.testing.expect(findEnd(&sh, "(pwd) gco") != null);
    try std.testing.expect(findEnd(&sh, "(gco") != null);
    try std.testing.expect(findEnd(&sh, "echo $(pwd); gco") != null);
}

test "an extended glob group stays part of its word" {
    var sh = try testShell();
    defer sh.deinit();
    // The parentheses of `@(a|b)` are not separators, so `gco` is an argument.
    try std.testing.expect(findEnd(&sh, "echo @(a|b) gco") == null);
    try std.testing.expect(findEnd(&sh, "echo !(x)#y gco") == null);
    try std.testing.expect(findEnd(&sh, "ls *.@(c|h) gco") == null);
    // The group nests, and an unfinished one runs to the end of the line.
    try std.testing.expect(findEnd(&sh, "echo @(a|@(b|c)) gco") == null);
    try std.testing.expect(findEnd(&sh, "echo @(a|b gco") == null);
    // A `#` after a substitution followed by a group is still one word.
    try std.testing.expect(findEnd(&sh, "echo $(pwd)#@(x) gco") == null);
    // A real separator still restores command position.
    try std.testing.expect(findEnd(&sh, "echo @(a|b); gco") != null);
    try std.testing.expect(findEnd(&sh, "echo $(pwd)#x; gco") != null);
}

test "a group inside a word keeps the role of that word" {
    var sh = try testShell();
    defer sh.deinit();
    // The suffix after `$(...)` belongs to the assignment or the target.
    for ([_][]const u8{
        "X=$(pwd)@(x) gco",
        ">$(pwd)@(x) gco",
        "X=$(pwd)x gco",
        "X=$(a)$(b)'c' gco",
        "X=@(a|b) gco",
        "X=\"a b\" gco",
        "X+=$(pwd) gco",
        "x=(a b) gco",
        "> >(tee log) gco",
        "X=<(pwd) gco",
        "X=$(a)<(b) gco",
    }) |line| try std.testing.expect(findEnd(&sh, line) != null);
    for ([_][]const u8{
        "echo $(pwd)@(x) gco",
        "echo X=$(pwd)@(x) gco",
        "!(x) gco",
        "X=$(pwd)gco",
        ">$(pwd)gco",
        "diff <(ls) gco",
        "echo X=<(pwd) gco",
        "echo " ++ "@(" ** 32 ++ "|gco",
        "echo " ++ "@(" ** 33 ++ "|gco",
        "<(ls) gco",
        "\"then\" gco",
    }) |line| try std.testing.expect(findEnd(&sh, line) == null);
}

test "a substitution inside a glob group or array holds commands" {
    var sh = try testShell();
    defer sh.deinit();
    for ([_][]const u8{
        "echo @($(gco",
        "echo @(a|$(ls | gco",
        "echo @(a|@(b|$(gco",
        "x=($(gco",
        "x=(<(gco",
        "diff <(gco",
        "echo @(a|$(pwd)); gco",
    }) |line| try std.testing.expect(findEnd(&sh, line) != null);
    // Everything else inside one is a plain word.
    for ([_][]const u8{
        "echo @(gco",
        "echo @(x|gco",
        "echo @($(pwd)|gco",
        "echo @(#|gco",
        "echo @(<<a|gco",
        "echo @(a|$(pwd)) gco",
        "x=(gco",
        "x=(a\ngco",
        "x+=(gco",
        "x=($(pwd) gco",
    }) |line| try std.testing.expect(findEnd(&sh, line) == null);
}

test "a # right after a substitution continues the word, not a comment" {
    var sh = try testShell();
    defer sh.deinit();
    try std.testing.expect(findEnd(&sh, "echo $(pwd)#x gco") == null);
    // The `;` is not swallowed by a comment, so `gco` is a command again.
    try std.testing.expect(findEnd(&sh, "echo $(pwd)#x; gco") != null);
    // After whitespace a `#` still starts a comment.
    try std.testing.expect(findEnd(&sh, "echo $(pwd) #x; gco") == null);
    try std.testing.expect(findEnd(&sh, "echo #x; gco") == null);
}

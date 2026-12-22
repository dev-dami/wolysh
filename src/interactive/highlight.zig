//! Syntax highlighting for the interactive line editor.
//!
//! Highlighting runs over the lexer's word-mode tokens. Whitespace is not part
//! of any token, so the gaps between tokens are copied through verbatim, which
//! keeps the rendered line byte-identical to what the user typed.

const std = @import("std");
const lexer = @import("../lexer.zig");
const shellmod = @import("../shell.zig");
const builtins = @import("../builtins.zig");
const autoload = @import("../autoload.zig");
const proc = @import("../proc.zig");
const sys = @import("../sys.zig");
const theme_mod = @import("theme.zig");

const Shell = shellmod.Shell;

pub const reset = "\x1b[0m";
pub const bold = "\x1b[1m";
pub const dim = "\x1b[2m";
pub const red = "\x1b[31m";
pub const green = "\x1b[32m";
pub const yellow = "\x1b[33m";
pub const blue = "\x1b[34m";
pub const magenta = "\x1b[35m";
pub const cyan = "\x1b[36m";
pub const gray = "\x1b[90m";

pub const keyword = bold ++ magenta;

/// False when `NO_COLOR` is set to a non-empty value (https://no-color.org).
pub fn colorEnabled(sh: *const Shell) bool {
    const value = sh.getEnv("NO_COLOR") orelse return true;
    return value.len == 0;
}

const KeywordKind = enum {
    /// A command follows: `then`, `else`, `do`, `time`, `!`.
    command,
    /// An expression or arguments follow: wsh `if`/`while`, `fi`, `return`.
    argument,
    /// A name follows, then possibly `in`: `for`, `select`, `case`.
    name_then_in,
};

fn keywordKind(word: []const u8) ?KeywordKind {
    const table = [_]struct { []const u8, KeywordKind }{
        .{ "then", .command },      .{ "else", .command },        .{ "do", .command },
        .{ "time", .command },      .{ "!", .command },           .{ "if", .argument },
        .{ "elif", .argument },     .{ "while", .argument },      .{ "until", .argument },
        .{ "fi", .argument },       .{ "done", .argument },       .{ "esac", .argument },
        .{ "function", .argument }, .{ "fn", .argument },         .{ "let", .argument },
        .{ "return", .argument },   .{ "break", .argument },      .{ "continue", .argument },
        .{ "for", .name_then_in },  .{ "select", .name_then_in }, .{ "case", .name_then_in },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, entry[0], word)) return entry[1];
    }
    return null;
}

/// Most `stat` calls one render makes for path feedback.
pub const max_path_checks = 16;

/// Per-render state: the theme, the stat budget and bracket depth.
const Ctx = struct {
    sh: *Shell,
    theme: *const theme_mod.Theme,
    /// Shared across the lines of one frame, so a long multi-line command
    /// costs the same 16 `stat` calls as a short one.
    checks_left: *u8,

    fn op(self: *const Ctx) []const u8 {
        return self.theme.operator.orElse(magenta);
    }
    fn err(self: *const Ctx) []const u8 {
        return self.theme.@"error".orElse(red);
    }
};

fn paint(out: *std.Io.Writer, colour: []const u8, text: []const u8) !void {
    try out.writeAll(colour);
    try out.writeAll(text);
    try out.writeAll(reset);
}

/// Writes whitespace the lexer skipped, colouring any `#` comment in it.
fn writeGap(out: *std.Io.Writer, ctx: *const Ctx, gap: []const u8) !void {
    var i: usize = 0;
    var plain: usize = 0;
    while (i < gap.len) {
        const comment_start = gap[i] == '#' and (i == 0 or gap[i - 1] == ' ' or gap[i - 1] == '\t' or gap[i - 1] == '\n');
        if (!comment_start) {
            i += 1;
            continue;
        }
        try out.writeAll(gap[plain..i]);
        const end = std.mem.indexOfScalarPos(u8, gap, i, '\n') orelse gap.len;
        try paint(out, ctx.theme.comment.orElse(gray), gap[i..end]);
        i = end;
        plain = end;
    }
    try out.writeAll(gap[plain..]);
}

/// Appends `src` with ANSI colours to `out`.
pub fn render(out: *std.Io.Writer, sh: *Shell, src: []const u8) !void {
    var budget: u8 = max_path_checks;
    return renderBudget(out, sh, src, &budget);
}

/// `render` for one line of a frame: `checks_left` is the frame's remaining
/// `stat` budget for path feedback, spent across all of its lines.
pub fn renderBudget(out: *std.Io.Writer, sh: *Shell, src: []const u8, checks_left: *u8) !void {
    var carry: Carry = .{};
    return renderCarry(out, sh, src, checks_left, &carry);
}

/// Open-delimiter state handed from one line of a frame to the next, so a
/// closing `}` or `)` on a continuation line is not mistaken for a stray one.
/// It is a few integers, so carrying it costs nothing per keystroke.
pub const Carry = struct {
    depth: u16 = 0,
    group_depth: u16 = 0,
    case_pattern: bool = false,
    case_depth: u8 = 0,
    /// The next word is a `case` pattern, not a command: after `in` and `;;`.
    pattern_pos: bool = false,
    /// `$(` groups the lexer scanned inside a word and left unclosed.
    sub_depth: u8 = 0,
    /// The quote the last line left open: `'`, `"`, or `c` for `$'`.
    quote: u8 = 0,
};

/// `renderBudget` for line N of a frame: `carry` holds the delimiters left
/// open by lines 0..N-1 and is updated with this line's.
pub fn renderCarry(out: *std.Io.Writer, sh: *Shell, line: []const u8, checks_left: *u8, carry: *Carry) !void {
    if (!colorEnabled(sh)) return out.writeAll(line);

    var ctx: Ctx = .{ .sh = sh, .theme = &sh.config.theme, .checks_left = checks_left };
    // The line starts inside a string: that part is text, so its brackets
    // neither open nor close anything.
    const inside_string = carry.quote != 0;
    var src = line;
    if (inside_string) {
        const end = closingQuote(line, carry.quote);
        try paint(out, ctx.theme.quote.orElse(yellow), line[0 .. end orelse line.len]);
        src = line[end orelse return ..];
        carry.quote = 0;
    }
    // `case` blocks whose `)` pattern terminators are not unmatched.
    var case_depth: u8 = carry.case_depth;
    var sub_depth: u8 = carry.sub_depth;
    var pattern_pos = carry.pattern_pos;
    var lx = lexer.Lexer.init(src);
    lx.depth = carry.depth;
    lx.group_depth = carry.group_depth;
    lx.case_pattern = carry.case_pattern;
    defer {
        carry.depth = lx.depth;
        carry.group_depth = lx.group_depth;
        carry.case_pattern = lx.case_pattern;
        carry.case_depth = case_depth;
        carry.sub_depth = sub_depth;
        carry.pattern_pos = pattern_pos;
    }
    var prev_end: usize = 0;
    var expect_command = !inside_string;
    var expect_filename = false;
    // Counts down the words of `for NAME in`, `case WORD in`.
    var in_countdown: u8 = 0;
    // The pending countdown belongs to a `case`, so its `in` opens patterns.
    var countdown_is_case = false;

    while (true) {
        // A `)` is unmatched only when the lexer holds no open group for it.
        const stray_paren = lx.group_depth == 0 and !lx.case_pattern and case_depth == 0 and sub_depth == 0;
        // In a pattern list the lexer must end a word at `)`, as it does for
        // the parser.
        lx.case_pattern = pattern_pos;
        const tok = lx.next();
        if (tok.tag == .eof) break;

        // Copy the whitespace and comments the lexer skipped.
        if (tok.start > prev_end) try writeGap(out, &ctx, src[prev_end..tok.start]);
        prev_end = @min(tok.start + tok.text.len, src.len);

        switch (tok.tag) {
            .word => {
                const open = scanOpen(tok.text, sub_depth);
                sub_depth = open.subs;
                // Only the last word of a line can leave its quote open.
                carry.quote = open.quote;
                if (expect_filename) {
                    try out.writeAll(yellow);
                    try out.writeAll(tok.text);
                    try out.writeAll(reset);
                    expect_filename = false;
                    continue;
                }
                if (pattern_pos and !std.mem.eql(u8, tok.text, "esac")) {
                    // A pattern is a word to match, never a command to look up.
                    try out.writeAll(tok.text);
                    continue;
                }
                if (expect_command) {
                    if (keywordKind(tok.text)) |kind| {
                        if (std.mem.eql(u8, tok.text, "case")) case_depth +|= 1;
                        if (std.mem.eql(u8, tok.text, "esac") and case_depth > 0) case_depth -= 1;
                        if (std.mem.eql(u8, tok.text, "esac")) pattern_pos = false;
                        countdown_is_case = std.mem.eql(u8, tok.text, "case");
                        try out.writeAll(keyword);
                        try out.writeAll(tok.text);
                        try out.writeAll(reset);
                        expect_command = kind == .command;
                        in_countdown = if (kind == .name_then_in) 2 else 0;
                        continue;
                    }
                    if (std.mem.eql(u8, tok.text, "}") and lx.depth == 0) {
                        try paint(out, ctx.err(), tok.text);
                        continue;
                    }
                    try writeCommandWord(out, &ctx, tok.text);
                    expect_command = false;
                } else if (in_countdown == 1 and std.mem.eql(u8, tok.text, "in")) {
                    try out.writeAll(keyword);
                    try out.writeAll(tok.text);
                    try out.writeAll(reset);
                    in_countdown = 0;
                    if (countdown_is_case) pattern_pos = true;
                } else {
                    try writeArgument(out, &ctx, tok.text, true);
                    if (in_countdown > 0) in_countdown -= 1;
                }
            },
            .out, .out_append, .in => {
                try paint(out, ctx.op(), tok.text);
                expect_filename = true;
            },
            .dsemi, .semi_amp, .dsemi_amp => {
                try paint(out, ctx.op(), tok.text);
                expect_command = true;
                in_countdown = 0;
                if (case_depth > 0) pattern_pos = true;
            },
            .pipe => {
                try paint(out, ctx.op(), tok.text);
                // `a|b)` keeps matching patterns.
                if (!pattern_pos) expect_command = true;
                in_countdown = 0;
            },
            .pipepipe, .semi, .amp, .ampamp => {
                try paint(out, ctx.op(), tok.text);
                expect_command = true;
                in_countdown = 0;
            },
            .lbrace, .rbrace => {
                try paint(out, ctx.op(), tok.text);
                expect_command = true;
                in_countdown = 0;
            },
            .rparen => if (sub_depth > 0) {
                sub_depth -= 1;
                try out.writeAll(tok.text);
            } else if (pattern_pos) {
                // The `)` ends the pattern list; a command follows it.
                pattern_pos = false;
                expect_command = true;
                try out.writeAll(tok.text);
            } else if (stray_paren) {
                try paint(out, ctx.err(), tok.text);
            } else {
                try out.writeAll(tok.text);
            },
            .newline => {
                try out.writeAll("\n");
                expect_command = true;
                in_countdown = 0;
            },
            .invalid => try paint(out, ctx.err(), tok.text),
            else => try out.writeAll(tok.text),
        }
    }

    if (prev_end < src.len) try writeGap(out, &ctx, src[prev_end..]);
}

/// Index just past the quote that ends a string of kind `quote` (see
/// `Carry.quote`), or null when the string runs on past `line`.
fn closingQuote(line: []const u8, quote: u8) ?usize {
    const close: u8 = if (quote == '"') '"' else '\'';
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and quote != '\'') {
            i += 1;
        } else if (line[i] == close) return i + 1;
    }
    return null;
}

/// What one word leaves open for the lines after it: `open` adjusted for its
/// `$(` and `)`, and the quote it does not close.
fn scanOpen(word: []const u8, open: u8) struct { subs: u8, quote: u8 } {
    var n: i32 = open;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < word.len) : (i += 1) {
        const c = word[i];
        if (quote == '\'') {
            if (c == '\'') quote = 0;
            continue;
        }
        if (quote == 'c') {
            // `$'...'`: a backslash escapes the next character, so `\'` stays
            // inside the string, as in the lexer and Bash.
            if (c == '\\') i += 1 else if (c == '\'') quote = 0;
            continue;
        }
        if (c == '\\') {
            i += 1;
        } else if (c == '$' and quote == 0 and i + 1 < word.len and word[i + 1] == '\'') {
            quote = 'c';
            i += 1;
        } else if (c == '"') {
            quote = if (quote == '"') 0 else '"';
        } else if (c == '\'' and quote == 0) {
            quote = '\'';
        } else if (c == '$' and i + 1 < word.len and word[i + 1] == '(') {
            n += 1;
            i += 1;
        } else if (c == ')' and n > 0) n -= 1;
    }
    return .{ .subs = @intCast(@min(n, 255)), .quote = quote };
}

/// Colours a word in command position by how it would actually resolve.
fn writeCommandWord(out: *std.Io.Writer, ctx: *Ctx, word: []const u8) !void {
    const sh = ctx.sh;
    if (!isPlainName(word)) {
        try writeArgument(out, ctx, word, false);
        return;
    }

    const colour: []const u8 = if (builtins.isBuiltin(word) or
        sh.getFunc(word) != null or
        sh.getAlias(word) != null or
        sh.getAbbr(word) != null or
        isExecBuiltin(word) or
        isAutoloadable(sh, word))
        ctx.theme.command.orElse(bold ++ cyan)
    else if (resolves(sh, word))
        ctx.theme.command.orElse(bold ++ green)
    else
        ctx.theme.@"error".orElse(bold ++ red);

    try out.writeAll(colour);
    try out.writeAll(word);
    try out.writeAll(reset);
}

/// A function that `NAME.wsh` in the function path would define.
fn isAutoloadable(sh: *Shell, word: []const u8) bool {
    var buf: [autoload_probe]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    return autoload.find(sh, fba.allocator(), word) != null;
}

const autoload_probe = 4096 + 300;

fn isExecBuiltin(name: []const u8) bool {
    return std.mem.eql(u8, name, "source") or
        std.mem.eql(u8, name, "eval") or
        std.mem.eql(u8, name, ".");
}

fn resolves(sh: *Shell, name: []const u8) bool {
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        // An explicit path: no need to allocate, just test it.
        var buf: [std.os.linux.PATH_MAX]u8 = undefined;
        if (name.len + 1 > buf.len) return false;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        const fs = @import("../fs.zig");
        return fs.isExecutable(buf[0..name.len :0]);
    }

    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const resolved = @import("../node.zig").resolve(sh, arena_state.allocator(), name) catch return false;
    return resolved != null;
}

fn isPlainName(word: []const u8) bool {
    if (word.len == 0) return false;
    for (word) |c| {
        switch (c) {
            '\'', '"', '$', '*', '?', '[', ']', '\\', '~', '=' => return false,
            else => {},
        }
    }
    return true;
}

/// True when `word` names an existing file or directory, as fish underlines
/// it. Words with globs, `$`, quotes or escapes are skipped, and each call
/// spends one of the render's stat checks.
fn namesExistingPath(ctx: *Ctx, word: []const u8) bool {
    if (word.len == 0 or ctx.checks_left.* == 0) return false;
    for (word) |c| {
        switch (c) {
            '*', '?', '[', ']', '$', '\'', '"', '\\', '`', '(', ')', '{', '}', '<', '>' => return false,
            else => {},
        }
    }
    var buf: [std.os.linux.PATH_MAX]u8 = undefined;
    var n: usize = 0;
    if (word[0] == '~') {
        if (word.len > 1 and word[1] != '/') return false;
        const home = ctx.sh.getEnv("HOME") orelse return false;
        if (home.len + word.len > buf.len - 1) return false;
        @memcpy(buf[0..home.len], home);
        n = home.len;
        @memcpy(buf[n .. n + word.len - 1], word[1..]);
        n += word.len - 1;
    } else {
        if (word.len > buf.len - 1) return false;
        @memcpy(buf[0..word.len], word);
        n = word.len;
    }
    buf[n] = 0;
    ctx.checks_left.* -= 1;
    return @import("../fs.zig").exists(buf[0..n :0]);
}

/// Colours the quoted spans and variable references inside an argument.
/// `check_path` underlines the word when it names an existing path.
fn writeArgument(out: *std.Io.Writer, ctx: *Ctx, word: []const u8, check_path: bool) !void {
    // Attributes that stay on between the coloured pieces of the word.
    var base_buf: [128]u8 = undefined;
    var base_len: usize = 0;
    const param = ctx.theme.param.get();
    @memcpy(base_buf[0..param.len], param);
    base_len = param.len;
    if (check_path and namesExistingPath(ctx, word)) {
        const path = ctx.theme.path.orElse("\x1b[4m");
        if (base_len + path.len <= base_buf.len) {
            @memcpy(base_buf[base_len .. base_len + path.len], path);
            base_len += path.len;
        }
    }
    const base = base_buf[0..base_len];
    try out.writeAll(base);

    var i: usize = 0;
    var plain: usize = 0;
    while (i < word.len) {
        const c = word[i];
        var colour: []const u8 = "";
        var end = i;
        if (c == '\'' or c == '"') {
            const span = quoteEnd(word, i, false);
            end = span.end;
            const closed = span.closed;
            colour = if (closed) ctx.theme.quote.orElse(yellow) else ctx.err();
        } else if (c == '$' and i + 1 < word.len and word[i + 1] == '\'') {
            // `$'...'` is ANSI-C quoting: a backslash escapes the next
            // character, so `\'` does not close it, as in the lexer.
            const span = quoteEnd(word, i + 1, true);
            end = span.end;
            colour = if (span.closed) ctx.theme.quote.orElse(yellow) else ctx.err();
        } else if (c == '$') {
            end = variableEnd(word, i);
            colour = blue;
        } else if (c == '\\' and i + 1 < word.len) {
            end = i + 2;
            colour = gray;
        } else {
            i += 1;
            continue;
        }
        try out.writeAll(word[plain..i]);
        try paint(out, colour, word[i..end]);
        try out.writeAll(base);
        i = end;
        plain = end;
    }
    try out.writeAll(word[plain..]);
    if (base.len > 0) try out.writeAll(reset);
}

/// Where the quote opened at `start` ends, and whether an unescaped closing
/// quote was found (`"abc\"` runs to the end of the word, still open).
fn quoteEnd(word: []const u8, start: usize, ansi_c: bool) struct { end: usize, closed: bool } {
    const quote = word[start];
    var i = start + 1;
    while (i < word.len) : (i += 1) {
        if ((quote == '"' or ansi_c) and word[i] == '\\' and i + 1 < word.len) {
            i += 1;
            continue;
        }
        if (word[i] == quote) return .{ .end = i + 1, .closed = true };
    }
    return .{ .end = word.len, .closed = false };
}

fn variableEnd(word: []const u8, start: usize) usize {
    var i = start + 1;
    if (i >= word.len) return i;
    if (word[i] == '{') {
        while (i < word.len and word[i] != '}') i += 1;
        return if (i < word.len) i + 1 else i;
    }
    while (i < word.len and (std.ascii.isAlphanumeric(word[i]) or word[i] == '_' or word[i] == '?' or word[i] == '$' or word[i] == '!' or word[i] == '#')) i += 1;
    return i;
}

test "highlighting preserves the source text" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();

    var allocating: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer allocating.deinit();

    const src = "ls -la | grep 'x y' > out.txt && echo $HOME";
    try render(&allocating.writer, &sh, src);

    // Strip ANSI sequences and compare with the original.
    const rendered = allocating.writer.buffered();
    var plain: std.ArrayList(u8) = .empty;
    defer plain.deinit(std.testing.allocator);
    var i: usize = 0;
    while (i < rendered.len) {
        if (rendered[i] == 0x1b) {
            while (i < rendered.len and rendered[i] != 'm') i += 1;
            i += 1;
            continue;
        }
        try plain.append(std.testing.allocator, rendered[i]);
        i += 1;
    }
    try std.testing.expectEqualStrings(src, plain.items);
}

test "keywords are highlighted and NO_COLOR disables colour" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();

    var allocating: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer allocating.deinit();

    try render(&allocating.writer, &sh, "for x in a b; do echo $x; done");
    const rendered = allocating.writer.buffered();
    try std.testing.expect(std.mem.indexOf(u8, rendered, keyword ++ "for" ++ reset) != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, keyword ++ "in" ++ reset) != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, keyword ++ "do" ++ reset) != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, keyword ++ "done" ++ reset) != null);
    // `a` after `in` is an ordinary argument, not a keyword.
    try std.testing.expect(std.mem.indexOf(u8, rendered, keyword ++ "a") == null);

    allocating.writer.end = 0;
    try render(&allocating.writer, &sh, "case $x in a) echo;; esac");
    try std.testing.expect(std.mem.indexOf(u8, allocating.writer.buffered(), keyword ++ "in" ++ reset) != null);

    try sh.setEnv("NO_COLOR", "1");
    allocating.writer.end = 0;
    try render(&allocating.writer, &sh, "if true; then echo hi; fi");
    try std.testing.expectEqualStrings("if true; then echo hi; fi", allocating.writer.buffered());
}

fn renderToString(sh: *Shell, src: []const u8) ![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer allocating.deinit();
    try render(&allocating.writer, sh, src);
    return std.testing.allocator.dupe(u8, allocating.writer.buffered());
}

test "existing paths are underlined and missing ones are not" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();

    const hit = try renderToString(&sh, "echo /etc");
    defer std.testing.allocator.free(hit);
    try std.testing.expect(std.mem.indexOf(u8, hit, "\x1b[4m/etc" ++ reset) != null);

    const miss = try renderToString(&sh, "echo /no/such/wsh-path");
    defer std.testing.allocator.free(miss);
    try std.testing.expect(std.mem.indexOf(u8, miss, "\x1b[4m") == null);

    // Globs and variables are never stat-ed.
    const glob = try renderToString(&sh, "echo /et* $HOME");
    defer std.testing.allocator.free(glob);
    try std.testing.expect(std.mem.indexOf(u8, glob, "\x1b[4m") == null);
}

test "unterminated quotes and stray brackets use the error colour" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();

    const quote = try renderToString(&sh, "echo 'abc");
    defer std.testing.allocator.free(quote);
    try std.testing.expect(std.mem.indexOf(u8, quote, red ++ "'abc" ++ reset) != null);

    // A backslash-escaped quote inside double quotes does not close it.
    const escaped = try renderToString(&sh, "echo \"abc\\\"");
    defer std.testing.allocator.free(escaped);
    try std.testing.expect(std.mem.indexOf(u8, escaped, red ++ "\"abc\\\"" ++ reset) != null);

    // In `$'...'` a backslash-escaped single quote does not close it either,
    // and the real closing quote is not an error.
    const ansi = try renderToString(&sh, "echo $'it\\'s'");
    defer std.testing.allocator.free(ansi);
    try std.testing.expect(std.mem.indexOf(u8, ansi, yellow ++ "$'it\\'s'" ++ reset) != null);
    try std.testing.expect(std.mem.indexOf(u8, ansi, red) == null);

    const closed = try renderToString(&sh, "echo 'abc'");
    defer std.testing.allocator.free(closed);
    try std.testing.expect(std.mem.indexOf(u8, closed, yellow ++ "'abc'" ++ reset) != null);

    const paren = try renderToString(&sh, "echo a )");
    defer std.testing.allocator.free(paren);
    try std.testing.expect(std.mem.indexOf(u8, paren, red ++ ")" ++ reset) != null);

    const group = try renderToString(&sh, "(echo a)");
    defer std.testing.allocator.free(group);
    try std.testing.expect(std.mem.indexOf(u8, group, red) == null);

    const case = try renderToString(&sh, "case x in a) echo;; esac");
    defer std.testing.allocator.free(case);
    try std.testing.expect(std.mem.indexOf(u8, case, red) == null);
}

test "an extglob group stays part of its word without extglob" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();

    // With extglob off the operator and its `(` `)` are literal, as the
    // expander leaves the word as typed: the group is one word either way, so
    // neither paren is an operator, a stray `)` or an unclosed group.
    for ([_]u8{ '?', '*', '+', '@', '!' }) |op| {
        var word_buf: [16]u8 = undefined;
        const word = try std.fmt.bufPrint(&word_buf, "{c}(a|b)", .{op});
        var src_buf: [32]u8 = undefined;
        const src = try std.fmt.bufPrint(&src_buf, "echo {s}", .{word});
        for ([_]bool{ true, false }) |extglob| {
            sh.options.extglob = extglob;
            const out = try renderToString(&sh, src);
            defer std.testing.allocator.free(out);
            // No escape sequence inside the word: the parens are uncoloured.
            try std.testing.expect(std.mem.indexOf(u8, out, word) != null);
            try std.testing.expect(std.mem.indexOf(u8, out, red) == null);
        }
    }

    // A `)` that closes no word is still an error with extglob off.
    sh.options.extglob = false;
    const stray = try renderToString(&sh, "echo a )");
    defer std.testing.allocator.free(stray);
    try std.testing.expect(std.mem.indexOf(u8, stray, red ++ ")" ++ reset) != null);
}

test "theme variables override the built-in colours" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    sh.config.theme.command.set("magenta");
    sh.config.theme.comment.set("#010203");
    sh.config.theme.param.set("cyan");

    const out = try renderToString(&sh, "echo hi # note");
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[35mecho" ++ reset) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[36mhi" ++ reset) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, "\x1b[38;2;1;2;3m# note" ++ reset) != null);
}

fn renderLines(sh: *Shell, lines: []const []const u8) ![]u8 {
    var allocating: std.Io.Writer.Allocating = .init(std.testing.allocator);
    errdefer allocating.deinit();
    var budget: u8 = max_path_checks;
    var carry: Carry = .{};
    for (lines) |line| {
        try renderCarry(&allocating.writer, sh, line, &budget, &carry);
        try allocating.writer.writeAll("\n");
    }
    return allocating.toOwnedSlice();
}

test "a closing brace on a continuation line is not an error" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    const out = try renderLines(&sh, &.{ "if true {", "echo hi", "}" });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, red) == null);
    // Without carried depth the same brace is still flagged.
    const alone = try renderLines(&sh, &.{"}"});
    defer std.testing.allocator.free(alone);
    try std.testing.expect(std.mem.indexOf(u8, alone, red ++ "}") != null);
}

test "a closing paren, done and esac on continuation lines are not errors" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    const cases = [_][]const []const u8{
        &.{ "echo $(", "echo hi", ")" },
        &.{ "for i in 1 2; do", "echo $i", "done" },
        &.{ "case x in", "x) echo a ;;", "esac" },
        &.{ "case x in", "x)", "echo a", ";;", "esac" },
    };
    for (cases) |lines| {
        const out = try renderLines(&sh, lines);
        defer std.testing.allocator.free(out);
        // A pattern is not a command, and no closer is painted as stray.
        try std.testing.expect(std.mem.indexOf(u8, out, bold ++ red) == null);
        try std.testing.expect(std.mem.indexOf(u8, out, red ++ ")") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, red ++ "}") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, red ++ "done") == null);
        try std.testing.expect(std.mem.indexOf(u8, out, red ++ "esac") == null);
    }
}

test "case patterns are not commands" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    const cases = [_][]const []const u8{
        &.{"case x in x) echo y;; esac"},
        &.{ "case x in", "x) echo y ;;", "esac" },
        &.{ "case x in", "(x)", "echo y", ";;", "a|b)", "echo z", ";;", "esac" },
        &.{ "case x in", "a|b) echo y ;;", "*) echo z ;;", "esac" },
        &.{"for i in a b; do echo $i; done"},
    };
    for (cases) |lines| {
        const out = try renderLines(&sh, lines);
        defer std.testing.allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, bold ++ red) == null);
        try std.testing.expect(std.mem.indexOf(u8, out, red ++ ")") == null);
    }
    // The command after `)` is still looked up.
    const out = try renderLines(&sh, &.{ "case x in", "x)", "nosuchcmdzz", ";;", "esac" });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, bold ++ red ++ "nosuchcmdzz") != null);
}

test "a subshell closed on a later line is not an error" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    const out = try renderLines(&sh, &.{ "(", "echo hi", ")" });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, red) == null);
}

test "the path-check budget is shared by the lines of one frame" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    var budget: u8 = 3;
    var count: usize = 0;
    // Three lines of two existing paths each: only three checks in all.
    for (0..3) |_| {
        var allocating: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer allocating.deinit();
        try renderBudget(&allocating.writer, &sh, "echo /etc /usr", &budget);
        count += std.mem.count(u8, allocating.writer.buffered(), "\x1b[4m");
    }
    try std.testing.expectEqual(@as(usize, 3), count);
    try std.testing.expectEqual(@as(u8, 0), budget);
}

test "brackets inside a string that spans lines are text" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    // The `(` is in the string, so the final `)` is stray.
    for ([_][]const []const u8{
        &.{ "echo '", "(", "'", ")" },
        &.{ "echo \"", "( \\\" (", "\"", ")" },
        &.{ "echo $'", "( \\' (", "'", ")" },
    }) |lines| {
        const out = try renderLines(&sh, lines);
        defer std.testing.allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, red ++ ")") != null);
        try std.testing.expect(std.mem.indexOf(u8, out, yellow ++ "(") != null);
    }
    // A `)` in the string is not stray, and code after the string is code.
    const out = try renderLines(&sh, &.{ "(echo 'a", ") b' c)", "echo hi" });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, yellow ++ ") b'" ++ reset) != null);
    try std.testing.expect(std.mem.indexOf(u8, out, red ++ ")") == null);
}

test "a $( in single quotes, escaped or literal does not open a group" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    // The stray `)` after a quoted `$(` is flagged again.
    const cases = [_][]const u8{ "echo '$(' )", "echo \\$( )" };
    for (cases) |line| {
        const out = try renderLines(&sh, &.{line});
        defer std.testing.allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, red ++ ")") != null);
    }
    try std.testing.expectEqual(@as(u8, 0), scanOpen("'$('", 0).subs);
    try std.testing.expectEqual(@as(u8, 0), scanOpen("\\$(", 0).subs);
    try std.testing.expectEqual(@as(u8, 1), scanOpen("\"$(\"", 0).subs);
    try std.testing.expectEqual(@as(u8, 1), scanOpen("x$(", 0).subs);
    // `$'...'` honours `\'`, so the `$(` stays inside the string.
    try std.testing.expectEqual(@as(u8, 0), scanOpen("$'a\\'b$('", 0).subs);
    try std.testing.expectEqual(@as(u8, 1), scanOpen("$'a'$(", 0).subs);
    {
        const out = try renderLines(&sh, &.{"echo $'a\\'b$(' )"});
        defer std.testing.allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, red ++ ")") != null);
    }
    // A real unfinished group still carries across lines.
    const out = try renderLines(&sh, &.{ "echo $(", ")" });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, red ++ ")") == null);
}

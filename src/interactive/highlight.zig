//! Syntax highlighting for the interactive line editor.
//!
//! Highlighting runs over the lexer's word-mode tokens. Whitespace is not part
//! of any token, so the gaps between tokens are copied through verbatim, which
//! keeps the rendered line byte-identical to what the user typed.

const std = @import("std");
const lexer = @import("../lang/lexer.zig");
const shellmod = @import("../shell/shell.zig");
const builtins = @import("../exec/builtin.zig");
const autoload = @import("../shell/autoload.zig");
const proc = @import("../base/proc.zig");
const sys = @import("../base/sys.zig");
const theme_mod = @import("../shell/theme.zig");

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
    /// What the words of earlier lines left open.
    open: Open = .{},
};

/// The quotes and expansions a word has open, outermost first: `'`, `"`,
/// `c` for `$'`, a backtick, `(` for `$(`, `{` for `${`, and `g` for a plain
/// `(` between the lines of an open `$(`.
const Open = struct {
    items: [32]u8 = undefined,
    len: u8 = 0,
    /// Nested past `items`: no bracket can be called stray any more.
    lost: bool = false,

    fn push(self: *Open, kind: u8) void {
        if (self.len == self.items.len) {
            self.lost = true;
            return;
        }
        self.items[self.len] = kind;
        self.len += 1;
    }

    fn top(self: *const Open) u8 {
        return if (self.len == 0) 0 else self.items[self.len - 1];
    }

    /// How many `$(` are open. The lexer counts each as a group, so that it
    /// ends a word at the `)` closing one.
    fn subs(self: *const Open) u16 {
        return @intCast(std.mem.count(u8, self.items[0..self.len], "("));
    }

    /// True when the text here belongs to a string or `${...}`, not to code.
    fn inText(self: *const Open) bool {
        return switch (self.top()) {
            0, '(', 'g' => false,
            else => true,
        };
    }
};

/// `renderBudget` for line N of a frame: `carry` holds the delimiters left
/// open by lines 0..N-1 and is updated with this line's.
pub fn renderCarry(out: *std.Io.Writer, sh: *Shell, src: []const u8, checks_left: *u8, carry: *Carry) !void {
    if (!colorEnabled(sh)) return out.writeAll(src);

    var w: Walk = .{
        .out = out,
        .ctx = .{ .sh = sh, .theme = &sh.config.theme, .checks_left = checks_left },
        .src = src,
        .lx = lexer.Lexer.init(src),
        .open = carry.open,
        .case_depth = carry.case_depth,
        .pattern_pos = carry.pattern_pos,
    };
    w.lx.depth = carry.depth;
    w.lx.group_depth = carry.group_depth;
    w.lx.case_pattern = carry.case_pattern;
    defer w.saveTo(carry);

    if (w.open.inText()) {
        // The line starts inside a string: that part is text, so its brackets
        // neither open nor close anything.
        try w.resume_();
        w.expect_command = false;
    }
    while (try w.step()) {}
    if (w.prev_end < src.len) try writeGap(out, &w.ctx, src[w.prev_end..]);
}

/// What a lone `/` means here: the root directory, or a division in a wsh
/// expression. `if` and `while` take either an expression or a command, so
/// there it divides only when an operand follows: not in `if test -d /;`.
const Slash = enum { path, divides, divides_before_operand };

/// The state of colouring one line, between tokens.
const Walk = struct {
    out: *std.Io.Writer,
    ctx: Ctx,
    src: []const u8,
    lx: lexer.Lexer,
    open: Open,
    /// `case` blocks whose `)` pattern terminators are not unmatched.
    case_depth: u8,
    pattern_pos: bool,
    prev_end: usize = 0,
    expect_command: bool = true,
    expect_filename: bool = false,
    /// Counts down the words of `for NAME in`, `case WORD in`.
    in_countdown: u8 = 0,
    /// The pending countdown belongs to a `case`, so its `in` opens patterns.
    countdown_is_case: bool = false,
    slash: Slash = .path,

    fn saveTo(self: *Walk, carry: *Carry) void {
        carry.depth = self.lx.depth;
        carry.group_depth = self.lx.group_depth;
        carry.case_pattern = self.lx.case_pattern;
        carry.case_depth = self.case_depth;
        // A backtick command is not followed across lines.
        for (self.open.items[0..self.open.len], 0..) |kind, n| {
            if (kind == '`') {
                self.open.len = @intCast(n);
                break;
            }
        }
        carry.open = self.open;
        carry.pattern_pos = self.pattern_pos;
    }

    /// Writes the unfinished word an earlier line or a closed `$(...)` left,
    /// and moves past it.
    fn resume_(self: *Walk) !void {
        try resumeWord(self.out, &self.ctx, &self.lx, &self.open);
        self.prev_end = self.lx.pos;
    }

    /// Colours the next token. False at the end of the line.
    fn step(self: *Walk) !bool {
        const out = self.out;
        // A `)` is unmatched only when the lexer holds no open group for it.
        const stray_paren = self.lx.group_depth == 0 and !self.lx.case_pattern and self.case_depth == 0 and self.open.len == 0 and !self.open.lost;
        // In a pattern list the lexer must end a word at `)`, as it does for
        // the parser.
        self.lx.case_pattern = self.pattern_pos;
        const tok = self.lx.next();
        if (tok.tag == .eof) return false;

        // Copy the whitespace and comments the lexer skipped.
        if (tok.start > self.prev_end) try writeGap(out, &self.ctx, self.src[self.prev_end..tok.start]);
        self.prev_end = @min(tok.start + tok.text.len, self.src.len);

        switch (tok.tag) {
            .word => try self.word(tok.text),
            .out, .out_append, .in => {
                try paint(out, self.ctx.op(), tok.text);
                self.expect_filename = true;
            },
            .dsemi, .semi_amp, .dsemi_amp => {
                try self.separator(tok.text);
                if (self.case_depth > 0) self.pattern_pos = true;
            },
            .pipe => {
                try paint(out, self.ctx.op(), tok.text);
                // `a|b)` keeps matching patterns.
                if (!self.pattern_pos) self.expect_command = true;
                self.in_countdown = 0;
            },
            .pipepipe, .semi, .amp, .ampamp, .lbrace, .rbrace => try self.separator(tok.text),
            .lparen => {
                if (self.open.len > 0) self.open.push('g');
                try out.writeAll(tok.text);
            },
            .rparen => try self.rparen(tok.text, stray_paren),
            .newline => {
                try out.writeAll("\n");
                self.expect_command = true;
                self.in_countdown = 0;
            },
            .invalid => try paint(out, self.ctx.err(), tok.text),
            else => try out.writeAll(tok.text),
        }
        return true;
    }

    /// An operator after which a command starts.
    fn separator(self: *Walk, text: []const u8) !void {
        try paint(self.out, self.ctx.op(), text);
        self.expect_command = true;
        self.in_countdown = 0;
    }

    fn rparen(self: *Walk, text: []const u8, stray_paren: bool) !void {
        if (self.pattern_pos) {
            // The `)` ends the pattern list; a command follows it.
            if (self.open.top() == 'g') self.open.len -= 1;
            self.pattern_pos = false;
            self.expect_command = true;
            try self.out.writeAll(text);
        } else if (self.open.top() == 'g') {
            self.open.len -= 1;
            try self.out.writeAll(text);
        } else if (self.open.top() == '(') {
            // Back in the word that held the `$(`.
            self.open.len -= 1;
            try self.out.writeAll(text);
            try self.resume_();
            self.expect_command = false;
        } else if (stray_paren) {
            try paint(self.out, self.ctx.err(), text);
        } else {
            try self.out.writeAll(text);
        }
    }

    fn word(self: *Walk, text: []const u8) !void {
        const out = self.out;
        const before = self.open.subs();
        _ = scanOpen(text, 0, &self.open, self.open.len, .end);
        self.lx.group_depth +|= self.open.subs() - before;
        if (self.expect_filename) {
            try paint(out, yellow, text);
            self.expect_filename = false;
        } else if (self.pattern_pos and !std.mem.eql(u8, text, "esac")) {
            // A pattern is a word to match, never a command to look up.
            try out.writeAll(text);
        } else if (self.expect_command) {
            try self.commandWord(text);
        } else if (self.in_countdown == 1 and std.mem.eql(u8, text, "in")) {
            try paint(out, keyword, text);
            self.in_countdown = 0;
            if (self.countdown_is_case) self.pattern_pos = true;
        } else {
            const divides = std.mem.eql(u8, text, "/") and switch (self.slash) {
                .path => false,
                .divides => true,
                .divides_before_operand => operandFollows(self.src[self.prev_end..]),
            };
            try writeArgument(out, &self.ctx, text, !divides);
            if (self.in_countdown > 0) self.in_countdown -= 1;
        }
    }

    /// A word where a command may start: a keyword, a stray `}` or a command name.
    fn commandWord(self: *Walk, text: []const u8) !void {
        if (keywordKind(text)) |kind| {
            const is_esac = std.mem.eql(u8, text, "esac");
            if (std.mem.eql(u8, text, "case")) self.case_depth +|= 1;
            if (is_esac and self.case_depth > 0) self.case_depth -= 1;
            if (is_esac) self.pattern_pos = false;
            self.countdown_is_case = std.mem.eql(u8, text, "case");
            try paint(self.out, keyword, text);
            self.expect_command = kind == .command;
            self.slash = if (std.mem.eql(u8, text, "let") or std.mem.eql(u8, text, "return"))
                .divides
            else if (kind == .argument)
                .divides_before_operand
            else
                .path;
            self.in_countdown = if (kind == .name_then_in) 2 else 0;
            return;
        }
        if (std.mem.eql(u8, text, "}") and self.lx.depth == 0) return paint(self.out, self.ctx.err(), text);
        try writeCommandWord(self.out, &self.ctx, text);
        self.expect_command = false;
        self.slash = .path;
    }
};

/// Writes the rest of a word that an earlier line, or a `$(...)` that just
/// closed, left unfinished at `lx.pos`, and moves the lexer past it. Without
/// this the lexer would take a `}` right after a closing quote for a token.
fn resumeWord(out: *std.Io.Writer, ctx: *Ctx, lx: *lexer.Lexer, open: *Open) !void {
    const before = open.subs();
    defer lx.group_depth = (lx.group_depth +| open.subs()) -| before;
    // What encloses the word itself: everything below the string it is in.
    var base: usize = open.len;
    while (base > 0 and open.items[base - 1] != '(' and open.items[base - 1] != 'g') base -= 1;

    var at = lx.pos;
    if (open.len > base) {
        const end = scanOpen(lx.src, at, open, base, .closed);
        if (end > at) try paint(out, ctx.theme.quote.orElse(yellow), lx.src[at..end]);
        at = end;
    }
    if (open.len == base) {
        const end = scanOpen(lx.src, at, open, base, .word);
        if (end > at) try writeArgument(out, ctx, lx.src[at..end], false);
        at = end;
    }
    lx.pos = at;
}

/// Follows quotes and expansions in `text` from `from`, nesting them as the
/// lexer does, and leaves in `open` what is still open. Entries below `base`
/// belong to the text around and are not touched. Returns where it stopped:
/// the end, the point where `base` is reached again (`.closed`), or the end
/// of the word (`.word`).
fn scanOpen(text: []const u8, from: usize, open: *Open, base: usize, until: enum { end, closed, word }) usize {
    var i = from;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        const next = if (i + 1 < text.len) text[i + 1] else 0;
        const kind: u8 = if (open.len > base) open.top() else 0;
        const expansion = c == '$' and (next == '(' or next == '{');
        switch (kind) {
            '\'' => if (c == '\'') {
                open.len -= 1;
            },
            '"', 'c', '`' => {
                const close: u8 = if (kind == 'c') '\'' else kind;
                if (c == '\\') {
                    i += 1;
                } else if (c == close) {
                    open.len -= 1;
                } else if (kind == '"' and expansion) {
                    open.push(next);
                    i += 1;
                }
            },
            else => {
                // In `"${x:-it's}"` the apostrophe is a plain character.
                const literal = kind == '{' and open.len >= 2 and open.items[open.len - 2] == '"';
                if (c == '\\') {
                    i += 1;
                } else if (c == '$' and next == '\'' and !literal) {
                    open.push('c');
                    i += 1;
                } else if (c == '"' or (c == '\'' and !literal)) {
                    open.push(c);
                } else if (kind == 0) {
                    if (c == '`') {
                        open.push(c);
                    } else if (expansion or ((c == '<' or c == '>') and next == '(')) {
                        open.push(next);
                        i += 1;
                    } else if (until == .word and std.mem.indexOfScalar(u8, " \t\r\n|&;<>()", c) != null) {
                        return i;
                    }
                } else if (c == kind) {
                    open.push(c);
                } else if (c == @as(u8, if (kind == '(') ')' else '}')) {
                    open.len -= 1;
                }
            },
        }
        if (until == .closed and open.len <= base) return i + 1;
    }
    return @min(i, text.len);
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
        var buf: [@import("../base/os.zig").linux.PATH_MAX]u8 = undefined;
        if (name.len + 1 > buf.len) return false;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;
        const fs = @import("../base/fs.zig");
        return fs.isExecutable(buf[0..name.len :0]);
    }

    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const resolved = @import("../exec/node.zig").resolve(sh, arena_state.allocator(), name) catch return false;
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
    var buf: [@import("../base/os.zig").linux.PATH_MAX]u8 = undefined;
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
    return @import("../base/fs.zig").exists(buf[0..n :0]);
}

/// Whether an operand comes next, and not the end of the condition.
fn operandFollows(rest: []const u8) bool {
    const next = std.mem.trimStart(u8, rest, " \t");
    return next.len > 0 and std.mem.indexOfScalar(u8, ";{}&|)<>\n", next[0]) == null;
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

const testShell = @import("../testing.zig").shell;

test "highlighting preserves the source text" {
    var sh = try testShell();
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
    var sh = try testShell();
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
    var sh = try testShell();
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

test "a lone slash divides in an expression and names the root elsewhere" {
    var sh = try testShell();
    defer sh.deinit();

    for ([_][]const u8{ "let half = 12 / 2", "if x / 2 > 1 { print x }" }) |src| {
        const divides = try renderToString(&sh, src);
        defer std.testing.allocator.free(divides);
        try std.testing.expect(std.mem.indexOf(u8, divides, "\x1b[4m/") == null);
    }
    for ([_][]const u8{ "ls /", "let x = 1; ls /", "if true { ls / }", "if test -d /; then", "while ls / { break }" }) |src| {
        const root = try renderToString(&sh, src);
        defer std.testing.allocator.free(root);
        try std.testing.expect(std.mem.indexOf(u8, root, "\x1b[4m/" ++ reset) != null);
    }
}

test "unterminated quotes and stray brackets use the error colour" {
    var sh = try testShell();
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
    var sh = try testShell();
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
    var sh = try testShell();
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
    var sh = try testShell();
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
    var sh = try testShell();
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
    var sh = try testShell();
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
    var sh = try testShell();
    defer sh.deinit();
    const out = try renderLines(&sh, &.{ "(", "echo hi", ")" });
    defer std.testing.allocator.free(out);
    try std.testing.expect(std.mem.indexOf(u8, out, red) == null);
}

test "the path-check budget is shared by the lines of one frame" {
    var sh = try testShell();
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

fn openSubs(word: []const u8) usize {
    var open: Open = .{};
    _ = scanOpen(word, 0, &open, 0, .end);
    return std.mem.count(u8, open.items[0..open.len], "(");
}

/// Renders `lines` and says whether the last one has a bracket marked stray.
fn lastIsStray(sh: *Shell, lines: []const []const u8) !bool {
    const out = try renderLines(sh, lines);
    defer std.testing.allocator.free(out);
    const body = std.mem.trimEnd(u8, out, "\n");
    const last = body[if (std.mem.lastIndexOfScalar(u8, body, '\n')) |n| n + 1 else 0..];
    return std.mem.indexOf(u8, last, red ++ ")") != null or std.mem.indexOf(u8, last, red ++ "}") != null;
}

test "a word carried across lines keeps its nesting" {
    var sh = try testShell();
    defer sh.deinit();
    // A quote that belongs to an inner command is not left open.
    for ([_][]const u8{ "echo \"$(echo '\"')\"", "echo \"${x:-it's}\"", "echo $(echo \"a\" 'b')" }) |line| {
        const out = try renderLines(&sh, &.{ line, "echo hi" });
        defer std.testing.allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, "\n" ++ yellow) == null);
    }
    // The `}` right after a closing quote is part of the argument.
    try std.testing.expect(!try lastIsStray(&sh, &.{ "if true {", "echo 'a", "'}", "}" }));
    try std.testing.expect(!try lastIsStray(&sh, &.{ "if true {", "echo $(", "pwd)}", "}" }));
    // The `)` closes the `$(`, and the quote after it closes the string.
    try std.testing.expect(!try lastIsStray(&sh, &.{ "echo \"$(", "echo hi)\"" }));
    try std.testing.expect(try lastIsStray(&sh, &.{ "echo \"$(", "echo hi)\"", ")" }));
    try std.testing.expect(!try lastIsStray(&sh, &.{ "echo \"$(", "echo hi", ") (\"", "echo a" }));
    // A subshell or a `case` pattern inside an open `$(` leaves it open.
    try std.testing.expect(!try lastIsStray(&sh, &.{ "echo $(", "(echo a)", ")" }));
    try std.testing.expect(!try lastIsStray(&sh, &.{ "(echo $(", "echo a)", ")" }));
    try std.testing.expect(try lastIsStray(&sh, &.{ "(echo $(", "echo a)", ")", ")" }));
    try std.testing.expect(try lastIsStray(&sh, &.{ "echo $(", "(echo a)", ")", ")" }));
    try std.testing.expect(!try lastIsStray(&sh, &.{ "echo $(", "case x in", "a) echo;;", "(b) echo;;", "esac", ")" }));
    // Nesting past the limit never invents a stray bracket.
    try std.testing.expect(!try lastIsStray(&sh, &.{ "echo " ++ "\"$(" ** 20, ")" }));
}

test "brackets inside a string that spans lines are text" {
    var sh = try testShell();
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
    var sh = try testShell();
    defer sh.deinit();
    // The stray `)` after a quoted `$(` is flagged again.
    const cases = [_][]const u8{ "echo '$(' )", "echo \\$( )" };
    for (cases) |line| {
        const out = try renderLines(&sh, &.{line});
        defer std.testing.allocator.free(out);
        try std.testing.expect(std.mem.indexOf(u8, out, red ++ ")") != null);
    }
    try std.testing.expectEqual(@as(usize, 0), openSubs("'$('"));
    try std.testing.expectEqual(@as(usize, 0), openSubs("\\$("));
    try std.testing.expectEqual(@as(usize, 1), openSubs("\"$(\""));
    try std.testing.expectEqual(@as(usize, 1), openSubs("x$("));
    // `$'...'` honours `\'`, so the `$(` stays inside the string.
    try std.testing.expectEqual(@as(usize, 0), openSubs("$'a\\'b$('"));
    try std.testing.expectEqual(@as(usize, 1), openSubs("$'a'$("));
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

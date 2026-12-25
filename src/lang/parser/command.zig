//! Pipelines and simple commands.

const std = @import("std");
const lexer = @import("../lexer.zig");
const ast = @import("../ast.zig");
const compound_assign = @import("../../base/compound.zig");
const parser = @import("../parser.zig");
const words_mod = @import("words.zig");
const heredoc = @import("heredoc.zig");

const Error = parser.Error;
const Parser = parser.Parser;
const list_terminators = words_mod.list_terminators;
const oneOf = words_mod.oneOf;
const lineOf = words_mod.lineOf;
const compound_keywords = words_mod.compound_keywords;
const isIdentifier = words_mod.isIdentifier;
const isKeyword = words_mod.isKeyword;
const RedirectFd = words_mod.RedirectFd;
const redirectFdWord = words_mod.redirectFdWord;
const parseAssignment = words_mod.parseAssignment;
const isDeclaration = words_mod.isDeclaration;
const parseHereDocDelimiter = heredoc.parseHereDocDelimiter;

pub fn parsePipeline(self: *Parser) Error!ast.Pipeline {
    self.setMode(.word);
    const line = lineOf(self.tok);
    var time: ast.TimeMode = .none;
    var negate = false;
    // `time` and `!` may come in either order, as in Bash (`! time cmd`,
    // `time ! cmd`). A leading standalone `!` negates the whole pipeline
    // and `! !` cancels; a repeated `time` still reports once.
    while (true) {
        if (isKeyword(self.tok, "time")) {
            self.advance();
            if (time == .none) time = .default;
            if (isKeyword(self.tok, "-p")) {
                time = .posix;
                self.advance();
            }
            if (isKeyword(self.tok, "--")) self.advance();
        } else if (isKeyword(self.tok, "!")) {
            negate = !negate;
            self.advance();
        } else break;
    }
    // A timed pipeline with no command reports on nothing, like bash,
    // whatever prefixes came last (`time`, `! time !`).
    if (time != .none and self.atPipelineEnd()) return .{ .commands = &.{}, .line = line, .time = time, .negate = negate };
    var cmds: std.ArrayList(ast.Command) = .empty;
    try cmds.append(self.arena, try self.parseCommand());
    while (self.tok.tag == .pipe or self.tok.tag == .pipe_amp) {
        self.advance();
        while (self.tok.tag == .newline) self.advance();
        try cmds.append(self.arena, try self.parseCommand());
    }
    var background = false;
    if (self.tok.tag == .amp) {
        background = true;
        self.advance();
    }
    return .{
        .commands = try cmds.toOwnedSlice(self.arena),
        .background = background,
        .negate = negate,
        .line = line,
        .time = time,
    };
}

pub fn atPipelineEnd(self: *const Parser) bool {
    return switch (self.tok.tag) {
        .newline, .semi, .amp, .ampamp, .pipepipe => true,
        else => self.atListEnd(),
    };
}

/// The descriptor written directly before a redirect operator (`10>`,
/// `{fd}>`). Removes that word from `words`; after a group, subshell or
/// compound command it was never added there.
pub fn takeRedirectFd(self: *Parser, last_word: ?lexer.Token, words: *std.ArrayList(ast.Word)) ?RedirectFd {
    const word = last_word orelse return null;
    if (word.start + word.text.len != self.tok.start) return null;
    const spec = redirectFdWord(word.text) orelse return null;
    if (words.items.len > 0 and words.items[words.items.len - 1].ptr == word.text.ptr) {
        words.items.len -= 1;
    }
    return spec;
}

/// What `parseCommand` has collected so far, in the order the pieces were seen.
const Parts = struct {
    words: std.ArrayList(ast.Word) = .empty,
    redirects: std.ArrayList(ast.Redirect) = .empty,
    assigns: std.ArrayList(ast.PrefixAssign) = .empty,
    last_word: ?lexer.Token = null,
    subshell: ?[]ast.Stmt = null,
    group: ?[]ast.Stmt = null,
    compound: ?*ast.Compound = null,

    fn afterBody(p: *const Parts) bool {
        return p.subshell != null or p.group != null or p.compound != null;
    }

    /// True once anything has been parsed that a group or subshell cannot follow.
    fn started(p: *const Parts) bool {
        return p.afterBody() or p.words.items.len != 0 or
            p.redirects.items.len != 0 or p.assigns.items.len != 0;
    }
};

/// `coproc [NAME]` before a command; the name when it is one, else null.
fn parseCoproc(self: *Parser) ?[]const u8 {
    const before = self.save();
    self.advance();
    self.setMode(.word);
    var coproc_name: []const u8 = "COPROC";
    // `coproc NAME compound` names the coprocess; otherwise the word
    // after `coproc` already starts the command.
    if (self.tok.tag == .word and isIdentifier(self.tok.text) and !oneOf(self.tok.text, &list_terminators)) {
        const after_keyword = self.save();
        const word = self.tok.text;
        self.advance();
        self.setMode(.word);
        const compound_follows = self.tok.tag == .lbrace or self.tok.tag == .lparen or
            (self.tok.tag == .word and oneOf(self.tok.text, &compound_keywords));
        if (compound_follows) coproc_name = word else self.restore(after_keyword);
    }
    // A bare `coproc` is an ordinary command word.
    if (self.atPipelineEnd()) {
        self.restore(before);
        return null;
    }
    return coproc_name;
}

pub fn parseCommand(self: *Parser) Error!ast.Command {
    self.setMode(.word);
    if (self.tok.tag == .word and oneOf(self.tok.text, &list_terminators)) return self.fail("unexpected keyword");
    const coproc = if (isKeyword(self.tok, "coproc")) parseCoproc(self) else null;
    var p = Parts{};
    p.compound = switch (self.tok.tag) {
        .word => try self.parseCompound(),
        .lparen => try self.parseArithCommand(),
        else => null,
    };

    while (true) {
        const stop = switch (self.tok.tag) {
            .word => try parseCommandWord(self, &p),
            .lparen => try parseSubshell(self, &p),
            .lbrace => try parseGroup(self, &p),
            .out, .out_append, .in, .out_clobber, .in_out => try parseRedirect(self, &p),
            .out_both, .out_both_append => try parseBothRedirect(self, &p),
            .here_doc, .here_doc_strip => try parseHereDoc(self, &p),
            .here_string => try parseHereString(self, &p),
            else => true,
        };
        if (stop) break;
    }

    if (p.afterBody() and p.last_word != null) {
        return self.fail("expected a redirect after the descriptor");
    }
    if (!p.started()) return self.fail("expected a command");
    // `a |& b` is `a 2>&1 | b`.
    if (self.tok.tag == .pipe_amp) try p.redirects.append(self.arena, .{ .kind = .err_dup, .target = "1", .fd = 2 });
    const command = ast.Command{
        .words = try p.words.toOwnedSlice(self.arena),
        .redirects = try p.redirects.toOwnedSlice(self.arena),
        .subshell = p.subshell,
        .group = p.group,
        .assigns = try p.assigns.toOwnedSlice(self.arena),
        .compound = p.compound,
        .coproc = coproc,
    };
    for (command.redirects) |*redirect| {
        if (redirect.kind == .here_doc) try self.pending_heredocs.append(self.arena, redirect);
    }
    return command;
}

/// A word in a command: an assignment before the command word, an argument,
/// or after a group, subshell or compound command only a redirect's
/// descriptor number. Returns true when a reserved word ends the command.
fn parseCommandWord(self: *Parser, p: *Parts) Error!bool {
    if (p.afterBody()) {
        // A reserved word ends the command: `if (cmd) then`.
        if (oneOf(self.tok.text, &list_terminators)) return true;
        // After a group, subshell or compound command the only
        // other word that may appear is a redirect's explicit
        // descriptor number, as in `{ ...; } 2>file`.
        if (p.last_word == null and redirectFdWord(self.tok.text) != null) {
            p.last_word = self.tok;
            self.advance();
            return false;
        }
        if (p.subshell != null) return self.fail("unexpected word after a subshell");
        if (p.compound != null) return self.fail("unexpected word after a compound command");
        return self.fail("unexpected word after a command group");
    }
    // `NAME=value` words before the command word form the
    // command's temporary environment.
    if (p.words.items.len == 0 and p.redirects.items.len == 0) {
        if (try self.assignmentWord()) |assignment| {
            try p.assigns.append(self.arena, assignment);
            self.advance();
            p.last_word = null;
            return false;
        }
    }
    p.last_word = self.tok;
    try p.words.append(self.arena, try self.declarationWord(p.words.items));
    self.advance();
    return false;
}

fn parseSubshell(self: *Parser, p: *Parts) Error!bool {
    if (p.started()) return self.fail("a subshell must start a command");
    self.advance();
    var stmts: std.ArrayList(ast.Stmt) = .empty;
    try self.parseStmtList(&stmts);
    if (self.tok.tag != .rparen) return self.fail("expected ')' to close the subshell");
    self.advance();
    p.subshell = try stmts.toOwnedSlice(self.arena);
    return false;
}

/// A `{ ...; }` group. Returns true when the `{` instead opens the body of a
/// native condition.
fn parseGroup(self: *Parser, p: *Parts) Error!bool {
    // In a native condition, `{` after a command opens the body.
    if (p.started() and self.cond_brace) return true;
    if (p.started()) return self.fail("a command group must start a command");
    self.advance();
    self.setMode(.word);
    var stmts: std.ArrayList(ast.Stmt) = .empty;
    try self.parseStmtList(&stmts);
    if (self.tok.tag != .rbrace) return self.fail("expected '}' to close the command group");
    self.advance();
    p.group = try stmts.toOwnedSlice(self.arena);
    p.last_word = null;
    return false;
}

/// `>`, `>>`, `>|`, `<` and `<>`, with an optional descriptor before them and
/// `&` after them for a duplication.
fn parseRedirect(self: *Parser, p: *Parts) Error!bool {
    const base: ast.RedirectKind = switch (self.tok.tag) {
        .out => .out,
        .out_append => .out_append,
        .out_clobber => .clobber,
        .in_out => .read_write,
        else => .in,
    };
    const spec = self.takeRedirectFd(p.last_word, &p.words);
    if (p.afterBody() and p.last_word != null and spec == null) {
        return self.fail("expected a redirect after the descriptor");
    }
    const fd_var: []const u8 = if (spec) |s| s.name else "";
    const explicit: ?i32 = if (spec) |s| (if (s.name.len == 0) s.fd else null) else null;
    p.last_word = null;
    self.advance();
    if (self.tok.tag == .amp and (base == .out or base == .in)) {
        // The target (`2`, `-`, `3-`, `$fd`) is checked once it
        // has been expanded.
        self.advance();
        if (self.tok.tag != .word) return self.fail("expected a file descriptor after '&'");
        const target_fd = explicit orelse base.fd();
        const kind: ast.RedirectKind = switch (target_fd) {
            0 => .in_dup,
            2 => .err_dup,
            else => .out_dup,
        };
        try p.redirects.append(self.arena, .{
            .kind = kind,
            .target = self.tok.text,
            .fd = explicit orelse kind.fd(),
            .fd_var = fd_var,
        });
        self.advance();
        return false;
    }
    if (self.tok.tag != .word) {
        return self.fail(if (base == .in) "expected a file name after '<'" else "expected a file name after the redirect");
    }
    const kind: ast.RedirectKind = if (explicit) |n| switch (n) {
        2 => switch (base) {
            .out => .err_out,
            .out_append => .err_append,
            else => base,
        },
        else => base,
    } else base;
    try p.redirects.append(self.arena, .{ .kind = kind, .target = self.tok.text, .fd = explicit orelse -1, .fd_var = fd_var });
    self.advance();
    p.last_word = null;
    return false;
}

/// `&>file` and `&>>file`.
fn parseBothRedirect(self: *Parser, p: *Parts) Error!bool {
    if (p.afterBody() and p.last_word != null) return self.fail("expected a redirect after the descriptor");
    const append = self.tok.tag == .out_both_append;
    self.advance();
    if (self.tok.tag != .word) return self.fail("expected a file name after '&>'");
    try p.redirects.append(self.arena, .{
        .kind = if (append) .out_append else .out,
        .target = self.tok.text,
        .both = true,
    });
    // `&>file` is exactly `>file 2>&1`.
    try p.redirects.append(self.arena, .{ .kind = .err_dup, .target = "1", .implied = true });
    self.advance();
    p.last_word = null;
    return false;
}

fn parseHereDoc(self: *Parser, p: *Parts) Error!bool {
    const strip = self.tok.tag == .here_doc_strip;
    const taken = self.takeRedirectFd(p.last_word, &p.words);
    if (p.afterBody() and p.last_word != null and taken == null) return self.fail("expected a redirect after the descriptor");
    const spec = taken orelse RedirectFd{};
    self.advance();
    if (self.tok.tag != .word) return self.fail("expected a delimiter after '<<'");
    const delimiter = parseHereDocDelimiter(self.arena, self.tok.text) catch return self.fail("invalid here-document delimiter");
    try p.redirects.append(self.arena, .{
        .kind = .here_doc,
        .target = delimiter.text,
        .expand_body = delimiter.expand,
        .strip_tabs = strip,
        .fd = spec.fd,
        .fd_var = spec.name,
    });
    self.advance();
    p.last_word = null;
    return false;
}

fn parseHereString(self: *Parser, p: *Parts) Error!bool {
    const taken = self.takeRedirectFd(p.last_word, &p.words);
    if (p.afterBody() and p.last_word != null and taken == null) return self.fail("expected a redirect after the descriptor");
    const spec = taken orelse RedirectFd{};
    self.advance();
    if (self.tok.tag != .word) return self.fail("expected a word after '<<<'");
    try p.redirects.append(self.arena, .{ .kind = .here_string, .target = self.tok.text, .fd = spec.fd, .fd_var = spec.name });
    self.advance();
    p.last_word = null;
    return false;
}

/// A `NAME=value` word before the command word, including the array forms
/// `NAME[i]=v`, `NAME+=v` and `NAME=(...)`. A list may span lines, so the
/// lexer is moved past its closing parenthesis.
pub fn assignmentWord(self: *Parser) Error!?ast.PrefixAssign {
    var assignment = parseAssignment(self.tok.text) orelse return null;
    if (assignment.value.len == 0 or assignment.value[0] != '(') return assignment;
    if (assignment.index != null) return self.fail("an array element cannot be assigned a list");
    const open = self.tok.start + (@intFromPtr(assignment.value.ptr) - @intFromPtr(self.tok.text.ptr));
    const close = try self.skipCompound(open);
    assignment.value = self.lex.src[open + 1 .. close];
    assignment.compound = true;
    return assignment;
}

/// The current word, extended to the whole `NAME=(...)` list when it is an
/// argument of `declare`, `typeset` or `local`.
pub fn declarationWord(self: *Parser, words: []const ast.Word) Error!ast.Word {
    if (words.len == 0 or !isDeclaration(words[0])) return self.tok.text;
    const offset = compound_assign.openParen(self.tok.text) orelse return self.tok.text;
    const close = try self.skipCompound(self.tok.start + offset);
    return self.lex.src[self.tok.start .. close + 1];
}

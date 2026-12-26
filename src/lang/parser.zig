//! Recursive-descent parser for wolysh.
//!
//! Statement dispatch is by leading keyword, which is what keeps commands and
//! language constructs from colliding:
//!
//!     let name = "dami"            language
//!     if name == "dami" { ... }    language
//!     for f in *.rs { ... }        language, but the `in` list is shell words
//!     cargo build --profile $mode  command
//!
//! Control flow is a compound command in either syntax: the native braces
//! (`if cond { }`) or POSIX (`if list; then ...; fi`, `case`, `until`, ...).
//! Reserved words are only recognised where a command may start.
//!
//! The parser drives the lexer's mode, so the same text lexes the way the
//! surrounding construct needs it to.

const std = @import("std");
const lexer = @import("lexer.zig");
const ast = @import("ast.zig");
const words_mod = @import("parser/words.zig");
const command_mod = @import("parser/command.zig");
const compound = @import("parser/compound.zig");
const cond = @import("parser/cond.zig");
const function = @import("parser/function.zig");
const heredoc = @import("parser/heredoc.zig");
const expr = @import("parser/expr.zig");

const keywords = words_mod.keywords;
const list_terminators = words_mod.list_terminators;
const eql = words_mod.eql;
const oneOf = words_mod.oneOf;
const lineOf = words_mod.lineOf;
const isKeyword = words_mod.isKeyword;
const isCaseTerminator = words_mod.isCaseTerminator;

pub const isIdentifier = words_mod.isIdentifier;

pub const Error = error{ SyntaxError, OutOfMemory } || std.mem.Allocator.Error;

/// Everything a speculative parse can change. Here-document redirects are
/// only ever appended, so restoring their count and the consumed mark undoes
/// any bodies read in between; they are read again, identically, later.
const Save = struct {
    lex: lexer.State,
    tok: lexer.Token,
    heredoc_len: usize,
    heredoc_next: usize,
    heredoc_failed: bool,
    prev_line: u32,
    err_msg: []const u8,
    err_tok: lexer.Token,
};

pub const Parser = struct {
    lex: lexer.Lexer,
    arena: std.mem.Allocator,
    tok: lexer.Token,
    /// Line on which the last token `advance` moved past ends.
    prev_line: u32 = 0,
    err_msg: []const u8 = "",
    err_tok: lexer.Token = .{ .tag = .eof, .text = "", .start = 0, .line = 0, .depth_before = 0, .group_depth_before = 0 },
    /// Here-document redirects in source order; bodies are read when the
    /// parser moves past the newline that ends their line.
    pending_heredocs: std.ArrayList(*ast.Redirect) = .empty,
    /// Index of the first redirect whose body has not been read yet.
    heredoc_next: usize = 0,
    heredoc_failed: bool = false,
    /// Set while reading a native `if`/`while`/`until` condition, where a
    /// standalone `{` after a command opens the body instead of a group.
    cond_brace: bool = false,
    /// Open statements, expressions and `else if` links, against `max_depth`:
    /// hostile input fails with a syntax error before it can overflow the stack.
    depth: u32 = 0,

    pub fn init(arena: std.mem.Allocator, src: []const u8) Parser {
        return initAt(arena, src, 1);
    }

    /// Starts line numbering at `line`, so a re-parsed function body reports
    /// the lines of its original definition.
    pub fn initAt(arena: std.mem.Allocator, src: []const u8, line: usize) Parser {
        var lex = lexer.Lexer.init(src);
        lex.line = line;
        const first = lex.next();
        return .{ .lex = lex, .arena = arena, .tok = first };
    }

    pub fn parseProgram(self: *Parser) Error!ast.Program {
        var tail: ast.Tail = .{};
        const stmts = try self.parseAll(&tail);
        return .{ .stmts = stmts, .tail = tail };
    }

    fn parseAll(self: *Parser, tail: ?*ast.Tail) Error![]ast.Stmt {
        var stmts: std.ArrayList(ast.Stmt) = .empty;
        if (tail) |t| try self.parseTopList(&stmts, t) else try self.parseStmtList(&stmts);
        if (self.heredoc_failed) return error.SyntaxError;
        if (self.tok.tag != .eof) {
            if (self.tok.tag == .word) return self.fail("unexpected keyword");
            if (isCaseTerminator(self.tok.tag)) return self.fail("unexpected case terminator outside 'case'");
            return self.fail("unexpected input after the end of the statement");
        }
        if (self.heredoc_next < self.pending_heredocs.items.len) {
            return self.fail("expected a newline before the here-document body");
        }
        switch (self.lex.unclosed) {
            0 => {},
            '"' => return self.fail("unexpected end of input looking for the closing '\"'"),
            '\'' => return self.fail("unexpected end of input looking for the closing \"'\""),
            else => return self.fail("unexpected end of input looking for the closing '`'"),
        }
        return stmts.toOwnedSlice(self.arena);
    }

    pub const max_depth = 400;

    pub fn enter(self: *Parser) Error!void {
        if (self.depth >= max_depth) return self.fail("nested too deeply");
        self.depth += 1;
    }

    /// Moves past a token of kind `tag`, or fails with `msg`.
    pub fn expect(self: *Parser, tag: lexer.Tag, msg: []const u8) Error!void {
        if (self.tok.tag != tag) return self.fail(msg);
        self.advance();
    }

    pub fn leave(self: *Parser) void {
        self.depth -= 1;
    }

    pub fn fail(self: *Parser, msg: []const u8) Error {
        if (self.err_msg.len == 0) {
            self.err_msg = msg;
            self.err_tok = self.tok;
        }
        return error.SyntaxError;
    }

    /// Human-readable description of the last syntax error.
    pub fn message(self: *const Parser, buf: []u8) []const u8 {
        const t = self.err_tok;
        const shown = if (t.tag == .eof) "end of input" else t.text;
        if (t.tag == .eof) {
            return std.fmt.bufPrint(buf, "{s}", .{self.err_msg}) catch self.err_msg;
        }
        return std.fmt.bufPrint(buf, "{s} (got '{s}' on line {d})", .{ self.err_msg, shown, t.line }) catch self.err_msg;
    }

    pub fn save(self: *const Parser) Save {
        return .{
            .lex = self.lex.save(),
            .tok = self.tok,
            .heredoc_len = self.pending_heredocs.items.len,
            .heredoc_next = self.heredoc_next,
            .heredoc_failed = self.heredoc_failed,
            .prev_line = self.prev_line,
            .err_msg = self.err_msg,
            .err_tok = self.err_tok,
        };
    }

    pub fn restore(self: *Parser, s: Save) void {
        self.lex.restore(s.lex);
        self.tok = s.tok;
        self.pending_heredocs.items.len = s.heredoc_len;
        self.heredoc_next = s.heredoc_next;
        self.heredoc_failed = s.heredoc_failed;
        self.prev_line = s.prev_line;
        self.err_msg = s.err_msg;
        self.err_tok = s.err_tok;
    }

    pub fn advance(self: *Parser) void {
        // Here-document bodies start on the line after their operator.
        if (self.tok.tag == .newline) self.readHereDocBodies();
        // A word's token already carries the line it ends on, even when it spans
        // lines (`a\<newline>b`, a quoted string); a newline token carries its
        // own line, and the reader is on the next one after it.
        self.prev_line = lineOf(self.tok) +| @as(u32, if (self.tok.tag == .newline) 1 else 0);
        self.tok = self.lex.next();
    }

    /// Re-lexes the current token in `m`. Used when the parser learns that the
    /// text it just read belongs to the other mode.
    pub fn setMode(self: *Parser, m: lexer.Mode) void {
        if (self.lex.mode == m) return;
        self.lex.mode = m;
        self.relex();
    }

    pub fn setCasePattern(self: *Parser, on: bool) void {
        if (self.lex.case_pattern == on) return;
        self.lex.case_pattern = on;
        self.relex();
    }

    fn relex(self: *Parser) void {
        // A newline lexes the same in every mode, and re-reading it would
        // lose track of here-document bodies already skipped after it.
        if (self.tok.tag == .newline) return;
        self.relexFrom(self.tok.start);
    }

    pub fn relexFrom(self: *Parser, pos: usize) void {
        self.lex.pos = pos;
        self.lex.line = self.tok.line;
        self.lex.depth = self.tok.depth_before;
        self.lex.group_depth = self.tok.group_depth_before;
        self.tok = self.lex.next();
    }

    pub fn skipSeparators(self: *Parser) void {
        while (self.tok.tag == .newline or self.tok.tag == .semi) self.advance();
    }

    pub fn skipNewlines(self: *Parser) void {
        while (self.tok.tag == .newline) self.advance();
    }

    /// True at a token that ends a statement list: end of input, a closing
    /// brace or paren, a `case` item terminator or a closing reserved word.
    pub fn atListEnd(self: *const Parser) bool {
        return switch (self.tok.tag) {
            .eof, .rbrace, .rparen, .dsemi, .semi_amp, .dsemi_amp => true,
            .word => oneOf(self.tok.text, &list_terminators),
            else => false,
        };
    }

    pub fn parseStmtList(self: *Parser, out: *std.ArrayList(ast.Stmt)) Error!void {
        // A nested list never ends at a native condition's `{`.
        const saved_cond_brace = self.cond_brace;
        self.cond_brace = false;
        defer self.cond_brace = saved_cond_brace;
        while (true) {
            self.setMode(.word);
            self.skipSeparators();
            if (self.atListEnd()) break;
            try out.append(self.arena, try self.parseStmt());
        }
    }

    /// `parseStmtList` for a whole text, also noting how its last statement
    /// sits in it (`ast.Tail`).
    fn parseTopList(self: *Parser, out: *std.ArrayList(ast.Stmt), tail: *ast.Tail) Error!void {
        var line_start = true;
        var after_amp = false;
        while (true) {
            self.setMode(.word);
            var newlines: usize = 0;
            var last_newline: usize = 0;
            while (self.tok.tag == .newline or self.tok.tag == .semi) {
                if (self.tok.tag == .newline) {
                    newlines += 1;
                    last_newline = self.tok.start;
                }
                self.advance();
            }
            if (newlines != 0) {
                line_start = true;
                after_amp = false;
            }
            if (self.atListEnd()) {
                // Bash reads the newline that ends the last line with it;
                // anything after that is more text, even a comment.
                tail.at_end = self.tok.tag == .eof and
                    (newlines == 0 or (newlines == 1 and last_newline + 1 == self.lex.src.len));
                break;
            }
            const stmt = try self.parseStmt();
            try out.append(self.arena, stmt);
            tail.* = .{ .starts_line = line_start, .after_amp = after_amp };
            line_start = false;
            after_amp = endsWithAmp(stmt);
        }
    }

    pub fn parseStmt(self: *Parser) Error!ast.Stmt {
        // Every nested construct (group, subshell, any clause, a function
        // body, a condition) reads its statements through here, so this is
        // the one place that counts a level of nesting.
        try self.enter();
        defer self.leave();
        if (self.tok.tag == .invalid) return self.fail("unexpected character");
        for (keywords) |kw| {
            if (isKeyword(self.tok, kw)) {
                if (eql(kw, "let")) {
                    if (try self.tryParseLet()) |stmt| return stmt;
                }
                if (eql(kw, "fn")) {
                    if (self.looksLikeFnDeclaration()) return self.parseFn();
                }
                if (eql(kw, "return")) return self.parseReturn();
                if (eql(kw, "alias")) return self.parseAlias();
                if (eql(kw, "break")) return self.parseLoopControl(true);
                if (eql(kw, "continue")) return self.parseLoopControl(false);
                if (eql(kw, "env")) {
                    if (try self.tryParseEnv()) |stmt| return stmt;
                }
            }
        }
        const start = self.tok.start;
        const definition = if (isKeyword(self.tok, "function"))
            try self.parseFunctionKeyword()
        else if (self.tok.tag == .word)
            try self.tryParsePosixFunction()
        else
            null;
        if (definition) |stmt| {
            // `_complete() { ...; } && complete -F _complete cmd`
            if (self.tok.tag != .ampamp and self.tok.tag != .pipepipe) return stmt;
            const commands = try self.arena.alloc(ast.Command, 1);
            commands[0] = .{ .words = &.{}, .redirects = &.{}, .compound = try self.newCompound(.{ .statement = stmt }, start) };
            return .{ .pipeline = try self.parseLinks(.{ .commands = commands, .line = stmt.fn_decl.line }) };
        }
        return .{ .pipeline = try self.parseChain() };
    }

    fn endsWithAmp(stmt: ast.Stmt) bool {
        const chain = switch (stmt) {
            .pipeline => |chain| chain,
            else => return false,
        };
        if (chain.links.len != 0) return chain.links[chain.links.len - 1].pipeline.background;
        return chain.background;
    }

    /// `break [n]` / `continue [n]`. The optional count must be a positive
    /// integer; anything else is a syntax error.
    pub fn parseLoopControl(self: *Parser, is_break: bool) Error!ast.Stmt {
        self.advance(); // `break` / `continue`
        var count: u32 = 1;
        if (self.tok.tag == .word) {
            const value = std.fmt.parseInt(u32, self.tok.text, 10) catch
                return self.fail(if (is_break) "break expects a positive number" else "continue expects a positive number");
            if (value == 0) return self.fail(if (is_break) "break expects a positive number" else "continue expects a positive number");
            count = value;
            self.advance();
        }
        return if (is_break) .{ .break_ = count } else .{ .continue_ = count };
    }

    // --- language constructs -------------------------------------------------

    /// `let NAME = expression` is the native binding. Anything else, such as
    /// Bash's `let x=1+2` or `let "i += 1"`, is the `let` builtin, so this
    /// backtracks to an ordinary command.
    fn tryParseLet(self: *Parser) Error!?ast.Stmt {
        const line = lineOf(self.tok);
        const saved = self.save();
        self.advance(); // `let`
        if (self.tok.tag != .word or !isIdentifier(self.tok.text)) {
            self.restore(saved);
            return null;
        }
        const name = self.tok.text;
        self.advance();
        if (!isKeyword(self.tok, "=")) {
            self.restore(saved);
            return null;
        }
        self.advance();
        self.setMode(.expr);
        const value = try self.parseExpr();
        return .{ .var_decl = .{ .name = name, .value = value, .line = line } };
    }

    /// `env` is also a real command, so this backtracks when what follows is
    /// not an `NAME = value` pair.
    fn tryParseEnv(self: *Parser) Error!?ast.Stmt {
        const line = lineOf(self.tok);
        const saved = self.save();
        self.advance(); // `env`
        self.setMode(.word);
        if (self.tok.tag != .word or !isIdentifier(self.tok.text)) {
            self.restore(saved);
            return null;
        }
        const name = self.tok.text;
        self.advance();
        const op: ast.EnvOp = if (isKeyword(self.tok, "="))
            .set
        else if (isKeyword(self.tok, "+="))
            .append
        else {
            self.restore(saved);
            return null;
        };
        self.advance();
        self.setMode(.expr);
        const value = try self.parseExpr();
        return .{ .env_assign = .{ .name = name, .op = op, .value = value, .line = line } };
    }

    // --- compound commands ----------------------------------------------------

    pub const parseCompound = compound.parseCompound;
    pub const parseArithCommand = compound.parseArithCommand;
    const DoubleParen = compound.DoubleParen;
    pub const doubleParen = compound.doubleParen;
    pub const skipPast = compound.skipPast;
    pub const parseArithFor = compound.parseArithFor;

    // --- [[ ]] ------------------------------------------------------------------

    pub const parseCondCommand = cond.parseCondCommand;
    pub const atCondEnd = cond.atCondEnd;
    pub const newCond = cond.newCond;
    pub const parseCondOr = cond.parseCondOr;
    pub const parseCondAnd = cond.parseCondAnd;
    pub const parseCondTerm = cond.parseCondTerm;
    pub const parseCondPrimary = cond.parseCondPrimary;
    pub const lone = cond.lone;
    pub const newCompound = compound.newCompound;
    pub const wrapCompound = compound.wrapCompound;
    pub const parseIfClause = compound.parseIfClause;
    pub const parseNativeElse = compound.parseNativeElse;
    pub const parseWhileClause = compound.parseWhileClause;
    pub const parseForClause = compound.parseForClause;
    pub const parseDoBody = compound.parseDoBody;
    pub const parsePosixBody = compound.parsePosixBody;
    pub const parseCaseClause = compound.parseCaseClause;
    pub const parseCondition = compound.parseCondition;
    pub const parseConditionList = compound.parseConditionList;
    pub const commandLike = compound.commandLike;

    // --- functions ------------------------------------------------------------

    const tryParsePosixFunction = function.tryParsePosixFunction;
    const parseFunctionKeyword = function.parseFunctionKeyword;
    pub const takeGluedParens = function.takeGluedParens;
    pub const parseFunctionBody = function.parseFunctionBody;
    const looksLikeFnDeclaration = function.looksLikeFnDeclaration;
    const parseFn = function.parseFn;

    pub fn parseReturn(self: *Parser) Error!ast.Stmt {
        self.advance(); // `return`
        self.setMode(.expr);
        switch (self.tok.tag) {
            .newline, .semi, .eof, .rbrace, .rparen, .amp, .ampamp, .pipe, .pipepipe, .dsemi, .semi_amp, .dsemi_amp => return .{ .return_ = null },
            else => return .{ .return_ = try self.parseExpr() },
        }
    }

    fn parseAlias(self: *Parser) Error!ast.Stmt {
        // `alias` is also a real command (`alias ll` prints one), so fall back
        // to a plain pipeline unless a `NAME = value` definition follows.
        const saved = self.save();
        self.advance(); // `alias`
        if (self.tok.tag != .word or !isIdentifier(self.tok.text)) {
            self.restore(saved);
            return .{ .pipeline = try self.parseChain() };
        }
        const name = self.tok.text;
        self.advance();
        if (!isKeyword(self.tok, "=")) {
            self.restore(saved);
            return .{ .pipeline = try self.parseChain() };
        }
        self.advance();
        const value = std.mem.trim(u8, self.restOfLine(), " \t\r");
        if (value.len == 0) return self.fail("expected a value after '='");
        return .{ .alias = .{ .name = name, .value = value } };
    }

    /// Consumes the remainder of the current line as raw text, which is what an
    /// alias body needs (`alias ll = ls -la`).
    fn restOfLine(self: *Parser) []const u8 {
        const src = self.lex.src;
        var i = if (self.tok.tag == .eof) src.len else self.tok.start;
        const from = i;
        while (i < src.len and src[i] != '\n') {
            const c = src[i];
            if (c == '\\' and i + 1 < src.len) {
                i += 2;
                continue;
            }
            if (c == '\'' or c == '"') {
                const q = c;
                i += 1;
                while (i < src.len and src[i] != q) {
                    if (src[i] == '\\' and q == '"' and i + 1 < src.len) i += 1;
                    i += 1;
                }
                if (i < src.len) i += 1;
                continue;
            }
            i += 1;
        }
        self.lex.pos = i;
        self.lex.mode = .word;
        self.tok = self.lex.next();
        return src[from..i];
    }

    pub fn parseBlock(self: *Parser) Error!*ast.Block {
        try self.expect(.lbrace, "expected '{' to open a block");
        self.setMode(.word);
        var stmts: std.ArrayList(ast.Stmt) = .empty;
        try self.parseStmtList(&stmts);
        try self.expect(.rbrace, "expected '}' to close the block");
        const block = try self.arena.create(ast.Block);
        block.* = .{ .stmts = try stmts.toOwnedSlice(self.arena) };
        return block;
    }

    // --- pipelines ----------------------------------------------------------

    fn parseChain(self: *Parser) Error!ast.Pipeline {
        return self.parseLinks(try self.parsePipeline());
    }

    /// The `&&`/`||` continuation of `head`.
    fn parseLinks(self: *Parser, head: ast.Pipeline) Error!ast.Pipeline {
        var first = head;
        var links: std.ArrayList(ast.ChainLink) = .empty;
        while (self.tok.tag == .ampamp or self.tok.tag == .pipepipe) {
            const op: ast.ChainOp = if (self.tok.tag == .ampamp) .and_ else .or_;
            self.advance();
            self.skipNewlines();
            // `cd dir && f() { ...; }` defines a function, as in Bash.
            const p = (try self.tryParseDefinition()) orelse try self.parsePipeline();
            try links.append(self.arena, .{ .op = op, .pipeline = p });
        }
        first.links = try links.toOwnedSlice(self.arena);
        first.end_line = self.prev_line;
        return first;
    }

    /// A function definition (`name() ...` or `function name ...`) as a
    /// one-command pipeline, so it can stand where a command does in a list.
    fn tryParseDefinition(self: *Parser) Error!?ast.Pipeline {
        self.setMode(.word);
        const start = self.tok.start;
        const definition = if (isKeyword(self.tok, "function"))
            try self.parseFunctionKeyword()
        else if (self.tok.tag == .word)
            try self.tryParsePosixFunction()
        else
            null;
        const stmt = definition orelse return null;
        const commands = try self.arena.alloc(ast.Command, 1);
        commands[0] = .{ .words = &.{}, .redirects = &.{}, .compound = try self.newCompound(.{ .statement = stmt }, start) };
        return .{ .commands = commands, .line = stmt.fn_decl.line };
    }

    const parsePipeline = command_mod.parsePipeline;
    pub const atPipelineEnd = command_mod.atPipelineEnd;
    pub const takeRedirectFd = command_mod.takeRedirectFd;
    pub const parseCommand = command_mod.parseCommand;
    pub const assignmentWord = command_mod.assignmentWord;
    pub const declarationWord = command_mod.declarationWord;
    pub const skipCompound = compound.skipCompound;
    const HereDocDelimiter = heredoc.HereDocDelimiter;
    const stripLeadingTabs = heredoc.stripLeadingTabs;
    const parseHereDocDelimiter = heredoc.parseHereDocDelimiter;
    pub const readHereDocBodies = heredoc.readHereDocBodies;
    pub const consumePendingHereDocs = heredoc.consumePendingHereDocs;

    // --- expressions --------------------------------------------------------

    pub const parseExpr = expr.parseExpr;
    pub const infixPrec = expr.infixPrec;
    pub const parseBin = expr.parseBin;
    pub const makeBin = expr.makeBin;
    pub const parseUnary = expr.parseUnary;
    pub const parsePrimary = expr.parsePrimary;
    pub const parseIndexing = expr.parseIndexing;
    pub const quotedWord = expr.quotedWord;
};

test "parse a plain pipeline" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "ls -la | grep zig > out.txt");
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 1), prog.stmts.len);
    const pipe = prog.stmts[0].pipeline;
    try std.testing.expectEqual(@as(usize, 2), pipe.commands.len);
    try std.testing.expectEqualStrings("ls", pipe.commands[0].words[0]);
    try std.testing.expectEqualStrings("-la", pipe.commands[0].words[1]);
    try std.testing.expectEqual(@as(usize, 1), pipe.commands[1].redirects.len);
    try std.testing.expectEqual(ast.RedirectKind.out, pipe.commands[1].redirects[0].kind);
}

test "parse let and env" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\let count = 4 * (10 + 2)
        \\env PATH += "/opt/bin"
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 2), prog.stmts.len);
    try std.testing.expectEqualStrings("count", prog.stmts[0].var_decl.name);
    try std.testing.expectEqualStrings("PATH", prog.stmts[1].env_assign.name);
    try std.testing.expectEqual(ast.EnvOp.append, prog.stmts[1].env_assign.op);
}

test "env falls back to the env command" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "env -i /bin/sh");
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 3), prog.stmts[0].pipeline.commands[0].words.len);
}

test "parse && and || chains" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "make && ./run || echo failed");
    const prog = try p.parseProgram();
    const pl = prog.stmts[0].pipeline;
    try std.testing.expectEqual(@as(usize, 2), pl.links.len);
    try std.testing.expectEqual(ast.ChainOp.and_, pl.links[0].op);
    try std.testing.expectEqual(ast.ChainOp.or_, pl.links[1].op);
}

test "parse background and redirects" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "sleep 10 & echo hi 2> err.txt");
    const prog = try p.parseProgram();
    try std.testing.expect(prog.stmts[0].pipeline.background);
    try std.testing.expectEqual(ast.RedirectKind.err_out, prog.stmts[1].pipeline.commands[0].redirects[0].kind);
}

test "parse ordered file descriptor duplication" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "echo hi 2>&1 > out.txt");
    const prog = try p.parseProgram();
    const redirects = prog.stmts[0].pipeline.commands[0].redirects;
    try std.testing.expectEqual(@as(usize, 2), redirects.len);
    try std.testing.expectEqual(ast.RedirectKind.err_dup, redirects[0].kind);
    try std.testing.expectEqualStrings("1", redirects[0].target);
    try std.testing.expectEqual(ast.RedirectKind.out, redirects[1].kind);
    try std.testing.expectEqualStrings("out.txt", redirects[1].target);
}

test "parse here-document body and quoted delimiter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\cat <<EOF
        \\body $value
        \\EOF
        \\cat <<'LITERAL'
        \\$value
        \\LITERAL
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 2), prog.stmts.len);
    const expanded = prog.stmts[0].pipeline.commands[0].redirects[0];
    try std.testing.expectEqual(ast.RedirectKind.here_doc, expanded.kind);
    try std.testing.expect(expanded.expand_body);
    try std.testing.expectEqualStrings("body $value\n", expanded.body);
    const literal = prog.stmts[1].pipeline.commands[0].redirects[0];
    try std.testing.expect(!literal.expand_body);
    try std.testing.expectEqualStrings("$value\n", literal.body);
}

test "parse here-document delimiter quote removal preserves ordinary double-quoted backslashes" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "cat <<\"\\EOF\"\nbody\n\\EOF");
    const prog = try p.parseProgram();
    const redirect = prog.stmts[0].pipeline.commands[0].redirects[0];
    try std.testing.expectEqualStrings("\\EOF", redirect.target);
    try std.testing.expect(!redirect.expand_body);
    try std.testing.expectEqualStrings("body\n", redirect.body);
}

test "parse empty quoted here-document delimiter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "cat <<''\nbody\n\n");
    const prog = try p.parseProgram();
    const redirect = prog.stmts[0].pipeline.commands[0].redirects[0];
    try std.testing.expectEqualStrings("", redirect.target);
    try std.testing.expectEqualStrings("body\n", redirect.body);
}

test "parse multiple here-documents after a semicolon-separated command line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\cat <<FIRST <<'SECOND'; echo done
        \\first body
        \\FIRST
        \\$HOME
        \\SECOND
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 2), prog.stmts.len);
    const redirects = prog.stmts[0].pipeline.commands[0].redirects;
    try std.testing.expectEqual(@as(usize, 2), redirects.len);
    try std.testing.expectEqualStrings("first body\n", redirects[0].body);
    try std.testing.expectEqualStrings("$HOME\n", redirects[1].body);
}

test "parse nested subshells and piped command groups" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "(echo first; (echo nested)) | cat");
    const prog = try p.parseProgram();
    const pipeline = prog.stmts[0].pipeline;
    try std.testing.expectEqual(@as(usize, 2), pipeline.commands.len);
    try std.testing.expectEqual(@as(usize, 2), pipeline.commands[0].subshell.?.len);
    const nested = pipeline.commands[0].subshell.?[1].pipeline.commands[0].subshell.?;
    try std.testing.expectEqual(@as(usize, 1), nested.len);
}

test "break and continue reject a non-numeric count" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "while true {\n    break nope\n}\n");
    try std.testing.expectError(error.SyntaxError, p.parseProgram());

    var p2 = Parser.init(arena_state.allocator(), "while true {\n    continue 0\n}\n");
    try std.testing.expectError(error.SyntaxError, p2.parseProgram());
}

test "parse a brace command group" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\{
        \\    echo hi
        \\    cd /tmp
        \\}
        \\{ echo one; } > out.txt
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 2), prog.stmts.len);
    const group = prog.stmts[0].pipeline.commands[0].group.?;
    try std.testing.expectEqual(@as(usize, 2), group.len);
    try std.testing.expectEqualStrings("echo", group[0].pipeline.commands[0].words[0]);
    try std.testing.expectEqualStrings("hi", group[0].pipeline.commands[0].words[1]);

    const redirected = prog.stmts[1].pipeline.commands[0];
    try std.testing.expectEqual(@as(usize, 1), redirected.group.?.len);
    try std.testing.expectEqual(ast.RedirectKind.out, redirected.redirects[0].kind);
    try std.testing.expectEqualStrings("out.txt", redirected.redirects[0].target);
}

test "brace characters inside words are untouched" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "find . -exec ls {} \\;\necho ${HOME}-x\n");
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 2), prog.stmts.len);
    try std.testing.expectEqualStrings("{}", prog.stmts[0].pipeline.commands[0].words[4]);
    try std.testing.expectEqualStrings("${HOME}-x", prog.stmts[1].pipeline.commands[0].words[1]);
}

test "parse pipeline negation" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "! true\n! ! false\n!a\n");
    const prog = try p.parseProgram();
    try std.testing.expect(prog.stmts[0].pipeline.negate);
    try std.testing.expect(!prog.stmts[1].pipeline.negate);
    // `!a` is a command word, not negation.
    try std.testing.expect(!prog.stmts[2].pipeline.negate);
    try std.testing.expectEqualStrings("!a", prog.stmts[2].pipeline.commands[0].words[0]);
}

test "parse array assignments and expression indexing" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\a=(one "two three"
        \\   four) ; m[k]+=v
        \\declare -A m=([x]=1 [y]=2) n
        \\let v = l[0][-1]
        \\echo $LINENO
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 5), prog.stmts.len);
    const list = prog.stmts[0].pipeline.commands[0].assigns[0];
    try std.testing.expect(list.compound);
    try std.testing.expectEqualStrings("one \"two three\"\n   four", list.value);
    const element = prog.stmts[1].pipeline.commands[0].assigns[0];
    try std.testing.expectEqualStrings("k", element.index.?);
    try std.testing.expect(element.append);
    const words = prog.stmts[2].pipeline.commands[0].words;
    try std.testing.expectEqual(@as(usize, 4), words.len);
    try std.testing.expectEqualStrings("m=([x]=1 [y]=2)", words[2]);
    try std.testing.expect(prog.stmts[3].var_decl.value.* == .index);

    var bad = Parser.init(arena_state.allocator(), "a=(x y");
    try std.testing.expectError(error.SyntaxError, bad.parseProgram());
}

test "parse command-prefix assignments" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\FOO=bar BAZ="a b" cmd arg
        \\COUNT=7
        \\cmd COUNT=7
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 3), prog.stmts.len);

    const first = prog.stmts[0].pipeline.commands[0];
    try std.testing.expectEqual(@as(usize, 2), first.assigns.len);
    try std.testing.expectEqualStrings("FOO", first.assigns[0].name);
    try std.testing.expectEqualStrings("bar", first.assigns[0].value);
    try std.testing.expectEqualStrings("BAZ", first.assigns[1].name);
    try std.testing.expectEqualStrings("\"a b\"", first.assigns[1].value);
    try std.testing.expectEqual(@as(usize, 2), first.words.len);
    try std.testing.expectEqualStrings("cmd", first.words[0]);

    // With no command word the assignment stands alone.
    const second = prog.stmts[1].pipeline.commands[0];
    try std.testing.expectEqual(@as(usize, 0), second.words.len);
    try std.testing.expectEqualStrings("COUNT", second.assigns[0].name);

    // After the command word an assignment is an ordinary argument.
    const third = prog.stmts[2].pipeline.commands[0];
    try std.testing.expectEqual(@as(usize, 0), third.assigns.len);
    try std.testing.expectEqualStrings("COUNT=7", third.words[1]);
}

test "parse numbered and merged redirects" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "cmd 3>file 2>&3 <&0 4>&- &> all.txt &>> more.txt");
    const prog = try p.parseProgram();
    const redirects = prog.stmts[0].pipeline.commands[0].redirects;
    try std.testing.expectEqual(@as(usize, 8), redirects.len);

    try std.testing.expectEqual(ast.RedirectKind.out, redirects[0].kind);
    try std.testing.expectEqual(@as(i32, 3), redirects[0].targetFd());
    try std.testing.expectEqualStrings("file", redirects[0].target);

    try std.testing.expectEqual(ast.RedirectKind.err_dup, redirects[1].kind);
    try std.testing.expectEqual(@as(i32, 2), redirects[1].targetFd());
    try std.testing.expectEqualStrings("3", redirects[1].target);

    try std.testing.expectEqual(ast.RedirectKind.in_dup, redirects[2].kind);
    try std.testing.expectEqual(@as(i32, 0), redirects[2].targetFd());

    try std.testing.expectEqual(ast.RedirectKind.out_dup, redirects[3].kind);
    try std.testing.expectEqual(@as(i32, 4), redirects[3].targetFd());
    try std.testing.expectEqualStrings("-", redirects[3].target);

    // `&>file` is `>file 2>&1`.
    try std.testing.expectEqual(ast.RedirectKind.out, redirects[4].kind);
    try std.testing.expectEqualStrings("all.txt", redirects[4].target);
    try std.testing.expectEqual(ast.RedirectKind.err_dup, redirects[5].kind);
    try std.testing.expectEqualStrings("1", redirects[5].target);

    try std.testing.expectEqual(ast.RedirectKind.out_append, redirects[6].kind);
    try std.testing.expectEqualStrings("more.txt", redirects[6].target);
    try std.testing.expectEqual(ast.RedirectKind.err_dup, redirects[7].kind);
}

test "parse a numbered input redirect" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "cmd 3<input.txt");
    const prog = try p.parseProgram();
    const redirect = prog.stmts[0].pipeline.commands[0].redirects[0];
    try std.testing.expectEqual(ast.RedirectKind.in, redirect.kind);
    try std.testing.expectEqual(@as(i32, 3), redirect.targetFd());
    try std.testing.expectEqual(@as(usize, 1), prog.stmts[0].pipeline.commands[0].words.len);
}

test "parse wide, named, clobbering and read-write redirects" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "cmd 10>wide {fd}>named >|forced 3<>both 2>&$fd 7>&3- arg");
    const prog = try p.parseProgram();
    const command = prog.stmts[0].pipeline.commands[0];
    try std.testing.expectEqual(@as(usize, 2), command.words.len);
    try std.testing.expectEqualStrings("arg", command.words[1]);
    const redirects = command.redirects;
    try std.testing.expectEqual(@as(usize, 6), redirects.len);
    try std.testing.expectEqual(@as(i32, 10), redirects[0].targetFd());
    try std.testing.expectEqualStrings("fd", redirects[1].fd_var);
    try std.testing.expectEqualStrings("named", redirects[1].target);
    try std.testing.expectEqual(ast.RedirectKind.clobber, redirects[2].kind);
    try std.testing.expectEqual(@as(i32, 1), redirects[2].targetFd());
    try std.testing.expectEqual(ast.RedirectKind.read_write, redirects[3].kind);
    try std.testing.expectEqual(@as(i32, 3), redirects[3].targetFd());
    try std.testing.expectEqual(ast.RedirectKind.err_dup, redirects[4].kind);
    try std.testing.expectEqualStrings("$fd", redirects[4].target);
    try std.testing.expectEqual(@as(i32, 7), redirects[5].targetFd());
    try std.testing.expectEqualStrings("3-", redirects[5].target);
}

test "parse |& and descriptors after a group" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "make |& tee log\n{ echo; } >out 2>err\n");
    const prog = try p.parseProgram();
    const piped = prog.stmts[0].pipeline;
    try std.testing.expectEqual(@as(usize, 2), piped.commands.len);
    try std.testing.expectEqual(ast.RedirectKind.err_dup, piped.commands[0].redirects[0].kind);
    try std.testing.expectEqualStrings("1", piped.commands[0].redirects[0].target);
    const group = prog.stmts[1].pipeline.commands[0];
    try std.testing.expectEqual(@as(usize, 2), group.redirects.len);
    try std.testing.expectEqual(@as(i32, 1), group.redirects[0].targetFd());
    try std.testing.expectEqual(@as(i32, 2), group.redirects[1].targetFd());
}

test "parse tab-stripping here-documents" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "cat <<-EOF\n\tone\n\t\ttwo\n\tEOF\n");
    const prog = try p.parseProgram();
    const redirect = prog.stmts[0].pipeline.commands[0].redirects[0];
    try std.testing.expectEqual(ast.RedirectKind.here_doc, redirect.kind);
    try std.testing.expect(redirect.strip_tabs);
    try std.testing.expectEqualStrings("EOF", redirect.target);
    try std.testing.expectEqualStrings("one\ntwo\n", redirect.body);
}

test "a space after << keeps a literal dash delimiter" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "cat << -EOF\nbody\n-EOF\n");
    const prog = try p.parseProgram();
    const redirect = prog.stmts[0].pipeline.commands[0].redirects[0];
    try std.testing.expect(!redirect.strip_tabs);
    try std.testing.expectEqualStrings("-EOF", redirect.target);
    try std.testing.expectEqualStrings("body\n", redirect.body);
}

test "parse here-strings" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "cat <<<\"hi there\"\ncat <<<$word\n");
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 2), prog.stmts.len);
    const first = prog.stmts[0].pipeline.commands[0].redirects[0];
    try std.testing.expectEqual(ast.RedirectKind.here_string, first.kind);
    try std.testing.expectEqual(@as(i32, 0), first.targetFd());
    try std.testing.expectEqualStrings("\"hi there\"", first.target);
    try std.testing.expectEqualStrings("$word", prog.stmts[1].pipeline.commands[0].redirects[0].target);
}

test "syntax errors are reported" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "if { }");
    try std.testing.expectError(error.SyntaxError, p.parseProgram());
    try std.testing.expect(p.err_msg.len != 0);
}

test "reserved words are plain words outside command position" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "echo if then fi do done case esac");
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 8), prog.stmts[0].pipeline.commands[0].words.len);

    var p2 = Parser.init(arena_state.allocator(), "echo a; fi");
    try std.testing.expectError(error.SyntaxError, p2.parseProgram());
}

test "compound commands take redirections, pipes and lists" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\for i in a b { echo $i } > out.txt
        \\if true; then echo x; fi 2>&1 | grep x && echo found
        \\while read -r l; do echo $l; done < in.txt &
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 3), prog.stmts.len);

    const looped = prog.stmts[0].pipeline.commands[0];
    try std.testing.expect(looped.compound != null);
    try std.testing.expectEqual(ast.RedirectKind.out, looped.redirects[0].kind);

    const piped = prog.stmts[1].pipeline;
    try std.testing.expectEqual(@as(usize, 2), piped.commands.len);
    try std.testing.expectEqual(ast.RedirectKind.err_dup, piped.commands[0].redirects[0].kind);
    try std.testing.expectEqual(@as(i32, 2), piped.commands[0].redirects[0].targetFd());
    try std.testing.expectEqual(@as(usize, 1), piped.links.len);

    try std.testing.expect(prog.stmts[2].pipeline.background);
    try std.testing.expectEqual(ast.RedirectKind.in, prog.stmts[2].pipeline.commands[0].redirects[0].kind);
}

test "malformed [[ ]] and for (( )) are syntax errors" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "[[ ]]", "[[ a == ]]", "[[ -f ]]", "[[ a\n== a ]]", "[[ a == b", "for ((i=0; i<3)); do :; done" }) |src| {
        var p = Parser.init(arena, src);
        try std.testing.expectError(error.SyntaxError, p.parseProgram());
    }
}

test "time prefixes a pipeline" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "time ls | wc -l\ntime -p ! false\ntime\n");
    const prog = try p.parseProgram();
    try std.testing.expectEqual(ast.TimeMode.default, prog.stmts[0].pipeline.time);
    try std.testing.expectEqual(@as(usize, 2), prog.stmts[0].pipeline.commands.len);
    try std.testing.expectEqual(ast.TimeMode.posix, prog.stmts[1].pipeline.time);
    try std.testing.expect(prog.stmts[1].pipeline.negate);
    try std.testing.expectEqual(@as(usize, 0), prog.stmts[2].pipeline.commands.len);
}

test "a timed pipeline may end after a trailing bang" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "! time !; echo after\n");
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 2), prog.stmts.len);
    try std.testing.expectEqual(@as(usize, 0), prog.stmts[0].pipeline.commands.len);
    try std.testing.expectEqual(ast.TimeMode.default, prog.stmts[0].pipeline.time);
}

test "a snapshot restores the line the parser had reached" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "a\n\n\nb\n");
    const snap = p.save();
    while (p.tok.tag != .eof) p.advance();
    try std.testing.expect(p.prev_line > 1);
    p.restore(snap);
    try std.testing.expectEqual(@as(u32, 0), p.prev_line);
}

test "a word continued over a line ends on its own line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), "ec\\\nho hi && true\n");
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(u32, 2), prog.stmts[0].pipeline.end_line);
}

test "a text records how its last statement ends, for -c" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { src: []const u8, tail: ast.Tail };
    const cases = [_]Case{
        .{ .src = "a", .tail = .{ .at_end = true, .starts_line = true } },
        .{ .src = "a\n", .tail = .{ .at_end = true, .starts_line = true } },
        .{ .src = "a\n\n", .tail = .{ .starts_line = true } },
        .{ .src = "a\n# c", .tail = .{ .starts_line = true } },
        .{ .src = "x; a ; # c", .tail = .{ .at_end = true } },
        .{ .src = "x & a", .tail = .{ .at_end = true, .after_amp = true } },
        .{ .src = "x &\na && b", .tail = .{ .at_end = true, .starts_line = true } },
    };
    for (cases) |c| {
        var p = Parser.init(arena, c.src);
        const prog = try p.parseProgram();
        try std.testing.expectEqual(c.tail, prog.tail);
    }
}

test {
    _ = @import("parser/words.zig");
    _ = @import("parser/command.zig");
    _ = @import("parser/compound.zig");
    _ = @import("parser/cond.zig");
    _ = @import("parser/function.zig");
    _ = @import("parser/heredoc.zig");
    _ = @import("parser/expr.zig");
}

fn expectTooDeep(src: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(), src);
    try std.testing.expectError(error.SyntaxError, p.parseProgram());
    try std.testing.expectEqualStrings("nested too deeply", p.err_msg);
}

fn repeated(a: std.mem.Allocator, prefix: []const u8, unit: []const u8, count: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(a, prefix);
    for (0..count) |_| try buf.appendSlice(a, unit);
    return buf.items;
}

test "deep nesting is a syntax error, not a stack overflow" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const n = 100_000;
    try expectTooDeep(try repeated(a, "", "(", n));
    try expectTooDeep(try repeated(a, "", "{ ", n));
    try expectTooDeep(try repeated(a, "let x = ", "-", n));
    try expectTooDeep(try repeated(a, "let x = ", "(", n));
    try expectTooDeep(try repeated(a, "let x = ", "not ", n));
    try expectTooDeep(try repeated(a, "[[ ", "( ", n));
    try expectTooDeep(try repeated(a, "[[ ", "! ", n));
}

test "nesting below the limit still parses" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const src = try std.mem.concat(a, u8, &.{ try repeated(a, "", "( ", 100), "true", try repeated(a, "", " )", 100) });
    var p = Parser.init(a, src);
    _ = try p.parseProgram();
}

test "a long elif chain is not nesting" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const src = try std.mem.concat(a, u8, &.{ "if a; then b; ", try repeated(a, "", "elif a; then b; ", 5000), "else c; fi" });
    var p = Parser.init(a, src);
    _ = try p.parseProgram();
}

const Shape = struct { open: []const u8, close: []const u8 };

// One entry per construct that nests: each must count one level per level.
const shapes = [_]Shape{
    .{ .open = "if :; then ", .close = "; fi" },
    .{ .open = "if :; then ", .close = "; else :; fi" },
    .{ .open = "while ", .close = "; do :; done" },
    .{ .open = "until ", .close = "; do :; done" },
    .{ .open = "while :; do ", .close = "; done" },
    .{ .open = "for i in 1; do ", .close = "; done" },
    .{ .open = "select i in 1; do ", .close = "; done" },
    .{ .open = "case a in a) ", .close = "; esac" },
    .{ .open = "f() { ", .close = "; }" },
    .{ .open = "function f { ", .close = "; }" },
    .{ .open = "fn f() { ", .close = " }" },
    .{ .open = "if x { ", .close = " }" },
    .{ .open = "if x { :; } else if y { ", .close = " }" },
    .{ .open = "while x { ", .close = " }" },
    .{ .open = "{ ", .close = "; }" },
    .{ .open = "( ", .close = " )" },
};

test "every nesting construct counts one level per level" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for (shapes) |shape| {
        // The innermost command is the 400th statement of the nest at most.
        for ([_]usize{ 100, 190 }) |n| {
            const src = try std.mem.concat(a, u8, &.{ try repeated(a, "", shape.open, n), ":", try repeated(a, "", shape.close, n) });
            var p = Parser.init(a, src);
            _ = p.parseProgram() catch |err| {
                std.debug.print("rejected at {d}: {s} ({s})\n", .{ n, shape.open, p.err_msg });
                return err;
            };
        }
        const deep = try std.mem.concat(a, u8, &.{ try repeated(a, "", shape.open, 100_000), ":", try repeated(a, "", shape.close, 100_000) });
        var p = Parser.init(a, deep);
        try std.testing.expectError(error.SyntaxError, p.parseProgram());
    }
}

test "a nest of 399 ifs parses and 400 does not" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    for ([_]usize{ 399, 400 }) |n| {
        const src = try std.mem.concat(a, u8, &.{ try repeated(a, "", "if :; then ", n), ":", try repeated(a, "", "; fi", n) });
        var p = Parser.init(a, src);
        if (n == 399) _ = try p.parseProgram() else try std.testing.expectError(error.SyntaxError, p.parseProgram());
    }
}

test "long flat chains parse without nesting" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const n = 100_000;
    const chains = [_]struct { prefix: []const u8, unit: []const u8 }{
        .{ .prefix = "let x = 1", .unit = "+1" },
        .{ .prefix = "let x = a", .unit = "[0]" },
        .{ .prefix = "let x = 1", .unit = " && 1" },
        .{ .prefix = ":", .unit = " && :" },
        .{ .prefix = ":", .unit = " | :" },
        .{ .prefix = ":", .unit = "; :" },
        .{ .prefix = "[[ a", .unit = " && b" },
    };
    for (chains) |chain| {
        const src = try std.mem.concat(a, u8, &.{ try repeated(a, chain.prefix, chain.unit, n), if (chain.prefix[0] == '[') " ]]" else "" });
        var p = Parser.init(a, src);
        _ = try p.parseProgram();
    }
}

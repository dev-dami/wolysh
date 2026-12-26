//! `if`, `while`, `for`, `case`, groups and `((...))`.

const std = @import("std");
const lexer = @import("../lexer.zig");
const ast = @import("../ast.zig");
const compound_assign = @import("../../base/compound.zig");
const parser = @import("../parser.zig");
const words_mod = @import("words.zig");

const Error = parser.Error;
const Parser = parser.Parser;
const expression_words = words_mod.expression_words;
const eql = words_mod.eql;
const oneOf = words_mod.oneOf;
const lineOf = words_mod.lineOf;
const isIdentifier = words_mod.isIdentifier;
const isKeyword = words_mod.isKeyword;
const isCaseTerminator = words_mod.isCaseTerminator;

const ParsedCondition = struct { value: ast.Condition, native: bool };
const ConditionList = struct { stmts: []ast.Stmt, native: bool };

/// Parses `if`, `while`, `until`, `for`, `select` or `case` at the start of
/// a command, and `return`/`break`/`continue` where a command is expected.
pub fn parseCompound(self: *Parser) Error!?*ast.Compound {
    const start = self.tok.start;
    const t = self.tok;
    const kind: ast.Compound.Kind = if (isKeyword(t, "if"))
        .{ .if_ = try self.parseIfClause() }
    else if (isKeyword(t, "while"))
        .{ .while_ = try self.parseWhileClause(false) }
    else if (isKeyword(t, "until"))
        .{ .while_ = try self.parseWhileClause(true) }
    else if (isKeyword(t, "for"))
        (try self.parseArithFor()) orelse .{ .for_ = try self.parseForClause(false) }
    else if (isKeyword(t, "select"))
        .{ .select_ = try self.parseForClause(true) }
    else if (isKeyword(t, "case"))
        .{ .case_ = try self.parseCaseClause() }
    else if (isKeyword(t, "return"))
        .{ .statement = try self.parseReturn() }
    else if (isKeyword(t, "break"))
        .{ .statement = try self.parseLoopControl(true) }
    else if (isKeyword(t, "continue"))
        .{ .statement = try self.parseLoopControl(false) }
    else if (t.tag == .word and eql(t.text, "[["))
        .{ .cond = try self.parseCondCommand() }
    else
        return null;
    return try self.newCompound(kind, start);
}

/// `(( expression ))`, or null when the parentheses do not close with
/// `))`, which makes them nested subshells.
pub fn parseArithCommand(self: *Parser) Error!?*ast.Compound {
    const start = self.tok.start;
    const parens = self.doubleParen() orelse return null;
    self.skipPast(parens.close + 2);
    return try self.newCompound(.{ .arith = parens.text }, start);
}

pub const DoubleParen = struct {
    /// The text between `((` and `))`.
    text: []const u8,
    /// Index of the first `)` of the closing `))`.
    close: usize,
};

/// The `((` at the current token and its contents, when `))` closes it.
pub fn doubleParen(self: *const Parser) ?DoubleParen {
    if (self.tok.tag != .lparen) return null;
    const src = self.lex.src;
    const open = self.tok.start;
    if (open + 1 >= src.len or src[open + 1] != '(') return null;
    const close = lexer.arithmeticClose(src, open) orelse return null;
    return .{ .text = src[open + 2 .. close], .close = close };
}

/// Moves on to the token at `pos`, past source the parser has read itself.
pub fn skipPast(self: *Parser, pos: usize) void {
    const start_line = self.tok.line - std.mem.count(u8, self.tok.text, "\n");
    self.lex.line = start_line + std.mem.count(u8, self.lex.src[self.tok.start..pos], "\n");
    self.lex.pos = pos;
    self.lex.depth = self.tok.depth_before;
    self.lex.group_depth = self.tok.group_depth_before;
    self.tok = self.lex.next();
}

/// `for (( init; test; step ))` with a `do ... done` or `{ }` body, or
/// null, consuming nothing, for a `for NAME` loop.
pub fn parseArithFor(self: *Parser) Error!?ast.Compound.Kind {
    const saved = self.save();
    self.advance(); // `for`
    self.setMode(.word);
    const parens = self.doubleParen() orelse {
        self.restore(saved);
        return null;
    };
    const parts = splitArithFor(parens.text) orelse return self.fail("expected 'for (( init; test; step ))'");
    self.skipPast(parens.close + 2);
    self.skipSeparators();
    const body = if (self.tok.tag == .lbrace) try self.parseBlock() else try self.parseDoBody();
    return .{ .arith_for = .{ .init = parts[0], .cond = parts[1], .step = parts[2], .body = body } };
}

/// `kind` as a node whose text runs from `start` to the current token.
pub fn newCompound(self: *Parser, kind: ast.Compound.Kind, start: usize) Error!*ast.Compound {
    const node = try self.arena.create(ast.Compound);
    const text = self.lex.src[start..@max(start, self.tok.start)];
    node.* = .{ .kind = kind, .text = std.mem.trimEnd(u8, text, " \t\r\n") };
    return node;
}

/// A one-statement block holding `compound` as a command, which is how
/// `elif` and `else if` nest.
pub fn wrapCompound(self: *Parser, kind: ast.Compound.Kind, start: usize, line: u32) Error!*ast.Block {
    const commands = try self.arena.alloc(ast.Command, 1);
    commands[0] = .{ .words = &.{}, .redirects = &.{}, .compound = try self.newCompound(kind, start) };
    const stmts = try self.arena.alloc(ast.Stmt, 1);
    stmts[0] = .{ .pipeline = .{ .commands = commands, .line = line } };
    const block = try self.arena.create(ast.Block);
    block.* = .{ .stmts = stmts };
    return block;
}

/// `if cond { } [else ...]` or `if list; then list; [elif ...] [else list;] fi`.
/// The current token is `if` or `elif`.
pub fn parseIfClause(self: *Parser) Error!ast.If {
    // An `elif` chain is read in a loop and linked back to front, so a long
    // chain costs no parser recursion and does not count as nesting.
    const Elif = struct { cond: ast.Condition, then: *ast.Block, start: usize, line: u32 };
    var chain: std.ArrayList(Elif) = .empty;
    var tail: ast.If = undefined;
    while (true) {
        self.advance(); // `if` / `elif`
        const cond = try self.parseCondition("then");
        if (cond.native) {
            const then = try self.parseBlock();
            tail = .{ .cond = cond.value, .then = then, .else_ = try self.parseNativeElse() };
            break;
        }
        self.advance(); // `then`
        const then = try self.parsePosixBody(&.{ "elif", "else", "fi" }, "expected 'fi' to close the 'if'");
        if (isKeyword(self.tok, "elif")) {
            try chain.append(self.arena, .{ .cond = cond.value, .then = then, .start = self.tok.start, .line = lineOf(self.tok) });
            continue;
        }
        var else_: ?*ast.Block = null;
        if (isKeyword(self.tok, "else")) {
            self.advance();
            else_ = try self.parsePosixBody(&.{"fi"}, "expected 'fi' to close the 'if'");
        }
        self.advance(); // `fi`, shared by the whole chain
        tail = .{ .cond = cond.value, .then = then, .else_ = else_ };
        break;
    }
    while (chain.pop()) |c| {
        // Copied first: `tail` is also the result, which Zig fills field by field.
        const inner = tail;
        tail = .{ .cond = c.cond, .then = c.then, .else_ = try self.wrapCompound(.{ .if_ = inner }, c.start, c.line), .else_is_elif = true };
    }
    return tail;
}

/// `else { }` or `else if ...` after a native `if` block. The `else` may
/// sit on its own line, which is a common layout.
pub fn parseNativeElse(self: *Parser) Error!?*ast.Block {
    const saved = self.save();
    self.setMode(.word);
    self.skipSeparators();
    if (!isKeyword(self.tok, "else")) {
        self.restore(saved);
        return null;
    }
    self.advance();
    self.setMode(.word);
    if (isKeyword(self.tok, "if")) {
        const start = self.tok.start;
        const line = lineOf(self.tok);
        // This link does not pass through `parseStmt`, so it counts itself.
        try self.enter();
        defer self.leave();
        const nested = try self.parseIfClause();
        return try self.wrapCompound(.{ .if_ = nested }, start, line);
    }
    return try self.parseBlock();
}

/// `while`/`until` with a native `{ }` body or a POSIX `do ... done` one.
pub fn parseWhileClause(self: *Parser, until: bool) Error!ast.While {
    self.advance(); // `while` / `until`
    const cond = try self.parseCondition("do");
    const body = if (cond.native) try self.parseBlock() else try self.parseDoBody();
    return .{ .cond = cond.value, .body = body, .until = until };
}

/// `for NAME in WORDS { }`, or `for NAME [in WORDS]; do ...; done` where a
/// missing `in` means `"$@"`. `select` has the same shape.
pub fn parseForClause(self: *Parser, is_select: bool) Error!ast.For {
    self.advance(); // `for` / `select`
    self.setMode(.word);
    if (self.tok.tag != .word or !isIdentifier(self.tok.text)) {
        return self.fail(if (is_select) "expected a variable name after 'select'" else "expected a loop variable after 'for'");
    }
    const name = self.tok.text;
    self.advance();
    var items: []ast.Word = undefined;
    if (isKeyword(self.tok, "in")) {
        self.advance();
        var list: std.ArrayList(ast.Word) = .empty;
        while (self.tok.tag == .word) {
            try list.append(self.arena, self.tok.text);
            self.advance();
        }
        items = try list.toOwnedSlice(self.arena);
        if (self.tok.tag == .lbrace) {
            if (items.len == 0) return self.fail("expected at least one value after 'in'");
            return .{ .name = name, .items = items, .body = try self.parseBlock() };
        }
        if (self.tok.tag != .semi and self.tok.tag != .newline) {
            return self.fail("expected ';' or a newline after the word list");
        }
    } else {
        if (self.tok.tag == .lbrace) return self.fail("expected 'in' after the loop variable");
        items = try self.arena.dupe(ast.Word, &.{"\"$@\""});
    }
    self.skipSeparators();
    return .{ .name = name, .items = items, .body = try self.parseDoBody() };
}

pub fn parseDoBody(self: *Parser) Error!*ast.Block {
    if (!isKeyword(self.tok, "do")) return self.fail("expected 'do'");
    self.advance();
    const body = try self.parsePosixBody(&.{"done"}, "expected 'done' to close the loop");
    self.advance(); // `done`
    return body;
}

/// A non-empty statement list that must stop at one of `closers`, which
/// is left as the current token.
pub fn parsePosixBody(self: *Parser, closers: []const []const u8, missing: []const u8) Error!*ast.Block {
    var stmts: std.ArrayList(ast.Stmt) = .empty;
    try self.parseStmtList(&stmts);
    if (self.tok.tag != .word or !oneOf(self.tok.text, closers)) return self.fail(missing);
    if (stmts.items.len == 0) return self.fail("expected a command");
    const block = try self.arena.create(ast.Block);
    block.* = .{ .stmts = try stmts.toOwnedSlice(self.arena) };
    return block;
}

/// `case WORD in [(]PAT[|PAT]...) LIST ;; ... esac`.
pub fn parseCaseClause(self: *Parser) Error!ast.Case {
    self.advance(); // `case`
    self.setMode(.word);
    if (self.tok.tag != .word) return self.fail("expected a word after 'case'");
    const word = self.tok.text;
    self.advance();
    self.skipNewlines();
    if (!isKeyword(self.tok, "in")) return self.fail("expected 'in' after the case word");
    self.advance();

    var items: std.ArrayList(ast.CaseItem) = .empty;
    while (true) {
        self.setMode(.word);
        self.skipNewlines();
        if (isKeyword(self.tok, "esac")) {
            self.advance();
            break;
        }
        if (self.tok.tag == .eof) return self.fail("expected 'esac' to close the 'case'");

        self.setCasePattern(true);
        if (self.tok.tag == .lparen) self.advance();
        var patterns: std.ArrayList(ast.Word) = .empty;
        while (true) {
            if (self.tok.tag != .word) return self.fail("expected a case pattern");
            try patterns.append(self.arena, self.tok.text);
            self.advance();
            if (self.tok.tag != .pipe) break;
            self.advance();
        }
        if (self.tok.tag != .rparen) return self.fail("expected ')' after the case pattern");
        // The body after `)` lexes normally.
        self.lex.case_pattern = false;
        self.advance();

        var body: std.ArrayList(ast.Stmt) = .empty;
        try self.parseStmtList(&body);
        const next: ast.CaseNext = switch (self.tok.tag) {
            .dsemi => .stop,
            .semi_amp => .fallthrough,
            .dsemi_amp => .test_next,
            else => if (isKeyword(self.tok, "esac")) .stop else return self.fail("expected ';;' or 'esac'"),
        };
        if (isCaseTerminator(self.tok.tag)) self.advance();
        try items.append(self.arena, .{
            .patterns = try patterns.toOwnedSlice(self.arena),
            .body = try body.toOwnedSlice(self.arena),
            .next = next,
        });
    }
    return .{ .word = word, .items = try items.toOwnedSlice(self.arena) };
}

/// The test of an `if`/`while`/`until`. A native condition ends at `{`
/// and is read as an expression when it parses as one, otherwise as a
/// command list (`if grep -q x file {`). A POSIX condition is a command
/// list ending at `posix_word` (`then` or `do`).
pub fn parseCondition(self: *Parser, posix_word: []const u8) Error!ParsedCondition {
    const start = self.save();
    self.setMode(.expr);
    if (self.parseExpr()) |expr| {
        if (self.tok.tag == .lbrace) {
            if (!self.commandLike(start.tok.start, self.tok.start)) {
                return .{ .value = .{ .expr = expr }, .native = true };
            }
            const after_expr = self.save();
            self.restore(start);
            if (self.parseConditionList(posix_word)) |list| {
                if (list.native) return .{ .value = .{ .expr = expr, .list = list.stmts }, .native = true };
            } else |err| {
                if (err != error.SyntaxError) return err;
            }
            self.restore(after_expr);
            return .{ .value = .{ .expr = expr }, .native = true };
        }
    } else |err| {
        if (err != error.SyntaxError) return err;
    }
    self.restore(start);
    const list = try self.parseConditionList(posix_word);
    return .{ .value = .{ .list = list.stmts }, .native = list.native };
}

pub fn parseConditionList(self: *Parser, posix_word: []const u8) Error!ConditionList {
    const saved_cond_brace = self.cond_brace;
    self.cond_brace = true;
    defer self.cond_brace = saved_cond_brace;
    var stmts: std.ArrayList(ast.Stmt) = .empty;
    while (true) {
        self.setMode(.word);
        self.skipSeparators();
        if (isKeyword(self.tok, posix_word)) {
            if (stmts.items.len == 0) return self.fail("expected a condition");
            return .{ .stmts = try stmts.toOwnedSlice(self.arena), .native = false };
        }
        if (self.atListEnd()) {
            return self.fail(if (eql(posix_word, "then")) "expected 'then' or '{' after the condition" else "expected 'do' or '{' after the condition");
        }
        try stmts.append(self.arena, try self.parseStmt());
        if (self.tok.tag == .lbrace) return .{ .stmts = try stmts.toOwnedSlice(self.arena), .native = true };
    }
}

/// True when the source between `from` and `to` is only bare names joined
/// by `!`, `&&` and `||`, which reads as an expression and as commands.
pub fn commandLike(self: *const Parser, from: usize, to: usize) bool {
    var lx = lexer.Lexer.init(self.lex.src);
    lx.pos = from;
    lx.mode = .expr;
    var names: usize = 0;
    while (true) {
        const t = lx.next();
        if (t.tag == .eof or t.start >= to) break;
        switch (t.tag) {
            .ampamp, .pipepipe => {},
            // `!name` is one word to a command, so only `! name` negates.
            .bang => if (t.start + 1 < to and !std.ascii.isWhitespace(self.lex.src[t.start + 1])) return false,
            .ident => {
                if (self.lex.src[t.start] == '$' or oneOf(t.text, &expression_words)) return false;
                names += 1;
            },
            else => return false,
        }
    }
    return names > 0;
}

/// Moves the lexer past the `)` closing the list opened at `open`.
pub fn skipCompound(self: *Parser, open: usize) Error!usize {
    const src = self.lex.src;
    const close = compound_assign.findClose(src, open) orelse return self.fail("unterminated array assignment");
    if (close + 1 < src.len and std.mem.indexOfScalar(u8, " \t\r\n;&|<>)", src[close + 1]) == null) {
        return self.fail("unexpected text after an array assignment");
    }
    const start_line = self.tok.line - std.mem.count(u8, self.tok.text, "\n");
    self.lex.pos = close + 1;
    self.lex.line = start_line + std.mem.count(u8, src[self.tok.start .. close + 1], "\n");
    return close;
}

/// The compound command a statement consists of, for tests.
/// The init, test and step of `for (( init; test; step ))`, split at the two
/// semicolons outside parentheses; null when there are not exactly two.
fn splitArithFor(text: []const u8) ?[3][]const u8 {
    var parts: [3][]const u8 = undefined;
    var count: usize = 0;
    var depth: usize = 0;
    var start: usize = 0;
    for (text, 0..) |c, i| {
        switch (c) {
            '(' => depth += 1,
            ')' => depth -|= 1,
            ';' => if (depth == 0) {
                if (count == 2) return null;
                parts[count] = text[start..i];
                count += 1;
                start = i + 1;
            },
            else => {},
        }
    }
    if (count != 2) return null;
    parts[2] = text[start..];
    return parts;
}

fn compoundOf(stmt: ast.Stmt) ast.Compound.Kind {
    return stmt.pipeline.commands[0].compound.?.kind;
}

test "parse if for while fn" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\if name == "dami" {
        \\    print "hello"
        \\} else {
        \\    print "hi"
        \\}
        \\for file in *.rs {
        \\    print file
        \\}
        \\while count > 0 {
        \\    let count = count - 1
        \\}
        \\fn build(mode = "debug") {
        \\    cargo build --profile $mode
        \\}
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 4), prog.stmts.len);
    try std.testing.expect(compoundOf(prog.stmts[0]).if_.else_ != null);
    try std.testing.expectEqual(@as(usize, 1), compoundOf(prog.stmts[1]).for_.items.len);
    try std.testing.expectEqualStrings("*.rs", compoundOf(prog.stmts[1]).for_.items[0]);
    try std.testing.expectEqual(@as(usize, 1), prog.stmts[3].fn_decl.params.len);
    try std.testing.expect(prog.stmts[3].fn_decl.params[0].default != null);
}

test "parse break and continue" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\while true {
        \\    break
        \\}
        \\for x in 1 {
        \\    continue
        \\}
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 2), prog.stmts.len);
    try std.testing.expectEqual(@as(usize, 1), compoundOf(prog.stmts[0]).while_.body.stmts.len);
    try std.testing.expect(compoundOf(prog.stmts[0]).while_.body.stmts[0] == .break_);
    try std.testing.expect(compoundOf(prog.stmts[1]).for_.body.stmts[0] == .continue_);
}

test "parse break and continue counts" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\while true {
        \\    break 2
        \\}
        \\for x in 1 {
        \\    continue 3
        \\}
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(u32, 2), compoundOf(prog.stmts[0]).while_.body.stmts[0].break_);
    try std.testing.expectEqual(@as(u32, 3), compoundOf(prog.stmts[1]).for_.body.stmts[0].continue_);
}

test "parse POSIX if, loops, case and select" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\if [ -f x ]; then echo a; elif false
        \\then echo b; else echo c; fi
        \\while read -r line; do echo "$line"; done
        \\until false; do break; done
        \\for f in *.txt; do echo $f; done
        \\for arg
        \\do echo $arg
        \\done
        \\case "$1" in start|run) echo go;; (stop) echo halt;& *) echo any;;& esac
        \\select x in a b; do break; done
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 7), prog.stmts.len);

    const branch = compoundOf(prog.stmts[0]).if_;
    try std.testing.expect(branch.cond.list != null and branch.cond.expr == null);
    const elif = compoundOf(branch.else_.?.stmts[0]).if_;
    try std.testing.expectEqualStrings("echo", elif.else_.?.stmts[0].pipeline.commands[0].words[0]);

    try std.testing.expect(!compoundOf(prog.stmts[1]).while_.until);
    try std.testing.expect(compoundOf(prog.stmts[2]).while_.until);
    try std.testing.expectEqualStrings("*.txt", compoundOf(prog.stmts[3]).for_.items[0]);
    // No `in` list means "$@".
    try std.testing.expectEqualStrings("\"$@\"", compoundOf(prog.stmts[4]).for_.items[0]);

    const case = compoundOf(prog.stmts[5]).case_;
    try std.testing.expectEqualStrings("\"$1\"", case.word);
    try std.testing.expectEqual(@as(usize, 3), case.items.len);
    try std.testing.expectEqual(@as(usize, 2), case.items[0].patterns.len);
    try std.testing.expectEqualStrings("run", case.items[0].patterns[1]);
    try std.testing.expectEqual(ast.CaseNext.stop, case.items[0].next);
    try std.testing.expectEqual(ast.CaseNext.fallthrough, case.items[1].next);
    try std.testing.expectEqual(ast.CaseNext.test_next, case.items[2].next);

    try std.testing.expectEqualStrings("x", compoundOf(prog.stmts[6]).select_.name);
}

test "parse [[ ]] with bash precedence and operand words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\[[ -f $f && ! $a == "x y"* || b < c ]] > out
        \\[[ $x =~ ^(a| b)c$ ]]
        \\[[ word ]]
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 3), prog.stmts.len);

    const first = prog.stmts[0].pipeline.commands[0];
    try std.testing.expectEqual(ast.RedirectKind.out, first.redirects[0].kind);
    const either = first.compound.?.kind.cond.or_;
    const both = either.lhs.and_;
    try std.testing.expectEqualStrings("-f", both.lhs.unary.op);
    try std.testing.expectEqualStrings("$f", both.lhs.unary.operand);
    try std.testing.expectEqualStrings("\"x y\"*", both.rhs.not.binary.rhs);
    try std.testing.expectEqualStrings("<", either.rhs.binary.op);

    // The regular expression is one word, spaces inside its group included.
    const re = compoundOf(prog.stmts[1]).cond.binary;
    try std.testing.expectEqualStrings("=~", re.op);
    try std.testing.expectEqualStrings("^(a| b)c$", re.rhs);

    try std.testing.expectEqualStrings("-n", compoundOf(prog.stmts[2]).cond.unary.op);
}

test "parse (( )), nested subshells and for (( ))" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\(( i < (n + 1) ))
        \\((echo nested) )
        \\for ((i = 0; i < 3; i++)); do echo $i; done
        \\for (( ; ; )) { break; }
        \\echo after
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 5), prog.stmts.len);
    try std.testing.expectEqualStrings(" i < (n + 1) ", compoundOf(prog.stmts[0]).arith);
    try std.testing.expect(prog.stmts[1].pipeline.commands[0].subshell != null);
    const loop = compoundOf(prog.stmts[2]).arith_for;
    try std.testing.expectEqualStrings("i = 0", loop.init);
    try std.testing.expectEqualStrings(" i < 3", loop.cond);
    try std.testing.expectEqualStrings(" i++", loop.step);
    try std.testing.expectEqualStrings(" ", compoundOf(prog.stmts[3]).arith_for.cond);
    try std.testing.expectEqual(@as(u32, 5), prog.stmts[4].pipeline.line);
}

test "native conditions are expressions first, then commands" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\if count > 10 { echo big }
        \\if grep -q x file { echo found }
        \\if ! ready { echo waiting }
        \\while $? == 0 && $# > 1 { break }
        \\if !ready { echo waiting }
    );
    const prog = try p.parseProgram();

    const expression = compoundOf(prog.stmts[0]).if_.cond;
    try std.testing.expect(expression.expr != null and expression.list == null);

    const command = compoundOf(prog.stmts[1]).if_.cond;
    try std.testing.expect(command.expr == null and command.list != null);
    try std.testing.expectEqual(@as(usize, 4), command.list.?[0].pipeline.commands[0].words.len);

    // Bare names alone could be either: both readings are kept.
    const either = compoundOf(prog.stmts[2]).if_.cond;
    try std.testing.expect(either.expr != null and either.list != null);
    try std.testing.expect(either.list.?[0].pipeline.negate);

    const special = compoundOf(prog.stmts[3]).while_.cond;
    try std.testing.expect(special.expr != null and special.list == null);

    // `!ready` would be a single command word, so it stays an expression.
    const glued = compoundOf(prog.stmts[4]).if_.cond;
    try std.testing.expect(glued.expr != null and glued.list == null);
}

test "POSIX function definitions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\greet() { echo "hi $1"; } > log.txt
        \\usage(){ echo usage; }
        \\function build { make; }
        \\function clean() ( rm -f out )
        \\f ()
        \\{
        \\    local x=1
        \\}
    );
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(usize, 5), prog.stmts.len);

    const greet = prog.stmts[0].fn_decl;
    try std.testing.expectEqualStrings("greet", greet.name);
    try std.testing.expectEqualStrings("greet() { echo \"hi $1\"; } > log.txt", greet.source);
    const body = greet.body.stmts[0].pipeline.commands[0];
    try std.testing.expect(body.group != null);
    try std.testing.expectEqualStrings("log.txt", body.redirects[0].target);

    try std.testing.expectEqualStrings("usage", prog.stmts[1].fn_decl.name);
    try std.testing.expectEqualStrings("build", prog.stmts[2].fn_decl.name);
    try std.testing.expect(prog.stmts[3].fn_decl.body.stmts[0].pipeline.commands[0].subshell != null);
    try std.testing.expectEqualStrings("f", prog.stmts[4].fn_decl.name);
    try std.testing.expectEqual(@as(u32, 5), prog.stmts[4].fn_decl.line);

    var bad = Parser.init(arena_state.allocator(), "f() echo hi");
    try std.testing.expectError(error.SyntaxError, bad.parseProgram());

    var listed = Parser.init(arena_state.allocator(), "_comp() { :; } && complete -F _comp cmd");
    const chain = (try listed.parseProgram()).stmts[0].pipeline;
    try std.testing.expect(compoundOf(.{ .pipeline = chain }).statement == .fn_decl);
    try std.testing.expectEqual(@as(usize, 1), chain.links.len);
}

test "statements record their lines, from a chosen first line" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const src = "echo a\n\nif true; then\n  echo b\nfi\nlet x = 1\n";
    var p = Parser.init(arena_state.allocator(), src);
    const prog = try p.parseProgram();
    try std.testing.expectEqual(@as(u32, 1), prog.stmts[0].pipeline.line);
    try std.testing.expectEqual(@as(u32, 3), prog.stmts[1].pipeline.line);
    try std.testing.expectEqual(@as(u32, 4), compoundOf(prog.stmts[1]).if_.then.stmts[0].pipeline.line);
    try std.testing.expectEqual(@as(u32, 6), prog.stmts[2].var_decl.line);

    var shifted = Parser.initAt(arena_state.allocator(), src, 10);
    const later = try shifted.parseProgram();
    try std.testing.expectEqual(@as(u32, 13), compoundOf(later.stmts[1]).if_.then.stmts[0].pipeline.line);
}

test "here-documents inside compound commands and their conditions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    var p = Parser.init(arena_state.allocator(),
        \\if cat <<EOF; then
        \\in condition
        \\EOF
        \\  cat <<EOF
        \\in body
        \\EOF
        \\fi
        \\while read -r l; do echo $l; done <<EOF
        \\loop input
        \\EOF
    );
    const prog = try p.parseProgram();
    const branch = compoundOf(prog.stmts[0]).if_;
    try std.testing.expectEqualStrings("in condition\n", branch.cond.list.?[0].pipeline.commands[0].redirects[0].body);
    try std.testing.expectEqualStrings("in body\n", branch.then.stmts[0].pipeline.commands[0].redirects[0].body);
    try std.testing.expectEqualStrings("loop input\n", prog.stmts[1].pipeline.commands[0].redirects[0].body);
}

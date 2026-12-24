//! `[[ ... ]]`.

const ast = @import("../ast.zig");
const test_ops = @import("../test_ops.zig");
const parser = @import("../parser.zig");
const words_mod = @import("words.zig");

const Error = parser.Error;
const Parser = parser.Parser;
const eql = words_mod.eql;

/// `[[ expression ]]`, with bash's precedence: `!` binds tightest, then
/// `&&`, then `||`. The current token is `[[`.
pub fn parseCondCommand(self: *Parser) Error!*ast.Cond {
    self.advance();
    if (self.atCondEnd()) return self.fail("expected an expression after '[['");
    const cond = try self.parseCondOr();
    if (!self.atCondEnd()) return self.fail("expected ']]' to close the conditional expression");
    self.advance();
    return cond;
}

pub fn atCondEnd(self: *const Parser) bool {
    return self.tok.tag == .word and eql(self.tok.text, "]]");
}

pub fn newCond(self: *Parser, cond: ast.Cond) Error!*ast.Cond {
    const node = try self.arena.create(ast.Cond);
    node.* = cond;
    return node;
}

pub fn parseCondOr(self: *Parser) Error!*ast.Cond {
    var lhs = try self.parseCondAnd();
    while (self.tok.tag == .pipepipe) {
        self.advance();
        const rhs = try self.parseCondAnd();
        lhs = try self.newCond(.{ .or_ = .{ .lhs = lhs, .rhs = rhs } });
    }
    return lhs;
}

pub fn parseCondAnd(self: *Parser) Error!*ast.Cond {
    var lhs = try self.parseCondTerm();
    while (self.tok.tag == .ampamp) {
        self.advance();
        const rhs = try self.parseCondTerm();
        lhs = try self.newCond(.{ .and_ = .{ .lhs = lhs, .rhs = rhs } });
    }
    return lhs;
}

/// One operand of `&&` or `||`. Newlines may surround it, but not split
/// a test from its operator.
pub fn parseCondTerm(self: *Parser) Error!*ast.Cond {
    self.skipNewlines();
    const term = try self.parseCondPrimary();
    self.skipNewlines();
    return term;
}

pub fn parseCondPrimary(self: *Parser) Error!*ast.Cond {
    switch (self.tok.tag) {
        .lparen => {
            self.advance();
            const inner = try self.parseCondOr();
            if (self.tok.tag != .rparen) return self.fail("expected ')' in the conditional expression");
            self.advance();
            return inner;
        },
        .word => if (self.atCondEnd()) return self.fail("expected an operand in the conditional expression"),
        else => return self.fail("unexpected token in the conditional expression"),
    }
    const first = self.tok.text;
    self.advance();
    if (eql(first, "!")) return self.newCond(.{ .not = try self.parseCondTerm() });
    if (test_ops.isUnaryOp(first)) {
        if (self.tok.tag != .word or self.atCondEnd()) return self.fail("expected an argument to the conditional unary operator");
        const operand = self.tok.text;
        self.advance();
        return self.newCond(.{ .unary = .{ .op = first, .operand = operand } });
    }
    const op: []const u8 = switch (self.tok.tag) {
        .in => "<",
        .out => ">",
        .word => if (eql(self.tok.text, "=~") or test_ops.isBinaryOp(self.tok.text))
            self.tok.text
        else if (self.atCondEnd())
            return self.lone(first)
        else
            return self.fail("expected a conditional binary operator"),
        // `[[ x ]]` is `[[ -n x ]]`, as with `test`.
        .ampamp, .pipepipe, .rparen => return self.lone(first),
        else => return self.fail("expected a conditional binary operator"),
    };
    if (eql(op, "=~")) self.tok = self.lex.nextRegexWord() else self.advance();
    if (self.tok.tag != .word or self.atCondEnd()) return self.fail("expected an argument to the conditional binary operator");
    const rhs = self.tok.text;
    self.advance();
    return self.newCond(.{ .binary = .{ .op = op, .lhs = first, .rhs = rhs } });
}

pub fn lone(self: *Parser, word: ast.Word) Error!*ast.Cond {
    return self.newCond(.{ .unary = .{ .op = "-n", .operand = word } });
}

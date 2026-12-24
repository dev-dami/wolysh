//! Expressions of the native language.

const std = @import("std");
const lexer = @import("../lexer.zig");
const ast = @import("../ast.zig");
const parser = @import("../parser.zig");
const words_mod = @import("words.zig");

const Error = parser.Error;
const Parser = parser.Parser;
const eql = words_mod.eql;

pub fn parseExpr(self: *Parser) Error!*ast.Expr {
    return self.parseBin(0);
}

/// Precedence of the operator at the current token, or null if it does not
/// continue an expression.
pub fn infixPrec(self: *Parser) ?u8 {
    return switch (self.tok.tag) {
        .pipepipe => 1,
        .ampamp => 2,
        .eq, .ne => 3,
        .lt, .le, .gt, .ge => 4,
        .plus, .minus => 5,
        .star, .slash, .percent => 6,
        .ident => blk: {
            if (eql(self.tok.text, "or")) break :blk 1;
            if (eql(self.tok.text, "and")) break :blk 2;
            break :blk null;
        },
        else => null,
    };
}

pub fn parseBin(self: *Parser, min_prec: u8) Error!*ast.Expr {
    var lhs = try self.parseUnary();
    while (self.infixPrec()) |p| {
        if (p < min_prec) break;
        const t = self.tok;
        self.advance();
        const rhs = try self.parseBin(p + 1);
        lhs = try self.makeBin(t, lhs, rhs);
    }
    return lhs;
}

pub fn makeBin(self: *Parser, t: lexer.Token, lhs: *ast.Expr, rhs: *ast.Expr) Error!*ast.Expr {
    const node = try self.arena.create(ast.Expr);
    if (t.tag == .pipepipe or (t.tag == .ident and eql(t.text, "or"))) {
        node.* = .{ .logic = .{ .op = .or_, .lhs = lhs, .rhs = rhs } };
        return node;
    }
    if (t.tag == .ampamp or (t.tag == .ident and eql(t.text, "and"))) {
        node.* = .{ .logic = .{ .op = .and_, .lhs = lhs, .rhs = rhs } };
        return node;
    }
    const op: ast.BinOp = switch (t.tag) {
        .plus => .add,
        .minus => .sub,
        .star => .mul,
        .slash => .div,
        .percent => .mod,
        .eq => .eq,
        .ne => .ne,
        .lt => .lt,
        .le => .le,
        .gt => .gt,
        .ge => .ge,
        else => return self.fail("unsupported operator"),
    };
    node.* = .{ .bin = .{ .op = op, .lhs = lhs, .rhs = rhs } };
    return node;
}

pub fn parseUnary(self: *Parser) Error!*ast.Expr {
    const node = try self.arena.create(ast.Expr);
    switch (self.tok.tag) {
        .minus => {
            self.advance();
            node.* = .{ .un = .{ .op = .neg, .operand = try self.parseUnary() } };
            return node;
        },
        .bang => {
            self.advance();
            node.* = .{ .un = .{ .op = .not, .operand = try self.parseUnary() } };
            return node;
        },
        .ident => {
            if (eql(self.tok.text, "not")) {
                self.advance();
                node.* = .{ .un = .{ .op = .not, .operand = try self.parseUnary() } };
                return node;
            }
        },
        else => {},
    }
    return self.parsePrimary();
}

pub fn parsePrimary(self: *Parser) Error!*ast.Expr {
    const node = try self.arena.create(ast.Expr);
    switch (self.tok.tag) {
        .number => {
            const text = self.tok.text;
            self.advance();
            if (std.mem.indexOfScalar(u8, text, '.') != null) {
                node.* = .{ .float = std.fmt.parseFloat(f64, text) catch return self.fail("invalid number") };
            } else {
                node.* = .{ .int = std.fmt.parseInt(i64, text, 10) catch return self.fail("invalid number") };
            }
            return self.parseIndexing(node);
        },
        .dquote, .squote => {
            const word = self.quotedWord();
            self.advance();
            node.* = .{ .string = word };
            return self.parseIndexing(node);
        },
        .word => {
            // Reached for `$(...)` in expression position: expanding the
            // word runs the substitution and yields its output.
            const word = self.tok.text;
            self.advance();
            node.* = .{ .string = word };
            return self.parseIndexing(node);
        },
        .ident => {
            const name = self.tok.text;
            self.advance();
            // A call is checked first, so a function may be named after a
            // keyword-like literal (`true()`, `null()`).
            if (self.tok.tag == .lparen) {
                self.advance();
                var args: std.ArrayList(*ast.Expr) = .empty;
                while (self.tok.tag != .rparen) {
                    try args.append(self.arena, try self.parseExpr());
                    if (self.tok.tag == .comma) {
                        self.advance();
                        continue;
                    }
                    break;
                }
                if (self.tok.tag != .rparen) return self.fail("expected ')' to close the argument list");
                self.advance();
                node.* = .{ .call = .{
                    .callee = name,
                    .args = try args.toOwnedSlice(self.arena),
                } };
                return self.parseIndexing(node);
            }
            if (eql(name, "true")) {
                node.* = .{ .boolean = true };
                return node;
            }
            if (eql(name, "false")) {
                node.* = .{ .boolean = false };
                return node;
            }
            if (eql(name, "null")) {
                node.* = .null_lit;
                return node;
            }
            node.* = .{ .ident = name };
            return self.parseIndexing(node);
        },
        .lparen => {
            self.advance();
            const inner = try self.parseExpr();
            if (self.tok.tag != .rparen) return self.fail("expected ')'");
            self.advance();
            return self.parseIndexing(inner);
        },
        .lbracket => {
            self.advance();
            var items: std.ArrayList(*ast.Expr) = .empty;
            while (self.tok.tag != .rbracket) {
                try items.append(self.arena, try self.parseExpr());
                if (self.tok.tag == .comma) {
                    self.advance();
                    continue;
                }
                break;
            }
            if (self.tok.tag != .rbracket) return self.fail("expected ']' to close the list");
            self.advance();
            node.* = .{ .list = try items.toOwnedSlice(self.arena) };
            return self.parseIndexing(node);
        },
        else => return self.fail("expected an expression"),
    }
}

/// `target[index]`, repeated for `grid[0][1]`.
pub fn parseIndexing(self: *Parser, target: *ast.Expr) Error!*ast.Expr {
    var current = target;
    while (self.tok.tag == .lbracket) {
        self.advance();
        const index = try self.parseExpr();
        if (self.tok.tag != .rbracket) return self.fail("expected ']' to close the index");
        self.advance();
        const node = try self.arena.create(ast.Expr);
        node.* = .{ .index = .{ .target = current, .index = index } };
        current = node;
    }
    return current;
}

/// Rebuilds the raw source text of a quoted literal, quotes included, so
/// the expander can apply its usual interpolation rules.
pub fn quotedWord(self: *Parser) ast.Word {
    const t = self.tok;
    const end = t.start + t.text.len + 2;
    if (end > self.lex.src.len) return self.lex.src[t.start..@min(end, self.lex.src.len)];
    return self.lex.src[t.start..end];
}

//! Function definitions, in both languages.

const std = @import("std");
const ast = @import("../ast.zig");
const parser = @import("../parser.zig");
const words_mod = @import("words.zig");

const Error = parser.Error;
const Parser = parser.Parser;
const eql = words_mod.eql;
const lineOf = words_mod.lineOf;
const validFunctionName = words_mod.validFunctionName;

/// `name() COMPOUND` and `name(){ ...; }`. Returns null, consuming
/// nothing, when the statement is not a definition.
pub fn tryParsePosixFunction(self: *Parser) Error!?ast.Stmt {
    const t = self.tok;
    if (std.mem.indexOf(u8, t.text, "()") != null) {
        const name = self.takeGluedParens() orelse return null;
        return try self.parseFunctionBody(name, t.start, lineOf(t));
    }
    if (!validFunctionName(t.text)) return null;
    const saved = self.save();
    self.advance();
    if (self.tok.tag == .lparen) {
        self.advance();
        if (self.tok.tag == .rparen) {
            self.advance();
            return try self.parseFunctionBody(t.text, t.start, lineOf(t));
        }
    }
    self.restore(saved);
    return null;
}

/// `function name [()] COMPOUND`.
pub fn parseFunctionKeyword(self: *Parser) Error!ast.Stmt {
    const decl_start = self.tok.start;
    const line = lineOf(self.tok);
    self.advance(); // `function`
    self.setMode(.word);
    if (self.tok.tag != .word) return self.fail("expected a function name after 'function'");
    const t = self.tok;
    const name = if (std.mem.indexOf(u8, t.text, "()") != null)
        self.takeGluedParens() orelse return self.fail("invalid function name")
    else blk: {
        self.advance();
        if (self.tok.tag == .lparen) {
            self.advance();
            if (self.tok.tag != .rparen) return self.fail("expected ')' after '('");
            self.advance();
        }
        break :blk t.text;
    };
    if (!validFunctionName(name)) return self.fail("invalid function name");
    return self.parseFunctionBody(name, decl_start, line);
}

/// For a word written `name()` or `name(){`, moves past the parentheses
/// and returns the name; null, consuming nothing, for anything else.
pub fn takeGluedParens(self: *Parser) ?[]const u8 {
    const t = self.tok;
    const paren = std.mem.indexOf(u8, t.text, "()") orelse return null;
    const name = t.text[0..paren];
    if (!validFunctionName(name)) return null;
    const rest = t.text[paren + 2 ..];
    if (rest.len == 0) {
        self.advance();
    } else if (eql(rest, "{")) {
        // `name(){`: the brace still opens the body.
        self.relexFrom(t.start + paren + 2);
    } else {
        return null;
    }
    return name;
}

/// The compound command (with any redirections) after a function header.
pub fn parseFunctionBody(self: *Parser, name: []const u8, decl_start: usize, line: u32) Error!ast.Stmt {
    self.setMode(.word);
    self.skipNewlines();
    const body_line = lineOf(self.tok);
    const cmd = try self.parseCommand();
    const is_compound = if (cmd.compound) |c| c.kind != .statement else (cmd.group != null or cmd.subshell != null);
    if (!is_compound) return self.fail("expected a compound command as the function body");

    var decl_end = self.tok.start;
    const owns_heredoc = for (cmd.redirects) |redirect| {
        if (redirect.kind == .here_doc) break true;
    } else false;
    if (owns_heredoc and self.tok.tag == .newline) {
        // The definition's own here-document bodies follow its line; keep
        // them in the stored source.
        self.readHereDocBodies();
        decl_end = self.lex.pos;
    }

    const commands = try self.arena.alloc(ast.Command, 1);
    commands[0] = cmd;
    const stmts = try self.arena.alloc(ast.Stmt, 1);
    stmts[0] = .{ .pipeline = .{ .commands = commands, .line = body_line } };
    const block = try self.arena.create(ast.Block);
    block.* = .{ .stmts = stmts };
    return .{ .fn_decl = .{
        .name = name,
        .params = &.{},
        .body = block,
        .source = self.lex.src[decl_start..decl_end],
        .line = line,
    } };
}

/// `fn NAME(` starts a declaration; anything else (`fn a b`) is a call
/// to a command or function named `fn`.
pub fn looksLikeFnDeclaration(self: *Parser) bool {
    const saved = self.save();
    defer self.restore(saved);
    self.advance(); // `fn`
    self.setMode(.expr);
    if (self.tok.tag != .ident) return false;
    self.advance();
    return self.tok.tag == .lparen;
}

pub fn parseFn(self: *Parser) Error!ast.Stmt {
    const line = lineOf(self.tok);
    const decl_start = self.tok.start;
    self.advance(); // `fn`
    self.setMode(.expr);
    if (self.tok.tag != .ident) return self.fail("expected a function name after 'fn'");
    const name = self.tok.text;
    self.advance();
    if (self.tok.tag != .lparen) return self.fail("expected '(' after the function name");
    self.advance();
    var params: std.ArrayList(ast.Param) = .empty;
    while (self.tok.tag != .rparen) {
        if (self.tok.tag != .ident) return self.fail("expected a parameter name");
        const pname = self.tok.text;
        self.advance();
        var default: ?*ast.Expr = null;
        if (self.tok.tag == .assign) {
            self.advance();
            default = try self.parseExpr();
        }
        try params.append(self.arena, .{ .name = pname, .default = default });
        if (self.tok.tag == .comma) {
            self.advance();
            continue;
        }
        break;
    }
    if (self.tok.tag != .rparen) return self.fail("expected ')' to close the parameter list");
    self.advance();
    const body = try self.parseBlock();
    // The next token starts after the closing brace; slicing to it keeps the
    // whole declaration, which the executor stores for later calls.
    const decl_end = self.tok.start;
    return .{ .fn_decl = .{
        .name = name,
        .params = try params.toOwnedSlice(self.arena),
        .body = body,
        .source = self.lex.src[decl_start..decl_end],
        .line = line,
    } };
}

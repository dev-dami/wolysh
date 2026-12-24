//! `test` and `[`. Up to four arguments follow the POSIX argument-count rules;
//! longer expressions use bash's grammar (`!`, `( )`, `-a` binding tighter than
//! `-o`). The operators themselves are in `exec/test_ops.zig`, shared with `[[ ]]`.

const std = @import("std");
const set_options = @import("../shell/set_options.zig");
const linux = @import("../base/os.zig").linux;
const Ctx = @import("../exec/builtin.zig").Ctx;
const test_names = @import("../lang/test_ops.zig");
const test_ops = @import("../exec/test_ops.zig");
const shellmod = @import("../shell/shell.zig");
const sys = @import("../base/sys.zig");

const Shell = shellmod.Shell;

/// `test EXPR`.
pub fn run(ctx: Ctx) u8 {
    return evaluateArgs(ctx, ctx.argv[1..]);
}

/// `[ EXPR ]`.
pub fn runBracket(ctx: Ctx) u8 {
    const args = ctx.argv[1..];
    if (args.len == 0 or !std.mem.eql(u8, args[args.len - 1], "]")) {
        ctx.err("wsh: [: missing `]'\n");
        return 2;
    }
    return evaluateArgs(ctx, args[0 .. args.len - 1]);
}

fn evaluateArgs(ctx: Ctx, args: []const []const u8) u8 {
    var ev = Evaluator{ .sh = ctx.sh, .args = args };
    const result = ev.evaluate() catch {
        ctx.errFmt("wsh: {s}: {s}\n", .{ ctx.argv[0], ev.message() });
        return 2;
    };
    return if (result) 0 else 1;
}

const Evaluator = struct {
    sh: *const Shell,
    args: []const []const u8,
    pos: usize = 0,
    depth: u32 = 0,
    msg_buf: [256]u8 = undefined,
    msg_len: usize = 0,

    const Error = error{Syntax};
    const max_depth = 256;

    fn message(self: *const Evaluator) []const u8 {
        return self.msg_buf[0..self.msg_len];
    }

    fn fail(self: *Evaluator, comptime fmt: []const u8, args: anytype) Error {
        var w = std.Io.Writer.fixed(&self.msg_buf);
        w.print(fmt, args) catch {};
        self.msg_len = w.buffered().len;
        return error.Syntax;
    }

    fn is(self: *const Evaluator, index: usize, text: []const u8) bool {
        return index < self.args.len and std.mem.eql(u8, self.args[index], text);
    }

    fn evaluate(self: *Evaluator) Error!bool {
        const args = self.args;
        switch (args.len) {
            0 => return false,
            1 => return args[0].len != 0,
            2 => return self.two(0),
            3 => return self.three(0),
            4 => {
                if (self.is(0, "!")) return !try self.three(1);
                if (self.is(0, "(") and self.is(3, ")")) return self.two(1);
            },
            else => {},
        }
        const result = try self.disjunction();
        if (self.pos < args.len) {
            const extra = args[self.pos];
            if (extra.len > 0 and extra[0] == '-') return self.fail("syntax error: `{s}' unexpected", .{extra});
            return self.fail("too many arguments", .{});
        }
        return result;
    }

    fn two(self: *Evaluator, i: usize) Error!bool {
        const first = self.args[i];
        if (std.mem.eql(u8, first, "!")) return self.args[i + 1].len == 0;
        if (test_names.isUnaryOp(first)) return self.unaryPrimary(first, self.args[i + 1]);
        return self.fail("{s}: unary operator expected", .{first});
    }

    fn three(self: *Evaluator, i: usize) Error!bool {
        const left = self.args[i];
        const op = self.args[i + 1];
        const right = self.args[i + 2];
        if (test_names.isBinaryOp(op)) return self.binaryPrimary(left, op, right);
        if (std.mem.eql(u8, op, "-a")) return left.len != 0 and right.len != 0;
        if (std.mem.eql(u8, op, "-o")) return left.len != 0 or right.len != 0;
        if (std.mem.eql(u8, left, "!")) return !try self.two(i + 1);
        if (std.mem.eql(u8, left, "(") and std.mem.eql(u8, right, ")")) return op.len != 0;
        return self.fail("{s}: binary operator expected", .{op});
    }

    fn disjunction(self: *Evaluator) Error!bool {
        var value = try self.conjunction();
        while (self.is(self.pos, "-o")) {
            self.pos += 1;
            const rhs = try self.conjunction();
            value = value or rhs;
        }
        return value;
    }

    fn conjunction(self: *Evaluator) Error!bool {
        var value = try self.term();
        while (self.is(self.pos, "-a")) {
            self.pos += 1;
            const rhs = try self.term();
            value = value and rhs;
        }
        return value;
    }

    fn term(self: *Evaluator) Error!bool {
        const args = self.args;
        if (self.pos >= args.len) return self.fail("argument expected", .{});
        if (self.is(self.pos, "!")) {
            var negate = false;
            while (self.is(self.pos, "!")) {
                self.pos += 1;
                negate = !negate;
            }
            return negate != try self.term();
        }
        if (self.is(self.pos, "(")) {
            if (self.depth >= max_depth) return self.fail("expression nested too deeply", .{});
            self.depth += 1;
            defer self.depth -= 1;
            self.pos += 1;
            if (self.pos >= args.len) return self.fail("argument expected", .{});
            const value = try self.disjunction();
            if (self.pos >= args.len) return self.fail("`)' expected", .{});
            if (!self.is(self.pos, ")")) return self.fail("`)' expected, found {s}", .{args[self.pos]});
            self.pos += 1;
            return value;
        }
        const first = args[self.pos];
        if (self.pos + 3 <= args.len and test_names.isBinaryOp(args[self.pos + 1])) {
            const value = try self.binaryPrimary(first, args[self.pos + 1], args[self.pos + 2]);
            self.pos += 3;
            return value;
        }
        if (self.pos + 2 <= args.len and test_names.isUnaryOp(first)) {
            const value = try self.unaryPrimary(first, args[self.pos + 1]);
            self.pos += 2;
            return value;
        }
        self.pos += 1;
        return first.len != 0;
    }

    fn unaryPrimary(self: *Evaluator, op: []const u8, operand: []const u8) Error!bool {
        return test_ops.unary(self.sh, op, operand) catch self.fail("{s}: integer expression expected", .{operand});
    }

    fn binaryPrimary(self: *Evaluator, lhs: []const u8, op: []const u8, rhs: []const u8) Error!bool {
        return test_ops.binary(lhs, op, rhs) catch {
            const bad = if (test_ops.parseInteger(lhs) == null) lhs else rhs;
            return self.fail("{s}: integer expression expected", .{bad});
        };
    }
};

// --- tests -----------------------------------------------------------------

const testing = std.testing;

fn status(sh: *Shell, argv: []const []const u8) u8 {
    const ctx = Ctx{ .sh = sh, .argv = argv, .stderr = -1 };
    return if (std.mem.eql(u8, argv[0], "[")) runBracket(ctx) else run(ctx);
}

fn expectStatus(sh: *Shell, argv: []const []const u8, want: u8) !void {
    const got = status(sh, argv);
    if (got != want) {
        for (argv) |arg| std.debug.print("'{s}' ", .{arg});
        std.debug.print("-> {d}, want {d}\n", .{ got, want });
    }
    try testing.expectEqual(want, got);
}

test "test builtin" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();

    try testing.expectEqual(@as(u8, 0), status(&sh, &.{ "test", "-d", "." }));
    try testing.expectEqual(@as(u8, 1), status(&sh, &.{ "test", "-f", "." }));
    try testing.expectEqual(@as(u8, 0), status(&sh, &.{ "test", "a", "=", "a" }));
    try testing.expectEqual(@as(u8, 0), status(&sh, &.{ "test", "2", "-lt", "10" }));
}

test "test groups, negates and brackets" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();

    const cases = [_]struct { argv: []const []const u8, want: u8 }{
        .{ .argv = &.{ "[", "a", "=", "a", "]" }, .want = 0 },
        .{ .argv = &.{ "[", "-f", ".", "]" }, .want = 1 },
        .{ .argv = &.{ "[", "-d", ".", "]" }, .want = 0 },
        .{ .argv = &.{ "[", "-e", ".", "]" }, .want = 0 },
        .{ .argv = &.{ "[", "-z", "", "]" }, .want = 0 },
        .{ .argv = &.{ "[", "-n", "x", "]" }, .want = 0 },
        .{ .argv = &.{ "[", "-x", "/bin/sh", "]" }, .want = 0 },
        .{ .argv = &.{ "[", "!", "-f", ".", "]" }, .want = 0 },
        .{ .argv = &.{ "test", "a", "=", "a", "-a", "b", "=", "b" }, .want = 0 },
        .{ .argv = &.{ "test", "a", "=", "b", "-a", "b", "=", "b" }, .want = 1 },
        .{ .argv = &.{ "test", "a", "=", "b", "-o", "b", "=", "b" }, .want = 0 },
        .{ .argv = &.{ "test", "!", "a", "=", "b" }, .want = 0 },
        .{ .argv = &.{ "test", "(", "a", "=", "a", ")", "-a", "c", "=", "c" }, .want = 0 },
        .{ .argv = &.{ "test", "(", "a", "=", "b", "-o", "c", "=", "c", ")" }, .want = 0 },
        .{ .argv = &.{ "test", "(", "a", "=", "b", ")", "-o", "c", "=", "c" }, .want = 0 },
        .{ .argv = &.{ "test", "3", "-ge", "3" }, .want = 0 },
        .{ .argv = &.{ "test", "3", "-ne", "3" }, .want = 1 },
        // POSIX: one argument is true when it is non-empty.
        .{ .argv = &.{ "test", "-f" }, .want = 0 },
        .{ .argv = &.{ "test", "" }, .want = 1 },
        .{ .argv = &.{"test"}, .want = 1 },
        .{ .argv = &.{ "[", "a", "=", "a" }, .want = 2 },
        .{ .argv = &.{ "test", "(", "a", "=", "a" }, .want = 2 },
    };
    for (cases) |case| try expectStatus(&sh, case.argv, case.want);
}

test "argument-count rules decide how operands are read" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();

    const cases = [_]struct { argv: []const []const u8, want: u8 }{
        .{ .argv = &.{ "test", "!" }, .want = 0 },
        .{ .argv = &.{ "test", "-n" }, .want = 0 },
        .{ .argv = &.{ "test", "!", "x" }, .want = 1 },
        .{ .argv = &.{ "test", "!", "" }, .want = 0 },
        .{ .argv = &.{ "test", "x", "y" }, .want = 2 },
        .{ .argv = &.{ "test", "!", "=", "x" }, .want = 1 },
        .{ .argv = &.{ "test", "!", "=", "!" }, .want = 0 },
        .{ .argv = &.{ "test", "-n", "=", "-n" }, .want = 0 },
        .{ .argv = &.{ "test", "(", "=", "(" }, .want = 0 },
        .{ .argv = &.{ "test", "-f", "-a", "-f" }, .want = 0 },
        .{ .argv = &.{ "test", "", "-o", "b" }, .want = 0 },
        .{ .argv = &.{ "test", "(", "", ")" }, .want = 1 },
        .{ .argv = &.{ "test", "a", "b", "c" }, .want = 2 },
        .{ .argv = &.{ "test", "!", "a", "=", "a" }, .want = 1 },
        .{ .argv = &.{ "test", "(", "-n", "x", ")" }, .want = 0 },
        .{ .argv = &.{ "test", "a", "b", "c", "d" }, .want = 2 },
        .{ .argv = &.{ "test", "!", "!", "!", "x" }, .want = 1 },
        .{ .argv = &.{ "test", "1", "-lt", "2", "-lt", "3" }, .want = 2 },
        .{ .argv = &.{ "test", "x", "-a", "(", "y", "-o", "", ")" }, .want = 0 },
        .{ .argv = &.{ "test", "", "-o", "", "-o", "x" }, .want = 0 },
        .{ .argv = &.{ "[", "a", "=", "a", "]", "]" }, .want = 2 },
        .{ .argv = &.{ "[", "]", "]" }, .want = 0 },
        .{ .argv = &.{ "[", "]" }, .want = 1 },
    };
    for (cases) |case| try expectStatus(&sh, case.argv, case.want);
}

test "integers, strings, variables and files" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.setVar("set_var", .{ .string = "" });
    try sh.setEnv("SET_ENV", "1");
    sh.options.errexit = true;

    const cases = [_]struct { argv: []const []const u8, want: u8 }{
        .{ .argv = &.{ "test", " 5 ", "-eq", "5" }, .want = 0 },
        .{ .argv = &.{ "test", "+5", "-eq", "5" }, .want = 0 },
        .{ .argv = &.{ "test", "-5", "-lt", "0" }, .want = 0 },
        .{ .argv = &.{ "test", "08", "-eq", "8" }, .want = 0 },
        .{ .argv = &.{ "test", "-9223372036854775808", "-lt", "9223372036854775807" }, .want = 0 },
        .{ .argv = &.{ "test", "abc", "-eq", "1" }, .want = 2 },
        .{ .argv = &.{ "test", "", "-eq", "0" }, .want = 2 },
        .{ .argv = &.{ "test", "0x10", "-eq", "16" }, .want = 2 },
        .{ .argv = &.{ "test", "5 5", "-eq", "5" }, .want = 2 },
        .{ .argv = &.{ "test", "- 5", "-eq", "-5" }, .want = 2 },
        .{ .argv = &.{ "test", "99999999999999999999", "-eq", "1" }, .want = 2 },
        .{ .argv = &.{ "test", "a", "<", "b" }, .want = 0 },
        .{ .argv = &.{ "test", "b", "<", "a" }, .want = 1 },
        .{ .argv = &.{ "test", "B", "<", "a" }, .want = 0 },
        .{ .argv = &.{ "test", "a", ">", "a" }, .want = 1 },
        .{ .argv = &.{ "test", "-v", "set_var" }, .want = 0 },
        .{ .argv = &.{ "test", "-v", "SET_ENV" }, .want = 0 },
        .{ .argv = &.{ "test", "-v", "unset_name" }, .want = 1 },
        .{ .argv = &.{ "test", "-o", "errexit" }, .want = 0 },
        .{ .argv = &.{ "test", "-o", "nounset" }, .want = 1 },
        .{ .argv = &.{ "test", "-o", "bogus" }, .want = 1 },
        .{ .argv = &.{ "test", "-c", "/dev/null" }, .want = 0 },
        .{ .argv = &.{ "test", "-b", "/dev/null" }, .want = 1 },
        .{ .argv = &.{ "test", "-p", "/dev/null" }, .want = 1 },
        .{ .argv = &.{ "test", "-S", "/dev/null" }, .want = 1 },
        .{ .argv = &.{ "test", "-s", "/dev/null" }, .want = 1 },
        .{ .argv = &.{ "test", "-e", "" }, .want = 1 },
        .{ .argv = &.{ "test", "-a", "/" }, .want = 0 },
        .{ .argv = &.{ "test", "-O", "/" }, .want = if (linux.geteuid() == 0) 0 else 1 },
        .{ .argv = &.{ "test", "-t", "99" }, .want = 1 },
        .{ .argv = &.{ "test", "-t", "abc" }, .want = 2 },
        .{ .argv = &.{ "test", "/", "-ef", "/" }, .want = 0 },
        .{ .argv = &.{ "test", "/", "-ef", "/dev" }, .want = 1 },
        .{ .argv = &.{ "test", "/nope", "-ef", "/nope" }, .want = 1 },
        .{ .argv = &.{ "test", "/", "-nt", "/nope" }, .want = 0 },
        .{ .argv = &.{ "test", "/nope", "-nt", "/" }, .want = 1 },
        .{ .argv = &.{ "test", "/nope", "-ot", "/" }, .want = 0 },
        .{ .argv = &.{ "test", "/", "-ot", "/nope" }, .want = 1 },
        .{ .argv = &.{ "test", "/nope", "-nt", "/nope" }, .want = 1 },
        .{ .argv = &.{ "test", "-q", "x" }, .want = 2 },
    };
    for (cases) |case| try expectStatus(&sh, case.argv, case.want);
}

test "errors name the problem" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();

    const cases = [_]struct { args: []const []const u8, message: []const u8 }{
        .{ .args = &.{ "x", "y" }, .message = "x: unary operator expected" },
        .{ .args = &.{ "a", "b", "c" }, .message = "b: binary operator expected" },
        .{ .args = &.{ "a", "b", "c", "d" }, .message = "too many arguments" },
        .{ .args = &.{ "abc", "-eq", "1" }, .message = "abc: integer expression expected" },
        .{ .args = &.{ "1", "-eq", "x" }, .message = "x: integer expression expected" },
        .{ .args = &.{ "-t", "abc" }, .message = "abc: integer expression expected" },
        .{ .args = &.{ "(", "a", "=", "a" }, .message = "`)' expected" },
        .{ .args = &.{ "(", "a", "=", "a", "b" }, .message = "`)' expected, found b" },
        .{ .args = &.{ "1", "-lt", "2", "-lt", "3" }, .message = "syntax error: `-lt' unexpected" },
        .{ .args = &.{ "x", "-a", "y", "-o" }, .message = "argument expected" },
    };
    for (cases) |case| {
        var ev = Evaluator{ .sh = &sh, .args = case.args };
        try testing.expectError(error.Syntax, ev.evaluate());
        try testing.expectEqualStrings(case.message, ev.message());
    }
}

test "integer parsing follows test's rules" {
    try testing.expectEqual(@as(?i64, 5), test_ops.parseInteger(" 5\n"));
    try testing.expectEqual(@as(?i64, -5), test_ops.parseInteger("-5"));
    try testing.expectEqual(@as(?i64, 5), test_ops.parseInteger("+5"));
    try testing.expectEqual(@as(?i64, null), test_ops.parseInteger("+"));
    try testing.expectEqual(@as(?i64, null), test_ops.parseInteger("1_000"));
    try testing.expectEqual(@as(?i64, null), test_ops.parseInteger("--5"));
    try testing.expectEqual(@as(?i64, std.math.minInt(i64)), test_ops.parseInteger("-9223372036854775808"));
}

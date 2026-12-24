const std = @import("std");
const sys = @import("../base/sys.zig");
const ast = @import("../lang/ast.zig");
const expand_mod = @import("../shell/expand.zig");
const shellmod = @import("../shell/shell.zig");
const value = @import("../base/value.zig");
const expression_functions = @import("expression_functions.zig");
const operations = @import("operations.zig");

const Shell = shellmod.Shell;
const Value = value.Value;

pub const Error = expand_mod.Error || std.Io.Writer.Error || error{ CommandNotFound, ExecutionFailed };
pub const CallExecutor = *const fn (*Shell, std.mem.Allocator, []const u8, []const *ast.Expr) Error!Value;

const EvalContext = struct {
    execute_call: CallExecutor,
};

pub fn evaluate(
    sh: *Shell,
    arena: std.mem.Allocator,
    expr: *const ast.Expr,
    execute_call: CallExecutor,
) Error!Value {
    var context = EvalContext{ .execute_call = execute_call };
    return evaluateInner(&context, sh, arena, expr);
}

fn evaluateCallback(context_ptr: *anyopaque, sh: *Shell, arena: std.mem.Allocator, expr: *const ast.Expr) Error!Value {
    const context: *EvalContext = @ptrCast(@alignCast(context_ptr));
    return evaluateInner(context, sh, arena, expr);
}

fn evaluateInner(context: *EvalContext, sh: *Shell, arena: std.mem.Allocator, expr: *const ast.Expr) Error!Value {
    // A call that ended the shell (`exit` in an autoloaded file) stops the
    // rest of the expression too, so a later `$(...)` never runs. The error
    // is silent and unwinds the calls around it as well.
    if (sh.should_exit) return error.ExecutionFailed;
    switch (expr.*) {
        .null_lit => return .none,
        .boolean => |boolean| return Value{ .boolean = boolean },
        .int => |integer| return Value{ .int = integer },
        .float => |float| return Value{ .float = float },
        .string => |word| return Value{ .string = try expand_mod.expandLiteral(sh, arena, word) },
        .ident => |name| return evalIdent(sh, arena, name),
        .list => |items| {
            const out = try arena.alloc(Value, items.len);
            for (items, 0..) |item, index| out[index] = try evaluateInner(context, sh, arena, item);
            return Value{ .list = out };
        },
        .logic => |logic| {
            const lhs = try evaluateInner(context, sh, arena, logic.lhs);
            const take_rhs = switch (logic.op) {
                .and_ => lhs.truthy(),
                .or_ => !lhs.truthy(),
            };
            if (!take_rhs) return Value{ .boolean = lhs.truthy() };
            const rhs = try evaluateInner(context, sh, arena, logic.rhs);
            return Value{ .boolean = rhs.truthy() };
        },
        .un => |unary| {
            const operand = try evaluateInner(context, sh, arena, unary.operand);
            return switch (unary.op) {
                .not => Value{ .boolean = !operand.truthy() },
                .neg => operations.negate(operand) catch |err| switch (err) {
                    error.NotANumber => reportNotANumber(sh, arena, operand),
                    else => |other| other,
                },
            };
        },
        .bin => |binary| {
            const lhs = try evaluateInner(context, sh, arena, binary.lhs);
            const rhs = try evaluateInner(context, sh, arena, binary.rhs);
            return operations.binary(arena, binary.op, lhs, rhs) catch |err| switch (err) {
                error.NotANumber => reportNotANumber(sh, arena, operations.nonNumber(lhs, rhs)),
                else => |other| other,
            };
        },
        .call => |call| {
            if (try expression_functions.evaluate(sh, arena, call.callee, call.args, context, &evaluateCallback)) |result| {
                return result;
            }
            return context.execute_call(sh, arena, call.callee, call.args);
        },
        .index => |indexing| {
            const target = try evaluateInner(context, sh, arena, indexing.target);
            const key = try evaluateInner(context, sh, arena, indexing.index);
            return expression_functions.indexValue(sh, arena, target, key);
        },
    }
}

fn reportNotANumber(sh: *Shell, arena: std.mem.Allocator, operand: Value) Error {
    const text = operand.renderAlloc(arena) catch |err| return err;
    sys.writeStr(sh.default_err, "wsh: not a number: '");
    sys.writeStr(sh.default_err, text);
    sys.writeStr(sh.default_err, "'\n");
    return error.ExecutionFailed;
}

const builtin_names = [_][]const u8{ "status", "pid", "cwd", "host", "argv", "env" };

/// True when a bare name in an expression refers to something: a built-in
/// name, a shell variable or an environment variable.
pub fn isBound(sh: *const Shell, name: []const u8) bool {
    for (builtin_names) |builtin_name| {
        if (std.mem.eql(u8, name, builtin_name)) return true;
    }
    return sh.getVar(name) != null or sh.getEnv(name) != null;
}

fn evalIdent(sh: *Shell, arena: std.mem.Allocator, name: []const u8) Error!Value {
    // The lexer passes `${...}` through as its inner text: `let n = ${#a[@]}`.
    if (!isPlainName(name)) {
        const braced = try std.mem.concat(arena, u8, &.{ "${", name, "}" });
        return Value{ .string = try expand_mod.expandLiteral(sh, arena, braced) };
    }
    if (std.mem.eql(u8, name, "status")) return Value{ .int = sh.last_status };
    if (std.mem.eql(u8, name, "pid")) return Value{ .int = sh.pid };
    if (std.mem.eql(u8, name, "cwd")) return Value{ .string = try arena.dupe(u8, sh.cwd) };
    if (std.mem.eql(u8, name, "host")) return Value{ .string = try arena.dupe(u8, sh.hostname) };
    if (std.mem.eql(u8, name, "argv")) {
        const out = try arena.alloc(Value, sh.positional.len);
        for (sh.positional, 0..) |argument, index| out[index] = Value{ .string = try arena.dupe(u8, argument) };
        return Value{ .list = out };
    }
    if (std.mem.eql(u8, name, "env")) {
        var out: std.ArrayList(Value) = .empty;
        var iterator = sh.env.iterator();
        while (iterator.next()) |entry| {
            const pair = try std.fmt.allocPrint(arena, "{s}={s}", .{ entry.key_ptr.*, entry.value_ptr.* });
            try out.append(arena, Value{ .string = pair });
        }
        return Value{ .list = try out.toOwnedSlice(arena) };
    }

    if (sh.getVar(name)) |result| return result;
    if (sh.getEnv(name)) |environment| return Value{ .string = try arena.dupe(u8, environment) };
    return .none;
}

fn isPlainName(name: []const u8) bool {
    if (name.len == 0 or !(std.ascii.isAlphabetic(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

pub fn isFunction(name: []const u8) bool {
    return expression_functions.isFunction(name);
}

pub fn misuse(words: []const []const u8) ?[]const u8 {
    for (words, 0..) |word, index| {
        if (index == 0) continue;
        const open = std.mem.indexOfScalar(u8, word, '(') orelse continue;
        const close = std.mem.lastIndexOfScalar(u8, word, ')') orelse continue;
        if (close <= open) continue;
        const name = word[0..open];
        if (!isFunction(name)) continue;
        for (word[close + 1 ..]) |character| {
            if (character != ' ' and character != 0x09) return null;
        }
        return name;
    }
    return null;
}

pub fn reportMisuse(sh: *Shell, name: []const u8) void {
    var buf: [320]u8 = undefined;
    const message = std.fmt.bufPrint(&buf,
        \\wsh: '{s}' is an expression function, not a command.
        \\     try: let result = {s}(...)
        \\
    , .{ name, name }) catch return;
    sys.writeStr(sh.default_err, message);
}

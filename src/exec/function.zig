const std = @import("std");
const ast = @import("../lang/ast.zig");
const expand_mod = @import("../shell/expand.zig");
const parser_mod = @import("../lang/parser.zig");
const shellmod = @import("../shell/shell.zig");
const sys = @import("../base/sys.zig");
const value = @import("../base/value.zig");
const strict = @import("../shell/strict.zig");

const Shell = shellmod.Shell;
const Value = value.Value;

pub const Error = expand_mod.Error || std.Io.Writer.Error || error{ CommandNotFound, ExecutionFailed };

pub const Runtime = struct {
    evaluate: *const fn (*Shell, std.mem.Allocator, *const ast.Expr) Error!Value,
    expression_error: *const fn (*Shell, anyerror) u8,
    run_statements: *const fn (*Shell, []const ast.Stmt) u8,
};

pub fn run(
    sh: *Shell,
    name: []const u8,
    function: *Shell.Function,
    argv: []const []const u8,
    runtime: *const Runtime,
) u8 {
    if (sh.call_depth >= Shell.max_call_depth) {
        sys.writeStr(sh.default_err, "wsh: maximum function call depth reached\n");
        return 1;
    }

    function.retain();
    defer function.release();
    const stmts = function.parsed orelse parse(sh, function) orelse return 2;
    if (stmts.len == 0) return 0;

    const declaration = switch (stmts[0]) {
        .fn_decl => |*decl| decl,
        else => return 0,
    };

    // `$0` keeps naming the shell/script; only the positional parameters are
    // the function's.
    const saved_return = sh.return_pending;
    const saved_code = sh.return_code;
    const saved_line = sh.current_line;
    const saved_notice = sh.notice_line;
    if (declaration.line != 0) sh.notice_line = declaration.line;
    sh.beginScope() catch return 1;
    const saved_positional = sh.pushPositional(if (argv.len > 1) argv[1..] else &.{});
    sh.return_pending = false;
    sh.call_depth += 1;
    defer {
        sh.call_depth -= 1;
        sh.endScope();
        sh.popPositional(saved_positional);
        sh.return_pending = saved_return;
        sh.return_code = saved_code;
        sh.current_line = saved_line;
        sh.notice_line = saved_notice;
    }
    sh.pushFrame(name, saved_line, function.file) catch return 1;
    defer sh.popFrame();
    // Declared after the block above so it runs first: the RETURN trap still
    // sees the function's parameters.
    const saved_traps = strict.enterFunction(sh);
    defer strict.leaveFunction(sh, saved_traps);

    if (bindParams(sh, declaration, argv, runtime)) |code| return code;

    const status = runtime.run_statements(sh, declaration.body.stmts);
    if (sh.return_pending) {
        sh.last_status = sh.return_code;
        return sh.return_code;
    }
    return status;
}

/// Binds each parameter to its argument, its default or "". Returns the exit
/// status to stop with when a default fails or the shell is out of memory.
noinline fn bindParams(sh: *Shell, declaration: *const ast.FnDecl, argv: []const []const u8, runtime: *const Runtime) ?u8 {
    for (declaration.params, 0..) |param, index| {
        const arg_index = index + 1;
        if (arg_index < argv.len) {
            sh.setLocal(param.name, .{ .string = argv[arg_index] }) catch return 1;
        } else if (param.default) |default| {
            const result = runtime.evaluate(sh, sh.scratch(), default) catch |err| return runtime.expression_error(sh, err);
            sh.setLocal(param.name, result) catch return 1;
        } else {
            sh.setLocal(param.name, .{ .string = "" }) catch return 1;
        }
    }
    return null;
}

/// The function's statements, kept for its next call. A syntax error is
/// reported and not kept, so every call reports it.
noinline fn parse(sh: *Shell, function: *Shell.Function) ?[]const ast.Stmt {
    // Numbering from the definition's own line keeps `$LINENO` meaningful.
    var parser = parser_mod.Parser.initAt(function.parsed_arena.allocator(), function.source, function.line);
    const program = parser.parseProgram() catch {
        reportSyntaxError(sh, &parser);
        _ = function.parsed_arena.reset(.free_all);
        return null;
    };
    function.parsed = program.stmts;
    return program.stmts;
}

noinline fn reportSyntaxError(sh: *Shell, parser: *const parser_mod.Parser) void {
    var message_buffer: [512]u8 = undefined;
    const message = parser.message(&message_buffer);
    var line: [640]u8 = undefined;
    const text = std.fmt.bufPrint(&line, "wsh: {s}\n", .{message}) catch message;
    sys.writeStr(sh.default_err, text);
}

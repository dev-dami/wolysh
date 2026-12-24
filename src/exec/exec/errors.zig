//! Reports what went wrong in a statement, and with which status.

const std = @import("std");
const sys = @import("../../base/sys.zig");
const parser_mod = @import("../../lang/parser.zig");
const shellmod = @import("../../shell/shell.zig");
const arith = @import("../../shell/arith.zig");
const value = @import("../../base/value.zig");
const strict = @import("../../shell/strict.zig");

const Shell = shellmod.Shell;
const Value = value.Value;

pub fn reportSyntaxError(sh: *Shell, p: *const parser_mod.Parser) void {
    var buf: [512]u8 = undefined;
    const msg = p.message(&buf);
    var line: [640]u8 = undefined;
    const text = std.fmt.bufPrint(&line, "wsh: {s}\n", .{msg}) catch msg;
    sys.writeStr(sh.default_err, text);
}

// --- statements -------------------------------------------------------------

pub fn setLine(sh: *Shell, line: u32) void {
    if (line != 0) sh.current_line = line;
}

/// A failed `let` or `env` statement counts as a failed command for `set -e`
/// and the ERR trap.
pub fn statementFailed(sh: *Shell, status: u8) u8 {
    strict.commandDone(sh, status);
    return status;
}

/// An error in one of wsh's own statements (`let x = ...`): reported, but
/// the Bash rule that a failed arithmetic expansion ends a script does not
/// apply.
pub fn nativeError(sh: *Shell, err: anyerror) u8 {
    const exiting = sh.should_exit;
    const status = exprError(sh, err);
    if (!exiting and (err == error.InvalidArithmetic or err == error.DivisionByZero)) sh.should_exit = false;
    return status;
}

pub fn exprError(sh: *Shell, err: anyerror) u8 {
    switch (err) {
        error.CommandNotFound => return 127,
        error.OutOfMemory => {
            sys.writeStr(sh.default_err, "wsh: out of memory\n");
            return 1;
        },
        error.InvalidArithmetic, error.DivisionByZero => {
            const detail = arith.takeErrorMessage() orelse
                if (err == error.DivisionByZero) "division by zero" else "arithmetic syntax error";
            var buf: [1100]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "wsh: {s}\n", .{detail}) catch "wsh: arithmetic error\n";
            sys.writeStr(sh.default_err, msg);
            // As in Bash, a failed arithmetic expansion ends a script.
            if (!sh.interactive) {
                sh.should_exit = true;
                sh.exit_code = 1;
            }
            return 1;
        },
        error.UnterminatedSubstitution => {
            sys.writeStr(sh.default_err, "wsh: unterminated substitution\n");
            return 2;
        },
        error.SubstitutionFailed => {
            sys.writeStr(sh.default_err, "wsh: command substitution failed\n");
            return 1;
        },
        error.ExecutionFailed => return 1,
        error.BadSubstitution, error.UnboundVariable => return expansionFailed(sh),
        error.ReadonlyVariable => {
            sys.writeStr(sh.default_err, "wsh: readonly variable\n");
            return 1;
        },
        error.BraceExpansionTooLarge => {
            sys.writeStr(sh.default_err, "wsh: brace expansion: too many words\n");
            return 1;
        },
        else => {
            var buf: [160]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "wsh: {s}\n", .{@errorName(err)}) catch "wsh: error\n";
            sys.writeStr(sh.default_err, msg);
            return 2;
        },
    }
}

/// A failed `${...}` (its message already printed) aborts the command, and a
/// non-interactive shell exits with status 1, as a bash script does.
fn expansionFailed(sh: *Shell) u8 {
    if (!sh.interactive) {
        sh.should_exit = true;
        sh.exit_code = 1;
    }
    return 1;
}

pub fn reportReadonly(sh: *Shell, name: []const u8) void {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "wsh: {s}: readonly variable\n", .{name}) catch return;
    sys.writeStr(sh.default_err, msg);
}

pub fn statusFromValue(v: Value) u8 {
    return switch (v) {
        .int => |n| @intCast(@mod(n, 256)),
        .boolean => |b| if (b) 0 else 1,
        .string => |s| blk: {
            // `return "2"` is as reasonable as `return 2`.
            const text = std.mem.trim(u8, s, " \t");
            if (std.fmt.parseInt(i64, text, 10)) |n| {
                break :blk @intCast(@mod(n, 256));
            } else |_| {}
            break :blk if (s.len == 0) 0 else 1;
        },
        else => 0,
    };
}

/// A failed `((` or `[[` evaluation, worded like bash:
/// `((: 1/0 : division by 0 (error token is "0 ")`.
pub fn arithFailed(sh: *Shell, name: []const u8, err: anyerror) u8 {
    switch (err) {
        error.InvalidArithmetic, error.DivisionByZero => {
            const detail = arith.takeErrorMessage() orelse "arithmetic syntax error";
            var buf: [1100]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "wsh: {s}: {s}\n", .{ name, detail }) catch "wsh: arithmetic error\n";
            sys.writeStr(sh.default_err, msg);
            return 1;
        },
        else => return exprError(sh, err),
    }
}

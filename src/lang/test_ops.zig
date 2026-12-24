//! The names of the operators that `test`, `[` and `[[ ]]` know. The parser
//! needs only the names; `exec/test_ops.zig` applies them.

const std = @import("std");

pub fn isUnaryOp(op: []const u8) bool {
    if (op.len != 2 or op[0] != '-') return false;
    return std.mem.indexOfScalar(u8, "abcdefghknoprstuvwxzGLNOS", op[1]) != null;
}

pub fn isBinaryOp(op: []const u8) bool {
    const ops = [_][]const u8{ "=", "==", "!=", "<", ">", "-nt", "-ot", "-ef", "-eq", "-ne", "-lt", "-le", "-gt", "-ge" };
    for (ops) |candidate| {
        if (std.mem.eql(u8, op, candidate)) return true;
    }
    return false;
}

pub fn isIntegerOp(op: []const u8) bool {
    const ops = [_][]const u8{ "-eq", "-ne", "-lt", "-le", "-gt", "-ge" };
    for (ops) |candidate| {
        if (std.mem.eql(u8, op, candidate)) return true;
    }
    return false;
}

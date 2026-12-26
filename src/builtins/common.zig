//! Small helpers the builtins share: the bad-option report and the sorted name
//! list.

const std = @import("std");
const Ctx = @import("../exec/builtin.zig").Ctx;

/// Reports `-X: invalid option` and the usage line, as Bash does, and gives the
/// status 2 the caller returns.
pub fn badOption(ctx: Ctx, name: []const u8, letter: u8, usage: []const u8) u8 {
    ctx.errFmt("wsh: {s}: -{c}: invalid option\n", .{ name, letter });
    ctx.err(usage);
    return 2;
}

/// Reports `-X: option requires an argument` and the usage line; the status 2.
pub fn missingArg(ctx: Ctx, name: []const u8, letter: u8, usage: []const u8) u8 {
    ctx.errFmt("wsh: {s}: -{c}: option requires an argument\n", .{ name, letter });
    ctx.err(usage);
    return 2;
}

/// The status a builtin returns after an allocation failed.
pub fn outOfMemory(ctx: Ctx) u8 {
    ctx.errFmt("wsh: {s}: out of memory\n", .{ctx.argv[0]});
    return 1;
}

pub fn sortNames(names: [][]const u8) void {
    std.mem.sort([]const u8, names, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
}

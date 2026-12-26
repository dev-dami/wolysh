//! Small helpers the builtins share: the reports of a bad option and
//! of a failed allocation.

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

//! What the `session` command and its parts share.

const std = @import("std");
const state = @import("../state.zig");

const Context = state.Context;

pub const usage =
    \\usage: session new NAME
    \\       session ls [--json]
    \\       session exec NAME [--] command...
    \\       session attach NAME      (detach with Ctrl-\ then d)
    \\       session kill NAME
    \\
;

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn usageError(ctx: Context) u8 {
    ctx.err(usage);
    return 2;
}

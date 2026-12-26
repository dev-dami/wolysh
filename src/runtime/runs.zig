//! `run`: background commands that outlive the caller and keep every byte
//! of their output.
//!
//! `run -d` needs no daemon. The caller forks a detached supervisor, which
//! forks the worker in its own process group with stdout and stderr on one
//! append-only `output.log`, writes `meta.json`, waits, and records the exit
//! status. The supervisor holds an exclusive `flock` on the run directory
//! for as long as it lives, so a reader can tell a running run from one whose
//! supervisor died (`lost`) without trusting a pid that may have been reused.
//! Only a supervisor ever holds that lock: sweeps and `run rm` serialise on
//! a lock on the runs directory and just probe a run's lock, so they never
//! make a dead run look live. `run kill` also checks that the supervisor in
//! the meta data is still that process before it signals the group.
//! Every other subcommand reads or signals through the files directly.

const std = @import("std");
const state = @import("state.zig");
const common = @import("runs/common.zig");
const start_mod = @import("runs/start.zig");
const wait_mod = @import("runs/wait.zig");
const logs_mod = @import("runs/logs.zig");
const manage = @import("runs/manage.zig");

const Context = state.Context;

const usage = common.usage;
const start = start_mod.start;
const wait = wait_mod.wait;
const logs = logs_mod.logs;
const status = manage.status;
const kill = manage.kill;
const remove = manage.remove;

pub const default_ttl_s = common.default_ttl_s;
pub const Meta = common.Meta;
pub const State = common.State;
pub const Run = common.Run;
pub const loadAll = common.loadAll;
pub const sweep = common.sweep;
pub const keepOnly = start_mod.keepOnly;

/// `run ...`: `argv[0]` is the command name.
pub fn command(ctx: Context, argv: []const []const u8) u8 {
    if (argv.len < 2) {
        ctx.err(usage);
        return 2;
    }
    const sub = argv[1];
    const rest = argv[2..];
    if (std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "-h")) {
        ctx.out(usage);
        return 0;
    }
    if (std.mem.eql(u8, sub, "status")) return status(ctx, rest);
    if (std.mem.eql(u8, sub, "wait")) return wait(ctx, rest);
    if (std.mem.eql(u8, sub, "logs")) return logs(ctx, rest);
    if (std.mem.eql(u8, sub, "kill")) return kill(ctx, rest);
    if (std.mem.eql(u8, sub, "rm")) return remove(ctx, rest);
    if (sub.len != 0 and sub[0] == '-') return start(ctx, argv[1..]);
    ctx.errFmt("wsh: run: {s}: unknown subcommand\n", .{sub});
    ctx.err(usage);
    return 2;
}

test {
    _ = @import("runs/common.zig");
    _ = @import("runs/start.zig");
    _ = @import("runs/wait.zig");
    _ = @import("runs/logs.zig");
    _ = @import("runs/manage.zig");
}

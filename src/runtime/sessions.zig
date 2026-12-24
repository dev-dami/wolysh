//! `session`: named shells that outlive the caller.
//!
//! The daemon forks one host process per session and routes requests to it.
//! `session exec` passes the caller's stdin, stdout and stderr along with the
//! request, so the command reads and writes them directly with no copying,
//! and the host replies with the exit status on the caller's connection.
//! `session attach` gives the host a pseudo-terminal for the rest of its life
//! and runs the line editor on it. A relay process copies bytes between the
//! terminal and the attached caller, keeps the newest output while nobody is
//! attached, and replays it on the next attach, so a detached foreground
//! command keeps running, as in tmux.

const state = @import("state.zig");
const common = @import("sessions/common.zig");
const client = @import("sessions/client.zig");
const host_mod = @import("sessions/host.zig");

const Context = state.Context;

const usage = common.usage;
const eql = common.eql;
const usageError = common.usageError;
const new = client.new;
const list = client.list;
const killSession = client.killSession;
const execIn = client.execIn;
const attach = client.attach;

pub const Prompt = host_mod.Prompt;
pub const host = host_mod.host;

/// Default idle lifetime of a session: 12 hours, or `WSH_SESSION_TTL` seconds.
pub const default_ttl_s: i64 = 12 * 3600;

pub fn command(ctx: Context, argv: []const []const u8) u8 {
    if (argv.len < 2) return usageError(ctx);
    const sub = argv[1];
    const rest = argv[2..];
    if (eql(sub, "--help") or eql(sub, "-h")) {
        ctx.out(usage);
        return 0;
    }
    if (eql(sub, "new")) return new(ctx, rest);
    if (eql(sub, "ls")) return list(ctx, rest);
    if (eql(sub, "exec")) return execIn(ctx, rest);
    if (eql(sub, "attach")) return attach(ctx, rest);
    if (eql(sub, "kill")) return killSession(ctx, rest);
    ctx.errFmt("wsh: session: {s}: unknown subcommand\n", .{sub});
    return usageError(ctx);
}

test {
    _ = @import("sessions/common.zig");
    _ = @import("sessions/client.zig");
    _ = @import("sessions/frames.zig");
    _ = @import("sessions/relay.zig");
    _ = @import("sessions/host.zig");
}

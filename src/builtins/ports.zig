//! `ports`: prints the listening sockets that `context/ports.zig` finds.

const std = @import("std");
const Ctx = @import("../exec/builtin.zig").Ctx;
const ports = @import("../context/ports.zig");

fn writeRow(ctx: Ctx, listener: ports.Listener) void {
    var buf: [64]u8 = undefined;
    var pid_text_buf: [16]u8 = undefined;
    const pid_text = if (listener.pid == 0) "?" else std.fmt.bufPrint(&pid_text_buf, "{d}", .{listener.pid}) catch "?";
    const name = if (listener.comm.len == 0) "?" else listener.comm;
    ctx.out(std.fmt.bufPrint(&buf, "{d: <6}{s: <8}", .{ listener.port, pid_text }) catch return);
    // On its own, because an executable's name can be longer than any buffer
    // worth keeping here.
    ctx.out(name);
    ctx.out("\n");
}

/// `ports [PORT...]`: every listening socket, or only the ports named. A port
/// that names nothing listening exits 1, so `ports 3000` is a usable test.
pub fn run(ctx: Ctx) u8 {
    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const listening = ports.listeners(arena) catch {
        ctx.err("wsh: ports: cannot read the socket table\n");
        return 1;
    };

    if (ctx.argv.len == 1) {
        for (listening) |listener| writeRow(ctx, listener);
        return 0;
    }

    var any = false;
    for (ctx.argv[1..]) |argument| {
        const port = std.fmt.parseInt(u16, argument, 10) catch {
            ctx.errFmt("wsh: ports: {s}: not a port\n", .{argument});
            return 2;
        };
        for (listening) |listener| {
            if (listener.port != port) continue;
            writeRow(ctx, listener);
            any = true;
        }
    }
    return if (any) 0 else 1;
}

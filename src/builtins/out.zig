//! `out`: questions about command output, answered by `query/log_query.zig`.
//! Input is stdin, a file (`--file`), or a background run's log (`--run`),
//! which is found here.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const fs = @import("../base/fs.zig");
const Ctx = @import("../exec/builtin.zig").Ctx;
const log_args = @import("../query/log_args.zig");
const log_query = @import("../query/log_query.zig");
const agent_state = @import("../runtime/state.zig");

const Allocator = std.mem.Allocator;

pub const usage = log_args.usage;

pub fn run(ctx: Ctx) u8 {
    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const call = log_query.Call{ .gpa = ctx.sh.gpa, .argv = ctx.argv, .stdin = ctx.stdin, .stdout = ctx.stdout, .stderr = ctx.stderr };
    var opts = switch (log_query.parse(call, arena)) {
        .status => |status| return status,
        .options => |options| options,
    };
    if (opts.run) |name| opts.file = findLog(ctx, call, arena, name) orelse return 2;
    return log_query.answer(call, arena, opts);
}

fn findLog(ctx: Ctx, call: log_query.Call, arena: Allocator, name: []const u8) ?[]const u8 {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null or std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) {
        log_args.fail(call, &.{ name, ": invalid run name" });
        return null;
    }
    const path = runLogPath(arena, ctx.sh.getEnv("XDG_RUNTIME_DIR"), name) catch return null;
    if (!fs.exists(path)) {
        log_args.fail(call, &.{ name, ": no such run (no log at ", path, ")" });
        return null;
    }
    return path;
}

/// Where background run `name` keeps its output. This must stay in step
/// with the runs feature (`run -d --name NAME -- command`), which owns the
/// layout: the state directory is `$XDG_RUNTIME_DIR/wsh` when
/// `XDG_RUNTIME_DIR` is set and is a directory, else `/tmp/wsh-<uid>`, and a
/// run's output is `<state>/runs/<name>/output.log`.
fn runLogPath(arena: Allocator, runtime_dir: ?[]const u8, name: []const u8) Allocator.Error![:0]u8 {
    const dir = try agent_state.dirPathFrom(arena, runtime_dir);
    return std.mem.concatWithSentinel(arena, u8, &.{ dir, "/runs/", name, "/output.log" }, 0);
}

test "run logs live under the runtime directory or /tmp" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try std.testing.expectEqualStrings("/tmp/wsh/runs/test/output.log", try runLogPath(arena, "/tmp", "test"));
    const fallback = try std.fmt.allocPrint(arena, "/tmp/wsh-{d}/runs/test/output.log", .{linux.getuid()});
    try std.testing.expectEqualStrings(fallback, try runLogPath(arena, "/definitely/not/a/dir", "test"));
    try std.testing.expectEqualStrings(fallback, try runLogPath(arena, null, "test"));
    try std.testing.expectEqualStrings(fallback, try runLogPath(arena, "", "test"));
}

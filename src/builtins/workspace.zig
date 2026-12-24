//! `workspace`: what the project around the current directory is, as the
//! shell already sees it for completion. The detection and its cache live in
//! `workspace.zig`, so the block and Tab never disagree.

const std = @import("std");
const builtins = @import("builtins.zig");
const workspace = @import("../context/workspace.zig");

const Ctx = builtins.Ctx;

const usage =
    \\usage: workspace
    \\
    \\Prints the project around the current directory: the root detection
    \\stopped at, its git branch, and the scripts, build steps, compose
    \\services, make targets and Python virtualenv it holds.
    \\
;

pub fn run(ctx: Ctx) u8 {
    for (ctx.argv[1..]) |arg| {
        if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            ctx.out(usage);
            return 0;
        }
        ctx.errFmt("wsh: workspace: unexpected argument: {s}\n", .{arg});
        ctx.err(usage);
        return 2;
    }

    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Steps come from the same source as Tab (build.zig read as text, or
    // `zig build -l` under `workspace_exec`), cached per `build.zig`. Asked
    // for by name, so a running listing is waited for longer than Tab does.
    _ = workspace.zigStepsWithin(ctx.sh, workspace.builtin_wait_ms) catch {};
    const project = workspace.current(ctx.sh) catch {
        ctx.err("wsh: workspace: out of memory\n");
        return 1;
    };
    if (!project.found) {
        ctx.errFmt("wsh: workspace: no project markers above {s}\n", .{ctx.sh.cwd});
        return 1;
    }
    const text = workspace.summary(arena, project.*) catch {
        ctx.err("wsh: workspace: out of memory\n");
        return 1;
    };
    ctx.out(text);
    return 0;
}

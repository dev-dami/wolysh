//! `funcsave NAME...`: writes each function's source to `NAME.wsh` in the
//! first directory of the function path, where autoloading finds it again
//! (see `autoload.zig`). The text is what `declare -f NAME` prints.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const builtins = @import("builtins.zig");
const options = @import("options.zig");
const autoload = @import("../shell/autoload.zig");
const fs = @import("../base/fs.zig");
const atomic_file = @import("../base/atomic_file.zig");

const Ctx = builtins.Ctx;

const usage = "wsh: funcsave: usage: funcsave [-d DIR] NAME [NAME ...]\n";

pub fn run(ctx: Ctx) u8 {
    var target: ?[]const u8 = null;
    var parser = options.Parser.init(ctx.argv, "d:");
    while (true) {
        switch (parser.next()) {
            .end => break,
            .invalid, .missing => |c| {
                ctx.errFmt("wsh: funcsave: -{c}: invalid option\n", .{c});
                ctx.err(usage);
                return 2;
            },
            .option => target = parser.optarg,
        }
    }
    const operands = parser.rest();
    if (operands.len == 0) {
        ctx.err(usage);
        return 2;
    }

    const arena = ctx.sh.scratch();
    const dir = target orelse (autoload.firstDir(ctx.sh, arena) catch return 1) orelse {
        ctx.err("wsh: funcsave: no function directory (set wsh_function_path or HOME)\n");
        return 1;
    };
    if (dir.len == 0) {
        ctx.err("wsh: funcsave: empty directory name\n");
        return 1;
    }

    var status: u8 = 0;
    var wrote = false;
    for (operands) |name| {
        if (!save(ctx, arena, dir, name)) status = 1 else wrote = true;
    }
    if (wrote) ctx.sh.autoload.invalidate(ctx.sh.gpa);
    return status;
}

fn save(ctx: Ctx, arena: std.mem.Allocator, dir: []const u8, name: []const u8) bool {
    const source = ctx.sh.getFunc(name) orelse {
        ctx.errFmt("wsh: funcsave: {s}: not a function\n", .{name});
        return false;
    };
    if (name.len == 0 or name[0] == '.' or std.mem.indexOfScalar(u8, name, '/') != null) {
        ctx.errFmt("wsh: funcsave: {s}: not a valid file name\n", .{name});
        return false;
    }
    makeDirs(arena, dir) catch return false;
    const path = std.fmt.allocPrintSentinel(arena, "{s}/{s}.wsh", .{ dir, name }, 0) catch return false;
    const text = if (source.len == 0 or source[source.len - 1] == '\n')
        source
    else
        std.mem.concat(arena, u8, &.{ source, "\n" }) catch return false;
    if (!atomic_file.writeAtomicMode(arena, path, text, 0o644)) {
        ctx.errFmt("wsh: funcsave: {s}: cannot write\n", .{path});
        return false;
    }
    return true;
}

/// `mkdir -p`.
fn makeDirs(arena: std.mem.Allocator, dir: []const u8) !void {
    const z = try arena.dupeZ(u8, dir);
    if (fs.isDir(z)) return;
    var end: usize = 1;
    while (end < z.len) : (end += 1) {
        if (z[end] != '/') continue;
        z[end] = 0;
        _ = linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o755);
        z[end] = '/';
    }
    _ = linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o755);
}

const testing = std.testing;
const Shell = @import("../shell/shell.zig").Shell;

test "funcsave writes the source and refuses a non-function" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.defineFunc("greet", "greet() { echo hi; }");

    var dir_buf: [96]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "/tmp/wsh-funcsave-test-{d}", .{linux.getpid()});
    var file_buf: [128]u8 = undefined;
    const file = try std.fmt.bufPrintZ(&file_buf, "{s}/greet.wsh", .{dir});
    defer {
        _ = linux.unlink(file.ptr);
        var z: [96:0]u8 = undefined;
        @memcpy(z[0..dir.len], dir);
        z[dir.len] = 0;
        _ = linux.rmdir(&z);
    }

    const ok = run(.{ .sh = &sh, .argv = &.{ "funcsave", "-d", dir, "greet" }, .stderr = -1 });
    try testing.expectEqual(@as(u8, 0), ok);
    const data = (try fs.readFileAlloc(testing.allocator, file, 4096)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("greet() { echo hi; }\n", data);

    const bad = run(.{ .sh = &sh, .argv = &.{ "funcsave", "-d", dir, "missing" }, .stderr = -1 });
    try testing.expectEqual(@as(u8, 1), bad);
}

test "funcsave does not follow a symlinked NAME.wsh" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.defineFunc("greet", "greet() { echo hi; }");

    var dir_buf: [96]u8 = undefined;
    const dir = try std.fmt.bufPrint(&dir_buf, "/tmp/wsh-funcsave-link-{d}", .{linux.getpid()});
    var link_buf: [128]u8 = undefined;
    const link = try std.fmt.bufPrintZ(&link_buf, "{s}/greet.wsh", .{dir});
    var victim_buf: [128]u8 = undefined;
    const victim = try std.fmt.bufPrintZ(&victim_buf, "{s}/victim", .{dir});
    defer {
        _ = linux.unlink(link.ptr);
        _ = linux.unlink(victim.ptr);
        var z: [96:0]u8 = undefined;
        @memcpy(z[0..dir.len], dir);
        z[dir.len] = 0;
        _ = linux.rmdir(&z);
    }
    var dz: [96:0]u8 = undefined;
    @memcpy(dz[0..dir.len], dir);
    dz[dir.len] = 0;
    _ = linux.mkdir(&dz, 0o755);
    try testing.expect(fs.writeFile(victim, "precious\n"));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.symlink(victim.ptr, link.ptr)));

    const rc = run(.{ .sh = &sh, .argv = &.{ "funcsave", "-d", dir, "greet" }, .stderr = -1 });
    try testing.expectEqual(@as(u8, 0), rc);
    const data = (try fs.readFileAlloc(testing.allocator, victim, 4096)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("precious\n", data);
}

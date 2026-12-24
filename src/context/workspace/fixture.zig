//! Projects on disk for the tests here.

const std = @import("std");
const linux = @import("../../base/os.zig").linux;
const fs = @import("../../base/fs.zig");
const sys = @import("../../base/sys.zig");
const shellmod = @import("../../shell/shell.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const testing = std.testing;

/// A fresh directory under /tmp for one test, so fixtures never collide with
/// the repository or with each other.
pub fn scratch(arena: Allocator, name: []const u8) ![]const u8 {
    const base = try std.fmt.allocPrint(arena, "/tmp/wsh-ws-{d}-{s}", .{ sys.getpid(), name });
    removeTree(arena, base);
    try makeDirs(arena, base);
    return base;
}

pub fn makeDirs(arena: Allocator, path: []const u8) !void {
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const z = try arena.dupeZ(u8, path[0..i]);
        _ = linux.mkdir(z.ptr, 0o755);
    }
}

pub fn fixture(arena: Allocator, dir: []const u8, name: []const u8, text: []const u8) !void {
    const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name });
    try makeDirs(arena, std.fs.path.dirname(path) orelse dir);
    if (!fs.writeFile(try arena.dupeZ(u8, path), text)) return error.WriteFailed;
}

/// Sets a path's mtime to `sec` seconds past the epoch. A test that needs two
/// looks to differ must set the times itself: a second write can land in the
/// same filesystem timestamp tick under load, and a sleep only makes that rarer.
pub fn setMtime(arena: Allocator, path: []const u8, sec: i64) !void {
    const z = try arena.dupeZ(u8, path);
    const times = [2]linux.timespec{
        .{ .sec = sec, .nsec = 0 },
        .{ .sec = sec, .nsec = 0 },
    };
    if (linux.errno(linux.utimensat(linux.AT.FDCWD, z.ptr, &times, 0)) != .SUCCESS) return error.SetMtimeFailed;
}

pub fn removeTree(arena: Allocator, path: []const u8) void {
    const z = arena.dupeZ(u8, path) catch return;
    if (fs.openDir(z)) |handle| {
        var dir = handle;
        defer dir.close();
        while (dir.next()) |entry| {
            const child = std.fmt.allocPrint(arena, "{s}/{s}", .{ path, entry.name }) catch continue;
            if (entry.kind == .dir) removeTree(arena, child) else _ = fs.removeFile(arena.dupeZ(u8, child) catch continue);
        }
    }
    _ = linux.rmdir(z.ptr);
}

/// A shell whose `cwd` is `dir`, with nothing in its environment.
pub fn shellAt(dir: []const u8) !Shell {
    var sh = try Shell.initBare(testing.allocator);
    errdefer sh.deinit();
    testing.allocator.free(sh.cwd);
    sh.cwd = try testing.allocator.dupe(u8, dir);
    return sh;
}

/// A project whose `build.zig` names `sparkle`, and a fake `zig` on PATH
/// that runs `body` (shell) before listing `sparkle` and `glow`.
pub fn slowZigProject(arena: Allocator, name: []const u8, body: []const u8) !struct { root: []const u8, bin: []const u8 } {
    const root = try scratch(arena, name);
    try fixture(arena, root, "build.zig",
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.step("sparkle", "Make it shine");
        \\}
        \\
    );
    const bin = try scratch(arena, try std.fmt.allocPrint(arena, "{s}bin", .{name}));
    try fixture(arena, bin, "zig", try std.fmt.allocPrint(arena, "#!/bin/sh\n{s}\necho '  sparkle   Make it shine'\necho '  glow   Extra'\n", .{body}));
    const zig_path = try std.fmt.allocPrintSentinel(arena, "{s}/zig", .{bin}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(linux.AT.FDCWD, zig_path.ptr, 0o755)));
    return .{ .root = root, .bin = bin };
}

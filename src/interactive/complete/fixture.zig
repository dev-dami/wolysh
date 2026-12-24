//! What the tests of this folder share.

const std = @import("std");
const os = @import("../../base/os.zig");
const fs = @import("../../base/fs.zig");
const sys = @import("../../base/sys.zig");

const linux = os.linux;

/// Makes `count` empty files `f0`.. in a scratch directory and removes them.
pub const BigDir = struct {
    name: [64]u8 = undefined,
    path: []const u8 = "",
    count: usize = 0,
    prefix: []const u8 = "f",

    pub fn init(self: *BigDir, tag: []const u8, count: usize) !void {
        self.path = try std.fmt.bufPrint(&self.name, "zig-cache-live-{s}-{d}", .{ tag, sys.getpid() });
        var z: [96]u8 = undefined;
        const dir = try std.fmt.bufPrintZ(&z, "{s}", .{self.path});
        _ = linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o700);
        self.count = count;
        for (0..count) |i| {
            const f = try std.fmt.bufPrintZ(&z, "{s}/{s}{d}", .{ self.path, self.prefix, i });
            const rc = linux.openat(linux.AT.FDCWD, f.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o600);
            if (linux.errno(rc) == .SUCCESS) _ = linux.close(@intCast(rc));
        }
    }

    pub fn deinit(self: *BigDir) void {
        var z: [96]u8 = undefined;
        for (0..self.count) |i| {
            if (std.fmt.bufPrintZ(&z, "{s}/{s}{d}", .{ self.path, self.prefix, i })) |f| _ = fs.removeFile(f) else |_| {}
        }
        if (std.fmt.bufPrintZ(&z, "{s}", .{self.path})) |d| _ = linux.unlinkat(linux.AT.FDCWD, d.ptr, linux.AT.REMOVEDIR) else |_| {}
    }
};

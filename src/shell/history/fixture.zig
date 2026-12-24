//! What the tests of this folder share.

const std = @import("std");
const linux = @import("../../base/os.zig").linux;
const fs = @import("../../base/fs.zig");
const sys = @import("../../base/sys.zig");

/// Points a test repository's HEAD at `branch` (detached when empty), through
/// a new file as git does.
pub fn checkout(head: [:0]const u8, branch: []const u8) !void {
    var buf: [128]u8 = undefined;
    const text = if (branch.len == 0)
        try std.fmt.bufPrint(&buf, "0123456789abcdef0123456789abcdef01234567\n", .{})
    else
        try std.fmt.bufPrint(&buf, "ref: refs/heads/{s}\n", .{branch});
    var lock_buf: [640]u8 = undefined;
    const lock = try std.fmt.bufPrintZ(&lock_buf, "{s}.lock", .{head});
    if (!fs.writeFile(lock, text)) return error.WriteFailed;
    if (linux.errno(linux.renameat(linux.AT.FDCWD, lock.ptr, linux.AT.FDCWD, head.ptr)) != .SUCCESS) return error.WriteFailed;
}

/// A scratch directory for a file test, removed with its files.
pub const TestDir = struct {
    dir_buf: [128]u8 = undefined,
    path_buf: [192]u8 = undefined,
    dir: []const u8 = "",

    pub fn init(self: *TestDir, name: []const u8) !void {
        self.dir = try std.fmt.bufPrint(&self.dir_buf, "zig-cache-history-{s}-{d}", .{ name, sys.getpid() });
        var z_buf: [160]u8 = undefined;
        const z = try std.fmt.bufPrintZ(&z_buf, "{s}", .{self.dir});
        _ = linux.mkdirat(linux.AT.FDCWD, z.ptr, 0o700);
    }

    pub fn file(self: *TestDir, name: []const u8) ![]const u8 {
        return std.fmt.bufPrint(&self.path_buf, "{s}/{s}", .{ self.dir, name });
    }

    pub fn deinit(self: *TestDir, names: []const []const u8) void {
        var buf: [192]u8 = undefined;
        for (names) |name| if (std.fmt.bufPrintZ(&buf, "{s}/{s}", .{ self.dir, name })) |p| {
            _ = fs.removeFile(p);
        } else |_| {};
        if (std.fmt.bufPrintZ(&buf, "{s}", .{self.dir})) |top| _ = linux.unlinkat(linux.AT.FDCWD, top.ptr, linux.AT.REMOVEDIR) else |_| {}
    }
};

pub fn testMillis() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

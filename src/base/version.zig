//! Version numbers.

const std = @import("std");

/// Compares dotted version numbers (`0.10.0` is newer than `0.9.2`). A
/// part that is not a number counts as zero.
pub fn compareVersions(a: []const u8, b: []const u8) std.math.Order {
    var left = std.mem.splitScalar(u8, a, '.');
    var right = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const l = left.next();
        const r = right.next();
        if (l == null and r == null) return .eq;
        const x = std.fmt.parseInt(u64, l orelse "0", 10) catch 0;
        const y = std.fmt.parseInt(u64, r orelse "0", 10) catch 0;
        if (x != y) return std.math.order(x, y);
    }
}

const testing = std.testing;

test "versions compare by number" {
    try testing.expectEqual(std.math.Order.gt, compareVersions("0.10.0", "0.9.2"));
    try testing.expectEqual(std.math.Order.eq, compareVersions("0.7.0", "0.7"));
    try testing.expectEqual(std.math.Order.lt, compareVersions("0.6.0", "0.7.0"));
}

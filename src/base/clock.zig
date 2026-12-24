//! The time, and waiting for it.

const std = @import("std");
const linux = @import("../os.zig").linux;

/// Milliseconds since the Unix epoch.
pub fn nowMs() i64 {
    var time: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.REALTIME, &time)) != .SUCCESS) return 0;
    return @as(i64, @intCast(time.sec)) * 1000 + @divTrunc(@as(i64, @intCast(time.nsec)), std.time.ns_per_ms);
}

/// Milliseconds on the monotonic clock, for timeouts.
pub fn monotonicMs() i64 {
    var time: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &time)) != .SUCCESS) return 0;
    return @as(i64, @intCast(time.sec)) * 1000 + @divTrunc(@as(i64, @intCast(time.nsec)), std.time.ns_per_ms);
}

/// A monotonic deadline `ms` from now that never lands early. `monotonicMs`
/// truncates, so the reading can trail the real clock by under 1 ms; the
/// extra millisecond keeps `timeout` from ending before the full duration.
pub fn deadlineAfterMs(ms: i64) i64 {
    return monotonicMs() + ms + 1;
}

pub fn sleepMs(ms: u64) void {
    var req = linux.timespec{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    while (linux.errno(linux.nanosleep(&req, &req)) == .INTR) {}
}

test "a deadline is never earlier than the full duration" {
    var i: usize = 0;
    while (i < 2000) : (i += 1) {
        var start: linux.timespec = undefined;
        _ = linux.clock_gettime(.MONOTONIC, &start);
        const deadline = deadlineAfterMs(3);
        const start_ns = @as(i128, start.sec) * std.time.ns_per_s + start.nsec;
        try std.testing.expect(@as(i128, deadline) * std.time.ns_per_ms >= start_ns + 3 * std.time.ns_per_ms);
    }
}

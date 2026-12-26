//! How much of the main thread's stack is left, so commands that nest too
//! deeply are refused with a message instead of crashing the shell.

const std = @import("std");
const linux = @import("os.zig").linux;

/// The address below which `nearlyFull` refuses. The highest address means
/// "not read yet", so the limit is only read once something is run.
var floor: usize = std.math.maxInt(usize);

/// The end of the stack: it starts with the environment's strings, which
/// count towards the limit too. 0 (the unit tests) turns the check off.
var top: usize = 0;

/// Called once by `main`, with the environment the kernel passed.
pub fn begin(environ: [*:null]const ?[*:0]const u8) void {
    top = @frameAddress();
    var index: usize = 0;
    while (environ[index]) |entry| : (index += 1) top = @max(top, @intFromPtr(entry) + std.mem.len(entry));
}

/// `ulimit -s` changed the limit: it is read again.
pub fn limitChanged() void {
    floor = std.math.maxInt(usize);
}

pub inline fn nearlyFull() bool {
    return @frameAddress() < floor and belowFloor(@frameAddress());
}

noinline fn belowFloor(address: usize) bool {
    if (floor == std.math.maxInt(usize)) floor = readFloor();
    return address < floor;
}

fn readFloor() usize {
    if (top == 0) return 0;
    var limit: linux.rlimit = undefined;
    if (linux.errno(linux.getrlimit(.STACK, &limit)) != .SUCCESS) return 0;
    return floorFor(top, std.math.cast(usize, limit.cur) orelse return 0);
}

/// Leaves room for what a refused level has already begun and for the
/// largest frames that nest nothing (a builtin, starting a program).
fn floorFor(end: usize, size: usize) usize {
    return end -| (size - @min(size, std.math.clamp(size / 8, 20 * 1024, 128 * 1024)));
}

test "the floor follows the limit and leaves a margin" {
    const end = 1 << 40;
    try std.testing.expectEqual(end - 44 * 1024, floorFor(end, 64 * 1024));
    try std.testing.expectEqual(end - 896 * 1024, floorFor(end, 1024 * 1024));
    try std.testing.expectEqual(0, floorFor(end, std.math.maxInt(usize)));
}

//! Traps, and the signals waiting for them.

const std = @import("std");
const os = @import("../../base/os.zig");
const proc = @import("../../base/proc.zig");
const strict = @import("../strict.zig");
const shell = @import("../shell.zig");

const linux = os.linux;

const debug_trap = shell.Shell.debug_trap;
const err_trap = shell.Shell.err_trap;
const exit_trap = shell.Shell.exit_trap;
const max_signal = shell.Shell.max_signal;
const return_trap = shell.Shell.return_trap;
const trap_count = shell.Shell.trap_count;
const Shell = shell.Shell;

/// Bit `N` is set when signal `N + 1` arrives. Written only from a signal
/// handler, which is why it is a lock-free atomic rather than shell state.
var trap_pending: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

/// Handler installed for every trapped signal. Must stay async-signal-safe:
/// it only sets a bit for `Shell.runPendingTraps` to pick up later.
pub fn trapHandler(sig: linux.SIG) callconv(.c) void {
    const number = @intFromEnum(sig);
    if (number >= 1 and number <= Shell.max_signal) {
        _ = trap_pending.fetchOr(@as(u64, 1) << @intCast(number - 1), .monotonic);
    }
}

pub fn signalPending(sig: u32) bool {
    return trap_pending.load(.monotonic) & (@as(u64, 1) << @intCast(sig - 1)) != 0;
}

/// Forgets a caught signal that has not been handled yet.
pub fn discardPendingSignal(sig: u32) void {
    _ = trap_pending.fetchAnd(~(@as(u64, 1) << @intCast(sig - 1)), .monotonic);
}

/// `id` is a signal number or one of `exit_trap`, `debug_trap`,
/// `err_trap` and `return_trap`.
pub fn setTrap(self: *Shell, id: u32, handler: []const u8) !void {
    if (id >= trap_count) return error.InvalidSignal;
    // Children reaped while no CHLD trap existed are not owed a run, as
    // in Bash, which only counts a child it reaps with a trap in place.
    if (id == @intFromEnum(linux.SIG.CHLD) and self.traps[id] == null) _ = proc.takeReapedCount();
    self.putTrap(id, try self.gpa.dupe(u8, handler));
}

pub fn getTrap(self: *const Shell, id: u32) ?[]const u8 {
    if (id >= trap_count) return null;
    return self.traps[id];
}

pub fn clearTrap(self: *Shell, id: u32) bool {
    const old = self.takeTrap(id) orelse return false;
    self.gpa.free(old);
    return true;
}

/// Removes a handler and hands its ownership to the caller.
pub fn takeTrap(self: *Shell, id: u32) ?[]const u8 {
    if (id >= trap_count) return null;
    const old = self.traps[id];
    self.traps[id] = null;
    return old;
}

/// Installs a handler the shell's allocator already owns.
pub fn putTrap(self: *Shell, id: u32, owned: []const u8) void {
    std.debug.assert(id < trap_count);
    if (self.traps[id]) |old| self.gpa.free(old);
    self.traps[id] = owned;
}

/// Runs handlers for signals caught since the last call. Safe to call
/// between statements.
pub fn runPendingTraps(self: *Shell) void {
    const bits = trap_pending.swap(0, .monotonic);
    if (bits == 0) return;
    var sig: u32 = 1;
    while (sig <= max_signal) : (sig += 1) {
        const bit: u6 = @intCast(sig - 1);
        if ((bits >> bit) & 1 == 0) continue;
        if (sig == @intFromEnum(linux.SIG.CHLD) and self.getTrap(sig) != null) {
            // Bash reaps every exited child in its SIGCHLD handler and
            // runs the trap once for each; here background children are
            // reaped now, and the kernel's coalesced signal is expanded
            // to one run per child reaped since the last run.
            //
            // The pending bit is cleared before each reap, so an exit that
            // lands after the bit was taken is reaped and counted here
            // and its own bit is dropped by the next round, not left to
            // run the fallback a second time for the same child. Traps
            // run only after the rounds, so a trap that starts children
            // cannot keep them going.
            var runs: u32 = 0;
            while (true) {
                discardPendingSignal(sig);
                self.reapJobs();
                runs += proc.takeReapedCount();
                if (!signalPending(sig)) break;
            }
            const late = proc.lateChildSignal();
            if (runs == 0 and !late) runs = 1;
            while (runs > 0) : (runs -= 1) strict.signalArrived(self, sig);
            continue;
        }
        strict.signalArrived(self, sig);
    }
}

/// True when an EXIT, ERR, DEBUG or RETURN trap is set: a nested subshell
/// then needs its own process boundary, which drops those traps.
pub fn hasScopedTraps(self: *const Shell) bool {
    return self.traps[exit_trap] != null or self.traps[err_trap] != null or
        self.traps[debug_trap] != null or self.traps[return_trap] != null;
}

test "traps are stored and cleared by signal number" {
    const a = std.testing.allocator;
    var sh = try Shell.initBare(a);
    defer sh.deinit();

    try sh.setTrap(2, "echo interrupted");
    try std.testing.expectEqualStrings("echo interrupted", sh.getTrap(2).?);
    try std.testing.expect(sh.clearTrap(2));
    try std.testing.expect(sh.getTrap(2) == null);
    try sh.setTrap(Shell.exit_trap, "echo bye");
    const taken = sh.takeTrap(Shell.exit_trap).?;
    defer a.free(taken);
    try std.testing.expectEqualStrings("echo bye", taken);
    try std.testing.expect(sh.getTrap(Shell.exit_trap) == null);
    try std.testing.expectError(error.InvalidSignal, sh.setTrap(Shell.trap_count, "x"));
}

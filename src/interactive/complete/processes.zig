//! Signals and processes, for `kill` and the like.

const std = @import("std");
const os = @import("../../base/os.zig");
const fs = @import("../../base/fs.zig");
const proc = @import("../../base/proc.zig");
const match_mod = @import("../../context/completion/match.zig");
const candidates_mod = @import("../../context/completion/candidates.zig");

const linux = os.linux;
const Allocator = std.mem.Allocator;

const wordMatches = match_mod.wordMatches;
const Notes = candidates_mod.Notes;
const note = candidates_mod.note;
const quote = candidates_mod.quote;
const eql = candidates_mod.eql;

/// Signal names, as `-TERM` after `kill` (`prefix` "-") or `TERM` after
/// `kill -s`, described by their numbers.
pub fn completeSignals(arena: Allocator, word: []const u8, prefix: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    var number: u32 = 1;
    while (number < 32) : (number += 1) {
        const signal_name = proc.signalName(number);
        if (signal_name.len == 0 or std.ascii.isDigit(signal_name[0]) or eql(signal_name, "SIG")) continue;
        const text = try std.fmt.allocPrint(arena, "{s}{s} ", .{ prefix, signal_name });
        if (!wordMatches(std.mem.trimEnd(u8, text, " "), word)) continue;
        try items.append(arena, text);
        try note(arena, notes, text, try std.fmt.allocPrint(arena, "signal {d}", .{number}));
    }
}

pub const Process = struct { pid: []const u8, name: []const u8 };

/// The `Name:` and real `Uid:` fields of a `/proc/PID/status` file.
pub fn parseProcStatus(text: []const u8) struct { name: []const u8, uid: ?u32, kernel: bool } {
    var name: []const u8 = "";
    var uid: ?u32 = null;
    var kernel = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Name:")) {
            name = std.mem.trim(u8, line["Name:".len..], " \t");
        } else if (std.mem.startsWith(u8, line, "Uid:")) {
            var fields = std.mem.tokenizeAny(u8, line["Uid:".len..], " \t");
            uid = std.fmt.parseInt(u32, fields.next() orelse "", 10) catch null;
        } else if (std.mem.startsWith(u8, line, "PPid:")) {
            // Kernel threads are children of kthreadd, process 2.
            kernel = eql(std.mem.trim(u8, line["PPid:".len..], " \t"), "2");
        } else if (std.mem.startsWith(u8, line, "Kthread:")) {
            kernel = eql(std.mem.trim(u8, line["Kthread:".len..], " \t"), "1");
        }
    }
    return .{ .name = name, .uid = uid, .kernel = kernel };
}

/// The processes of the current user, from /proc, without kernel threads.
fn ownProcesses(arena: Allocator) ![]const Process {
    if (os.is_darwin) {
        var own: std.ArrayList(Process) = .empty;
        for (try linux.processes(arena)) |process| {
            if (process.uid != linux.getuid() or process.zombie or process.comm().len == 0) continue;
            try own.append(arena, .{ .pid = try std.fmt.allocPrint(arena, "{d}", .{process.pid}), .name = try arena.dupe(u8, process.comm()) });
        }
        return own.items;
    }
    var dir = fs.openDir("/proc") orelse return &.{};
    defer dir.close();
    const me = linux.getuid();
    var out: std.ArrayList(Process) = .empty;
    while (dir.next()) |entry| {
        if (std.mem.indexOfNone(u8, entry.name, "0123456789") != null) continue;
        const path = try std.fmt.allocPrintSentinel(arena, "/proc/{s}/status", .{entry.name}, 0);
        const text = (fs.readFileAlloc(arena, path, 4096) catch null) orelse continue;
        const status = parseProcStatus(text);
        if (status.uid != me or status.name.len == 0 or status.kernel or eql(entry.name, "2")) continue;
        try out.append(arena, .{ .pid = try arena.dupe(u8, entry.name), .name = status.name });
    }
    return out.items;
}

/// `kill` takes process ids, described by their names, as fish shows them;
/// `pkill` and the like take the names.
pub fn completeProcesses(arena: Allocator, word: []const u8, what: enum { pids, names }, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    for (try ownProcesses(arena)) |process| {
        switch (what) {
            .pids => {
                if (!wordMatches(process.pid, word) and !(match_mod.scan.match_mode != .prefix and wordMatches(process.name, word))) continue;
                const text = try std.mem.concat(arena, u8, &.{ process.pid, " " });
                try items.append(arena, text);
                try note(arena, notes, text, process.name);
            },
            .names => {
                if (!wordMatches(process.name, word)) continue;
                try items.append(arena, try std.mem.concat(arena, u8, &.{ try quote(arena, process.name), " " }));
            },
        }
    }
}

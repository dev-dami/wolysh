//! What a shell reads before its first command: scripts, settings, config.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const sys = @import("../base/sys.zig");
const shellmod = @import("../shell/shell.zig");
const exec = @import("../exec/exec.zig");
const fs = @import("../base/fs.zig");
const universal = @import("../shell/universal.zig");
const config = @import("../interactive/config.zig");

const Shell = shellmod.Shell;

const setupPaths = config.setupPaths;
const loadUserSettings = config.loadUserSettings;

/// `parseArgs` needs an allocator only for the positional list; the process
/// arena is not available here, so the arguments are copied into a small
/// leak-free page-backed list that lives as long as the process.
pub fn gpaOf(argv: []const [:0]const u8) std.mem.Allocator {
    _ = argv;
    return std.heap.smp_allocator;
}

/// Increments and exports `SHLVL`; a missing or malformed value counts as 0.
pub fn bumpShellLevel(sh: *Shell) !void {
    const current = std.mem.trim(u8, sh.getEnv("SHLVL") orelse "", " \t");
    var level = (std.fmt.parseInt(i64, current, 10) catch 0) +| 1;
    if (level < 0) level = 0;
    if (level >= 1000) {
        var warn: [96]u8 = undefined;
        sys.writeStr(2, std.fmt.bufPrint(&warn, "wsh: warning: shell level ({d}) too high, resetting to 1\n", .{level}) catch "");
        level = 1;
    }
    var buf: [24]u8 = undefined;
    try sh.setEnv("SHLVL", try std.fmt.bufPrint(&buf, "{d}", .{level}));
}

/// `--rcfile FILE` replaces the configuration file of an interactive shell.
pub fn useRcFile(sh: *Shell, gpa: std.mem.Allocator, path: []const u8) bool {
    if (!sh.interactive) return true;
    const z = gpa.dupeZ(u8, path) catch return false;
    defer gpa.free(z);
    if (!sys.canAccess(z, 4)) {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "wsh: {s}: cannot read the configuration file\n", .{path}) catch "wsh: cannot read the configuration file\n";
        sys.writeStr(2, msg);
    }
    sh.config_path = gpa.dupe(u8, path) catch return false;
    return true;
}

/// `-i` with a command or a script: read the configuration as an interactive
/// shell would, then run.
pub fn loadInteractiveConfig(sh: *Shell, gpa: std.mem.Allocator, no_config: bool) void {
    setupPaths(sh, gpa) catch {};
    if (!no_config) {
        // Before the configuration, so that it can override them.
        universal.sync(sh);
        loadUserSettings(sh);
    }
}

const ScriptProblem = struct { text: []const u8, status: u8 };

/// Why a script file cannot be run, worded and numbered as Bash does it.
pub fn scriptProblem(gpa: std.mem.Allocator, path: []const u8) ?ScriptProblem {
    const z = gpa.dupeZ(u8, path) catch return null;
    defer gpa.free(z);
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, z.ptr, 0, .{ .TYPE = true }, &st);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        // A directory on the way that cannot be searched is not a missing file.
        .ACCES => return .{ .text = "Permission denied", .status = 126 },
        else => return .{ .text = "No such file or directory", .status = 127 },
    }
    if (st.mode & linux.S.IFMT == linux.S.IFDIR) return .{ .text = "Is a directory", .status = 126 };
    if (linux.errno(linux.access(z.ptr, linux.R_OK)) != .SUCCESS) return .{ .text = "Permission denied", .status = 126 };
    return null;
}

pub fn readWholeFile(gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    const z = gpa.dupeZ(u8, path) catch return null;
    defer gpa.free(z);
    return fs.readFileAlloc(gpa, z, 32 << 20) catch null orelse null;
}

pub fn readAllStdin(gpa: std.mem.Allocator) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = sys.readSome(0, &buf) orelse break;
        if (n == 0) break;
        out.appendSlice(gpa, buf[0..n]) catch return null;
    }
    return out.toOwnedSlice(gpa) catch null;
}

// --- interactive shell ------------------------------------------------------

/// Turns inherited `BASH_FUNC_name%%` entries (from `export -f`) back into
/// functions, still marked as exported. The entries leave the environment.
pub fn importExportedFunctions(sh: *Shell, gpa: std.mem.Allocator) void {
    const prefix = "BASH_FUNC_";
    const suffix = "%%";
    var keys: std.ArrayList([]const u8) = .empty;
    defer {
        for (keys.items) |key| gpa.free(key);
        keys.deinit(gpa);
    }
    var it = sh.env.keyIterator();
    while (it.next()) |key| {
        if (!std.mem.startsWith(u8, key.*, prefix) or !std.mem.endsWith(u8, key.*, suffix)) continue;
        const copy = gpa.dupe(u8, key.*) catch return;
        keys.append(gpa, copy) catch {
            gpa.free(copy);
            return;
        };
    }
    for (keys.items) |key| {
        const name = key[prefix.len .. key.len - suffix.len];
        const definition = gpa.dupe(u8, sh.getEnv(key) orelse "") catch return;
        defer gpa.free(definition);
        _ = sh.unsetEnv(key);
        if (name.len == 0 or !std.mem.startsWith(u8, definition, "()")) continue;
        if (exec.importFunction(sh, name, definition)) sh.exportFunc(name) catch {};
    }
}

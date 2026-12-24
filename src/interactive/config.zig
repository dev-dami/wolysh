//! Loads the user's settings and configuration file.

const std = @import("std");
const sys = @import("../base/sys.zig");
const shellmod = @import("../shell/shell.zig");
const exec = @import("../exec/exec.zig");
const fs = @import("../base/fs.zig");
const settings = @import("../shell/settings.zig");

const Shell = shellmod.Shell;

pub fn setupPaths(sh: *Shell, gpa: std.mem.Allocator) !void {
    // From the incoming environment, before the universal store or the config
    // can export XDG_CONFIG_HOME or HOME: `wsh config` resolves it the same way.
    if (settingsPath(sh)) |p| {
        if (sh.settings_path.len != 0) sh.gpa.free(sh.settings_path);
        sh.settings_path = p;
    }
    const home = sh.getEnv("HOME") orelse return;

    const config_dir = sh.getEnv("XDG_CONFIG_HOME") orelse
        try std.fmt.allocPrint(gpa, "{s}/.config", .{home});
    // `--rcfile` has already chosen the file.
    if (sh.config_path.len == 0) sh.config_path = try std.fmt.allocPrint(gpa, "{s}/wsh/config", .{config_dir});

    const data_dir = sh.getEnv("XDG_DATA_HOME") orelse
        try std.fmt.allocPrint(gpa, "{s}/.local/share", .{home});
    sh.history_path = try std.fmt.allocPrint(gpa, "{s}/wsh/history", .{data_dir});
    sh.feedback_path = try std.fmt.allocPrint(gpa, "{s}/wsh/history.feedback", .{data_dir});
}

fn loadConfig(sh: *Shell) void {
    if (sh.config_path.len == 0) return;
    const z = sh.gpa.dupeZ(u8, sh.config_path) catch return;
    defer sh.gpa.free(z);
    // A config that is over the limit or cannot be read in full is skipped:
    // running a truncated prefix could leave half a setting in force.
    const data = fs.readRegularChecked(sh.gpa, z, settings.max_config_bytes) catch |err| {
        switch (err) {
            error.OutOfMemory => {},
            error.NotRegular => sys.writeStr(2, "wsh: config: the file is not a regular file; not running it\n"),
            error.TooLarge => sys.writeStr(2, "wsh: config: file is too large (over 16 MiB); not running it\n"),
            error.Unreadable => sys.writeStr(2, "wsh: config: cannot read the file in full; not running it\n"),
        }
        return;
    };
    defer sh.gpa.free(data);
    _ = exec.runSource(sh, data);
    sh.last_status = 0;
    sh.applyConfig();
}

/// The config, then `settings.wsh`. The settings path is fixed from the
/// environment first, so a config that changes XDG_CONFIG_HOME or HOME cannot
/// redirect it: `wsh config` resolves the path the same way.
pub fn loadUserSettings(sh: *Shell) void {
    loadConfig(sh);
    if (sh.settings_path.len != 0) loadSettings(sh, sh.settings_path);
}

fn settingsPath(sh: *Shell) ?[:0]u8 {
    if (sh.getEnv("XDG_CONFIG_HOME")) |d| return std.fmt.allocPrintSentinel(sh.gpa, "{s}/wsh/" ++ settings.settings_file, .{d}, 0) catch null;
    if (sh.getEnv("HOME")) |h| return std.fmt.allocPrintSentinel(sh.gpa, "{s}/.config/wsh/" ++ settings.settings_file, .{h}, 0) catch null;
    return null;
}

/// Applies `settings.wsh`, which `wsh config set` writes, after the config so
/// its values win. The file is parsed, never run: only `let NAME = '...'`
/// lines for known settings are accepted, and anything else skips the whole
/// file with a warning, as does a file that cannot be read in full or is not
/// a regular file.
fn loadSettings(sh: *Shell, path: [:0]const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data = fs.readRegularChecked(arena, path, settings.max_config_bytes) catch |err| {
        switch (err) {
            error.OutOfMemory => {},
            error.NotRegular => sys.writeStr(2, "wsh: config: settings.wsh is not a regular file; not loading it\n"),
            error.TooLarge => sys.writeStr(2, "wsh: config: settings.wsh is too large (over 16 MiB); not loading it\n"),
            error.Unreadable => sys.writeStr(2, "wsh: config: cannot read settings.wsh in full; not loading it\n"),
        }
        return;
    };
    if (data.len == 0) return;
    const parsed = switch (settings.parseSettings(arena, data) catch return) {
        .ok => |o| o,
        .bad_line => |n| {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "wsh: config: settings.wsh line {d} is not a line wsh config writes; not loading it\n", .{n}) catch return;
            sys.writeStr(2, msg);
            return;
        },
    };
    // A name from a newer wsh skips only its own line.
    for (parsed.unknown) |u| {
        var buf: [256]u8 = undefined;
        // A name longer than the buffer is cut with an ellipsis, not dropped.
        const shown = if (u.name.len > 120) u.name[0..120] else u.name;
        const dots = if (u.name.len > 120) "..." else "";
        const msg = std.fmt.bufPrint(&buf, "wsh: config: settings.wsh sets unknown setting '{s}{s}'; skipping it\n", .{ shown, dots }) catch continue;
        sys.writeStr(2, msg);
    }
    // A known name with a value `wsh config set` would refuse is skipped too.
    for (parsed.invalid) |u| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "wsh: config: settings.wsh sets an invalid value for '{s}'; skipping it\n", .{u.name}) catch continue;
        sys.writeStr(2, msg);
    }
    for (settings.all, parsed.values) |s, v| {
        const text = v orelse continue;
        sh.setVar(s.name(), .{ .string = text }) catch return;
    }
    sh.applyConfig();
}

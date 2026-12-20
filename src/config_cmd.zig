//! `wsh config`: lists, reads and changes the interactive settings without
//! starting a shell, the text counterpart of fish's `fish_config`.
//!
//! The settings come from `settings.zig`. Values are read from the config
//! file's top-level `let NAME = value` lines only; the file is never run, so
//! a value set inside an `if`, a function or a sourced file is not seen and
//! the output says so. `set` and `unset` change only the exact `let NAME = literal` line they own
//! (anything else, such as a shared line or one inside a block, is left alone:
//! `set` appends and `unset` refuses) and rewrite the file through a temporary
//! file and `rename`, keeping a symlinked config pointing where it did.

const std = @import("std");
const linux = std.os.linux;
const fs = @import("fs.zig");
const sys = @import("sys.zig");
const history = @import("history.zig");
const state = @import("agent/state.zig");
const settings = @import("settings.zig");

const Allocator = std.mem.Allocator;
const Envp = [*:null]const ?[*:0]const u8;

const usage =
    \\usage: wsh config [list]
    \\       wsh config get NAME
    \\       wsh config set NAME VALUE
    \\       wsh config unset NAME
    \\       wsh config path
    \\       wsh config edit
    \\
    \\Shows and changes the interactive settings in the configuration file.
    \\
    \\  list    every setting with its value, default and meaning (the default)
    \\  get     the effective value of one setting
    \\  set     write `let NAME = VALUE` to the file, replacing an earlier line
    \\  unset   remove the setting from the file, so the default applies
    \\  path    the configuration file's path
    \\  edit    open the file in $VISUAL or $EDITOR (vi when neither is set)
    \\
    \\Only top-level `let NAME = value` lines are read. A value set inside an
    \\`if`, a function or a sourced file may differ from what is shown.
    \\
;

const computed_note = "value is not a plain literal; it may be computed when the config runs";

pub fn main(gpa: Allocator, args: []const [:0]const u8, envp: Envp) u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    return dispatch(arena, args, envp) catch fail("out of memory");
}

fn fail(message: []const u8) u8 {
    sys.writeStr(2, "wsh: config: ");
    sys.writeStr(2, message);
    sys.writeStr(2, "\n");
    return 1;
}

fn usageError(arena: Allocator, comptime format: []const u8, args: anytype) u8 {
    const message = std.fmt.allocPrint(arena, format, args) catch "bad arguments";
    sys.writeStr(2, "wsh: config: ");
    sys.writeStr(2, message);
    sys.writeStr(2, "\n");
    return 2;
}

fn dispatch(arena: Allocator, args: []const [:0]const u8, envp: Envp) Allocator.Error!u8 {
    const sub: []const u8 = if (args.len > 0) args[0] else "list";
    const rest: []const [:0]const u8 = if (args.len > 0) args[1..] else args;
    if (eql(sub, "-h") or eql(sub, "--help") or eql(sub, "help")) {
        sys.writeStr(1, usage);
        return 0;
    }
    const path = try configPath(arena, envp) orelse return fail("cannot find the configuration file: HOME is not set");

    if (eql(sub, "list")) {
        if (rest.len != 0) return usageError(arena, "list takes no arguments", .{});
        return list(arena, path);
    }
    if (eql(sub, "path")) {
        if (rest.len != 0) return usageError(arena, "path takes no arguments", .{});
        sys.writeStr(1, path);
        sys.writeStr(1, "\n");
        return 0;
    }
    if (eql(sub, "edit")) {
        if (rest.len != 0) return usageError(arena, "edit takes no arguments", .{});
        return edit(arena, path, envp);
    }
    if (eql(sub, "get") or eql(sub, "unset")) {
        if (rest.len != 1) return usageError(arena, "usage: wsh config {s} NAME", .{sub});
        const setting = try knownSetting(arena, rest[0]) orelse return 2;
        return if (eql(sub, "get")) get(arena, path, setting) else unsetValue(arena, path, setting);
    }
    if (eql(sub, "set")) {
        if (rest.len != 2) return usageError(arena, "usage: wsh config set NAME VALUE", .{});
        const setting = try knownSetting(arena, rest[0]) orelse return 2;
        if (settings.validate(setting, rest[1])) |problem| {
            return usageError(arena, "{s}", .{try problem.message(setting, arena, rest[1])});
        }
        return setValue(arena, path, setting, rest[1]);
    }
    return usageError(arena, "unknown subcommand '{s}'; try `wsh config --help`", .{sub});
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Looks `name` up, or reports the unknown name with the closest match.
fn knownSetting(arena: Allocator, name: []const u8) Allocator.Error!?settings.Setting {
    if (settings.lookup(name)) |s| return s;
    if (settings.suggest(name)) |close| {
        _ = usageError(arena, "unknown setting '{s}'; did you mean '{s}'?", .{ name, close });
    } else {
        _ = usageError(arena, "unknown setting '{s}'; `wsh config list` shows them all", .{name});
    }
    return null;
}

/// `$XDG_CONFIG_HOME/wsh/config` or `~/.config/wsh/config`, as the shell
/// reads it.
pub fn configPath(arena: Allocator, envp: Envp) Allocator.Error!?[]const u8 {
    if (state.envLookup(envp, "XDG_CONFIG_HOME")) |dir| return try std.fmt.allocPrint(arena, "{s}/wsh/config", .{dir});
    const home = state.envLookup(envp, "HOME") orelse return null;
    return try std.fmt.allocPrint(arena, "{s}/.config/wsh/config", .{home});
}

/// The config's text; empty when it does not exist. Null, after saying why,
/// when it exists but cannot be read in full: a `set` must not then replace
/// it with one line.
fn readConfig(arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    const z = try arena.dupeZ(u8, path);
    return fs.readFileChecked(arena, z, settings.max_config_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => {
            _ = fail(try std.fmt.allocPrint(arena, "cannot read {s}; left untouched", .{path}));
            return null;
        },
        error.TooLarge => {
            _ = fail(try std.fmt.allocPrint(arena, "{s} is too large to rewrite (over 16 MiB); left untouched", .{path}));
            return null;
        },
    };
}

fn list(arena: Allocator, path: []const u8) Allocator.Error!u8 {
    const content = (try readConfig(arena, path)) orelse return 1;
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s:<14} {s:<10} {s:<9} {s}\n", .{ "NAME", "VALUE", "DEFAULT", "DESCRIPTION" });
    var any_computed = false;
    for (settings.all) |s| {
        var value: []const u8 = "default";
        var mark: []const u8 = "";
        if (try settings.find(arena, content, s.name())) |found| {
            value = if (found.literal) found.text else found.raw;
            if (!found.literal) {
                mark = "*";
                any_computed = true;
            }
        }
        const shown_default = if (s.default.len == 0) "(none)" else s.default;
        const cell = try std.fmt.allocPrint(arena, "{s}{s}", .{ value, mark });
        try out.print(arena, "{s:<14} {s:<10} {s:<9} {s}\n", .{ s.name(), cell, shown_default, s.description });
    }
    try out.print(arena, "\nconfig file: {s}\n", .{path});
    try out.appendSlice(arena, "Values come from top-level `let NAME = value` lines; a value set elsewhere in the file may differ.\n");
    if (any_computed) try out.appendSlice(arena, "* " ++ computed_note ++ ".\n");
    try out.appendSlice(arena, "Change one with `wsh config set NAME VALUE`.\n");
    sys.writeStr(1, out.items);
    return 0;
}

fn get(arena: Allocator, path: []const u8, setting: settings.Setting) Allocator.Error!u8 {
    const content = (try readConfig(arena, path)) orelse return 1;
    var text: []const u8 = setting.default;
    if (try settings.find(arena, content, setting.name())) |found| {
        text = if (found.literal) try settings.unescape(arena, found) else found.raw;
        if (!found.literal) sys.writeStr(2, "wsh: config: " ++ computed_note ++ "\n");
    }
    sys.writeStr(1, text);
    sys.writeStr(1, "\n");
    return 0;
}

fn setValue(arena: Allocator, path: []const u8, setting: settings.Setting, value: []const u8) Allocator.Error!u8 {
    const content = (try readConfig(arena, path)) orelse return 1;
    const line = try settings.formatLine(arena, setting, value);
    const updated = try settings.set(arena, content, setting.name(), line);
    if (updated.len > settings.max_config_bytes) {
        return fail(try std.fmt.allocPrint(arena, "{s} would be too large (over 16 MiB) after this change; left untouched", .{path}));
    }
    if (!try writeConfig(arena, path, updated)) return fail("cannot write the configuration file");
    sys.writeStr(1, try std.fmt.allocPrint(arena, "{s}: {s} (in {s})\n", .{ setting.name(), value, path }));
    return 0;
}

fn unsetValue(arena: Allocator, path: []const u8, setting: settings.Setting) Allocator.Error!u8 {
    const content = (try readConfig(arena, path)) orelse return 1;
    const updated = switch (try settings.unset(arena, content, setting.name())) {
        .removed => |text| text,
        .absent => {
            sys.writeStr(1, try std.fmt.allocPrint(arena, "{s} is not set in {s}\n", .{ setting.name(), path }));
            return 0;
        },
        .blocked => |line| return fail(try std.fmt.allocPrint(
            arena,
            "{s} is set on line {d} of {s} by a statement that is more than the assignment; edit it by hand (`wsh config edit`). Nothing was changed",
            .{ setting.name(), line, path },
        )),
    };
    if (!try writeConfig(arena, path, updated)) return fail("cannot write the configuration file");
    sys.writeStr(1, try std.fmt.allocPrint(arena, "{s}: back to the default, {s}\n", .{ setting.name(), setting.default }));
    return 0;
}

/// Writes through a temporary file next to the config. A symlinked config is
/// followed once, so the link keeps pointing at its target.
fn writeConfig(arena: Allocator, path: []const u8, bytes: []const u8) Allocator.Error!bool {
    var target = path;
    const z = try arena.dupeZ(u8, path);
    if (fs.readLink(arena, z) catch null) |link| {
        target = if (std.mem.startsWith(u8, link, "/")) link else blk: {
            const dir = std.fs.path.dirname(path) orelse ".";
            break :blk try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, link });
        };
    }
    history.makeParents(arena, target) catch return false;
    return state.writeAtomic(arena, target, bytes);
}

fn edit(arena: Allocator, path: []const u8, envp: Envp) Allocator.Error!u8 {
    history.makeParents(arena, path) catch return fail("cannot create the configuration directory");
    const editor = nonEmpty(state.envLookup(envp, "VISUAL")) orelse nonEmpty(state.envLookup(envp, "EDITOR")) orelse "vi";
    // The editor may carry arguments (`code -w`), so the shell splits it.
    const command = try std.fmt.allocPrintSentinel(arena, "exec {s} \"$1\"", .{editor}, 0);
    const path_z = try arena.dupeZ(u8, path);
    const argv = [_:null]?[*:0]const u8{ "sh", "-c", command.ptr, "sh", path_z.ptr };
    _ = linux.execve("/bin/sh", &argv, envp);
    return fail("cannot start /bin/sh to run the editor");
}

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const v = value orelse return null;
    return if (v.len == 0) null else v;
}

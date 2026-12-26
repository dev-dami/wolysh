//! `wsh config`: lists, reads and changes the interactive settings without
//! starting a shell, the text counterpart of fish's `fish_config`.
//!
//! The settings come from `settings.zig`. `set` and `unset` write only
//! `settings.wsh`, a file `wsh config` owns next to the user's config and
//! regenerates whole on every change; an interactive shell loads it after the
//! config, so it wins. The user's config is never written: `get` and `list`
//! only scan its top-level `let NAME = value` lines, read-only, to say where
//! a value comes from. A setting stored as a universal variable counts too:
//! the shell loads the store first, so it applies unless either file sets it.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const fs = @import("../base/fs.zig");
const sys = @import("../base/sys.zig");
const history = @import("../shell/history.zig");
const atomic_file = @import("../base/atomic_file.zig");
const state = @import("../runtime/state.zig");
const settings = @import("../shell/settings.zig");
const theme = @import("../shell/theme.zig");
const universal = @import("../shell/universal.zig");
const timed_lock = @import("../base/timed_lock.zig");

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
    \\Shows and changes the interactive settings.
    \\
    \\  list    every setting with its value, where it comes from, default and meaning
    \\  get     the effective value of one setting, and where it comes from
    \\  set     store the value in settings.wsh, which wins over the config
    \\  unset   remove the value from settings.wsh
    \\  path    the configuration file's path
    \\  edit    open the configuration file in $VISUAL or $EDITOR (vi when neither is set)
    \\
    \\`set` and `unset` write only settings.wsh, next to the configuration file,
    \\and never edit the configuration file itself. Values in the configuration
    \\are read from its top-level `let NAME = value` lines without running it, so
    \\one set inside an `if`, a function or a sourced file may differ.
    \\
;

/// The words `wsh config` takes after it. `main.zig` reads this list to tell
/// `wsh config list` from a script named `config` run with `list`, so a word
/// added here keeps reaching the command beside such a script.
pub const subcommands = [_][]const u8{ "list", "get", "set", "unset", "path", "edit", "-h", "--help", "help" };

pub fn isSubcommand(word: []const u8) bool {
    for (subcommands) |sub| if (std.mem.eql(u8, word, sub)) return true;
    return false;
}

pub fn main(gpa: Allocator, args: []const [:0]const u8, envp: Envp) u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    return dispatch(arena, args, envp) catch fail("out of memory");
}

/// Diagnostics held back while the settings lock is taken: a stderr that
/// blocks (a full pipe) must not keep the lock, so `fail` queues them here and
/// `flush` prints them once the lock is released.
const Deferred = struct {
    buf: [4][]const u8 = undefined,
    n: usize = 0,

    fn begin(self: *Deferred) void {
        deferred = self;
    }

    fn flush(self: *Deferred) void {
        deferred = null;
        for (self.buf[0..self.n]) |m| printFail(m);
        self.n = 0;
    }
};

var deferred: ?*Deferred = null;

fn printFail(message: []const u8) void {
    sys.writeStr(2, "wsh: config: ");
    sys.writeStr(2, message);
    sys.writeStr(2, "\n");
}

fn fail(message: []const u8) u8 {
    if (deferred) |d| if (d.n < d.buf.len) {
        d.buf[d.n] = message;
        d.n += 1;
        return 1;
    };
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

const Paths = struct {
    config: []const u8,
    settings: []const u8,
    /// The universal store, which an interactive shell loads before both.
    universal: ?[]const u8 = null,
};

fn dispatch(arena: Allocator, args: []const [:0]const u8, envp: Envp) Allocator.Error!u8 {
    const sub: []const u8 = if (args.len > 0) args[0] else "list";
    const rest: []const [:0]const u8 = if (args.len > 0) args[1..] else args;
    if (std.mem.eql(u8, sub, "-h") or std.mem.eql(u8, sub, "--help") or std.mem.eql(u8, sub, "help")) {
        sys.writeStr(1, usage);
        return 0;
    }
    const dir = try configDir(arena, envp) orelse return fail("cannot find the configuration file: HOME is not set");
    const paths: Paths = .{
        .config = try std.fmt.allocPrint(arena, "{s}/config", .{dir}),
        .settings = try std.fmt.allocPrint(arena, "{s}/" ++ settings.settings_file, .{dir}),
        .universal = try universalPath(arena, envp),
    };

    if (std.mem.eql(u8, sub, "list")) {
        if (rest.len != 0) return usageError(arena, "list takes no arguments", .{});
        return list(arena, paths);
    }
    if (std.mem.eql(u8, sub, "path")) {
        if (rest.len != 0) return usageError(arena, "path takes no arguments", .{});
        sys.writeStr(1, paths.config);
        sys.writeStr(1, "\n");
        return 0;
    }
    if (std.mem.eql(u8, sub, "edit")) {
        if (rest.len != 0) return usageError(arena, "edit takes no arguments", .{});
        return edit(arena, paths.config, envp);
    }
    if (std.mem.eql(u8, sub, "get") or std.mem.eql(u8, sub, "unset")) {
        if (rest.len != 1) return usageError(arena, "usage: wsh config {s} NAME", .{sub});
        const setting = try knownSetting(arena, rest[0]) orelse return 2;
        return if (std.mem.eql(u8, sub, "get")) get(arena, paths, setting) else unsetValue(arena, paths, setting);
    }
    if (std.mem.eql(u8, sub, "set")) {
        if (rest.len != 2) return usageError(arena, "usage: wsh config set NAME VALUE", .{});
        const setting = try knownSetting(arena, rest[0]) orelse return 2;
        if (settings.validate(setting, rest[1])) |problem| {
            return usageError(arena, "{s}", .{try problem.message(setting, arena, rest[1])});
        }
        return setValue(arena, paths, setting, rest[1]);
    }
    return usageError(arena, "unknown subcommand '{s}'; try `wsh config --help`", .{sub});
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

/// `$XDG_CONFIG_HOME/wsh` or `~/.config/wsh`, as the shell reads it.
fn configDir(arena: Allocator, envp: Envp) Allocator.Error!?[]const u8 {
    if (state.envLookup(envp, "XDG_CONFIG_HOME")) |dir| return try std.fmt.allocPrint(arena, "{s}/wsh", .{dir});
    const home = state.envLookup(envp, "HOME") orelse return null;
    return try std.fmt.allocPrint(arena, "{s}/.config/wsh", .{home});
}

/// The universal store, found as `universal.storePath` finds it: an empty
/// XDG_CONFIG_HOME falls back to HOME there.
fn universalPath(arena: Allocator, envp: Envp) Allocator.Error!?[]const u8 {
    if (state.envLookup(envp, "XDG_CONFIG_HOME")) |dir| {
        if (dir.len != 0) return try std.fmt.allocPrint(arena, "{s}/wsh/universal", .{dir});
    }
    const home = state.envLookup(envp, "HOME") orelse return null;
    if (home.len == 0) return null;
    return try std.fmt.allocPrint(arena, "{s}/.config/wsh/universal", .{home});
}

/// What the universal store sets, by setting. An interactive shell applies it
/// before settings.wsh and the config, so either of those overrides it, and
/// its reader ignores a value it cannot use, so that entry sets nothing here.
/// A store that cannot be read sets nothing, as at startup.
fn readUniversal(arena: Allocator, path: ?[]const u8) Allocator.Error!settings.Values {
    var values: settings.Values = @splat(null);
    const p = path orelse return values;
    const z = try arena.dupeZ(u8, p);
    const data = fs.readRegularChecked(arena, z, universal.max_store_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return values,
    };
    for (try universal.parse(arena, data)) |e| {
        const s = settings.lookup(e.name) orelse continue;
        values[@intFromEnum(s.id)] = try universalValue(arena, s, e.value) orelse continue;
    }
    return values;
}

/// The cap `Shell.applySetting` puts on `autocomplete_rows`.
const max_autocomplete_rows: i64 = 100;

/// What a universal entry holding `text` really gives `s`, or null when the
/// shell's reader ignores it and the next source, or the default, stands.
/// Every universal entry reaches the reader as a string, so each arm mirrors
/// that setting's arm in `Shell.applySetting` for a string, and returns the
/// value as the shell ends up holding it: not always the text stored (`yes` is
/// `true`, 500 rows are 100). A blanket `settings.validate` would be wrong:
/// it rejects a value the reader takes, such as a `prompt` holding a newline.
fn universalValue(arena: Allocator, s: settings.Setting, text: []const u8) Allocator.Error!?[]const u8 {
    return switch (s.id) {
        // Any string is the prompt, newline and all.
        .prompt => text,
        // `Shell.settingBool`: Bash's spellings, else the default stands.
        .git_prompt, .autosuggest, .highlight, .completion, .node_bin, .node_switch, .recovery_hints, .python_venv, .workspace_exec => boolValue(text),
        // `recent` ranks by recency and `context` by directory; every other
        // word is read as `context`, the default.
        .suggest => if (std.mem.eql(u8, text, "recent") or std.mem.eql(u8, text, "context")) text else null,
        // `settings.AutoMode.parse`, else `auto`, the default.
        .autocomplete => if (settings.AutoMode.parse(text) == null) null else text,
        // `value.Value.asInt` on a string; a count that is not positive is
        // ignored and `autocomplete_rows` is capped.
        .history_limit => try countedValue(arena, text, null),
        .autocomplete_rows => try countedValue(arena, text, max_autocomplete_rows),
        // `Shell.setColor`: an unusable spec leaves the built-in colour.
        .color_command, .color_error, .color_param, .color_quote, .color_operator, .color_comment, .color_suggestion, .color_path => if (theme.specUsable(text)) text else null,
    };
}

/// Bash's spellings of a boolean, as `Shell.settingBool` reads them, in the
/// shell's own spelling; null when the reader keeps the default.
fn boolValue(text: []const u8) ?[]const u8 {
    const on = [_][]const u8{ "true", "1", "yes", "on" };
    const off = [_][]const u8{ "false", "0", "no", "off" };
    for (on) |w| if (std.ascii.eqlIgnoreCase(text, w)) return "true";
    for (off) |w| if (std.ascii.eqlIgnoreCase(text, w)) return "false";
    return null;
}

/// A count as `Shell.applySetting` reads one: blanks trimmed, base 10 digits,
/// positive, and no more than `cap` when there is one.
fn countedValue(arena: Allocator, text: []const u8, cap: ?i64) Allocator.Error!?[]const u8 {
    const n = std.fmt.parseInt(i64, std.mem.trim(u8, text, " \t"), 10) catch return null;
    if (n <= 0) return null;
    return try std.fmt.allocPrint(arena, "{d}", .{if (cap) |c| @min(n, c) else n});
}

/// The whole of `path` (empty when missing), or null after saying why it
/// cannot be read in full. A FIFO, device or directory is refused without
/// being opened for a blocking read.
fn readWhole(arena: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    const z = try arena.dupeZ(u8, path);
    return fs.readRegularChecked(arena, z, settings.max_config_bytes) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Unreadable => {
            _ = fail(try std.fmt.allocPrint(arena, "cannot read {s} in full", .{path}));
            return null;
        },
        error.NotRegular => {
            _ = fail(try std.fmt.allocPrint(arena, "{s} is not a regular file", .{path}));
            return null;
        },
        error.TooLarge => {
            _ = fail(try std.fmt.allocPrint(arena, "{s} is too large (over 16 MiB)", .{path}));
            return null;
        },
    };
}

/// Holds an exclusive `flock` on `settings.wsh.lock` beside the file for a
/// whole read-modify-write, so two shells changing different settings cannot
/// drop each other's change. Like universal.lock it waits in the kernel for a
/// bounded time, so a stuck holder cannot hang `wsh config` and a busy one
/// cannot starve it; on timeout it fails and the caller writes nothing.
const Lock = struct {
    fd: i32,

    const wait_ms = 8000;

    fn acquire(arena: Allocator, settings_path: []const u8) Allocator.Error!?Lock {
        const lock_path = try std.fmt.allocPrintSentinel(arena, "{s}.lock", .{settings_path}, 0);
        history.makeParents(arena, lock_path) catch {
            _ = fail("cannot create the configuration directory");
            return null;
        };
        // NOFOLLOW: a planted symlink must not make us lock (or create) some
        // other file, and only a regular file can be a lock.
        const rc = linux.openat(linux.AT.FDCWD, lock_path.ptr, .{ .ACCMODE = .RDWR, .CREAT = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, 0o600);
        const open_err = linux.errno(rc);
        if (open_err != .SUCCESS) {
            _ = fail(try std.fmt.allocPrint(arena, "cannot open the lock file {s} ({s})", .{ lock_path, @tagName(open_err) }));
            return null;
        }
        const fd: i32 = @intCast(rc);
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true }, &st)) != .SUCCESS or fs.kindFromMode(st.mode) != .file) {
            sys.closeFd(fd);
            _ = fail(try std.fmt.allocPrint(arena, "{s} is not a regular file; nothing was changed", .{lock_path}));
            return null;
        }
        // `wsh config` runs as its own process with the default SIGINT
        // action, so Ctrl-C ends it without help from the wait.
        switch (timed_lock.lockExclusive(fd, wait_ms, null)) {
            .acquired => return .{ .fd = fd },
            .timeout, .interrupted => {},
            .failed => |err| {
                sys.closeFd(fd);
                _ = fail(try std.fmt.allocPrint(arena, "cannot lock {s} ({s}); nothing was changed", .{ lock_path, @tagName(err) }));
                return null;
            },
        }
        sys.closeFd(fd);
        _ = fail(try std.fmt.allocPrint(arena, "{s} is held by another wsh; try again (nothing was changed)", .{lock_path}));
        return null;
    }

    fn release(self: Lock) void {
        _ = linux.flock(self.fd, std.posix.LOCK.UN);
        sys.closeFd(self.fd);
    }
};

/// What settings.wsh holds: the values `wsh config` knows and the well-formed
/// lines a rewrite carries through unchanged: names it does not know, and
/// known names whose value it rejects (hand-edited).
const Own = struct { values: settings.Values, unknown: []const settings.Unknown };

/// Drops the carried-through lines for `name`, which a set or unset of that
/// name replaces or removes. True when there were any.
fn dropCarried(own: *Own, name: []const u8) bool {
    const kept: []settings.Unknown = @constCast(own.unknown);
    var n: usize = 0;
    for (own.unknown) |u| {
        if (std.mem.eql(u8, u.name, name)) continue;
        kept[n] = u;
        n += 1;
    }
    const dropped = n != own.unknown.len;
    own.unknown = kept[0..n];
    return dropped;
}

/// The values in settings.wsh, or null after saying why they cannot be used.
fn readSettings(arena: Allocator, path: []const u8) Allocator.Error!?Own {
    const content = (try readWhole(arena, path)) orelse return null;
    return switch (try settings.parseSettings(arena, content)) {
        .ok => |o| .{
            .values = o.values,
            .unknown = if (o.invalid.len == 0) o.unknown else try std.mem.concat(arena, settings.Unknown, &.{ o.unknown, o.invalid }),
        },
        .bad_line => |n| {
            _ = fail(try std.fmt.allocPrint(arena, "{s} line {d} is not a line wsh config writes; fix or remove it (nothing was changed)", .{ path, n }));
            return null;
        },
    };
}

/// What the user's config sets, by a read-only scan; nothing when it cannot
/// be read (after a warning), since settings.wsh and the defaults still apply.
fn scanUserConfig(arena: Allocator, path: []const u8) Allocator.Error!settings.Hits {
    const content = (try readWhole(arena, path)) orelse return @splat(null);
    return settings.scanConfig(content);
}

const Effective = struct {
    /// Empty when the value is computed in the config.
    value: []const u8,
    source: Source,
};

const Source = union(enum) {
    wsh_config,
    config_line: usize,
    computed_line: usize,
    universal,
    default,
};

fn effective(arena: Allocator, s: settings.Setting, own: settings.Values, hits: settings.Hits, stored: settings.Values) Allocator.Error!Effective {
    const i = @intFromEnum(s.id);
    if (own[i]) |v| return .{ .value = v, .source = .wsh_config };
    if (hits[i]) |found| {
        if (!found.literal) return .{ .value = "", .source = .{ .computed_line = found.line } };
        return .{ .value = try settings.unescape(arena, found), .source = .{ .config_line = found.line } };
    }
    if (stored[i]) |v| return .{ .value = v, .source = .universal };
    return .{ .value = s.default, .source = .default };
}

fn list(arena: Allocator, paths: Paths) Allocator.Error!u8 {
    const own = (try readSettings(arena, paths.settings)) orelse return 1;
    const hits = try scanUserConfig(arena, paths.config);
    const stored = try readUniversal(arena, paths.universal);
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "{s:<18} {s:<10} {s:<12} {s:<9} {s}\n", .{ "NAME", "VALUE", "FROM", "DEFAULT", "DESCRIPTION" });
    for (settings.all) |s| {
        const e = try effective(arena, s, own.values, hits, stored);
        const from = switch (e.source) {
            .wsh_config => "wsh config",
            .config_line => |n| try std.fmt.allocPrint(arena, "line {d}", .{n}),
            .computed_line => |n| try std.fmt.allocPrint(arena, "line {d}", .{n}),
            .universal => "universal",
            .default => "default",
        };
        const shown: []const u8 = switch (e.source) {
            .computed_line => "(computed)",
            else => if (e.value.len == 0) "(none)" else e.value,
        };
        const shown_default = if (s.default.len == 0) "(none)" else s.default;
        try out.print(arena, "{s:<18} {s:<10} {s:<12} {s:<9} {s}\n", .{ s.name(), shown, from, shown_default, s.description });
    }
    try out.print(arena, "\nconfig file: {s}\nset by wsh config: {s}\n", .{ paths.config, paths.settings });
    try out.appendSlice(arena, "`line N` is a top-level `let` in the config file; a value set elsewhere in it may differ.\n");
    try out.appendSlice(arena, "Change one with `wsh config set NAME VALUE`.\n");
    sys.writeStr(1, out.items);
    return 0;
}

/// The value on stdout, so `$(wsh config get NAME)` is just the value, and
/// where it comes from on stderr.
fn get(arena: Allocator, paths: Paths, setting: settings.Setting) Allocator.Error!u8 {
    const own = (try readSettings(arena, paths.settings)) orelse return 1;
    // settings.wsh wins, so the user's config need not even be opened.
    const hits: settings.Hits = if (own.values[@intFromEnum(setting.id)] != null) @splat(null) else try scanUserConfig(arena, paths.config);
    const i = @intFromEnum(setting.id);
    const stored: settings.Values = if (own.values[i] != null or hits[i] != null) @splat(null) else try readUniversal(arena, paths.universal);
    const e = try effective(arena, setting, own.values, hits, stored);
    const source = switch (e.source) {
        .wsh_config => "(set by wsh config)",
        .config_line => |n| try std.fmt.allocPrint(arena, "(config line {d})", .{n}),
        .computed_line => |n| try std.fmt.allocPrint(arena, "(computed in config line {d})", .{n}),
        .universal => "(universal variable)",
        .default => "(default)",
    };
    if (e.source != .computed_line) {
        sys.writeStr(1, e.value);
        sys.writeStr(1, "\n");
    }
    sys.writeStr(2, source);
    sys.writeStr(2, "\n");
    return 0;
}

fn setValue(arena: Allocator, paths: Paths, setting: settings.Setting, value: []const u8) Allocator.Error!u8 {
    var held: Deferred = .{};
    held.begin();
    defer held.flush();
    {
        const lock = (try Lock.acquire(arena, paths.settings)) orelse return 1;
        defer lock.release();
        var own = (try readSettings(arena, paths.settings)) orelse return 1;
        _ = dropCarried(&own, setting.name());
        own.values[@intFromEnum(setting.id)] = value;
        if (!try writeSettings(arena, paths.settings, own)) return 1;
    }
    sys.writeStr(1, try std.fmt.allocPrint(arena, "{s}: {s} (in {s})\n", .{ setting.name(), value, paths.settings }));
    return 0;
}

fn unsetValue(arena: Allocator, paths: Paths, setting: settings.Setting) Allocator.Error!u8 {
    var held: Deferred = .{};
    held.begin();
    defer held.flush();
    const i = @intFromEnum(setting.id);
    var removed = false;
    {
        const lock = (try Lock.acquire(arena, paths.settings)) orelse return 1;
        defer lock.release();
        var own = (try readSettings(arena, paths.settings)) orelse return 1;
        const dropped = dropCarried(&own, setting.name());
        if (own.values[i] != null or dropped) {
            own.values[i] = null;
            if (!try writeSettings(arena, paths.settings, own)) return 1;
            removed = true;
        }
    }
    if (removed) {
        sys.writeStr(1, try std.fmt.allocPrint(arena, "{s}: removed from {s}\n", .{ setting.name(), paths.settings }));
    } else {
        sys.writeStr(1, try std.fmt.allocPrint(arena, "{s} is not set by wsh config\n", .{setting.name()}));
    }
    const hits = try scanUserConfig(arena, paths.config);
    if (hits[i]) |found| {
        sys.writeStr(1, try std.fmt.allocPrint(arena, "{s} is also set in {s} line {d}; edit that file to remove it\n", .{ setting.name(), paths.config, found.line }));
    }
    return 0;
}

/// Regenerates settings.wsh from `values`, through a temporary file and
/// `rename`, refusing a file the next read would reject as too large.
fn writeSettings(arena: Allocator, path: []const u8, own: Own) Allocator.Error!bool {
    const bytes = try settings.renderSettings(arena, own.values, own.unknown);
    if (bytes.len > settings.max_config_bytes) {
        _ = fail(try std.fmt.allocPrint(arena, "{s} would be too large (over 16 MiB); nothing was changed", .{path}));
        return false;
    }
    history.makeParents(arena, path) catch {
        _ = fail(try std.fmt.allocPrint(arena, "cannot create the directory of {s}", .{path}));
        return false;
    };
    if (!atomic_file.writeAtomic(arena, path, bytes)) {
        _ = fail(try std.fmt.allocPrint(arena, "cannot write {s}", .{path}));
        return false;
    }
    return true;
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

const testing = std.testing;

test "the universal path keeps only what the shell's reader applies" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Case = struct { name: []const u8, text: []const u8, want: ?[]const u8 };
    const cases = [_]Case{
        // A count the reader ignores leaves the default, 5000.
        .{ .name = "history_limit", .text = "0", .want = null },
        .{ .name = "history_limit", .text = "x", .want = null },
        .{ .name = "history_limit", .text = " -3", .want = null },
        .{ .name = "history_limit", .text = " 77 ", .want = "77" },
        // The live list is capped at 100 rows.
        .{ .name = "autocomplete_rows", .text = "500", .want = "100" },
        .{ .name = "autocomplete_rows", .text = "0", .want = null },
        // A boolean in Bash's spelling applies, in the shell's own spelling.
        .{ .name = "workspace_exec", .text = "YES", .want = "true" },
        .{ .name = "git_prompt", .text = "off", .want = "false" },
        .{ .name = "highlight", .text = "banana", .want = null },
        // Only the two rankings the reader knows; anything else is `context`.
        .{ .name = "suggest", .text = "recent", .want = "recent" },
        .{ .name = "suggest", .text = "newest", .want = null },
        .{ .name = "autocomplete", .text = "maybe", .want = null },
        .{ .name = "autocomplete", .text = "tab", .want = "tab" },
        // A prompt keeps its newline: `settings.validate` would reject it.
        .{ .name = "prompt", .text = "a\nb", .want = "a\nb" },
        .{ .name = "prompt", .text = "", .want = "" },
        // An unusable colour spec leaves the built-in colour.
        .{ .name = "color_command", .text = "#zzzzzz", .want = null },
        .{ .name = "color_path", .text = "bold #ff0000", .want = "bold #ff0000" },
    };
    for (cases) |c| {
        const s = settings.lookup(c.name).?;
        const got = try universalValue(arena, s, c.text);
        if (c.want) |want| {
            try testing.expect(got != null);
            try testing.expectEqualStrings(want, got.?);
        } else {
            try testing.expect(got == null);
        }
    }
}

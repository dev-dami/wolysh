//! Variables, commands, users, services, hosts and jobs.

const std = @import("std");
const os = @import("../../base/os.zig");
const shellmod = @import("../../shell/shell.zig");
const builtins = @import("../../exec/builtin.zig");
const fs = @import("../../base/fs.zig");
const autoload = @import("../../shell/autoload.zig");
const reserved = @import("../../lang/keywords.zig");
const node = @import("../../exec/node.zig");
const workspace = @import("../workspace.zig");
const match_mod = @import("match.zig");
const candidates_mod = @import("candidates.zig");
const line_mod = @import("line.zig");
const paths_mod = @import("paths.zig");
const helper = @import("helper.zig");

const linux = os.linux;
const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const wordMatches = match_mod.wordMatches;
const eql = candidates_mod.eql;
const Context = line_mod.Context;
const isBlankByte = line_mod.isBlankByte;
const completePaths = paths_mod.completePaths;
const helper_output_max = helper.helper_output_max;

// --- variables and commands -------------------------------------------------------------

pub fn completeVariables(sh: *Shell, arena: Allocator, prefix: []const u8, suffix: []const u8, items: *std.ArrayList([]const u8)) !void {
    var names: std.ArrayList([]const u8) = .empty;
    try variableNames(sh, arena, prefix, &names);
    for (names.items) |name| try items.append(arena, try std.fmt.allocPrint(arena, "${s}{s}", .{ name, suffix }));
}

pub fn variableNames(sh: *Shell, arena: Allocator, prefix: []const u8, out: *std.ArrayList([]const u8)) !void {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(sh.gpa);
    try sh.varNames(&names);
    try sh.envNames(&names);
    for (names.items) |name| {
        if (wordMatches(name, prefix)) try out.append(arena, try arena.dupe(u8, name));
    }
}

/// The builtins, functions, aliases, autoloadable functions and reserved
/// words that start with `prefix`.
fn shellCommandNames(sh: *Shell, arena: Allocator, prefix: []const u8, out: *std.ArrayList([]const u8), seen: *std.StringHashMap(void)) !void {
    for (builtins.all()) |b| {
        if (!wordMatches(b.name, prefix)) continue;
        try seen.put(b.name, {});
        try out.append(arena, b.name);
    }

    var func_it = sh.funcs.keyIterator();
    while (func_it.next()) |name| {
        if (!wordMatches(name.*, prefix) or seen.contains(name.*)) continue;
        try seen.put(name.*, {});
        try out.append(arena, try arena.dupe(u8, name.*));
    }

    var alias_it = sh.aliases.keyIterator();
    while (alias_it.next()) |name| {
        if (!wordMatches(name.*, prefix) or seen.contains(name.*)) continue;
        try seen.put(name.*, {});
        try out.append(arena, try arena.dupe(u8, name.*));
    }

    // Functions that `NAME.wsh` in the function path would define. The list
    // is not narrowed here: its own check is a case-sensitive prefix, which
    // would drop what the active match mode (`wordMatches`) still accepts.
    var autoloadable: std.ArrayList([]const u8) = .empty;
    try autoload.names(sh, arena, "", &autoloadable);
    for (autoloadable.items) |name| {
        if (!wordMatches(name, prefix) or seen.contains(name)) continue;
        try seen.put(name, {});
        try out.append(arena, name);
    }

    // Reserved words complete too, as `compgen -c` does in Bash; the
    // punctuation ones (`[[`, `{`, `!`) are left out.
    for (reserved.keywords) |word| {
        if (!std.ascii.isAlphabetic(word[0])) continue;
        if (!wordMatches(word, prefix) or seen.contains(word)) continue;
        try seen.put(word, {});
        try out.append(arena, word);
    }
}

/// The executables on PATH that start with `prefix`. False when the scan
/// budget ran out (`match_mod.scan`), so the caller stops adding names.
fn pathCommandNames(sh: *Shell, arena: Allocator, prefix: []const u8, out: *std.ArrayList([]const u8), seen: *std.StringHashMap(void)) !bool {
    var dirs = std.mem.splitScalar(u8, sh.pathEnv(), ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0 or dir.len + 1 > linux.PATH_MAX) continue;
        var buf: [linux.PATH_MAX]u8 = undefined;
        @memcpy(buf[0..dir.len], dir);
        buf[dir.len] = 0;
        var handle = fs.openDir(buf[0..dir.len :0]) orelse continue;
        defer handle.close();

        while (handle.next()) |entry| {
            if (match_mod.scan.live_bound) {
                if (match_mod.scan.path_left == 0) {
                    match_mod.scan.path_exceeded = true;
                    return false;
                }
                match_mod.scan.path_left -= 1;
            }
            if (!wordMatches(entry.name, prefix)) continue;
            if (entry.kind != .file and entry.kind != .unknown and entry.kind != .symlink) continue;
            if (seen.contains(entry.name)) continue;
            const full = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, entry.name }, 0);
            if (!fs.isExecutable(full)) continue;
            const name = try arena.dupe(u8, entry.name);
            try seen.put(name, {});
            try out.append(arena, name);
        }
    }
    return true;
}

/// Every command name starting with `prefix`: builtins, functions, aliases,
/// and executables on PATH (only for a non-empty prefix).
pub fn commandNames(sh: *Shell, arena: Allocator, prefix: []const u8, out: *std.ArrayList([]const u8)) !void {
    var seen: std.StringHashMap(void) = .init(sh.gpa);
    defer seen.deinit();

    try shellCommandNames(sh, arena, prefix, out, &seen);
    if (prefix.len == 0) return;
    if (!try pathCommandNames(sh, arena, prefix, out, &seen)) return;

    // The project's own commands, which an interactive shell runs too.
    if (!node.enabled(sh)) return;
    const bin = try node.binDir(arena, sh.cwd) orelse return;
    var handle = fs.openDir(try arena.dupeZ(u8, bin)) orelse return;
    defer handle.close();
    while (handle.next()) |entry| {
        if (!wordMatches(entry.name, prefix) or seen.contains(entry.name)) continue;
        const name = try arena.dupe(u8, entry.name);
        try seen.put(name, {});
        try out.append(arena, name);
    }
}

pub fn completeCommands(sh: *Shell, arena: Allocator, prefix: []const u8, items: *std.ArrayList([]const u8)) !void {
    var names: std.ArrayList([]const u8) = .empty;
    try commandNames(sh, arena, prefix, &names);
    for (names.items) |name| try items.append(arena, try std.fmt.allocPrint(arena, "{s} ", .{name}));
}

// --- arguments ---------------------------------------------------------------------------

pub fn isExternal(sh: *Shell, name: []const u8) bool {
    if (builtins.isBuiltin(name) or sh.getFunc(name) != null or sh.getAlias(name) != null) return false;
    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const resolved = node.resolve(sh, arena_state.allocator(), name) catch return false;
    return resolved != null;
}

// --- make, hosts, jobs, users ---------------------------------------------------------------

pub fn completeHosts(sh: *Shell, arena: Allocator, ctx: Context, name: []const u8, items: *std.ArrayList([]const u8)) !void {
    const word = ctx.word;
    const copies = eql(name, "scp") or eql(name, "rsync");
    // `host:path` is remote; local paths are not completed for it.
    if (copies and std.mem.indexOfScalar(u8, word, ':') != null) return;
    const at = std.mem.indexOfScalar(u8, word, '@');
    const user = if (at) |index| word[0 .. index + 1] else "";
    const host_prefix = if (at) |index| word[index + 1 ..] else word;

    var hosts: std.ArrayList([]const u8) = .empty;
    try hostNames(sh, arena, host_prefix, &hosts);
    const suffix: []const u8 = if (copies) ":" else " ";
    for (hosts.items) |host| try items.append(arena, try std.mem.concat(arena, u8, &.{ user, host, suffix }));
    if (copies and at == null) try completePaths(sh, arena, ctx.raw, .all, items);
}

/// Host names from ~/.ssh/config `Host` lines (without wildcards) and the
/// unhashed entries of ~/.ssh/known_hosts.
pub fn hostNames(sh: *Shell, arena: Allocator, prefix: []const u8, out: *std.ArrayList([]const u8)) !void {
    const home = sh.getEnv("HOME") orelse return;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var found: std.ArrayList([]const u8) = .empty;

    const config_path = try std.fmt.allocPrintSentinel(arena, "{s}/.ssh/config", .{home}, 0);
    if (fs.readFileAlloc(arena, config_path, helper_output_max) catch null) |text| try parseSshConfigHosts(arena, text, &found);
    const known_path = try std.fmt.allocPrintSentinel(arena, "{s}/.ssh/known_hosts", .{home}, 0);
    if (fs.readFileAlloc(arena, known_path, helper_output_max) catch null) |text| try parseKnownHosts(arena, text, &found);

    for (found.items) |host| {
        if (!std.mem.startsWith(u8, host, prefix)) continue;
        const gop = try seen.getOrPut(arena, host);
        if (gop.found_existing) continue;
        try out.append(arena, host);
    }
}

pub fn parseSshConfigHosts(arena: Allocator, text: []const u8, out: *std.ArrayList([]const u8)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len < 5 or !std.ascii.eqlIgnoreCase(line[0..4], "host")) continue;
        if (!isBlankByte(line[4]) and line[4] != '=') continue;
        var patterns = std.mem.tokenizeAny(u8, line[5..], " \t=");
        while (patterns.next()) |pattern| {
            if (std.mem.indexOfAny(u8, pattern, "*?!") != null) continue;
            try out.append(arena, pattern);
        }
    }
}

pub fn parseKnownHosts(arena: Allocator, text: []const u8, out: *std.ArrayList([]const u8)) !void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#' or line[0] == '|') continue;
        if (line[0] == '@') {
            const space = std.mem.indexOfAny(u8, line, " \t") orelse continue;
            line = std.mem.trimStart(u8, line[space..], " \t");
        }
        const field_end = std.mem.indexOfAny(u8, line, " \t") orelse line.len;
        var hosts = std.mem.splitScalar(u8, line[0..field_end], ',');
        while (hosts.next()) |entry| {
            var host = entry;
            if (host.len > 0 and host[0] == '[') {
                const close = std.mem.indexOfScalar(u8, host, ']') orelse continue;
                host = host[1..close];
            }
            if (host.len == 0 or host[0] == '|' or std.mem.indexOfAny(u8, host, "*?!") != null) continue;
            try out.append(arena, try arena.dupe(u8, host));
        }
    }
}

pub fn completeJobs(sh: *Shell, arena: Allocator, word: []const u8, items: *std.ArrayList([]const u8)) !void {
    for (sh.jobs.jobs.items) |job| {
        if (job.state == .done) continue;
        const spec = try std.fmt.allocPrint(arena, "%{d}", .{job.id});
        if (std.mem.startsWith(u8, spec, word)) try items.append(arena, try std.mem.concat(arena, u8, &.{ spec, " " }));
    }
}

/// First field of each line of a passwd-format file (`/etc/passwd`,
/// `/etc/group`) that starts with `prefix`.
pub fn accountNames(arena: Allocator, of: enum { users, groups }, prefix: []const u8, out: *std.ArrayList([]const u8)) !void {
    // macOS asks a directory service, which may be a company's and take
    // seconds: Tab may wait for that, a typed key may not.
    if (os.is_darwin and !match_mod.scan.helpers_allowed) return;
    const text = ((if (of == .users) os.passwdText(arena, .all) else os.groupText(arena)) catch null) orelse return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        const name = line[0..colon];
        if (name.len == 0 or name[0] == '#' or name[0] == '+' or name[0] == '-') continue;
        if (std.mem.startsWith(u8, name, prefix)) try out.append(arena, name);
    }
}

/// Service names from /etc/services: the first field of each line.
pub fn serviceNames(arena: Allocator, prefix: []const u8, out: *std.ArrayList([]const u8)) !void {
    const text = (fs.readFileAlloc(arena, "/etc/services", helper_output_max) catch null) orelse return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const name = fields.next() orelse continue;
        if (name[0] == '#') continue;
        if (std.mem.startsWith(u8, name, prefix)) try out.append(arena, name);
    }
}

test "make targets and ssh hosts are parsed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var targets: std.ArrayList([]const u8) = .empty;
    const makefile = "CC := gcc\nVERSION = 1:2\n.PHONY: all clean\nall: build test\n" ++
        "build test: deps ## comment\n\techo recipe: not a target\n%.o: %.c\ninstall:: all\n$(OUT): x\n";
    try workspace.parseMakeTargets(arena, makefile, &targets);
    const expected = [_][]const u8{ "all", "build", "test", "install" };
    try testing.expectEqual(expected.len, targets.items.len);
    for (expected, targets.items) |want, got| try testing.expectEqualStrings(want, got);

    var hosts: std.ArrayList([]const u8) = .empty;
    try parseSshConfigHosts(arena, "Host web db\n  HostName 10.0.0.1\nHost *.internal\nhost=jump\n", &hosts);
    try parseKnownHosts(arena, "alpha,10.1.1.1 ssh-ed25519 AAAA\n[beta]:2222 ssh-rsa AAAA\n|1|hash= ssh-rsa AAAA\n@cert-authority gamma ssh-rsa AAAA\n", &hosts);
    const expected_hosts = [_][]const u8{ "web", "db", "jump", "alpha", "10.1.1.1", "beta", "gamma" };
    try testing.expectEqual(expected_hosts.len, hosts.items.len);
    for (expected_hosts, hosts.items) |want, got| try testing.expectEqualStrings(want, got);
}

//! The arguments of a command: options, their values, subcommands.

const std = @import("std");
const shellmod = @import("../../shell/shell.zig");
const builtins = @import("../../exec/builtin.zig");
const compspec = @import("../../context/completion/spec.zig");
const fs = @import("../../base/fs.zig");
const proc = @import("../../base/proc.zig");
const match_mod = @import("../../context/completion/match.zig");
const candidates_mod = @import("../../context/completion/candidates.zig");
const line_mod = @import("../../context/completion/line.zig");
const paths_mod = @import("../../context/completion/paths.zig");
const names_mod = @import("../../context/completion/names.zig");
const describe_mod = @import("describe.zig");
const helptext = @import("../../context/completion/helptext.zig");
const helper = @import("../../context/completion/helper.zig");
const options_mod = @import("options.zig");
const generate = @import("../../context/completion/generate.zig");
const git_mod = @import("git.zig");
const processes = @import("processes.zig");
const tools = @import("tools.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const wordMatches = match_mod.wordMatches;
const Notes = candidates_mod.Notes;
const note = candidates_mod.note;
const Kind = candidates_mod.Kind;
const basename = candidates_mod.basename;
const eql = candidates_mod.eql;
const appendWithSuffix = candidates_mod.appendWithSuffix;
const Context = line_mod.Context;
const dequote = line_mod.dequote;
const isAssignment = line_mod.isAssignment;
const completePaths = paths_mod.completePaths;
const completeCdpath = paths_mod.completeCdpath;
const variableNames = names_mod.variableNames;
const completeCommands = names_mod.completeCommands;
const isExternal = names_mod.isExternal;
const completeHosts = names_mod.completeHosts;
const hostNames = names_mod.hostNames;
const completeJobs = names_mod.completeJobs;
const accountNames = names_mod.accountNames;
const variableValue = describe_mod.variableValue;
const visible = describe_mod.visible;
const Option = helptext.Option;
const parseOptions = helptext.parseOptions;
const parseSubcommands = helptext.parseSubcommands;
const cachedHelper = helper.cachedHelper;
const commandOptions = helper.commandOptions;
const findOption = options_mod.findOption;
const appendOptions = options_mod.appendOptions;
const programmable = generate.programmable;
const completeGit = git_mod.completeGit;
const completeSignals = processes.completeSignals;
const completeProcesses = processes.completeProcesses;
const completeManPages = tools.completeManPages;
const appendNamed = tools.appendNamed;
const positionals = tools.positionals;
const firstPositional = tools.firstPositional;
const completePackageManager = tools.completePackageManager;
const completeComposeServices = tools.completeComposeServices;
const completeSubcommandTool = tools.completeSubcommandTool;
const completeSystemctl = tools.completeSystemctl;
const makeTargets = tools.makeTargets;

// --- arguments ---------------------------------------------------------------------------

/// Completes a word in argument position. Returns false when the candidates
/// must keep their generated order (`-o nosort`). Clears `widen` for sources
/// that must not match more loosely (programmable completion).
pub fn completeArgument(sh: *Shell, arena: Allocator, line: []const u8, cursor: usize, ctx: Context, items: *std.ArrayList([]const u8), notes: *Notes, kind: *Kind, widen: *bool) !bool {
    if (ctx.redirect) {
        kind.* = .paths;
        try completePaths(sh, arena, ctx.raw, .all, items);
        return true;
    }
    const command = ctx.words[ctx.command_index.?];
    const name = basename(command);
    const word = ctx.word;
    const previous = if (ctx.cword > 0) ctx.words[ctx.cword - 1] else "";

    if (word.len > 0 and word[0] == '~' and std.mem.indexOfScalar(u8, word, '/') == null) {
        var users: std.ArrayList([]const u8) = .empty;
        try accountNames(arena, .users, word[1..], &users);
        for (users.items) |user| try items.append(arena, try std.fmt.allocPrint(arena, "~{s}/", .{user}));
        return true;
    }

    if (compspec.lookup(command) orelse compspec.lookup(name)) |spec| {
        widen.* = false;
        return programmable(sh, arena, line, cursor, ctx, spec, items);
    }
    // `complete -D`: the default for commands without a specification of their own.
    if (compspec.lookup("-D")) |spec| {
        widen.* = false;
        return programmable(sh, arena, line, cursor, ctx, spec, items);
    }

    if (eql(name, "cd") or eql(name, "pushd")) {
        kind.* = .paths;
        try completePaths(sh, arena, ctx.raw, .dirs, items);
        try completeCdpath(sh, arena, ctx, items, notes);
        return true;
    }
    // Sources that need a helper process offer nothing for a hint or the
    // live list, rather than files that do not belong there.
    if (!match_mod.scan.helpers_allowed and (eql(name, "git") or eql(name, "cargo") or eql(name, "zig") or eql(name, "systemctl"))) return true;
    if (try completeKnownCommand(sh, arena, ctx, name, previous, items, notes, kind)) |sort| return sort;
    // `zig build` evaluates build.zig for anything it is asked, `--help`
    // included, so with `workspace_exec` off its arguments are handled here
    // (files only) and never reach the generic help discovery below.
    if (zigBuildBlocked(sh, ctx)) {
        kind.* = .paths;
        try completePaths(sh, arena, ctx.raw, .all, items);
        return true;
    }
    // Without helpers (hints, the live list), only help output read
    // earlier counts: `cachedHelper` runs nothing then.
    const external = std.mem.indexOfScalar(u8, command, '/') == null and isExternal(sh, command);
    // The subcommand the options belong to: `docker run -<Tab>` reads
    // `docker run --help`.
    const help = if (external) try helpTarget(sh, arena, ctx, command) else HelpTarget{ .key = command, .argv = &.{ command, "--help" } };

    var from: HelpSource = .{ .sh = sh, .arena = arena, .ctx = ctx, .command = command, .previous = previous, .external = external, .help = help, .items = items, .notes = notes, .kind = kind };
    if (try from.assignedValue()) return true;
    if (try from.listedOptions()) return false;
    if (try from.subcommandsAndValues()) return true;
    kind.* = .paths;
    try completePaths(sh, arena, ctx.raw, .all, items);
    return true;
}

/// What the `--help` output of an external command says about the word being
/// completed.
const HelpSource = struct {
    sh: *Shell,
    arena: Allocator,
    ctx: Context,
    command: []const u8,
    previous: []const u8,
    external: bool,
    help: HelpTarget,
    items: *std.ArrayList([]const u8),
    notes: *Notes,
    kind: *Kind,

    /// `--name=value`, `if=value`: the value is usually a path; the help may
    /// say it is a directory, a user, a group or a host. True when done.
    fn assignedValue(self: *HelpSource) !bool {
        const ctx = self.ctx;
        const word = ctx.word;
        if (!(word.len > 1 and std.mem.indexOfScalar(u8, word, '=') != null and (word[0] == '-' or isAssignment(word)))) return false;
        const eq = std.mem.indexOfScalar(u8, ctx.raw, '=') orelse 0;
        var argument: []const u8 = "";
        if (self.external and word[0] == '-' and helpSafe(self.sh, self.command)) {
            if (findOption(try commandOptions(self.sh, self.arena, self.help.key, self.help.argv), ctx.raw[0 .. eq + 1])) |option| argument = option.argument;
        }
        self.kind.* = .paths;
        try completeArgumentValue(self.sh, self.arena, argumentKind(argument), ctx.raw[0 .. eq + 1], ctx.raw[eq + 1 ..], self.items);
        return self.items.items.len > 0 or word[0] == '-';
    }

    /// The options the help lists. True when some matched, to be kept in the
    /// order the help lists them, so `-a` stays beside `--all`.
    fn listedOptions(self: *HelpSource) !bool {
        if (!(self.external and self.ctx.word.len > 0 and self.ctx.word[0] == '-')) return false;
        const options = try commandOptions(self.sh, self.arena, self.help.key, self.help.argv);
        try appendOptions(self.arena, self.items, self.notes, options, self.ctx.word, self.ctx);
        return self.items.items.len > 0;
    }

    /// The value of the option before the word, or the subcommands the help
    /// lists. True when it offered some.
    fn subcommandsAndValues(self: *HelpSource) !bool {
        if (!(self.external and helpSafe(self.sh, self.command))) return false;
        const previous = self.previous;
        // The value of the option before the word: `tar -C <Tab>` takes a
        // directory, `--user <Tab>` a user.
        if (previous.len > 1 and previous[0] == '-' and std.mem.indexOfScalar(u8, previous, '=') == null) {
            if (findOption(try commandOptions(self.sh, self.arena, self.help.key, self.help.argv), previous)) |option| {
                if (option.argument.len > 0) {
                    self.kind.* = .paths;
                    try completeArgumentValue(self.sh, self.arena, argumentKind(option.argument), "", self.ctx.raw, self.items);
                    return true;
                }
            }
        }
        // Subcommands that `--help` lists under a "Commands:" heading, and
        // theirs in turn: `docker <Tab>`, `docker container <Tab>`.
        if (std.mem.indexOfScalar(u8, self.ctx.word, '/') == null) {
            if (try subcommandsAt(self.sh, self.arena, self.ctx, self.command)) |subcommands| {
                try appendNamed(self.arena, self.items, self.notes, subcommands, self.ctx.word);
                if (self.items.items.len > 0) return true;
            }
        }
        return false;
    }
};

/// Whether the command being completed is `zig build` while running it is
/// not allowed.
fn zigBuildBlocked(sh: *Shell, ctx: Context) bool {
    if (sh.config.workspace_exec) return false;
    const command = ctx.words[ctx.command_index.?];
    if (!eql(basename(command), "zig")) return false;
    const sub = firstPositional(ctx) orelse return false;
    return eql(sub, "build");
}

const HelpTarget = struct { key: []const u8, argv: []const []const u8 };

/// Whose `--help` describes the options at the cursor: the subcommand's
/// when the first argument is one the command lists, else the command's.
fn helpTarget(sh: *Shell, arena: Allocator, ctx: Context, command: []const u8) !HelpTarget {
    if (firstPositional(ctx)) |sub| {
        if (helpSafe(sh, command)) {
            for (try commandSubcommands(sh, arena, command, &.{ command, "--help" })) |entry| {
                if (!eql(entry.name, sub)) continue;
                return .{ .key = try std.fmt.allocPrint(arena, "{s} {s}", .{ command, sub }), .argv = try arena.dupe([]const u8, &.{ command, sub, "--help" }) };
            }
        }
    }
    return .{ .key = command, .argv = try arena.dupe([]const u8, &.{ command, "--help" }) };
}

/// The subcommands that may stand at the cursor: the command's own for the
/// first argument, a subcommand's for the second. Null when the word is a
/// later argument.
fn subcommandsAt(sh: *Shell, arena: Allocator, ctx: Context, command: []const u8) !?[]const Option {
    var before: std.ArrayList([]const u8) = .empty;
    for (positionals(ctx)) |arg| {
        if (arg.len > 0 and arg[0] != '-') try before.append(arena, arg);
    }
    const top = try commandSubcommands(sh, arena, command, &.{ command, "--help" });
    if (before.items.len == 0) return top;
    if (before.items.len > 1) return null;
    for (top) |entry| {
        if (!eql(entry.name, before.items[0])) continue;
        const key = try std.fmt.allocPrint(arena, "{s} {s}", .{ command, entry.name });
        return try cachedHelper(sh, arena, try std.mem.concat(arena, u8, &.{ "subcommands ", key }), &.{ command, entry.name, "--help" }, parseSubcommands);
    }
    return null;
}

fn commandSubcommands(sh: *Shell, arena: Allocator, command: []const u8, argv: []const []const u8) ![]const Option {
    return cachedHelper(sh, arena, try std.mem.concat(arena, u8, &.{ "subcommands ", command }), argv, parseSubcommands);
}

/// Whether `command --help` may run on a plain Tab. A program installed in
/// a system directory, or any compiled program, prints its help; a script
/// of the user's own in ~/bin might not read its arguments and do its job
/// instead, so it never runs unasked.
fn helpSafe(sh: *Shell, command: []const u8) bool {
    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = (proc.resolve(arena, command, sh.pathEnv()) catch return false) orelse return false;
    for ([_][]const u8{ "/usr/", "/bin/", "/sbin/", "/opt/", "/snap/", "/nix/", "/var/lib/flatpak/" }) |dir| {
        if (std.mem.startsWith(u8, path, dir)) return true;
    }
    const z = arena.dupeZ(u8, path) catch return false;
    const head = (fs.readFileAlloc(arena, z, 4) catch return false) orelse return false;
    return std.mem.startsWith(u8, head, "\x7fELF");
}

pub const ArgumentKind = enum { path, directory, user, group, host, signal };

/// What an option argument named `FILE`, `DIR`, `USER`... holds.
fn argumentKind(argument: []const u8) ArgumentKind {
    var upper: [64]u8 = undefined;
    const name = std.ascii.upperString(upper[0..@min(argument.len, upper.len)], argument[0..@min(argument.len, upper.len)]);
    if (std.mem.indexOf(u8, name, "DIR") != null) return .directory;
    if (std.mem.indexOf(u8, name, "GROUP") != null) return .group;
    if (std.mem.indexOf(u8, name, "USER") != null or std.mem.indexOf(u8, name, "OWNER") != null or std.mem.indexOf(u8, name, "LOGIN") != null) return .user;
    if (std.mem.indexOf(u8, name, "HOST") != null) return .host;
    if (std.mem.indexOf(u8, name, "SIG") != null) return .signal;
    return .path;
}

/// Completes `raw` as an argument of `kind`, after `before` (the
/// `--name=` it is glued to, or nothing).
pub fn completeArgumentValue(sh: *Shell, arena: Allocator, kind: ArgumentKind, before: []const u8, raw: []const u8, items: *std.ArrayList([]const u8)) !void {
    var values: std.ArrayList([]const u8) = .empty;
    const word = try dequote(arena, raw);
    switch (kind) {
        .path => try completePaths(sh, arena, raw, .all, &values),
        .directory => try completePaths(sh, arena, raw, .dirs, &values),
        .user, .group => {
            var names: std.ArrayList([]const u8) = .empty;
            try accountNames(arena, if (kind == .user) .users else .groups, word, &names);
            for (names.items) |name| try values.append(arena, try std.mem.concat(arena, u8, &.{ name, " " }));
        },
        .host => {
            var names: std.ArrayList([]const u8) = .empty;
            try hostNames(sh, arena, word, &names);
            for (names.items) |name| try values.append(arena, try std.mem.concat(arena, u8, &.{ name, " " }));
        },
        .signal => {
            var unused: Notes = .empty;
            try completeSignals(arena, word, "", &values, &unused);
        },
    }
    for (values.items) |value_text| try items.append(arena, try std.mem.concat(arena, u8, &.{ before, value_text }));
}

/// Commands with completion of their own arguments. Returns null to fall
/// back to options and paths, else whether to sort the candidates: options
/// and signals keep the order they come in.
fn completeKnownCommand(sh: *Shell, arena: Allocator, ctx: Context, name: []const u8, previous: []const u8, items: *std.ArrayList([]const u8), notes: *Notes, kind: *Kind) !?bool {
    const word = ctx.word;
    const dash = word.len > 0 and word[0] == '-';
    if (eql(name, "kill") and !std.mem.startsWith(u8, word, "%")) {
        if (eql(previous, "-s") or eql(previous, "-n")) {
            try completeSignals(arena, word, "", items, notes);
        } else if (dash) {
            try completeSignals(arena, word, "-", items, notes);
        } else {
            // In process id order, as /proc lists them.
            try completeProcesses(arena, word, .pids, items, notes);
        }
        return false;
    }
    return if (try completeKnownSorted(sh, arena, ctx, name, previous, items, notes, kind)) !dash else null;
}

fn completeKnownSorted(sh: *Shell, arena: Allocator, ctx: Context, name: []const u8, previous: []const u8, items: *std.ArrayList([]const u8), notes: *Notes, kind: *Kind) !bool {
    const word = ctx.word;
    const dash = word.len > 0 and word[0] == '-';
    if (eql(name, "git")) {
        try completeGit(sh, arena, ctx, items, notes);
        return true;
    }
    if ((eql(name, "make") or eql(name, "gmake")) and !dash) {
        try completeMake(sh, arena, ctx, items, kind);
        return true;
    }
    if ((eql(name, "ssh") or eql(name, "sftp") or eql(name, "scp") or eql(name, "rsync")) and !dash) {
        try completeHosts(sh, arena, ctx, name, items);
        return true;
    }
    if (eql(name, "fg") or eql(name, "bg") or eql(name, "wait") or eql(name, "disown")) {
        try completeJobs(sh, arena, word, items);
        return true;
    }
    if (eql(name, "kill")) {
        try completeJobs(sh, arena, word, items);
        return true;
    }
    if ((eql(name, "pkill") or eql(name, "killall") or eql(name, "pgrep") or eql(name, "pidof")) and !dash) {
        try completeProcesses(arena, word, .names, items, notes);
        return true;
    }
    if ((eql(name, "su") or eql(name, "passwd") or eql(name, "userdel") or eql(name, "usermod") or eql(name, "id") or eql(name, "groups") or eql(name, "runuser")) and !dash) {
        try completeArgumentValue(sh, arena, .user, "", ctx.raw, items);
        return true;
    }
    if ((eql(name, "chown") or eql(name, "chgrp")) and !dash and firstPositional(ctx) == null) {
        try completeOwner(sh, arena, ctx, eql(name, "chown"), items);
        return true;
    }
    if (isVariableCommand(name) and !dash and std.mem.indexOfScalar(u8, word, '=') == null) {
        try completeVariables(sh, arena, word, items, notes);
        return true;
    }
    if ((eql(name, "alias") or eql(name, "unalias")) and !dash and std.mem.indexOfScalar(u8, word, '=') == null) {
        try completeAliases(sh, arena, word, if (eql(name, "alias")) "=" else " ", items, notes);
        return true;
    }
    if (eql(name, "help") and !dash) {
        try completeBuiltinNames(arena, word, items, notes);
        return true;
    }
    if ((eql(name, "which") or eql(name, "type") or eql(name, "whereis") or eql(name, "hash")) and !dash) {
        kind.* = .commands;
        try completeCommands(sh, arena, ctx.raw, items);
        return true;
    }
    if (eql(name, "man") and !dash) {
        const section = if (previous.len > 0 and std.ascii.isDigit(previous[0]) and previous.len <= 3) previous else "";
        try completeManPages(sh, arena, word, section, items, notes);
        return true;
    }
    if (eql(name, "npm") or eql(name, "pnpm") or eql(name, "yarn") or eql(name, "bun")) {
        if (!dash) return completePackageManager(sh, arena, ctx, name, items, notes);
        return false;
    }
    if (eql(name, "cargo") or eql(name, "zig")) return completeSubcommandTool(sh, arena, ctx, name, items, notes);
    if ((eql(name, "docker") or eql(name, "podman") or eql(name, "docker-compose")) and !dash) {
        if (try completeComposeServices(sh, arena, ctx, name, items, notes)) return true;
    }
    if (eql(name, "systemctl")) return completeSystemctl(sh, arena, ctx, items, notes);
    return false;
}

fn completeMake(sh: *Shell, arena: Allocator, ctx: Context, items: *std.ArrayList([]const u8), kind: *Kind) !void {
    var targets: std.ArrayList([]const u8) = .empty;
    try makeTargets(sh, arena, ctx, &targets);
    try appendWithSuffix(arena, items, targets.items, ctx.word, " ");
    if (items.items.len == 0) {
        kind.* = .paths;
        try completePaths(sh, arena, ctx.raw, .all, items);
    }
}

/// `chown user:group`: users, then the groups after the colon. `chgrp` takes
/// groups only.
fn completeOwner(sh: *Shell, arena: Allocator, ctx: Context, with_user: bool, items: *std.ArrayList([]const u8)) !void {
    if (!with_user) return completeArgumentValue(sh, arena, .group, "", ctx.raw, items);
    if (std.mem.indexOfScalar(u8, ctx.raw, ':')) |colon| {
        try completeArgumentValue(sh, arena, .group, ctx.raw[0 .. colon + 1], ctx.raw[colon + 1 ..], items);
    } else {
        try completeArgumentValue(sh, arena, .user, "", ctx.raw, items);
    }
}

fn completeVariables(sh: *Shell, arena: Allocator, word: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    var names: std.ArrayList([]const u8) = .empty;
    try variableNames(sh, arena, word, &names);
    for (names.items) |variable| {
        const text = try std.mem.concat(arena, u8, &.{ variable, " " });
        try items.append(arena, text);
        try note(arena, notes, text, try variableValue(sh, arena, variable));
    }
}

fn completeAliases(sh: *Shell, arena: Allocator, word: []const u8, suffix: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    var it = sh.aliases.iterator();
    while (it.next()) |entry| {
        if (!wordMatches(entry.key_ptr.*, word)) continue;
        const text = try std.mem.concat(arena, u8, &.{ entry.key_ptr.*, suffix });
        try items.append(arena, text);
        try note(arena, notes, text, try visible(arena, entry.value_ptr.*));
    }
}

fn completeBuiltinNames(arena: Allocator, word: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    for (builtins.all()) |b| {
        if (!wordMatches(b.name, word)) continue;
        const text = try std.mem.concat(arena, u8, &.{ b.name, " " });
        try items.append(arena, text);
        try note(arena, notes, text, b.summary);
    }
}

fn isVariableCommand(name: []const u8) bool {
    for ([_][]const u8{ "unset", "export", "declare", "typeset", "readonly", "local", "let" }) |command| {
        if (eql(name, command)) return true;
    }
    return false;
}

/// Completes the path after the first `=` of `raw` (`--file=src/`,
/// `PREFIX=~/lo`), keeping what comes before it.
pub fn completeValue(sh: *Shell, arena: Allocator, raw: []const u8, items: *std.ArrayList([]const u8)) !void {
    const eq = std.mem.indexOfScalar(u8, raw, '=') orelse return;
    var values: std.ArrayList([]const u8) = .empty;
    try completePaths(sh, arena, raw[eq + 1 ..], .all, &values);
    for (values.items) |value_text| try items.append(arena, try std.mem.concat(arena, u8, &.{ raw[0 .. eq + 1], value_text }));
}

test "options record the argument they take" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const options = try parseOptions(arena_state.allocator(),
        \\  -C, --directory=DIR        change to directory DIR
        \\  -o FILE                    write to FILE
        \\      --color[=WHEN]         colorize
        \\  -u, --user <user>          run as user
        \\
    );
    try testing.expectEqualStrings("DIR", findOption(options, "-C").?.argument);
    try testing.expectEqualStrings("DIR", findOption(options, "--directory").?.argument);
    try testing.expectEqualStrings("FILE", findOption(options, "-o").?.argument);
    try testing.expectEqualStrings("", findOption(options, "--color").?.argument);
    try testing.expectEqualStrings("user", findOption(options, "--user").?.argument);
    try testing.expectEqual(ArgumentKind.directory, argumentKind("DIR"));
    try testing.expectEqual(ArgumentKind.user, argumentKind("user"));
    try testing.expectEqual(ArgumentKind.path, argumentKind("FILE"));
}

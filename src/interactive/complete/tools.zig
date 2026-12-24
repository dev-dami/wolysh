//! Package managers, build tools, `docker compose`, `systemctl` and `man`.

const std = @import("std");
const shellmod = @import("../../shell/shell.zig");
const fs = @import("../../base/fs.zig");
const workspace = @import("../../context/workspace.zig");
const match_mod = @import("../../context/completion/match.zig");
const candidates_mod = @import("../../context/completion/candidates.zig");
const line_mod = @import("../../context/completion/line.zig");
const helptext = @import("../../context/completion/helptext.zig");
const helper = @import("../../context/completion/helper.zig");
const options_mod = @import("options.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;

const wordMatches = match_mod.wordMatches;
const Notes = candidates_mod.Notes;
const note = candidates_mod.note;
const quote = candidates_mod.quote;
const eql = candidates_mod.eql;
const appendWithSuffix = candidates_mod.appendWithSuffix;
const contains = candidates_mod.contains;
const Context = line_mod.Context;
const Option = helptext.Option;
const parseNameList = helptext.parseNameList;
const helper_timeout_ms = helper.helper_timeout_ms;
const helper_output_max = helper.helper_output_max;
const runHelper = helper.runHelper;
const cachedHelper = helper.cachedHelper;
const commandOptions = helper.commandOptions;
const appendOptions = options_mod.appendOptions;

// --- cd, processes, signals, man pages ------------------------------------------------------

const man_sections = [_]struct { section: u8, description: []const u8 }{
    .{ .section = '1', .description = "user command" },
    .{ .section = '2', .description = "system call" },
    .{ .section = '3', .description = "library function" },
    .{ .section = '4', .description = "special file" },
    .{ .section = '5', .description = "file format" },
    .{ .section = '6', .description = "game" },
    .{ .section = '7', .description = "overview" },
    .{ .section = '8', .description = "admin command" },
};

/// The page name and section of a man page file name: `ls.1.gz` is `ls`
/// in section `1`, `printf.3p` is `printf` in `3p`.
pub fn manPageName(file: []const u8) ?struct { name: []const u8, section: []const u8 } {
    var rest = file;
    for ([_][]const u8{ ".gz", ".bz2", ".xz", ".zst", ".lzma", ".Z" }) |extension| {
        if (std.mem.endsWith(u8, rest, extension)) {
            rest = rest[0 .. rest.len - extension.len];
            break;
        }
    }
    const dot = std.mem.lastIndexOfScalar(u8, rest, '.') orelse return null;
    const section = rest[dot + 1 ..];
    if (dot == 0 or section.len == 0 or !(std.ascii.isDigit(section[0]) or section[0] == 'n')) return null;
    return .{ .name = rest[0..dot], .section = section };
}

/// Man page names from MANPATH (or the usual directories), described by
/// their section; `section` keeps only the pages of `man 3 ...`.
pub fn completeManPages(sh: *Shell, arena: Allocator, word: []const u8, section: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    const defaults = "/usr/share/man:/usr/local/share/man:/usr/local/man";
    const manpath = sh.getEnv("MANPATH") orelse defaults;
    var roots = std.mem.splitScalar(u8, manpath, ':');
    while (roots.next()) |configured| {
        // An empty MANPATH entry stands for the defaults.
        var root_list = std.mem.splitScalar(u8, if (configured.len == 0) defaults else configured, ':');
        while (root_list.next()) |root| {
            if (root.len == 0) continue;
            var top = fs.openDir(try arena.dupeZ(u8, root)) orelse continue;
            defer top.close();
            while (top.next()) |sub| {
                if (!std.mem.startsWith(u8, sub.name, "man") or sub.name.len < 4) continue;
                if (section.len > 0 and !std.mem.startsWith(u8, sub.name[3..], section)) continue;
                const dir = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ root, sub.name }, 0);
                var pages = fs.openDir(dir) orelse continue;
                defer pages.close();
                while (pages.next()) |page| {
                    const parsed = manPageName(page.name) orelse continue;
                    if (!wordMatches(parsed.name, word)) continue;
                    const text = try std.mem.concat(arena, u8, &.{ try quote(arena, parsed.name), " " });
                    try items.append(arena, text);
                    var description: []const u8 = "";
                    for (man_sections) |entry| {
                        if (entry.section == parsed.section[0]) description = entry.description;
                    }
                    try note(arena, notes, text, if (description.len > 0)
                        try std.fmt.allocPrint(arena, "{s} ({s})", .{ description, parsed.section })
                    else
                        try std.fmt.allocPrint(arena, "section {s}", .{parsed.section}));
                }
            }
        }
    }
}

// --- package managers, cargo, zig, systemctl ---------------------------------------------------

const npm_subcommands = [_][]const u8{
    "access",  "audit",   "cache", "ci",     "config", "dedupe", "exec",     "explain",   "init",
    "install", "link",    "list",  "login",  "logout", "ls",     "outdated", "pack",      "prune",
    "publish", "rebuild", "run",   "search", "start",  "stop",   "test",     "uninstall", "unpublish",
    "update",  "version", "view",  "why",
};
const pnpm_subcommands = [_][]const u8{ "add", "create", "dlx", "exec", "init", "install", "list", "outdated", "publish", "remove", "run", "start", "store", "test", "update", "why" };
const yarn_subcommands = [_][]const u8{ "add", "create", "dlx", "exec", "info", "init", "install", "list", "outdated", "publish", "remove", "run", "upgrade", "why" };
const bun_subcommands = [_][]const u8{ "add", "build", "create", "init", "install", "pm", "remove", "run", "test", "update", "upgrade", "x" };

/// The `scripts` of the nearest package.json at or above the current
/// directory, each with its command as the description.
fn packageScripts(sh: *Shell, arena: Allocator) ![]const Option {
    var dir: []const u8 = sh.cwd;
    while (true) {
        const path = try std.fmt.allocPrintSentinel(arena, "{s}/package.json", .{if (eql(dir, "/")) "" else dir}, 0);
        if (fs.readFileAlloc(arena, path, helper_output_max) catch null) |text| return parsePackageScripts(arena, text);
        if (dir.len <= 1) return &.{};
        const slash = std.mem.lastIndexOfScalar(u8, dir, '/') orelse return &.{};
        dir = if (slash == 0) "/" else dir[0..slash];
    }
}

pub fn parsePackageScripts(arena: Allocator, text: []const u8) Allocator.Error![]const Option {
    const package = try workspace.parsePackageJson(arena, text);
    return try projectOptions(arena, package.scripts);
}

/// Names from the project in the shape completion appends: a candidate and
/// what the menu says about it.
fn projectOptions(arena: Allocator, entries: []const workspace.Named) Allocator.Error![]const Option {
    const out = try arena.alloc(Option, entries.len);
    for (entries, out) |entry, *option| option.* = .{ .name = entry.name, .description = entry.description };
    return out;
}

pub fn appendNamed(arena: Allocator, items: *std.ArrayList([]const u8), notes: *Notes, entries: []const Option, word: []const u8) !void {
    for (entries) |entry| {
        if (!wordMatches(entry.name, word)) continue;
        const text = try std.mem.concat(arena, u8, &.{ try quote(arena, entry.name), " " });
        try items.append(arena, text);
        try note(arena, notes, text, entry.description);
    }
}

/// The words of a command after its name that are not options.
pub fn positionals(ctx: Context) []const []const u8 {
    return ctx.words[ctx.command_index.? + 1 .. ctx.cword];
}

pub fn firstPositional(ctx: Context) ?[]const u8 {
    for (positionals(ctx)) |arg| {
        if (arg.len > 0 and arg[0] != '-') return arg;
    }
    return null;
}

/// `npm run <script>`, and the subcommands; yarn, pnpm and bun also run a
/// script named in place of a subcommand.
pub fn completePackageManager(sh: *Shell, arena: Allocator, ctx: Context, name: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !bool {
    const word = ctx.word;
    const sub = firstPositional(ctx) orelse {
        const list: []const []const u8 = if (eql(name, "npm")) &npm_subcommands else if (eql(name, "pnpm")) &pnpm_subcommands else if (eql(name, "yarn")) &yarn_subcommands else &bun_subcommands;
        try appendWithSuffix(arena, items, list, word, " ");
        if (!eql(name, "npm")) try appendNamed(arena, items, notes, try packageScripts(sh, arena), word);
        return true;
    };
    if (eql(sub, "run") or eql(sub, "run-script")) {
        var count: usize = 0;
        for (positionals(ctx)) |arg| {
            if (arg.len > 0 and arg[0] != '-') count += 1;
        }
        if (count == 1) {
            try appendNamed(arena, items, notes, try packageScripts(sh, arena), word);
            return true;
        }
    }
    return false;
}

/// The compose subcommands that name a service first.
const compose_service_commands = [_][]const u8{ "up", "run", "logs", "exec", "restart", "stop" };

/// `docker compose up <Tab>` and `docker-compose up <Tab>` name a service of
/// the project's compose file, described by its image; `docker compose`
/// itself still completes subcommands from its help.
pub fn completeComposeServices(sh: *Shell, arena: Allocator, ctx: Context, name: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !bool {
    var index = ctx.command_index.? + 1;
    if (!eql(name, "docker-compose")) {
        if (index >= ctx.words.len or !eql(ctx.words[index], "compose")) return false;
        index += 1;
    }
    if (index >= ctx.words.len or !contains(&compose_service_commands, ctx.words[index])) return false;
    // Only the word right after the subcommand is a service; what follows
    // `docker compose exec <service>` is a command of its own.
    if (ctx.cword != index + 1) return false;
    const project = try workspace.current(sh);
    if (project.services.len == 0) return false;
    try appendNamed(arena, items, notes, try projectOptions(arena, project.services), ctx.word);
    return items.items.len > 0;
}

/// `cargo <subcommand>` from `cargo --list` and `zig <subcommand>` from
/// `zig help`, with descriptions; `zig build <step>` and `cargo -p` from the
/// project (`workspace.zig`); and the options of a subcommand from its
/// `--help`.
pub fn completeSubcommandTool(sh: *Shell, arena: Allocator, ctx: Context, name: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !bool {
    const word = ctx.word;
    const dash = word.len > 0 and word[0] == '-';
    const sub = firstPositional(ctx) orelse {
        if (dash) return false;
        const argv: []const []const u8 = if (eql(name, "cargo")) &.{ "cargo", "--list" } else &.{ "zig", "help" };
        const key = try std.mem.join(arena, " ", argv);
        try appendNamed(arena, items, notes, try cachedHelper(sh, arena, key, argv, parseNameList), word);
        return true;
    };
    if (eql(name, "cargo")) {
        // `cargo run -p <Tab>` names a workspace member and `cargo build
        // --bin <Tab>` a binary of this crate.
        const previous = if (ctx.cword > 0) ctx.words[ctx.cword - 1] else "";
        const members = eql(previous, "-p") or eql(previous, "--package");
        if (members or eql(previous, "--bin")) {
            const project = try workspace.current(sh);
            const entries = if (members) project.members else project.bins;
            try appendNamed(arena, items, notes, try projectOptions(arena, entries), word);
            if (items.items.len > 0) return true;
        }
    }
    if (dash) {
        // `zig build --help` runs build.zig before it prints anything, so
        // options of `zig build` wait for `workspace_exec` like the steps do.
        if (eql(name, "zig") and eql(sub, "build") and !sh.config.workspace_exec) return false;
        const key = try std.fmt.allocPrint(arena, "{s} {s}", .{ name, sub });
        try appendOptions(arena, items, notes, try commandOptions(sh, arena, key, &.{ name, sub, "--help" }), word, ctx);
        return items.items.len > 0;
    }
    if (eql(name, "zig") and eql(sub, "build")) {
        // The project's own steps, from `zig build -l` once per build.zig.
        try appendNamed(arena, items, notes, try projectOptions(arena, try workspace.zigSteps(sh)), word);
        return items.items.len > 0;
    }
    return false;
}

const systemctl_subcommands = [_]Option{
    .{ .name = "status", .description = "Show runtime status of units" },
    .{ .name = "start", .description = "Start units" },
    .{ .name = "stop", .description = "Stop units" },
    .{ .name = "restart", .description = "Restart units" },
    .{ .name = "reload", .description = "Reload units" },
    .{ .name = "try-restart", .description = "Restart units if running" },
    .{ .name = "enable", .description = "Enable unit files" },
    .{ .name = "disable", .description = "Disable unit files" },
    .{ .name = "reenable", .description = "Reenable unit files" },
    .{ .name = "is-active", .description = "Check whether units are active" },
    .{ .name = "is-enabled", .description = "Check whether unit files are enabled" },
    .{ .name = "is-failed", .description = "Check whether units are failed" },
    .{ .name = "mask", .description = "Mask unit files" },
    .{ .name = "unmask", .description = "Unmask unit files" },
    .{ .name = "cat", .description = "Show unit files" },
    .{ .name = "edit", .description = "Edit unit files" },
    .{ .name = "show", .description = "Show unit properties" },
    .{ .name = "kill", .description = "Send a signal to the processes of units" },
    .{ .name = "reset-failed", .description = "Reset the failed state of units" },
    .{ .name = "list-units", .description = "List loaded units" },
    .{ .name = "list-unit-files", .description = "List installed unit files" },
    .{ .name = "list-timers", .description = "List timer units" },
    .{ .name = "daemon-reload", .description = "Reload the systemd manager configuration" },
    .{ .name = "reboot", .description = "Shut down and reboot the system" },
    .{ .name = "poweroff", .description = "Shut down and power off the system" },
    .{ .name = "suspend", .description = "Suspend the system" },
};

/// Unit names with descriptions from `systemctl list-units --plain` output
/// (unit, load, active, sub, description) or names alone from
/// `list-unit-files` output (unit, state, preset).
pub fn parseUnits(arena: Allocator, text: []const u8, described: bool) Allocator.Error![]const Option {
    var out: std.ArrayList(Option) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const unit = fields.next() orelse continue;
        if (std.mem.indexOfScalar(u8, unit, '.') == null) continue;
        var description: []const u8 = "";
        if (described) {
            var skipped: usize = 0;
            while (skipped < 3) : (skipped += 1) _ = fields.next();
            description = std.mem.trim(u8, fields.rest(), " \t");
        }
        try out.append(arena, .{ .name = unit, .description = description });
    }
    return out.items;
}

pub fn completeSystemctl(sh: *Shell, arena: Allocator, ctx: Context, items: *std.ArrayList([]const u8), notes: *Notes) !bool {
    const word = ctx.word;
    if (word.len > 0 and word[0] == '-') return false;
    const sub = firstPositional(ctx) orelse {
        try appendNamed(arena, items, notes, &systemctl_subcommands, word);
        return true;
    };
    const user = contains(positionals(ctx), "--user");
    const files_only = eql(sub, "enable") or eql(sub, "disable") or eql(sub, "reenable") or eql(sub, "mask") or
        eql(sub, "unmask") or eql(sub, "is-enabled") or eql(sub, "edit");
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.append(arena, "systemctl");
    if (user) try argv.append(arena, "--user");
    if (files_only) {
        try argv.appendSlice(arena, &.{ "list-unit-files", "--no-legend", "--no-pager" });
    } else {
        try argv.appendSlice(arena, &.{ "list-units", "--all", "--plain", "--no-legend", "--no-pager" });
    }
    const output = runHelper(sh, arena, argv.items, helper_timeout_ms, false) orelse return true;
    try appendNamed(arena, items, notes, try parseUnits(arena, output, !files_only), word);
    return true;
}

// --- make, hosts, jobs, users ---------------------------------------------------------------

pub fn makeTargets(sh: *Shell, arena: Allocator, ctx: Context, out: *std.ArrayList([]const u8)) !void {
    var directory: ?[]const u8 = null;
    var file: ?[]const u8 = null;
    var i = ctx.command_index.? + 1;
    while (i < ctx.words.len) : (i += 1) {
        if (i == ctx.cword) continue;
        const arg = ctx.words[i];
        if ((eql(arg, "-f") or eql(arg, "--file") or eql(arg, "--makefile")) and i + 1 < ctx.words.len) {
            file = ctx.words[i + 1];
            i += 1;
        } else if ((eql(arg, "-C") or eql(arg, "--directory")) and i + 1 < ctx.words.len) {
            directory = ctx.words[i + 1];
            i += 1;
        } else if (std.mem.startsWith(u8, arg, "--file=")) {
            file = arg["--file=".len..];
        } else if (std.mem.startsWith(u8, arg, "--directory=")) {
            directory = arg["--directory=".len..];
        }
    }
    const base = if (directory) |dir| try sh.tildeExpand(arena, dir) else ".";
    const names: []const []const u8 = if (file) |f| &.{f} else &.{ "GNUmakefile", "makefile", "Makefile" };
    for (names) |name| {
        const path = if (name.len > 0 and name[0] == '/') name else try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, name });
        const text = (fs.readFileAlloc(arena, try arena.dupeZ(u8, path), helper_output_max) catch null) orelse continue;
        try workspace.parseMakeTargets(arena, text, out);
        return;
    }
}

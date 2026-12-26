//! `git`: subcommands, branches, tags and changed files.

const std = @import("std");
const shellmod = @import("../../shell/shell.zig");
const match_mod = @import("../../context/completion/match.zig");
const candidates_mod = @import("../../context/completion/candidates.zig");
const line_mod = @import("../../context/completion/line.zig");
const paths_mod = @import("../../context/completion/paths.zig");
const helptext = @import("../../context/completion/helptext.zig");
const helper = @import("../../context/completion/helper.zig");
const options_mod = @import("options.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;

const wordMatches = match_mod.wordMatches;
const pathMatches = match_mod.pathMatches;
const Notes = candidates_mod.Notes;
const note = candidates_mod.note;
const quote = candidates_mod.quote;
const eql = candidates_mod.eql;
const ownLines = candidates_mod.ownLines;
const contains = candidates_mod.contains;
const Context = line_mod.Context;
const completePaths = paths_mod.completePaths;
const parseNameList = helptext.parseNameList;
const helper_timeout_ms = helper.helper_timeout_ms;
const runHelper = helper.runHelper;
const cachedHelper = helper.cachedHelper;
const commandOptions = helper.commandOptions;
const appendOptions = options_mod.appendOptions;

const ref_subcommands = [_][]const u8{
    "checkout",     "switch",     "merge",    "rebase",      "branch",    "log",      "diff",     "reset",
    "show",         "revert",     "tag",      "cherry-pick", "rev-parse", "rev-list", "describe", "shortlog",
    "format-patch", "range-diff", "difftool", "whatchanged", "bisect",    "worktree",
};
const remote_subcommands = [_][]const u8{ "push", "pull", "fetch" };

fn gitLines(sh: *Shell, arena: Allocator, argv: []const []const u8) ![]const []const u8 {
    const output = runHelper(sh, arena, argv, helper_timeout_ms, false) orelse return &.{};
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, output, "\r\n");
    while (it.next()) |line| try lines.append(arena, std.mem.trim(u8, line, " \t"));
    return lines.items;
}

fn gitSubcommands(sh: *Shell, arena: Allocator) ![]const []const u8 {
    if (helper.cache.git_commands) |names| return names;
    const names = try gitLines(sh, arena, &.{ "git", "--list-cmds=main,others,alias,nohelpers" });
    // Cache only a real answer, so a timeout is retried next time.
    if (names.len == 0) return names;
    if (helper.cache.gpa == null) helper.cache.gpa = std.heap.smp_allocator;
    helper.cache.git_commands = try ownLines(helper.cache.gpa.?, names);
    return helper.cache.git_commands.?;
}

/// Where the subcommand stands, after the global options that take a value.
fn subcommandIndex(ctx: Context) ?usize {
    var i = ctx.command_index.? + 1;
    while (i < ctx.cword) : (i += 1) {
        const arg = ctx.words[i];
        if (eql(arg, "-C") or eql(arg, "-c") or eql(arg, "--git-dir") or eql(arg, "--work-tree") or eql(arg, "--namespace")) {
            i += 1;
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') continue;
        return i;
    }
    return null;
}

pub fn completeGit(sh: *Shell, arena: Allocator, ctx: Context, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    const words = ctx.words;
    const word = ctx.word;
    const sub_index = subcommandIndex(ctx) orelse {
        if (std.mem.startsWith(u8, word, "-")) return;
        const descriptions = try cachedHelper(sh, arena, "git help -a", &.{ "git", "help", "-a" }, parseNameList);
        for (try gitSubcommands(sh, arena)) |name| {
            if (!wordMatches(name, word)) continue;
            const text = try std.mem.concat(arena, u8, &.{ name, " " });
            try items.append(arena, text);
            for (descriptions) |entry| {
                if (eql(entry.name, name)) try note(arena, notes, text, entry.description);
            }
        }
        return;
    };
    const subcommand = words[sub_index];
    for (words[sub_index + 1 .. ctx.cword]) |arg| {
        if (eql(arg, "--")) return completePaths(sh, arena, ctx.raw, .all, items);
    }
    if (std.mem.startsWith(u8, word, "-")) {
        const key = try std.fmt.allocPrint(arena, "git {s}", .{subcommand});
        const options = try commandOptions(sh, arena, key, &.{ "git", subcommand, "-h" });
        try appendOptions(arena, items, notes, options, word, ctx);
        return;
    }

    if (contains(&remote_subcommands, subcommand)) {
        var positional: usize = 0;
        for (words[sub_index + 1 .. ctx.cword]) |arg| {
            if (arg.len > 0 and arg[0] != '-') positional += 1;
        }
        if (positional == 0) {
            for (try gitLines(sh, arena, &.{ "git", "remote" })) |remote| {
                if (!wordMatches(remote, word)) continue;
                const text = try std.mem.concat(arena, u8, &.{ remote, " " });
                try items.append(arena, text);
                try note(arena, notes, text, "remote");
            }
        } else {
            try appendRefs(sh, arena, word, items, notes);
        }
        return;
    }
    if (eql(subcommand, "add") or eql(subcommand, "restore") or eql(subcommand, "stage")) {
        // The files git would act on, as fish offers them.
        try appendChangedFiles(sh, arena, word, !eql(subcommand, "restore"), items, notes);
        if (items.items.len > 0) return;
    }
    if (contains(&ref_subcommands, subcommand)) {
        try appendRefs(sh, arena, word, items, notes);
        if (items.items.len > 0) return;
    }
    try completePaths(sh, arena, ctx.raw, .all, items);
}

/// Branches, tags and remote branches, each described as such.
fn appendRefs(sh: *Shell, arena: Allocator, word: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    const kinds = [_]struct { prefix: []const u8, description: []const u8 }{
        .{ .prefix = "refs/heads/", .description = "branch" },
        .{ .prefix = "refs/tags/", .description = "tag" },
        .{ .prefix = "refs/remotes/", .description = "remote branch" },
    };
    for (try gitLines(sh, arena, &.{ "git", "for-each-ref", "--format=%(refname)", "refs/heads", "refs/tags", "refs/remotes" })) |ref| {
        for (kinds) |ref_kind| {
            if (!std.mem.startsWith(u8, ref, ref_kind.prefix)) continue;
            const name = ref[ref_kind.prefix.len..];
            if (std.mem.endsWith(u8, name, "/HEAD") or !wordMatches(name, word)) break;
            const text = try std.mem.concat(arena, u8, &.{ name, " " });
            try items.append(arena, text);
            try note(arena, notes, text, ref_kind.description);
            break;
        }
    }
}

/// Modified and deleted files, and untracked ones when `untracked` is set,
/// relative to the current directory, from `git ls-files -t`.
fn appendChangedFiles(sh: *Shell, arena: Allocator, word: []const u8, untracked: bool, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    const argv: []const []const u8 = if (untracked)
        &.{ "git", "ls-files", "-t", "-z", "--modified", "--deleted", "--others", "--exclude-standard" }
    else
        &.{ "git", "ls-files", "-t", "-z", "--modified", "--deleted" };
    const output = runHelper(sh, arena, argv, helper_timeout_ms, false) orelse return;
    var entries = std.mem.tokenizeScalar(u8, output, 0);
    while (entries.next()) |entry| {
        if (entry.len < 3 or entry[1] != ' ') continue;
        const path = entry[2..];
        if (!pathMatches(path, word)) continue;
        const description: []const u8 = switch (entry[0]) {
            'C' => "modified",
            'R' => "deleted",
            '?' => "untracked",
            else => "",
        };
        const text = try std.mem.concat(arena, u8, &.{ try quote(arena, path), " " });
        try items.append(arena, text);
        // A deleted file is listed as changed too; the later, more exact
        // tag wins.
        if (description.len > 0) try notes.put(arena, text, description);
    }
}

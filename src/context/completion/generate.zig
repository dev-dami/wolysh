//! Programmable completion: what `complete -F`, `-W` and the rest produce.

const std = @import("std");
const shellmod = @import("../../shell/shell.zig");
const builtins = @import("../../exec/builtin.zig");
const compspec = @import("spec.zig");
const fs = @import("../../base/fs.zig");
const sys = @import("../../base/sys.zig");
const proc = @import("../../base/proc.zig");
const glob = @import("../../shell/glob.zig");
const value = @import("../../base/value.zig");
const expand = @import("../../shell/expand.zig");
const bindings = @import("../../shell/bindings.zig");
const set_options = @import("../../shell/set_options.zig");
const shopt_names = @import("../../shell/shopt_names.zig");
const match_mod = @import("match.zig");
const candidates_mod = @import("candidates.zig");
const line_mod = @import("line.zig");
const paths_mod = @import("paths.zig");
const names_mod = @import("names.zig");
const helper = @import("helper.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const Spec = compspec.Spec;

const quotePath = candidates_mod.quotePath;
const Context = line_mod.Context;
const completePaths = paths_mod.completePaths;
const pathNames = paths_mod.pathNames;
const variableNames = names_mod.variableNames;
const commandNames = names_mod.commandNames;
const isExternal = names_mod.isExternal;
const hostNames = names_mod.hostNames;
const accountNames = names_mod.accountNames;
const serviceNames = names_mod.serviceNames;
const runHelper = helper.runHelper;

const command_spec_timeout_ms = 2000;

// --- programmable completion -------------------------------------------------------------

pub const Request = struct {
    command: []const u8 = "",
    word: []const u8 = "",
    previous: []const u8 = "",
    line: []const u8 = "",
    point: usize = 0,
    words: []const []const u8 = &.{},
    cword: usize = 0,
};

pub fn programmable(sh: *Shell, arena: Allocator, line: []const u8, cursor: usize, ctx: Context, spec: Spec, items: *std.ArrayList([]const u8)) !bool {
    if (!match_mod.scan.helpers_allowed) return true;
    // No command index: the word being completed is the command name itself,
    // so the function sees every word of the line.
    const first = ctx.command_index orelse 0;
    const request = Request{
        .command = if (ctx.command_index != null) ctx.words[first] else "",
        .word = ctx.word,
        .previous = if (ctx.cword > first) ctx.words[ctx.cword - 1] else "",
        .line = line[ctx.line_start..ctx.line_end],
        .point = cursor - ctx.line_start,
        .words = ctx.words[first..],
        .cword = ctx.cword - first,
    };
    // `compopt` with no command name, run from a completion function, edits
    // the options of the specification being used.
    var opts = spec.options;
    compspec.active_options = &opts;
    defer compspec.active_options = null;
    var candidates: std.ArrayList([]const u8) = .empty;
    try generate(sh, arena, spec, request, &candidates);
    if (opts.plusdirs) try pathNames(sh, arena, ctx.word, .dirs, &candidates);

    const filenames = opts.filenames or spec.actions.file or spec.actions.directory or opts.plusdirs;
    for (candidates.items) |candidate| {
        if (filenames) {
            const expanded = try sh.tildeExpand(arena, candidate);
            const is_dir = fs.isDir(try arena.dupeZ(u8, expanded));
            const text = if (opts.noquote) candidate else try quotePath(arena, candidate);
            const suffix: []const u8 = if (is_dir) "/" else if (opts.nospace) "" else " ";
            try items.append(arena, try std.mem.concat(arena, u8, &.{ text, suffix }));
        } else {
            const suffix: []const u8 = if (opts.nospace) "" else " ";
            try items.append(arena, try std.mem.concat(arena, u8, &.{ candidate, suffix }));
        }
    }

    if (items.items.len == 0) {
        if (opts.dirnames) {
            try completePaths(sh, arena, ctx.raw, .dirs, items);
        } else if (opts.default or opts.bashdefault) {
            try completePaths(sh, arena, ctx.raw, .all, items);
        }
    }
    return !opts.nosort;
}

/// Builtins, plus the `.`, `eval` and `source` the builtin table lacks.
fn builtinAndSourceNames(arena: Allocator, word: []const u8, generated: *std.ArrayList([]const u8)) !void {
    for (builtins.all()) |b| if (std.mem.startsWith(u8, b.name, word)) try generated.append(arena, b.name);
    for ([_][]const u8{ ".", "eval", "source" }) |name| if (std.mem.startsWith(u8, name, word)) try generated.append(arena, name);
}

/// The names `-A action` options ask for, in bash's order.
fn actionCandidates(sh: *Shell, arena: Allocator, actions: compspec.Actions, word: []const u8, generated: *std.ArrayList([]const u8)) !void {
    if (actions.alias) {
        var it = sh.aliases.keyIterator();
        while (it.next()) |name| if (std.mem.startsWith(u8, name.*, word)) try generated.append(arena, try arena.dupe(u8, name.*));
    }
    if (actions.builtin) {
        try builtinAndSourceNames(arena, word, generated);
    }
    if (actions.command) try commandNames(sh, arena, word, generated);
    if (actions.directory) try pathNames(sh, arena, word, .dirs, generated);
    if (actions.@"export") {
        var it = sh.env.keyIterator();
        while (it.next()) |name| if (std.mem.startsWith(u8, name.*, word)) try generated.append(arena, try arena.dupe(u8, name.*));
    }
    if (actions.file) try pathNames(sh, arena, word, .all, generated);
    if (actions.function) {
        var it = sh.funcs.keyIterator();
        while (it.next()) |name| if (std.mem.startsWith(u8, name.*, word)) try generated.append(arena, try arena.dupe(u8, name.*));
    }
    if (actions.group) try accountNames(arena, .groups, word, generated);
    if (actions.hostname) try hostNames(sh, arena, word, generated);
    if (actions.job or actions.running or actions.stopped) {
        for (sh.jobs.jobs.items) |job| {
            if (job.state == .done) continue;
            if (!actions.job and !(actions.running and job.state == .running) and !(actions.stopped and job.state == .stopped)) continue;
            const job_name = std.mem.sliceTo(job.command, ' ');
            if (std.mem.startsWith(u8, job_name, word)) try generated.append(arena, job_name);
        }
    }
    if (actions.keyword) {
        const keywords = [_][]const u8{ "!", "case", "coproc", "do", "done", "elif", "else", "esac", "fi", "fn", "for", "function", "if", "in", "let", "return", "select", "then", "time", "until", "while", "{", "}" };
        for (keywords) |keyword| if (std.mem.startsWith(u8, keyword, word)) try generated.append(arena, keyword);
    }
    if (actions.signal) {
        var number: u32 = 1;
        while (number < 32) : (number += 1) {
            const signal_name = proc.signalName(number);
            if (signal_name.len == 0 or std.ascii.isDigit(signal_name[0])) continue;
            const full = try std.fmt.allocPrint(arena, "SIG{s}", .{signal_name});
            if (std.mem.startsWith(u8, full, word)) try generated.append(arena, full);
        }
    }
    if (actions.user) try accountNames(arena, .users, word, generated);
    if (actions.variable) try variableNames(sh, arena, word, generated);
    if (actions.arrayvar) {
        var it = sh.vars.iterator();
        while (it.next()) |entry| {
            const is_array = switch (entry.value_ptr.*) {
                .list, .map => true,
                else => false,
            };
            if (is_array and std.mem.startsWith(u8, entry.key_ptr.*, word)) try generated.append(arena, try arena.dupe(u8, entry.key_ptr.*));
        }
    }
    if (actions.binding) {
        for (bindings.functionNames()) |name| if (std.mem.startsWith(u8, name, word)) try generated.append(arena, name);
    }
    if (actions.enabled or actions.disabled) {
        for (builtins.all()) |b| {
            if (!std.mem.startsWith(u8, b.name, word)) continue;
            const on = builtins.isEnabled(b.name);
            if ((on and actions.enabled) or (!on and actions.disabled)) try generated.append(arena, b.name);
        }
    }
    if (actions.helptopic) {
        try builtinAndSourceNames(arena, word, generated);
    }
    if (actions.service) try serviceNames(arena, word, generated);
    if (actions.setopt) {
        var index: usize = 0;
        while (index < set_options.options.len) : (index += 1) {
            const name = set_options.options[index].name;
            if (std.mem.startsWith(u8, name, word)) try generated.append(arena, name);
        }
    }
    if (actions.shopt) {
        for (shopt_names.names) |name| if (std.mem.startsWith(u8, name, word)) try generated.append(arena, name);
    }
}

/// The candidates a specification produces for `request.word`, in bash's
/// order: actions, `-G`, `-W`, `-F`, `-C`, then the `-X` filter and the
/// `-P`/`-S` affixes. Shared by Tab and `compgen`.
pub fn generate(sh: *Shell, arena: Allocator, spec: Spec, request: Request, out: *std.ArrayList([]const u8)) !void {
    const word = request.word;
    var generated: std.ArrayList([]const u8) = .empty;
    try actionCandidates(sh, arena, spec.actions, word, &generated);

    if (spec.glob) |pattern| {
        var matches: std.ArrayList([]const u8) = .empty;
        if (try glob.glob(arena, pattern, &matches)) try generated.appendSlice(arena, matches.items);
    }
    if (spec.words) |list| {
        const expanded = if (std.mem.indexOfAny(u8, list, "$`") != null)
            expand.expandLiteral(sh, arena, list) catch list
        else
            list;
        var it = std.mem.tokenizeAny(u8, expanded, " \t\n");
        while (it.next()) |candidate| if (std.mem.startsWith(u8, candidate, word)) try generated.append(arena, candidate);
    }
    if (spec.function) |function| try callFunction(sh, arena, function, request, &generated);
    if (spec.command) |command| try runCompletionCommand(sh, arena, command, request, &generated);

    for (generated.items) |candidate| {
        if (spec.filter) |filter| {
            if (filterRemoves(arena, filter, word, candidate)) continue;
        }
        if (spec.prefix != null or spec.suffix != null) {
            try out.append(arena, try std.mem.concat(arena, u8, &.{ spec.prefix orelse "", candidate, spec.suffix orelse "" }));
        } else {
            try out.append(arena, candidate);
        }
    }
}

/// `-X pattern` removes matching candidates; a leading `!` inverts it, and
/// `&` stands for the word being completed.
fn filterRemoves(arena: Allocator, filter: []const u8, word: []const u8, candidate: []const u8) bool {
    var pattern = filter;
    var negate = false;
    if (pattern.len > 0 and pattern[0] == '!') {
        negate = true;
        pattern = pattern[1..];
    }
    const with_word = std.mem.replaceOwned(u8, arena, pattern, "&", word) catch pattern;
    const matched = glob.matchSegment(with_word, candidate);
    return if (negate) !matched else matched;
}

/// Quotes `text` as one wsh word.
fn shellQuote(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.append(arena, '\'');
    for (text) |c| {
        if (c == '\'') {
            try out.appendSlice(arena, "'\\''");
        } else {
            try out.append(arena, c);
        }
    }
    try out.append(arena, '\'');
    return out.items;
}

/// Sets COMP_LINE and COMP_POINT in the environment, and COMP_WORDS and
/// COMP_CWORD as shell variables, for the duration of a completion call.
const CompletionVariables = struct {
    sh: *Shell,

    fn set(sh: *Shell, arena: Allocator, request: Request) !CompletionVariables {
        try sh.setEnv("COMP_LINE", request.line);
        try sh.setEnv("COMP_POINT", try std.fmt.allocPrint(arena, "{d}", .{request.point}));
        const list = try arena.alloc(value.Value, request.words.len);
        for (request.words, list) |word, *item| item.* = .{ .string = word };
        try sh.setVar("COMP_WORDS", .{ .list = list });
        try sh.setVar("COMP_CWORD", .{ .int = @intCast(request.cword) });
        return .{ .sh = sh };
    }

    fn clear(self: CompletionVariables) void {
        _ = self.sh.unsetEnv("COMP_LINE");
        _ = self.sh.unsetEnv("COMP_POINT");
        _ = self.sh.unsetVar("COMP_WORDS");
        _ = self.sh.unsetVar("COMP_CWORD");
    }
};

/// `-F function`: runs the function with the command, the word and the
/// previous word as `$1 $2 $3`, then reads COMPREPLY (a list, or a string
/// with one candidate per line).
fn callFunction(sh: *Shell, arena: Allocator, function: []const u8, request: Request, out: *std.ArrayList([]const u8)) !void {
    if (sh.getFunc(function) == null) {
        var buf: [256]u8 = undefined;
        sys.writeStr(sh.default_err, std.fmt.bufPrint(&buf, "\nwsh: completion: function `{s}' not found\n", .{function}) catch "\nwsh: completion: function not found\n");
        return;
    }
    const run = sh.trap_runner orelse return;

    const variables = try CompletionVariables.set(sh, arena, request);
    defer variables.clear();
    _ = sh.unsetVar("COMPREPLY");
    defer _ = sh.unsetVar("COMPREPLY");

    const source = try std.fmt.allocPrint(arena, "{s} {s} {s} {s}", .{
        function,
        try shellQuote(arena, request.command),
        try shellQuote(arena, request.word),
        try shellQuote(arena, request.previous),
    });
    const saved_status = sh.last_status;
    _ = run(sh, source, 1);
    sh.last_status = saved_status;

    const reply = sh.getVar("COMPREPLY") orelse return;
    switch (reply) {
        .list => |entries| for (entries) |entry| {
            try out.append(arena, try entry.renderAlloc(arena));
        },
        .string => |text| {
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |candidate| if (candidate.len > 0) try out.append(arena, try arena.dupe(u8, candidate));
        },
        .none => {},
        else => try out.append(arena, try reply.renderAlloc(arena)),
    }
}

/// `-C command`: runs the command with the command name, the word and the
/// previous word as arguments; each output line is a candidate.
fn runCompletionCommand(sh: *Shell, arena: Allocator, command: []const u8, request: Request, out: *std.ArrayList([]const u8)) !void {
    const variables = try CompletionVariables.set(sh, arena, request);
    defer variables.clear();

    var output: ?[]const u8 = null;
    const simple = std.mem.indexOfAny(u8, command, "'\"\\$`;|&<>(){}*?[]~") == null;
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, command, " \t");
    while (it.next()) |part| try parts.append(arena, part);
    if (parts.items.len == 0) return;

    if (simple and isExternal(sh, parts.items[0])) {
        try parts.appendSlice(arena, &.{ request.command, request.word, request.previous });
        output = runHelper(sh, arena, parts.items, command_spec_timeout_ms, false);
    } else {
        // A function, alias or shell text: run it through the shell, with
        // stdin off the terminal.
        const runner = sh.subst_runner orelse return;
        const source = try std.fmt.allocPrint(arena, "{s} {s} {s} {s}", .{
            command,
            try shellQuote(arena, request.command),
            try shellQuote(arena, request.word),
            try shellQuote(arena, request.previous),
        });
        const null_fd = sys.openRead("/dev/null") orelse return;
        defer sys.closeFd(null_fd);
        const saved_in = sh.default_in;
        const saved_status = sh.last_status;
        sh.default_in = null_fd;
        defer {
            sh.default_in = saved_in;
            sh.last_status = saved_status;
        }
        output = runner(sh, source, arena) catch null;
    }

    var lines = std.mem.splitScalar(u8, output orelse return, '\n');
    while (lines.next()) |candidate| if (candidate.len > 0) try out.append(arena, candidate);
}

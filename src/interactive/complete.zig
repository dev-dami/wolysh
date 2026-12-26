//! Tab completion: commands, files, directories and variables; programmable
//! completion registered with `complete`; and built-in argument completion
//! for `cd`/`pushd`, `git`, `make`, the ssh family, job specs, `~user`,
//! processes and signals, man pages, package scripts, subcommands and
//! options with their descriptions.
//!
//! When the typed word matches nothing as a prefix, completion tries again
//! without case, then as a substring, then as a fuzzy subsequence, as fish
//! does. A path with abbreviated directories (`/u/l/b`) expands one unique
//! match for each directory, as zsh does.
//!
//! External helpers (`git`, `cmd --help`) run with stdin and stderr on
//! /dev/null and a one-second timeout, so a slow or hung program never
//! blocks the editor for long. Completion never runs while it is disabled.

const std = @import("std");
const os = @import("../base/os.zig");
const shellmod = @import("../shell/shell.zig");
const compspec = @import("../context/completion/spec.zig");
const fs = @import("../base/fs.zig");
const command_suggest = @import("../exec/command_suggest.zig");
const fuzzy = @import("../base/fuzzy.zig");
const globhint = @import("globhint.zig");
const testShell = @import("../testing.zig").shell;
const match_mod = @import("../context/completion/match.zig");
const candidates_mod = @import("../context/completion/candidates.zig");
const line_mod = @import("../context/completion/line.zig");
const paths_mod = @import("../context/completion/paths.zig");
const names_mod = @import("../context/completion/names.zig");
const describe_mod = @import("complete/describe.zig");
const helptext = @import("../context/completion/helptext.zig");
const helper = @import("../context/completion/helper.zig");
const generate = @import("../context/completion/generate.zig");
const arguments = @import("complete/arguments.zig");
const processes = @import("complete/processes.zig");
const tools = @import("complete/tools.zig");
const fixture = @import("complete/fixture.zig");
const sort = @import("../base/sort.zig");

const linux = os.linux;
const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const MatchMode = match_mod.MatchMode;
const Notes = candidates_mod.Notes;
const basename = candidates_mod.basename;
const eql = candidates_mod.eql;
const isBlankByte = line_mod.isBlankByte;
const isAssignment = line_mod.isAssignment;
const hasUnquotedGlob = line_mod.hasUnquotedGlob;
const variableReference = line_mod.variableReference;
const completePaths = paths_mod.completePaths;
const completeVariables = names_mod.completeVariables;
const variableNames = names_mod.variableNames;
const completeCommands = names_mod.completeCommands;
const programmable = generate.programmable;
const completeArgument = arguments.completeArgument;
const ArgumentKind = arguments.ArgumentKind;
const completeArgumentValue = arguments.completeArgumentValue;
const completeValue = arguments.completeValue;
const BigDir = fixture.BigDir;

pub const Result = candidates_mod.Result;
pub const Kind = candidates_mod.Kind;
pub const commonPrefix = candidates_mod.commonPrefix;
pub const Context = line_mod.Context;
pub const dequote = line_mod.dequote;
pub const parseLine = line_mod.parseLine;
pub const parseSshConfigHosts = names_mod.parseSshConfigHosts;
pub const parseKnownHosts = names_mod.parseKnownHosts;
pub const describe_limit = describe_mod.describe_limit;
pub const describe = describe_mod.describe;
pub const styles = describe_mod.styles;
pub const lsColor = describe_mod.lsColor;
pub const Option = helptext.Option;
pub const parseOptions = helptext.parseOptions;
pub const parseSubcommands = helptext.parseSubcommands;
pub const parseNameList = helptext.parseNameList;
pub const parseLongOptions = helptext.parseLongOptions;
pub const resetCaches = helper.resetCaches;
pub const Request = generate.Request;
pub const Process = processes.Process;
pub const parseProcStatus = processes.parseProcStatus;
pub const manPageName = tools.manPageName;
pub const parsePackageScripts = tools.parsePackageScripts;
pub const parseUnits = tools.parseUnits;

// --- entry point ----------------------------------------------------------------------

pub fn complete(sh: *Shell, arena: Allocator, line: []const u8, cursor: usize) !Result {
    var pass = try completePass(sh, arena, line, cursor);
    if (pass.result.items.len > 0 or !pass.widen) return pass.result;
    // Nothing starts with the word: try it without case, then anywhere in
    // a name, then as a subsequence, as fish does.
    defer match_mod.scan.match_mode = .prefix;
    for ([_]MatchMode{ .prefix_icase, .substring, .subsequence }) |mode| {
        match_mod.scan.match_mode = mode;
        pass = try completePass(sh, arena, line, cursor);
        if (pass.result.items.len == 0) continue;
        if (mode == .subsequence) try rankFuzzy(arena, &pass.result, try parseLine(arena, line, cursor));
        return pass.result;
    }
    return pass.result;
}

/// An inline hint for the line as typed, fish-style: what Tab would insert
/// when that is unambiguous, without the trailing space. Only cheap sources
/// take part (paths, commands, variables); nothing runs.
pub fn suggest(sh: *Shell, arena: Allocator, line: []const u8) !?[]const u8 {
    if (line.len == 0 or isBlankByte(line[line.len - 1]) or line[line.len - 1] == '\n') return null;
    match_mod.scan.helpers_allowed = false;
    defer match_mod.scan.helpers_allowed = true;
    return hintOf((try completePass(sh, arena, line, line.len)).result, line);
}

/// What the candidates in `result` share beyond the word typed at the end of
/// `line`, without the trailing space, or null when nothing is unambiguous.
pub fn hintOf(result: Result, line: []const u8) ?[]const u8 {
    if (result.items.len == 0 or result.start > line.len or result.partial) return null;
    const typed = line[result.start..];
    const len = commonPrefix(result.items);
    const first = result.items[0];
    if (len <= typed.len or !std.mem.startsWith(u8, first, typed)) return null;
    const hint = std.mem.trimEnd(u8, first[typed.len..len], " ");
    return if (hint.len == 0) null else hint;
}

/// The candidates to list below the line as it is typed, zsh-autocomplete
/// style: what Tab would offer from the cheap sources (and helper output
/// already cached), or names that hold the word when none starts with it.
pub fn live(sh: *Shell, arena: Allocator, line: []const u8) !Result {
    const none: Result = .{ .start = line.len, .items = &.{} };
    if (line.len == 0 or isBlankByte(line[line.len - 1]) or line[line.len - 1] == '\n') return none;
    // A word with an unquoted glob character is a pattern, not a name: it
    // would only make the whole directory be read (twice) for nothing.
    if (globhint.wordAt(line, line.len)) |w| {
        if (hasUnquotedGlob(line[w.start..w.end])) return none;
    }
    match_mod.scan.helpers_allowed = false;
    defer match_mod.scan.helpers_allowed = true;
    // The scan bound belongs to this call alone: an explicit Tab, and the
    // next live call, start with a full scan.
    match_mod.scan.live_bound = true;
    match_mod.scan.scan_left = globhint.max_entries;
    match_mod.scan.scan_exceeded = false;
    match_mod.scan.path_left = match_mod.scan.path_scan_limit;
    match_mod.scan.path_exceeded = false;
    defer {
        match_mod.scan.live_bound = false;
        match_mod.scan.scan_left = std.math.maxInt(usize);
        match_mod.scan.scan_exceeded = false;
        match_mod.scan.path_exceeded = false;
    }
    var first = (try completePass(sh, arena, line, line.len)).result;
    if (first.items.len > 0) {
        first.partial = match_mod.scan.scan_exceeded or match_mod.scan.path_exceeded;
        return first;
    }
    match_mod.scan.scan_left = globhint.max_entries;
    match_mod.scan.scan_exceeded = false;
    match_mod.scan.path_exceeded = false;
    match_mod.scan.path_left = match_mod.scan.path_scan_limit;
    match_mod.scan.match_mode = .substring;
    defer match_mod.scan.match_mode = .prefix;
    const second = (try completePass(sh, arena, line, line.len)).result;
    // A directory too big to scan within the bound shows nothing rather
    // than a partial, arbitrary list.
    if (match_mod.scan.scan_exceeded) return none;
    var out = second;
    out.partial = out.partial or match_mod.scan.path_exceeded;
    return out;
}

const Pass = struct {
    result: Result,
    /// Whether a wider match may try again when this pass found nothing.
    widen: bool,
};

/// The value after `sudo -u <Tab>`, `sudo -g <Tab>`, `env -u <Tab>`.
fn completeOptionValue(sh: *Shell, arena: Allocator, ctx: Context, option: []const u8, command: []const u8, items: *std.ArrayList([]const u8)) !Kind {
    if (eql(option, "-u") and eql(command, "env")) {
        var names: std.ArrayList([]const u8) = .empty;
        try variableNames(sh, arena, ctx.word, &names);
        for (names.items) |name| try items.append(arena, try std.mem.concat(arena, u8, &.{ name, " " }));
        return .other;
    }
    const value_kind: ArgumentKind = if (eql(option, "-u") or eql(option, "--user") or eql(option, "-U"))
        .user
    else if (eql(option, "-g") or eql(option, "--group"))
        .group
    else if (eql(option, "-C") or eql(option, "-D") or eql(option, "--chdir"))
        .directory
    else
        .path;
    try completeArgumentValue(sh, arena, value_kind, "", ctx.raw, items);
    return if (value_kind == .directory or value_kind == .path) .paths else .other;
}

/// The first word of a command: names from `PATH`, or typo corrections.
fn completeCommandWord(sh: *Shell, arena: Allocator, word: []const u8, items: *std.ArrayList([]const u8)) !void {
    if (match_mod.scan.match_mode != .subsequence) {
        try completeCommands(sh, arena, word, items);
    } else if (word.len >= 2 and std.mem.indexOfScalar(u8, word, '/') == null) {
        // Typo corrections stand in for a fuzzy match of every name on
        // PATH, which would offer too much.
        if (sh.command_cache.lookup(word)) |cached| {
            for (cached.matches) |match| try items.append(arena, try std.fmt.allocPrint(arena, "{s} ", .{match.name}));
        } else {
            const matches_found = try command_suggest.find(sh, arena, word);
            for (matches_found) |match| try items.append(arena, try std.fmt.allocPrint(arena, "{s} ", .{match.name}));
        }
    }
}

fn completePass(sh: *Shell, arena: Allocator, line: []const u8, cursor: usize) !Pass {
    const ctx = try parseLine(arena, line, cursor);
    var items: std.ArrayList([]const u8) = .empty;
    var notes: Notes = .empty;
    var in_order = true;
    var kind: Kind = .other;
    var widen = ctx.word.len > 0 and match_mod.scan.helpers_allowed;

    if (variableReference(ctx.raw)) |dollar| {
        const at_start = dollar == 0;
        try completeVariables(sh, arena, ctx.raw[dollar + 1 ..], if (at_start) " " else "", &items);
        sort.strings(items.items);
        return .{ .result = .{ .start = ctx.start + dollar, .items = try dedupe(arena, items.items), .kind = .variables }, .widen = widen };
    }

    // `complete -E` covers an empty line, `complete -I` an initial word.
    const initial_spec = if (ctx.command_index == null and !ctx.redirect)
        compspec.lookup(if (ctx.raw.len == 0) "-E" else "-I")
    else
        null;

    if (initial_spec) |spec| {
        widen = false;
        in_order = try programmable(sh, arena, line, cursor, ctx, spec, &items);
    } else if (ctx.prefix_option) |prefix| {
        kind = try completeOptionValue(sh, arena, ctx, prefix.option, prefix.prefix, &items);
    } else if (ctx.command_index == null and !ctx.redirect and isAssignment(ctx.word)) {
        // `NAME=value` before a command: the value is usually a path.
        kind = .paths;
        try completeValue(sh, arena, ctx.raw, &items);
    } else if (ctx.command_index == null and !ctx.redirect) {
        kind = .commands;
        try completeCommandWord(sh, arena, ctx.raw, &items);
        try completePaths(sh, arena, ctx.raw, .runnable, &items);
    } else {
        in_order = try completeArgument(sh, arena, line, cursor, ctx, &items, &notes, &kind, &widen);
    }

    if (in_order) sort.strings(items.items);
    const final = try dedupe(arena, items.items);
    var descriptions: []const []const u8 = &.{};
    if (notes.count() > 0) {
        const list = try arena.alloc([]const u8, final.len);
        for (final, list) |item, *description| description.* = notes.get(item) orelse "";
        descriptions = list;
    }
    return .{ .result = .{ .start = ctx.start, .items = final, .kind = kind, .descriptions = descriptions }, .widen = widen };
}

/// Orders fuzzy matches best first, by how well the typed word matches the
/// name each candidate shows.
fn rankFuzzy(arena: Allocator, result: *Result, ctx: Context) !void {
    const pattern = try std.ascii.allocLowerString(arena, basename(ctx.word));
    if (pattern.len == 0) return;
    var matcher = fuzzy.Matcher.init(arena);
    const Scored = struct { item: []const u8, description: []const u8, score: i32 };
    const scored = try arena.alloc(Scored, result.items.len);
    for (result.items, scored, 0..) |item, *slot, index| {
        const shown = basename(std.mem.trimEnd(u8, item, " /"));
        slot.* = .{
            .item = item,
            .description = if (result.descriptions.len > 0) result.descriptions[index] else "",
            .score = (try matcher.match(shown, pattern, false, null)) orelse std.math.minInt(i32),
        };
    }
    sort.stable(Scored, arena, scored, struct {
        fn lt(a: Scored, b: Scored) bool {
            if (a.score != b.score) return a.score > b.score;
            return std.mem.lessThan(u8, a.item, b.item);
        }
    }.lt);
    const items = try arena.alloc([]const u8, scored.len);
    for (scored, items) |slot, *item| item.* = slot.item;
    result.items = items;
    if (result.descriptions.len > 0) {
        const descriptions = try arena.alloc([]const u8, scored.len);
        for (scored, descriptions) |slot, *description| description.* = slot.description;
        result.descriptions = descriptions;
    }
}

/// Drops repeated candidates, keeping the first of each.
fn dedupe(arena: Allocator, items: []const []const u8) ![]const []const u8 {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var out: std.ArrayList([]const u8) = .empty;
    for (items) |item| {
        const gop = try seen.getOrPut(arena, item);
        if (gop.found_existing) continue;
        try out.append(arena, item);
    }
    return out.items;
}

// --- programmable completion -------------------------------------------------------------

test "completion finds files and commands" {
    var sh = try testShell();
    defer sh.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A command position completes against PATH, so `echo` must appear.
    const commands = try complete(&sh, arena, "ech", 3);
    var found_echo = false;
    for (commands.items) |item| {
        if (std.mem.startsWith(u8, item, "echo")) found_echo = true;
    }
    try testing.expect(found_echo);

    // A path position completes against the filesystem.
    const paths = try complete(&sh, arena, "cat src/lang/lex", 16);
    try testing.expect(paths.items.len >= 1);
    try testing.expectEqualStrings("src/lang/lexer.zig ", paths.items[0]);
    try testing.expectEqual(@as(usize, 4), paths.start);

    const case_paths = try complete(&sh, arena, "cat readme", 10);
    try testing.expectEqual(@as(usize, 1), case_paths.items.len);
    try testing.expectEqualStrings("README.md ", case_paths.items[0]);

    // A word that opened a quote keeps it and gets it closed.
    const quoted = try complete(&sh, arena, "cat \"READ", 9);
    try testing.expectEqualStrings("\"README.md\" ", quoted.items[0]);

    // cd completes directories only.
    const dirs = try complete(&sh, arena, "cd s", 4);
    try testing.expectEqual(@as(usize, 1), dirs.items.len);
    try testing.expectEqualStrings("src/", dirs.items[0]);
}

test "a command position offers directories and runnable files, not plain files" {
    var sh = try testShell();
    defer sh.deinit();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // README.md cannot run, so it is not offered as a command.
    for ((try complete(&sh, arena, "READ", 4)).items) |item| {
        try testing.expect(!std.mem.startsWith(u8, item, "README"));
    }
    // A directory still is, to reach what is inside it.
    var found_src = false;
    for ((try complete(&sh, arena, "sr", 2)).items) |item| {
        if (std.mem.eql(u8, item, "src/")) found_src = true;
    }
    try testing.expect(found_src);
    // Inside a directory, only executables and directories.
    for ((try complete(&sh, arena, "./src/lang/l", 12)).items) |item| {
        try testing.expect(!std.mem.endsWith(u8, item, ".zig "));
    }
}

test "completion of variables" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.setVar("greeting", .{ .string = "hi" });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const res = try complete(&sh, arena_state.allocator(), "echo $gree", 10);
    try testing.expectEqualStrings("$greeting ", res.items[0]);

    const inner = try complete(&sh, arena_state.allocator(), "echo --name=$gree", 17);
    try testing.expectEqualStrings("$greeting", inner.items[0]);
    try testing.expectEqual(@as(usize, 12), inner.start);
}

test "programmable completion with word lists and functions" {
    const exec = @import("../exec/exec.zig");
    var sh = try testShell();
    defer sh.deinit();
    exec.install(&sh);
    defer compspec.reset();

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    _ = exec.runSource(&sh, "complete -W 'alpha beta alps' deploy");
    var res = try complete(&sh, arena, "deploy al", 9);
    try testing.expectEqual(@as(usize, 2), res.items.len);
    try testing.expectEqualStrings("alpha ", res.items[0]);
    try testing.expectEqualStrings("alps ", res.items[1]);

    _ = exec.runSource(&sh, "fn _greet() { let COMPREPLY = [\"$2-one\", \"$3-two\", \"$1\"] }");
    _ = exec.runSource(&sh, "complete -o nospace -F _greet greet");
    res = try complete(&sh, arena, "greet first x", 13);
    try testing.expectEqual(@as(usize, 3), res.items.len);
    try testing.expectEqualStrings("first-two", res.items[0]);
    try testing.expectEqualStrings("greet", res.items[1]);
    try testing.expectEqualStrings("x-one", res.items[2]);
    // The COMP_ variables only exist during the call.
    try testing.expect(sh.getVar("COMP_WORDS") == null);
    try testing.expect(sh.getEnv("COMP_LINE") == null);

    _ = exec.runSource(&sh, "fn _words() { let COMPREPLY = \"$COMP_CWORD:$COMP_POINT\" }");
    _ = exec.runSource(&sh, "complete -F _words w");
    res = try complete(&sh, arena, "w a b", 3);
    try testing.expectEqualStrings("1:3 ", res.items[0]);
}

test "job specs complete for fg" {
    var sh = try testShell();
    defer sh.deinit();
    _ = try sh.jobs.add(sh.gpa, 4242, &.{4242}, "sleep 30", false);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const res = try complete(&sh, arena_state.allocator(), "fg %", 4);
    try testing.expectEqual(@as(usize, 1), res.items.len);
    try testing.expectEqualStrings("%1 ", res.items[0]);
}

test "long options of a command come from its --help" {
    if (os.is_darwin) return error.SkipZigTest; // the BSD `ls` has no --help
    var sh = try testShell();
    defer sh.deinit();
    defer resetCaches();
    try sh.setEnv("PATH", "/usr/bin:/bin");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const res = try complete(&sh, arena_state.allocator(), "ls --almost-a", 13);
    try testing.expectEqual(@as(usize, 1), res.items.len);
    try testing.expectEqualStrings("--almost-all ", res.items[0]);
    try testing.expect(helper.cache.options.get("ls") != null);
}

test "an autoloadable function completes in every match mode" {
    var sh = try testShell();
    defer sh.deinit();
    sh.interactive = true; // autoload lookup is off outside an interactive shell
    try sh.setEnv("PATH", "/nonexistent");
    const dir = try std.fmt.allocPrintSentinel(testing.allocator, "/tmp/wsh-complete-autoload-{d}", .{linux.getpid()}, 0);
    defer testing.allocator.free(dir);
    _ = linux.mkdir(dir.ptr, 0o700);
    const file = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/hello.wsh", .{dir}, 0);
    defer testing.allocator.free(file);
    defer {
        _ = linux.unlink(file.ptr);
        _ = linux.rmdir(dir.ptr);
    }
    try testing.expect(fs.writeFile(file, "hello() { echo hi; }\n"));
    try sh.setEnv("wsh_function_path", dir);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    for ([_][]const u8{ "HeL", "ell" }) |typed| {
        const res = try complete(&sh, arena, typed, typed.len);
        var found = false;
        for (res.items) |item| {
            if (std.mem.eql(u8, item, "hello ")) found = true;
        }
        if (!found) std.debug.print("'{s}' did not complete hello ({d} items)\n", .{ typed, res.items.len });
        try testing.expect(found);
    }
}

test "command completion offers keywords, as Bash does" {
    var sh = try testShell();
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const res = try complete(&sh, arena_state.allocator(), "whil", 4);
    try testing.expectEqualStrings("while ", res.items[0]);
    try testing.expectEqual(Kind.commands, res.kind);
}

test "menu descriptions show variable values with control characters visible" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.setVar("greeting", .{ .string = "hi\tthere\x1b" });
    try sh.setEnv("ENVONLY", "from env");
    var long: [300]u8 = undefined;
    @memset(&long, 'x');
    try sh.setVar("big", .{ .string = &long });

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try complete(&sh, arena, "echo $gree", 10);
    try testing.expectEqual(Kind.variables, res.kind);
    const result: Result = .{ .start = 0, .kind = .variables, .items = &.{ "$greeting ", "$ENVONLY", "$big ", "$unset_here " } };
    const descriptions = try describe(&sh, arena, result);
    try testing.expectEqualStrings("hi^Ithere^[", descriptions[0]);
    try testing.expectEqualStrings("from env", descriptions[1]);
    // Long values are cut; the menu cuts them further to the screen.
    try testing.expect(descriptions[2].len < 200);
    try testing.expect(std.mem.endsWith(u8, descriptions[2], "…"));
    try testing.expectEqualStrings("", descriptions[3]);
}

test "menu descriptions mark directories, links and executables" {
    var sh = try testShell();
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try complete(&sh, arena, "cat src/", 8);
    try testing.expectEqual(Kind.paths, res.kind);
    const result: Result = .{
        .start = 0,
        .kind = .paths,
        .items = &.{ "/usr/", if (os.is_darwin) "/etc/" else "/proc/self/", "/usr/bin/env ", "/etc/passwd ", "\"/etc/passwd\" ", "/no/such/file " },
    };
    const descriptions = try describe(&sh, arena, result);
    try testing.expectEqualStrings("directory", descriptions[0]);
    try testing.expectEqualStrings("link", descriptions[1]);
    try testing.expectEqualStrings("executable", descriptions[2]);
    try testing.expectEqualStrings("", descriptions[3]);
    try testing.expectEqualStrings("", descriptions[4]);
    try testing.expectEqualStrings("", descriptions[5]);

    // Sources without descriptions of their own get none.
    const other: Result = .{ .start = 0, .kind = .other, .items = &.{ "alpha ", "beta " } };
    try testing.expectEqual(@as(usize, 0), (try describe(&sh, arena, other)).len);
}

test "a word that is no prefix matches without case, then inside, then fuzzily" {
    var sh = try testShell();
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A substring of one file name.
    var res = try complete(&sh, arena, "cat src/lang/xer", 16);
    try testing.expectEqual(@as(usize, 1), res.items.len);
    try testing.expectEqualStrings("src/lang/lexer.zig ", res.items[0]);
    // A subsequence, best match first.
    res = try complete(&sh, arena, "cat src/lang/lxr", 16);
    try testing.expect(res.items.len >= 1);
    try testing.expectEqualStrings("src/lang/lexer.zig ", res.items[0]);
    // A variable without case.
    try sh.setVar("greeting", .{ .string = "hi" });
    res = try complete(&sh, arena, "echo $GREE", 10);
    try testing.expectEqualStrings("$greeting ", res.items[0]);
    // The match mode is back to prefixes afterwards.
    try testing.expectEqual(MatchMode.prefix, match_mod.scan.match_mode);
}

test "abbreviated directories expand, as in zsh" {
    var sh = try testShell();
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try complete(&sh, arena, "cat s/inter/hig", 15);
    try testing.expectEqual(@as(usize, 1), res.items.len);
    try testing.expectEqualStrings("src/interactive/highlight.zig ", res.items[0]);
    const dirs = try complete(&sh, arena, "cd s/bui", 8);
    try testing.expectEqual(@as(usize, 1), dirs.items.len);
    try testing.expectEqualStrings("src/builtins/", dirs.items[0]);
}

test "the value after = completes as a path" {
    var sh = try testShell();
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var res = try complete(&sh, arena, "tool --config=src/lang/lex", 26);
    try testing.expectEqualStrings("--config=src/lang/lexer.zig ", res.items[0]);
    res = try complete(&sh, arena, "dd if=READ", 10);
    try testing.expectEqualStrings("if=README.md ", res.items[0]);
    res = try complete(&sh, arena, "PREFIX=src/lang/lex", 19);
    try testing.expectEqualStrings("PREFIX=src/lang/lexer.zig ", res.items[0]);
}

test "unset offers variable names with their values" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.setVar("my_setting", .{ .string = "on" });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try complete(&sh, arena, "unset my_se", 11);
    try testing.expectEqual(@as(usize, 1), res.items.len);
    try testing.expectEqualStrings("my_setting ", res.items[0]);
    const descriptions = try describe(&sh, arena, res);
    try testing.expectEqualStrings("on", descriptions[0]);
}

test "kill offers signals after a dash" {
    var sh = try testShell();
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try complete(&sh, arena, "kill -TE", 8);
    try testing.expectEqual(@as(usize, 1), res.items.len);
    try testing.expectEqualStrings("-TERM ", res.items[0]);
    try testing.expectEqualStrings("signal 15", (try describe(&sh, arena, res))[0]);
    const named = try complete(&sh, arena, "kill -s KI", 10);
    try testing.expectEqualStrings("KILL ", named.items[0]);
}

test "process status, man page names, scripts and units are parsed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const status = parseProcStatus("Name:\tzig build\nUmask:\t0022\nPPid:\t1\nUid:\t1000\t1000\t1000\t1000\n");
    try testing.expectEqualStrings("zig build", status.name);
    try testing.expectEqual(@as(?u32, 1000), status.uid);
    try testing.expect(!status.kernel);
    try testing.expect(parseProcStatus("Name:\tkworker/0:1\nPPid:\t2\nUid:\t0\n").kernel);

    const page = manPageName("ls.1.gz").?;
    try testing.expectEqualStrings("ls", page.name);
    try testing.expectEqualStrings("1", page.section);
    try testing.expectEqualStrings("3p", manPageName("printf.3p").?.section);
    try testing.expectEqualStrings("git-add", manPageName("git-add.1").?.name);
    try testing.expect(manPageName("README") == null);

    const scripts = try parsePackageScripts(arena, "{\"name\":\"x\",\"scripts\":{\"build\":\"tsc -b\",\"test\":\"vitest\"}}");
    try testing.expectEqual(@as(usize, 2), scripts.len);
    try testing.expectEqualStrings("build", scripts[0].name);
    try testing.expectEqualStrings("tsc -b", scripts[0].description);
    try testing.expectEqual(@as(usize, 0), (try parsePackageScripts(arena, "not json")).len);

    const units = try parseUnits(arena, "ssh.service loaded active running OpenBSD Secure Shell server\n", true);
    try testing.expectEqualStrings("ssh.service", units[0].name);
    try testing.expectEqualStrings("OpenBSD Secure Shell server", units[0].description);
}

test "inline hints come from unambiguous completions" {
    var sh = try testShell();
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("er.zig", (try suggest(&sh, arena, "cat src/lang/lex")).?);
    try testing.expectEqualStrings("c/", (try suggest(&sh, arena, "cd sr")).?);
    // Ambiguous, after a blank, or matched without case: no hint.
    try testing.expect((try suggest(&sh, arena, "cat src/")) == null);
    try testing.expect((try suggest(&sh, arena, "cat ")) == null);
    try testing.expect((try suggest(&sh, arena, "cat readme")) == null);
    try testing.expect(match_mod.scan.helpers_allowed);
}

test "cd offers the directories under CDPATH" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.setVar("CDPATH", .{ .string = "src" });
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try complete(&sh, arena, "cd interac", 10);
    try testing.expectEqual(@as(usize, 1), res.items.len);
    try testing.expectEqualStrings("interactive/", res.items[0]);
    try testing.expectEqualStrings("src", (try describe(&sh, arena, res))[0]);
}

test "the value of a prefix option is not the command" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ctx = try parseLine(arena, "sudo -u root ls -l", 18);
    try testing.expectEqual(@as(?usize, 3), ctx.command_index);
    ctx = try parseLine(arena, "sudo -u ro", 10);
    try testing.expectEqual(@as(?usize, null), ctx.command_index);
    try testing.expectEqualStrings("-u", ctx.prefix_option.?.option);
    ctx = try parseLine(arena, "sudo -E gi", 10);
    try testing.expectEqual(@as(?usize, null), ctx.command_index);
    try testing.expect(ctx.prefix_option == null);

    var sh = try testShell();
    defer sh.deinit();
    const res = try complete(&sh, arena, "sudo -u roo", 11);
    try testing.expectEqualStrings("root ", res.items[0]);
    const owner = try complete(&sh, arena, "chown root:daemo", 16);
    try testing.expectEqualStrings("root:daemon ", owner.items[0]);
}

test "live completion leaves a glob word alone and bounds the substring scan" {
    var sh = try testShell();
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var big = BigDir{};
    try big.init("glob", 20000);
    defer big.deinit();

    var buf: [128]u8 = undefined;
    match_mod.scan.dir_listings = 0;
    match_mod.scan.listed_entries = 0;
    const globbed = try live(&sh, arena, try std.fmt.bufPrint(&buf, "cat {s}/*.unlikely", .{big.path}));
    try testing.expectEqual(@as(usize, 0), globbed.items.len);
    try testing.expectEqual(@as(usize, 0), match_mod.scan.dir_listings);
    try testing.expectEqual(@as(usize, 0), match_mod.scan.listed_entries);

    // No name starts with the word, so the substring pass runs; it stops at
    // the bound and shows nothing.
    match_mod.scan.listed_entries = 0;
    const subs = try live(&sh, arena, try std.fmt.bufPrint(&buf, "cat {s}/zzz", .{big.path}));
    try testing.expectEqual(@as(usize, 0), subs.items.len);
    try testing.expect(match_mod.scan.listed_entries <= 20000 + globhint.max_entries + 1);
    try testing.expect(match_mod.scan.listed_entries < 2 * 20000);
}

test "a live scan that hit its budget offers no inline extension" {
    var sh = try testShell();
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var big = BigDir{ .prefix = "pad_" };
    try big.init("partial", 20000);
    defer big.deinit();

    var buf: [128]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "cat {s}/pa", .{big.path});
    const result = try live(&sh, arena, line);
    // A list may still show, but it is marked partial and yields no hint,
    // even though every name it saw starts with `pad_`.
    try testing.expect(result.items.len > 0);
    try testing.expect(result.partial);
    try testing.expect(hintOf(result, line) == null);
}

test "a live PATH scan that hit its budget is partial" {
    var sh = try testShell();
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var big = BigDir{ .prefix = "pxq_" };
    try big.init("pathbudget", 10);
    defer big.deinit();
    var z: [96]u8 = undefined;
    for (0..10) |i| {
        const f = try std.fmt.bufPrintZ(&z, "{s}/pxq_{d}", .{ big.path, i });
        _ = linux.fchmodat(linux.AT.FDCWD, f.ptr, 0o700);
    }
    try sh.setEnv("PATH", big.path);
    match_mod.scan.path_scan_limit = 4;
    defer match_mod.scan.path_scan_limit = 4 * globhint.max_entries;

    const result = try live(&sh, arena, "pxq");
    try testing.expect(result.items.len > 0);
    try testing.expect(result.partial);
    try testing.expect(hintOf(result, "pxq") == null);
}

test "an exhausted live scan budget does not limit an explicit Tab" {
    var sh = try testShell();
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var big = BigDir{};
    try big.init("budget", 20000);
    defer big.deinit();

    var buf: [128]u8 = undefined;
    // The live list gives up at its bound and leaves nothing behind.
    const live_none = try live(&sh, arena, try std.fmt.bufPrint(&buf, "cat {s}/zzz", .{big.path}));
    try testing.expectEqual(@as(usize, 0), live_none.items.len);
    // `19999` is a substring of exactly one name, wherever it sits in the
    // directory: an explicit Tab must read the whole directory to find it.
    const found = try complete(&sh, arena, try std.fmt.bufPrint(&buf, "cat {s}/19999", .{big.path}), (try std.fmt.bufPrint(&buf, "cat {s}/19999", .{big.path})).len);
    try testing.expectEqual(@as(usize, 1), found.items.len);
}

test {
    _ = @import("../context/completion/match.zig");
    _ = @import("../context/completion/candidates.zig");
    _ = @import("../context/completion/line.zig");
    _ = @import("../context/completion/paths.zig");
    _ = @import("../context/completion/names.zig");
    _ = @import("complete/describe.zig");
    _ = @import("../context/completion/helptext.zig");
    _ = @import("../context/completion/helper.zig");
    _ = @import("complete/options.zig");
    _ = @import("../context/completion/generate.zig");
    _ = @import("complete/arguments.zig");
    _ = @import("complete/git.zig");
    _ = @import("complete/processes.zig");
    _ = @import("complete/tools.zig");
}

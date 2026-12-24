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
const builtin = @import("builtin");
const os = @import("../base/os.zig");
const linux = os.linux;
const posix = std.posix;
const shellmod = @import("../shell/shell.zig");
const validName = @import("../base/names.zig").validName;
const builtins = @import("../builtins/builtins.zig");
const compspec = @import("../builtins/complete.zig");
const fs = @import("../base/fs.zig");
const sys = @import("../base/sys.zig");
const proc = @import("../base/proc.zig");
const helper_proc = @import("../base/helper_proc.zig");
const glob = @import("../shell/glob.zig");
const value = @import("../base/value.zig");
const expand = @import("../shell/expand.zig");
const command_suggest = @import("../exec/command_suggest.zig");
const autoload = @import("../shell/autoload.zig");
const bindings = @import("../shell/bindings.zig");
const set_builtin = @import("../builtins/set.zig");
const shopt_builtin = @import("../builtins/shopt.zig");
const type_builtin = @import("../builtins/describe.zig");
const fuzzy = @import("../base/fuzzy.zig");
const node = @import("../exec/node.zig");
const workspace = @import("../context/workspace.zig");
const globhint = @import("globhint.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const Spec = compspec.Spec;

pub const Result = struct {
    /// Offset in the line where the replacement begins.
    start: usize,
    /// Complete replacement words, in the order they should be shown.
    items: []const []const u8,
    /// Where the words came from, which tells `describe` what they are.
    kind: Kind = .other,
    /// Descriptions the source supplied, parallel to `items` (empty text
    /// for none), or empty when it supplied none. `describe` prefers them.
    descriptions: []const []const u8 = &.{},
    /// The scan that produced `items` hit its budget, so more candidates may
    /// exist: a list may show it, but nothing may be extended inline from it
    /// as if it were unambiguous.
    partial: bool = false,
};

/// Descriptions by candidate text, filled by the sources that know them
/// (options from `--help`, subcommands, git refs, processes, ...).
const Notes = std.StringHashMapUnmanaged([]const u8);

fn note(arena: Allocator, notes: *Notes, text: []const u8, description: []const u8) !void {
    if (description.len == 0) return;
    const gop = try notes.getOrPut(arena, text);
    if (!gop.found_existing) gop.value_ptr.* = description;
}

/// How the built-in sources compare a name with the typed word. `complete`
/// widens it pass by pass when the word matches nothing.
const MatchMode = enum { prefix, prefix_icase, substring, subsequence };
var match_mode: MatchMode = .prefix;
/// False while `suggest` works out an inline hint on a key press: no helper
/// process, no completion function and nothing slower than a directory read.
var helpers_allowed = true;

fn wordMatches(name: []const u8, typed: []const u8) bool {
    return switch (match_mode) {
        .prefix => std.mem.startsWith(u8, name, typed),
        .prefix_icase => startsWithIgnoreCase(name, typed),
        .substring => containsIgnoreCase(name, typed),
        .subsequence => isSubsequenceIgnoreCase(name, typed),
    };
}

/// `matches` for file names, which match without case even on the first pass.
fn pathMatches(name: []const u8, typed: []const u8) bool {
    return if (match_mode == .prefix) startsWithIgnoreCase(name, typed) else wordMatches(name, typed);
}

fn containsIgnoreCase(text: []const u8, part: []const u8) bool {
    if (part.len > text.len) return false;
    var i: usize = 0;
    while (i + part.len <= text.len) : (i += 1) {
        if (startsWithIgnoreCase(text[i..], part)) return true;
    }
    return false;
}

/// A fuzzy match must also start with the same character, which keeps
/// the list short enough to read.
fn isSubsequenceIgnoreCase(text: []const u8, pattern: []const u8) bool {
    if (pattern.len > 0 and (text.len == 0 or std.ascii.toLower(text[0]) != std.ascii.toLower(pattern[0]))) return false;
    var at: usize = 0;
    for (pattern) |wanted| {
        at = (fuzzy.indexOfFolded(text, at, std.ascii.toLower(wanted)) orelse return false) + 1;
    }
    return true;
}

/// The completion source behind a `Result`.
pub const Kind = enum {
    /// Programmable, git, make, hosts, jobs, options...: nothing to describe.
    other,
    /// `$name` references.
    variables,
    /// A command name: builtins, functions, aliases, keywords, `PATH`, and
    /// the paths a command position also completes.
    commands,
    /// Paths only.
    paths,
};

const helper_timeout_ms = 1000;
const command_spec_timeout_ms = 2000;
const helper_output_max = 1 << 20;

fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    if (prefix.len > text.len) return false;
    for (text[0..prefix.len], prefix) |text_byte, prefix_byte| {
        if (std.ascii.toLower(text_byte) != std.ascii.toLower(prefix_byte)) return false;
    }
    return true;
}

// --- parsing the line ---------------------------------------------------------------

/// The simple command around the cursor.
pub const Context = struct {
    /// Words of the command, unquoted, including any after the cursor.
    words: []const []const u8,
    /// Index of the word being completed.
    cword: usize,
    /// Offset in the line where the word being completed starts.
    start: usize,
    /// The word being completed as typed, up to the cursor.
    raw: []const u8,
    /// `raw` without its quoting.
    word: []const u8,
    /// Index of the command name in `words`; null when the word being
    /// completed is the command name itself.
    command_index: ?usize,
    /// When the word is the value of an option of a command prefix
    /// (`sudo -u <word>`), the prefix and the option.
    prefix_option: ?struct { prefix: []const u8, option: []const u8 } = null,
    /// The word follows a redirection operator.
    redirect: bool,
    /// The command's span in the line, for COMP_LINE and COMP_POINT.
    line_start: usize,
    line_end: usize,
};

fn isBlankByte(c: u8) bool {
    return c == ' ' or c == '\t';
}

fn isCommandSeparator(c: u8) bool {
    return c == ';' or c == '|' or c == '&' or c == '(' or c == ')' or c == '\n';
}

/// End of the word starting at `start`: the next unquoted blank or operator.
fn scanWord(line: []const u8, start: usize) usize {
    var i = start;
    while (i < line.len) {
        const c = line[i];
        switch (c) {
            ' ', '\t', '\n', ';', '|', '&', '(', ')', '<', '>' => return i,
            '\\' => i = @min(i + 2, line.len),
            '\'' => i = if (std.mem.indexOfScalarPos(u8, line, i + 1, '\'')) |end| end + 1 else line.len,
            '"' => {
                i += 1;
                while (i < line.len and line[i] != '"') : (i += 1) {
                    if (line[i] == '\\') i += 1;
                }
                i = @min(i + 1, line.len);
            },
            '$' => {
                if (i + 1 < line.len and (line[i + 1] == '(' or line[i + 1] == '{')) {
                    const open = line[i + 1];
                    const close: u8 = if (open == '(') ')' else '}';
                    var depth: usize = 0;
                    i += 1;
                    while (i < line.len) : (i += 1) {
                        if (line[i] == open) depth += 1;
                        if (line[i] == close) {
                            depth -= 1;
                            if (depth == 0) break;
                        }
                    }
                    i = @min(i + 1, line.len);
                } else {
                    i += 1;
                }
            },
            else => i += 1,
        }
    }
    return i;
}

/// Removes quotes and backslashes; an unterminated quote runs to the end.
pub fn dequote(arena: Allocator, raw: []const u8) Allocator.Error![]const u8 {
    if (std.mem.indexOfAny(u8, raw, "'\"\\") == null) return raw;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < raw.len) {
        const c = raw[i];
        switch (c) {
            '\\' => {
                if (i + 1 < raw.len) try out.append(arena, raw[i + 1]);
                i += 2;
            },
            '\'' => {
                const end = std.mem.indexOfScalarPos(u8, raw, i + 1, '\'') orelse raw.len;
                try out.appendSlice(arena, raw[i + 1 .. end]);
                i = end + 1;
            },
            '"' => {
                i += 1;
                while (i < raw.len and raw[i] != '"') : (i += 1) {
                    if (raw[i] == '\\' and i + 1 < raw.len and std.mem.indexOfScalar(u8, "\"\\$`", raw[i + 1]) != null) i += 1;
                    try out.append(arena, raw[i]);
                }
                i += 1;
            },
            else => {
                try out.append(arena, c);
                i += 1;
            },
        }
    }
    return out.items;
}

/// Quote character still open at the end of `raw`, if any.
fn openQuote(raw: []const u8) ?u8 {
    var open: ?u8 = null;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (open) |q| {
            if (c == q) {
                open = null;
            } else if (q == '"' and c == '\\') {
                i += 1;
            }
            continue;
        }
        switch (c) {
            '\\' => i += 1,
            '\'', '"' => open = c,
            else => {},
        }
    }
    return open;
}

/// Words that put the next word in command position.
const command_prefixes = [_][]const u8{
    "then", "do",   "else",    "elif",    "if",   "while", "until", "time", "!",     "{",
    "sudo", "doas", "command", "builtin", "exec", "nohup", "nice",  "env",  "xargs",
};

/// Options of a command prefix that take the next word as their value.
fn prefixOptionTakesValue(prefix: []const u8, option: []const u8) bool {
    const table = [_]struct { prefix: []const u8, options: []const []const u8 }{
        .{ .prefix = "sudo", .options = &.{ "-u", "-g", "-C", "-D", "-h", "-p", "-r", "-t", "-U", "--user", "--group", "--chdir", "--prompt" } },
        .{ .prefix = "doas", .options = &.{ "-u", "-C" } },
        .{ .prefix = "env", .options = &.{ "-u", "-C", "-S", "--unset", "--chdir" } },
        .{ .prefix = "nice", .options = &.{ "-n", "--adjustment" } },
        .{ .prefix = "xargs", .options = &.{ "-I", "-n", "-P", "-L", "-d", "-E", "-s", "-a" } },
        .{ .prefix = "time", .options = &.{ "-f", "-o" } },
        .{ .prefix = "exec", .options = &.{"-a"} },
    };
    for (table) |entry| {
        if (!eql(entry.prefix, prefix)) continue;
        return contains(entry.options, option);
    }
    return false;
}

fn isCommandPrefix(word: []const u8) bool {
    for (command_prefixes) |prefix| {
        if (std.mem.eql(u8, prefix, word)) return true;
    }
    return false;
}

fn isAssignment(word: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    return eq > 0 and validName(word[0..eq]);
}

pub fn parseLine(arena: Allocator, line: []const u8, cursor: usize) Allocator.Error!Context {
    var words: std.ArrayList([]const u8) = .empty;
    var starts: std.ArrayList(usize) = .empty;
    var cword: ?usize = null;
    var start = cursor;
    var redirect_pending = false;
    var redirect = false;
    var line_start: usize = 0;
    var line_end: usize = line.len;

    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (isBlankByte(c)) {
            i += 1;
            continue;
        }
        if (isCommandSeparator(c) and !(c == '&' and i + 1 < line.len and line[i + 1] == '>')) {
            if (i >= cursor) {
                line_end = i;
                break;
            }
            words.clearRetainingCapacity();
            starts.clearRetainingCapacity();
            redirect_pending = false;
            i += 1;
            line_start = i;
            continue;
        }
        if (c == '<' or c == '>' or c == '&') {
            i += 1;
            while (i < line.len and (line[i] == '>' or line[i] == '<' or line[i] == '&' or line[i] == '|')) i += 1;
            if (i <= cursor) redirect_pending = true;
            continue;
        }

        const word_start = i;
        const word_end = scanWord(line, i);
        i = word_end;
        // `2>file`: a descriptor number glued to a redirection.
        if (word_end < line.len and (line[word_end] == '<' or line[word_end] == '>') and
            std.mem.indexOfNone(u8, line[word_start..word_end], "0123456789") == null)
        {
            continue;
        }
        const raw = line[word_start..word_end];
        const is_brace = std.mem.eql(u8, raw, "{") or std.mem.eql(u8, raw, "}");
        const contains_cursor = cword == null and cursor >= word_start and cursor <= word_end;
        if (is_brace and !contains_cursor) {
            if (word_start >= cursor) {
                line_end = word_start;
                break;
            }
            words.clearRetainingCapacity();
            starts.clearRetainingCapacity();
            line_start = word_end;
            continue;
        }
        if (redirect_pending) {
            redirect_pending = false;
            if (!contains_cursor) continue;
            redirect = true;
        }
        if (contains_cursor) {
            cword = words.items.len;
            start = word_start;
        }
        try words.append(arena, try dequote(arena, raw));
        try starts.append(arena, word_start);
    }

    if (cword == null) {
        // The cursor is on a blank: complete a new, empty word there.
        var index: usize = 0;
        while (index < starts.items.len and starts.items[index] < cursor) index += 1;
        try words.insert(arena, index, "");
        cword = index;
        start = cursor;
        redirect = redirect_pending;
    }

    const raw = line[start..cursor];
    // The command is the first word that is not an assignment, a prefix
    // such as `sudo`, or an option of that prefix (and its value).
    var command_index: ?usize = null;
    var prefix: ?[]const u8 = null;
    var pending_option: ?[]const u8 = null;
    for (words.items[0..cword.?], 0..) |word, index| {
        if (pending_option != null) {
            pending_option = null;
            continue;
        }
        if (isAssignment(word)) continue;
        if (isCommandPrefix(word)) {
            prefix = word;
            continue;
        }
        if (prefix) |name| {
            if (word.len > 1 and word[0] == '-') {
                if (prefixOptionTakesValue(name, word)) pending_option = word;
                continue;
            }
        }
        command_index = index;
        break;
    }

    return .{
        .words = words.items,
        .cword = cword.?,
        .start = start,
        .raw = raw,
        .word = try dequote(arena, raw),
        .command_index = command_index,
        .prefix_option = if (command_index == null and pending_option != null) .{ .prefix = prefix.?, .option = pending_option.? } else null,
        .redirect = redirect,
        .line_start = line_start,
        .line_end = @max(line_end, cursor),
    };
}

// --- entry point ----------------------------------------------------------------------

pub fn complete(sh: *Shell, arena: Allocator, line: []const u8, cursor: usize) !Result {
    var pass = try completePass(sh, arena, line, cursor);
    if (pass.result.items.len > 0 or !pass.widen) return pass.result;
    // Nothing starts with the word: try it without case, then anywhere in
    // a name, then as a subsequence, as fish does.
    defer match_mode = .prefix;
    for ([_]MatchMode{ .prefix_icase, .substring, .subsequence }) |mode| {
        match_mode = mode;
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
    helpers_allowed = false;
    defer helpers_allowed = true;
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
    helpers_allowed = false;
    defer helpers_allowed = true;
    // The scan bound belongs to this call alone: an explicit Tab, and the
    // next live call, start with a full scan.
    live_bound = true;
    scan_left = globhint.max_entries;
    scan_exceeded = false;
    path_left = path_scan_limit;
    path_exceeded = false;
    defer {
        live_bound = false;
        scan_left = std.math.maxInt(usize);
        scan_exceeded = false;
        path_exceeded = false;
    }
    var first = (try completePass(sh, arena, line, line.len)).result;
    if (first.items.len > 0) {
        first.partial = scan_exceeded or path_exceeded;
        return first;
    }
    scan_left = globhint.max_entries;
    scan_exceeded = false;
    path_exceeded = false;
    path_left = path_scan_limit;
    match_mode = .substring;
    defer match_mode = .prefix;
    const second = (try completePass(sh, arena, line, line.len)).result;
    // A directory too big to scan within the bound shows nothing rather
    // than a partial, arbitrary list.
    if (scan_exceeded) return none;
    var out = second;
    out.partial = out.partial or path_exceeded;
    return out;
}

/// Directory entries a live call may still read, and whether it ran out.
/// Only `live` sets them (`live_bound`); other callers leave the scan
/// unbounded.
var live_bound = false;
var scan_left: usize = std.math.maxInt(usize);
var scan_exceeded = false;
/// Entries of `PATH` directories a live call may still read. A `PATH` is
/// read in full (it is not a "directory too big"), so running out only
/// stops the list there.
/// A variable so a test can lower it.
var path_scan_limit: usize = 4 * globhint.max_entries;
var path_left: usize = 0;
/// Set when the `PATH` budget ran out: the list may lack later matches, so
/// the result is partial and offers no inline extension.
var path_exceeded = false;

/// Test counters: directory listings opened and entries read by the path
/// completers.
pub var dir_listings: usize = 0;
pub var listed_entries: usize = 0;

fn countListing() void {
    if (builtin.is_test) dir_listings += 1;
}

/// Counts one entry read and reports whether the scan may go on.
fn scanEntry() bool {
    if (builtin.is_test) listed_entries += 1;
    if (!live_bound) return true;
    if (scan_left == 0) {
        scan_exceeded = true;
        return false;
    }
    scan_left -= 1;
    return true;
}

fn hasUnquotedGlob(word: []const u8) bool {
    var quote_char: u8 = 0;
    var i: usize = 0;
    while (i < word.len) : (i += 1) {
        const c = word[i];
        if (c == '\\' and quote_char != '\'') {
            i += 1;
        } else if (quote_char != 0) {
            if (c == quote_char) quote_char = 0;
        } else if (c == '\'' or c == '"') {
            quote_char = c;
        } else if (c == '*' or c == '?' or c == '[') {
            return true;
        }
    }
    return false;
}

const Pass = struct {
    result: Result,
    /// Whether a wider match may try again when this pass found nothing.
    widen: bool,
};

fn completePass(sh: *Shell, arena: Allocator, line: []const u8, cursor: usize) !Pass {
    const ctx = try parseLine(arena, line, cursor);
    var items: std.ArrayList([]const u8) = .empty;
    var notes: Notes = .empty;
    var sort = true;
    var kind: Kind = .other;
    var widen = ctx.word.len > 0 and helpers_allowed;

    if (variableReference(ctx.raw)) |dollar| {
        const at_start = dollar == 0;
        try completeVariables(sh, arena, ctx.raw[dollar + 1 ..], if (at_start) " " else "", &items);
        sortItems(items.items);
        return .{ .result = .{ .start = ctx.start + dollar, .items = try dedupe(arena, items.items), .kind = .variables }, .widen = widen };
    }

    // `complete -E` covers an empty line, `complete -I` an initial word.
    const initial_spec = if (ctx.command_index == null and !ctx.redirect)
        compspec.lookup(if (ctx.raw.len == 0) "-E" else "-I")
    else
        null;

    if (initial_spec) |spec| {
        widen = false;
        sort = try programmable(sh, arena, line, cursor, ctx, spec, &items);
    } else if (ctx.prefix_option) |prefix| {
        // `sudo -u <Tab>`, `sudo -g <Tab>`, `env -u <Tab>`.
        const option = prefix.option;
        if (eql(option, "-u") and eql(prefix.prefix, "env")) {
            var names: std.ArrayList([]const u8) = .empty;
            try variableNames(sh, arena, ctx.word, &names);
            for (names.items) |name| try items.append(arena, try std.mem.concat(arena, u8, &.{ name, " " }));
        } else {
            const value_kind: ArgumentKind = if (eql(option, "-u") or eql(option, "--user") or eql(option, "-U"))
                .user
            else if (eql(option, "-g") or eql(option, "--group"))
                .group
            else if (eql(option, "-C") or eql(option, "-D") or eql(option, "--chdir"))
                .directory
            else
                .path;
            if (value_kind == .directory or value_kind == .path) kind = .paths;
            try completeArgumentValue(sh, arena, value_kind, "", ctx.raw, &items);
        }
    } else if (ctx.command_index == null and !ctx.redirect and isAssignment(ctx.word)) {
        // `NAME=value` before a command: the value is usually a path.
        kind = .paths;
        try completeValue(sh, arena, ctx.raw, &items);
    } else if (ctx.command_index == null and !ctx.redirect) {
        kind = .commands;
        const word = ctx.raw;
        if (match_mode != .subsequence) {
            try completeCommands(sh, arena, word, &items);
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
        try completePaths(sh, arena, ctx.raw, .runnable, &items);
    } else {
        sort = try completeArgument(sh, arena, line, cursor, ctx, &items, &notes, &kind, &widen);
    }

    if (sort) sortItems(items.items);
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
    std.mem.sort(Scored, scored, {}, struct {
        fn lt(_: void, a: Scored, b: Scored) bool {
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

/// Index of a trailing `$name` reference in `raw`, if the word ends in one.
fn variableReference(raw: []const u8) ?usize {
    const dollar = std.mem.lastIndexOfScalar(u8, raw, '$') orelse return null;
    if (dollar > 0 and raw[dollar - 1] == '\\') return null;
    if (openQuote(raw[0..dollar]) == '\'') return null;
    for (raw[dollar + 1 ..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    }
    return dollar;
}

fn sortItems(items: [][]const u8) void {
    std.mem.sort([]const u8, items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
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

/// Escapes a path so it can be typed back into a command line.
fn quote(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        switch (c) {
            ' ', '\t', '"', '\'', '$', '*', '?', '[', ']', '\\', '(', ')', '{', '}', '&', '|', ';', '<', '>', '#', '!', '~', '`' => {
                try out.append(arena, '\\');
                try out.append(arena, c);
            },
            else => try out.append(arena, c),
        }
    }
    return out.toOwnedSlice(arena);
}

/// Escapes `text` for the inside of an open `quote_char` quote.
fn quoteInside(arena: Allocator, text: []const u8, quote_char: u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (quote_char == '\'' and c == '\'') {
            try out.appendSlice(arena, "'\\''");
        } else if (quote_char == '"' and std.mem.indexOfScalar(u8, "\"\\$`", c) != null) {
            try out.append(arena, '\\');
            try out.append(arena, c);
        } else {
            try out.append(arena, c);
        }
    }
    return out.items;
}

/// Quotes a whole path, keeping a leading `~` or `~user` unescaped.
fn quotePath(arena: Allocator, path: []const u8) ![]const u8 {
    if (path.len > 0 and path[0] == '~') {
        const slash = std.mem.indexOfScalar(u8, path, '/') orelse return path;
        return std.mem.concat(arena, u8, &.{ path[0..slash], try quote(arena, path[slash..]) });
    }
    return quote(arena, path);
}

// --- variables and commands -------------------------------------------------------------

fn completeVariables(sh: *Shell, arena: Allocator, prefix: []const u8, suffix: []const u8, items: *std.ArrayList([]const u8)) !void {
    var names: std.ArrayList([]const u8) = .empty;
    try variableNames(sh, arena, prefix, &names);
    for (names.items) |name| try items.append(arena, try std.fmt.allocPrint(arena, "${s}{s}", .{ name, suffix }));
}

fn variableNames(sh: *Shell, arena: Allocator, prefix: []const u8, out: *std.ArrayList([]const u8)) !void {
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(sh.gpa);
    try sh.varNames(&names);
    try sh.envNames(&names);
    for (names.items) |name| {
        if (wordMatches(name, prefix)) try out.append(arena, try arena.dupe(u8, name));
    }
}

/// Every command name starting with `prefix`: builtins, functions, aliases,
/// and executables on PATH (only for a non-empty prefix).
fn commandNames(sh: *Shell, arena: Allocator, prefix: []const u8, out: *std.ArrayList([]const u8)) !void {
    var seen: std.StringHashMap(void) = .init(sh.gpa);
    defer seen.deinit();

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
    for (type_builtin.keywords) |word| {
        if (!std.ascii.isAlphabetic(word[0])) continue;
        if (!wordMatches(word, prefix) or seen.contains(word)) continue;
        try seen.put(word, {});
        try out.append(arena, word);
    }

    if (prefix.len == 0) return;

    var dirs = std.mem.splitScalar(u8, sh.pathEnv(), ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0 or dir.len + 1 > linux.PATH_MAX) continue;
        var buf: [linux.PATH_MAX]u8 = undefined;
        @memcpy(buf[0..dir.len], dir);
        buf[dir.len] = 0;
        var handle = fs.openDir(buf[0..dir.len :0]) orelse continue;
        defer handle.close();

        while (handle.next()) |entry| {
            if (live_bound) {
                if (path_left == 0) {
                    path_exceeded = true;
                    return;
                }
                path_left -= 1;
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

fn completeCommands(sh: *Shell, arena: Allocator, prefix: []const u8, items: *std.ArrayList([]const u8)) !void {
    var names: std.ArrayList([]const u8) = .empty;
    try commandNames(sh, arena, prefix, &names);
    for (names.items) |name| try items.append(arena, try std.fmt.allocPrint(arena, "{s} ", .{name}));
}

// --- menu descriptions -------------------------------------------------------------------

/// Most candidates `describe` looks at; later ones get no description, so a
/// huge directory costs at most this many `statx` calls.
pub const describe_limit = 256;
/// Longest description kept, in bytes; the menu cuts it to the screen.
const description_max = 120;

/// One-line descriptions for the completion menu, parallel to
/// `result.items`, or empty when the source has none. They come only from
/// what the shell already knows, fish-style: a builtin's summary,
/// `function`, `alias: <text>`, `keyword`, `command` for `PATH`, a
/// variable's value, and `directory` / `link` / `executable` for paths (a
/// plain file gets none). Only the menu calls this, once it opens.
pub fn describe(sh: *Shell, arena: Allocator, result: Result) Allocator.Error![]const []const u8 {
    const supplied = result.descriptions.len == result.items.len;
    if (result.kind == .other and !supplied) return &.{};
    const out = try arena.alloc([]const u8, result.items.len);
    for (result.items, out, 0..) |item, *description, index| {
        if (supplied and result.descriptions[index].len > 0) {
            description.* = try visible(arena, result.descriptions[index]);
            continue;
        }
        description.* = if (index >= describe_limit) "" else switch (result.kind) {
            .other => "",
            .variables => try describeVariable(sh, arena, item),
            .commands => try describeCommand(sh, arena, item),
            .paths => try describePath(sh, arena, item),
        };
    }
    return out;
}

fn describeVariable(sh: *Shell, arena: Allocator, item: []const u8) Allocator.Error![]const u8 {
    const reference = std.mem.trimEnd(u8, item, " ");
    if (reference.len < 2 or reference[0] != '$') return "";
    return variableValue(sh, arena, reference[1..]);
}

/// The value of variable `name` as one visible line, cut to fit.
fn variableValue(sh: *Shell, arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
    // Rendered into a bounded buffer: a huge array costs no more than a
    // short string. A full buffer just means the value is cut.
    var buf: [description_max * 2]u8 = undefined;
    var writer: std.Io.Writer = .fixed(&buf);
    if (sh.vars.get(sh.deref(name))) |val| {
        val.render(&writer) catch {};
    } else if (sh.getEnv(name)) |text| {
        writer.writeAll(text) catch {};
    }
    return visible(arena, writer.buffered());
}

fn describeCommand(sh: *Shell, arena: Allocator, item: []const u8) Allocator.Error![]const u8 {
    // Paths complete in command position too.
    if (std.mem.indexOfScalar(u8, item, '/') != null) return describePath(sh, arena, item);
    const name = std.mem.trimEnd(u8, item, " ");
    // In the order `type` reports them, except that a builtin's summary says
    // more than `keyword` for the names that are both (`alias`).
    if (sh.getAlias(name)) |text| return std.mem.concat(arena, u8, &.{ "alias: ", try visible(arena, text) });
    if (sh.getFunc(name) != null) return "function";
    if (builtins.lookup(name)) |b| return b.summary;
    if (autoload.find(sh, arena, name) != null) return "function";
    if (type_builtin.isKeyword(name)) return "keyword";
    // Anything else came from PATH, unless it is a file here that PATH
    // does not have.
    const plain = try dequote(arena, name);
    const z = try arena.dupeZ(u8, plain);
    if (onPath(sh, plain)) return "command";
    if (try node.localCommand(sh, arena, plain) != null) return "node_modules/.bin";
    if (fs.linkMode(z) == null) return "command";
    return describePath(sh, arena, item);
}

fn onPath(sh: *Shell, name: []const u8) bool {
    var dirs = std.mem.splitScalar(u8, sh.pathEnv(), ':');
    while (dirs.next()) |dir| {
        if (dir.len == 0 or dir.len + name.len + 2 > linux.PATH_MAX) continue;
        var buf: [linux.PATH_MAX]u8 = undefined;
        const full = std.fmt.bufPrintSentinel(&buf, "{s}/{s}", .{ dir, name }, 0) catch continue;
        if (fs.isExecutable(full)) return true;
    }
    return false;
}

fn describePath(sh: *Shell, arena: Allocator, item: []const u8) Allocator.Error![]const u8 {
    var path = try dequote(arena, std.mem.trimEnd(u8, item, " "));
    // Without the trailing slash, so a link to a directory is not followed.
    if (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
    path = try sh.tildeExpand(arena, path);
    const mode = fs.linkMode(try arena.dupeZ(u8, path)) orelse return "";
    return switch (mode & linux.S.IFMT) {
        linux.S.IFDIR => "directory",
        linux.S.IFLNK => "link",
        linux.S.IFREG => if (mode & 0o111 != 0) "executable" else "",
        else => "",
    };
}

/// `text` cut to `description_max` bytes (on a character boundary) with
/// control characters shown in caret notation, as `cat -v` does.
fn visible(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (out.items.len >= description_max and c & 0xc0 != 0x80) {
            try out.appendSlice(arena, "…");
            break;
        }
        if (c < 0x20 or c == 0x7f) {
            try out.appendSlice(arena, &.{ '^', c ^ 0x40 });
        } else {
            try out.append(arena, c);
        }
    }
    return out.items;
}

/// Colours for the menu labels of files, parallel to `result.items`, from
/// `LS_COLORS` as `ls` uses it (`di`, `ln`, `ex`, `fi`, `*.ext`, ...), with
/// the GNU defaults for directories, links and executables. Empty for
/// candidates that are not files.
pub fn styles(sh: *Shell, arena: Allocator, result: Result) Allocator.Error![]const []const u8 {
    if (result.kind != .paths and result.kind != .commands) return &.{};
    const spec = sh.getEnv("LS_COLORS") orelse "";
    const out = try arena.alloc([]const u8, result.items.len);
    for (result.items, out, 0..) |item, *style, index| {
        style.* = "";
        if (index >= describe_limit) continue;
        // A command name is not a file here, unless it has a slash.
        if (result.kind == .commands and std.mem.indexOfScalar(u8, item, '/') == null) continue;
        var path = try dequote(arena, std.mem.trimEnd(u8, item, " "));
        if (path.len > 1 and path[path.len - 1] == '/') path = path[0 .. path.len - 1];
        path = try sh.tildeExpand(arena, path);
        const mode = fs.linkMode(try arena.dupeZ(u8, path)) orelse continue;
        const key: []const u8 = switch (mode & linux.S.IFMT) {
            linux.S.IFDIR => "di",
            linux.S.IFLNK => "ln",
            linux.S.IFIFO => "pi",
            linux.S.IFSOCK => "so",
            linux.S.IFBLK => "bd",
            linux.S.IFCHR => "cd",
            else => if (mode & 0o111 != 0) "ex" else "fi",
        };
        style.* = lsColor(spec, key, basename(path)) orelse defaultColor(key);
    }
    return out;
}

/// The `LS_COLORS` entry for a file of type `key` named `name`: a
/// `*.ext` entry wins for plain files, as in `ls`.
pub fn lsColor(spec: []const u8, key: []const u8, name: []const u8) ?[]const u8 {
    var found: ?[]const u8 = null;
    var entries = std.mem.splitScalar(u8, spec, ':');
    while (entries.next()) |entry| {
        const eq = std.mem.indexOfScalar(u8, entry, '=') orelse continue;
        const entry_key = entry[0..eq];
        const value_text = entry[eq + 1 ..];
        if (entry_key.len > 1 and entry_key[0] == '*' and eql(key, "fi")) {
            if (std.mem.endsWith(u8, name, entry_key[1..])) return value_text;
        } else if (eql(entry_key, key) and !eql(value_text, "target")) {
            found = value_text;
        }
    }
    return found;
}

fn defaultColor(key: []const u8) []const u8 {
    if (eql(key, "di")) return "01;34";
    if (eql(key, "ln")) return "01;36";
    if (eql(key, "ex")) return "01;32";
    return "";
}

// --- paths -------------------------------------------------------------------------------

/// Which entries a path completion offers. `runnable` is for a command
/// position: directories, and executables once the word names a directory
/// (`./run`), since only then can a file there run. A plain file never can,
/// as fish also judges.
const PathKind = enum { all, dirs, runnable };

fn entryIsDir(arena: Allocator, dir: []const u8, entry: fs.Entry) bool {
    switch (entry.kind) {
        .dir => return true,
        .symlink, .unknown => {
            const full = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, entry.name }, 0) catch return false;
            return fs.isDir(full);
        },
        else => return false,
    }
}

/// Completes the path in `raw` (as typed) against the filesystem. Matching is
/// case-insensitive; the replacement keeps the quoting the word started. A
/// directory part that does not exist is read as abbreviations, as zsh
/// does: `/u/lo/b` lists `/usr/local/bin/`.
fn completePaths(sh: *Shell, arena: Allocator, raw: []const u8, kind: PathKind, items: *std.ArrayList([]const u8)) !void {
    const word = try dequote(arena, raw);
    const quote_char = openQuote(raw);
    const raw_slash = std.mem.lastIndexOfScalar(u8, raw, '/');
    const raw_dir = if (raw_slash) |s| raw[0 .. s + 1] else if (quote_char != null and raw.len > 0 and raw[0] == quote_char.?) raw[0..1] else "";

    const slash = std.mem.lastIndexOfScalar(u8, word, '/');
    const dir_part = if (slash) |s| word[0 .. s + 1] else "";
    const base = if (slash) |s| word[s + 1 ..] else word;

    const dir = if (dir_part.len == 0) "." else try sh.tildeExpand(arena, dir_part);
    if (fs.isDir(try arena.dupeZ(u8, dir)) or dir_part.len == 0 or quote_char != null) {
        return listPaths(arena, raw_dir, dir, base, quote_char, kind, slash != null, items);
    }
    for (try expandAbbreviated(sh, arena, dir_part)) |expanded| {
        try listPaths(arena, expanded.shown, expanded.real, base, null, kind, true, items);
    }
}

/// Adds the entries of `dir` that match `base` to `items`, each as
/// `shown_dir` plus the quoted name and a `/` or closing suffix.
fn listPaths(arena: Allocator, shown_dir: []const u8, dir: []const u8, base: []const u8, quote_char: ?u8, kind: PathKind, in_dir: bool, items: *std.ArrayList([]const u8)) !void {
    var handle = fs.openDir(try arena.dupeZ(u8, dir)) orelse return;
    defer handle.close();
    countListing();

    const allow_hidden = base.len > 0 and base[0] == '.';
    while (handle.next()) |entry| {
        if (!scanEntry()) break;
        if (!allow_hidden and entry.name.len > 0 and entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (!pathMatches(entry.name, base)) continue;
        const is_dir = entryIsDir(arena, dir, entry);
        if (kind == .dirs and !is_dir) continue;
        if (kind == .runnable and !is_dir) {
            if (!in_dir) continue;
            const full = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, entry.name }, 0);
            if (!fs.isExecutable(full)) continue;
        }

        const name = if (quote_char) |q| try quoteInside(arena, entry.name, q) else try quote(arena, entry.name);
        const suffix: []const u8 = if (is_dir) "/" else if (quote_char) |q| (if (q == '"') "\" " else "' ") else " ";
        try items.append(arena, try std.mem.concat(arena, u8, &.{ shown_dir, name, suffix }));
    }
}

const Expanded = struct {
    /// The directory as it goes into the line, quoted, ending in `/`.
    shown: []const u8,
    /// The directory to read.
    real: []const u8,
};

/// Most directories an abbreviated path may stand for.
const abbreviation_limit = 32;

/// The directories an abbreviated `dir_part` (ending in `/`) stands for:
/// each component that is not a directory as typed matches the directories
/// whose names start with it, ignoring case. A leading `/`, `~` or `~user`
/// stays as typed.
fn expandAbbreviated(sh: *Shell, arena: Allocator, dir_part: []const u8) ![]const Expanded {
    var head_shown: []const u8 = "";
    var head_real: []const u8 = "";
    var rest = dir_part;
    if (rest[0] == '/') {
        head_shown = "/";
        head_real = "/";
    } else if (rest[0] == '~') {
        const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        head_shown = rest[0..end];
        head_real = try sh.tildeExpand(arena, rest[0..end]);
        rest = rest[end..];
    }
    var current: std.ArrayList(Expanded) = .empty;
    try current.append(arena, .{ .shown = head_shown, .real = head_real });

    var parts = std.mem.tokenizeScalar(u8, rest, '/');
    while (parts.next()) |part| {
        var next: std.ArrayList(Expanded) = .empty;
        for (current.items) |at| {
            const sep: []const u8 = if (at.real.len == 0 or at.real[at.real.len - 1] == '/') "" else "/";
            const exact = try std.mem.concat(arena, u8, &.{ at.real, sep, part });
            if (eql(part, ".") or eql(part, "..") or fs.isDir(try arena.dupeZ(u8, exact))) {
                try next.append(arena, .{ .shown = try std.mem.concat(arena, u8, &.{ at.shown, sep, try quote(arena, part) }), .real = exact });
                continue;
            }
            const listing = if (at.real.len == 0) "." else at.real;
            var handle = fs.openDir(try arena.dupeZ(u8, listing)) orelse continue;
            defer handle.close();
            while (handle.next()) |entry| {
                if (next.items.len >= abbreviation_limit or !scanEntry()) break;
                if (entry.name[0] == '.' and part[0] != '.') continue;
                if (!startsWithIgnoreCase(entry.name, part) or !entryIsDir(arena, listing, entry)) continue;
                try next.append(arena, .{
                    .shown = try std.mem.concat(arena, u8, &.{ at.shown, sep, try quote(arena, entry.name) }),
                    .real = try std.mem.concat(arena, u8, &.{ at.real, sep, entry.name }),
                });
            }
        }
        if (next.items.len == 0) return &.{};
        current = next;
    }
    for (current.items) |*expanded| {
        if (expanded.shown.len == 0 or expanded.shown[expanded.shown.len - 1] != '/') {
            expanded.shown = try std.mem.concat(arena, u8, &.{ expanded.shown, "/" });
        }
    }
    return current.items;
}

/// Plain path names for `-f`/`-d` actions: unquoted, no suffixes.
fn pathNames(sh: *Shell, arena: Allocator, word: []const u8, kind: PathKind, out: *std.ArrayList([]const u8)) !void {
    const slash = std.mem.lastIndexOfScalar(u8, word, '/');
    const dir_part = if (slash) |s| word[0 .. s + 1] else "";
    const base = if (slash) |s| word[s + 1 ..] else word;
    const dir = if (dir_part.len == 0) "." else try sh.tildeExpand(arena, dir_part);
    var handle = fs.openDir(try arena.dupeZ(u8, dir)) orelse return;
    defer handle.close();
    countListing();

    const allow_hidden = base.len > 0 and base[0] == '.';
    while (handle.next()) |entry| {
        if (!scanEntry()) break;
        if (!allow_hidden and entry.name.len > 0 and entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (!std.mem.startsWith(u8, entry.name, base)) continue;
        if (kind == .dirs and !entryIsDir(arena, dir, entry)) continue;
        try out.append(arena, try std.mem.concat(arena, u8, &.{ dir_part, entry.name }));
    }
}

// --- arguments ---------------------------------------------------------------------------

fn basename(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn appendWithSuffix(arena: Allocator, items: *std.ArrayList([]const u8), names: []const []const u8, prefix: []const u8, suffix: []const u8) !void {
    for (names) |name| {
        if (!wordMatches(name, prefix)) continue;
        try items.append(arena, try std.mem.concat(arena, u8, &.{ name, suffix }));
    }
}

/// Completes a word in argument position. Returns false when the candidates
/// must keep their generated order (`-o nosort`). Clears `widen` for sources
/// that must not match more loosely (programmable completion).
fn completeArgument(sh: *Shell, arena: Allocator, line: []const u8, cursor: usize, ctx: Context, items: *std.ArrayList([]const u8), notes: *Notes, kind: *Kind, widen: *bool) !bool {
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
    if (!helpers_allowed and (eql(name, "git") or eql(name, "cargo") or eql(name, "zig") or eql(name, "systemctl"))) return true;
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

    // `--name=value`, `if=value`: the value is usually a path; the help may
    // say it is a directory, a user, a group or a host.
    if (word.len > 1 and std.mem.indexOfScalar(u8, word, '=') != null and (word[0] == '-' or isAssignment(word))) {
        const eq = std.mem.indexOfScalar(u8, ctx.raw, '=') orelse 0;
        var argument: []const u8 = "";
        if (external and word[0] == '-' and helpSafe(sh, command)) {
            if (findOption(try commandOptions(sh, arena, help.key, help.argv), ctx.raw[0 .. eq + 1])) |option| argument = option.argument;
        }
        kind.* = .paths;
        try completeArgumentValue(sh, arena, argumentKind(argument), ctx.raw[0 .. eq + 1], ctx.raw[eq + 1 ..], items);
        if (items.items.len > 0 or word[0] == '-') return true;
    }
    if (external and word.len > 0 and word[0] == '-') {
        const options = try commandOptions(sh, arena, help.key, help.argv);
        try appendOptions(arena, items, notes, options, word, ctx);
        // In the order the help lists them, so `-a` stays beside `--all`.
        if (items.items.len > 0) return false;
    }
    if (external and helpSafe(sh, command)) {
        // The value of the option before the word: `tar -C <Tab>` takes a
        // directory, `--user <Tab>` a user.
        if (previous.len > 1 and previous[0] == '-' and std.mem.indexOfScalar(u8, previous, '=') == null) {
            if (findOption(try commandOptions(sh, arena, help.key, help.argv), previous)) |option| {
                if (option.argument.len > 0) {
                    kind.* = .paths;
                    try completeArgumentValue(sh, arena, argumentKind(option.argument), "", ctx.raw, items);
                    return true;
                }
            }
        }
        // Subcommands that `--help` lists under a "Commands:" heading, and
        // theirs in turn: `docker <Tab>`, `docker container <Tab>`.
        if (std.mem.indexOfScalar(u8, word, '/') == null) {
            if (try subcommandsAt(sh, arena, ctx, command)) |subcommands| {
                try appendNamed(arena, items, notes, subcommands, word);
                if (items.items.len > 0) return true;
            }
        }
    }
    kind.* = .paths;
    try completePaths(sh, arena, ctx.raw, .all, items);
    return true;
}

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

fn findOption(options: []const Option, name: []const u8) ?Option {
    for (options) |option| {
        if (eql(option.name, name)) return option;
    }
    // `--output FILE` is listed as `--output=FILE`, and the other way round.
    const bare = std.mem.trimEnd(u8, name, "=");
    for (options) |option| {
        if (eql(std.mem.trimEnd(u8, option.name, "="), bare)) return option;
    }
    return null;
}

const ArgumentKind = enum { path, directory, user, group, host, signal };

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
fn completeArgumentValue(sh: *Shell, arena: Allocator, kind: ArgumentKind, before: []const u8, raw: []const u8, items: *std.ArrayList([]const u8)) !void {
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
        var targets: std.ArrayList([]const u8) = .empty;
        try makeTargets(sh, arena, ctx, &targets);
        try appendWithSuffix(arena, items, targets.items, word, " ");
        if (items.items.len == 0) {
            kind.* = .paths;
            try completePaths(sh, arena, ctx.raw, .all, items);
        }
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
        // `chown user:group`: users, then the groups after the colon.
        if (eql(name, "chown")) {
            if (std.mem.indexOfScalar(u8, ctx.raw, ':')) |colon| {
                try completeArgumentValue(sh, arena, .group, ctx.raw[0 .. colon + 1], ctx.raw[colon + 1 ..], items);
            } else {
                try completeArgumentValue(sh, arena, .user, "", ctx.raw, items);
            }
        } else {
            try completeArgumentValue(sh, arena, .group, "", ctx.raw, items);
        }
        return true;
    }
    if (isVariableCommand(name) and !dash and std.mem.indexOfScalar(u8, word, '=') == null) {
        var names: std.ArrayList([]const u8) = .empty;
        try variableNames(sh, arena, word, &names);
        for (names.items) |variable| {
            const text = try std.mem.concat(arena, u8, &.{ variable, " " });
            try items.append(arena, text);
            try note(arena, notes, text, try variableValue(sh, arena, variable));
        }
        return true;
    }
    if ((eql(name, "alias") or eql(name, "unalias")) and !dash and std.mem.indexOfScalar(u8, word, '=') == null) {
        var it = sh.aliases.iterator();
        while (it.next()) |entry| {
            if (!wordMatches(entry.key_ptr.*, word)) continue;
            const suffix: []const u8 = if (eql(name, "alias")) "=" else " ";
            const text = try std.mem.concat(arena, u8, &.{ entry.key_ptr.*, suffix });
            try items.append(arena, text);
            try note(arena, notes, text, try visible(arena, entry.value_ptr.*));
        }
        return true;
    }
    if (eql(name, "help") and !dash) {
        for (builtins.all()) |b| {
            if (!wordMatches(b.name, word)) continue;
            const text = try std.mem.concat(arena, u8, &.{ b.name, " " });
            try items.append(arena, text);
            try note(arena, notes, text, b.summary);
        }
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

fn isVariableCommand(name: []const u8) bool {
    for ([_][]const u8{ "unset", "export", "declare", "typeset", "readonly", "local", "let" }) |command| {
        if (eql(name, command)) return true;
    }
    return false;
}

/// Completes the path after the first `=` of `raw` (`--file=src/`,
/// `PREFIX=~/lo`), keeping what comes before it.
fn completeValue(sh: *Shell, arena: Allocator, raw: []const u8, items: *std.ArrayList([]const u8)) !void {
    const eq = std.mem.indexOfScalar(u8, raw, '=') orelse return;
    var values: std.ArrayList([]const u8) = .empty;
    try completePaths(sh, arena, raw[eq + 1 ..], .all, &values);
    for (values.items) |value_text| try items.append(arena, try std.mem.concat(arena, u8, &.{ raw[0 .. eq + 1], value_text }));
}

fn optionUsed(ctx: Context, name: []const u8) bool {
    const takes_value = std.mem.endsWith(u8, name, "=");
    for (ctx.words, 0..) |used, index| {
        if (index == ctx.cword) continue;
        if (takes_value) {
            if (std.mem.startsWith(u8, used, name)) return true;
        } else if (eql(used, name)) {
            return true;
        }
    }
    return false;
}

fn isExternal(sh: *Shell, name: []const u8) bool {
    if (builtins.isBuiltin(name) or sh.getFunc(name) != null or sh.getAlias(name) != null) return false;
    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const resolved = node.resolve(sh, arena_state.allocator(), name) catch return false;
    return resolved != null;
}

/// Adds option candidates with their descriptions; ones that take a value
/// (`--file=`) get no trailing space. A word of `-` offers every option,
/// `--` only the long ones. Options already on the line are left out, as
/// zsh does.
fn appendOptions(arena: Allocator, items: *std.ArrayList([]const u8), notes: *Notes, options: []const Option, word: []const u8, ctx: Context) !void {
    for (options) |option| {
        if (!wordMatches(option.name, word)) continue;
        if (optionUsed(ctx, option.name)) continue;
        const suffix: []const u8 = if (std.mem.endsWith(u8, option.name, "=")) "" else " ";
        const text = try std.mem.concat(arena, u8, &.{ option.name, suffix });
        try items.append(arena, text);
        try note(arena, notes, text, option.description);
    }
}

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

fn programmable(sh: *Shell, arena: Allocator, line: []const u8, cursor: usize, ctx: Context, spec: Spec, items: *std.ArrayList([]const u8)) !bool {
    if (!helpers_allowed) return true;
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

/// The candidates a specification produces for `request.word`, in bash's
/// order: actions, `-G`, `-W`, `-F`, `-C`, then the `-X` filter and the
/// `-P`/`-S` affixes. Shared by Tab and `compgen`.
pub fn generate(sh: *Shell, arena: Allocator, spec: Spec, request: Request, out: *std.ArrayList([]const u8)) !void {
    const word = request.word;
    const actions = spec.actions;
    var generated: std.ArrayList([]const u8) = .empty;

    if (actions.alias) {
        var it = sh.aliases.keyIterator();
        while (it.next()) |name| if (std.mem.startsWith(u8, name.*, word)) try generated.append(arena, try arena.dupe(u8, name.*));
    }
    if (actions.builtin) {
        for (builtins.all()) |b| if (std.mem.startsWith(u8, b.name, word)) try generated.append(arena, b.name);
        for ([_][]const u8{ ".", "eval", "source" }) |name| if (std.mem.startsWith(u8, name, word)) try generated.append(arena, name);
    }
    if (actions.command) try commandNames(sh, arena, word, &generated);
    if (actions.directory) try pathNames(sh, arena, word, .dirs, &generated);
    if (actions.@"export") {
        var it = sh.env.keyIterator();
        while (it.next()) |name| if (std.mem.startsWith(u8, name.*, word)) try generated.append(arena, try arena.dupe(u8, name.*));
    }
    if (actions.file) try pathNames(sh, arena, word, .all, &generated);
    if (actions.function) {
        var it = sh.funcs.keyIterator();
        while (it.next()) |name| if (std.mem.startsWith(u8, name.*, word)) try generated.append(arena, try arena.dupe(u8, name.*));
    }
    if (actions.group) try accountNames(arena, .groups, word, &generated);
    if (actions.hostname) try hostNames(sh, arena, word, &generated);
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
    if (actions.user) try accountNames(arena, .users, word, &generated);
    if (actions.variable) try variableNames(sh, arena, word, &generated);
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
        for (builtins.all()) |b| if (std.mem.startsWith(u8, b.name, word)) try generated.append(arena, b.name);
        for ([_][]const u8{ ".", "eval", "source" }) |name| if (std.mem.startsWith(u8, name, word)) try generated.append(arena, name);
    }
    if (actions.service) try serviceNames(arena, word, &generated);
    if (actions.setopt) {
        var index: usize = 0;
        while (index < set_builtin.option_count) : (index += 1) {
            const name = set_builtin.optionName(index);
            if (std.mem.startsWith(u8, name, word)) try generated.append(arena, name);
        }
    }
    if (actions.shopt) {
        for (shopt_builtin.names) |name| if (std.mem.startsWith(u8, name, word)) try generated.append(arena, name);
    }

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

// --- helper processes ----------------------------------------------------------------------

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

/// Runs `argv` with stdin on /dev/null and returns what it printed, or null
/// when it cannot start or runs past `timeout_ms` (it and its group are killed
/// then). stderr goes to /dev/null unless `merge_stderr` sends it to the
/// output. The bounded runner is shared with the hints and the workspace.
fn runHelper(sh: *Shell, arena: Allocator, argv: []const []const u8, timeout_ms: i64, merge_stderr: bool) ?[]const u8 {
    if (!helpers_allowed) return null;
    // The last line of defence for every path that reaches here: `zig build`
    // runs the project's build.zig, whatever its arguments.
    if (isZigBuild(argv)) {
        if (!sh.config.workspace_exec) return null;
        // It compiles build.zig first, seconds on a cold cache: never on the
        // editor's time. `zig build --help` runs in the background like the
        // step list, and a later Tab reads it; other `zig build` runs are
        // not made for Tab.
        if (argv.len != 3 or !eql(argv[2], "--help")) return null;
        const text = (workspace.zigBuildHelp(sh, workspace.tab_wait_ms) catch null) orelse return null;
        return arena.dupe(u8, text) catch null;
    }
    const path = (proc.resolve(arena, argv[0], sh.pathEnv()) catch return null) orelse return null;
    const envp = sh.buildEnvp(arena) catch return null;
    return helper_proc.run(arena, path, argv, envp, .{ .timeout_ms = timeout_ms, .max_output = helper_output_max, .merge_stderr = merge_stderr });
}

/// A name with a one-line description: an option, a subcommand, a ref.
pub const Option = struct {
    name: []const u8,
    description: []const u8 = "",
    /// What the option takes, as the help names it (`FILE`, `DIR`), or
    /// empty for none or an optional value.
    argument: []const u8 = "",
};

/// Caches that live for the session, owned by `cache_gpa` (the process
/// allocator, not any one shell's, since they outlive none of them): git
/// subcommands, and the options and subcommands read from helper output,
/// keyed by what ran (`ls`, `git commit`, `cargo --list`).
var cache_gpa: ?Allocator = null;
var git_commands: ?[]const []const u8 = null;
var option_cache: std.StringHashMapUnmanaged([]const Option) = .empty;
/// When a helper run that yielded nothing may be tried again, by key. One
/// Tab asks for the same help several times (the subcommand, its options,
/// the hint), and each ask that times out would hold the editor for the
/// whole helper timeout again.
var helper_failed: std.StringHashMapUnmanaged(i64) = .empty;
const helper_retry_ms = 5000;

fn ownLines(gpa: Allocator, names: []const []const u8) ![]const []const u8 {
    const owned = try gpa.alloc([]const u8, names.len);
    for (names, owned) |name, *slot| slot.* = try gpa.dupe(u8, name);
    return owned;
}

fn freeLines(gpa: Allocator, names: []const []const u8) void {
    for (names) |name| gpa.free(name);
    gpa.free(names);
}

fn ownOptions(gpa: Allocator, options: []const Option) ![]const Option {
    const owned = try gpa.alloc(Option, options.len);
    for (options, owned) |option, *slot| slot.* = .{
        .name = try gpa.dupe(u8, option.name),
        .description = try gpa.dupe(u8, option.description),
        .argument = try gpa.dupe(u8, option.argument),
    };
    return owned;
}

fn freeOptions(gpa: Allocator, options: []const Option) void {
    for (options) |option| {
        gpa.free(option.name);
        gpa.free(option.description);
        gpa.free(option.argument);
    }
    gpa.free(options);
}

/// Frees the session caches (git subcommands, parsed helper output).
pub fn resetCaches() void {
    const gpa = cache_gpa orelse return;
    if (git_commands) |names| freeLines(gpa, names);
    git_commands = null;
    var it = option_cache.iterator();
    while (it.next()) |entry| {
        gpa.free(entry.key_ptr.*);
        freeOptions(gpa, entry.value_ptr.*);
    }
    option_cache.deinit(gpa);
    option_cache = .empty;
    var failed = helper_failed.iterator();
    while (failed.next()) |entry| gpa.free(entry.key_ptr.*);
    helper_failed.deinit(gpa);
    helper_failed = .empty;
    cache_gpa = null;
}

/// Runs `argv` once per `key` and keeps what `parse` makes of its output
/// (stderr included) for the session. A run that yields nothing is not
/// kept, but it is not repeated for `helper_retry_ms` either, so one Tab
/// pays a timeout once; a later Tab tries again.
fn cachedHelper(sh: *Shell, arena: Allocator, key: []const u8, argv: []const []const u8, parse: *const fn (Allocator, []const u8) Allocator.Error![]const Option) ![]const Option {
    if (option_cache.get(key)) |cached| return cached;
    // Failures are keyed by the invocation, not the cache key: option
    // discovery and the subcommand fallback run the same `tool --help` under
    // different cache keys, and one Tab must not time out on it twice.
    const fail_key = try failureKey(arena, argv);
    if (helper_failed.get(fail_key)) |retry_at| {
        if (helper_proc.monotonicMs() < retry_at) return &.{};
    }
    const output = runHelper(sh, arena, argv, helper_timeout_ms, true) orelse {
        // Not failures: hints run no helpers, and `zig build --help` answers
        // null while its background run is still going. A later Tab reads it.
        if (helpers_allowed and !isZigBuild(argv)) rememberFailure(fail_key);
        return &.{};
    };
    const parsed = try parse(arena, output);
    if (cache_gpa == null) cache_gpa = std.heap.smp_allocator;
    const gpa = cache_gpa.?;
    const owned = try ownOptions(gpa, parsed);
    errdefer freeOptions(gpa, owned);
    const owned_key = try gpa.dupe(u8, key);
    errdefer gpa.free(owned_key);
    try option_cache.put(gpa, owned_key, owned);
    return owned;
}

fn isZigBuild(argv: []const []const u8) bool {
    return argv.len >= 2 and eql(basename(argv[0]), "zig") and eql(argv[1], "build");
}

fn failureKey(arena: Allocator, argv: []const []const u8) ![]const u8 {
    return std.mem.join(arena, "\x00", argv);
}

/// Notes that the helper for `key` just failed. Out of memory only means it
/// is tried again at once.
fn rememberFailure(key: []const u8) void {
    if (cache_gpa == null) cache_gpa = std.heap.smp_allocator;
    const gpa = cache_gpa.?;
    const retry_at = helper_proc.monotonicMs() + helper_retry_ms;
    if (helper_failed.getPtr(key)) |slot| {
        slot.* = retry_at;
        return;
    }
    const owned_key = gpa.dupe(u8, key) catch return;
    helper_failed.put(gpa, owned_key, retry_at) catch gpa.free(owned_key);
}

/// The options in `argv`'s help output, read once per `key`.
fn commandOptions(sh: *Shell, arena: Allocator, key: []const u8, argv: []const []const u8) ![]const Option {
    return cachedHelper(sh, arena, key, argv, parseOptions);
}

/// Options with descriptions from help text, as fish reads them: each line
/// that starts with an option lists its spellings (`-a, --all`,
/// `--size=SIZE`, `--color[=WHEN]`) and then, after a gap of two blanks,
/// the description, or the description starts on the next line. Long
/// options that the text only mentions elsewhere follow, without one.
pub fn parseOptions(arena: Allocator, help: []const u8) Allocator.Error![]const Option {
    const text = try stripEscapes(arena, help);
    var options: std.ArrayList(Option) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    // Options of the last option line that still wait for a description.
    var waiting: std.ArrayList(usize) = .empty;
    var waiting_indent: usize = 0;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \t\r");
        const body = std.mem.trimStart(u8, line, " \t");
        const indent = line.len - body.len;
        if (body.len == 0) {
            waiting.clearRetainingCapacity();
            continue;
        }
        if (!startsOption(body)) {
            if (waiting.items.len > 0 and indent > waiting_indent) {
                for (waiting.items) |index| options.items[index].description = body;
            }
            waiting.clearRetainingCapacity();
            continue;
        }
        const gap = descriptionGap(body);
        const spec = body[0 .. gap orelse body.len];
        const description = if (gap) |at| std.mem.trimStart(u8, body[at..], " \t") else "";
        waiting.clearRetainingCapacity();
        waiting_indent = indent;
        // The spellings on this line share the argument the line names:
        // `-o, --output=FILE` and `-w COLS` both take one.
        const first_new = options.items.len;
        var argument: []const u8 = "";
        var tokens = std.mem.tokenizeAny(u8, spec, " ,|");
        while (tokens.next()) |token| {
            const name = optionName(token) orelse {
                if (argument.len == 0 and token.len > 0 and token[0] != '[' and options.items.len > first_new) argument = std.mem.trim(u8, token, "<>");
                continue;
            };
            if (name.len < token.len and token[name.len] != '[') {
                argument = std.mem.trim(u8, token[name.len..], "<>=");
            }
            const gop = try seen.getOrPut(arena, name);
            if (gop.found_existing) continue;
            try options.append(arena, .{ .name = name, .description = description });
            if (description.len == 0) try waiting.append(arena, options.items.len - 1);
        }
        for (options.items[first_new..]) |*option| option.argument = argument;
    }
    for (try parseLongOptions(arena, text)) |name| {
        // `--color=auto` in prose is the `--color[=WHEN]` already listed.
        const bare = std.mem.trimEnd(u8, name, "=");
        if (seen.contains(bare) or seen.contains(try std.mem.concat(arena, u8, &.{ bare, "=" }))) continue;
        try seen.put(arena, name, {});
        try options.append(arena, .{ .name = name });
    }
    return options.items;
}

fn startsOption(body: []const u8) bool {
    if (body.len < 2 or body[0] != '-') return false;
    const after = if (body[1] == '-') @as(usize, 2) else 1;
    return after < body.len and (std.ascii.isAlphanumeric(body[after]) or body[after] == '?');
}

/// Where the description starts on an option line: after the first run of
/// two blanks or a tab, or null when the line holds only options.
fn descriptionGap(body: []const u8) ?usize {
    var i: usize = 0;
    while (i < body.len) : (i += 1) {
        if (body[i] == '\t') return i;
        if (body[i] == ' ' and i + 1 < body.len and body[i + 1] == ' ') return i;
    }
    return null;
}

/// The option an option-list token names: `--size=SIZE` is `--size=`,
/// `--color[=WHEN]` is `--color`, `-I<dir>` is `-I`. Null for a token
/// that is not an option (`SIZE`, `-`).
fn optionName(token: []const u8) ?[]const u8 {
    if (token.len < 2 or token[0] != '-') return null;
    var end: usize = if (token[1] == '-') 2 else 1;
    const name_start = end;
    while (end < token.len and (std.ascii.isAlphanumeric(token[end]) or token[end] == '-' or token[end] == '_' or token[end] == '?')) end += 1;
    if (end == name_start) return null;
    if (end < token.len and token[end] == '=') return token[0 .. end + 1];
    return token[0..end];
}

/// Subcommands from help text: the entries under each heading that names
/// commands ("Commands:", "Management Commands:", "The commands are:"),
/// as `docker`, `kubectl`, `go`, `pip` and many others list them. An entry
/// is an indented name (`run`, `list, ls`, `buildx*`), then a gap or ` - `,
/// then the description.
pub fn parseSubcommands(arena: Allocator, help: []const u8) Allocator.Error![]const Option {
    const text = try stripEscapes(arena, help);
    var out: std.ArrayList(Option) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var in_section = false;
    var found_in_section = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \t\r");
        const body = std.mem.trimStart(u8, line, " \t");
        if (body.len == 0) {
            // A blank line may follow the heading; after entries it ends them.
            if (found_in_section) in_section = false;
            continue;
        }
        if (body.len == line.len) {
            in_section = isCommandHeading(body);
            found_in_section = false;
            continue;
        }
        if (!in_section or body[0] == '-') continue;
        var name_end: usize = 0;
        while (name_end < body.len and !isBlankByte(body[name_end])) : (name_end += 1) {
            if (body[name_end] == ',' and name_end + 1 < body.len and body[name_end + 1] == ' ') name_end += 1;
        }
        const names = body[0..name_end];
        var rest = std.mem.trimStart(u8, body[name_end..], " \t");
        if (std.mem.startsWith(u8, rest, "- ")) rest = rest[2..];
        var parts = std.mem.tokenizeAny(u8, names, ", |");
        while (parts.next()) |part| {
            const name = std.mem.trimEnd(u8, part, "*:");
            if (name.len == 0 or std.mem.indexOfNone(u8, name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.") != null) continue;
            found_in_section = true;
            const gop = try seen.getOrPut(arena, name);
            if (gop.found_existing) continue;
            try out.append(arena, .{ .name = name, .description = rest });
        }
    }
    return out.items;
}

fn isCommandHeading(line: []const u8) bool {
    const heading = std.mem.trimEnd(u8, line, ":");
    if (heading.len == line.len and !isUpperWords(line)) return false;
    var lower: [80]u8 = undefined;
    if (heading.len > lower.len) return false;
    const folded = std.ascii.lowerString(&lower, heading);
    return std.mem.indexOf(u8, folded, "command") != null;
}

/// `CORE COMMANDS`: a heading without a colon, as gh writes them.
fn isUpperWords(line: []const u8) bool {
    for (line) |c| {
        if (std.ascii.isLower(c)) return false;
    }
    return true;
}

/// Names with descriptions from a two-column list (`cargo --list`,
/// `zig help`, `git help -a`): an indented line of a name, a gap, and the
/// description. Lines whose first word starts with `-` are options, not
/// names, and are left out.
pub fn parseNameList(arena: Allocator, text: []const u8) Allocator.Error![]const Option {
    var out: std.ArrayList(Option) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \t\r");
        const body = std.mem.trimStart(u8, line, " \t");
        if (body.len == 0 or body.len == line.len or body[0] == '-') continue;
        const name_end = std.mem.indexOfAny(u8, body, " \t") orelse body.len;
        const name = body[0..name_end];
        if (std.mem.indexOfNone(u8, name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.:") != null) continue;
        const rest = std.mem.trimStart(u8, body[name_end..], " \t");
        // One blank after the name is prose, not a column, unless a note
        // in parentheses follows (`install (default)`).
        const column = name_end + 1 < body.len and (body[name_end] == '\t' or body[name_end + 1] == ' ' or body[name_end + 1] == '(');
        if (rest.len > 0 and !column) continue;
        const gop = try seen.getOrPut(arena, name);
        if (gop.found_existing) continue;
        try out.append(arena, .{ .name = name, .description = rest });
    }
    return out.items;
}

/// Removes CSI and OSC escape sequences; some programs style `--help` even
/// when it goes to a pipe.
fn stripEscapes(arena: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOfScalar(u8, text, 0x1b) == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != 0x1b) {
            try out.append(arena, text[i]);
            i += 1;
            continue;
        }
        i += 1;
        if (i >= text.len) break;
        if (text[i] == '[') {
            i += 1;
            while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) i += 1;
            i += 1;
        } else if (text[i] == ']') {
            while (i < text.len) : (i += 1) {
                if (text[i] == 0x07) break;
                if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') {
                    i += 1;
                    break;
                }
            }
            i += 1;
        } else {
            i += 1;
        }
    }
    return out.items;
}

/// Extracts `--name` and `--name=` from help text, in order of appearance.
pub fn parseLongOptions(arena: Allocator, help: []const u8) ![]const []const u8 {
    const text = try stripEscapes(arena, help);
    var options: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, text, i, "--")) |at| {
        i = at + 2;
        if (at > 0 and !(isBlankByte(text[at - 1]) or text[at - 1] == '\n' or text[at - 1] == ',' or text[at - 1] == '[' or text[at - 1] == '(' or text[at - 1] == '|')) continue;
        var end = i;
        if (end >= text.len or !std.ascii.isAlphanumeric(text[end])) continue;
        while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '-' or text[end] == '_')) end += 1;
        const takes_value = end < text.len and text[end] == '=';
        const option = if (takes_value) text[at .. end + 1] else text[at..end];
        i = end;
        const gop = try seen.getOrPut(arena, option);
        if (gop.found_existing) continue;
        try options.append(arena, option);
    }
    return options.items;
}

// --- git ----------------------------------------------------------------------------------

const ref_subcommands = [_][]const u8{
    "checkout",     "switch",     "merge",    "rebase",      "branch",    "log",      "diff",     "reset",
    "show",         "revert",     "tag",      "cherry-pick", "rev-parse", "rev-list", "describe", "shortlog",
    "format-patch", "range-diff", "difftool", "whatchanged", "bisect",    "worktree",
};
const remote_subcommands = [_][]const u8{ "push", "pull", "fetch" };

fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

fn gitLines(sh: *Shell, arena: Allocator, argv: []const []const u8) ![]const []const u8 {
    const output = runHelper(sh, arena, argv, helper_timeout_ms, false) orelse return &.{};
    var lines: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, output, "\r\n");
    while (it.next()) |line| try lines.append(arena, std.mem.trim(u8, line, " \t"));
    return lines.items;
}

fn gitSubcommands(sh: *Shell, arena: Allocator) ![]const []const u8 {
    if (git_commands) |names| return names;
    const names = try gitLines(sh, arena, &.{ "git", "--list-cmds=main,others,alias,nohelpers" });
    // Cache only a real answer, so a timeout is retried next time.
    if (names.len == 0) return names;
    if (cache_gpa == null) cache_gpa = std.heap.smp_allocator;
    git_commands = try ownLines(cache_gpa.?, names);
    return git_commands.?;
}

fn completeGit(sh: *Shell, arena: Allocator, ctx: Context, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    const words = ctx.words;
    const word = ctx.word;
    var subcommand_index: ?usize = null;
    var i = ctx.command_index.? + 1;
    while (i < ctx.cword) : (i += 1) {
        const arg = words[i];
        if (eql(arg, "-C") or eql(arg, "-c") or eql(arg, "--git-dir") or eql(arg, "--work-tree") or eql(arg, "--namespace")) {
            i += 1;
            continue;
        }
        if (arg.len > 0 and arg[0] == '-') continue;
        subcommand_index = i;
        break;
    }

    const sub_index = subcommand_index orelse {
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

// --- cd, processes, signals, man pages ------------------------------------------------------

/// Directories under each `CDPATH` entry, for a relative word, as zsh offers
/// them. Each is described by the entry it comes from.
fn completeCdpath(sh: *Shell, arena: Allocator, ctx: Context, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    const word = ctx.word;
    if (word.len > 0 and (word[0] == '/' or word[0] == '.' or word[0] == '~')) return;
    if (openQuote(ctx.raw) != null) return;
    const text = sh.getEnv("CDPATH") orelse switch (sh.getVar("CDPATH") orelse return) {
        .string => |t| t,
        else => return,
    };
    const slash = std.mem.lastIndexOfScalar(u8, word, '/');
    const sub = if (slash) |at| word[0 .. at + 1] else "";
    const base = if (slash) |at| word[at + 1 ..] else word;
    var entries = std.mem.splitScalar(u8, text, ':');
    while (entries.next()) |entry| {
        if (entry.len == 0 or eql(entry, ".")) continue;
        const dir = try std.mem.concat(arena, u8, &.{ try sh.tildeExpand(arena, entry), "/", sub });
        var found: std.ArrayList([]const u8) = .empty;
        try listPaths(arena, try quote(arena, sub), dir, base, null, .dirs, true, &found);
        for (found.items) |candidate| {
            try items.append(arena, candidate);
            try note(arena, notes, candidate, entry);
        }
    }
}

/// Signal names, as `-TERM` after `kill` (`prefix` "-") or `TERM` after
/// `kill -s`, described by their numbers.
fn completeSignals(arena: Allocator, word: []const u8, prefix: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    var number: u32 = 1;
    while (number < 32) : (number += 1) {
        const signal_name = proc.signalName(number);
        if (signal_name.len == 0 or std.ascii.isDigit(signal_name[0]) or eql(signal_name, "SIG")) continue;
        const text = try std.fmt.allocPrint(arena, "{s}{s} ", .{ prefix, signal_name });
        if (!wordMatches(std.mem.trimEnd(u8, text, " "), word)) continue;
        try items.append(arena, text);
        try note(arena, notes, text, try std.fmt.allocPrint(arena, "signal {d}", .{number}));
    }
}

pub const Process = struct { pid: []const u8, name: []const u8 };

/// The `Name:` and real `Uid:` fields of a `/proc/PID/status` file.
pub fn parseProcStatus(text: []const u8) struct { name: []const u8, uid: ?u32, kernel: bool } {
    var name: []const u8 = "";
    var uid: ?u32 = null;
    var kernel = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "Name:")) {
            name = std.mem.trim(u8, line["Name:".len..], " \t");
        } else if (std.mem.startsWith(u8, line, "Uid:")) {
            var fields = std.mem.tokenizeAny(u8, line["Uid:".len..], " \t");
            uid = std.fmt.parseInt(u32, fields.next() orelse "", 10) catch null;
        } else if (std.mem.startsWith(u8, line, "PPid:")) {
            // Kernel threads are children of kthreadd, process 2.
            kernel = eql(std.mem.trim(u8, line["PPid:".len..], " \t"), "2");
        } else if (std.mem.startsWith(u8, line, "Kthread:")) {
            kernel = eql(std.mem.trim(u8, line["Kthread:".len..], " \t"), "1");
        }
    }
    return .{ .name = name, .uid = uid, .kernel = kernel };
}

/// The processes of the current user, from /proc, without kernel threads.
fn ownProcesses(arena: Allocator) ![]const Process {
    if (os.is_darwin) {
        var own: std.ArrayList(Process) = .empty;
        for (try linux.processes(arena)) |process| {
            if (process.uid != linux.getuid() or process.zombie or process.comm().len == 0) continue;
            try own.append(arena, .{ .pid = try std.fmt.allocPrint(arena, "{d}", .{process.pid}), .name = try arena.dupe(u8, process.comm()) });
        }
        return own.items;
    }
    var dir = fs.openDir("/proc") orelse return &.{};
    defer dir.close();
    const me = linux.getuid();
    var out: std.ArrayList(Process) = .empty;
    while (dir.next()) |entry| {
        if (std.mem.indexOfNone(u8, entry.name, "0123456789") != null) continue;
        const path = try std.fmt.allocPrintSentinel(arena, "/proc/{s}/status", .{entry.name}, 0);
        const text = (fs.readFileAlloc(arena, path, 4096) catch null) orelse continue;
        const status = parseProcStatus(text);
        if (status.uid != me or status.name.len == 0 or status.kernel or eql(entry.name, "2")) continue;
        try out.append(arena, .{ .pid = try arena.dupe(u8, entry.name), .name = status.name });
    }
    return out.items;
}

/// `kill` takes process ids, described by their names, as fish shows them;
/// `pkill` and the like take the names.
fn completeProcesses(arena: Allocator, word: []const u8, what: enum { pids, names }, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    for (try ownProcesses(arena)) |process| {
        switch (what) {
            .pids => {
                if (!wordMatches(process.pid, word) and !(match_mode != .prefix and wordMatches(process.name, word))) continue;
                const text = try std.mem.concat(arena, u8, &.{ process.pid, " " });
                try items.append(arena, text);
                try note(arena, notes, text, process.name);
            },
            .names => {
                if (!wordMatches(process.name, word)) continue;
                try items.append(arena, try std.mem.concat(arena, u8, &.{ try quote(arena, process.name), " " }));
            },
        }
    }
}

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
fn completeManPages(sh: *Shell, arena: Allocator, word: []const u8, section: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !void {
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

fn appendNamed(arena: Allocator, items: *std.ArrayList([]const u8), notes: *Notes, entries: []const Option, word: []const u8) !void {
    for (entries) |entry| {
        if (!wordMatches(entry.name, word)) continue;
        const text = try std.mem.concat(arena, u8, &.{ try quote(arena, entry.name), " " });
        try items.append(arena, text);
        try note(arena, notes, text, entry.description);
    }
}

/// The words of a command after its name that are not options.
fn positionals(ctx: Context) []const []const u8 {
    return ctx.words[ctx.command_index.? + 1 .. ctx.cword];
}

fn firstPositional(ctx: Context) ?[]const u8 {
    for (positionals(ctx)) |arg| {
        if (arg.len > 0 and arg[0] != '-') return arg;
    }
    return null;
}

/// `npm run <script>`, and the subcommands; yarn, pnpm and bun also run a
/// script named in place of a subcommand.
fn completePackageManager(sh: *Shell, arena: Allocator, ctx: Context, name: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !bool {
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
fn completeComposeServices(sh: *Shell, arena: Allocator, ctx: Context, name: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !bool {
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
fn completeSubcommandTool(sh: *Shell, arena: Allocator, ctx: Context, name: []const u8, items: *std.ArrayList([]const u8), notes: *Notes) !bool {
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

fn completeSystemctl(sh: *Shell, arena: Allocator, ctx: Context, items: *std.ArrayList([]const u8), notes: *Notes) !bool {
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

fn makeTargets(sh: *Shell, arena: Allocator, ctx: Context, out: *std.ArrayList([]const u8)) !void {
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

fn completeHosts(sh: *Shell, arena: Allocator, ctx: Context, name: []const u8, items: *std.ArrayList([]const u8)) !void {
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
fn hostNames(sh: *Shell, arena: Allocator, prefix: []const u8, out: *std.ArrayList([]const u8)) !void {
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

fn completeJobs(sh: *Shell, arena: Allocator, word: []const u8, items: *std.ArrayList([]const u8)) !void {
    for (sh.jobs.jobs.items) |job| {
        if (job.state == .done) continue;
        const spec = try std.fmt.allocPrint(arena, "%{d}", .{job.id});
        if (std.mem.startsWith(u8, spec, word)) try items.append(arena, try std.mem.concat(arena, u8, &.{ spec, " " }));
    }
}

/// First field of each line of a passwd-format file (`/etc/passwd`,
/// `/etc/group`) that starts with `prefix`.
fn accountNames(arena: Allocator, of: enum { users, groups }, prefix: []const u8, out: *std.ArrayList([]const u8)) !void {
    // macOS asks a directory service, which may be a company's and take
    // seconds: Tab may wait for that, a typed key may not.
    if (os.is_darwin and !helpers_allowed) return;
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
fn serviceNames(arena: Allocator, prefix: []const u8, out: *std.ArrayList([]const u8)) !void {
    const text = (fs.readFileAlloc(arena, "/etc/services", helper_output_max) catch null) orelse return;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeAny(u8, line, " \t");
        const name = fields.next() orelse continue;
        if (name[0] == '#') continue;
        if (std.mem.startsWith(u8, name, prefix)) try out.append(arena, name);
    }
}

/// Longest prefix shared by every candidate. The editor inserts this before
/// deciding whether the completion is unambiguous.
pub fn commonPrefix(items: []const []const u8) usize {
    if (items.len == 0) return 0;
    var len = items[0].len;
    for (items[1..]) |item| {
        var i: usize = 0;
        const limit = @min(len, item.len);
        while (i < limit and items[0][i] == item[i]) i += 1;
        len = i;
        if (len == 0) break;
    }
    return len;
}

// --- tests ----------------------------------------------------------------------------------

const testing = std.testing;

test "completion finds files and commands" {
    var sh = try Shell.initBare(testing.allocator);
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
    var sh = try Shell.initBare(testing.allocator);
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
    var sh = try Shell.initBare(testing.allocator);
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

test "common prefix" {
    const items = [_][]const u8{ "src/main.zig", "src/main_test.zig" };
    try testing.expectEqual(@as(usize, 8), commonPrefix(&items));
}

test "line parsing finds the command and the current word" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ctx = try parseLine(arena, "ls -la", 6);
    try testing.expectEqual(@as(usize, 1), ctx.cword);
    try testing.expectEqual(@as(usize, 3), ctx.start);
    try testing.expectEqual(@as(?usize, 0), ctx.command_index);

    ctx = try parseLine(arena, "ls | gr", 7);
    try testing.expectEqual(@as(?usize, null), ctx.command_index);
    try testing.expectEqualStrings("gr", ctx.word);

    ctx = try parseLine(arena, "FOO=1 sudo git che x", 18);
    try testing.expectEqual(@as(?usize, 2), ctx.command_index);
    try testing.expectEqual(@as(usize, 3), ctx.cword);
    try testing.expectEqual(@as(usize, 5), ctx.words.len);

    ctx = try parseLine(arena, "cat 'my fi", 10);
    try testing.expectEqualStrings("my fi", ctx.word);
    try testing.expectEqual(@as(usize, 4), ctx.start);

    ctx = try parseLine(arena, "git commit ", 11);
    try testing.expectEqual(@as(usize, 2), ctx.cword);
    try testing.expectEqualStrings("", ctx.word);

    ctx = try parseLine(arena, "echo hi > ou", 12);
    try testing.expect(ctx.redirect);
    ctx = try parseLine(arena, "cmd 2>/dev/nu", 13);
    try testing.expect(ctx.redirect);
    try testing.expectEqualStrings("/dev/nu", ctx.word);
}

test "programmable completion with word lists and functions" {
    const exec = @import("../exec/exec.zig");
    var sh = try Shell.initBare(testing.allocator);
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

test "long options are read from help text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const options = try parseLongOptions(arena_state.allocator(),
        \\  -a, --all                  do not ignore entries
        \\      --color[=WHEN]         colorize the output
        \\      --block-size=SIZE      scale sizes
        \\  -h, --help                 this help (also --help)
        \\ not--an-option
        \\
    ++ " \x1b]8;;https://example.org\x1b\\\x1b[1m--styled[=WHEN]\x1b[0m\x1b]8;;\x1b\\\n");
    const expected = [_][]const u8{ "--all", "--color", "--block-size=", "--help", "--styled" };
    try testing.expectEqual(expected.len, options.len);
    for (expected, options) |want, got| try testing.expectEqualStrings(want, got);
}

test "job specs complete for fg" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    _ = try sh.jobs.add(sh.gpa, 4242, &.{4242}, "sleep 30", false);

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const res = try complete(&sh, arena_state.allocator(), "fg %", 4);
    try testing.expectEqual(@as(usize, 1), res.items.len);
    try testing.expectEqualStrings("%1 ", res.items[0]);
}

test "helper processes time out" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.setEnv("PATH", "/usr/bin:/bin");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("hi\n", runHelper(&sh, arena, &.{ "echo", "hi" }, 1000, false).?);
    const started = nowMs();
    try testing.expect(runHelper(&sh, arena, &.{ "sleep", "5" }, 100, false) == null);
    try testing.expect(nowMs() - started < 2000);
}

test "a helper that closes stdout and keeps running does not freeze completion" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.setEnv("PATH", "/usr/bin:/bin");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const started = nowMs();
    try testing.expect(runHelper(&sh, arena, &.{ "/bin/sh", "-c", "exec 1>&-; sleep 30" }, 300, false) == null);
    try testing.expect(nowMs() - started < 2000);
}

test "long options of a command come from its --help" {
    if (os.is_darwin) return error.SkipZigTest; // the BSD `ls` has no --help
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    defer resetCaches();
    try sh.setEnv("PATH", "/usr/bin:/bin");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const res = try complete(&sh, arena_state.allocator(), "ls --almost-a", 13);
    try testing.expectEqual(@as(usize, 1), res.items.len);
    try testing.expectEqualStrings("--almost-all ", res.items[0]);
    try testing.expect(option_cache.get("ls") != null);
}

test "a helper that failed is not run again at once, but is after its backoff" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    defer resetCaches();
    try sh.setEnv("PATH", "/usr/bin:/bin");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = &[_][]const u8{ "wsh-no-such-helper", "--help" };
    const key = try failureKey(arena, argv);
    try testing.expectEqual(@as(usize, 0), (try cachedHelper(&sh, arena, "subcommands wsh-no-such-helper", argv, parseSubcommands)).len);
    try testing.expect(helper_failed.get(key) != null);
    // Within the backoff the helper is not even looked for: a script that
    // appears now stays unrun.
    helper_failed.getPtr(key).?.* = helper_proc.monotonicMs() + 60_000;
    try testing.expectEqual(@as(usize, 0), (try cachedHelper(&sh, arena, "subcommands wsh-no-such-helper", argv, parseSubcommands)).len);
    // Past it, the run is tried (and fails again here), with a new deadline.
    helper_failed.getPtr(key).?.* = helper_proc.monotonicMs() - 1;
    try testing.expectEqual(@as(usize, 0), (try cachedHelper(&sh, arena, "subcommands wsh-no-such-helper", argv, parseSubcommands)).len);
    try testing.expect(helper_failed.get(key).? > helper_proc.monotonicMs());
}

test "one failing invocation is not rerun under another cache key" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    defer resetCaches();
    try sh.setEnv("PATH", "/usr/bin:/bin");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Option discovery keys its cache by `tool`, the subcommand fallback by
    // `subcommands tool`; both run `tool --help`.
    const argv = &[_][]const u8{ "wsh-no-such-helper", "--help" };
    const key = try failureKey(arena, argv);
    try testing.expectEqual(@as(usize, 0), (try cachedHelper(&sh, arena, "wsh-no-such-helper", argv, parseOptions)).len);
    try testing.expectEqual(@as(u32, 1), helper_failed.count());
    const marker = helper_proc.monotonicMs() + 60_000;
    helper_failed.getPtr(key).?.* = marker;
    try testing.expectEqual(@as(usize, 0), (try cachedHelper(&sh, arena, "subcommands wsh-no-such-helper", argv, parseSubcommands)).len);
    // A rerun would have replaced the marker with a fresh short deadline.
    try testing.expectEqual(marker, helper_failed.get(key).?);
    try testing.expectEqual(@as(u32, 1), helper_failed.count());
}

test "menu descriptions name each command's kind" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.defineFunc("myfunc", "{ :; }");
    try sh.setAlias("ll", "ls -l --color=auto");
    try sh.setAlias("multi", "echo a\necho b");

    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result: Result = .{
        .start = 0,
        .kind = .commands,
        .items = &.{ "cd ", "myfunc ", "ll ", "multi ", "if ", "ls ", "src/", "README.md " },
    };
    const descriptions = try describe(&sh, arena, result);
    try testing.expectEqual(result.items.len, descriptions.len);
    // A builtin shows its one-line summary from the builtin table.
    try testing.expectEqualStrings(builtins.lookup("cd").?.summary, descriptions[0]);
    try testing.expectEqualStrings("function", descriptions[1]);
    try testing.expectEqualStrings("alias: ls -l --color=auto", descriptions[2]);
    try testing.expectEqualStrings("alias: echo a^Jecho b", descriptions[3]);
    try testing.expectEqualStrings("keyword", descriptions[4]);
    try testing.expectEqualStrings("command", descriptions[5]);
    try testing.expectEqualStrings("directory", descriptions[6]);
    try testing.expectEqualStrings("", descriptions[7]);
}

test "an autoloadable function completes in every match mode" {
    var sh = try Shell.initBare(testing.allocator);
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
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const res = try complete(&sh, arena_state.allocator(), "whil", 4);
    try testing.expectEqualStrings("while ", res.items[0]);
    try testing.expectEqual(Kind.commands, res.kind);
}

test "menu descriptions show variable values with control characters visible" {
    var sh = try Shell.initBare(testing.allocator);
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
    var sh = try Shell.initBare(testing.allocator);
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

test "options come with their descriptions, short and long" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const options = try parseOptions(arena_state.allocator(),
        \\Usage: ls [OPTION]... [FILE]...
        \\  -a, --all                  do not ignore entries starting with .
        \\      --block-size=SIZE      with -l, scale sizes by SIZE
        \\      --color[=WHEN]         color the output WHEN
        \\  -I, --ignore=PATTERN
        \\                             do not list entries matching PATTERN
        \\  -w COLS                    set output width to COLS
        \\    -n, --dry-run         dry run
        \\See also --version for the version.
        \\
    );
    const expected = [_]Option{
        .{ .name = "-a", .description = "do not ignore entries starting with ." },
        .{ .name = "--all", .description = "do not ignore entries starting with ." },
        .{ .name = "--block-size=", .description = "with -l, scale sizes by SIZE" },
        .{ .name = "--color", .description = "color the output WHEN" },
        .{ .name = "-I", .description = "do not list entries matching PATTERN" },
        .{ .name = "--ignore=", .description = "do not list entries matching PATTERN" },
        .{ .name = "-w", .description = "set output width to COLS" },
        .{ .name = "-n", .description = "dry run" },
        .{ .name = "--dry-run", .description = "dry run" },
        .{ .name = "--version", .description = "" },
    };
    try testing.expectEqual(expected.len, options.len);
    for (expected, options) |want, got| {
        try testing.expectEqualStrings(want.name, got.name);
        try testing.expectEqualStrings(want.description, got.description);
    }
}

test "two-column name lists are read with their descriptions" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const names = try parseNameList(arena_state.allocator(),
        \\Installed Commands:
        \\    build                Compile a local package
        \\    b                    alias: build
        \\  install (default)            Copy build artifacts
        \\  -h, --help       Print usage
        \\   lfs
        \\  see the manual for more
        \\
    );
    const expected = [_]Option{
        .{ .name = "build", .description = "Compile a local package" },
        .{ .name = "b", .description = "alias: build" },
        .{ .name = "install", .description = "(default)            Copy build artifacts" },
        .{ .name = "lfs", .description = "" },
    };
    try testing.expectEqual(expected.len, names.len);
    for (expected, names) |want, got| {
        try testing.expectEqualStrings(want.name, got.name);
        try testing.expectEqualStrings(want.description, got.description);
    }
}

test "a word that is no prefix matches without case, then inside, then fuzzily" {
    var sh = try Shell.initBare(testing.allocator);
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
    try testing.expectEqual(MatchMode.prefix, match_mode);
}

test "abbreviated directories expand, as in zsh" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const res = try complete(&sh, arena, "cat s/inter/edi", 15);
    try testing.expectEqual(@as(usize, 1), res.items.len);
    try testing.expectEqualStrings("src/interactive/editor.zig ", res.items[0]);
    const dirs = try complete(&sh, arena, "cd s/bui", 8);
    try testing.expectEqual(@as(usize, 1), dirs.items.len);
    try testing.expectEqualStrings("src/builtins/", dirs.items[0]);
}

test "the value after = completes as a path" {
    var sh = try Shell.initBare(testing.allocator);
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
    var sh = try Shell.initBare(testing.allocator);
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
    var sh = try Shell.initBare(testing.allocator);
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
    var sh = try Shell.initBare(testing.allocator);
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
    try testing.expect(helpers_allowed);
}

test "cd offers the directories under CDPATH" {
    var sh = try Shell.initBare(testing.allocator);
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

test "subcommands are read from the command headings of help text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const docker = try parseSubcommands(arena,
        \\Usage:  docker [OPTIONS] COMMAND
        \\
        \\Common Commands:
        \\  run         Create and run a new container from an image
        \\  ps          List containers
        \\
        \\Management Commands:
        \\  buildx*     Docker Buildx
        \\  container   Manage containers
        \\
        \\Global Options:
        \\      --config string      Location of client config files
        \\  -D, --debug              Enable debug mode
        \\
    );
    const want = [_][]const u8{ "run", "ps", "buildx", "container" };
    try testing.expectEqual(want.len, docker.len);
    for (want, docker) |name, got| try testing.expectEqualStrings(name, got.name);
    try testing.expectEqualStrings("List containers", docker[1].description);

    const go = try parseSubcommands(arena, "Usage:\n\n\tgo <command> [arguments]\n\nThe commands are:\n\n\tbug         start a bug report\n\tbuild       compile packages\n\nUse \"go help\" for more.\n");
    try testing.expectEqual(@as(usize, 2), go.len);
    try testing.expectEqualStrings("build", go[1].name);

    const apt = try parseSubcommands(arena, "Most used commands:\n  list - list packages based on package names\n  search - search in package descriptions\n");
    try testing.expectEqualStrings("search", apt[1].name);
    try testing.expectEqualStrings("search in package descriptions", apt[1].description);

    const aliases = try parseSubcommands(arena, "Commands:\n  list, ls    List things\n");
    try testing.expectEqual(@as(usize, 2), aliases.len);
    try testing.expectEqualStrings("ls", aliases[1].name);
    // No heading that names commands: nothing.
    try testing.expectEqual(@as(usize, 0), (try parseSubcommands(arena, "Options:\n  build   Not a command\n")).len);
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

    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    const res = try complete(&sh, arena, "sudo -u roo", 11);
    try testing.expectEqualStrings("root ", res.items[0]);
    const owner = try complete(&sh, arena, "chown root:daemo", 16);
    try testing.expectEqualStrings("root:daemon ", owner.items[0]);
}

test "options already on the line are not offered again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = try parseLine(arena, "ls --all --block-size=1 --", 26);
    try testing.expect(optionUsed(ctx, "--all"));
    try testing.expect(optionUsed(ctx, "--block-size="));
    try testing.expect(!optionUsed(ctx, "--almost-all"));
}

/// Makes `count` empty files `f0`.. in a scratch directory and removes them.
const BigDir = struct {
    name: [64]u8 = undefined,
    path: []const u8 = "",
    count: usize = 0,
    prefix: []const u8 = "f",

    fn init(self: *BigDir, tag: []const u8, count: usize) !void {
        self.path = try std.fmt.bufPrint(&self.name, "zig-cache-live-{s}-{d}", .{ tag, sys.getpid() });
        var z: [96]u8 = undefined;
        const dir = try std.fmt.bufPrintZ(&z, "{s}", .{self.path});
        _ = linux.mkdirat(linux.AT.FDCWD, dir.ptr, 0o700);
        self.count = count;
        for (0..count) |i| {
            const f = try std.fmt.bufPrintZ(&z, "{s}/{s}{d}", .{ self.path, self.prefix, i });
            const rc = linux.openat(linux.AT.FDCWD, f.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o600);
            if (linux.errno(rc) == .SUCCESS) _ = linux.close(@intCast(rc));
        }
    }

    fn deinit(self: *BigDir) void {
        var z: [96]u8 = undefined;
        for (0..self.count) |i| {
            if (std.fmt.bufPrintZ(&z, "{s}/{s}{d}", .{ self.path, self.prefix, i })) |f| _ = fs.removeFile(f) else |_| {}
        }
        if (std.fmt.bufPrintZ(&z, "{s}", .{self.path})) |d| _ = linux.unlinkat(linux.AT.FDCWD, d.ptr, linux.AT.REMOVEDIR) else |_| {}
    }
};

test "live completion leaves a glob word alone and bounds the substring scan" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var big = BigDir{};
    try big.init("glob", 20000);
    defer big.deinit();

    var buf: [128]u8 = undefined;
    dir_listings = 0;
    listed_entries = 0;
    const globbed = try live(&sh, arena, try std.fmt.bufPrint(&buf, "cat {s}/*.unlikely", .{big.path}));
    try testing.expectEqual(@as(usize, 0), globbed.items.len);
    try testing.expectEqual(@as(usize, 0), dir_listings);
    try testing.expectEqual(@as(usize, 0), listed_entries);

    // No name starts with the word, so the substring pass runs; it stops at
    // the bound and shows nothing.
    listed_entries = 0;
    const subs = try live(&sh, arena, try std.fmt.bufPrint(&buf, "cat {s}/zzz", .{big.path}));
    try testing.expectEqual(@as(usize, 0), subs.items.len);
    try testing.expect(listed_entries <= 20000 + globhint.max_entries + 1);
    try testing.expect(listed_entries < 2 * 20000);
}

test "a live scan that hit its budget offers no inline extension" {
    var sh = try Shell.initBare(testing.allocator);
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
    var sh = try Shell.initBare(testing.allocator);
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
    path_scan_limit = 4;
    defer path_scan_limit = 4 * globhint.max_entries;

    const result = try live(&sh, arena, "pxq");
    try testing.expect(result.items.len > 0);
    try testing.expect(result.partial);
    try testing.expect(hintOf(result, "pxq") == null);
}

test "an exhausted live scan budget does not limit an explicit Tab" {
    var sh = try Shell.initBare(testing.allocator);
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

test "runHelper never runs zig build without workspace_exec" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    helpers_allowed = true;
    sh.config.workspace_exec = false;
    try testing.expect(runHelper(&sh, arena, &.{ "zig", "build", "--help" }, 1000, true) == null);
    try testing.expect(runHelper(&sh, arena, &.{ "/usr/bin/zig", "build" }, 1000, true) == null);
}

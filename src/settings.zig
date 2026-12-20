//! The interactive settings: one table that the shell's reader
//! (`Shell.applyConfig`) and `wsh config` both use.
//!
//! To add a setting: add a field to `Id`, a row to `all` (same position, the
//! compiler checks) and a `switch` arm in `Shell.applySetting`. Forgetting any
//! of the three does not compile, so `wsh config` cannot miss a setting.
//!
//! This file also owns the text side of `wsh config`: finding the effective
//! top-level `let NAME = value` line in a config file, validating a new
//! value, and rewriting the file content. It never runs the config, so a
//! value computed elsewhere (inside `if`, a function or a sourced file) is not
//! seen; `Found.literal` says when a line is not a plain literal.

const std = @import("std");
const fuzzy = @import("fuzzy.zig");

const Allocator = std.mem.Allocator;

/// What `autocomplete` means: `auto` shows the live list by confidence (see
/// `interactive/confidence.zig`), `always` whenever there are candidates,
/// `tab` never until Tab. `true` and `false` stay as spellings of `always`
/// and `tab`.
pub const AutoMode = enum {
    auto,
    always,
    tab,

    pub fn parse(text: []const u8) ?AutoMode {
        if (std.mem.eql(u8, text, "auto")) return .auto;
        if (std.mem.eql(u8, text, "always") or std.mem.eql(u8, text, "true")) return .always;
        if (std.mem.eql(u8, text, "tab") or std.mem.eql(u8, text, "false")) return .tab;
        return null;
    }
};

pub const Kind = enum { bool, string, int, choice };

/// Setting names. The tag name is the variable name in the config file.
pub const Id = enum {
    prompt,
    git_prompt,
    autosuggest,
    suggest,
    highlight,
    completion,
    autocomplete,
    autocomplete_rows,
    node_bin,
    node_switch,
    recovery_hints,
    python_venv,
    workspace_exec,
    history_limit,
    color_command,
    color_error,
    color_param,
    color_quote,
    color_operator,
    color_comment,
    color_suggestion,
    color_path,
};

pub const Setting = struct {
    id: Id,
    kind: Kind,
    /// The default as it prints (`true`, `context`, `5000`; empty for none).
    default: []const u8,
    description: []const u8,
    /// Allowed values of a `.choice`.
    choices: []const []const u8 = &.{},

    pub fn name(self: Setting) []const u8 {
        return @tagName(self.id);
    }
};

/// In `Id` order.
pub const all = [_]Setting{
    .{ .id = .prompt, .kind = .string, .default = "", .description = "Prompt text; empty uses the built-in prompt. $variables and $(...) expand." },
    .{ .id = .git_prompt, .kind = .bool, .default = "true", .description = "Show the git branch in the built-in prompt." },
    .{ .id = .autosuggest, .kind = .bool, .default = "true", .description = "Inline history suggestions while typing." },
    .{ .id = .suggest, .kind = .choice, .default = "context", .choices = &.{ "context", "recent" }, .description = "How suggestions rank: by directory and previous command, or newest match." },
    .{ .id = .highlight, .kind = .bool, .default = "true", .description = "Syntax highlighting of the command line." },
    .{ .id = .completion, .kind = .bool, .default = "true", .description = "Tab completion." },
    .{ .id = .autocomplete, .kind = .choice, .default = "auto", .choices = &.{ "auto", "always", "tab", "true", "false" }, .description = "Live completion list below the line: auto shows it only when it helps, always whenever there are candidates, tab only on Tab (true and false mean always and tab)." },
    .{ .id = .autocomplete_rows, .kind = .int, .default = "4", .description = "Most rows the live completion list takes (a positive number)." },
    .{ .id = .node_bin, .kind = .bool, .default = "true", .description = "Run commands PATH lacks from the nearest node_modules/.bin." },
    .{ .id = .node_switch, .kind = .bool, .default = "true", .description = "Follow .nvmrc and .node-version when entering a directory." },
    .{ .id = .recovery_hints, .kind = .bool, .default = "true", .description = "Print up to two dim hint lines after a command fails (not found, not executable, bad cd, busy port, not a git repository)." },
    .{ .id = .python_venv, .kind = .bool, .default = "false", .description = "Enter a project's .venv or venv on arrival and leave it on the way out." },
    .{ .id = .workspace_exec, .kind = .bool, .default = "false", .description = "Let completion run `zig build -l` to list steps, which executes the project's build.zig; off reads build.zig as text." },
    .{ .id = .history_limit, .kind = .int, .default = "5000", .description = "Most history entries kept (a positive number)." },
    .{ .id = .color_command, .kind = .string, .default = "", .description = "Editor colour of a command name that exists; empty is the built-in colour. Names, bold, dim, underline or #rrggbb." },
    .{ .id = .color_error, .kind = .string, .default = "", .description = "Editor colour of an unknown command, an unterminated quote or an unmatched bracket; empty is the built-in colour. Names, bold, dim, underline or #rrggbb." },
    .{ .id = .color_param, .kind = .string, .default = "", .description = "Editor colour of options and other arguments; empty is the built-in colour. Names, bold, dim, underline or #rrggbb." },
    .{ .id = .color_quote, .kind = .string, .default = "", .description = "Editor colour of quoted text; empty is the built-in colour. Names, bold, dim, underline or #rrggbb." },
    .{ .id = .color_operator, .kind = .string, .default = "", .description = "Editor colour of operators such as | && and redirections; empty is the built-in colour. Names, bold, dim, underline or #rrggbb." },
    .{ .id = .color_comment, .kind = .string, .default = "", .description = "Editor colour of comments; empty is the built-in colour. Names, bold, dim, underline or #rrggbb." },
    .{ .id = .color_suggestion, .kind = .string, .default = "", .description = "Editor colour of the inline history suggestion; empty is the built-in colour. Names, bold, dim, underline or #rrggbb." },
    .{ .id = .color_path, .kind = .string, .default = "", .description = "Editor colour of an argument that names an existing path; empty is the built-in colour. Names, bold, dim, underline or #rrggbb." },
};

comptime {
    for (all, 0..) |s, i| {
        if (@intFromEnum(s.id) != i) @compileError("settings.all must list every Id once, in Id order");
    }
    if (all.len != @typeInfo(Id).@"enum".fields.len) @compileError("settings.all is missing an Id");
}

pub fn lookup(name: []const u8) ?Setting {
    for (all) |s| {
        if (std.mem.eql(u8, s.name(), name)) return s;
    }
    return null;
}

/// The closest setting to a mistyped `name`, by edit distance, else by one
/// containing the other.
pub fn suggest(name: []const u8) ?[]const u8 {
    var best: ?[]const u8 = null;
    var best_distance: u8 = 255;
    for (all) |s| {
        if (fuzzy.distance(name, s.name())) |d| {
            if (d < best_distance) {
                best_distance = d;
                best = s.name();
            }
        }
    }
    if (best != null) return best;
    if (name.len < 3) return null;
    for (all) |s| {
        if (std.mem.indexOf(u8, s.name(), name) != null or std.mem.indexOf(u8, name, s.name()) != null) return s.name();
    }
    return null;
}

pub const ValueError = enum {
    not_bool,
    not_choice,
    not_positive_int,
    bad_characters,

    pub fn message(self: ValueError, setting: Setting, arena: Allocator, value: []const u8) Allocator.Error![]const u8 {
        return switch (self) {
            .not_bool => std.fmt.allocPrint(arena, "{s} must be true or false, not '{s}'", .{ setting.name(), value }),
            .not_positive_int => std.fmt.allocPrint(arena, "{s} must be a positive number, not '{s}'", .{ setting.name(), value }),
            .bad_characters => std.fmt.allocPrint(arena, "{s} cannot hold a newline or control character", .{setting.name()}),
            .not_choice => blk: {
                const joined = try std.mem.join(arena, ", ", setting.choices);
                break :blk std.fmt.allocPrint(arena, "{s} must be one of: {s} (not '{s}')", .{ setting.name(), joined, value });
            },
        };
    }
};

/// Checks `value` against the kind of `setting`.
pub fn validate(setting: Setting, value: []const u8) ?ValueError {
    switch (setting.kind) {
        .bool => {
            if (!std.mem.eql(u8, value, "true") and !std.mem.eql(u8, value, "false")) return .not_bool;
        },
        .int => {
            const n = std.fmt.parseInt(u32, value, 10) catch return .not_positive_int;
            if (n == 0) return .not_positive_int;
        },
        .choice => {
            for (setting.choices) |c| {
                if (std.mem.eql(u8, c, value)) return null;
            }
            return .not_choice;
        },
        .string => {
            for (value) |c| {
                if (c < 0x20 or c == 0x7f) return .bad_characters;
            }
        },
    }
    return null;
}

/// How a single quote is spelled inside a single-quoted value: `let` has no
/// escape for it, so the value is cut and the quote joined back as text.
const quote_join = "' + \"'\" + '";

/// The `let NAME = VALUE` line for an already validated value. Strings are
/// single-quoted so the config never runs them, whatever they hold (`$(...)`,
/// backticks, `\`). A prompt still expands its `$variables` when it is drawn,
/// not when the config is read.
pub fn formatLine(arena: Allocator, setting: Setting, value: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "let {s} = ", .{setting.name()});
    switch (setting.kind) {
        .bool, .int => try out.appendSlice(arena, value),
        .string, .choice => {
            try out.append(arena, '\'');
            for (value) |c| {
                if (c == '\'') {
                    try out.appendSlice(arena, quote_join);
                } else try out.append(arena, c);
            }
            try out.append(arena, '\'');
        },
    }
    return out.toOwnedSlice(arena);
}

pub const marker = "# set by wsh config";

/// A top-level `let NAME = VALUE` line: `let` in column 0.
const Assignment = struct { name: []const u8, rest: []const u8 };

fn parseAssignment(line: []const u8) ?Assignment {
    if (!std.mem.startsWith(u8, line, "let")) return null;
    var i: usize = 3;
    if (i >= line.len or (line[i] != ' ' and line[i] != '\t')) return null;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    const start = i;
    while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) i += 1;
    if (i == start) return null;
    const name = line[start..i];
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i >= line.len or line[i] != '=' or (i + 1 < line.len and line[i + 1] == '=')) return null;
    return .{ .name = name, .rest = std.mem.trim(u8, line[i + 1 ..], " \t\r") };
}

pub const Found = struct {
    /// The value as written after `=`.
    raw: []const u8,
    /// The value without quotes when `literal`; otherwise `raw`.
    text: []const u8,
    /// False when the line holds something computed (`$x`, `$(...)`, an
    /// expression), so the real value is only known by running the config.
    literal: bool,
    /// The quote around the value: `'`, `"`, or 0 for a bare token.
    quote: u8 = 0,
};

/// The value of the last top-level `let NAME = ...` line, as the config would
/// leave it unless something later changes it.
pub fn find(content: []const u8, name: []const u8) ?Found {
    var found: ?Found = null;
    var lines = std.mem.splitScalar(u8, content, '\n');
    while (lines.next()) |line| {
        const a = parseAssignment(line) orelse continue;
        if (!std.mem.eql(u8, a.name, name)) continue;
        found = interpret(a.rest);
    }
    return found;
}

fn interpret(rest: []const u8) Found {
    const computed: Found = .{ .raw = rest, .text = rest, .literal = false };
    if (rest.len == 0) return computed;
    const q = rest[0];
    if (q == '\'') return interpretSingle(rest) orelse computed;
    if (q == '"') {
        var i: usize = 1;
        while (i < rest.len and rest[i] != q) : (i += 1) {
            if (q == '"' and rest[i] == '\\' and i + 1 < rest.len) i += 1;
        }
        if (i >= rest.len) return computed;
        const inner = rest[1..i];
        if (!trailingIsComment(rest[i + 1 ..])) return computed;
        const raw = rest[0 .. i + 1];
        // `$x` or a backtick inside double quotes is computed, but a prompt
        // legitimately holds them: show it as written.
        if (std.mem.indexOfAny(u8, inner, "$`") != null) return .{ .raw = raw, .text = inner, .literal = false, .quote = '"' };
        return .{ .raw = raw, .text = inner, .literal = true, .quote = '"' };
    }
    var end: usize = 0;
    while (end < rest.len and rest[end] != ' ' and rest[end] != '\t' and rest[end] != '#') end += 1;
    const token = rest[0..end];
    if (!trailingIsComment(rest[end..])) return computed;
    if (std.mem.indexOfAny(u8, token, "$`()\\;|&<>{}\"'+-*/%") != null) {
        if (!isNumber(token)) return computed;
    }
    return .{ .raw = token, .text = token, .literal = true };
}

/// `'a'`, or `'a' + "'" + 'b'` as `formatLine` joins a value holding a quote.
fn interpretSingle(rest: []const u8) ?Found {
    var i: usize = 1;
    while (true) {
        while (i < rest.len and rest[i] != '\'') : (i += 1) {}
        if (i >= rest.len) return null;
        if (!std.mem.startsWith(u8, rest[i + 1 ..], quote_join[1..])) break;
        i += quote_join.len; // past the closing quote and the join, onto the next segment
    }
    if (!trailingIsComment(rest[i + 1 ..])) return null;
    return .{ .raw = rest[0 .. i + 1], .text = rest[1..i], .literal = true, .quote = '\'' };
}

fn isNumber(token: []const u8) bool {
    _ = std.fmt.parseInt(i64, token, 10) catch return false;
    return true;
}

fn trailingIsComment(tail: []const u8) bool {
    const t = std.mem.trim(u8, tail, " \t\r");
    return t.len == 0 or t[0] == '#';
}

/// The value of a literal `found`. Single quotes hold text as written, with
/// `formatLine`'s quote join turned back into `'`; double quotes also
/// unescape `\"` and `\\`, which older configs used.
pub fn unescape(arena: Allocator, found: Found) Allocator.Error![]u8 {
    const text = found.text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (found.quote == '\'') {
            if (std.mem.startsWith(u8, text[i..], quote_join)) {
                try out.append(arena, '\'');
                i += quote_join.len - 1;
                continue;
            }
        } else if (found.quote == '"' and text[i] == '\\' and i + 1 < text.len and (text[i + 1] == '"' or text[i + 1] == '\\')) i += 1;
        try out.append(arena, text[i]);
    }
    return out.toOwnedSlice(arena);
}

/// Joins `lines`, each ending in a newline.
fn join(arena: Allocator, lines: []const []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    for (lines) |l| {
        try out.appendSlice(arena, l);
        try out.append(arena, '\n');
    }
    return out.toOwnedSlice(arena);
}

fn splitLines(arena: Allocator, content: []const u8) Allocator.Error!std.ArrayList([]const u8) {
    var list: std.ArrayList([]const u8) = .empty;
    if (content.len == 0) return list;
    const body = if (content[content.len - 1] == '\n') content[0 .. content.len - 1] else content;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| try list.append(arena, l);
    return list;
}

/// `content` with `new_line` replacing the last top-level assignment of
/// `name`. Without one it goes after the `# set by wsh config` block, which
/// is created at the end of the file when missing.
pub fn set(arena: Allocator, content: []const u8, name: []const u8, new_line: []const u8) Allocator.Error![]u8 {
    var lines = try splitLines(arena, content);
    var last: ?usize = null;
    for (lines.items, 0..) |l, i| {
        if (parseAssignment(l)) |a| {
            if (std.mem.eql(u8, a.name, name)) last = i;
        }
    }
    if (last) |i| {
        lines.items[i] = new_line;
        return join(arena, lines.items);
    }
    for (lines.items, 0..) |l, i| {
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, l, " \t\r"), marker)) continue;
        var at = i + 1;
        while (at < lines.items.len and parseAssignment(lines.items[at]) != null) at += 1;
        try lines.insert(arena, at, new_line);
        return join(arena, lines.items);
    }
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len != 0) try lines.append(arena, "");
    try lines.append(arena, marker);
    try lines.append(arena, new_line);
    return join(arena, lines.items);
}

/// `content` without every top-level assignment of `name`; null when there
/// is none.
pub fn unset(arena: Allocator, content: []const u8, name: []const u8) Allocator.Error!?[]u8 {
    const lines = try splitLines(arena, content);
    var kept: std.ArrayList([]const u8) = .empty;
    var removed = false;
    for (lines.items) |l| {
        if (parseAssignment(l)) |a| {
            if (std.mem.eql(u8, a.name, name)) {
                removed = true;
                continue;
            }
        }
        try kept.append(arena, l);
    }
    if (!removed) return null;
    // A marker left with nothing under it goes too.
    var i: usize = 0;
    while (i < kept.items.len) {
        const is_marker = std.mem.eql(u8, std.mem.trimEnd(u8, kept.items[i], " \t\r"), marker);
        if (is_marker and (i + 1 >= kept.items.len or parseAssignment(kept.items[i + 1]) == null)) {
            _ = kept.orderedRemove(i);
        } else i += 1;
    }
    return try join(arena, kept.items);
}

const testing = std.testing;

fn testArena() std.heap.ArenaAllocator {
    return std.heap.ArenaAllocator.init(testing.allocator);
}

test "every setting has a distinct name and a valid default" {
    for (all, 0..) |s, i| {
        try testing.expect(s.description.len > 0);
        try testing.expect(lookup(s.name()) != null);
        for (all[i + 1 ..]) |other| try testing.expect(!std.mem.eql(u8, s.name(), other.name()));
        if (s.kind != .string) try testing.expect(validate(s, s.default) == null);
    }
}

test "validate checks the kind" {
    try testing.expect(validate(lookup("highlight").?, "true") == null);
    try testing.expectEqual(ValueError.not_bool, validate(lookup("highlight").?, "yes").?);
    try testing.expect(validate(lookup("suggest").?, "recent") == null);
    try testing.expectEqual(ValueError.not_choice, validate(lookup("suggest").?, "newest").?);
    try testing.expect(validate(lookup("history_limit").?, "200") == null);
    try testing.expectEqual(ValueError.not_positive_int, validate(lookup("history_limit").?, "0").?);
    try testing.expectEqual(ValueError.not_positive_int, validate(lookup("history_limit").?, "-3").?);
    try testing.expectEqual(ValueError.bad_characters, validate(lookup("prompt").?, "a\nb").?);
}

test "suggest finds a mistyped name" {
    try testing.expectEqualStrings("git_prompt", suggest("git_promt").?);
    try testing.expectEqualStrings("autosuggest", suggest("autosugest").?);
    try testing.expectEqualStrings("history_limit", suggest("history").?);
    try testing.expect(suggest("zzzzzzzz") == null);
}

test "formatLine quotes strings only" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("let git_prompt = false", try formatLine(a, lookup("git_prompt").?, "false"));
    try testing.expectEqualStrings("let suggest = 'recent'", try formatLine(a, lookup("suggest").?, "recent"));
    try testing.expectEqualStrings("let prompt = 'a \"b\" $(x) $USER \\'", try formatLine(a, lookup("prompt").?, "a \"b\" $(x) $USER \\"));
    try testing.expectEqualStrings("let prompt = 'it' + \"'\" + 's' + \"'\" + ''", try formatLine(a, lookup("prompt").?, "it's'"));
}

test "a formatted value reads back whole" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const value = "it's $(x) `y` \\ \"q\"''";
    const line = try formatLine(a, lookup("prompt").?, value);
    const found = find(line, "prompt").?;
    try testing.expect(found.literal);
    try testing.expectEqualStrings(value, try unescape(a, found));
}

test "find reads the last top-level let" {
    const text =
        \\# let autosuggest = false
        \\let autosuggest = true
        \\  let highlight = false
        \\let autosuggest = false  # off
        \\let prompt = "$USER > "
        \\let suggest = "recent"
        \\let history_limit = 100
        \\let node_bin = $x
        \\let completion = (1 + 2)
        \\
    ;
    try testing.expectEqualStrings("false", find(text, "autosuggest").?.text);
    try testing.expect(find(text, "autosuggest").?.literal);
    try testing.expect(find(text, "highlight") == null);
    try testing.expect(!find(text, "prompt").?.literal);
    try testing.expectEqualStrings("$USER > ", find(text, "prompt").?.text);
    try testing.expectEqualStrings("recent", find(text, "suggest").?.text);
    try testing.expect(find(text, "history_limit").?.literal);
    try testing.expect(!find(text, "node_bin").?.literal);
    try testing.expect(!find(text, "completion").?.literal);
}

test "set replaces in place" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const out = try set(a, "env A = 1\nlet git_prompt = true\nalias x = y\n", "git_prompt", "let git_prompt = false");
    try testing.expectEqualStrings("env A = 1\nlet git_prompt = false\nalias x = y\n", out);
}

test "set appends under the marker and reuses it" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const first = try set(a, "alias x = y", "highlight", "let highlight = false");
    try testing.expectEqualStrings("alias x = y\n\n# set by wsh config\nlet highlight = false\n", first);
    const second = try set(a, first, "completion", "let completion = false");
    try testing.expectEqualStrings("alias x = y\n\n# set by wsh config\nlet highlight = false\nlet completion = false\n", second);
    const fresh = try set(a, "", "highlight", "let highlight = false");
    try testing.expectEqualStrings("# set by wsh config\nlet highlight = false\n", fresh);
}

test "unset removes every assignment and an empty marker" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const out = (try unset(a, "let a = 1\nlet highlight = true\nalias x = y\nlet highlight = false\n", "highlight")).?;
    try testing.expectEqualStrings("let a = 1\nalias x = y\n", out);
    try testing.expect((try unset(a, "alias x = y\n", "highlight")) == null);
    const marked = (try unset(a, "alias x = y\n\n# set by wsh config\nlet highlight = false\n", "highlight")).?;
    try testing.expectEqualStrings("alias x = y\n\n", marked);
}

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
const lexer = @import("lexer.zig");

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

/// The largest config the shell runs and `wsh config` edits. `set` refuses
/// to write more than this, so what it writes can always be read back.
pub const max_config_bytes: usize = 16 << 20;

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

/// Which lines of a config file are statements at the top level, found with
/// the real lexer so quotes, heredocs and nesting are read as the shell reads
/// them rather than guessed from the column.
const Scan = struct {
    /// The line starts a statement (its first token follows a newline) with
    /// no `{`, `(`, `if`/`for`/`while`/`case` open around it.
    stmt: []bool,
    /// The line begins outside every string, heredoc body and open nesting,
    /// so a comment there is a real top-level comment.
    plain: []bool,
    /// The line is inside a multi-line token or a heredoc body: text, not code.
    interior: []bool,
};

fn isOpener(word: []const u8) bool {
    const openers = [_][]const u8{ "if", "while", "until", "for", "select", "case" };
    for (openers) |o| if (std.mem.eql(u8, word, o)) return true;
    return false;
}

fn isCloser(word: []const u8) bool {
    return std.mem.eql(u8, word, "fi") or std.mem.eql(u8, word, "done") or std.mem.eql(u8, word, "esac");
}

/// Words after which another command starts, so `then if x` still counts.
fn keepsCommandPosition(word: []const u8) bool {
    const words = [_][]const u8{ "then", "do", "else", "elif", "if", "while", "until", "!", "time" };
    for (words) |w| if (std.mem.eql(u8, word, w)) return true;
    return false;
}

fn lineOf(src: []const u8, from_pos: usize, from_line: usize, pos: usize) usize {
    return from_line + std.mem.count(u8, src[from_pos..pos], "\n");
}

fn scanLines(arena: Allocator, content: []const u8) Allocator.Error!Scan {
    const n_lines = std.mem.count(u8, content, "\n") + 1;
    const stmt = try arena.alloc(bool, n_lines);
    const plain = try arena.alloc(bool, n_lines);
    const interior = try arena.alloc(bool, n_lines);
    @memset(stmt, false);
    @memset(plain, false);
    @memset(interior, false);
    const nest_at = try arena.alloc(i32, n_lines);
    var filled: usize = 0; // lines below this have a nest value
    var lx = lexer.Lexer.init(content);
    var kw: i32 = 0;
    var run_nest: i32 = 0; // the nesting after the previous token
    var prev_newline = true; // the previous token ended a line
    var cmd_pos = true;
    var cur_pos: usize = 0;
    var cur_line: usize = 0;
    var pending: std.ArrayList([]const u8) = .empty;
    var pending_strip: std.ArrayList(bool) = .empty;
    var want_delim: ?bool = null; // strip flag while the next word is a heredoc delimiter
    while (true) {
        const t = lx.next();
        if (t.tag == .eof or t.tag == .invalid) break;
        const first_line = lineOf(content, cur_pos, cur_line, t.start);
        cur_pos = t.start;
        cur_line = first_line;
        const before = run_nest;
        // The nest at the start of every line up to this token's first line.
        while (filled <= first_line and filled < n_lines) : (filled += 1) nest_at[filled] = before;
        if (prev_newline and t.tag != .newline) stmt[first_line] = before == 0;
        const end_line = lineOf(content, cur_pos, cur_line, lx.pos);
        var l = first_line + 1;
        while (t.tag != .newline and l <= end_line and l < n_lines) : (l += 1) {
            interior[l] = true;
            nest_at[l] = before;
            filled = @max(filled, l + 1);
        }
        if (want_delim) |strip| {
            want_delim = null;
            var d = t.text;
            if (d.len >= 2 and (d[0] == '\'' or d[0] == '"') and d[d.len - 1] == d[0]) d = d[1 .. d.len - 1];
            try pending.append(arena, d);
            try pending_strip.append(arena, strip);
        }
        switch (t.tag) {
            .here_doc => want_delim = false,
            .here_doc_strip => want_delim = true,
            .newline => {
                // Heredoc bodies follow the line that named them.
                var line = end_line;
                var pos = lx.pos;
                for (pending.items, pending_strip.items) |delim, strip| {
                    while (pos < content.len) {
                        const eol = std.mem.indexOfScalarPos(u8, content, pos, '\n') orelse content.len;
                        var text = content[pos..eol];
                        if (strip) text = std.mem.trimStart(u8, text, "\t");
                        if (line < n_lines) {
                            interior[line] = true;
                            nest_at[line] = before;
                            filled = @max(filled, line + 1);
                        }
                        line += 1;
                        pos = @min(eol + 1, content.len);
                        if (std.mem.eql(u8, text, delim) or eol >= content.len) break;
                    }
                }
                if (pending.items.len > 0) {
                    lx.pos = pos;
                    lx.line = line + 1;
                    cur_pos = pos;
                    cur_line = line;
                    pending.clearRetainingCapacity();
                    pending_strip.clearRetainingCapacity();
                }
            },
            else => {},
        }
        if (t.tag == .word) {
            if (cmd_pos) {
                if (isOpener(t.text)) kw += 1 else if (isCloser(t.text)) kw = @max(0, kw - 1);
            }
            cmd_pos = cmd_pos and keepsCommandPosition(t.text);
        } else cmd_pos = switch (t.tag) {
            .newline, .semi, .dsemi, .semi_amp, .dsemi_amp, .amp, .ampamp, .pipepipe, .pipe, .pipe_amp, .lbrace, .lparen => true,
            else => false,
        };
        prev_newline = t.tag == .newline;
        run_nest = @as(i32, lx.depth) + @as(i32, lx.group_depth) + kw;
    }
    while (filled < n_lines) : (filled += 1) nest_at[filled] = run_nest;
    for (0..n_lines) |i| plain[i] = !interior[i] and nest_at[i] == 0;
    return .{ .stmt = stmt, .plain = plain, .interior = interior };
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
/// leave it unless something later changes it. Lines inside strings, heredocs,
/// functions and blocks are not top-level.
pub fn find(arena: Allocator, content: []const u8, name: []const u8) Allocator.Error!?Found {
    const scan = try scanLines(arena, content);
    var found: ?Found = null;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var i: usize = 0;
    while (lines.next()) |line| : (i += 1) {
        if (!scan.stmt[i]) continue;
        const a = parseAssignment(line) orelse continue;
        if (!std.mem.eql(u8, a.name, name)) continue;
        found = interpret(a.rest);
    }
    return found;
}

/// The line is, by itself, one `let NAME = <single literal>` statement at the
/// top level, with at most a trailing comment: the only shape `set` and
/// `unset` edit, because rewriting the line then changes nothing else.
fn editable(scan: Scan, i: usize, a: Assignment) bool {
    return scan.stmt[i] and interpret(a.rest).literal;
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
/// `name` when that line is nothing but the assignment. Otherwise (a line
/// shared with other statements, or nested) the line stays as it is and
/// `new_line` goes after the `# set by wsh config` block, which is created at
/// the end of the file when missing: the last assignment wins at load.
pub fn set(arena: Allocator, content: []const u8, name: []const u8, new_line: []const u8) Allocator.Error![]u8 {
    var lines = try splitLines(arena, content);
    const scan = try scanLines(arena, content);
    var last_top: ?usize = null;
    var last_ok = false;
    for (lines.items, 0..) |l, i| {
        if (!scan.stmt[i]) continue;
        const a = parseAssignment(l) orelse continue;
        if (!std.mem.eql(u8, a.name, name)) continue;
        last_top = i;
        last_ok = editable(scan, i, a);
    }
    if (last_top) |i| if (last_ok) {
        lines.items[i] = new_line;
        return join(arena, lines.items);
    };
    for (lines.items, 0..) |l, i| {
        if (!scan.plain[i] or !std.mem.eql(u8, std.mem.trimEnd(u8, l, " \t\r"), marker)) continue;
        var at = i + 1;
        while (at < lines.items.len and scan.stmt[at] and parseAssignment(lines.items[at]) != null) at += 1;
        try lines.insert(arena, at, new_line);
        return join(arena, lines.items);
    }
    if (lines.items.len > 0 and lines.items[lines.items.len - 1].len != 0) try lines.append(arena, "");
    try lines.append(arena, marker);
    try lines.append(arena, new_line);
    return join(arena, lines.items);
}

pub const Unset = union(enum) {
    /// The new content, without the assignments of the name.
    removed: []u8,
    /// There is none.
    absent,
    /// A statement that is more than the assignment (a shared line, or one
    /// nested in a block or function) sets it; the 1-based line.
    blocked: usize,
};

/// `content` without every line that is only a top-level assignment of
/// `name`. Nothing else changes, so when the name is also set by a line that
/// is not only that assignment, nothing is removed and `blocked` names it.
pub fn unset(arena: Allocator, content: []const u8, name: []const u8) Allocator.Error!Unset {
    const lines = try splitLines(arena, content);
    const scan = try scanLines(arena, content);
    const drop = try arena.alloc(bool, lines.items.len);
    @memset(drop, false);
    var any = false;
    for (lines.items, 0..) |l, i| {
        if (scan.interior[i]) continue;
        const a = parseAssignment(l) orelse continue;
        if (!std.mem.eql(u8, a.name, name)) continue;
        if (!editable(scan, i, a)) return .{ .blocked = i + 1 };
        drop[i] = true;
        any = true;
    }
    if (!any) return .absent;
    // A marker left with nothing under it goes too, when this removed what
    // sat under it.
    for (lines.items, 0..) |l, i| {
        if (!scan.plain[i] or !std.mem.eql(u8, std.mem.trimEnd(u8, l, " \t\r"), marker)) continue;
        var j = i + 1;
        var removed_under = false;
        while (j < lines.items.len and drop[j]) : (j += 1) removed_under = true;
        const still = j < lines.items.len and scan.stmt[j] and parseAssignment(lines.items[j]) != null;
        if (removed_under and !still) drop[i] = true;
    }
    var kept: std.ArrayList([]const u8) = .empty;
    for (lines.items, 0..) |l, i| if (!drop[i]) try kept.append(arena, l);
    return .{ .removed = try join(arena, kept.items) };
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
    const found = (try find(a, line, "prompt")).?;
    try testing.expect(found.literal);
    try testing.expectEqualStrings(value, try unescape(a, found));
}

test "find reads the last top-level let" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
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
    try testing.expectEqualStrings("false", (try find(a, text, "autosuggest")).?.text);
    try testing.expect((try find(a, text, "autosuggest")).?.literal);
    try testing.expect((try find(a, text, "highlight")) == null);
    try testing.expect(!(try find(a, text, "prompt")).?.literal);
    try testing.expectEqualStrings("$USER > ", (try find(a, text, "prompt")).?.text);
    try testing.expectEqualStrings("recent", (try find(a, text, "suggest")).?.text);
    try testing.expect((try find(a, text, "history_limit")).?.literal);
    try testing.expect(!(try find(a, text, "node_bin")).?.literal);
    try testing.expect(!(try find(a, text, "completion")).?.literal);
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
    const out = (try unset(a, "let a = 1\nlet highlight = true\nalias x = y\nlet highlight = false\n", "highlight")).removed;
    try testing.expectEqualStrings("let a = 1\nalias x = y\n", out);
    try testing.expect((try unset(a, "alias x = y\n", "highlight")) == .absent);
    const marked = (try unset(a, "alias x = y\n\n# set by wsh config\nlet highlight = false\n", "highlight")).removed;
    try testing.expectEqualStrings("alias x = y\n\n", marked);
}

test "a shared line is never edited" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const text = "let highlight = true; let history_limit = 100\n";
    try testing.expectEqualStrings(text ++ "\n# set by wsh config\nlet highlight = false\n", try set(a, text, "highlight", "let highlight = false"));
    try testing.expectEqual(@as(usize, 1), (try unset(a, text, "highlight")).blocked);
}

test "a let inside a string, heredoc or block is not top level" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const str = "let note = 'a\nlet highlight = true\nb'\n";
    try testing.expect((try find(a, str, "highlight")) == null);
    try testing.expect((try unset(a, str, "highlight")) == .absent);
    const here = "cat <<EOF\nlet highlight = true\nEOF\nalias x = y\n";
    try testing.expect((try find(a, here, "highlight")) == null);
    try testing.expect((try unset(a, here, "highlight")) == .absent);
    const body = "fn f() {\nlet highlight = true\n}\n";
    try testing.expect((try find(a, body, "highlight")) == null);
    try testing.expectEqual(@as(usize, 2), (try unset(a, body, "highlight")).blocked);
    try testing.expectEqualStrings(body ++ "\n# set by wsh config\nlet highlight = false\n", try set(a, body, "highlight", "let highlight = false"));
    const loop = "for i in 1 2; do\nlet highlight = true\ndone\nlet highlight = false\n";
    try testing.expectEqualStrings("false", (try find(a, loop, "highlight")).?.text);
}

test "a marker inside a heredoc is not the marker" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const text = "cat <<EOF\n# set by wsh config\nEOF\n";
    const out = try set(a, text, "highlight", "let highlight = false");
    try testing.expectEqualStrings(text ++ "\n# set by wsh config\nlet highlight = false\n", out);
}

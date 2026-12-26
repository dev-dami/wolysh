//! The interactive settings: one table that the shell's reader
//! (`Shell.applyConfig`) and `wsh config` both use.
//!
//! To add a setting: add a field to `Id`, a row to `all` (same position, the
//! compiler checks) and a `switch` arm in `Shell.applySetting`. Forgetting any
//! of the three does not compile, so `wsh config` cannot miss a setting.
//!
//! This file also owns the text side of `wsh config`: the settings file it
//! writes (`settings.wsh`, regenerated whole on every change) and a
//! read-only scan of the user's own config for `get` and `list`. Nothing here
//! edits the user's config.

const std = @import("std");
const fuzzy = @import("../base/fuzzy.zig");
const sort = @import("../base/sort.zig");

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

/// The largest config, or settings file, the shell runs and `wsh config`
/// reads. `set` refuses to write a settings file larger than this, so what
/// it writes can always be read back.
pub const max_config_bytes: usize = 16 << 20;

// --- the settings file -------------------------------------------------------
//
// `wsh config set` and `unset` write only `settings.wsh`, a file they own
// next to the user's config: a header and one `let NAME = '<value>'` line per
// setting, sorted by name. Every write regenerates the whole file from its
// parsed values, and a line `wsh config` would not have written makes the
// file unreadable rather than being repaired. The user's hand-written config
// is never edited.

/// The settings file's name, next to the config (`~/.config/wsh/`).
pub const settings_file = "settings.wsh";

pub const settings_header = "# generated by wsh config; edit with wsh config\n";

/// How a single quote is spelled inside a single-quoted value: `let` has no
/// escape for it, so the value is cut and the quote joined back as text.
const quote_join = "' + \"'\" + '";

/// The `let NAME = 'VALUE'` line for an already validated value, without the
/// newline. Single quotes keep `$(...)`, backticks, `#` and `\` as text.
pub fn formatLine(arena: Allocator, setting: Setting, value: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "let {s} = '", .{setting.name()});
    for (value) |c| {
        if (c == '\'') try out.appendSlice(arena, quote_join) else try out.append(arena, c);
    }
    try out.append(arena, '\'');
    return out.toOwnedSlice(arena);
}

/// A value per setting, in `Id` order; null when the file does not set it.
pub const Values = [all.len]?[]const u8;

pub const Parsed = union(enum) {
    ok: struct {
        values: Values,
        /// Well-formed `let NAME = '...'` lines for names this wsh does not
        /// know (written by a newer wsh): skipped on load, kept on rewrite.
        unknown: []const Unknown,
        /// Well-formed lines for known names whose value fails `validate`:
        /// skipped on load with a warning.
        invalid: []const Unknown = &.{},
    },
    /// The 1-based line that is not one `wsh config` writes.
    bad_line: usize,
};

pub const Unknown = struct { name: []const u8, line: []const u8 };

/// Reads a settings file: blank lines, `#` comments and `let NAME = '...'`
/// lines, nothing else. A well-formed line for an unknown name is returned
/// in `unknown` rather than rejected.
pub fn parseSettings(arena: Allocator, content: []const u8) Allocator.Error!Parsed {
    var values: Values = @splat(null);
    var unknown: std.ArrayList(Unknown) = .empty;
    var invalid: std.ArrayList(Unknown) = .empty;
    var lines = std.mem.splitScalar(u8, content, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        n += 1;
        if (line.len == 0 or line[0] == '#') continue;
        const a = parseAssignment(line) orelse return .{ .bad_line = n };
        if (a.rest.len == 0 or a.rest[0] != '\'') return .{ .bad_line = n };
        const found = interpretSingle(a.rest) orelse return .{ .bad_line = n };
        if (found.raw.len != a.rest.len) return .{ .bad_line = n };
        const s = lookup(a.name) orelse {
            try unknown.append(arena, .{ .name = a.name, .line = std.mem.trimEnd(u8, line, "\r") });
            continue;
        };
        const value = try unescape(arena, found);
        // A hand-edited value that `wsh config set` would refuse is skipped.
        if (validate(s, value) != null) {
            try invalid.append(arena, .{ .name = a.name, .line = std.mem.trimEnd(u8, line, "\r") });
            continue;
        }
        values[@intFromEnum(s.id)] = value;
    }
    return .{ .ok = .{
        .values = values,
        .unknown = try unknown.toOwnedSlice(arena),
        .invalid = try invalid.toOwnedSlice(arena),
    } };
}

/// The whole settings file for `values`, sorted by name; entries for names
/// this wsh does not know sort among the known ones.
pub fn renderSettings(arena: Allocator, values: Values, unknown: []const Unknown) Allocator.Error![]u8 {
    const Entry = struct {
        name: []const u8,
        line: []const u8,
        fn less(a: @This(), b: @This()) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    };
    var entries: std.ArrayList(Entry) = .empty;
    for (all, values) |s, v| {
        const text = v orelse continue;
        try entries.append(arena, .{ .name = s.name(), .line = try formatLine(arena, s, text) });
    }
    for (unknown) |u| try entries.append(arena, .{ .name = u.name, .line = u.line });
    sort.stable(Entry, arena, entries.items, Entry.less);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, settings_header);
    for (entries.items) |e| {
        try out.appendSlice(arena, e.line);
        try out.append(arena, '\n');
    }
    return out.toOwnedSlice(arena);
}

// --- the read-only scan of the user's config ---------------------------------
//
// `get` and `list` also say what the user's own config sets, without running
// it. This is a best-effort, read-only look at top-level `let NAME = value`
// lines: it never feeds a write. It is conservative: a line inside a string,
// heredoc, block or continuation is not top level, and when unsure it
// reports nothing (the default) rather than a wrong line.

/// A top-level `let NAME = VALUE` line: `let` in column 0.
const Assignment = struct { name: []const u8, rest: []const u8 };

fn parseAssignment(line: []const u8) ?Assignment {
    if (!std.mem.startsWith(u8, line, "let")) return null;
    var i: usize = 3;
    if (i >= line.len or (line[i] != ' ' and line[i] != '\t')) return null;
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    const start = i;
    // An identifier: [A-Za-z_][A-Za-z0-9_]*.
    if (i >= line.len or !(std.ascii.isAlphabetic(line[i]) or line[i] == '_')) return null;
    while (i < line.len and (std.ascii.isAlphanumeric(line[i]) or line[i] == '_')) i += 1;
    const name = line[start..i];
    while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
    if (i >= line.len or line[i] != '=' or (i + 1 < line.len and line[i + 1] == '=')) return null;
    return .{ .name = name, .rest = std.mem.trim(u8, line[i + 1 ..], " \t\r") };
}

pub const Found = struct {
    /// The 1-based line of the assignment.
    line: usize = 0,
    /// The value as written after `=`.
    raw: []const u8,
    /// The value without quotes when `literal`; otherwise `raw`.
    text: []const u8,
    /// False when the line holds anything but one plain literal (`$x`,
    /// `$(...)`, a name, an expression, another statement), so the real value
    /// is only known by running the config.
    literal: bool,
    /// The quote around the value: `'`, `"`, or 0 for a bare token.
    quote: u8 = 0,
};

/// The last top-level assignment of every setting in a config, in `Id` order.
pub const Hits = [all.len]?Found;

/// Most heredocs one line may open before the scan gives up on the rest.
const max_heredocs = 8;

/// One pass over `content`, allocating nothing, so a large config costs no
/// more than its own bytes.
pub fn scanConfig(content: []const u8) Hits {
    var hits: Hits = @splat(null);
    var st: LineState = .{};
    var lines = std.mem.splitScalar(u8, content, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        n += 1;
        if (st.here_head < st.here_len) {
            // A heredoc body line: text until its delimiter.
            const h = st.here[st.here_head];
            const text = if (h.strip) std.mem.trimStart(u8, line, "\t") else line;
            if (delimiterMatches(&h, std.mem.trimEnd(u8, text, "\r"))) st.here_head += 1;
            if (st.here_head == st.here_len) {
                st.here_head = 0;
                st.here_len = 0;
            }
            continue;
        }
        if (st.quote == 0 and st.depth == 0 and st.kw == 0 and !st.continued) {
            if (parseAssignment(line)) |a| if (lookup(a.name)) |s| {
                var found = interpret(a.rest);
                found.line = n;
                hits[@intFromEnum(s.id)] = found;
            };
        }
        if (!st.lex(line)) break;
    }
    return hits;
}

/// A heredoc delimiter after quote removal, in a small fixed buffer.
/// `too_long` delimiters match nothing: the rest of the file is body.
const Heredoc = struct {
    buf: [max_delimiter]u8 = undefined,
    len: usize = 0,
    too_long: bool = false,
    strip: bool = false,
};

const max_delimiter = 256;

/// What carries from one line to the next.
const LineState = struct {
    quote: u8 = 0,
    depth: i32 = 0,
    kw: i32 = 0,
    continued: bool = false,
    here: [max_heredocs]Heredoc = undefined,
    here_len: usize = 0,
    here_head: usize = 0,

    /// Reads one line's quotes, brackets, keywords and heredocs. False when
    /// the line opens more heredocs than fit, so the rest cannot be placed.
    fn lex(self: *LineState, line: []const u8) bool {
        var cmd = self.quote == 0 and !self.continued;
        var in_word = self.quote != 0 or self.continued;
        self.continued = false;
        var i: usize = 0;
        while (i < line.len) {
            const c = line[i];
            if (self.quote != 0) {
                i = self.lexQuoted(line, i) orelse return false;
                continue;
            }
            switch (c) {
                ' ', '\t', '\r' => {
                    in_word = false;
                    i += 1;
                },
                '\\' => {
                    if (i + 1 == line.len) self.continued = true;
                    in_word = true;
                    cmd = false;
                    i += 2;
                },
                '\'', '"' => {
                    self.quote = c;
                    in_word = true;
                    cmd = false;
                    i += 1;
                },
                '#' => {
                    if (!in_word) return true; // a comment to the end of the line
                    i += 1;
                },
                '{', '(' => {
                    self.depth += 1;
                    cmd = true;
                    in_word = false;
                    i += 1;
                },
                '}', ')' => {
                    self.depth = @max(0, self.depth - 1);
                    in_word = false;
                    i += 1;
                },
                ';', '&', '|' => {
                    cmd = true;
                    in_word = false;
                    i += 1;
                },
                '<' => {
                    in_word = false;
                    i = self.lexLess(line, i) orelse return false;
                },
                '>' => {
                    in_word = false;
                    i += 1;
                },
                else => {
                    i = self.lexWord(line, i, &cmd, in_word);
                    in_word = true;
                },
            }
        }
        return true;
    }

    /// Continues inside a quote that is open at `line[i]`; returns the index
    /// to go on from, or null when an expansion cannot be placed.
    fn lexQuoted(self: *LineState, line: []const u8, i: usize) ?usize {
        const c = line[i];
        if (self.quote == '\'') {
            if (c == '\'') self.quote = 0;
            return i + 1;
        }
        if (c == '\\') {
            if (i + 1 == line.len) self.continued = true;
            return i + 2;
        }
        if (c == '$' and i + 1 < line.len and (line[i + 1] == '(' or line[i + 1] == '{')) {
            // The text inside has its own quoting. One that does not
            // close on this line cannot be placed, so give up.
            return skipExpansion(line, i);
        }
        if (c == '"') self.quote = 0;
        return i + 1;
    }

    /// Reads a `<` at `line[i]`: a here-string, a heredoc (whose delimiter is
    /// recorded) or a plain redirect. Null when too many heredocs are open.
    fn lexLess(self: *LineState, line: []const u8, start_at: usize) ?usize {
        var i = start_at;
        if (std.mem.startsWith(u8, line[i..], "<<<")) return i + 3;
        if (!std.mem.startsWith(u8, line[i..], "<<")) return i + 1;
        i += 2;
        const strip = i < line.len and line[i] == '-';
        if (strip) i += 1;
        while (i < line.len and (line[i] == ' ' or line[i] == '\t')) i += 1;
        const start = i;
        while (i < line.len and !isWordEnd(line[i])) i += 1;
        if (i > start) {
            if (self.here_len == max_heredocs) return null;
            self.here[self.here_len] = normaliseDelimiter(line[start..i], strip);
            self.here_len += 1;
        }
        return i;
    }

    /// Reads one word at `line[start]`, updating whether the next word is in
    /// command position and counting the Bash block keywords it is.
    fn lexWord(self: *LineState, line: []const u8, start: usize, cmd: *bool, in_word: bool) usize {
        var i = start;
        // A quote or backslash inside a word starts a string or an
        // escape: stop so the loop in `lex` tracks it.
        while (i < line.len and !isWordEnd(line[i]) and line[i] != '\'' and line[i] != '"' and line[i] != '\\') i += 1;
        const word = line[start..i];
        if (i < line.len and !isWordEnd(line[i])) {
            cmd.* = false;
        } else if (cmd.* and !in_word) {
            // `then`/`do`/`case` open a Bash block and
            // `fi`/`done`/`esac` close it; `elif` closes the
            // branch its `then` reopens. Brace blocks (`if x {`)
            // count as brackets instead.
            if (isAny(word, &.{ "then", "do", "case" })) self.kw += 1;
            if (isAny(word, &.{ "fi", "done", "esac", "elif" })) self.kw = @max(0, self.kw - 1);
            cmd.* = isAny(word, &.{ "then", "do", "else", "elif", "if", "while", "until", "!", "time" });
        } else cmd.* = false;
        return i;
    }
};

/// The index after the `$(...)` or `${...}` that starts at `line[start]`, whose
/// own quotes pair up apart from the string around it, or null when it does
/// not close on this line.
fn skipExpansion(line: []const u8, start: usize) ?usize {
    const open = line[start + 1];
    const close: u8 = if (open == '(') ')' else '}';
    var depth: usize = 1;
    var i = start + 2;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c == '\\') {
            i += 1;
        } else if (c == '\'') {
            i = (std.mem.indexOfScalarPos(u8, line, i + 1, '\'') orelse return null);
        } else if (c == '"') {
            i += 1;
            while (i < line.len and line[i] != '"') : (i += 1) {
                if (line[i] == '\\') i += 1;
            }
            if (i >= line.len) return null;
        } else if (c == open) {
            depth += 1;
        } else if (c == close) {
            depth -= 1;
            if (depth == 0) return i + 1;
        }
    }
    return null;
}

fn isWordEnd(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\r', ';', '&', '|', '(', ')', '{', '}', '<', '>' => true,
        else => false,
    };
}

fn isAny(word: []const u8, set: []const []const u8) bool {
    for (set) |w| if (std.mem.eql(u8, word, w)) return true;
    return false;
}

/// The delimiter word with the quote removal the parser applies (`'EOF'`,
/// `"EOF"`, `\\EOF`), done once rather than on every body line.
fn normaliseDelimiter(word: []const u8, strip: bool) Heredoc {
    var h: Heredoc = .{ .strip = strip };
    var i: usize = 0;
    while (i < word.len) : (i += 1) {
        var c = word[i];
        if (c == '\'' or c == '"') continue;
        if (c == '\\') {
            i += 1;
            if (i >= word.len) break;
            c = word[i];
        }
        if (h.len == max_delimiter) {
            h.too_long = true;
            break;
        }
        h.buf[h.len] = c;
        h.len += 1;
    }
    return h;
}

/// Counts the bytes compared, so a test can check the work is bounded.
var delimiter_compares: usize = 0;

/// Whether a heredoc body line ends the heredoc.
fn delimiterMatches(h: *const Heredoc, text: []const u8) bool {
    if (h.too_long) return false;
    if (@import("builtin").is_test) delimiter_compares += @min(h.len, text.len) + 1;
    return std.mem.eql(u8, h.buf[0..h.len], text);
}

fn interpret(rest: []const u8) Found {
    const computed: Found = .{ .raw = rest, .text = rest, .literal = false };
    if (rest.len == 0) return computed;
    if (rest[0] == '\'') return interpretSingle(rest) orelse computed;
    if (rest[0] == '"') {
        var i: usize = 1;
        while (i < rest.len and rest[i] != '"') : (i += 1) {
            if (rest[i] == '\\' and i + 1 < rest.len) i += 1;
        }
        if (i >= rest.len or !trailingIsComment(rest[i + 1 ..])) return computed;
        const inner = rest[1..i];
        if (std.mem.indexOfAny(u8, inner, "$`") != null) return computed;
        return .{ .raw = rest[0 .. i + 1], .text = inner, .literal = true, .quote = '"' };
    }
    // A bare value is a literal only as a number or a boolean: a name such as
    // `cwd` is a variable, and `#` inside a word (`10#100`) is not a comment.
    var end: usize = 0;
    while (end < rest.len and rest[end] != ' ' and rest[end] != '\t') end += 1;
    const token = rest[0..end];
    if (!trailingIsComment(rest[end..])) return computed;
    const plain = std.mem.eql(u8, token, "true") or std.mem.eql(u8, token, "false") or
        if (std.fmt.parseInt(i64, token, 10)) |_| true else |_| false;
    if (!plain) return computed;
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

/// Nothing follows the value, or only a comment, which needs a blank first.
fn trailingIsComment(tail: []const u8) bool {
    const t = std.mem.trimEnd(u8, tail, " \t\r");
    if (t.len == 0) return true;
    if (t[0] != ' ' and t[0] != '\t') return false;
    return std.mem.trimStart(u8, t, " \t")[0] == '#';
}

/// The value of a literal `found`. Single quotes hold text as written, with
/// `formatLine`'s quote join turned back into `'`; double quotes also
/// unescape `\"` and `\\`.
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

test "formatLine single-quotes every value" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("let git_prompt = 'false'", try formatLine(a, lookup("git_prompt").?, "false"));
    try testing.expectEqualStrings("let prompt = 'a \"b\" $(x) $USER \\'", try formatLine(a, lookup("prompt").?, "a \"b\" $(x) $USER \\"));
    try testing.expectEqualStrings("let prompt = 'it' + \"'\" + 's' + \"'\" + ''", try formatLine(a, lookup("prompt").?, "it's'"));
}

test "the settings file round-trips sorted and refuses foreign lines" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    var values: Values = @splat(null);
    const tricky = "it's $(touch x) `y` # + \\ \"q\"''";
    values[@intFromEnum(Id.prompt)] = tricky;
    values[@intFromEnum(Id.highlight)] = "false";
    values[@intFromEnum(Id.color_path)] = "bold";
    const text = try renderSettings(a, values, &.{});
    try testing.expect(std.mem.startsWith(u8, text, settings_header ++ "let color_path = 'bold'\nlet highlight = 'false'\nlet prompt = "));
    const back = (try parseSettings(a, text)).ok.values;
    try testing.expectEqualStrings(tricky, back[@intFromEnum(Id.prompt)].?);
    try testing.expectEqualStrings("false", back[@intFromEnum(Id.highlight)].?);
    try testing.expect(back[@intFromEnum(Id.suggest)] == null);
    try testing.expectEqual(@as(usize, 2), (try parseSettings(a, "# x\necho hi\n")).bad_line);
    try testing.expectEqual(@as(usize, 1), (try parseSettings(a, "let highlight = false\n")).bad_line);
    try testing.expectEqual(@as(usize, 1), (try parseSettings(a, "let highlight = 'false'; rm x\n")).bad_line);
    const kept = (try parseSettings(a, "let nope = 'x'\nlet highlight = 'false'\n")).ok;
    try testing.expectEqual(@as(usize, 1), kept.unknown.len);
    try testing.expectEqualStrings("let nope = 'x'", kept.unknown[0].line);
    try testing.expectEqualStrings("false", kept.values[@intFromEnum(Id.highlight)].?);
    try testing.expect(std.mem.endsWith(u8, try renderSettings(a, kept.values, kept.unknown), "let nope = 'x'\n"));
}

fn hit(content: []const u8, id: Id) ?Found {
    return scanConfig(content)[@intFromEnum(id)];
}

test "the scan reads the last top-level let and flags computed values" {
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
        \\let git_prompt = cwd
        \\let autocomplete_rows=10#100; echo preserved
        \\
    ;
    const s = scanConfig(text);
    const auto = s[@intFromEnum(Id.autosuggest)].?;
    try testing.expectEqualStrings("false", auto.text);
    try testing.expect(auto.literal);
    try testing.expectEqual(@as(usize, 4), auto.line);
    try testing.expect(s[@intFromEnum(Id.highlight)] == null);
    try testing.expect(!s[@intFromEnum(Id.prompt)].?.literal);
    try testing.expectEqualStrings("recent", s[@intFromEnum(Id.suggest)].?.text);
    try testing.expect(s[@intFromEnum(Id.history_limit)].?.literal);
    try testing.expect(!s[@intFromEnum(Id.node_bin)].?.literal);
    try testing.expect(!s[@intFromEnum(Id.completion)].?.literal);
    try testing.expect(!s[@intFromEnum(Id.git_prompt)].?.literal);
    try testing.expect(!s[@intFromEnum(Id.autocomplete_rows)].?.literal);
}

test "the scan skips strings, heredocs, blocks and continuations" {
    try testing.expect(hit("let note = 'a\nlet highlight = true\nb'\n", .highlight) == null);
    try testing.expect(hit("cat <<EOF\nlet highlight = true\nEOF\n", .highlight) == null);
    try testing.expect(hit("cat <<\\EOF\nlet highlight = true\nEOF\n", .highlight) == null);
    try testing.expect(hit("cat <<'EOF'\nlet highlight = true\nEOF\n", .highlight) == null);
    try testing.expect(hit("cat <<-EOF\n\tlet x = 1\nlet highlight = true\n\tEOF\n", .highlight) == null);
    try testing.expectEqual(@as(usize, 4), hit("cat <<\\EOF\nx\nEOF\nlet highlight = true\n", .highlight).?.line);
    try testing.expect(hit("fn f() {\nlet highlight = true\n}\n", .highlight) == null);
    try testing.expect(hit("for i in 1 2; do\nlet highlight = true\ndone\n", .highlight) == null);
    try testing.expect(hit("if x; then\na\nelif y; then\nlet highlight = true\nfi\n", .highlight) == null);
    try testing.expect(hit("echo a \\\nlet highlight = true\n", .highlight) == null);
    // A brace-style `if` closes with its `}` (D4).
    try testing.expectEqual(@as(usize, 4), hit("if exists(\"/x\") {\n    env A = 1\n}\nlet highlight = true\n", .highlight).?.line);
}

test "the scan of a large newline-heavy config allocates nothing" {
    // 16 MiB of newlines then one setting: a single pass, no per-line state.
    const size = 16 << 20;
    const buf = try testing.allocator.alloc(u8, size);
    defer testing.allocator.free(buf);
    @memset(buf, '\n');
    const tail = "let highlight = false\n";
    @memcpy(buf[size - tail.len ..], tail);
    const found = hit(buf, .highlight).?;
    try testing.expectEqualStrings("false", found.text);
    try testing.expectEqual(size - tail.len + 1, found.line);
}

test "a long heredoc delimiter is normalised once, not per body line" {
    const alloc = testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(alloc);
    try buf.appendSlice(alloc, "cat <<");
    for (0..200_000) |_| try buf.appendSlice(alloc, "''");
    try buf.appendSlice(alloc, "X\n");
    for (0..100_000) |_| try buf.appendSlice(alloc, "body\n");
    try buf.appendSlice(alloc, "let highlight = false\n");
    delimiter_compares = 0;
    // Short once normalised, so the delimiter still matches its own line.
    try testing.expect(hit(buf.items, .highlight) == null);
    try testing.expect(delimiter_compares < 100_000 * 8);
    // Over 256 bytes normalised: unmatchable, the rest is heredoc body.
    var long: std.ArrayList(u8) = .empty;
    defer long.deinit(alloc);
    try long.appendSlice(alloc, "cat <<");
    for (0..300) |_| try long.append(alloc, 'Y');
    try long.appendSlice(alloc, "\nlet highlight = false\n");
    for (0..300) |_| try long.append(alloc, 'Y');
    try long.appendSlice(alloc, "\nlet highlight = true\n");
    try testing.expect(hit(long.items, .highlight) == null);
}

test "quotes inside a word open a string across lines" {
    try testing.expect(hit("let note='first\nlet highlight = false\nlast'\n", .highlight) == null);
    try testing.expect(hit("echo a\"b\nlet highlight = false\nc\"\n", .highlight) == null);
    // An escaped quote does not open a string.
    try testing.expectEqual(@as(usize, 2), hit("echo a\\'b\nlet highlight = false\n", .highlight).?.line);
    try testing.expectEqual(@as(usize, 2), hit("echo \"a\\\"b\"\nlet highlight = false\n", .highlight).?.line);
}

test "settings.wsh names must be identifiers and known values are validated" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 1), (try parseSettings(a, "let 123 = 'x'\n")).bad_line);
    const p = (try parseSettings(a, "let highlight = 'false'\nlet history_limit = '0'\n")).ok;
    try testing.expectEqual(@as(usize, 1), p.invalid.len);
    try testing.expectEqualStrings("history_limit", p.invalid[0].name);
    try testing.expect(p.values[@intFromEnum(Id.history_limit)] == null);
    try testing.expectEqualStrings("false", p.values[@intFromEnum(Id.highlight)].?);
}

test "unknown entries sort together with known ones" {
    var arena = testArena();
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try parseSettings(a, "let zzz = 'x'\nlet aaa = 'y'\nlet highlight = 'false'\n")).ok;
    const out = try renderSettings(a, p.values, p.unknown);
    try testing.expect(std.mem.endsWith(u8, out, "let aaa = 'y'\nlet highlight = 'false'\nlet zzz = 'x'\n"));
}

test "quotes inside a substitution in a string do not end the string" {
    // The inner quotes pair up inside `$(...)`; the outer string ends at the
    // last quote, so the next line is top level again.
    try testing.expectEqual(@as(usize, 2), hit("echo \"$(echo \"a\" \"b\")\"\nlet highlight = false\n", .highlight).?.line);
    try testing.expectEqual(@as(usize, 2), hit("echo \"${x:-\"a\"}\"\nlet highlight = false\n", .highlight).?.line);
    // A quote inside single quotes in a substitution is not a delimiter.
    try testing.expectEqual(@as(usize, 2), hit("echo \"$(echo '\"')\"\nlet highlight = false\n", .highlight).?.line);
    try testing.expectEqual(@as(usize, 2), hit("echo \"${x:-'\"'}\"\nlet highlight = false\n", .highlight).?.line);
    // A substitution still open at the end of the line holds the next line.
    try testing.expect(hit("echo \"$(echo '\"'\nlet highlight = false\n)\"\n", .highlight) == null);
}

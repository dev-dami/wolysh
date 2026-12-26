//! Word expansion: quote removal, escapes, `$` interpolation, `~`, command
//! substitution, field splitting and globbing.
//!
//! The scanner walks the raw word text (quotes included, as the lexer left it)
//! and builds fields directly. Text that came from a *quoted* context is written
//! out backslash-escaped, so the later splitting and globbing stages treat it as
//! literal without needing a second quoting pass: `\*` reaches the glob matcher
//! as "a literal star", and `"$x"` never splits.

const std = @import("std");
const os = @import("../base/os.zig");
const shell = @import("shell.zig");
const arith = @import("arith.zig");
const value = @import("../base/value.zig");
const sys = @import("../base/sys.zig");
const arrays = @import("arrays.zig");
const compound = @import("../base/compound.zig");
const scan = @import("expand/scan.zig");
const brace = @import("expand/brace.zig");
const fields_mod = @import("expand/fields.zig");
const substitute_mod = @import("expand/substitute.zig");
const param = @import("expand/param.zig");

const linux = os.linux;
const testing = std.testing;

const isIdentStart = scan.isIdentStart;
const isIdentChar = scan.isIdentChar;
const assignmentValueStart = scan.assignmentValueStart;
const ansiCEnd = scan.ansiCEnd;
const decodeAnsiC = scan.decodeAnsiC;
const findClosingDouble = scan.findClosingDouble;
const findMatching = scan.findMatching;
const findClosingBacktick = scan.findClosingBacktick;
const runEnd = scan.runEnd;
const max_brace_depth = brace.max_brace_depth;
const max_brace_values = brace.max_brace_values;
const BraceGroup = brace.BraceGroup;
const findBrace = brace.findBrace;
const hasTopLevelComma = brace.hasTopLevelComma;
const splitTopLevel = brace.splitTopLevel;
const parseRange = brace.parseRange;

pub const Error = scan.Error;

/// Renders the prompt string of `${name@P}`. Prompts are several layers up, so
/// `main` installs this.
pub var render_prompt: ?*const fn (*shell.Shell, std.mem.Allocator, []const u8, []const u8) anyerror![]const u8 = null;

/// Writes an expansion error to the shell's stderr.
pub fn printError(sh: *const shell.Shell, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.print(fmt, args) catch {};
    sys.writeStr(sh.default_err, w.buffered());
}

const Mode = enum {
    /// A word in a command position: split on whitespace, then glob.
    command_word,
    /// A single value: no splitting, no globbing.
    literal,
    /// A single pattern (a `case` item or a `${name#pattern}` operand): no
    /// splitting, and quoted characters stay backslash-escaped so they match
    /// literally.
    pattern,
    /// The right side of `[[ string =~ regex ]]`: like `pattern`, but quoted
    /// text escapes only the characters a regular expression gives a
    /// meaning, and an unquoted backslash is passed on (`\w`, `\.`).
    regex,
};

fn isSpaceByte(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n' or c == '\r';
}

/// Expands a command word into zero or more fields.
pub fn expandWord(
    sh: *shell.Shell,
    arena: std.mem.Allocator,
    word: []const u8,
    out: *std.ArrayList([]const u8),
) Error!void {
    var ex = Expander{ .sh = sh, .arena = arena, .out = out, .mode = .command_word };
    if (simpleWord(word)) |simple| switch (simple) {
        .literal => |text| return out.append(arena, try arena.dupe(u8, text)),
        .variable => |v| {
            const p = try ex.namedParam(v.name);
            if (v.quoted) return out.append(arena, try arena.dupe(u8, p.text));
            try ex.emitParam(p, false);
        },
    } else try ex.scan(word);
    try ex.flush();
}

/// Expands a word to exactly one value: no splitting, no globbing, no escape
/// markers left behind.
pub fn expandLiteral(sh: *shell.Shell, arena: std.mem.Allocator, word: []const u8) Error![]const u8 {
    return expandValue(sh, arena, word, false);
}

fn expandValue(sh: *shell.Shell, arena: std.mem.Allocator, word: []const u8, assignment: bool) Error![]const u8 {
    var ex = Expander{ .sh = sh, .arena = arena, .mode = .literal, .assignment = assignment };
    if (simpleWord(word)) |simple| switch (simple) {
        .literal => |text| return arena.dupe(u8, text),
        .variable => |v| return arena.dupe(u8, (try ex.namedParam(v.name)).text),
    };
    try ex.scan(word);
    return ex.buf.items;
}

const SimpleWord = union(enum) {
    literal: []const u8,
    variable: struct { name: []const u8, quoted: bool },
};

/// Recognises a word that is only literal text, `$name` or `"$name"`, which
/// needs none of the brace, tilde, quote and glob passes; null for any other.
fn simpleWord(word: []const u8) ?SimpleWord {
    if (word.len == 0) return null;
    const last = word.len - 1;
    if (word[0] == '\'' and last != 0) {
        const inner = word[1..last];
        return if (word[last] == '\'' and runEnd(inner, 0, "'") == inner.len) .{ .literal = inner } else null;
    }
    const quoted = word[0] == '"' and last != 0 and word[last] == '"';
    const inner = if (quoted) word[1..last] else word;
    if (inner.len > 1 and inner[0] == '$') {
        const name = bareIdentifier(inner[1..]) orelse return null;
        return .{ .variable = .{ .name = name, .quoted = quoted } };
    }
    const end = if (quoted)
        runEnd(inner, 0, "\"\\$`")
    else
        // An extglob group needs a `(` and a bracket expression a `]`, so
        // `[`, `!` and `+x` are literal. So is a lone `]`, which ends a test.
        runEnd(word, 0, "~<>\\'\"$` \t\n\r{*?(]");
    if (end == inner.len or (!quoted and word.len == 1 and word[0] == ']')) return .{ .literal = inner };
    return null;
}

/// Expands a word to one glob pattern for `glob.matchSegment`: quoted parts
/// are escaped, unquoted expansions keep their metacharacters live.
pub fn expandPattern(sh: *shell.Shell, arena: std.mem.Allocator, word: []const u8) Error![]const u8 {
    var ex = Expander{ .sh = sh, .arena = arena, .mode = .pattern };
    try ex.scan(word);
    return ex.buf.items;
}

/// Expands the right side of `=~` to one extended regular expression in which
/// quoted parts match literally.
pub fn expandRegex(sh: *shell.Shell, arena: std.mem.Allocator, word: []const u8) Error![]const u8 {
    var ex = Expander{ .sh = sh, .arena = arena, .mode = .regex };
    try ex.scan(word);
    return ex.buf.items;
}

/// Expands the value of a `NAME=value` assignment to one value. Like
/// `expandLiteral`, but `~` also expands after every unquoted `:`, so
/// `PATH=~/bin:~/.local/bin` works.
pub fn expandAssignment(sh: *shell.Shell, arena: std.mem.Allocator, word: []const u8) Error![]const u8 {
    return expandValue(sh, arena, word, true);
}

pub fn expandHereDoc(sh: *shell.Shell, arena: std.mem.Allocator, body: []const u8) Error![]const u8 {
    var ex = Expander{ .sh = sh, .arena = arena, .mode = .literal };
    try ex.scanQuoted(body, "$`\\");
    return ex.buf.items;
}

/// Expands a whole command's words into a flat argument list.
///
/// The `print` builtin's arguments differ in one way: a bare identifier that
/// names a shell variable is a reference to it, so `for f in *.rs { print f }`
/// prints the file. Quote it (`print "f"`) to get the literal text instead.
/// Every other command receives its words literally.
pub fn expandCommand(
    sh: *shell.Shell,
    arena: std.mem.Allocator,
    words: []const []const u8,
    out: *std.ArrayList([]const u8),
) Error!void {
    if (words.len == 0) return;
    const start = out.items.len;
    try expandWord(sh, arena, words[0], out);
    const name = if (out.items.len > start) out.items[start] else "";
    const bare_vars = std.mem.eql(u8, name, "print");
    const declaration = declarationKind(name);
    for (words[1..]) |word| {
        if (declaration != .none) {
            try expandDeclarationArgument(sh, arena, word, out, declaration == .arrays);
        } else if (bare_vars) {
            try expandArgument(sh, arena, word, out);
        } else {
            try expandWord(sh, arena, word, out);
        }
    }
}

const Declaration = enum { none, scalars, arrays };

/// Builtins whose `NAME=value` arguments are assignments; `declare`, `typeset`
/// and `local` also take `NAME=(...)` lists.
fn declarationKind(name: []const u8) Declaration {
    const eql = std.mem.eql;
    if (eql(u8, name, "declare") or eql(u8, name, "typeset") or eql(u8, name, "local")) return .arrays;
    if (eql(u8, name, "export") or eql(u8, name, "readonly")) return .scalars;
    return .none;
}

/// An argument of a declaration builtin. An unquoted `NAME=(...)` reaches
/// `declare` unexpanded behind `compound.marker`, because only the builtin
/// knows whether it builds an indexed or an associative array. `NAME=value`
/// expands like an assignment: no splitting, no globbing.
fn expandDeclarationArgument(
    sh: *shell.Shell,
    arena: std.mem.Allocator,
    word: []const u8,
    out: *std.ArrayList([]const u8),
    lists: bool,
) Error!void {
    if (lists and compound.openParen(word) != null and word[word.len - 1] == ')') {
        try out.append(arena, try std.mem.concat(arena, u8, &.{ &.{compound.marker}, word }));
        return;
    }
    if (assignmentEquals(word)) |eq| {
        const assigned = try expandAssignment(sh, arena, word[eq + 1 ..]);
        try out.append(arena, try std.mem.concat(arena, u8, &.{ word[0 .. eq + 1], assigned }));
        return;
    }
    try expandWord(sh, arena, word, out);
}

/// The `=` of an unquoted `NAME=`, `NAME+=` or `NAME[subscript]=` prefix.
fn assignmentEquals(word: []const u8) ?usize {
    if (word.len == 0 or !isIdentStart(word[0])) return null;
    var i: usize = 1;
    while (i < word.len and isIdentChar(word[i])) i += 1;
    if (i < word.len and word[i] == '[') i = (compound.closeBracket(word, i) orelse return null) + 1;
    if (i < word.len and word[i] == '+') i += 1;
    if (i < word.len and word[i] == '=') return i;
    return null;
}

fn expandArgument(
    sh: *shell.Shell,
    arena: std.mem.Allocator,
    word: []const u8,
    out: *std.ArrayList([]const u8),
) Error!void {
    var ex = Expander{ .sh = sh, .arena = arena, .out = out, .mode = .command_word, .bare_vars = true };
    try ex.scan(word);
    try ex.flush();
}

/// True when the word is exactly one unquoted identifier.
fn bareIdentifier(word: []const u8) ?[]const u8 {
    if (word.len == 0) return null;
    if (!isIdentStart(word[0])) return null;
    for (word[1..]) |c| {
        if (!isIdentChar(c)) return null;
    }
    return word;
}

const max_param_depth = 400;

pub const Expander = struct {
    sh: *shell.Shell,
    arena: std.mem.Allocator,
    out: ?*std.ArrayList([]const u8) = null,
    buf: std.ArrayList(u8) = .empty,
    active: bool = false,
    mode: Mode,
    /// Set only for the `print` builtin's arguments, where `print file` means
    /// "print the value of `file`".
    bare_vars: bool = false,
    /// Words generated by brace expansion so far, against `max_brace_values`.
    brace_words: usize = 0,
    /// The whole word is an assignment value: `~` expands after each `:`.
    assignment: bool = false,
    /// How many `${...}` groups the scan is inside, against `max_param_depth`.
    param_depth: u16 = 0,
    /// Holds integers and option letters, which have a small fixed bound.
    scratch: [256]u8 = undefined,
    flag_buf: [8]u8 = undefined,

    // --- field handling -----------------------------------------------------

    pub const appendRaw = fields_mod.appendRaw;
    pub const appendQuoted = fields_mod.appendQuoted;
    pub const appendSplitRaw = fields_mod.appendSplitRaw;
    pub const appendExpanded = fields_mod.appendExpanded;
    pub const closeField = fields_mod.closeField;
    pub const separators = fields_mod.separators;
    pub const flush = fields_mod.flush;

    /// Prints `wsh: <what>: <subject>` to the shell's standard error.
    pub fn report(self: *Expander, what: []const u8, subject: []const u8) void {
        var buf: [640]u8 = undefined;
        const message = std.fmt.bufPrint(&buf, "wsh: {s}: {s}\n", .{ what, subject }) catch "wsh: expansion error\n";
        sys.writeStr(self.sh.default_err, message);
    }

    // --- scanning -----------------------------------------------------------

    /// Brace expansion runs first, at the word level, over the raw text.
    fn scan(self: *Expander, word: []const u8) Error!void {
        if (self.mode != .command_word) return self.scanText(word);
        try self.scanBraceWord(word, 0);
    }

    fn scanBraceWord(self: *Expander, word: []const u8, depth: u32) Error!void {
        if (depth < max_brace_depth and self.sh.options.braceexpand) {
            if (findBrace(word)) |group| {
                if (try self.expandBrace(word, group, depth)) return;
            }
        }
        try self.scanText(word);
    }

    pub fn scanText(self: *Expander, word: []const u8) Error!void {
        if (self.bare_vars and try self.scanBareVar(word)) return;

        var i: usize = 0;
        // Where an assignment value starts (`NAME=value`, including the
        // arguments of `export` and friends): `~` expands there and after each
        // `:` in it, as well as at the start of every word.
        const value_start: ?usize = if (self.assignment)
            0
        else if (self.mode == .command_word) assignmentValueStart(word) else null;

        while (i < word.len) {
            const c = word[i];
            switch (c) {
                '~' => i = try self.scanTilde(word, i, value_start),
                '<', '>' => i = try self.scanAngle(word, i),
                '\\' => i = try self.scanBackslash(word, i),
                '\'' => {
                    const end = std.mem.indexOfScalarPos(u8, word, i + 1, '\'') orelse word.len;
                    try self.appendQuoted(word[i + 1 .. end]);
                    i = if (end < word.len) end + 1 else word.len;
                },
                '"' => {
                    const end = findClosingDouble(word, i + 1);
                    // `""` is a real (empty) field, so mark it before scanning.
                    self.active = true;
                    try self.scanDouble(word[i + 1 .. end]);
                    i = if (end < word.len) end + 1 else word.len;
                },
                '$' => try self.scanDollar(word, &i, false),
                '`' => {
                    const end = findClosingBacktick(word, i + 1);
                    try self.substitute(word[i + 1 .. end], false);
                    i = if (end < word.len) end + 1 else word.len;
                },
                else => {
                    // Bare whitespace reaches here only from a `${x:-a b}`
                    // operand, where it separates fields.
                    if (isSpaceByte(c) and self.mode == .command_word) {
                        try self.flush();
                        i += 1;
                        continue;
                    }
                    const end = runEnd(word, i + 1, "~<>\\'\"$` \t\n\r");
                    try self.appendRaw(word[i..end]);
                    i = end;
                },
            }
        }
    }

    /// A bare name that names a shell variable is a reference to it. The
    /// value becomes a single field: a language-level reference should not
    /// be split on whitespace or globbed. False when `word` is not one.
    fn scanBareVar(self: *Expander, word: []const u8) Error!bool {
        const name = bareIdentifier(word) orelse return false;
        // Stored variables only: `print UID` stays a word.
        const v = self.sh.vars.get(name) orelse return false;
        try self.appendQuoted(try self.renderValue(v));
        try self.flush();
        return true;
    }

    /// A `~` at `word[i]`; returns the index to go on from.
    fn scanTilde(self: *Expander, word: []const u8, i: usize, value_start: ?usize) Error!usize {
        const at_prefix = i == 0 or if (value_start) |start|
            i == start or (i > start and word[i - 1] == ':')
        else
            false;
        if (at_prefix) {
            if (try self.expandTilde(word, i)) |next| return next;
        }
        try self.appendRaw("~");
        return i + 1;
    }

    /// A `<` or `>` at `word[i]`: a process substitution when `(` follows,
    /// else the character itself.
    fn scanAngle(self: *Expander, word: []const u8, i: usize) Error!usize {
        if (i + 1 >= word.len or word[i + 1] != '(') {
            try self.appendRaw(word[i .. i + 1]);
            return i + 1;
        }
        const close = findMatching(word, i + 1, '(', ')') orelse return Error.UnterminatedSubstitution;
        const path = self.openProcsub(word[i + 2 .. close], if (word[i] == '<') .read else .write) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ProcessSubstitutionFailed => {
                self.report("cannot start process substitution", word[i .. close + 1]);
                return error.ExecutionFailed;
            },
        };
        try self.appendQuoted(path);
        return close + 1;
    }

    /// A backslash at `word[i]`: a line continuation vanishes, any other
    /// escape quotes the next character (kept raw in a regex).
    fn scanBackslash(self: *Expander, word: []const u8, i: usize) Error!usize {
        if (i + 1 >= word.len) {
            try self.appendQuoted("\\");
            return i + 1;
        }
        if (word[i + 1] == '\n') return i + 2;
        if (self.mode == .regex) {
            try self.appendRaw(word[i .. i + 2]);
        } else {
            try self.appendQuoted(word[i + 1 .. i + 2]);
        }
        return i + 2;
    }

    /// Expands the tilde-prefix starting at `word[i]`, which runs to the next
    /// `/` or `:`, and returns the index after it; null keeps the `~` literal
    /// (an unknown user, an unset variable, or a quoted or expanded character
    /// inside the prefix).
    fn expandTilde(self: *Expander, word: []const u8, i: usize) Error!?usize {
        var end = i + 1;
        while (end < word.len) : (end += 1) {
            const c = word[end];
            if (c == '/' or c == ':') break;
            switch (c) {
                '\'', '"', '\\', '$', '`' => return null,
                else => {},
            }
        }
        const name = word[i + 1 .. end];
        const dir = if (name.len == 0)
            self.sh.getEnv("HOME") orelse try passwdHome(self.arena, .{ .uid = linux.getuid() })
        else if (std.mem.eql(u8, name, "+"))
            self.sh.getEnv("PWD")
        else if (std.mem.eql(u8, name, "-"))
            self.sh.getEnv("OLDPWD")
        else
            try passwdHome(self.arena, .{ .name = name });
        try self.appendQuoted(dir orelse return null);
        return end;
    }

    pub fn scanDouble(self: *Expander, content: []const u8) Error!void {
        return self.scanQuoted(content, "$\"\\`");
    }

    /// Text in which only `$`, backticks and a backslash are special; the
    /// backslash escapes the bytes of `escapable` and is literal before others.
    fn scanQuoted(self: *Expander, content: []const u8, escapable: []const u8) Error!void {
        var i: usize = 0;
        while (i < content.len) {
            const c = content[i];
            if (c == '\\' and i + 1 < content.len) {
                const next = content[i + 1];
                if (std.mem.indexOfScalar(u8, escapable, next) != null) {
                    try self.appendQuoted(content[i + 1 .. i + 2]);
                    i += 2;
                } else if (next == '\n') {
                    i += 2;
                } else {
                    try self.appendQuoted("\\");
                    i += 1;
                }
                continue;
            }
            if (c == '$') {
                try self.scanDollar(content, &i, true);
                continue;
            }
            if (c == '`') {
                const end = findClosingBacktick(content, i + 1);
                try self.substitute(content[i + 1 .. end], true);
                i = if (end < content.len) end + 1 else content.len;
                continue;
            }
            const end = runEnd(content, i + 1, "\\$`");
            try self.appendQuoted(content[i..end]);
            i = end;
        }
    }

    pub const emit = fields_mod.emit;

    fn scanDollar(self: *Expander, s: []const u8, i: *usize, quoted: bool) Error!void {
        const start = i.*;
        if (start + 1 >= s.len) {
            try self.appendRaw("$");
            i.* = start + 1;
            return;
        }

        const next = s[start + 1];
        switch (next) {
            '\'' => {
                // `$'...'` is ANSI-C quoting, but only outside double quotes.
                if (quoted) {
                    try self.appendRaw("$");
                    i.* = start + 1;
                    return;
                }
                const end = ansiCEnd(s, start + 2);
                try self.appendQuoted(try decodeAnsiC(self.arena, s[start + 2 .. end]));
                i.* = if (end < s.len) end + 1 else s.len;
            },
            '"' => {
                // `$"..."` would be translated by bash; here it is plain "...".
                if (quoted) try self.appendRaw("$");
                i.* = start + 1;
            },
            '{' => {
                const close = findMatching(s, start + 1, '{', '}') orelse {
                    i.* = s.len;
                    return Error.UnterminatedSubstitution;
                };
                // Operands expand by recursion, so hostile nesting must stop
                // short of the stack.
                if (self.param_depth >= max_param_depth) {
                    self.report("${}", "nested too deeply");
                    return Error.BadSubstitution;
                }
                self.param_depth += 1;
                defer self.param_depth -= 1;
                try self.expandBraced(s[start + 2 .. close], quoted);
                i.* = close + 1;
            },
            '(' => {
                const close = findMatching(s, start + 1, '(', ')') orelse {
                    i.* = s.len;
                    return Error.UnterminatedSubstitution;
                };
                if (start + 2 < s.len and s[start + 2] == '(') {
                    const result = try arith.evaluate(self.sh, self.arena, s[start + 3 .. close - 1]);
                    try self.emit(self.intText(result), quoted);
                } else {
                    try self.substitute(s[start + 2 .. close], quoted);
                }
                i.* = close + 1;
            },
            '?' => {
                try self.emit(self.intText(self.sh.last_status), quoted);
                i.* = start + 2;
            },
            '$' => {
                try self.emit(self.intText(self.sh.pid), quoted);
                i.* = start + 2;
            },
            '#' => {
                try self.emit(self.intText(self.sh.positional.len), quoted);
                i.* = start + 2;
            },
            '-' => {
                try self.emit(self.optionLetters(), quoted);
                i.* = start + 2;
            },
            '!', '@', '*', '0'...'9' => {
                try self.expandSimple(s[start + 1 .. start + 2], quoted);
                i.* = start + 2;
            },
            else => {
                if (isIdentStart(next)) {
                    var j = start + 1;
                    while (j < s.len and isIdentChar(s[j])) j += 1;
                    try self.expandSimple(s[start + 1 .. j], quoted);
                    i.* = j;
                } else {
                    try self.appendRaw("$");
                    i.* = start + 1;
                }
            },
        }
    }

    fn intText(self: *Expander, n: anytype) []const u8 {
        return std.fmt.bufPrint(&self.scratch, "{d}", .{n}) catch "0";
    }

    pub const emitList = fields_mod.emitList;
    pub const optionLetters = param.optionLetters;

    /// Expands one brace group into the words it stands for and scans each.
    /// Returns false when the group is left literal instead.
    fn expandBrace(self: *Expander, word: []const u8, group: BraceGroup, depth: u32) Error!bool {
        const prefix = word[0..group.open];
        const suffix = word[group.close + 1 ..];
        const content = word[group.open + 1 .. group.close];

        if (parseRange(content)) |range| {
            const count = range.count();
            if (count > max_brace_values) return error.BraceExpansionTooLarge;
            var text: std.ArrayList(u8) = .empty;
            var index: u64 = 0;
            while (index < count) : (index += 1) {
                text.clearRetainingCapacity();
                try range.render(self.arena, &text, index);
                try self.emitBraceWord(prefix, text.items, suffix, depth);
            }
            return true;
        }

        if (!hasTopLevelComma(content)) return false;
        var pieces: std.ArrayList([]const u8) = .empty;
        try splitTopLevel(self.arena, content, &pieces);
        for (pieces.items) |piece| {
            try self.emitBraceWord(prefix, piece, suffix, depth);
        }
        return true;
    }

    /// Scans one generated word and closes it as its own field.
    fn emitBraceWord(self: *Expander, prefix: []const u8, mid: []const u8, suffix: []const u8, depth: u32) Error!void {
        // Nested groups multiply, so the total is capped as well as each range.
        self.brace_words += 1;
        if (self.brace_words > max_brace_values) return error.BraceExpansionTooLarge;
        self.active = true;
        try self.scanBraceWord(try self.joinWord(prefix, mid, suffix), depth + 1);
        try self.flush();
    }

    fn joinWord(self: *Expander, prefix: []const u8, mid: []const u8, suffix: []const u8) Error![]const u8 {
        return std.fmt.allocPrint(self.arena, "{s}{s}{s}", .{ prefix, mid, suffix });
    }

    // --- parameters ---------------------------------------------------------

    pub const Param = param.Param;
    const namedParam = param.namedParam;
    const expandSimple = param.expandSimple;
    const expandBraced = param.expandBraced;
    pub const emitParam = param.emitParam;
    pub const requireSet = param.requireSet;
    pub const resolve = param.resolve;
    pub const allItems = param.allItems;
    pub const element = param.element;
    pub const resolveIndirect = param.resolveIndirect;
    pub const namesWithPrefix = param.namesWithPrefix;
    pub const keysOf = param.keysOf;
    pub const substring = param.substring;
    pub const substringText = param.substringText;
    pub const negativeLength = param.negativeLength;
    pub const applyOperator = param.applyOperator;
    pub const applyText = param.applyText;
    pub const assignmentText = param.assignmentText;
    pub const keyValueText = param.keyValueText;
    pub const assignParam = param.assignParam;
    pub const emitOperand = param.emitOperand;
    pub const scanOperandQuoted = param.scanOperandQuoted;
    pub const operandText = param.operandText;
    pub const patternText = param.patternText;
    pub const arithOperand = param.arithOperand;
    pub const number = param.number;
    pub const textOf = param.textOf;
    pub const starSeparator = param.starSeparator;
    const renderValue = param.renderValue;
    const openProcsub = substitute_mod.openProcsub;
    const substitute = substitute_mod.substitute;
    pub const substituteFile = substitute_mod.substituteFile;
};

/// A home directory from /etc/passwd. On Linux wsh has no libc, so there is
/// no NSS: only users listed in that file are found.
fn passwdHome(arena: std.mem.Allocator, key: os.Account) Error!?[]const u8 {
    const data = (os.passwdText(arena, key) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    }) orelse return null;
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        var fields = std.mem.splitScalar(u8, line, ':');
        const user = fields.next() orelse continue;
        _ = fields.next() orelse continue; // password
        const uid = fields.next() orelse continue;
        _ = fields.next() orelse continue; // group
        _ = fields.next() orelse continue; // comment
        const home = fields.next() orelse continue;
        const matched = switch (key) {
            .name => |name| std.mem.eql(u8, user, name),
            .uid => |id| if (std.fmt.parseInt(linux.uid_t, uid, 10)) |parsed| parsed == id else |_| false,
            .all => false,
        };
        if (matched) return home;
    }
    return null;
}

fn testShell() !shell.Shell {
    return shell.Shell.initBare(testing.allocator);
}

test "quotes, escapes and single quotes" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try testing.expectEqualStrings("a b", try expandLiteral(&sh, arena, "\"a b\""));
    try testing.expectEqualStrings("a b", try expandLiteral(&sh, arena, "a\\ b"));
    try testing.expectEqualStrings("*.rs", try expandLiteral(&sh, arena, "'*.rs'"));
    try testing.expectEqualStrings("$HOME", try expandLiteral(&sh, arena, "'$HOME'"));
    try testing.expectEqualStrings("a'b", try expandLiteral(&sh, arena, "a\\'b"));
}

test "variable lookup and field splitting" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try sh.setVar("x", .{ .string = "one two" });
    try sh.setVar("n", .{ .int = 42 });
    try sh.setEnv("GREETING", "hi");

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "$x", &fields);
    try testing.expectEqual(@as(usize, 2), fields.items.len);
    try testing.expectEqualStrings("one", fields.items[0]);
    try testing.expectEqualStrings("two", fields.items[1]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "\"$x\"", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("one two", fields.items[0]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "v$n", &fields);
    try testing.expectEqualStrings("v42", fields.items[0]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "$GREETING", &fields);
    try testing.expectEqualStrings("hi", fields.items[0]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "${missing:-fallback}", &fields);
    try testing.expectEqualStrings("fallback", fields.items[0]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "${#x}", &fields);
    try testing.expectEqualStrings("7", fields.items[0]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "$?", &fields);
    try testing.expectEqualStrings("0", fields.items[0]);
}

test "prefix and suffix around an unquoted expansion" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try sh.setVar("x", .{ .string = "1 2" });

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "a$x", &fields);
    try testing.expectEqual(@as(usize, 2), fields.items.len);
    try testing.expectEqualStrings("a1", fields.items[0]);
    try testing.expectEqualStrings("2", fields.items[1]);
}

test "quoted words keep their glob characters literal" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "\"*.zig\"", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("*.zig", fields.items[0]);
}

test "unquoted glob expands against the filesystem" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "src/lang/*.zig", &fields);
    try testing.expect(fields.items.len >= 5);
}

test "empty quotes still produce a field" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "\"\"", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("", fields.items[0]);
}

fn identitySubst(_: *shell.Shell, src: []const u8, arena: std.mem.Allocator) anyerror![]const u8 {
    return arena.dupe(u8, src);
}

test "$@ and $* expand the positional parameters" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    sh.positional = &.{ "a b", "c" };

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "$@", &fields);
    try testing.expectEqual(@as(usize, 3), fields.items.len);
    try testing.expectEqualStrings("a", fields.items[0]);
    try testing.expectEqualStrings("b", fields.items[1]);
    try testing.expectEqualStrings("c", fields.items[2]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "x$@y", &fields);
    try testing.expectEqual(@as(usize, 3), fields.items.len);
    try testing.expectEqualStrings("xa", fields.items[0]);
    try testing.expectEqualStrings("b", fields.items[1]);
    try testing.expectEqualStrings("cy", fields.items[2]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "\"$@\"", &fields);
    try testing.expectEqual(@as(usize, 2), fields.items.len);
    try testing.expectEqualStrings("a b", fields.items[0]);
    try testing.expectEqualStrings("c", fields.items[1]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "\"$*\"", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("a b c", fields.items[0]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "$*", &fields);
    try testing.expectEqual(@as(usize, 3), fields.items.len);

    fields.clearRetainingCapacity();
    sh.positional = &.{};
    try expandWord(&sh, arena, "\"$@\"", &fields);
    try testing.expectEqual(@as(usize, 0), fields.items.len);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "\"$*\"", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("", fields.items[0]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "$#", &fields);
    try testing.expectEqualStrings("0", fields.items[0]);
}

test "$- reports option letters, never its literal text" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try testing.expectEqualStrings("", try expandLiteral(&sh, arena, "$-"));

    sh.interactive = true;
    try testing.expectEqualStrings("iH", try expandLiteral(&sh, arena, "$-"));

    sh.login = true;
    try testing.expectEqualStrings("ilH", try expandLiteral(&sh, arena, "$-"));

    sh.interactive = false;
    sh.login = false;
    sh.options.errexit = true;
    sh.options.nounset = true;
    sh.options.xtrace = true;
    try testing.expectEqualStrings("eux", try expandLiteral(&sh, arena, "$-"));
}

test "$10 is one digit followed by a literal zero" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    sh.script_name = "wsh";
    sh.positional = &.{ "one", "two" };

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "$10", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("one0", fields.items[0]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "$2", &fields);
    try testing.expectEqualStrings("two", fields.items[0]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "$0", &fields);
    try testing.expectEqualStrings("wsh", fields.items[0]);
}

test "an escaped backtick does not close a substitution" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    sh.subst_runner = identitySubst;

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "`hi`", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("hi", fields.items[0]);

    try testing.expectEqualStrings("a\\`b", try expandLiteral(&sh, arena, "`a\\`b`"));
}

test "IFS drives field splitting" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try sh.setVar("x", .{ .string = "a:b::c" });
    try sh.setVar("IFS", .{ .string = ":" });

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "$x", &fields);
    try testing.expectEqual(@as(usize, 4), fields.items.len);
    try testing.expectEqualStrings("a", fields.items[0]);
    try testing.expectEqualStrings("b", fields.items[1]);
    try testing.expectEqualStrings("", fields.items[2]);
    try testing.expectEqualStrings("c", fields.items[3]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "\"$x\"", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("a:b::c", fields.items[0]);

    // IFS whitespace collapses and is swallowed around a real delimiter.
    try sh.setVar("y", .{ .string = "a : b" });
    try sh.setVar("IFS", .{ .string = " :" });
    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "$y", &fields);
    try testing.expectEqual(@as(usize, 2), fields.items.len);
    try testing.expectEqualStrings("a", fields.items[0]);
    try testing.expectEqualStrings("b", fields.items[1]);

    // `"$*"` joins with the first character of IFS.
    try sh.setVar("IFS", .{ .string = ":" });
    sh.positional = &.{ "a", "b" };
    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "\"$*\"", &fields);
    try testing.expectEqualStrings("a:b", fields.items[0]);

    // Without IFS the default separators apply.
    _ = sh.unsetVar("IFS");
    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "$x", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("a:b::c", fields.items[0]);
}

test "arithmetic expansion" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try sh.setVar("n", .{ .int = 10 });
    try sh.setVar("s", .{ .string = "2" });

    try testing.expectEqualStrings("5", try expandLiteral(&sh, arena, "$((1 + 2 * 2))"));
    try testing.expectEqualStrings("1", try expandLiteral(&sh, arena, "$((10 % 3))"));
    try testing.expectEqualStrings("2", try expandLiteral(&sh, arena, "$((7 / 3))"));
    try testing.expectEqualStrings("-1", try expandLiteral(&sh, arena, "$((-1))"));
    try testing.expectEqualStrings("3", try expandLiteral(&sh, arena, "$(((1 + 2)))"));
    try testing.expectEqualStrings("10", try expandLiteral(&sh, arena, "$((n))"));
    try testing.expectEqualStrings("12", try expandLiteral(&sh, arena, "$(( ${n} + s ))"));
    try testing.expectEqualStrings("16", try expandLiteral(&sh, arena, "$((2 * $((n - 2))))"));
    try testing.expectEqualStrings("255", try expandLiteral(&sh, arena, "$((0xff))"));
    try testing.expectEqualStrings("0", try expandLiteral(&sh, arena, "$(( ))"));
    try testing.expectEqualStrings("42", try expandLiteral(&sh, arena, "$((missing + 42))"));

    try testing.expectError(error.DivisionByZero, expandLiteral(&sh, arena, "$((1 / 0))"));
}

test "brace expansion lists, ranges and nesting" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "a{b,c}d", &fields);
    try testing.expectEqual(@as(usize, 2), fields.items.len);
    try testing.expectEqualStrings("abd", fields.items[0]);
    try testing.expectEqualStrings("acd", fields.items[1]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "a{b,c}d{e,f}", &fields);
    try testing.expectEqual(@as(usize, 4), fields.items.len);
    try testing.expectEqualStrings("abde", fields.items[0]);
    try testing.expectEqualStrings("abdf", fields.items[1]);
    try testing.expectEqualStrings("acde", fields.items[2]);
    try testing.expectEqualStrings("acdf", fields.items[3]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "{1..3}", &fields);
    try testing.expectEqual(@as(usize, 3), fields.items.len);
    try testing.expectEqualStrings("1", fields.items[0]);
    try testing.expectEqualStrings("2", fields.items[1]);
    try testing.expectEqualStrings("3", fields.items[2]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "{5..1}", &fields);
    try testing.expectEqual(@as(usize, 5), fields.items.len);
    try testing.expectEqualStrings("5", fields.items[0]);
    try testing.expectEqualStrings("1", fields.items[4]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "{a..c}", &fields);
    try testing.expectEqual(@as(usize, 3), fields.items.len);
    try testing.expectEqualStrings("a", fields.items[0]);
    try testing.expectEqualStrings("b", fields.items[1]);
    try testing.expectEqualStrings("c", fields.items[2]);

    // A group with neither a comma nor a range stays literal.
    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "{x}", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("{x}", fields.items[0]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "{}", &fields);
    try testing.expectEqualStrings("{}", fields.items[0]);

    // An oversized range is an error instead of generating forever.
    fields.clearRetainingCapacity();
    try testing.expectError(error.BraceExpansionTooLarge, expandWord(&sh, arena, "{-9223372036854775808..9223372036854775807}", &fields));

    // Quoted braces stay literal and `${...}` is not a brace group.
    try sh.setVar("v", .{ .string = "value" });
    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "\"{1..3}\"", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("{1..3}", fields.items[0]);

    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "${v}", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("value", fields.items[0]);

    // A later expansion still attaches to each generated word.
    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "x{1..2}$v", &fields);
    try testing.expectEqual(@as(usize, 2), fields.items.len);
    try testing.expectEqualStrings("x1value", fields.items[0]);
    try testing.expectEqualStrings("x2value", fields.items[1]);
}

fn expectFields(sh: *shell.Shell, arena: std.mem.Allocator, word: []const u8, expected: []const []const u8) !void {
    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(sh, arena, word, &fields);
    try testing.expectEqual(expected.len, fields.items.len);
    for (expected, fields.items) |want, got| try testing.expectEqualStrings(want, got);
}

test "brace ranges take steps and zero padding like bash" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try expectFields(&sh, arena, "{01..10..3}", &.{ "01", "04", "07", "10" });
    try expectFields(&sh, arena, "{1..010..4}", &.{ "001", "005", "009" });
    try expectFields(&sh, arena, "{-05..1..2}", &.{ "-05", "-03", "-01", "001" });
    try expectFields(&sh, arena, "{1..10..2}", &.{ "1", "3", "5", "7", "9" });
    try expectFields(&sh, arena, "{10..1..3}", &.{ "10", "7", "4", "1" });
    try expectFields(&sh, arena, "{1..5..-2}", &.{ "1", "3", "5" });
    try expectFields(&sh, arena, "{3..1..0}", &.{ "3", "2", "1" });
    try expectFields(&sh, arena, "{a..k..5}", &.{ "a", "f", "k" });
    try expectFields(&sh, arena, "{+01..2}", &.{ "1", "2" });
    try expectFields(&sh, arena, "{-0..1}", &.{ "0", "1" });
    try expectFields(&sh, arena, "f{9223372036854775806..9223372036854775807}", &.{ "f9223372036854775806", "f9223372036854775807" });
    // Not sequences: bash leaves these alone.
    try expectFields(&sh, arena, "{1..3..x}", &.{"{1..3..x}"});
    try expectFields(&sh, arena, "{1..2..3..4}", &.{"{1..2..3..4}"});
    try expectFields(&sh, arena, "{1_0..12}", &.{"{1_0..12}"});
    try expectFields(&sh, arena, "{0x1..0x3}", &.{"{0x1..0x3}"});
    try expectFields(&sh, arena, "{-..a}", &.{"{-..a}"});
    try expectFields(&sh, arena, "{1..a}", &.{"{1..a}"});
}

test "large brace ranges expand in full" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "{1..10001}", &fields);
    try testing.expectEqual(@as(usize, 10001), fields.items.len);
    try testing.expectEqualStrings("10001", fields.items[10000]);

    fields.clearRetainingCapacity();
    try testing.expectError(error.BraceExpansionTooLarge, expandWord(&sh, arena, "{0..4194304}", &fields));
}

test "list values render in full" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const items = try arena.alloc(value.Value, 1000);
    for (items, 0..) |*item, index| item.* = .{ .string = try std.fmt.allocPrint(arena, "item{d}", .{index}) };
    try sh.bindNative("parts", .{ .list = items });

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "$parts", &fields);
    try testing.expectEqual(@as(usize, 1000), fields.items.len);
    try testing.expectEqualStrings("item999", fields.items[999]);

    try sh.setVar("big", .{ .float = 1e300 });
    try testing.expectEqual(@as(usize, 301), (try expandLiteral(&sh, arena, "$big")).len);
}

test "only print reads bare names as variables" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try sh.setVar("status", .{ .string = "dirty" });
    var argv: std.ArrayList([]const u8) = .empty;
    try expandCommand(&sh, arena, &.{ "echo", "git", "status" }, &argv);
    try testing.expectEqualStrings("status", argv.items[2]);

    argv.clearRetainingCapacity();
    try expandCommand(&sh, arena, &.{ "print", "status", "\"status\"" }, &argv);
    try testing.expectEqualStrings("dirty", argv.items[1]);
    try testing.expectEqualStrings("status", argv.items[2]);
}

test "ANSI-C quoting" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try testing.expectEqualStrings("a\tb", try expandLiteral(&sh, arena, "$'a\\tb'"));
    try testing.expectEqualStrings("it's", try expandLiteral(&sh, arena, "$'it\\'s'"));
    try testing.expectEqualStrings("\x07\x08\x1b\x1b\x0c\n\r\x0b\\\"?", try expandLiteral(&sh, arena, "$'\\a\\b\\e\\E\\f\\n\\r\\v\\\\\\\"\\?'"));
    try testing.expectEqualStrings("AA\xc3\xa9\x01\x7f", try expandLiteral(&sh, arena, "$'\\x41\\101\\u00e9\\cA\\c?'"));
    try testing.expectEqualStrings("\xf0\x9f\x98\x80", try expandLiteral(&sh, arena, "$'\\U0001F600'"));
    try testing.expectEqualStrings("\xff", try expandLiteral(&sh, arena, "$'\\777'"));
    try testing.expectEqualStrings("\\xZ\\q", try expandLiteral(&sh, arena, "$'\\xZ\\q'"));
    try testing.expectEqualStrings("a", try expandLiteral(&sh, arena, "$'a\\0b'"));
    // Inside double quotes `$'` is literal, and `$"..."` is a plain string.
    try testing.expectEqualStrings("$'x'", try expandLiteral(&sh, arena, "\"$'x'\""));
    try testing.expectEqualStrings("dq", try expandLiteral(&sh, arena, "$\"dq\""));

    // The decoded text is quoted: no splitting, no globbing.
    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "$'a *\\n'", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("a *\n", fields.items[0]);
}

test "tilde prefixes" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try sh.setEnv("HOME", "/home/me");
    try sh.setEnv("PWD", "/work");
    try sh.setEnv("OLDPWD", "/before");

    try testing.expectEqualStrings("/home/me", try expandLiteral(&sh, arena, "~"));
    try testing.expectEqualStrings("/home/me/x", try expandLiteral(&sh, arena, "~/x"));
    try testing.expectEqualStrings("/work/a", try expandLiteral(&sh, arena, "~+/a"));
    try testing.expectEqualStrings("/before", try expandLiteral(&sh, arena, "~-"));
    try testing.expectEqualStrings(if (os.is_darwin) "/var/root" else "/root", try expandLiteral(&sh, arena, "~root"));
    try testing.expectEqualStrings("~no-such-user-xyz/a", try expandLiteral(&sh, arena, "~no-such-user-xyz/a"));
    try testing.expectEqualStrings("~/x", try expandLiteral(&sh, arena, "\"~\"/x"));
    try testing.expectEqualStrings("~/x", try expandLiteral(&sh, arena, "~\"/x\""));
    try testing.expectEqualStrings("a~", try expandLiteral(&sh, arena, "a~"));
    try testing.expectEqualStrings("/home/me:x", try expandLiteral(&sh, arena, "~:x"));

    // Assignment values expand after `=` and every `:`.
    try testing.expectEqualStrings("/home/me/bin:/home/me/lib", try expandAssignment(&sh, arena, "~/bin:~/lib"));
    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "PATH=~/bin:~", &fields);
    try testing.expectEqualStrings("PATH=/home/me/bin:/home/me", fields.items[0]);
    // Outside an assignment `:` is an ordinary character.
    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "x:~", &fields);
    try testing.expectEqualStrings("x:~", fields.items[0]);

    // HOME with spaces stays one field.
    try sh.setEnv("HOME", "/home/a b");
    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "~", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
}

test "glob options: noglob, nullglob, failglob" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    var fields: std.ArrayList([]const u8) = .empty;
    sh.options.noglob = true;
    try expandWord(&sh, arena, "src/*.zig", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    try testing.expectEqualStrings("src/*.zig", fields.items[0]);
    sh.options.noglob = false;

    fields.clearRetainingCapacity();
    sh.options.nullglob = true;
    try expandWord(&sh, arena, "src/*.no-such-extension", &fields);
    try testing.expectEqual(@as(usize, 0), fields.items.len);
    // `[` alone is not a pattern, so the test command survives nullglob.
    try expandWord(&sh, arena, "[", &fields);
    try testing.expectEqual(@as(usize, 1), fields.items.len);
    sh.options.nullglob = false;

    fields.clearRetainingCapacity();
    sh.options.failglob = true;
    sh.default_err = -1;
    try testing.expectError(error.ExecutionFailed, expandWord(&sh, arena, "src/*.no-such-extension", &fields));
    sh.options.failglob = false;

    // A quoted group is literal, not an extended pattern.
    fields.clearRetainingCapacity();
    try expandWord(&sh, arena, "\"@(a|b)\"", &fields);
    try testing.expectEqualStrings("@(a|b)", fields.items[0]);
}

test "$(< file) reads the file without a command" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    const text = try expandLiteral(&sh, arena, "$(< src/tests.zig)");
    try testing.expect(std.mem.startsWith(u8, text, "//! Aggregates the unit tests."));
    try testing.expect(!std.mem.endsWith(u8, text, "\n"));

    sh.default_err = -1;
    try testing.expectEqualStrings("", try expandLiteral(&sh, arena, "$(< no-such-file-here)"));
    try testing.expectEqual(@as(u8, 1), sh.last_status);
}

test "parameter operators" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    sh.scratch_override = arena;
    try sh.setVar("p", .{ .string = "/a/b/c.tar.gz" });
    try sh.setEnv("HOME", "/home/me");

    const cases = [_][2][]const u8{
        .{ "${p%/*}", "/a/b" },
        .{ "${p%%.*}", "/a/b/c" },
        .{ "${p#*/}", "a/b/c.tar.gz" },
        .{ "${p##*/}", "c.tar.gz" },
        .{ "${p#\"*\"}", "/a/b/c.tar.gz" },
        .{ "${p/b/B}", "/a/B/c.tar.gz" },
        .{ "${p//\\//_}", "_a_b_c.tar.gz" },
        .{ "${p:3:3}", "b/c" },
        .{ "${p: -2}", "gz" },
        .{ "${unset:-$HOME}", "/home/me" },
        .{ "${unset-~}", "/home/me" },
        .{ "${p:+set}", "set" },
        .{ "${#p}", "13" },
        .{ "${p^^}", "/A/B/C.TAR.GZ" },
        .{ "${p@Q}", "'/a/b/c.tar.gz'" },
        .{ "${!p*}", "p" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case[1], try expandLiteral(&sh, arena, case[0]));
    }

    try testing.expectEqualStrings("abc", try expandLiteral(&sh, arena, "${fresh:=abc}"));
    try testing.expectEqualStrings("abc", sh.getVar("fresh").?.string);

    sh.default_err = -1;
    try testing.expectError(error.BadSubstitution, expandLiteral(&sh, arena, "${p;x}"));
    try testing.expectError(error.BadSubstitution, expandLiteral(&sh, arena, "${p:}"));
    try testing.expectError(error.UnboundVariable, expandLiteral(&sh, arena, "${unset:?}"));
    try testing.expectError(error.BadSubstitution, expandLiteral(&sh, arena, "${p:1:-20}"));
}

test "set -u rejects unset parameters outside the default forms" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    sh.default_err = -1;
    sh.options.nounset = true;

    try testing.expectError(error.UnboundVariable, expandLiteral(&sh, arena, "$nope"));
    try testing.expectError(error.UnboundVariable, expandLiteral(&sh, arena, "${nope}"));
    try testing.expectError(error.UnboundVariable, expandLiteral(&sh, arena, "${#nope}"));
    try testing.expectError(error.UnboundVariable, expandLiteral(&sh, arena, "${nope#x}"));
    try testing.expectError(error.UnboundVariable, expandLiteral(&sh, arena, "$1"));
    try testing.expectError(error.UnboundVariable, expandLiteral(&sh, arena, "$!"));
    try testing.expectEqualStrings("d", try expandLiteral(&sh, arena, "${nope-d}"));
    try testing.expectEqualStrings("e", try expandLiteral(&sh, arena, "${nope:-e}"));
    try testing.expectEqualStrings("", try expandLiteral(&sh, arena, "${nope+f}"));
    try testing.expectEqualStrings("", try expandLiteral(&sh, arena, "$@$*"));
    try testing.expectEqualStrings("", try expandLiteral(&sh, arena, "${nope[@]}"));

    try sh.setVar("a", .{ .list = &.{.{ .string = "x" }} });
    try testing.expectError(error.UnboundVariable, expandLiteral(&sh, arena, "${a[3]}"));
    try testing.expectEqualStrings("x", try expandLiteral(&sh, arena, "${a[0]}"));
    try sh.setVar("empty", .{ .list = &.{} });
    try testing.expectEqualStrings("0", try expandLiteral(&sh, arena, "${#empty[@]}"));
    try testing.expectError(error.UnboundVariable, expandLiteral(&sh, arena, "${#nope[@]}"));
}

test "arrays expand by element" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    try sh.setVar("a", .{ .list = &.{ .{ .string = "x y" }, .none, .{ .string = "z" } } });
    try sh.setVar("m", .{ .map = &.{ .{ .key = "k", .value = .{ .string = "v" } }, .{ .key = "j", .value = .{ .string = "w" } } } });

    var fields: std.ArrayList([]const u8) = .empty;
    try expandWord(&sh, arena, "\"${a[@]}\"", &fields);
    try testing.expectEqual(@as(usize, 2), fields.items.len);
    try testing.expectEqualStrings("x y", fields.items[0]);

    try testing.expectEqualStrings("2", try expandLiteral(&sh, arena, "${#a[@]}"));
    try testing.expectEqualStrings("0 2", try expandLiteral(&sh, arena, "${!a[@]}"));
    try testing.expectEqualStrings("z", try expandLiteral(&sh, arena, "${a[-1]}"));
    // Bash: `$a` is element 0, and `$m` is the element keyed 0 (none here).
    try testing.expectEqualStrings("x y", try expandLiteral(&sh, arena, "$a"));
    try testing.expectEqualStrings("", try expandLiteral(&sh, arena, "$m"));
    try testing.expectEqualStrings("v", try expandLiteral(&sh, arena, "${m[k]}"));
    try testing.expectEqualStrings("k j", try expandLiteral(&sh, arena, "${!m[@]}"));
    try testing.expectEqualStrings("x z", try expandLiteral(&sh, arena, "${a[@]% *}"));
    try testing.expectEqualStrings("3", try expandLiteral(&sh, arena, "$(( ${#a[@]} + 1 ))"));

    sh.current_line = 12;
    try testing.expectEqualStrings("12", try expandLiteral(&sh, arena, "$LINENO"));
}

test "literal runs keep escapes, separators and patterns apart" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try sh.setVar("v", .{ .string = "a\\b" });
    try sh.setVar("p", .{ .string = "sr@(c)" });
    try expectFields(&sh, arena, "$v", &.{"a\\b"});
    try expectFields(&sh, arena, "ab\"c d\"e\\*f", &.{"abc de*f"});
    try expectFields(&sh, arena, "${u:-ab cd}ef", &.{ "ab", "cdef" });
    try expectFields(&sh, arena, "sr[c]", &.{"src"});
    try expectFields(&sh, arena, "sr?", &.{"src"});
    try expectFields(&sh, arena, "$p", &.{"src"});
    try expectFields(&sh, arena, "\"$p\"", &.{"sr@(c)"});
    try testing.expectEqualStrings("a\\\"$b", try expandHereDoc(&sh, arena, "a\\\"\\$b"));
    try testing.expectEqualStrings("a\"$b", try expandLiteral(&sh, arena, "\"a\\\"\\$b\""));
    try testing.expectEqualStrings("\\a\\*b*", try expandPattern(&sh, arena, "\"a*\"b*"));
}

test "simple words keep every rule of the general path" {
    var sh = try testShell();
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try sh.setEnv("HOME", "/h");
    try sh.setVar("two", .{ .string = "a  b" });
    try sh.setVar("star", .{ .string = "sr?" });
    try sh.setVar("empty", .{ .string = "" });
    try sh.setVar("arr", .{ .list = &.{ .{ .string = "x y" }, .{ .string = "z" } } });
    try sh.bindNative("native", .{ .list = &.{ .{ .string = "x y" }, .{ .string = "z" } } });
    try sh.setNameref("ref", "two");

    // Variables: quoted is one field, unquoted is split and globbed.
    try expectFields(&sh, arena, "$two", &.{ "a", "b" });
    try expectFields(&sh, arena, "\"$two\"", &.{"a  b"});
    try expectFields(&sh, arena, "$star", &.{"src"});
    try expectFields(&sh, arena, "\"$star\"", &.{"sr?"});
    try expectFields(&sh, arena, "$empty", &.{});
    try expectFields(&sh, arena, "\"$empty\"", &.{""});
    try expectFields(&sh, arena, "$missing", &.{});
    try expectFields(&sh, arena, "\"$missing\"", &.{""});
    try expectFields(&sh, arena, "\"$ref\"", &.{"a  b"});
    try expectFields(&sh, arena, "\"$arr\"", &.{"x y"});
    try expectFields(&sh, arena, "\"$native\"", &.{"x y z"});
    try testing.expectEqualStrings("x y z", try expandLiteral(&sh, arena, "$native"));
    sh.current_line = 7;
    try expectFields(&sh, arena, "$LINENO", &.{"7"});
    try sh.setVar("IFS", .{ .string = "7" });
    try expectFields(&sh, arena, "a$LINENO", &.{"a"});
    _ = sh.unsetVar("IFS");

    // Words that look literal but are not, and the ones that are.
    try expectFields(&sh, arena, "~", &.{"/h"});
    try expectFields(&sh, arena, "x=~", &.{"x=/h"});
    try expectFields(&sh, arena, "{a,b}", &.{ "a", "b" });
    try expectFields(&sh, arena, "sr[c]", &.{"src"});
    try expectFields(&sh, arena, "sr@(c)", &.{"src"});
    try expectFields(&sh, arena, "\"a\"b\"", &.{"ab"});
    try expectFields(&sh, arena, "'a'b'", &.{"ab"});
    try expectFields(&sh, arena, "'a'\\''b'", &.{"a'b"});
    try expectFields(&sh, arena, "\"\"", &.{""});
    try expectFields(&sh, arena, "'~ {a,b} $two *'", &.{"~ {a,b} $two *"});
    try expectFields(&sh, arena, "\"~ {a,b} *\"", &.{"~ {a,b} *"});
    try expectFields(&sh, arena, "[", &.{"["});
    try expectFields(&sh, arena, "]", &.{"]"});

    sh.options.nounset = true;
    sh.default_err = -1;
    var fields: std.ArrayList([]const u8) = .empty;
    try testing.expectError(error.UnboundVariable, expandWord(&sh, arena, "\"$missing\"", &fields));
    try testing.expectError(error.UnboundVariable, expandWord(&sh, arena, "$missing", &fields));
    try testing.expectError(error.UnboundVariable, expandAssignment(&sh, arena, "$missing"));
}

test {
    _ = @import("expand/scan.zig");
    _ = @import("expand/brace.zig");
    _ = @import("expand/param_syntax.zig");
    _ = @import("expand/fields.zig");
    _ = @import("expand/substitute.zig");
    _ = @import("expand/param.zig");
}

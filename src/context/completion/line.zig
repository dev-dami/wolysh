//! Reads the typed line: which command, which word, and what quotes are open.

const std = @import("std");
const validName = @import("../../base/names.zig").validName;
const candidates_mod = @import("candidates.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

const eql = candidates_mod.eql;
const contains = candidates_mod.contains;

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

pub fn isBlankByte(c: u8) bool {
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
pub fn openQuote(raw: []const u8) ?u8 {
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

pub fn isAssignment(word: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    return eq > 0 and validName(word[0..eq]);
}

const CommandPosition = struct {
    index: ?usize,
    prefix_option: @FieldType(Context, "prefix_option") = null,
};

/// The command is the first word that is not an assignment, a prefix such
/// as `sudo`, or an option of that prefix (and its value). When the words
/// end on a prefix's option that wants a value, that option is reported.
fn findCommand(words: []const []const u8) CommandPosition {
    var prefix: ?[]const u8 = null;
    var pending_option: ?[]const u8 = null;
    for (words, 0..) |word, index| {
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
        return .{ .index = index };
    }
    if (pending_option) |option| return .{ .index = null, .prefix_option = .{ .prefix = prefix.?, .option = option } };
    return .{ .index = null };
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
    const command = findCommand(words.items[0..cword.?]);

    return .{
        .words = words.items,
        .cword = cword.?,
        .start = start,
        .raw = raw,
        .word = try dequote(arena, raw),
        .command_index = command.index,
        .prefix_option = command.prefix_option,
        .redirect = redirect,
        .line_start = line_start,
        .line_end = @max(line_end, cursor),
    };
}

// --- entry point ----------------------------------------------------------------------

pub fn hasUnquotedGlob(word: []const u8) bool {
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

/// Index of a trailing `$name` reference in `raw`, if the word ends in one.
pub fn variableReference(raw: []const u8) ?usize {
    const dollar = std.mem.lastIndexOfScalar(u8, raw, '$') orelse return null;
    if (dollar > 0 and raw[dollar - 1] == '\\') return null;
    if (openQuote(raw[0..dollar]) == '\'') return null;
    for (raw[dollar + 1 ..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    }
    return dollar;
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

//! The glob preview the line editor shows right of the line: how many paths
//! the word under the cursor would expand to (`→ 12 files`, `→ no match`).
//!
//! The editor redraws on every key, so everything here is bounded: counting
//! stops at `count_limit` (shown as `1000+`), patterns with `**` are not
//! previewed (a recursive walk can be unbounded) and neither are patterns
//! under a network file system, where a listing can block the prompt. Only a
//! word in argument position is previewed; as the first word of a command,
//! `*` is not a glob the user is about to run.

const std = @import("std");
const linux = std.os.linux;
const glob = @import("../glob.zig");
const fs = @import("../fs.zig");

/// Counting stops after this many matches.
pub const count_limit = 1000;

pub const Word = struct { start: usize, end: usize };

fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t';
}

/// True for a character that ends a word when it is not quoted or escaped:
/// the blanks, a newline, and the shell operators that separate commands.
fn endsWord(c: u8) bool {
    return isBlank(c) or switch (c) {
        '\n', ';', '&', '|', '(', ')', '<', '>' => true,
        else => false,
    };
}

fn isExtOpener(c: u8) bool {
    return c == '?' or c == '*' or c == '+' or c == '@' or c == '!';
}

/// The shell word around `cursor` (quotes and backslashes kept), or null when
/// the cursor is not on one. The word stops at an unquoted, unescaped blank,
/// newline or operator, so `ls *.txt;` previews `*.txt`. Parentheses belong to
/// the word while they make up an extended pattern (`@(a|b)*`), as the expander
/// reads them.
pub fn wordAt(line: []const u8, cursor: usize) ?Word {
    var start: usize = 0;
    var i: usize = 0;
    var quote: u8 = 0;
    var depth: usize = 0;
    var in_word = false;
    while (i < line.len) {
        const c = line[i];
        if (quote == 0 and c == '(' and (depth > 0 or (i > 0 and isExtOpener(line[i - 1])))) {
            depth += 1;
        } else if (quote == 0 and c == ')' and depth > 0) {
            depth -= 1;
        } else if (quote == 0 and depth == 0 and endsWord(c)) {
            if (in_word and cursor >= start and cursor <= i) return .{ .start = start, .end = i };
            in_word = false;
            i += 1;
            continue;
        }
        if (!in_word) {
            in_word = true;
            start = i;
        }
        if (c == '\\' and quote != '\'') {
            i += 2;
            continue;
        }
        if (quote != 0) {
            if (c == quote) quote = 0;
        } else if (c == '\'' or c == '"') {
            quote = c;
        }
        i += 1;
    }
    if (in_word and cursor >= start) return .{ .start = start, .end = line.len };
    return null;
}

/// True when the word starting at `start` is an argument, not the first word
/// of a command.
pub fn isArgument(line: []const u8, start: usize) bool {
    var i = start;
    while (i > 0 and isBlank(line[i - 1])) i -= 1;
    if (i == 0) return false;
    return switch (line[i - 1]) {
        '|', ';', '&', '(', '{', '\n', '`' => false,
        else => true,
    };
}

/// Turns the word into a glob pattern: quotes are removed and the
/// metacharacters they protected are backslash-escaped, as the expander
/// does. Null when the word needs more than a glob (variables, command
/// substitution, braces, `~`, `**`) or has no unquoted metacharacter.
pub fn patternOf(arena: std.mem.Allocator, word: []const u8) ?[]const u8 {
    if (word.len == 0 or word[0] == '~') return null;
    var out: std.ArrayList(u8) = .empty;
    var quote: u8 = 0;
    var i: usize = 0;
    while (i < word.len) : (i += 1) {
        const c = word[i];
        if (quote == '\'') {
            if (c == '\'') {
                quote = 0;
            } else {
                escapeInto(arena, &out, c) orelse return null;
            }
            continue;
        }
        if (c == '$' or c == '`') return null;
        if (quote == '"') {
            if (c == '"') {
                quote = 0;
            } else if (c == '\\' and i + 1 < word.len) {
                // Inside double quotes the shell drops the backslash only
                // before `$`, a backtick, `"`, `\` and a newline (expand.zig's
                // `scanDouble`); before anything else it is a literal one, so
                // `"a\q"*` matches `a\q.txt` and not `aq.txt`.
                switch (word[i + 1]) {
                    '$', '"', '\\', '`' => {
                        i += 1;
                        escapeInto(arena, &out, word[i]) orelse return null;
                    },
                    // A line continuation: the pair is not part of the word.
                    '\n' => i += 1,
                    else => escapeInto(arena, &out, c) orelse return null,
                }
            } else {
                escapeInto(arena, &out, c) orelse return null;
            }
            continue;
        }
        switch (c) {
            '\'', '"' => quote = c,
            '\\' => {
                if (i + 1 >= word.len) return null;
                i += 1;
                escapeInto(arena, &out, word[i]) orelse return null;
            },
            '{', '}', '<', '>' => return null,
            else => out.append(arena, c) catch return null,
        }
    }
    if (quote != 0) return null;
    const pattern = out.items;
    if (std.mem.indexOf(u8, pattern, "**") != null) return null;
    if (!glob.hasMeta(pattern)) return null;
    return pattern;
}

fn escapeInto(arena: std.mem.Allocator, out: *std.ArrayList(u8), c: u8) ?void {
    if (std.mem.indexOfScalar(u8, "*?[]\\!+@()", c) != null) out.append(arena, '\\') catch return null;
    out.append(arena, c) catch return null;
}

/// The file systems whose listings may block: NFS, SMB, CIFS, 9P, AFS,
/// Ceph, FUSE (sshfs and friends) and Lustre.
fn isNetworkType(f_type: u64) bool {
    return switch (f_type) {
        0x6969, 0x517B, 0xFF534D42, 0xFE534D42, 0x01021997, 0x5346414F, 0x00C36400, 0x65735546, 0x0BD00BD0 => true,
        else => false,
    };
}

/// True when the directory the pattern starts walking from is on a network
/// file system.
pub fn onNetwork(arena: std.mem.Allocator, pattern: []const u8) bool {
    var end: usize = 0;
    var i: usize = 0;
    while (i < pattern.len) : (i += 1) {
        switch (pattern[i]) {
            '*', '?', '[', '\\', '+', '@', '!' => break,
            '/' => end = i,
            else => {},
        }
    }
    const base: []const u8 = if (pattern.len > 0 and pattern[0] == '/') pattern[0..@max(end, 1)] else if (end > 0) pattern[0..end] else ".";
    const z = arena.dupeZ(u8, base) catch return true;
    var buf: [15]u64 = undefined;
    const rc = linux.syscall2(.statfs, @intFromPtr(z.ptr), @intFromPtr(&buf));
    if (linux.errno(rc) != .SUCCESS) return false;
    return isNetworkType(buf[0]);
}

/// Most directory entries one preview reads, and most directories it opens.
/// The cap is on the walk, not on the matches: `*.unlikely` in a directory
/// of a million files matches nothing and would still read them all.
pub const max_entries = 5000;
pub const max_dirs = 64;

fn skipNetworkDir(dir: [:0]const u8) bool {
    var buf: [15]u64 = undefined;
    const rc = linux.syscall2(.statfs, @intFromPtr(dir.ptr), @intFromPtr(&buf));
    if (linux.errno(rc) != .SUCCESS) return false;
    return isNetworkType(buf[0]);
}

/// The shell options the real expansion reads (`src/expand.zig`), so the
/// preview counts what pressing Enter would expand to.
pub const Opts = struct {
    dotglob: bool = false,
    nocaseglob: bool = false,
    extglob: bool = true,
};

/// How many paths `pattern` matches, capped at `count_limit + 1` and bounded
/// by `budget` (a fresh `glob.Budget` made with `newBudget`); every directory
/// is checked for a network file system before it is read.
pub fn countBounded(arena: std.mem.Allocator, pattern: []const u8, budget: *glob.Budget, opts: Opts) usize {
    var out: std.ArrayList([]const u8) = .empty;
    _ = glob.globWith(arena, pattern, &out, .{ .dotglob = opts.dotglob, .nocase = opts.nocaseglob, .extglob = opts.extglob, .globstar = false, .limit = count_limit + 1, .budget = budget }) catch return 0;
    return out.items.len;
}

pub fn newBudget() glob.Budget {
    return .{ .max_entries = max_entries, .max_dirs = max_dirs, .skip_dir = skipNetworkDir };
}

/// How many paths `pattern` matches, capped at `count_limit + 1`.
pub fn count(arena: std.mem.Allocator, pattern: []const u8, opts: Opts) usize {
    var budget = newBudget();
    return countBounded(arena, pattern, &budget, opts);
}

/// The hint text for the word under `cursor`, written into `buf`, or null
/// when there is nothing to preview.
pub fn hint(arena: std.mem.Allocator, buf: []u8, line: []const u8, cursor: usize, opts: Opts) ?[]const u8 {
    const word = wordAt(line, cursor) orelse return null;
    if (!isArgument(line, word.start)) return null;
    const pattern = patternOf(arena, line[word.start..word.end]) orelse return null;
    // With extglob off `+(a)`, `@(a|b)` and `!(a)` lose their only
    // metacharacter, so the expander leaves the word as typed and there is
    // nothing to count. `?(a)` and `*(a)` keep a live `?`/`*`.
    if (!glob.hasMetaOpts(pattern, opts.extglob)) return null;
    if (onNetwork(arena, pattern)) return null;
    var budget = newBudget();
    const n = countBounded(arena, pattern, &budget, opts);
    // A walk cut short only knows a lower bound: say so, or say nothing.
    if (budget.truncated) {
        if (n == 0) return null;
        return std.fmt.bufPrint(buf, "  → many", .{}) catch null;
    }
    if (n == 0) return std.fmt.bufPrint(buf, "  → no match", .{}) catch null;
    if (n > count_limit) return std.fmt.bufPrint(buf, "  → {d}+ files", .{count_limit}) catch null;
    return std.fmt.bufPrint(buf, "  → {d} {s}", .{ n, if (n == 1) "file" else "files" }) catch null;
}

const testing = std.testing;

test "the word under the cursor" {
    const w = wordAt("ls *.zig -l", 4).?;
    try testing.expectEqualStrings("*.zig", "ls *.zig -l"[w.start..w.end]);
    try testing.expect(wordAt("ls  ", 3) == null);
    const q = wordAt("echo \"a b\"* x", 11).?;
    try testing.expectEqualStrings("\"a b\"*", "echo \"a b\"* x"[q.start..q.end]);
}

test "the word stops at an unquoted operator" {
    const line = "ls *.txt;";
    const before = wordAt(line, 8).?;
    try testing.expectEqualStrings("*.txt", line[before.start..before.end]);
    // After the separator there is no word yet.
    try testing.expect(wordAt(line, 9) == null);

    const ops = [_]u8{ ';', '&', '|', '(', ')', '<', '>' };
    for (ops) |op| {
        var buf: [32]u8 = undefined;
        const l = try std.fmt.bufPrint(&buf, "ls *.txt{c}", .{op});
        // The cursor sits before the operator, where the user still types.
        const word = wordAt(l, l.len - 1).?;
        try testing.expectEqualStrings("*.txt", l[word.start..word.end]);
        try testing.expectEqual(op, l[word.end]);
        // An operator ends the word and starts nothing: `)` closes a group
        // the preview has no word for.
        var group: [32]u8 = undefined;
        const g = try std.fmt.bufPrint(&group, "({s})", .{l[3 .. l.len - 1]});
        const inner = wordAt(g, g.len - 1).?;
        try testing.expectEqualStrings("*.txt", g[inner.start..inner.end]);
    }

    // A quoted or escaped operator stays inside the word.
    const quoted = "ls \"a;b\"*";
    const qw = wordAt(quoted, quoted.len).?;
    try testing.expectEqualStrings("\"a;b\"*", quoted[qw.start..qw.end]);
    const escaped = "ls a\\;b*";
    const ew = wordAt(escaped, escaped.len).?;
    try testing.expectEqualStrings("a\\;b*", escaped[ew.start..ew.end]);
    // Nesting a group keeps the pattern intact.
    const nested = "echo $(ls *.txt)";
    const nw = wordAt(nested, 12).?;
    try testing.expectEqualStrings("*.txt", nested[nw.start..nw.end]);
    // An extended pattern keeps the parentheses, which are not separators
    // when they carry an operator.
    const ext = "ls @(a|b)*";
    const xw = wordAt(ext, ext.len).?;
    try testing.expectEqualStrings("@(a|b)*", ext[xw.start..xw.end]);
}

test "only arguments are previewed" {
    try testing.expect(!isArgument("*.zig", 0));
    try testing.expect(isArgument("ls *.zig", 3));
    try testing.expect(!isArgument("ls | *.zig", 5));
    try testing.expect(!isArgument("true && *.zig", 8));
}

test "patterns come from unquoted metacharacters only" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("*.zig", patternOf(arena, "*.zig").?);
    try testing.expectEqualStrings("a b*", patternOf(arena, "\"a b\"*").?);
    try testing.expectEqualStrings("a\\*b*", patternOf(arena, "\"a*b\"*").?);
    try testing.expect(patternOf(arena, "'*.zig'") == null);
    try testing.expect(patternOf(arena, "\"*\"") == null);
    try testing.expect(patternOf(arena, "plain") == null);
    try testing.expect(patternOf(arena, "$HOME/*") == null);
    try testing.expect(patternOf(arena, "src/**/*.zig") == null);
    try testing.expect(patternOf(arena, "[ab") == null);
    try testing.expect(patternOf(arena, "[ab]x") != null);
}

test "double quotes drop the backslash only before a special character" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Before `q` the backslash is literal, as in expand.zig's `scanDouble`:
    // the pattern needs a name with a real `\q` in it.
    try testing.expectEqualStrings("a\\\\q*", patternOf(arena, "\"a\\q\"*").?);
    // Before a metacharacter of the quoted text it stays literal too, and the
    // metacharacter stays escaped: a literal `\` then a quoted `*`.
    try testing.expectEqualStrings("a\\\\\\*x*", patternOf(arena, "\"a\\*x\"*").?);
    // The characters the shell does escape lose the backslash.
    try testing.expectEqualStrings("a\\\\b*", patternOf(arena, "\"a\\\\b\"*").?);
    try testing.expectEqualStrings("a\"b*", patternOf(arena, "\"a\\\"b\"*").?);
    try testing.expectEqualStrings("a`b*", patternOf(arena, "\"a\\`b\"*").?);
    // A backslash-newline pair is a line continuation: it leaves nothing.
    try testing.expectEqualStrings("ab*", patternOf(arena, "\"a\\\nb\"*").?);
}

/// A scratch directory with `files` empty files named `<stem><n>.txt`.
fn fixture(buf: []u8, files: usize, stem: []const u8) ![:0]const u8 {
    const dir = try std.fmt.bufPrintZ(buf, "/tmp/wsh-globhint-test-{d}", .{linux.getpid()});
    _ = linux.mkdir(dir.ptr, 0o700);
    var i: usize = 0;
    while (i < files) : (i += 1) {
        var name: [160]u8 = undefined;
        const file = try std.fmt.bufPrintZ(&name, "{s}/{s}{d}.txt", .{ dir, stem, i });
        try testing.expect(fs.writeFile(file, ""));
    }
    return dir;
}

fn cleanup(dir: [:0]const u8, files: usize, stem: []const u8) void {
    var i: usize = 0;
    while (i < files) : (i += 1) {
        var name: [160]u8 = undefined;
        const file = std.fmt.bufPrintZ(&name, "{s}/{s}{d}.txt", .{ dir, stem, i }) catch continue;
        _ = fs.removeFile(file);
    }
    _ = linux.rmdir(dir.ptr);
}

test "counting matches and the hint text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir_buf: [128]u8 = undefined;
    const dir = try fixture(&dir_buf, 5, "f");
    defer cleanup(dir, 5, "f");

    const all = try std.fmt.allocPrint(arena, "{s}/f*.txt", .{dir});
    try testing.expectEqual(@as(usize, 5), count(arena, all, .{}));
    const none = try std.fmt.allocPrint(arena, "{s}/g*", .{dir});
    try testing.expectEqual(@as(usize, 0), count(arena, none, .{}));
    var buf: [64]u8 = undefined;
    const line = try std.fmt.allocPrint(arena, "ls {s}/f*.txt", .{dir});
    try testing.expectEqualStrings("  → 5 files", hint(arena, &buf, line, line.len, .{}).?);
    const one = try std.fmt.allocPrint(arena, "ls {s}/f[0-0]*", .{dir});
    try testing.expectEqualStrings("  → 1 file", hint(arena, &buf, one, one.len, .{}).?);
    // A separator right after the word does not hide its preview.
    const ended = try std.fmt.allocPrint(arena, "ls {s}/f*.txt;", .{dir});
    try testing.expectEqualStrings("  → 5 files", hint(arena, &buf, ended, ended.len - 1, .{}).?);
    const miss = try std.fmt.allocPrint(arena, "ls {s}/g*", .{dir});
    try testing.expectEqualStrings("  → no match", hint(arena, &buf, miss, miss.len, .{}).?);
    try testing.expect(hint(arena, &buf, "ls plain", 8, .{}) == null);
    try testing.expect(hint(arena, &buf, "ls *", 0, .{}) == null);
}

test "a backslash kept inside double quotes reaches the file" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir_buf: [128]u8 = undefined;
    const dir = try std.fmt.bufPrintZ(&dir_buf, "/tmp/wsh-globhint-bs-{d}", .{linux.getpid()});
    _ = linux.mkdir(dir.ptr, 0o700);
    defer _ = linux.rmdir(dir.ptr);
    // `a\q.txt` next to `aq.txt`: `"a\q"*` names only the first one.
    var name_buf: [160]u8 = undefined;
    const backslashed = try std.fmt.bufPrintZ(&name_buf, "{s}/a\\q.txt", .{dir});
    try testing.expect(fs.writeFile(backslashed, ""));
    defer _ = fs.removeFile(backslashed);
    var plain_buf: [160]u8 = undefined;
    const plain = try std.fmt.bufPrintZ(&plain_buf, "{s}/aq.txt", .{dir});
    try testing.expect(fs.writeFile(plain, ""));
    defer _ = fs.removeFile(plain);

    var buf: [64]u8 = undefined;
    const line = try std.fmt.allocPrint(arena, "ls {s}/\"a\\q\"*", .{dir});
    try testing.expectEqualStrings("  → 1 file", hint(arena, &buf, line, line.len, .{}).?);
    // The plain name is reached without the backslash.
    const loose = try std.fmt.allocPrint(arena, "ls {s}/aq*", .{dir});
    try testing.expectEqualStrings("  → 1 file", hint(arena, &buf, loose, loose.len, .{}).?);
}

test "the preview follows dotglob, nocaseglob and extglob" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir_buf: [128]u8 = undefined;
    const dir = try fixture(&dir_buf, 3, ".h");
    defer cleanup(dir, 3, ".h");

    // Only dot files exist: `*.txt` skips them unless dotglob is on.
    const star = try std.fmt.allocPrint(arena, "{s}/*.txt", .{dir});
    try testing.expectEqual(@as(usize, 0), count(arena, star, .{}));
    try testing.expectEqual(@as(usize, 3), count(arena, star, .{ .dotglob = true }));
    // The names are lower case: `.TXT` matches only under nocaseglob.
    const upper = try std.fmt.allocPrint(arena, "{s}/.h*.TXT", .{dir});
    try testing.expectEqual(@as(usize, 0), count(arena, upper, .{}));
    try testing.expectEqual(@as(usize, 3), count(arena, upper, .{ .nocaseglob = true }));
    // Every operator groups under extglob and is literal without it, as the
    // expander leaves the word alone. `+(`, `@(` and `!(` then hold no
    // metacharacter at all, so the word is not a glob and gets no preview;
    // `?(` and `*(` keep a live `?`/`*` and show the glob that matches nothing.
    const ops = [_]u8{ '?', '*', '+', '@', '!' };
    for (ops) |op| {
        const pat = try std.fmt.allocPrint(arena, "{s}/.h{c}(0|1).txt", .{ dir, op });
        try testing.expectEqual(@as(usize, 0), count(arena, pat, .{ .extglob = false }));
        const line = try std.fmt.allocPrint(arena, "ls {s}", .{pat});
        var buf: [64]u8 = undefined;
        const off = hint(arena, &buf, line, line.len, .{ .extglob = false });
        if (op == '?' or op == '*') {
            try testing.expectEqualStrings("  → no match", off.?);
        } else {
            try testing.expect(off == null);
        }
        // Under extglob the group repeats: `?(0|1)`, `*(0|1)`, `+(0|1)` and
        // `@(0|1)` reach the two names, and `!(0|1)` keeps the third.
        try testing.expectEqual(if (op == '!') @as(usize, 1) else @as(usize, 2), count(arena, pat, .{}));
    }
}

test "the count stops at the cap" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir_buf: [128]u8 = undefined;
    const total = count_limit + 20;
    const dir = try fixture(&dir_buf, total, "c");
    defer cleanup(dir, total, "c");

    const pattern = try std.fmt.allocPrint(arena, "{s}/c*", .{dir});
    try testing.expectEqual(@as(usize, count_limit + 1), count(arena, pattern, .{}));
    var buf: [64]u8 = undefined;
    const line = try std.fmt.allocPrint(arena, "ls {s}/c*", .{dir});
    try testing.expectEqualStrings("  → 1000+ files", hint(arena, &buf, line, line.len, .{}).?);
}

test "the walk is bounded, not only the matches" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir_buf: [128]u8 = undefined;
    const total = 20_000;
    const dir = try fixture(&dir_buf, total, "u");
    defer cleanup(dir, total, "u");

    // Nothing matches, so only the traversal cap stops the walk.
    const pattern = try std.fmt.allocPrint(arena, "{s}/*.unlikely", .{dir});
    var budget = newBudget();
    try testing.expectEqual(@as(usize, 0), countBounded(arena, pattern, &budget, .{}));
    try testing.expect(budget.truncated);
    try testing.expect(budget.entries <= max_entries);
    // The literal path components each count as a directory too.
    try testing.expect(budget.dirs <= 8);
    // Cut short with nothing found: no hint at all, not "no match".
    var buf: [64]u8 = undefined;
    const line = try std.fmt.allocPrint(arena, "ls {s}/*.unlikely", .{dir});
    try testing.expect(hint(arena, &buf, line, line.len, .{}) == null);
    // Matches found before the cap are reported as many.
    const some = try std.fmt.allocPrint(arena, "ls {s}/u1*", .{dir});
    try testing.expect(hint(arena, &buf, some, some.len, .{}) != null);
}

fn skipAll(_: [:0]const u8) bool {
    return true;
}

test "the matcher budget stops the preview walk" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir_buf: [128]u8 = undefined;
    const dir = try fixture(&dir_buf, 3, "m");
    defer cleanup(dir, 3, "m");

    const pattern = try std.fmt.allocPrint(arena, "{s}/m*.txt", .{dir});
    // With no matching steps left nothing matches, and the count is a lower
    // bound rather than a "no match" the preview would state as fact.
    var budget: glob.Budget = .{ .max_entries = max_entries, .max_dirs = max_dirs, .max_steps = 1 };
    try testing.expectEqual(@as(usize, 0), countBounded(arena, pattern, &budget, .{}));
    try testing.expect(budget.truncated);
    try testing.expect(budget.steps > 1);
    // The default budget is far above what a plain pattern needs.
    var fresh = newBudget();
    try testing.expectEqual(@as(usize, 3), countBounded(arena, pattern, &fresh, .{}));
    try testing.expect(!fresh.truncated);
}

test "a directory the skip hook refuses is not listed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var dir_buf: [128]u8 = undefined;
    const dir = try fixture(&dir_buf, 3, "s");
    defer cleanup(dir, 3, "s");

    const pattern = try std.fmt.allocPrint(arena, "{s}/s*", .{dir});
    var budget: glob.Budget = .{ .max_entries = max_entries, .max_dirs = max_dirs, .skip_dir = skipAll };
    try testing.expectEqual(@as(usize, 0), countBounded(arena, pattern, &budget, .{}));
    try testing.expectEqual(@as(usize, 0), budget.entries);
    try testing.expect(budget.truncated);
}

test "a pattern fanning out over directories stops at the directory cap" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var root_buf: [128]u8 = undefined;
    const root = try std.fmt.bufPrintZ(&root_buf, "/tmp/wsh-globhint-fan-{d}", .{linux.getpid()});
    _ = linux.mkdir(root.ptr, 0o700);
    defer _ = linux.rmdir(root.ptr);
    const subdirs = max_dirs + 20;
    var i: usize = 0;
    while (i < subdirs) : (i += 1) {
        var name: [160]u8 = undefined;
        _ = linux.mkdir((try std.fmt.bufPrintZ(&name, "{s}/d{d}", .{ root, i })).ptr, 0o700);
    }
    defer {
        var j: usize = 0;
        while (j < subdirs) : (j += 1) {
            var name: [160]u8 = undefined;
            const path = std.fmt.bufPrintZ(&name, "{s}/d{d}", .{ root, j }) catch continue;
            _ = linux.rmdir(path.ptr);
        }
    }

    const pattern = try std.fmt.allocPrint(arena, "{s}/*/*.x", .{root});
    var budget = newBudget();
    _ = countBounded(arena, pattern, &budget, .{});
    try testing.expect(budget.truncated);
    try testing.expect(budget.dirs <= max_dirs);
}

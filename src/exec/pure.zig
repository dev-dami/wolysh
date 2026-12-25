//! Which command substitutions can run in the shell itself. A body qualifies
//! when all it can do is print and set a status, so that nobody can tell it
//! did not have a process of its own. Anything not known to be safe is not.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const ast = @import("../lang/ast.zig");
const builtins = @import("builtin.zig");
const expression = @import("expression.zig");
const parser_mod = @import("../lang/parser.zig");
const shellmod = @import("../shell/shell.zig");
const special_vars = @import("../shell/special_vars.zig");

const Shell = shellmod.Shell;

const names = std.StaticStringMap(void).initComptime(.{
    .{ "echo", {} }, .{ "printf", {} }, .{ "pwd", {} }, .{ "true", {} }, .{ "false", {} }, .{ ":", {} },
});

/// The statements of `src` when they are safe to run without a fork, else
/// null. A body that does not parse is left for the child to report.
pub fn statements(sh: *const Shell, arena: std.mem.Allocator, src: []const u8) ?[]const ast.Stmt {
    if (!shellAllows(sh)) return null;
    const text = std.mem.trimStart(u8, src, " \t\r\n");
    const end = std.mem.indexOfAny(u8, text, " \t\r\n;&|") orelse text.len;
    if (!names.has(text[0..end])) return null;
    // The parser itself warns about an unfinished here-document, and the
    // child would warn again.
    if (std.mem.indexOf(u8, text, "<<") != null) return null;

    var parser = parser_mod.Parser.initAt(arena, src, 1);
    const program = parser.parseProgram() catch return null;
    for (program.stmts) |stmt| {
        const chain = switch (stmt) {
            .pipeline => |chain| chain,
            else => return null,
        };
        if (!linkIsPure(sh, chain)) return null;
        for (chain.links) |link| if (!linkIsPure(sh, link.pipeline)) return null;
    }
    return program.stmts;
}

/// Settings under which even `$(echo hi)` does more than print.
fn shellAllows(sh: *const Shell) bool {
    const options = sh.options;
    if (options.xtrace or options.noexec) return false;
    if (options.errexit and options.inherit_errexit) return false;
    if (options.errtrace and sh.getTrap(Shell.err_trap) != null) return false;
    // The trap runs for a substitution's child as for any other.
    if (sh.getTrap(@intFromEnum(linux.SIG.CHLD)) != null) return false;
    // A reference to `a[i=5]` assigns when it is read.
    return sh.nameref_count == 0;
}

fn linkIsPure(sh: *const Shell, link: ast.Pipeline) bool {
    if (link.background or link.negate or link.time != .none or link.commands.len != 1) return false;
    const cmd = link.commands[0];
    if (cmd.subshell != null or cmd.group != null or cmd.compound != null or cmd.coproc != null) return false;
    if (cmd.redirects.len != 0 or cmd.assigns.len != 0 or cmd.words.len == 0) return false;

    const name = cmd.words[0];
    if (!names.has(name) or builtins.lookup(name) == null) return false;
    if (sh.getFunc(name) != null or sh.getAlias(name) != null) return false;
    if (expression.misuse(cmd.words) != null) return false;
    // `printf -v name` assigns, and an expansion could turn out to be `-v`.
    if (std.mem.eql(u8, name, "printf") and (cmd.words.len < 2 or !startsPlainly(cmd.words[1]))) return false;
    for (cmd.words[1..]) |word| if (!wordIsPure(sh, word)) return false;
    return true;
}

/// Whether a word is sure to expand to one that does not begin with `-`.
fn startsPlainly(word: []const u8) bool {
    if (word.len == 0) return false;
    const text = if (word[0] == '"' or word[0] == '\'') word[1..] else word;
    if (text.len == 0) return false;
    return std.mem.indexOfScalar(u8, "-$\\\"'", text[0]) == null;
}

/// Whether expanding `word` only reads variables: no assignment, no process,
/// no directory listing (a glob over `/dev/fd` or `/proc/self` would show the
/// shell's own files) and no error.
fn wordIsPure(sh: *const Shell, word: []const u8) bool {
    var quoted = false;
    var i: usize = 0;
    while (i < word.len) {
        switch (word[i]) {
            '"' => quoted = !quoted,
            '\\' => i += 1,
            '`' => return false,
            '$' => {
                i = parameterEnd(sh, word, i + 1, quoted) orelse return false;
                continue;
            },
            '\'' => if (!quoted) {
                i = std.mem.indexOfScalarPos(u8, word, i + 1, '\'') orelse return false;
            },
            'a'...'z', 'A'...'Z', '0'...'9', '_', '.', '/', ',', ':', '+', '-', '=', '%', '@', '^', '#' => {},
            else => if (!quoted) return false,
        }
        i += 1;
    }
    return !quoted;
}

/// Where the parameter after a `$` ends, or null when reading it may do more
/// than give text.
fn parameterEnd(sh: *const Shell, word: []const u8, start: usize, quoted: bool) ?usize {
    if (start >= word.len) return null;
    const braced = word[start] == '{';
    const first = if (braced) start + 1 else start;
    var end = first;
    while (end < word.len and (std.ascii.isAlphanumeric(word[end]) or word[end] == '_')) end += 1;
    if (end == first) {
        // The status, the argument count and the process ID are only digits.
        return if (!braced and std.mem.indexOfScalar(u8, "?#$", word[first]) != null) first + 1 else null;
    }
    if (std.ascii.isDigit(word[first])) {
        // `$12` is `$1` and a `2`.
        if (!braced) end = first + 1;
        const index = std.fmt.parseInt(usize, word[first..end], 10) catch return null;
        if (index == 0) return null;
        const text = if (index <= sh.positional.len) sh.positional[index - 1] else null;
        if (!textIsPure(sh, text, quoted)) return null;
    } else if (!variableIsPure(sh, word[first..end], quoted)) return null;
    if (!braced) return end;
    return if (end < word.len and word[end] == '}') end + 1 else null;
}

fn variableIsPure(sh: *const Shell, name: []const u8, quoted: bool) bool {
    // Computed variables: reading `RANDOM` moves the shell's generator on, and
    // `BASHPID`, `LINENO` and others differ in a child. So do `_` and
    // `PIPESTATUS`, which the body's own commands set.
    if (special_vars.isSpecial(name) or std.mem.startsWith(u8, name, "BASH")) return false;
    if (std.mem.eql(u8, name, "_") or std.mem.eql(u8, name, "PIPESTATUS")) return false;
    const stored = sh.getVar(name) orelse return textIsPure(sh, sh.getEnv(name), quoted);
    return switch (stored) {
        .string => |text| textIsPure(sh, text, quoted),
        .boolean, .int, .float => true,
        .none, .list, .map => false,
    };
}

fn textIsPure(sh: *const Shell, text: ?[]const u8, quoted: bool) bool {
    // `set -u` ends the child with an error, not the shell.
    const value = text orelse return !sh.options.nounset;
    return quoted or std.mem.indexOfAny(u8, value, "*?[(\\") == null;
}

// --- tests ------------------------------------------------------------------

const testing = std.testing;
const testShell = @import("../testing.zig").shell;

fn expectPure(sh: *const Shell, expected: bool, src: []const u8) !void {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    errdefer std.debug.print("body: {s}\n", .{src});
    try testing.expectEqual(expected, statements(sh, arena.allocator(), src) != null);
}

test "printing builtins run in the shell, anything else in a child" {
    var sh = try testShell();
    defer sh.deinit();
    for ([_][]const u8{
        "echo hi",                "echo a; pwd",    "true && echo a || false", " \n echo hi # note\n",
        "echo 'a * `b` $(c)'",    "echo \"a * b\"", "echo a\\*b",              "printf '%s\\n' -v",
        "echo $? $# $$ \"\\$x\"", "echo x=1",
    }) |src| try expectPure(&sh, true, src);
    for ([_][]const u8{
        "",                "ls",              "echo hi | cat",  "echo hi &",      "! true",          "time echo",
        "(echo hi)",       "{ echo hi; }",    "echo hi >f",     "echo hi >&2",    "x=1 echo hi",     "x=1; echo $x",
        "echo a; cd /",    "echo a && x=1",   "echo a; exit 3", "echo 'a",        "echo <<E\na\nE",  "if true; then echo; fi",
        "echo *",          "echo a?",         "echo [ab]",      "echo {a,b}",     "echo ~",          "echo `id`",
        "echo \"`id`\"",   "echo $(id)",      "echo \"$(id)\"", "echo $((x=1))",  "echo $[x=1]",     "echo <(id)",
        "echo $'a'",       "echo \"$@\"",     "echo $*",        "echo $-",        "echo $!",         "echo $0",
        "echo ${x=1}",     "echo ${x:?}",     "echo ${!x}",     "echo ${x[i=1]}", "echo ${x:i=1}",   "echo ${x@P}",
        "echo $RANDOM",    "echo $SRANDOM",   "echo $BASHPID",  "echo $LINENO",   "echo $_",         "echo $PIPESTATUS",
        "echo $BASH_ARGV", "printf",          "printf -v x a",  "printf $f x a",  "printf \"$f\" x", "printf ''-v x a",
        "printf \\-v x a", "printf '-v' x a", "echo $x len(a)", "e'cho' a",
    }) |src| try expectPure(&sh, false, src);
}

test "a variable's value decides whether its expansion is only text" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.setVar("plain", .{ .string = "a b" });
    try sh.setVar("glob", .{ .string = "/dev/fd/*" });
    try sh.setVar("array", .{ .list = &.{.{ .string = "a" }} });
    for ([_][]const u8{ "echo $plain ${plain}", "echo \"$plain\"", "echo \"$glob\"", "echo $unset_name ${1} $2" }) |src| {
        try expectPure(&sh, true, src);
    }
    for ([_][]const u8{ "echo $glob", "echo ${glob}", "echo $array" }) |src| try expectPure(&sh, false, src);

    sh.options.nounset = true;
    for ([_][]const u8{ "echo $unset_name", "echo \"$unset_name\"", "echo $1" }) |src| try expectPure(&sh, false, src);
    try expectPure(&sh, true, "echo $plain");

    try sh.setNameref("ref", "plain");
    try expectPure(&sh, false, "echo $plain");
}

test "a shell that watches or replaces the command gets a child" {
    var sh = try testShell();
    defer sh.deinit();
    const src = "echo hi";
    inline for (.{ "xtrace", "noexec" }) |option| {
        @field(sh.options, option) = true;
        try expectPure(&sh, false, src);
        @field(sh.options, option) = false;
    }

    sh.options.errexit = true;
    try expectPure(&sh, true, src);
    sh.options.inherit_errexit = true;
    try expectPure(&sh, false, src);
    sh.options.errexit = false;

    try sh.setTrap(Shell.err_trap, ":");
    try expectPure(&sh, true, src);
    sh.options.errtrace = true;
    try expectPure(&sh, false, src);
    sh.options.errtrace = false;

    try expectPure(&sh, true, src);
    try testing.expect(builtins.setEnabled("echo", false));
    try expectPure(&sh, false, src);
    _ = builtins.setEnabled("echo", true);

    try sh.setAlias("pwd", "id");
    try expectPure(&sh, false, "pwd");
    try sh.defineFunc("echo", "echo() { id; }");
    try expectPure(&sh, false, src);

    try expectPure(&sh, true, "true");
    try sh.setTrap(@intFromEnum(linux.SIG.CHLD), ":");
    try expectPure(&sh, false, "true");
}

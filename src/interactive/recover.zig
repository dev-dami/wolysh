//! Failure hints: after an interactive command fails, print at most two dim
//! lines that name the next step, before the next prompt.
//!
//! Hints only ever describe what a person could do. Nothing here runs the
//! failed command, changes a file mode, or starts a server; the one program
//! this module runs is the distribution's `command-not-found` lookup, which
//! reads a package index and prints what it found.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const shellmod = @import("../shell/shell.zig");
const builtins = @import("../exec/builtin.zig");
const ports = @import("../builtins/ports.zig");
const command_suggest = @import("../exec/command_suggest.zig");
const fs = @import("../base/fs.zig");
const fuzzy = @import("../base/fuzzy.zig");
const helper_proc = @import("../base/helper_proc.zig");
const highlight = @import("highlight.zig");
const param_ops = @import("../shell/param_ops.zig");
const proc = @import("../base/proc.zig");
const sys = @import("../base/sys.zig");

const Shell = shellmod.Shell;

/// A hint is the text after `hint: `.
pub const Hint = []const u8;

/// Two is as many lines as a failure is worth.
pub const max_hints = 2;

/// What a failed command line left behind, for the rules to read. The REPL
/// fills this in; tests hand in a fixed one.
pub const Context = struct {
    /// The command line as it ran.
    line: []const u8,
    /// The status it ended with.
    status: u8,
    /// The directory it ran in; relative paths resolve against it.
    cwd: []const u8,
    /// Listening sockets, as `ports` reads them. Empty when the line names no
    /// port, which is also when the REPL skips reading `/proc`.
    listening: []const ports.Listener = &.{},
    /// The name the executor's own correction already suggested, so a hint
    /// never repeats it.
    corrected: []const u8 = "",
};

/// Writes the hints for `line` to `fd`, before the next prompt. Silent when
/// nothing applies or `let recovery_hints = false`.
pub fn report(sh: *Shell, fd: sys.fd_t, line: []const u8, status: u8) void {
    const corrected = command_suggest.takeInlineSuggestion();
    // A cancelled line is not a failure, and an exiting shell has no next step.
    if (!sh.config.recovery_hints or status == 0 or sh.interrupted or sh.should_exit) return;

    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The socket table is read only when the line could name a port at all.
    const named = portEvidence(arena, line) catch &.{};
    const behaviour = Context{
        .line = line,
        .status = status,
        .cwd = sh.cwd,
        .listening = if (named.len == 0) &.{} else ports.listeners(arena) catch &.{},
        .corrected = corrected,
    };
    const hints = collect(sh, arena, behaviour) catch return;
    const color = highlight.colorEnabled(sh);
    for (hints) |hint| {
        const text = formatLine(arena, color, hint) catch continue;
        sys.writeStr(fd, text);
    }
}

/// One printed hint line: `hint: ` before the text, dimmed when the terminal
/// takes colour.
pub fn formatLine(arena: std.mem.Allocator, color: bool, hint: Hint) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}hint: {s}{s}\n", .{
        if (color) highlight.dim else "",
        hint,
        if (color) highlight.reset else "",
    });
}

/// The rules, most specific first, at most `max_hints` of them.
pub fn collect(sh: *Shell, arena: std.mem.Allocator, ctx: Context) ![]const Hint {
    var found: [max_hints]Hint = undefined;
    var count: usize = 0;

    add(&found, &count, try notExecutableHint(arena, sh, ctx));
    add(&found, &count, try notFoundHint(arena, sh, ctx));
    add(&found, &count, try directoryHint(arena, ctx));
    add(&found, &count, try portHint(arena, ctx));
    add(&found, &count, try gitHint(arena, ctx));
    return try arena.dupe(Hint, found[0..count]);
}

fn add(found: *[max_hints]Hint, count: *usize, hint: ?Hint) void {
    const text = hint orelse return;
    if (count.* == max_hints) return;
    found[count.*] = text;
    count.* += 1;
}

// --- the rules --------------------------------------------------------------

/// Exit 127 for a name the shell could not find: the closest known command,
/// or else the package the distribution's lookup names. A name the executor
/// already corrected inline is skipped, so the same suggestion never appears
/// twice, and a corrected typo is not reported as a missing package.
fn notFoundHint(arena: std.mem.Allocator, sh: *Shell, ctx: Context) !?Hint {
    if (ctx.status != 127) return null;
    const name = commandWord(ctx.line) orelse return null;
    if (std.mem.indexOfScalar(u8, name, '/') != null) return null;
    if (std.mem.eql(u8, name, ctx.corrected)) return null;

    if (suggestion(sh, arena, name)) |match| return try std.fmt.allocPrint(arena, "did you mean {s}?", .{match});
    const package = packageForName(arena, sh, name) orelse return null;
    return try std.fmt.allocPrint(arena, "{s} is not installed — apt install {s}", .{ name, package });
}

/// Exit 126, or a command word that names a file without an executable bit.
fn notExecutableHint(arena: std.mem.Allocator, sh: *Shell, ctx: Context) !?Hint {
    const name = commandWord(ctx.line) orelse return null;

    // The executor's own lookup decides which file is to blame: the first
    // executable on `PATH` runs, so a non-executable earlier match is not the
    // cause. A builtin, function or alias never reaches `PATH` at all.
    var operand: []const u8 = name;
    const file = if (std.mem.indexOfScalar(u8, name, '/') != null)
        (resolve(arena, ctx.cwd, name) orelse return null)
    else blk: {
        // An alias only stands in front of `PATH` while aliases expand; with
        // `shopt -u expand_aliases` the executor bypasses it.
        const aliased = sh.options.expand_aliases and sh.aliases.contains(name);
        if (builtins.lookup(name) != null or sh.funcs.contains(name) or aliased) return null;
        const found = (proc.locate(arena, name, sh.pathEnv()) catch return null) orelse return null;
        operand = found;
        break :blk (arena.dupeZ(u8, found) catch return null);
    };
    if (fs.kind(file) != .file or fs.isExecutable(file)) return null;
    return try std.fmt.allocPrint(arena, "{s} is not executable — chmod +x {s}", .{ name, try shellWord(arena, operand) });
}

/// `text` as one shell word: left alone when it holds only characters that
/// need no quoting, single-quoted otherwise.
fn shellWord(arena: std.mem.Allocator, text: []const u8) ![]const u8 {
    for (text) |c| {
        if (std.ascii.isAlphanumeric(c)) continue;
        if (std.mem.indexOfScalar(u8, "_./+:@%,=-", c) != null) continue;
        return param_ops.quoteSingle(arena, text);
    }
    return text;
}

/// A `cd` that failed: the closest existing sibling directory.
fn directoryHint(arena: std.mem.Allocator, ctx: Context) !?Hint {
    const line = ctx.line;
    const first = commandWord(line) orelse return null;
    if (!std.mem.eql(u8, first, "cd") and !std.mem.eql(u8, first, "pushd")) return null;
    if (ctx.status == 0) return null;
    // After `;`, `&&` or a pipe the status may belong to another command, and
    // `cd` may have run somewhere else: only a single simple command is
    // known to be the one that failed.
    const end = simpleEnd(line) orelse return null;

    const operand = lastOperand(line[0..end], first) orelse return null;
    if (exists(arena, ctx.cwd, operand)) return null;

    const parent = std.fs.path.dirname(operand) orelse "";
    // `basename` rather than slicing past `parent`: the parent of `/etx` is
    // `/`, which already ends in its separator.
    const base = std.fs.path.basename(operand);
    if (base.len == 0 or operand[operand.len - 1] == '/') return null;
    const match = (try closestDirectory(arena, ctx.cwd, parent, base)) orelse return null;
    return try std.fmt.allocPrint(arena, "no directory {s} — did you mean {s}{s}?", .{ operand, operand[0 .. operand.len - base.len], match });
}

/// The command failed while a port its own line named is held by a listening
/// socket. Only ports written in the command's argv or in an inline `PORT=`
/// assignment count: an exported `PORT` the command may never have read is not
/// evidence, so it is not consulted.
fn portHint(arena: std.mem.Allocator, ctx: Context) !?Hint {
    if (ctx.status == 0) return null;
    const named = try portEvidence(arena, ctx.line);
    for (named) |port| {
        if (try heldPortText(arena, ctx.listening, port)) |text| return text;
    }
    return null;
}

/// How many owners of one port a hint names before it says "and N more".
const max_owners = 2;

/// The hint for `port`, or null when nothing listens on it. Every owner is
/// listed (up to `max_owners`, with the address each is bound to), because
/// picking one of several would blame a process without evidence.
fn heldPortText(arena: std.mem.Allocator, listening: []const ports.Listener, port: u16) !?Hint {
    var owners: std.ArrayList(u8) = .empty;
    var count: usize = 0;
    var single: ?ports.Listener = null;
    for (listening) |listener| {
        if (listener.port != port) continue;
        count += 1;
        if (count == 1) single = listener;
        if (count > max_owners) continue;
        if (count > 1) try owners.appendSlice(arena, " and ");
        if (listener.pid != 0 and listener.comm.len != 0) {
            try owners.print(arena, "{s} (pid {d})", .{ listener.comm, listener.pid });
        } else {
            try owners.appendSlice(arena, "an unknown process");
        }
        if (listener.addr.len != 0) try owners.print(arena, " on {s}", .{listener.addr});
    }
    const first = single orelse return null;
    if (count == 1) {
        if (first.pid != 0 and first.comm.len != 0) {
            return try std.fmt.allocPrint(arena, "port {d} is used by {s} (pid {d}) — ports {d} for details", .{ port, first.comm, first.pid, port });
        }
        return try std.fmt.allocPrint(arena, "port {d} is already in use — ports {d} for details", .{ port, port });
    }
    if (count > max_owners) try owners.print(arena, " and {d} more", .{count - max_owners});
    return try std.fmt.allocPrint(arena, "port {d} is used by {s} — ports {d} for details", .{ port, owners.items, port });
}

/// `git` in a directory that has no repository above it, where git itself
/// reports exit 128 for everything it cannot do.
fn gitHint(arena: std.mem.Allocator, ctx: Context) !?Hint {
    if (ctx.status != 128) return null;
    var words_it = std.mem.tokenizeAny(u8, ctx.line, " \t");
    const first = words_it.next() orelse return null;
    if (!std.mem.eql(u8, first, "git")) return null;
    if (words_it.next()) |subcommand| {
        // The commands that work outside a repository.
        for ([_][]const u8{ "init", "clone", "help", "version" }) |outside| {
            if (std.mem.eql(u8, subcommand, outside)) return null;
        }
    }
    if (gitAbove(arena, ctx.cwd)) return null;
    return "not a git repository — git init starts one";
}

// --- the command line -------------------------------------------------------

/// The words of a line, split on blanks. Quotes stay: a hint only needs the
/// shape of a command, never its expanded value.
fn words(arena: std.mem.Allocator, line: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, line, " \t\r\n");
    while (it.next()) |word| try out.append(arena, word);
    return out.items;
}

fn isAssignment(word: []const u8) bool {
    const equals = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    if (equals == 0) return false;
    for (word[0..equals], 0..) |c, index| {
        const starts_name = std.ascii.isAlphabetic(c) or c == '_';
        if (index == 0 and !starts_name) return false;
        if (!starts_name and !std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn unquote(word: []const u8) []const u8 {
    if (word.len >= 2) {
        const first = word[0];
        if ((first == '\'' or first == '"') and word[word.len - 1] == first) return word[1 .. word.len - 1];
    }
    return word;
}

/// The command word of a line: the first word that is not a `NAME=value`
/// assignment, without its quotes.
fn commandWord(line: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, line, " \t\r\n");
    while (it.next()) |word| {
        if (isAssignment(word)) continue;
        return unquote(word);
    }
    return null;
}

/// The last word that is not an option, which is where `cd DIR` keeps its
/// operand.
fn lastOperand(line: []const u8, command: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, line, " \t\r\n");
    while (it.next()) |word| {
        if (std.mem.eql(u8, unquote(word), command)) break;
    }
    var found: ?[]const u8 = null;
    while (it.next()) |word| {
        // Options are skipped: `cd -P src` keeps its argument after them.
        if (word.len != 0 and word[0] == '-') continue;
        found = unquote(word);
    }
    return found;
}

/// Where the command ends when the line is one simple command, which is
/// before a trailing comment; null after `;`, `&&`, a pipe or a substitution,
/// where the status may belong to any part.
fn simpleEnd(line: []const u8) ?usize {
    var quote: u8 = 0;
    var end: usize = line.len;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        const c = line[i];
        if (c == '\\' and quote != '\'') {
            i += 1;
        } else if (quote != 0) {
            if (c == quote) quote = 0;
            // Substitutions still run inside double quotes.
            if (quote == '"' and (c == '`' or (c == '$' and i + 1 < line.len and line[i + 1] == '('))) return null;
        } else switch (c) {
            '\'', '"' => quote = c,
            ';', '&', '|', '\n', '(', ')', '`' => return null,
            // An unquoted `#` that starts a word begins a comment, as in
            // Bash; what follows it is never run.
            '#' => if (i == 0 or line[i - 1] == ' ' or line[i - 1] == '\t') {
                end = i;
                break;
            },
            else => {},
        }
    }
    return end;
}

/// The ports the failed command names, which is only known when the line is
/// one simple command: after `;`, `&&`, a pipe or a substitution the status
/// may belong to any part, so none of its ports is evidence.
pub fn portEvidence(arena: std.mem.Allocator, line: []const u8) ![]const u16 {
    const end = simpleEnd(line) orelse return &.{};
    return portCandidates(arena, line[0..end]);
}

/// Every port a line names, in the order it appears: `PORT=3000`,
/// `SOMETHING_PORT=3000`, `-p 3000`, `-p3000`, `--port 3000`,
/// `--port=3000` and `:3000` anywhere else, as in a URL or a published
/// container port.
pub fn portCandidates(arena: std.mem.Allocator, line: []const u8) ![]const u16 {
    var out: std.ArrayList(u16) = .empty;
    const list = try words(arena, line);
    var index: usize = 0;
    while (index < list.len) : (index += 1) {
        const word = list[index];
        if (std.mem.eql(u8, word, "-p") or std.mem.eql(u8, word, "--port")) {
            // The value is read here, so `-p 8080:80` names the published port.
            if (index + 1 < list.len) {
                try addPort(arena, &out, leadingPort(list[index + 1]));
                index += 1;
            }
            continue;
        }
        // `-p8081`, and `-p8081:81` reads as the published port first.
        if (word.len > 2 and std.mem.startsWith(u8, word, "-p")) {
            try addPort(arena, &out, leadingPort(word[2..]));
            continue;
        }
        if (std.mem.startsWith(u8, word, "--port=")) {
            try addPort(arena, &out, leadingPort(word["--port=".len..]));
            continue;
        }
        if (isPortAssignment(word)) {
            try addPort(arena, &out, leadingPort(word[std.mem.indexOfScalar(u8, word, '=').? + 1 ..]));
            continue;
        }
        // `:NNNN` anywhere in an argument.
        var start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, word, start, ':')) |colon| {
            start = colon + 1;
            if (leadingPort(word[start..])) |port| try addPort(arena, &out, port);
        }
    }
    return out.items;
}

fn isPortAssignment(word: []const u8) bool {
    const equals = std.mem.indexOfScalar(u8, word, '=') orelse return false;
    const name = word[0..equals];
    if (std.mem.eql(u8, name, "PORT")) return true;
    return std.mem.endsWith(u8, name, "_PORT") and name.len > "_PORT".len;
}

/// The port at the start of `text`, as in `3000`, `3000:3000` or `3000/tcp`.
fn leadingPort(text: []const u8) ?u16 {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == 0) return null;
    const port = std.fmt.parseInt(u16, text[0..end], 10) catch return null;
    return if (port == 0) null else port;
}

fn addPort(arena: std.mem.Allocator, out: *std.ArrayList(u16), port: ?u16) !void {
    const value = port orelse return;
    for (out.items) |existing| {
        if (existing == value) return;
    }
    try out.append(arena, value);
}

// --- filesystem and process lookups ----------------------------------------

fn exists(arena: std.mem.Allocator, cwd: []const u8, path: []const u8) bool {
    const full = resolve(arena, cwd, path) orelse return false;
    return fs.kind(full) != null;
}

/// `path` as the shell resolves it: against `cwd` unless it is absolute.
fn resolve(arena: std.mem.Allocator, cwd: []const u8, path: []const u8) ?[:0]const u8 {
    if (path.len != 0 and path[0] == '/') return arena.dupeZ(u8, path) catch null;
    const full = std.fmt.allocPrint(arena, "{s}/{s}", .{ cwd, path }) catch return null;
    return arena.dupeZ(u8, full) catch null;
}

/// The first file on `PATH` named `name`, whether or not it is executable.
fn firstPathMatch(arena: std.mem.Allocator, sh: *Shell, name: []const u8) ?[:0]const u8 {
    var it = std.mem.splitScalar(u8, sh.pathEnv(), ':');
    while (it.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name }) catch return null;
        const z = arena.dupeZ(u8, full) catch return null;
        if (fs.kind(z) == .file) return z;
    }
    return null;
}

/// The directory under `cwd/parent` whose name is closest to `base`.
fn closestDirectory(arena: std.mem.Allocator, cwd: []const u8, parent: []const u8, base: []const u8) !?[]const u8 {
    const dir_path = resolve(arena, cwd, if (parent.len == 0) "." else parent) orelse return null;
    var handle = fs.openDir(dir_path) orelse return null;
    defer handle.close();

    var best: ?[]const u8 = null;
    var best_score: u8 = std.math.maxInt(u8);
    while (handle.next()) |entry| {
        if (entry.kind != .dir and entry.kind != .unknown and entry.kind != .symlink) continue;
        const score = fuzzy.distance(base, entry.name) orelse continue;
        // `/etc` is a link to a directory on macOS.
        if (entry.kind == .symlink) {
            const full = std.fs.path.joinZ(arena, &.{ dir_path, entry.name }) catch continue;
            if (fs.kind(full) != .dir) continue;
        }
        if (score > best_score) continue;
        if (score == best_score) {
            if (best) |current| {
                if (!std.mem.lessThan(u8, entry.name, current)) continue;
            }
        }
        best_score = score;
        best = try arena.dupe(u8, entry.name);
    }
    return best;
}

/// The closest suggestion for a command name the shell could not find. The
/// executor has already searched for this name, so its cache is read first:
/// a second search down `PATH` would cost what the first one did.
fn suggestion(sh: *Shell, arena: std.mem.Allocator, name: []const u8) ?[]const u8 {
    if (sh.command_cache.lookup(name)) |cached| {
        return if (cached.matches.len == 0) null else cached.matches[0].name;
    }
    const matches = command_suggest.find(sh, arena, name) catch return null;
    if (matches.len == 0) return null;
    return matches[0].name;
}

/// `sh.cwd` and its parents, looking for a repository.
fn gitAbove(arena: std.mem.Allocator, cwd: []const u8) bool {
    var current: []const u8 = cwd;
    var levels: usize = 0;
    while (levels < 32) : (levels += 1) {
        if (resolve(arena, current, ".git")) |path| {
            if (fs.kind(path) != null) return true;
        }
        const parent = std.fs.path.dirname(current) orelse return false;
        if (parent.len == 0 or std.mem.eql(u8, parent, current)) return false;
        current = parent;
    }
    return false;
}

// --- the distribution's package lookup --------------------------------------

/// Where distributions keep the handler that names the package for a command
/// that is not installed.
const handlers = [_][:0]const u8{
    "/usr/lib/command-not-found",
    "/usr/libexec/command-not-found",
    "/usr/share/command-not-found/command-not-found",
};

/// The package the `command-not-found` handler names for `name`, or null when
/// no handler is installed or it knows nothing.
fn packageForName(arena: std.mem.Allocator, sh: *Shell, name: []const u8) ?[]const u8 {
    const handler = for (handlers) |path| {
        if (fs.isExecutable(path)) break path;
    } else return null;

    const output = runHandler(arena, sh, handler, name, handler_timeout_ms) orelse return null;
    return packageFrom(output);
}

/// The longest the handler may run, in milliseconds. Past it the child is
/// killed and the hint is skipped, so a stalled package index cannot hold up
/// the next prompt.
const handler_timeout_ms: u32 = 300;

fn monotonicMs() u64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return 0;
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / 1_000_000;
}

/// Runs `handler name` and returns what it printed to stdout or stderr (Debian's
/// handler advises on stderr), or null past
/// `timeout_ms`. The shared helper runner kills the whole group at the
/// deadline and reaps it, so a stalled handler cannot hold up the prompt.
fn runHandler(arena: std.mem.Allocator, sh: *Shell, handler: []const u8, name: []const u8, timeout_ms: u32) ?[]const u8 {
    const argv: []const []const u8 = &.{ handler, name };
    const envp = sh.buildEnvp(arena) catch return null;
    return helper_proc.run(arena, handler, argv, envp, .{ .timeout_ms = timeout_ms, .max_output = 4096, .merge_stderr = true });
}

/// The package named in a `command-not-found` report. Ubuntu says
/// `apt install sl`; PackageKit lists the packages that provide the file.
pub fn packageFrom(text: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var after_colon = false;
    while (lines.next()) |line| {
        const trimmed = std.mem.trim(u8, line, " \t\r");
        if (trimmed.len == 0) continue;
        if (after_colon) return firstWord(trimmed);

        var items = std.mem.tokenizeAny(u8, trimmed, " \t");
        while (items.next()) |item| {
            if (std.mem.eql(u8, item, "install")) {
                const package = items.next() orelse break;
                if (package.len != 0 and package[0] == '-') continue;
                return package;
            }
        }
        after_colon = std.mem.endsWith(u8, trimmed, "packages:") or std.mem.endsWith(u8, trimmed, "packages");
    }
    return null;
}

fn firstWord(text: []const u8) ?[]const u8 {
    var it = std.mem.tokenizeAny(u8, text, " \t");
    return it.next();
}

// --- tests -----------------------------------------------------------------

const testing = std.testing;
const testShell = @import("../testing.zig").shell;

/// Names the private directory of each test, so two of them never share one.
var temp_counter: usize = 0;

/// A shell with nothing configured and a directory of its own under `/tmp`,
/// where no `.git` sits above it.
const Fixture = struct {
    sh: Shell,
    arena_state: std.heap.ArenaAllocator,
    root: [:0]const u8,

    fn init() !Fixture {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        errdefer arena_state.deinit();
        temp_counter += 1;
        const root = try std.fmt.allocPrintSentinel(arena_state.allocator(), "/tmp/wsh-hint-{d}-{d}", .{ linux.getpid(), temp_counter }, 0);
        if (linux.errno(linux.mkdirat(linux.AT.FDCWD, root.ptr, 0o700)) != .SUCCESS) return error.TempDirFailed;

        const sh = try testShell();
        var fixture = Fixture{ .sh = sh, .arena_state = arena_state, .root = root };
        errdefer fixture.deinit();
        try fixture.sh.setEnv("PATH", "/usr/bin:/bin");
        return fixture;
    }

    fn deinit(self: *Fixture) void {
        // The files first, then the directories that hold them.
        for ([_][]const u8{ "run.sh", "tool", "echo", "a/tool", "b/tool", "a", "b", "src", "docs" }) |name| {
            const path = self.dirPath(self.arena(), name) catch continue;
            if (linux.errno(linux.unlinkat(linux.AT.FDCWD, path.ptr, 0)) != .SUCCESS) {
                _ = linux.unlinkat(linux.AT.FDCWD, path.ptr, linux.AT.REMOVEDIR);
            }
        }
        _ = linux.unlinkat(linux.AT.FDCWD, self.root.ptr, linux.AT.REMOVEDIR);
        self.arena_state.deinit();
        self.sh.deinit();
    }

    fn arena(self: *Fixture) std.mem.Allocator {
        return self.arena_state.allocator();
    }

    fn dirPath(self: *Fixture, gpa: std.mem.Allocator, name: []const u8) ![:0]const u8 {
        return try std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ self.root, name }, 0);
    }

    fn makeDir(self: *Fixture, name: []const u8) !void {
        const path = try self.dirPath(self.arena(), name);
        if (linux.errno(linux.mkdirat(linux.AT.FDCWD, path.ptr, 0o700)) != .SUCCESS) return error.MakeDirFailed;
    }

    fn writeFile(self: *Fixture, name: []const u8, data: []const u8) !void {
        const path = try self.dirPath(self.arena(), name);
        const descriptor = sys.openWrite(path.ptr, false) orelse return error.WriteFailed;
        defer sys.closeFd(descriptor);
        sys.writeStr(descriptor, data);
    }

    fn makeExecutable(self: *Fixture, name: []const u8) !void {
        const path = try self.dirPath(self.arena(), name);
        if (linux.errno(linux.fchmodat(linux.AT.FDCWD, path.ptr, 0o755)) != .SUCCESS) return error.ChmodFailed;
    }

    fn collect(self: *Fixture, ctx: Context) ![]const Hint {
        return recoverCollect(&self.sh, self.arena(), ctx);
    }
};

/// `collect`, named apart so a test reads without the module prefix in the way.
fn recoverCollect(sh: *Shell, arena: std.mem.Allocator, ctx: Context) ![]const Hint {
    return collect(sh, arena, ctx);
}

/// Fails unless one of `hints` contains `needle`.
fn expectHint(hints: []const Hint, needle: []const u8) !void {
    for (hints) |hint| {
        if (std.mem.indexOf(u8, hint, needle) != null) return;
    }
    std.debug.print("no hint holds '{s}': {any}\n", .{ needle, hints });
    return error.TestExpectedHint;
}

test "ports on a command line are found in the order they appear" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_]struct { line: []const u8, ports: []const u16 }{
        .{ .line = "npm run dev --port 3000", .ports = &.{3000} },
        .{ .line = "--port=8080 vite", .ports = &.{8080} },
        .{ .line = "PORT=4173 node server.js", .ports = &.{4173} },
        .{ .line = "APP_PORT=9000 ./start", .ports = &.{9000} },
        .{ .line = "docker run -p 8080:80 nginx", .ports = &.{8080} },
        .{ .line = "docker run -p8081:81 nginx", .ports = &.{8081} },
        .{ .line = "psql postgres://localhost:5432/app", .ports = &.{5432} },
        .{ .line = "python3 -m http.server 8000", .ports = &.{} },
        .{ .line = "ls -p src", .ports = &.{} },
        .{ .line = "", .ports = &.{} },
    };
    for (cases) |case| {
        const found = try portCandidates(arena, case.line);
        try testing.expectEqualSlices(u16, case.ports, found);
    }
}

test "a busy port names the process holding it" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const listening = [_]ports.Listener{.{ .port = 3000, .pid = 2841, .comm = "node" }};

    const hints = try fixture.collect(.{
        .line = "npm run dev --port 3000",
        .status = 1,
        .cwd = fixture.root,
        .listening = &listening,
    });
    try testing.expectEqual(@as(usize, 1), hints.len);
    try testing.expectEqualStrings("port 3000 is used by node (pid 2841) — ports 3000 for details", hints[0]);
}

test "a port named by another command of the line is not evidence" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const listening = [_]ports.Listener{.{ .port = 3000, .pid = 2841, .comm = "node" }};
    for ([_][]const u8{ "curl localhost:3000; false", "curl :3000 && false", "curl :3000 | cat", "echo $(curl :3000)" }) |line| {
        const hints = try fixture.collect(.{ .line = line, .status = 1, .cwd = fixture.root, .listening = &listening });
        try testing.expectEqual(@as(usize, 0), hints.len);
        try testing.expectEqual(@as(usize, 0), (try portEvidence(fixture.arena(), line)).len);
    }
    // Operators inside quotes do not split the command.
    try testing.expectEqual(@as(usize, 1), (try portEvidence(fixture.arena(), "curl 'http://h:3000/a;b'")).len);
}

test "a port named only in a shell comment is not evidence" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqual(@as(usize, 0), (try portEvidence(a, "false # curl localhost:3000")).len);
    try testing.expectEqual(@as(usize, 0), (try portEvidence(a, "#curl :3000")).len);
    // A `#` inside a word or quotes is not a comment.
    try testing.expectEqual(@as(usize, 1), (try portEvidence(a, "echo 'a#b' :3000")).len);
    try testing.expectEqual(@as(usize, 1), (try portEvidence(a, "curl a#b:3000")).len);
    try testing.expectEqual(@as(usize, 1), (try portEvidence(a, "curl :3000 # note")).len);
}

test "an exported PORT the line never names is not evidence" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const listening = [_]ports.Listener{.{ .port = 3000, .pid = 42, .comm = "vite" }};

    // `PORT=3000` may be exported in the shell, but `false` never read it.
    const inherited = try fixture.collect(.{
        .line = "npm start",
        .status = 1,
        .cwd = fixture.root,
        .listening = &listening,
    });
    try testing.expectEqual(@as(usize, 0), inherited.len);

    // An inline assignment on the line is the command's own evidence.
    const inline_port = try fixture.collect(.{
        .line = "PORT=3000 npm start",
        .status = 1,
        .cwd = fixture.root,
        .listening = &listening,
    });
    try testing.expectEqualStrings("port 3000 is used by vite (pid 42) — ports 3000 for details", inline_port[0]);

    // An unknown holder still says the port is in use.
    const unknown = [_]ports.Listener{.{ .port = 3000 }};
    const unnamed = try fixture.collect(.{
        .line = "PORT=3000 npm start",
        .status = 1,
        .cwd = fixture.root,
        .listening = &unknown,
    });
    try testing.expectEqualStrings("port 3000 is already in use — ports 3000 for details", unnamed[0]);
}

test "several listeners on one port are all named, up to two" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const two = [_]ports.Listener{
        .{ .port = 3000, .pid = 1, .comm = "node", .addr = "127.0.0.1" },
        .{ .port = 3000, .pid = 2, .comm = "python3", .addr = "::1" },
    };
    const hints = try fixture.collect(.{ .line = "serve --port 3000", .status = 1, .cwd = fixture.root, .listening = &two });
    try testing.expectEqualStrings("port 3000 is used by node (pid 1) on 127.0.0.1 and python3 (pid 2) on ::1 — ports 3000 for details", hints[0]);

    const three = [_]ports.Listener{
        two[0],
        two[1],
        .{ .port = 3000, .pid = 3, .comm = "nginx", .addr = "*" },
    };
    const many = try fixture.collect(.{ .line = "serve --port 3000", .status = 1, .cwd = fixture.root, .listening = &three });
    try testing.expectEqualStrings("port 3000 is used by node (pid 1) on 127.0.0.1 and python3 (pid 2) on ::1 and 1 more — ports 3000 for details", many[0]);
}

test "a free port is never mentioned" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const listening = [_]ports.Listener{.{ .port = 8080, .pid = 7, .comm = "caddy" }};

    const hints = try fixture.collect(.{
        .line = "npm run dev --port 3000",
        .status = 1,
        .cwd = fixture.root,
        .listening = &listening,
    });
    try testing.expectEqual(@as(usize, 0), hints.len);
}

test "a command the shell cannot find suggests a known one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const hints = try fixture.collect(.{ .line = "echp hi", .status = 127, .cwd = fixture.root });
    try expectHint(hints, "did you mean echo?");
}

test "a name the inline correction covered is not suggested twice" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const hints = try fixture.collect(.{ .line = "echp hi", .status = 127, .cwd = fixture.root, .corrected = "echp" });
    try testing.expectEqual(@as(usize, 0), hints.len);
}

test "a handler that stalls is killed after the timeout" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();

    // `sleep 30` stands in for a command-not-found index that hangs.
    const started = monotonicMs();
    const output = runHandler(arena, &fixture.sh, "/bin/sleep", "30", 150);
    const elapsed = monotonicMs() - started;
    try testing.expect(output == null);
    try testing.expect(elapsed >= 100);
    try testing.expect(elapsed < 5000);

    // A handler that answers in time is still read.
    const quick = runHandler(arena, &fixture.sh, "/bin/echo", "apt install sl", 2000).?;
    try testing.expectEqualStrings("apt install sl\n", quick);
}

/// Writes `text` as a script under /tmp and returns its path.
fn scriptFile(arena: std.mem.Allocator, name: []const u8, text: []const u8) ![:0]const u8 {
    const path = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-rec-{d}-{s}", .{ linux.getpid(), name }, 0);
    if (!fs.writeFile(path, text)) return error.WriteFailed;
    return path;
}

test "a handler that closes stdout and keeps running is killed at the deadline" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    const pidfile = try std.fmt.allocPrintSentinel(arena, "/tmp/wsh-rec-{d}-closer.pid", .{linux.getpid()}, 0);
    defer _ = linux.unlink(pidfile.ptr);
    // The `sleep` is a child of the handler, not the handler itself: the whole
    // group has to go, or it is left running for 30 seconds.
    const text = try std.fmt.allocPrint(arena, "exec 1>&-\nsleep 30 &\necho $! > {s}\nwait\n", .{pidfile});
    const script = try scriptFile(arena, "closer.sh", text);
    defer _ = linux.unlink(script.ptr);
    const started = monotonicMs();
    const output = runHandler(arena, &fixture.sh, "/bin/sh", script, 300);
    const elapsed = monotonicMs() - started;
    try testing.expect(output == null);
    try testing.expect(elapsed < 1500);
    const bytes = (try fs.readFileAlloc(arena, pidfile, 64)).?;
    const child = try std.fmt.parseInt(i32, std.mem.trim(u8, bytes, " \n"), 10);
    // `sleep` is the handler's child, not ours: it has SIGKILL pending when
    // the run returns, but exits when next scheduled, so wait for that exit.
    try helper_proc.expectGone(child);
    try helper_proc.expectNoChildren();
}

test "a handler that reports on stderr is still read" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    // Debian's `command-not-found` prints its `apt install` advice to stderr.
    const script = try scriptFile(arena, "advice.sh", "echo 'apt install sl' >&2\n");
    defer _ = linux.unlink(script.ptr);
    const output = runHandler(arena, &fixture.sh, "/bin/sh", script, 2000).?;
    try testing.expectEqualStrings("sl", packageFrom(output).?);
}

test "a handler that floods its output is killed at the deadline" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    const arena = fixture.arena();
    const script = try scriptFile(arena, "flood.sh", "trap '' PIPE\nwhile :; do echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx 2>/dev/null; done\n");
    defer _ = linux.unlink(script.ptr);
    const started = monotonicMs();
    const output = runHandler(arena, &fixture.sh, "/bin/sh", script, 300);
    const elapsed = monotonicMs() - started;
    try testing.expect(output == null);
    try testing.expect(elapsed < 1500);
}

test "the package lookup reads the name the handler prints" {
    try testing.expectEqualStrings("sl", packageFrom("Command 'sl' not found, but can be installed with:\napt install sl\n").?);
    try testing.expectEqualStrings("ripgrep", packageFrom("Command 'rg' not found, but can be installed with:\nsudo apt install ripgrep\n").?);
    try testing.expect(packageFrom("xyzzyq: command not found\n") == null);
    try testing.expect(packageFrom("") == null);
}

test "a file without an executable bit is offered a chmod" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeFile("run.sh", "#!/bin/sh\n");

    const refused = try fixture.collect(.{ .line = "./run.sh", .status = 126, .cwd = fixture.root });
    try expectHint(refused, "./run.sh is not executable — chmod +x ./run.sh");

    // The file decides, not the status: the same name failing another way is
    // worth the same line.
    const other = try fixture.collect(.{ .line = "./run.sh", .status = 1, .cwd = fixture.root });
    try expectHint(other, "chmod +x ./run.sh");
}

test "an executable file gets no chmod hint" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeFile("run.sh", "#!/bin/sh\n");
    try fixture.makeExecutable("run.sh");

    const hints = try fixture.collect(.{ .line = "./run.sh", .status = 126, .cwd = fixture.root });
    try testing.expectEqual(@as(usize, 0), hints.len);
}

test "a cd that failed suggests the closest sibling directory" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.makeDir("src");
    try fixture.makeDir("docs");

    const hints = try fixture.collect(.{ .line = "cd srcc", .status = 1, .cwd = fixture.root });
    try testing.expectEqualStrings("no directory srcc — did you mean src?", hints[0]);
}

test "the chmod hint names the file found on PATH, quoted" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeFile("tool", "#!/bin/sh\n");
    try fixture.sh.setEnv("PATH", fixture.root);

    const hints = try fixture.collect(.{ .line = "tool", .status = 126, .cwd = "/" });
    const want = try std.fmt.allocPrint(fixture.arena(), "tool is not executable — chmod +x {s}/tool", .{fixture.root});
    try expectHint(hints, want);
}

test "an alias stops the chmod hint only while aliases expand" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeFile("tool", "#!/bin/sh\n");
    try fixture.sh.setEnv("PATH", fixture.root);
    try fixture.sh.setAlias("tool", "echo hi");

    const on = try fixture.collect(.{ .line = "tool", .status = 126, .cwd = "/" });
    try testing.expectEqual(@as(usize, 0), on.len);

    fixture.sh.options.expand_aliases = false;
    const off = try fixture.collect(.{ .line = "tool", .status = 126, .cwd = "/" });
    try expectHint(off, "tool is not executable — chmod +x");
}

test "a later executable on PATH means the first file is not to blame" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.makeDir("a");
    try fixture.makeDir("b");
    try fixture.writeFile("a/tool", "#!/bin/sh\n");
    try fixture.writeFile("b/tool", "#!/bin/sh\n");
    try fixture.makeExecutable("b/tool");
    const path = try std.fmt.allocPrint(fixture.arena(), "{s}/a:{s}/b", .{ fixture.root, fixture.root });
    try fixture.sh.setEnv("PATH", path);

    const hints = try fixture.collect(.{ .line = "tool", .status = 1, .cwd = fixture.root });
    try testing.expectEqual(@as(usize, 0), hints.len);
}

test "a builtin is never blamed on a same-named file on PATH" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeFile("echo", "x\n");
    try fixture.sh.setEnv("PATH", fixture.root);

    const hints = try fixture.collect(.{ .line = "echo hi", .status = 1, .cwd = fixture.root });
    try testing.expectEqual(@as(usize, 0), hints.len);
}

test "a cd inside a compound line is not guessed at" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.makeDir("src");

    const hints = try fixture.collect(.{ .line = "cd .; false srcc", .status = 1, .cwd = fixture.root });
    try testing.expectEqual(@as(usize, 0), hints.len);
}

test "a cd directly under the root keeps the whole name" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const hints = try fixture.collect(.{ .line = "cd /etx", .status = 1, .cwd = fixture.root });
    try testing.expectEqualStrings("no directory /etx — did you mean /etc?", hints[0]);
}

test "a cd that worked, or that names nothing close, stays quiet" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.makeDir("src");

    try testing.expectEqual(@as(usize, 0), (try fixture.collect(.{ .line = "cd src", .status = 0, .cwd = fixture.root })).len);
    try testing.expectEqual(@as(usize, 0), (try fixture.collect(.{ .line = "cd somewhereelse", .status = 1, .cwd = fixture.root })).len);
}

test "git outside a repository says how to start one" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    const hints = try fixture.collect(.{ .line = "git status", .status = 128, .cwd = fixture.root });
    try testing.expectEqualStrings("not a git repository — git init starts one", hints[0]);

    // `git init` is how you get one, and a repository is not the problem there.
    try testing.expectEqual(@as(usize, 0), (try fixture.collect(.{ .line = "git init", .status = 128, .cwd = fixture.root })).len);
    try testing.expectEqual(@as(usize, 0), (try fixture.collect(.{ .line = "git status", .status = 0, .cwd = fixture.root })).len);
}

test "a repository above the directory silences the git hint" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.makeDir("src");
    const repo = try fixture.dirPath(fixture.arena(), ".git");
    try testing.expectEqual(true, gitAbove(fixture.arena(), fixture.root) == false);
    if (linux.errno(linux.mkdirat(linux.AT.FDCWD, repo.ptr, 0o700)) != .SUCCESS) return error.MakeDirFailed;
    defer _ = linux.unlinkat(linux.AT.FDCWD, repo.ptr, linux.AT.REMOVEDIR);
    try testing.expect(gitAbove(fixture.arena(), fixture.root));
}

test "two rules at once still print at most two lines" {
    var fixture = try Fixture.init();
    defer fixture.deinit();
    try fixture.writeFile("run.sh", "#!/bin/sh\n");
    const listening = [_]ports.Listener{.{ .port = 3000, .pid = 9, .comm = "node" }};

    const hints = try fixture.collect(.{
        .line = "./run.sh --port 3000",
        .status = 126,
        .cwd = fixture.root,
        .listening = &listening,
    });
    try testing.expectEqual(max_hints, hints.len);
    try expectHint(hints, "chmod +x");
    try expectHint(hints, "ports 3000 for details");
}

test "nothing that applies prints nothing" {
    var fixture = try Fixture.init();
    defer fixture.deinit();

    try testing.expectEqual(@as(usize, 0), (try fixture.collect(.{ .line = "true", .status = 1, .cwd = fixture.root })).len);
    try testing.expectEqual(@as(usize, 0), (try fixture.collect(.{ .line = "echo hi", .status = 0, .cwd = fixture.root })).len);
    try testing.expectEqual(@as(usize, 0), (try fixture.collect(.{ .line = "", .status = 127, .cwd = fixture.root })).len);
}

test "a hint line is dimmed only when colour is wanted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqualStrings("hint: did you mean src?\n", try formatLine(arena, false, "did you mean src?"));
    try testing.expectEqualStrings("\x1b[2mhint: did you mean src?\x1b[0m\n", try formatLine(arena, true, "did you mean src?"));
}

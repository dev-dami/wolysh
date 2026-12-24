//! What the menu says beside a candidate, and its colour.

const std = @import("std");
const os = @import("../../base/os.zig");
const shellmod = @import("../../shell/shell.zig");
const builtins = @import("../../exec/builtin.zig");
const fs = @import("../../base/fs.zig");
const autoload = @import("../../shell/autoload.zig");
const reserved = @import("../../lang/keywords.zig");
const node = @import("../../exec/node.zig");
const testShell = @import("../../testing.zig").shell;
const candidates_mod = @import("../../context/completion/candidates.zig");
const line_mod = @import("../../context/completion/line.zig");

const linux = os.linux;
const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Result = candidates_mod.Result;
const basename = candidates_mod.basename;
const eql = candidates_mod.eql;
const dequote = line_mod.dequote;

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
pub fn variableValue(sh: *Shell, arena: Allocator, name: []const u8) Allocator.Error![]const u8 {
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
    if (reserved.isKeyword(name)) return "keyword";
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
pub fn visible(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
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

test "menu descriptions name each command's kind" {
    var sh = try testShell();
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

//! Reads options and subcommands from the help text of a command.

const std = @import("std");
const line_mod = @import("line.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

const isBlankByte = line_mod.isBlankByte;

// --- helper processes ----------------------------------------------------------------------

/// A name with a one-line description: an option, a subcommand, a ref.
pub const Option = struct {
    name: []const u8,
    description: []const u8 = "",
    /// What the option takes, as the help names it (`FILE`, `DIR`), or
    /// empty for none or an optional value.
    argument: []const u8 = "",
};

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

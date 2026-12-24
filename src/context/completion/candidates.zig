//! A list of candidates: where they came from, their notes and their quoting.

const std = @import("std");
const match_mod = @import("match.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

const wordMatches = match_mod.wordMatches;

pub const Result = struct {
    /// Offset in the line where the replacement begins.
    start: usize,
    /// Complete replacement words, in the order they should be shown.
    items: []const []const u8,
    /// Where the words came from, which tells `describe` what they are.
    kind: Kind = .other,
    /// Descriptions the source supplied, parallel to `items` (empty text
    /// for none), or empty when it supplied none. `describe` prefers them.
    descriptions: []const []const u8 = &.{},
    /// The scan that produced `items` hit its budget, so more candidates may
    /// exist: a list may show it, but nothing may be extended inline from it
    /// as if it were unambiguous.
    partial: bool = false,
};

/// Descriptions by candidate text, filled by the sources that know them
/// (options from `--help`, subcommands, git refs, processes, ...).
pub const Notes = std.StringHashMapUnmanaged([]const u8);

pub fn note(arena: Allocator, notes: *Notes, text: []const u8, description: []const u8) !void {
    if (description.len == 0) return;
    const gop = try notes.getOrPut(arena, text);
    if (!gop.found_existing) gop.value_ptr.* = description;
}

/// The completion source behind a `Result`.
pub const Kind = enum {
    /// Programmable, git, make, hosts, jobs, options...: nothing to describe.
    other,
    /// `$name` references.
    variables,
    /// A command name: builtins, functions, aliases, keywords, `PATH`, and
    /// the paths a command position also completes.
    commands,
    /// Paths only.
    paths,
};

// --- entry point ----------------------------------------------------------------------

/// Escapes a path so it can be typed back into a command line.
pub fn quote(arena: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        switch (c) {
            ' ', '\t', '"', '\'', '$', '*', '?', '[', ']', '\\', '(', ')', '{', '}', '&', '|', ';', '<', '>', '#', '!', '~', '`' => {
                try out.append(arena, '\\');
                try out.append(arena, c);
            },
            else => try out.append(arena, c),
        }
    }
    return out.toOwnedSlice(arena);
}

/// Escapes `text` for the inside of an open `quote_char` quote.
pub fn quoteInside(arena: Allocator, text: []const u8, quote_char: u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (text) |c| {
        if (quote_char == '\'' and c == '\'') {
            try out.appendSlice(arena, "'\\''");
        } else if (quote_char == '"' and std.mem.indexOfScalar(u8, "\"\\$`", c) != null) {
            try out.append(arena, '\\');
            try out.append(arena, c);
        } else {
            try out.append(arena, c);
        }
    }
    return out.items;
}

/// Quotes a whole path, keeping a leading `~` or `~user` unescaped.
pub fn quotePath(arena: Allocator, path: []const u8) ![]const u8 {
    if (path.len > 0 and path[0] == '~') {
        const slash = std.mem.indexOfScalar(u8, path, '/') orelse return path;
        return std.mem.concat(arena, u8, &.{ path[0..slash], try quote(arena, path[slash..]) });
    }
    return quote(arena, path);
}

// --- arguments ---------------------------------------------------------------------------

pub fn basename(path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[slash + 1 ..];
}

pub fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn appendWithSuffix(arena: Allocator, items: *std.ArrayList([]const u8), names: []const []const u8, prefix: []const u8, suffix: []const u8) !void {
    for (names) |name| {
        if (!wordMatches(name, prefix)) continue;
        try items.append(arena, try std.mem.concat(arena, u8, &.{ name, suffix }));
    }
}

// --- helper processes ----------------------------------------------------------------------

pub fn ownLines(gpa: Allocator, names: []const []const u8) ![]const []const u8 {
    const owned = try gpa.alloc([]const u8, names.len);
    for (names, owned) |name, *slot| slot.* = try gpa.dupe(u8, name);
    return owned;
}

pub fn freeLines(gpa: Allocator, names: []const []const u8) void {
    for (names) |name| gpa.free(name);
    gpa.free(names);
}

// --- git ----------------------------------------------------------------------------------

pub fn contains(list: []const []const u8, name: []const u8) bool {
    for (list) |item| {
        if (std.mem.eql(u8, item, name)) return true;
    }
    return false;
}

// --- make, hosts, jobs, users ---------------------------------------------------------------

/// Longest prefix shared by every candidate. The editor inserts this before
/// deciding whether the completion is unambiguous.
pub fn commonPrefix(items: []const []const u8) usize {
    if (items.len == 0) return 0;
    var len = items[0].len;
    for (items[1..]) |item| {
        var i: usize = 0;
        const limit = @min(len, item.len);
        while (i < limit and items[0][i] == item[i]) i += 1;
        len = i;
        if (len == 0) break;
    }
    return len;
}

test "common prefix" {
    const items = [_][]const u8{ "src/main.zig", "src/main_test.zig" };
    try testing.expectEqual(@as(usize, 8), commonPrefix(&items));
}

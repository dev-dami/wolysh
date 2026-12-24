//! Files and directories, and paths typed with shortened directories.

const std = @import("std");
const shellmod = @import("../../shell/shell.zig");
const fs = @import("../../base/fs.zig");
const match_mod = @import("match.zig");
const candidates_mod = @import("candidates.zig");
const line_mod = @import("line.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;

const pathMatches = match_mod.pathMatches;
const startsWithIgnoreCase = match_mod.startsWithIgnoreCase;
const countListing = match_mod.countListing;
const scanEntry = match_mod.scanEntry;
const Notes = candidates_mod.Notes;
const note = candidates_mod.note;
const quote = candidates_mod.quote;
const quoteInside = candidates_mod.quoteInside;
const eql = candidates_mod.eql;
const Context = line_mod.Context;
const dequote = line_mod.dequote;
const openQuote = line_mod.openQuote;

// --- paths -------------------------------------------------------------------------------

/// Which entries a path completion offers. `runnable` is for a command
/// position: directories, and executables once the word names a directory
/// (`./run`), since only then can a file there run. A plain file never can,
/// as fish also judges.
const PathKind = enum { all, dirs, runnable };

fn entryIsDir(arena: Allocator, dir: []const u8, entry: fs.Entry) bool {
    switch (entry.kind) {
        .dir => return true,
        .symlink, .unknown => {
            const full = std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, entry.name }, 0) catch return false;
            return fs.isDir(full);
        },
        else => return false,
    }
}

/// Completes the path in `raw` (as typed) against the filesystem. Matching is
/// case-insensitive; the replacement keeps the quoting the word started. A
/// directory part that does not exist is read as abbreviations, as zsh
/// does: `/u/lo/b` lists `/usr/local/bin/`.
pub fn completePaths(sh: *Shell, arena: Allocator, raw: []const u8, kind: PathKind, items: *std.ArrayList([]const u8)) !void {
    const word = try dequote(arena, raw);
    const quote_char = openQuote(raw);
    const raw_slash = std.mem.lastIndexOfScalar(u8, raw, '/');
    const raw_dir = if (raw_slash) |s| raw[0 .. s + 1] else if (quote_char != null and raw.len > 0 and raw[0] == quote_char.?) raw[0..1] else "";

    const slash = std.mem.lastIndexOfScalar(u8, word, '/');
    const dir_part = if (slash) |s| word[0 .. s + 1] else "";
    const base = if (slash) |s| word[s + 1 ..] else word;

    const dir = if (dir_part.len == 0) "." else try sh.tildeExpand(arena, dir_part);
    if (fs.isDir(try arena.dupeZ(u8, dir)) or dir_part.len == 0 or quote_char != null) {
        return listPaths(arena, raw_dir, dir, base, quote_char, kind, slash != null, items);
    }
    for (try expandAbbreviated(sh, arena, dir_part)) |expanded| {
        try listPaths(arena, expanded.shown, expanded.real, base, null, kind, true, items);
    }
}

/// Adds the entries of `dir` that match `base` to `items`, each as
/// `shown_dir` plus the quoted name and a `/` or closing suffix.
fn listPaths(arena: Allocator, shown_dir: []const u8, dir: []const u8, base: []const u8, quote_char: ?u8, kind: PathKind, in_dir: bool, items: *std.ArrayList([]const u8)) !void {
    var handle = fs.openDir(try arena.dupeZ(u8, dir)) orelse return;
    defer handle.close();
    countListing();

    const allow_hidden = base.len > 0 and base[0] == '.';
    while (handle.next()) |entry| {
        if (!scanEntry()) break;
        if (!allow_hidden and entry.name.len > 0 and entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (!pathMatches(entry.name, base)) continue;
        const is_dir = entryIsDir(arena, dir, entry);
        if (kind == .dirs and !is_dir) continue;
        if (kind == .runnable and !is_dir) {
            if (!in_dir) continue;
            const full = try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, entry.name }, 0);
            if (!fs.isExecutable(full)) continue;
        }

        const name = if (quote_char) |q| try quoteInside(arena, entry.name, q) else try quote(arena, entry.name);
        const suffix: []const u8 = if (is_dir) "/" else if (quote_char) |q| (if (q == '"') "\" " else "' ") else " ";
        try items.append(arena, try std.mem.concat(arena, u8, &.{ shown_dir, name, suffix }));
    }
}

const Expanded = struct {
    /// The directory as it goes into the line, quoted, ending in `/`.
    shown: []const u8,
    /// The directory to read.
    real: []const u8,
};

/// Most directories an abbreviated path may stand for.
const abbreviation_limit = 32;

/// The directories an abbreviated `dir_part` (ending in `/`) stands for:
/// each component that is not a directory as typed matches the directories
/// whose names start with it, ignoring case. A leading `/`, `~` or `~user`
/// stays as typed.
fn expandAbbreviated(sh: *Shell, arena: Allocator, dir_part: []const u8) ![]const Expanded {
    var head_shown: []const u8 = "";
    var head_real: []const u8 = "";
    var rest = dir_part;
    if (rest[0] == '/') {
        head_shown = "/";
        head_real = "/";
    } else if (rest[0] == '~') {
        const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        head_shown = rest[0..end];
        head_real = try sh.tildeExpand(arena, rest[0..end]);
        rest = rest[end..];
    }
    var current: std.ArrayList(Expanded) = .empty;
    try current.append(arena, .{ .shown = head_shown, .real = head_real });

    var parts = std.mem.tokenizeScalar(u8, rest, '/');
    while (parts.next()) |part| {
        var next: std.ArrayList(Expanded) = .empty;
        for (current.items) |at| {
            const sep: []const u8 = if (at.real.len == 0 or at.real[at.real.len - 1] == '/') "" else "/";
            const exact = try std.mem.concat(arena, u8, &.{ at.real, sep, part });
            if (eql(part, ".") or eql(part, "..") or fs.isDir(try arena.dupeZ(u8, exact))) {
                try next.append(arena, .{ .shown = try std.mem.concat(arena, u8, &.{ at.shown, sep, try quote(arena, part) }), .real = exact });
                continue;
            }
            const listing = if (at.real.len == 0) "." else at.real;
            var handle = fs.openDir(try arena.dupeZ(u8, listing)) orelse continue;
            defer handle.close();
            while (handle.next()) |entry| {
                if (next.items.len >= abbreviation_limit or !scanEntry()) break;
                if (entry.name[0] == '.' and part[0] != '.') continue;
                if (!startsWithIgnoreCase(entry.name, part) or !entryIsDir(arena, listing, entry)) continue;
                try next.append(arena, .{
                    .shown = try std.mem.concat(arena, u8, &.{ at.shown, sep, try quote(arena, entry.name) }),
                    .real = try std.mem.concat(arena, u8, &.{ at.real, sep, entry.name }),
                });
            }
        }
        if (next.items.len == 0) return &.{};
        current = next;
    }
    for (current.items) |*expanded| {
        if (expanded.shown.len == 0 or expanded.shown[expanded.shown.len - 1] != '/') {
            expanded.shown = try std.mem.concat(arena, u8, &.{ expanded.shown, "/" });
        }
    }
    return current.items;
}

/// Plain path names for `-f`/`-d` actions: unquoted, no suffixes.
pub fn pathNames(sh: *Shell, arena: Allocator, word: []const u8, kind: PathKind, out: *std.ArrayList([]const u8)) !void {
    const slash = std.mem.lastIndexOfScalar(u8, word, '/');
    const dir_part = if (slash) |s| word[0 .. s + 1] else "";
    const base = if (slash) |s| word[s + 1 ..] else word;
    const dir = if (dir_part.len == 0) "." else try sh.tildeExpand(arena, dir_part);
    var handle = fs.openDir(try arena.dupeZ(u8, dir)) orelse return;
    defer handle.close();
    countListing();

    const allow_hidden = base.len > 0 and base[0] == '.';
    while (handle.next()) |entry| {
        if (!scanEntry()) break;
        if (!allow_hidden and entry.name.len > 0 and entry.name[0] == '.') continue;
        if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
        if (!std.mem.startsWith(u8, entry.name, base)) continue;
        if (kind == .dirs and !entryIsDir(arena, dir, entry)) continue;
        try out.append(arena, try std.mem.concat(arena, u8, &.{ dir_part, entry.name }));
    }
}

// --- cd, processes, signals, man pages ------------------------------------------------------

/// Directories under each `CDPATH` entry, for a relative word, as zsh offers
/// them. Each is described by the entry it comes from.
pub fn completeCdpath(sh: *Shell, arena: Allocator, ctx: Context, items: *std.ArrayList([]const u8), notes: *Notes) !void {
    const word = ctx.word;
    if (word.len > 0 and (word[0] == '/' or word[0] == '.' or word[0] == '~')) return;
    if (openQuote(ctx.raw) != null) return;
    const text = sh.getEnv("CDPATH") orelse switch (sh.getVar("CDPATH") orelse return) {
        .string => |t| t,
        else => return,
    };
    const slash = std.mem.lastIndexOfScalar(u8, word, '/');
    const sub = if (slash) |at| word[0 .. at + 1] else "";
    const base = if (slash) |at| word[at + 1 ..] else word;
    var entries = std.mem.splitScalar(u8, text, ':');
    while (entries.next()) |entry| {
        if (entry.len == 0 or eql(entry, ".")) continue;
        const dir = try std.mem.concat(arena, u8, &.{ try sh.tildeExpand(arena, entry), "/", sub });
        var found: std.ArrayList([]const u8) = .empty;
        try listPaths(arena, try quote(arena, sub), dir, base, null, .dirs, true, &found);
        for (found.items) |candidate| {
            try items.append(arena, candidate);
            try note(arena, notes, candidate, entry);
        }
    }
}

//! Offers the options of a command, less those already typed.

const std = @import("std");
const match_mod = @import("../../context/completion/match.zig");
const candidates_mod = @import("../../context/completion/candidates.zig");
const line_mod = @import("../../context/completion/line.zig");
const helptext = @import("../../context/completion/helptext.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

const wordMatches = match_mod.wordMatches;
const Notes = candidates_mod.Notes;
const note = candidates_mod.note;
const eql = candidates_mod.eql;
const Context = line_mod.Context;
const parseLine = line_mod.parseLine;
const Option = helptext.Option;

// --- arguments ---------------------------------------------------------------------------

pub fn findOption(options: []const Option, name: []const u8) ?Option {
    for (options) |option| {
        if (eql(option.name, name)) return option;
    }
    // `--output FILE` is listed as `--output=FILE`, and the other way round.
    const bare = std.mem.trimEnd(u8, name, "=");
    for (options) |option| {
        if (eql(std.mem.trimEnd(u8, option.name, "="), bare)) return option;
    }
    return null;
}

fn optionUsed(ctx: Context, name: []const u8) bool {
    const takes_value = std.mem.endsWith(u8, name, "=");
    for (ctx.words, 0..) |used, index| {
        if (index == ctx.cword) continue;
        if (takes_value) {
            if (std.mem.startsWith(u8, used, name)) return true;
        } else if (eql(used, name)) {
            return true;
        }
    }
    return false;
}

/// Adds option candidates with their descriptions; ones that take a value
/// (`--file=`) get no trailing space. A word of `-` offers every option,
/// `--` only the long ones. Options already on the line are left out, as
/// zsh does.
pub fn appendOptions(arena: Allocator, items: *std.ArrayList([]const u8), notes: *Notes, options: []const Option, word: []const u8, ctx: Context) !void {
    for (options) |option| {
        if (!wordMatches(option.name, word)) continue;
        if (optionUsed(ctx, option.name)) continue;
        const suffix: []const u8 = if (std.mem.endsWith(u8, option.name, "=")) "" else " ";
        const text = try std.mem.concat(arena, u8, &.{ option.name, suffix });
        try items.append(arena, text);
        try note(arena, notes, text, option.description);
    }
}

test "options already on the line are not offered again" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ctx = try parseLine(arena, "ls --all --block-size=1 --", 26);
    try testing.expect(optionUsed(ctx, "--all"));
    try testing.expect(optionUsed(ctx, "--block-size="));
    try testing.expect(!optionUsed(ctx, "--almost-all"));
}

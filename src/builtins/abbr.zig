//! `abbr`: fish-style abbreviations.
//!
//! An abbreviation is a name the line editor replaces with its expansion when
//! you press Space or Enter after it in command position, so you see (and
//! history records) the full text. The builtin only edits `Shell.abbrs`;
//! nothing expands outside the interactive editor, as in fish.

const std = @import("std");
const builtins = @import("builtins.zig");
const quote = @import("../base/quote.zig");

const Ctx = builtins.Ctx;

const Mode = enum { add, erase, list, query };

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

pub fn run(ctx: Ctx) u8 {
    var mode: ?Mode = null;
    var i: usize = 1;
    while (i < ctx.argv.len) : (i += 1) {
        const arg = ctx.argv[i];
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;
        const chosen: Mode = if (std.mem.eql(u8, arg, "-a") or std.mem.eql(u8, arg, "--add"))
            .add
        else if (std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--erase"))
            .erase
        else if (std.mem.eql(u8, arg, "-l") or std.mem.eql(u8, arg, "--list") or std.mem.eql(u8, arg, "-s") or std.mem.eql(u8, arg, "--show"))
            .list
        else if (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--query"))
            .query
        else {
            ctx.errFmt("wsh: abbr: {s}: invalid option\n", .{arg});
            return 2;
        };
        if (mode != null and mode.? != chosen) {
            ctx.err("wsh: abbr: cannot combine options\n");
            return 2;
        }
        mode = chosen;
    }
    const rest = ctx.argv[i..];
    const chosen = mode orelse if (rest.len == 0) Mode.list else Mode.add;

    switch (chosen) {
        .list => return list(ctx),
        .add => {
            if (rest.len < 2) {
                ctx.err("wsh: abbr: usage: abbr -a NAME EXPANSION...\n");
                return 2;
            }
            const name = rest[0];
            if (!validName(name)) {
                ctx.errFmt("wsh: abbr: {s}: invalid name\n", .{name});
                return 2;
            }
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(ctx.sh.gpa);
            for (rest[1..], 0..) |word, n| {
                if (n > 0) text.append(ctx.sh.gpa, ' ') catch return 1;
                text.appendSlice(ctx.sh.gpa, word) catch return 1;
            }
            ctx.sh.setAbbr(name, text.items) catch return 1;
            return 0;
        },
        .erase => {
            if (rest.len == 0) {
                ctx.err("wsh: abbr: expected a name\n");
                return 2;
            }
            var status: u8 = 0;
            for (rest) |name| {
                if (!ctx.sh.eraseAbbr(name)) {
                    ctx.errFmt("wsh: abbr: no abbreviation named {s}\n", .{name});
                    status = 1;
                }
            }
            return status;
        },
        .query => {
            for (rest) |name| {
                if (ctx.sh.getAbbr(name) != null) return 0;
            }
            return 1;
        },
    }
}

/// Names are single words: no blanks, and nothing the shell would split.
fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| {
        switch (c) {
            ' ', '\t', '\n', '\'', '"', '\\', '|', '&', ';', '<', '>', '(', ')', '$', '`' => return false,
            else => {},
        }
    }
    return true;
}

/// One re-runnable `abbr -a -- NAME EXPANSION` line per abbreviation, sorted.
fn list(ctx: Ctx) u8 {
    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var names: std.ArrayList([]const u8) = .empty;
    var it = ctx.sh.abbrs.keyIterator();
    while (it.next()) |key| names.append(arena, key.*) catch return 1;
    std.mem.sort([]const u8, names.items, {}, lessThan);
    var out: std.ArrayList(u8) = .empty;
    for (names.items) |name| {
        // `--` so a name such as `-g` replays as a name, not an option.
        out.appendSlice(arena, "abbr -a -- ") catch return 1;
        quote.appendWord(&out, arena, name) catch return 1;
        out.append(arena, ' ') catch return 1;
        quote.appendWord(&out, arena, ctx.sh.getAbbr(name).?) catch return 1;
        out.append(arena, '\n') catch return 1;
    }
    ctx.out(out.items);
    return 0;
}

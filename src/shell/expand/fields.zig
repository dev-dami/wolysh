//! Collects a word's text and splits it into fields.

const std = @import("std");
const glob = @import("../glob.zig");
const expand = @import("../expand.zig");
const scan = @import("scan.zig");

const Expander = expand.Expander;
const Error = scan.Error;

pub fn appendRaw(self: *Expander, bytes: []const u8) Error!void {
    if (bytes.len == 0) return;
    try self.buf.appendSlice(self.arena, bytes);
    self.active = true;
}

/// Appends text from a quoted context, protecting it from splitting and
/// globbing.
pub fn appendQuoted(self: *Expander, bytes: []const u8) Error!void {
    self.active = true;
    if (bytes.len == 0) return;
    if (self.mode == .literal) {
        try self.buf.appendSlice(self.arena, bytes);
        return;
    }
    if (self.mode == .pattern) {
        // Every byte, so `&` in a replacement and extglob operators stay
        // literal too.
        for (bytes) |b| try self.buf.appendSlice(self.arena, &.{ '\\', b });
        return;
    }
    if (self.mode == .regex) {
        for (bytes) |b| {
            if (std.mem.indexOfScalar(u8, "\\.[]*^$()+?{}|", b) != null) try self.buf.append(self.arena, '\\');
            try self.buf.append(self.arena, b);
        }
        return;
    }
    var i: usize = 0;
    while (i < bytes.len) {
        const end = scan.runEnd(bytes, i, " \t\n\r*?[]\\()|");
        try self.buf.appendSlice(self.arena, bytes[i..end]);
        if (end == bytes.len) return;
        try self.buf.appendSlice(self.arena, &.{ '\\', bytes[end] });
        i = end + 1;
    }
}

/// Appends an unquoted value, splitting it into fields on `IFS`.
pub fn appendSplitRaw(self: *Expander, bytes: []const u8) Error!void {
    if (self.mode != .command_word) return self.appendRaw(bytes);
    if (bytes.len == 0) return;
    // The separators, and those of them that are IFS whitespace.
    var seps: std.StaticBitSet(256) = .initEmpty();
    var white: std.StaticBitSet(256) = .initEmpty();
    for (try self.separators()) |c| {
        seps.set(c);
        if (c == ' ' or c == '\t' or c == '\n') white.set(c);
    }
    var i: usize = 0;
    while (i < bytes.len) {
        if (white.isSet(bytes[i])) {
            i = skipSet(bytes, i, &white);
            // Whitespace touching a non-whitespace delimiter is part of
            // the same delimiter, which can be a field of its own.
            if (i < bytes.len and seps.isSet(bytes[i])) {
                i = skipSet(bytes, i + 1, &white);
                try self.closeField();
            } else if (self.active) {
                try self.flush();
            }
            continue;
        }
        if (seps.isSet(bytes[i])) {
            try self.closeField();
            i = skipSet(bytes, i + 1, &white);
            continue;
        }
        const start = i;
        while (i < bytes.len and !seps.isSet(bytes[i])) i += 1;
        try self.appendExpanded(bytes[start..i]);
    }
}

fn skipSet(bytes: []const u8, from: usize, set: *const std.StaticBitSet(256)) usize {
    var i = from;
    while (i < bytes.len and set.isSet(bytes[i])) i += 1;
    return i;
}

/// Expansion output keeps its glob characters live, but a backslash in it
/// is data, not an escape: `x='a\b'; echo $x` prints `a\b`.
pub fn appendExpanded(self: *Expander, bytes: []const u8) Error!void {
    var start: usize = 0;
    for (bytes, 0..) |b, i| {
        if (b != '\\') continue;
        try self.appendRaw(bytes[start..i]);
        try self.appendRaw("\\\\");
        start = i + 1;
    }
    try self.appendRaw(bytes[start..]);
}

/// Ends the current field. A delimiter with nothing before it still yields
/// an (empty) field when the delimiter is not IFS whitespace.
pub fn closeField(self: *Expander) Error!void {
    if (self.active) return self.flush();
    const out = self.out orelse return;
    try out.append(self.arena, "");
}

/// The value of `IFS`. Splitting asks for every unquoted expansion, so an
/// unset one skips the search through the computed variables.
pub fn separators(self: *Expander) Error![]const u8 {
    if (!self.sh.vars.contains("IFS")) return " \t\n";
    return self.textOf(self.sh.getVar("IFS") orelse return " \t\n");
}

/// Emits the pending field, globbing it when it still has live
/// metacharacters. Does nothing outside command words.
pub fn flush(self: *Expander) Error!void {
    if (self.mode != .command_word) return;
    if (!self.active) {
        self.buf.clearRetainingCapacity();
        return;
    }
    self.active = false;
    const field = self.buf.items;
    const out = self.out orelse unreachable;

    // Nothing to glob and no escape to remove. An extglob group has a `(`.
    if (scan.runEnd(field, 0, "\\*?[(") == field.len) {
        try out.append(self.arena, try self.arena.dupe(u8, field));
        self.buf.clearRetainingCapacity();
        return;
    }

    const options = self.sh.options;

    if (!options.noglob and glob.hasMetaOpts(field, options.extglob)) {
        var matches: std.ArrayList([]const u8) = .empty;
        const found = try glob.globWith(self.arena, field, &matches, .{
            .dotglob = options.dotglob,
            .nocase = options.nocaseglob,
            .globstar = options.globstar,
            .extglob = options.extglob,
        });
        if (found) {
            for (matches.items) |m| try out.append(self.arena, m);
            self.buf.clearRetainingCapacity();
            return;
        }
        if (options.failglob) {
            const pattern = try glob.unescape(self.arena, field);
            self.buf.clearRetainingCapacity();
            self.report("no match", pattern);
            return error.ExecutionFailed;
        }
        if (options.nullglob) {
            self.buf.clearRetainingCapacity();
            return;
        }
    }

    const text = try glob.unescape(self.arena, field);
    self.buf.clearRetainingCapacity();
    try out.append(self.arena, text);
}

pub fn emit(self: *Expander, text: []const u8, quoted: bool) Error!void {
    if (quoted) {
        try self.appendQuoted(text);
    } else {
        try self.appendSplitRaw(text);
    }
}

/// The fields of `$@`, `${name[@]}` and similar. `@`, quoted: one field
/// per item, so `"$@"` with no parameters yields no field. `*`, quoted:
/// the items joined by the first character of `IFS` in one field (empty
/// when there are none). Unquoted, each item is split. A single-value
/// context such as an assignment joins `@` with spaces and `*` with `IFS`.
pub fn emitList(self: *Expander, items: []const []const u8, star: bool, quoted: bool) Error!void {
    if (star or self.mode != .command_word) {
        const sep = if (star) try self.starSeparator() else " ";
        if (self.mode != .command_word) self.active = true;
        for (items, 0..) |item, idx| {
            if (idx != 0) try self.emit(sep, quoted);
            try self.emit(item, quoted);
        }
        return;
    }
    for (items, 0..) |item, idx| {
        if (idx != 0) try self.flush();
        if (quoted) try self.appendQuoted(item) else try self.appendSplitRaw(item);
    }
    if (quoted and items.len == 0 and self.buf.items.len == 0) self.active = false;
}

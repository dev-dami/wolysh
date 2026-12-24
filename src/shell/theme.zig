//! Colour theme for the line editor, set by the `color_*` config variables.
//!
//! A value is a space-separated list of attribute names (`bold`, `dim`,
//! `underline`), colour names (`red`, `bright-blue`, ...) and `#rrggbb`
//! truecolor. Each is turned into one SGR escape sequence when the config is
//! applied, so rendering a line never parses or allocates. An empty slot means
//! "use the built-in colour".

const std = @import("std");

/// One ready-to-write escape sequence, stored inline.
pub const Slot = struct {
    buf: [48]u8 = undefined,
    len: u8 = 0,

    pub fn get(self: *const Slot) []const u8 {
        return self.buf[0..self.len];
    }

    pub fn orElse(self: *const Slot, fallback: []const u8) []const u8 {
        return if (self.len == 0) fallback else self.buf[0..self.len];
    }

    /// Parses `spec`; an unusable spec leaves the slot unset (built-in colour).
    pub fn set(self: *Slot, spec: []const u8) void {
        self.len = 0;
        var out: [48]u8 = undefined;
        var n: usize = 0;
        out[0] = 0x1b;
        out[1] = '[';
        n = 2;
        var any = false;
        var words = std.mem.tokenizeAny(u8, spec, " \t,");
        while (words.next()) |word| {
            var code_buf: [20]u8 = undefined;
            const code = parseWord(word, &code_buf) orelse return;
            const need = code.len + @intFromBool(any) + 1;
            if (n + need > out.len) return;
            if (any) {
                out[n] = ';';
                n += 1;
            }
            @memcpy(out[n .. n + code.len], code);
            n += code.len;
            any = true;
        }
        if (!any) return;
        out[n] = 'm';
        n += 1;
        self.buf = out;
        self.len = @intCast(n);
    }
};

/// Whether `spec` names a colour: an unusable one leaves the slot unset, so
/// the slot keeps the built-in colour.
pub fn specUsable(spec: []const u8) bool {
    var slot: Slot = .{};
    slot.set(spec);
    return slot.len != 0;
}

pub const Theme = struct {
    command: Slot = .{},
    @"error": Slot = .{},
    param: Slot = .{},
    quote: Slot = .{},
    operator: Slot = .{},
    comment: Slot = .{},
    suggestion: Slot = .{},
    path: Slot = .{},
};

const names = [_][]const u8{ "black", "red", "green", "yellow", "blue", "magenta", "cyan", "white" };

fn parseWord(word: []const u8, buf: *[20]u8) ?[]const u8 {
    if (std.mem.eql(u8, word, "bold")) return "1";
    if (std.mem.eql(u8, word, "dim")) return "2";
    if (std.mem.eql(u8, word, "italic")) return "3";
    if (std.mem.eql(u8, word, "underline")) return "4";
    if (word.len == 7 and word[0] == '#') {
        const r = std.fmt.parseInt(u8, word[1..3], 16) catch return null;
        const g = std.fmt.parseInt(u8, word[3..5], 16) catch return null;
        const b = std.fmt.parseInt(u8, word[5..7], 16) catch return null;
        return std.fmt.bufPrint(buf, "38;2;{d};{d};{d}", .{ r, g, b }) catch null;
    }
    var name = word;
    var base: u8 = 30;
    if (std.mem.startsWith(u8, name, "bright-")) {
        name = name["bright-".len..];
        base = 90;
    }
    for (names, 0..) |candidate, i| {
        if (std.mem.eql(u8, candidate, name)) {
            return std.fmt.bufPrint(buf, "{d}", .{base + i}) catch null;
        }
    }
    return null;
}

test "colour specs become one SGR sequence" {
    var slot: Slot = .{};
    slot.set("bold bright-red");
    try std.testing.expectEqualStrings("\x1b[1;91m", slot.get());
    slot.set("#ff8000");
    try std.testing.expectEqualStrings("\x1b[38;2;255;128;0m", slot.get());
    slot.set("magenta");
    try std.testing.expectEqualStrings("\x1b[35m", slot.get());
    slot.set("underline");
    try std.testing.expectEqualStrings("\x1b[4m", slot.get());
    // An unknown word leaves the slot unset.
    slot.set("chartreuse");
    try std.testing.expectEqual(@as(usize, 0), slot.get().len);
    slot.set("");
    try std.testing.expectEqual(@as(usize, 0), slot.get().len);
}

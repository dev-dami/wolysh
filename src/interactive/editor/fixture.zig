//! What the tests of this folder share.

const std = @import("std");
const shellmod = @import("../../shell/shell.zig");
const editor = @import("../editor.zig");
const keys = @import("keys.zig");

const Shell = shellmod.Shell;

const Editor = editor.Editor;
const Key = keys.Key;

pub fn typeText(ed: *Editor, text: []const u8) void {
    var i: usize = 0;
    while (i < text.len) {
        const len = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        if (len == 1) {
            _ = ed.handleKey(.{ .byte = text[i] });
        } else {
            var key: Key = .{ .utf8 = .{ .bytes = undefined, .len = @intCast(len) } };
            @memcpy(key.utf8.bytes[0..len], text[i .. i + len]);
            _ = ed.handleKey(key);
        }
        i += len;
    }
}

pub fn lowTierFixture(sh: *Shell) !void {
    const names = [_][]const u8{ "ZQ_01", "ZQ_02", "ZQ_03", "ZQ_04", "ZQ_05", "ZQ_06", "ZQ_07", "ZQ_08", "ZQ_09", "ZQ_10", "ZQ_11", "ZQ_12" };
    for (names) |name| try sh.setVar(name, .{ .string = "x" });
}

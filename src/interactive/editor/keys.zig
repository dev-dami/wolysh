//! Reads keys and pastes from the terminal.

const std = @import("std");
const term = @import("../../base/term.zig");
const proc = @import("../../base/proc.zig");
const editor = @import("../editor.zig");

const Editor = editor.Editor;

pub const Key = union(enum) {
    eof,
    byte: u8,
    /// A complete multi-byte UTF-8 sequence.
    utf8: struct { bytes: [4]u8, len: u3 },
    /// A byte to insert as-is, read after Ctrl-V.
    literal: u8,
    escape,
    alt: u8,
    up,
    down,
    left,
    right,
    home,
    end,
    delete,
    word_left,
    word_right,
    page_up,
    page_down,
    paste_start,
    /// Shift-Tab (`CSI Z`).
    back_tab,
    /// Ctrl-Shift-Z, as a terminal with extended keys reports it.
    redo,
    resize,
    /// A job may have ended while the editor waited (`set -b`).
    child,
    unknown,
};

pub fn readRawByte(self: *Editor) ?u8 {
    if (self.pending_byte) |b| {
        self.pending_byte = null;
        return b;
    }
    return term.readByte(self.in_fd);
}

pub fn readByteTimeout(self: *Editor, ms: i32) ?u8 {
    if (self.pending_byte) |b| {
        self.pending_byte = null;
        return b;
    }
    return term.readByteTimeout(self.in_fd, ms);
}

pub fn readKey(self: *Editor) Key {
    const b = blk: {
        if (self.pending_byte) |byte| {
            self.pending_byte = null;
            break :blk byte;
        }
        while (true) {
            switch (term.readByteInterruptible(self.in_fd)) {
                .byte => |byte| break :blk byte,
                .eof => return .eof,
                .interrupted => {
                    if (term.takeResize()) return .resize;
                    if (proc.hangupPending()) return .eof;
                    if (term.takeChild()) return .child;
                    // A session request is checked before the `set -b`
                    // fallback, which would otherwise hide it: the
                    // request stays unread until the editor returns.
                    if (term.wakePending()) {
                        self.woken = true;
                        return .eof;
                    }
                    if (self.sh.notifiesAtOnce()) return .child;
                },
            }
        }
    };

    if (b >= 0xC0) return self.readUtf8(b);
    if (b != 0x1b) return .{ .byte = b };

    var second = self.readByteTimeout(30) orelse return .escape;
    // `ESC ESC [ C` is Alt-Right from terminals that prefix arrows with
    // an extra escape; treat it as the Alt-modified arrow.
    var alt_prefix = false;
    if (second == 0x1b) {
        const third = self.readByteTimeout(30) orelse return .{ .alt = second };
        if (third != '[' and third != 'O') {
            self.pending_byte = third;
            return .{ .alt = second };
        }
        alt_prefix = true;
        second = third;
    }
    if (second != '[' and second != 'O') return .{ .alt = second };

    var params: [16]u8 = undefined;
    var count: usize = 0;
    while (count < params.len) {
        const c = self.readByteTimeout(30) orelse return .unknown;
        if (c >= 0x20 and c <= 0x3f) {
            params[count] = c;
            count += 1;
            continue;
        }
        return decodeCsi(params[0..count], c, alt_prefix);
    }
    return .unknown;
}

/// Collects the continuation bytes of a UTF-8 sequence so a character is
/// inserted whole, never one byte at a time.
pub fn readUtf8(self: *Editor, lead: u8) Key {
    const len = std.unicode.utf8ByteSequenceLength(lead) catch return .{ .byte = lead };
    var key: Key = .{ .utf8 = .{ .bytes = undefined, .len = @intCast(len) } };
    key.utf8.bytes[0] = lead;
    var i: usize = 1;
    while (i < len) : (i += 1) {
        const next = self.readByteTimeout(30) orelse return .{ .byte = lead };
        if (next & 0xC0 != 0x80) {
            self.pending_byte = next;
            return .{ .byte = lead };
        }
        key.utf8.bytes[i] = next;
    }
    return key;
}

pub fn decodeCsi(params: []const u8, final: u8, alt_prefix: bool) Key {
    const ctrl = std.mem.endsWith(u8, params, ";5");
    const alt = alt_prefix or std.mem.endsWith(u8, params, ";3");

    return switch (final) {
        'A' => .up,
        'B' => .down,
        'C' => if (ctrl or alt) .word_right else .right,
        'D' => if (ctrl or alt) .word_left else .left,
        'H' => .home,
        'F' => .end,
        'Z' => .back_tab,
        // Ctrl-Shift-Z with extended keys: the key's code point (either
        // case) and the Shift+Ctrl modifier.
        'u' => if (std.mem.eql(u8, params, "90;6") or std.mem.eql(u8, params, "122;6")) .redo else .unknown,
        '~' => blk: {
            const number = std.fmt.parseInt(u32, params, 10) catch 0;
            break :blk switch (number) {
                1, 7 => .home,
                4, 8 => .end,
                3 => .delete,
                5 => .page_up,
                6 => .page_down,
                200 => .paste_start,
                else => .unknown,
            };
        },
        else => .unknown,
    };
}

/// Reads a bracketed paste up to `ESC[201~` and inserts it literally.
pub fn readPaste(self: *Editor) void {
    var data: std.ArrayList(u8) = .empty;
    defer data.deinit(self.sh.gpa);
    const end_marker = term.paste_end;
    var matched: usize = 0;
    // A generous timeout: the end marker is only missing if the terminal
    // is broken, and the paste must not be cut short under load.
    while (self.readByteTimeout(1000)) |b| {
        if (b == end_marker[matched]) {
            matched += 1;
            if (matched == end_marker.len) break;
            continue;
        }
        if (matched > 0) {
            data.appendSlice(self.sh.gpa, end_marker[0..matched]) catch return;
            matched = 0;
            if (b == end_marker[0]) {
                matched = 1;
                continue;
            }
        }
        data.append(self.sh.gpa, b) catch return;
    }
    self.insertPaste(data.items);
}

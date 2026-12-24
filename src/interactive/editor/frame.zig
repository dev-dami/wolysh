//! Lays text out in terminal rows, and draws only what changed.

const std = @import("std");
const wcwidth = @import("../../base/wcwidth.zig");

const testing = std.testing;

/// The fewest screen rows the completion menu opens on: one for the
/// cursor's row and the rest for the menu.
pub const menu_screen_min = 4;

/// Display width of `text` in terminal columns, ignoring ANSI escape
/// sequences and other control bytes. Used for prompts and hints, which are
/// written to the terminal as they are.
pub fn displayWidth(text: []const u8) usize {
    var width: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] == 0x1b) {
            i = escapeEnd(text, i);
            continue;
        }
        const decoded = wcwidth.decodeAt(text, i);
        i += decoded.len;
        if (decoded.cp < 0x20 or decoded.cp == 0x7f) continue;
        width += wcwidth.codepointWidth(decoded.cp);
    }
    return width;
}

/// Index after the escape sequence starting at `text[i] == ESC`: CSI
/// (`ESC [ ... final`), OSC (`ESC ] ... BEL` or `ESC ] ... ESC \`), or a
/// two-byte escape.
pub fn escapeEnd(text: []const u8, start: usize) usize {
    var i = start + 1;
    if (i >= text.len) return i;
    switch (text[i]) {
        '[' => {
            i += 1;
            while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) i += 1;
            return @min(i + 1, text.len);
        },
        ']' => {
            while (i < text.len) : (i += 1) {
                if (text[i] == 0x07) return i + 1;
                if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') return i + 2;
            }
            return text.len;
        },
        else => return i + 1,
    }
}

pub fn isControl(c: u8) bool {
    return c < 0x20 or c == 0x7f;
}

/// A spot in a frame, in rows below the first prompt row and columns. `col
/// == width` is a row filled to the right margin: the terminal keeps the
/// cursor on the last column until the next character wraps it.
pub const Pos = struct {
    row: usize = 0,
    col: usize = 0,

    /// Where a character `w` columns wide starts from here. One that does
    /// not fit wraps whole to the next row, so a wide character at the
    /// margin leaves the last column empty, as terminals draw it.
    fn place(self: Pos, w: usize, width: usize) Pos {
        if (self.col > 0 and self.col + w > width) return .{ .row = self.row + 1 };
        return self;
    }

    /// The pending wrap made real: a full row ends on the next row's first
    /// column, where the frame puts the cursor and the next line.
    pub fn settled(self: Pos, width: usize) Pos {
        if (self.col >= width) return .{ .row = self.row + 1 };
        return self;
    }
};

/// How text is measured. A prompt is written as it is, so escape sequences
/// and control bytes take no room; buffer text is drawn with each control
/// character in caret notation, two one-column characters.
const Measure = enum { prompt, buffer };

/// One step of `layout`: the character at `text[i]` drawn from `pos`.
const Step = struct { pos: Pos, next: usize };

pub fn layoutStep(pos: Pos, text: []const u8, i: usize, width: usize, measure: Measure) Step {
    const c = text[i];
    if (isControl(c)) {
        if (measure == .prompt) {
            return .{ .pos = pos, .next = if (c == 0x1b) escapeEnd(text, i) else i + 1 };
        }
        // `^` and the letter wrap independently, like any two characters.
        var at = pos.place(1, width);
        at.col += 1;
        at = at.place(1, width);
        at.col += 1;
        return .{ .pos = at, .next = i + 1 };
    }
    const next = wcwidth.nextCluster(text, i);
    const w = wcwidth.width(text[i..next]);
    if (w == 0) return .{ .pos = pos, .next = next };
    var at = pos.place(w, width);
    at.col += w;
    return .{ .pos = at, .next = next };
}

/// Where drawing `text` from `start` leaves the cursor on a terminal
/// `width` columns wide.
pub fn layout(start: Pos, text: []const u8, width: usize, measure: Measure) Pos {
    var pos = start;
    var i: usize = 0;
    while (i < text.len) {
        const step = layoutStep(pos, text, i, width, measure);
        pos = step.pos;
        i = step.next;
    }
    return pos;
}

/// Where the cursor shows in front of `text[i]` (buffer text) when the
/// text before it ends at `before`: on the character's cell, which for a
/// character that wraps is the next row, or after the end of the line.
pub fn cursorCell(before: Pos, text: []const u8, i: usize, width: usize) Pos {
    if (i < text.len and text[i] != '\n') {
        const w = if (isControl(text[i])) 1 else wcwidth.width(text[i..wcwidth.nextCluster(text, i)]);
        if (w > 0) return before.place(w, width);
    }
    return before.settled(width);
}

/// Copies a frame to `out`, keeping only rows `first..last` (inclusive) of
/// the layout. Escape sequences are always copied so colours stay right;
/// the line breaks and characters outside the window are dropped, so the
/// window is drawn from the current cursor row without scrolling past the
/// bottom of the screen.
pub fn writeRows(out: *std.Io.Writer, frame: []const u8, width: usize, first: usize, last: usize) void {
    var pos: Pos = .{};
    var i: usize = 0;
    while (i < frame.len) {
        const c = frame[i];
        if (c == 0x1b) {
            const end = escapeEnd(frame, i);
            out.writeAll(frame[i..end]) catch {};
            i = end;
            continue;
        }
        if (c == '\r') {
            pos.col = 0;
            if (pos.row >= first and pos.row <= last) out.writeByte('\r') catch {};
            i += 1;
            continue;
        }
        if (c == '\n') {
            if (pos.row >= first and pos.row < last) out.writeByte('\n') catch {};
            pos = .{ .row = pos.row + 1 };
            i += 1;
            continue;
        }
        // A character ends on the row it was drawn on.
        const step = layoutStep(pos, frame, i, width, .prompt);
        if (step.pos.row >= first and step.pos.row <= last) out.writeAll(frame[i..step.next]) catch {};
        pos = step.pos;
        i = step.next;
    }
}

/// The last place at or before `limit` where `frame` can be cut cleanly (not
/// inside an escape sequence or a character cluster), and the cell the
/// layout reaches there.
fn cutPoint(frame: []const u8, limit: usize, width: usize) struct { at: usize, pos: Pos } {
    var pos: Pos = .{};
    var i: usize = 0;
    while (i < frame.len) {
        var next: usize = undefined;
        var at = pos;
        switch (frame[i]) {
            0x1b => next = escapeEnd(frame, i),
            '\r' => {
                next = i + 1;
                at.col = 0;
            },
            '\n' => {
                next = i + 1;
                at = .{ .row = pos.row + 1 };
            },
            else => {
                const step = layoutStep(pos, frame, i, width, .prompt);
                next = step.next;
                at = step.pos;
            },
        }
        if (next > limit) break;
        pos = at;
        i = next;
    }
    return .{ .at = i, .pos = pos };
}

/// The SGR sequences still in force after `frame[0..upto]`, collected into
/// `buf`: everything since the last reset. Null when they do not fit, which
/// makes the caller redraw the whole frame instead.
fn activeSgr(frame: []const u8, upto: usize, buf: []u8) ?[]const u8 {
    var len: usize = 0;
    var i: usize = 0;
    while (i < upto) {
        if (frame[i] != 0x1b) {
            i += 1;
            continue;
        }
        const end = escapeEnd(frame, i);
        const seq = frame[i..@min(end, upto)];
        i = end;
        if (seq.len < 3 or seq[1] != '[' or seq[seq.len - 1] != 'm') continue;
        const params = seq[2 .. seq.len - 1];
        const first = params[0 .. std.mem.indexOfScalar(u8, params, ';') orelse params.len];
        // `ESC[m` and `ESC[0m` clear every attribute; `ESC[0;31m` clears them
        // and sets more, so it is kept as it is.
        const resets = first.len == 0 or std.mem.eql(u8, first, "0") or std.mem.eql(u8, first, "00");
        if (resets) len = 0;
        if (resets and (params.len == 0 or std.mem.eql(u8, params, "0") or std.mem.eql(u8, params, "00"))) continue;
        if (len + seq.len > buf.len) return null;
        @memcpy(buf[len..][0..seq.len], seq);
        len += seq.len;
    }
    return buf[0..len];
}

/// Moves the terminal cursor from one cell of a frame to another with
/// relative sequences; both cells are on rows the frame already drew.
fn moveCursor(out: *std.Io.Writer, from: Pos, to: Pos) void {
    if (to.row < from.row) out.print("\x1b[{d}A", .{from.row - to.row}) catch {};
    if (to.row > from.row) out.print("\x1b[{d}B", .{to.row - from.row}) catch {};
    if (to.col > from.col) out.print("\x1b[{d}C", .{to.col - from.col}) catch {};
    if (to.col < from.col) out.print("\x1b[{d}D", .{from.col - to.col}) catch {};
}

/// Writes to `out` what turns the drawn frame `old` (cursor left at
/// `old_cursor`) into `new` (cursor wanted at `new_cursor`) on a terminal
/// `width` columns wide, touching only the cells that changed: it starts at
/// the first differing cell (backed up to the start of an escape sequence or
/// character) and erases to the end of the row only when `new` ends before
/// `old`. Returns false, writing nothing, when it is not sure: a changed
/// part that spans rows or reaches the right margin, where wrapping and wide
/// characters make the cell arithmetic unsafe. The caller then redraws the
/// whole frame. Both frames are the command rows only (no menu).
pub fn diffFrames(out: *std.Io.Writer, old: []const u8, new: []const u8, old_cursor: Pos, new_cursor: Pos, width: usize) bool {
    if (width < 2) return false;
    var b: usize = 0;
    const limit = @min(old.len, new.len);
    while (b < limit and old[b] == new[b]) b += 1;
    var start: Pos = .{};
    while (true) {
        const o = cutPoint(old, b, width);
        const n = cutPoint(new, b, width);
        start = o.pos;
        const cut = @min(o.at, n.at);
        if (cut == b) break;
        b = cut;
    }
    const old_tail = old[b..];
    const new_tail = new[b..];
    if (std.mem.indexOfAny(u8, old_tail, "\r\n") != null) return false;
    if (std.mem.indexOfAny(u8, new_tail, "\r\n") != null) return false;
    const old_end = layout(start, old_tail, width, .prompt);
    const new_end = layout(start, new_tail, width, .prompt);
    if (old_tail.len + new_tail.len > 0) {
        if (old_end.row != start.row or new_end.row != start.row) return false;
        if (old_end.col >= width or new_end.col >= width) return false;
        // The terminal holds the colours and attributes the common prefix set
        // (the old tail's own resets are not written), so say them again
        // before drawing the new tail.
        var sgr_buf: [128]u8 = undefined;
        const sgr = activeSgr(new, b, &sgr_buf) orelse return false;
        moveCursor(out, old_cursor, start);
        out.writeAll(sgr) catch return false;
        out.writeAll(new_tail) catch return false;
        if (old_end.col > new_end.col) out.writeAll("\x1b[K") catch return false;
        moveCursor(out, new_end, new_cursor);
    } else {
        moveCursor(out, old_cursor, new_cursor);
    }
    return true;
}

/// The row the cursor is on, counted from the top of `drawn` (the bytes of
/// a frame drawn `old_width` columns wide, with the cursor left at
/// `cursor`), after a terminal that reflows on resize re-wraps it at
/// `new_width`: each logical line (text between line feeds, joined across
/// its wrapped rows) takes as many rows as its width needs, and the cursor
/// keeps its place in its line. VTE, kitty, iTerm2 and Windows Terminal
/// reflow like this; xterm leaves the rows as they were.
pub fn reflowedCursorRow(drawn: []const u8, old_width: usize, new_width: usize, cursor: Pos) usize {
    const new_w = @max(new_width, 1);
    var pos: Pos = .{};
    var line_top: usize = 0;
    var line_cols: usize = 0;
    var rows_before: usize = 0;
    var i: usize = 0;
    while (true) {
        const at_end = i >= drawn.len;
        if (at_end or drawn[i] == '\n') {
            // The cursor is on this line when the next one starts below it.
            if (at_end or pos.row >= cursor.row) {
                const offset = (cursor.row -| line_top) * old_width + cursor.col;
                return rows_before + offset / new_w;
            }
            rows_before += @max((line_cols + new_w - 1) / new_w, 1);
            pos = .{ .row = pos.row + 1 };
            line_top = pos.row;
            line_cols = 0;
            i += 1;
            continue;
        }
        if (drawn[i] == '\r') {
            pos.col = 0;
            i += 1;
            continue;
        }
        const step = layoutStep(pos, drawn, i, old_width, .prompt);
        pos = step.pos;
        i = step.next;
        line_cols = @max(line_cols, (pos.row - line_top) * old_width + pos.col);
    }
}

pub fn isBlank(c: u8) bool {
    return c == ' ' or c == '\t' or c == '\n';
}

test "display width ignores colour codes and counts columns" {
    try testing.expectEqual(@as(usize, 0), displayWidth(""));
    try testing.expectEqual(@as(usize, 5), displayWidth("abcde"));
    // Colour escapes take no columns.
    try testing.expectEqual(@as(usize, 5), displayWidth("\x1b[1m\x1b[36mabcde\x1b[0m"));
    // The prompt marker is three bytes but one column.
    try testing.expectEqual(@as(usize, 3), displayWidth("~ \u{276f}"));
    try testing.expectEqual(@as(usize, 1), displayWidth("\u{276f}"));
    // Wide characters take two columns, combining marks none.
    try testing.expectEqual(@as(usize, 4), displayWidth("\u{4e2d}\u{6587}"));
    try testing.expectEqual(@as(usize, 1), displayWidth("e\u{301}"));
    // A window-title OSC sequence is invisible.
    try testing.expectEqual(@as(usize, 2), displayWidth("\x1b]0;title\x07$ "));
}

test "layout wraps the way the terminal does" {
    // A row filled to the margin waits there; the next character wraps.
    try testing.expectEqual(Pos{ .row = 0, .col = 4 }, layout(.{}, "abcd", 4, .buffer));
    try testing.expectEqual(Pos{ .row = 1, .col = 1 }, layout(.{}, "abcde", 4, .buffer));
    try testing.expectEqual(Pos{ .row = 1, .col = 0 }, layout(.{}, "abcd", 4, .buffer).settled(4));
    // A wide character that does not fit leaves the last column empty.
    try testing.expectEqual(Pos{ .row = 1, .col = 2 }, layout(.{}, "abc\u{4e2d}", 4, .buffer));
    // A combining mark takes no room.
    try testing.expectEqual(Pos{ .row = 0, .col = 2 }, layout(.{}, "e\u{301}z", 4, .buffer));
    // Caret notation is two characters that wrap independently.
    try testing.expectEqual(Pos{ .row = 1, .col = 1 }, layout(.{}, "abc\t", 4, .buffer));
    // A prompt's escape sequences and control bytes take no room.
    try testing.expectEqual(Pos{ .row = 0, .col = 2 }, layout(.{}, "\x1b[1;32m$\x1b[0m \x1b]0;t\x07", 4, .prompt));
}

test "the cursor shows on the cell of the character after it" {
    // Before a wide character that wraps: the start of the next row.
    const text = "abc\u{4e2d}";
    try testing.expectEqual(Pos{ .row = 1, .col = 0 }, cursorCell(layout(.{}, text[0..3], 4, .buffer), text, 3, 4));
    // At the end of a full row: the start of the next one.
    try testing.expectEqual(Pos{ .row = 1, .col = 0 }, cursorCell(layout(.{}, "abcd", 4, .buffer), "abcd", 4, 4));
    try testing.expectEqual(Pos{ .row = 0, .col = 2 }, cursorCell(layout(.{}, "ab", 4, .buffer), "abcd", 2, 4));
}

test "writeRows keeps the window and every escape sequence" {
    var out: std.Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    // Rows: "abcd" | "ef" | "gh" | "ij".
    writeRows(&out.writer, "abcdef\r\n\x1b[1mgh\r\nij", 4, 1, 2);
    try testing.expectEqualStrings("ef\r\n\x1b[1mgh\r", out.writer.buffered());
}

test "reflowedCursorRow re-wraps each drawn line at the new width" {
    // "$ " and 48 columns on 30 columns take two rows, with the cursor at
    // the end on row 1. At 20 columns the cursor is on row 2, at 60 on row 0.
    const line = "$ " ++ "z" ** 48;
    try testing.expectEqual(@as(usize, 2), reflowedCursorRow(line, 30, 20, .{ .row = 1, .col = 20 }));
    try testing.expectEqual(@as(usize, 0), reflowedCursorRow(line, 30, 60, .{ .row = 1, .col = 20 }));
    // Line feeds keep lines apart; escapes and carriage returns take no
    // room. The first line fills its row exactly, so the row after it is a
    // line of its own. At 5 columns the lines take 2, 1 and 1 rows.
    const frame = "\x1b[1m$ " ++ "a" ** 8 ++ "\x1b[0m\r\n\r\n> bb\r\n> " ++ "c" ** 12;
    try testing.expectEqual(@as(usize, 4), reflowedCursorRow(frame, 10, 5, .{ .row = 3, .col = 4 }));
    try testing.expectEqual(@as(usize, 6), reflowedCursorRow(frame, 10, 5, .{ .row = 4, .col = 4 }));
    try testing.expectEqual(@as(usize, 2), reflowedCursorRow(frame, 10, 5, .{ .row = 1, .col = 0 }));
}

fn diffOutput(buf: []u8, old: []const u8, new: []const u8, old_col: usize, new_col: usize, width: usize) ?[]const u8 {
    var w: std.Io.Writer = .fixed(buf);
    if (!diffFrames(&w, old, new, .{ .col = old_col }, .{ .col = new_col }, width)) return null;
    return w.buffered();
}

test "frame diff appends only the new character" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("o", diffOutput(&buf, "$ ech", "$ echo", 5, 6, 80).?);
    // Nothing changed but the cursor.
    try testing.expectEqualStrings("\x1b[2D", diffOutput(&buf, "$ echo", "$ echo", 6, 4, 80).?);
    try testing.expectEqualStrings("", diffOutput(&buf, "$ echo", "$ echo", 6, 6, 80).?);
}

test "frame diff redraws from an insert in the middle" {
    var buf: [128]u8 = undefined;
    // "c" typed after "e" in "$ eho": the cursor moves back to the changed
    // cell, the rest of the line is rewritten, and the cursor returns.
    try testing.expectEqualStrings("\x1b[1Dcho\x1b[1D", diffOutput(&buf, "$ eho", "$ echo", 4, 5, 80).?);
}

test "frame diff erases only when the line gets shorter" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("\x1b[1D\x1b[K", diffOutput(&buf, "$ echo", "$ ech", 6, 5, 80).?);
    // Same length, different text: overwritten, no erase.
    try testing.expectEqualStrings("\x1b[1Dx", diffOutput(&buf, "$ echo", "$ echx", 6, 6, 80).?);
}

test "frame diff recolours from the start of the word when its class changes" {
    var buf: [128]u8 = undefined;
    const old = "$ \x1b[31mgi\x1b[0m";
    const new = "$ \x1b[32mgit\x1b[0m";
    // The common prefix ends inside the colour sequence, so the cut backs up
    // to its start (column 2) and the whole word is drawn again.
    try testing.expectEqualStrings("\x1b[2D\x1b[32mgit\x1b[0m", diffOutput(&buf, old, new, 4, 5, 80).?);
}

test "frame diff keeps the colour the common prefix set" {
    var buf: [128]u8 = undefined;
    // Red `zz` becomes red `zzz`: the prefix holds the red, the cut falls
    // after it, and the new `z` must be drawn red too.
    const old = "\x1b[31mzz\x1b[0m";
    const new = "\x1b[31mzzz\x1b[0m";
    try testing.expectEqualStrings("\x1b[31mz\x1b[0m", diffOutput(&buf, old, new, 2, 3, 80).?);
    // Two attributes in the prefix both stay.
    const bold_red_old = "\x1b[1m\x1b[31mzz\x1b[0m";
    const bold_red_new = "\x1b[1m\x1b[31mzzz\x1b[0m";
    try testing.expectEqualStrings("\x1b[1m\x1b[31mz\x1b[0m", diffOutput(&buf, bold_red_old, bold_red_new, 2, 3, 80).?);
    // Text after a reset is plain, so nothing is re-emitted.
    try testing.expectEqualStrings("y", diffOutput(&buf, "\x1b[31mz\x1b[0mx", "\x1b[31mz\x1b[0mxy", 2, 3, 80).?);
}

test "frame diff draws and removes a suggestion" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("\x1b[2mit\x1b[0m\x1b[2D", diffOutput(&buf, "$ g", "$ g\x1b[2mit\x1b[0m", 3, 3, 80).?);
    try testing.expectEqualStrings("\x1b[K", diffOutput(&buf, "$ g\x1b[2mit\x1b[0m", "$ g", 3, 3, 80).?);
}

test "frame diff counts a wide character as two columns" {
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings("日", diffOutput(&buf, "$ a", "$ a日", 3, 5, 80).?);
    // Deleting it erases two cells, and the cursor lands where it was.
    try testing.expectEqualStrings("\x1b[2D\x1b[K", diffOutput(&buf, "$ a日", "$ a", 5, 3, 80).?);
    // A combining mark joins the character before it, so the cut backs up.
    try testing.expectEqualStrings("\x1b[1De\u{301}", diffOutput(&buf, "$ e", "$ e\u{301}", 3, 3, 80).?);
}

test "frame diff falls back near the margin and across rows" {
    var buf: [128]u8 = undefined;
    // The new text reaches column 10 of 10: wrapping is pending.
    try testing.expect(diffOutput(&buf, "$ abcdefg", "$ abcdefgh", 9, 10, 10) == null);
    // The changed part holds a line break (a multi-line buffer).
    try testing.expect(diffOutput(&buf, "$ a", "$ a\r\n> b", 3, 3, 80) == null);
    try testing.expect(diffOutput(&buf, "$ a\r\n> b", "$ a\r\n> bc", 3, 3, 80) != null);
}

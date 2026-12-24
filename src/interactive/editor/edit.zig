//! Changes the line: insert, delete, kill and yank, case, undo.

const std = @import("std");
const wcwidth = @import("../../base/wcwidth.zig");
const histexpand = @import("../../shell/histexpand.zig");
const testShell = @import("../../testing.zig").shell;
const editor = @import("../editor.zig");
const fixture = @import("fixture.zig");
const frame_mod = @import("frame.zig");
const render_mod = @import("render.zig");

const testing = std.testing;

const Snapshot = editor.Editor.Snapshot;
const Outcome = editor.Outcome;
const Editor = editor.Editor;
const typeText = fixture.typeText;
const lowTierFixture = fixture.lowTierFixture;
const Pos = frame_mod.Pos;
const isBlank = frame_mod.isBlank;
const Walk = render_mod.Walk;

const kill_ring_max = 16;

const undo_max = 256;

/// Word characters for the readline word commands (Alt-F/B/D, Alt-U/L/C):
/// letters and digits, and every byte of a multi-byte character.
fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80;
}

/// Inserts pasted text without running it. Terminals send line breaks as
/// CR, which become newlines in the buffer.
pub fn insertPaste(self: *Editor, text: []const u8) void {
    var normalized: std.ArrayList(u8) = .empty;
    defer normalized.deinit(self.sh.gpa);
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\r') {
            normalized.append(self.sh.gpa, '\n') catch return;
            if (i + 1 < text.len and text[i + 1] == '\n') i += 1;
            continue;
        }
        normalized.append(self.sh.gpa, text[i]) catch return;
    }
    self.insertSlice(normalized.items);
}

pub fn insertSlice(self: *Editor, text: []const u8) void {
    self.buf.insertSlice(self.sh.gpa, self.cursor, text) catch return;
    self.cursor += text.len;
}

pub fn setLine(self: *Editor, text: []const u8) void {
    self.buf.clearRetainingCapacity();
    self.buf.appendSlice(self.sh.gpa, text) catch return;
    self.cursor = self.buf.items.len;
}

/// Removes `[start, end)` from the buffer and leaves the cursor at `start`.
pub fn removeRange(self: *Editor, start: usize, end: usize) void {
    if (start >= end) return;
    const items = self.buf.items;
    std.mem.copyForwards(u8, items[start..], items[end..]);
    self.buf.items.len -= end - start;
    self.cursor = start;
}

/// Replaces `[start, end)` with `text` and puts the cursor after it.
pub fn replaceRange(self: *Editor, start: usize, end: usize, text: []const u8) void {
    self.removeRange(start, end);
    self.buf.insertSlice(self.sh.gpa, start, text) catch {
        self.cursor = start;
        return;
    };
    self.cursor = start + text.len;
}

pub fn deleteBefore(self: *Editor) void {
    if (self.cursor == 0) return;
    self.removeRange(wcwidth.prevCluster(self.buf.items, self.cursor), self.cursor);
}

pub fn deleteAtCursor(self: *Editor) void {
    if (self.cursor >= self.buf.items.len) return;
    const keep = self.cursor;
    self.removeRange(keep, wcwidth.nextCluster(self.buf.items, keep));
}

pub fn moveLeft(self: *Editor) void {
    self.cursor = wcwidth.prevCluster(self.buf.items, self.cursor);
}

pub fn moveRight(self: *Editor) void {
    self.cursor = wcwidth.nextCluster(self.buf.items, self.cursor);
}

/// Start of the logical line (between newlines) holding `at`.
pub fn lineStartOf(self: *const Editor, at: usize) usize {
    const newline = std.mem.lastIndexOfScalar(u8, self.buf.items[0..at], '\n') orelse return 0;
    return newline + 1;
}

/// End of the logical line holding `at`, before its newline.
pub fn lineEndOf(self: *const Editor, at: usize) usize {
    return std.mem.indexOfScalarPos(u8, self.buf.items, at, '\n') orelse self.buf.items.len;
}

/// Home / Ctrl-A: the start of the current line of a multi-line command.
pub fn moveLineStart(self: *Editor) void {
    self.cursor = self.lineStartOf(self.cursor);
}

/// End / Ctrl-E: the end of the current line. At the end of the command
/// it accepts the suggestion, as Right does (and as fish does).
pub fn moveLineEnd(self: *Editor) void {
    if (self.cursor == self.buf.items.len) {
        _ = self.acceptSuggestion();
        return;
    }
    self.cursor = self.lineEndOf(self.cursor);
}

/// Ctrl-K: kill to the end of the current line, or join the next line
/// when the cursor is already at the end, as Emacs and fish do.
pub fn killLine(self: *Editor) void {
    const end = self.lineEndOf(self.cursor);
    const stop = if (end == self.cursor and end < self.buf.items.len) end + 1 else end;
    self.killRange(self.cursor, stop, .forward, true);
}

/// Ctrl-U: kill back to the start of the current line, or join the
/// previous line when the cursor is already at the start.
pub fn killLineBackward(self: *Editor) void {
    const start = self.lineStartOf(self.cursor);
    const from = if (start == self.cursor and start > 0) start - 1 else start;
    self.killRange(from, self.cursor, .backward, true);
}

/// Up / Down: move to the screen row above or below, keeping the column,
/// so a wrapped line is walked row by row. From the first or last row,
/// or while a recalled history entry is still unedited, browse history
/// instead, as fish does; a long recalled command does not have to be
/// climbed through to reach the one before it.
pub fn moveVertical(self: *Editor, direction: i8) void {
    if (self.browsingHistory()) {
        if (direction < 0) self.historyPrev() else self.historyNext();
        return;
    }
    if (self.verticalTarget(direction)) |target| {
        self.cursor = target;
        self.this_command = .vertical;
    } else if (direction < 0) {
        self.historyPrev();
    } else {
        self.historyNext();
    }
}

/// The offset one screen row up or down from the cursor at the goal
/// column (or the nearest one the row has), or null on the first or last
/// row of the line. The goal is the cursor's column unless a run of
/// vertical moves set it earlier (see `handleKey`).
pub fn verticalTarget(self: *Editor, direction: i8) ?usize {
    var here = self.cellOf(self.cursor);
    if (self.goal_col) |col| here.col = col;
    self.goal_col = here.col;
    var walk: Walk = .init(self, self.prompt_text, self.buf.items, self.cursor);
    defer walk.deinit();
    var best: ?usize = null;
    var best_cell: Pos = .{};
    while (true) {
        const cell = walk.cell();
        const wanted = if (direction < 0) cell.row < here.row else cell.row > here.row;
        if (wanted) {
            if (best == null or
                (direction < 0 and cell.row > best_cell.row) or
                (cell.row == best_cell.row and cell.col <= here.col))
            {
                best = walk.offset;
                best_cell = cell;
            }
            // Rows only grow: past the row below, nothing nearer follows.
            if (direction > 0 and cell.row > best_cell.row) break;
        }
        if (!walk.next()) break;
    }
    return best;
}

pub fn wordStartBefore(self: *const Editor, from: usize) usize {
    const items = self.buf.items;
    var i = from;
    while (i > 0 and !isWordByte(items[i - 1])) i -= 1;
    while (i > 0 and isWordByte(items[i - 1])) i -= 1;
    return i;
}

pub fn wordEndAfter(self: *const Editor, from: usize) usize {
    const items = self.buf.items;
    var i = from;
    while (i < items.len and !isWordByte(items[i])) i += 1;
    while (i < items.len and isWordByte(items[i])) i += 1;
    return i;
}

pub fn moveWordLeft(self: *Editor) void {
    self.cursor = self.wordStartBefore(self.cursor);
}

/// At the end of the line, takes the next word of the suggestion
/// instead, as fish does.
pub fn moveWordRight(self: *Editor) void {
    if (self.cursor == self.buf.items.len and self.currentCachedCorrection() == null) {
        if (self.currentSuggestion()) |hint| {
            const from_history = self.hint_is_hist;
            var end: usize = 0;
            while (end < hint.len and !isWordByte(hint[end])) end += 1;
            while (end < hint.len and isWordByte(hint[end])) end += 1;
            self.insertSlice(hint[0..end]);
            // A word of a history suggestion is taking it, as Right is.
            if (self.hint_hist) |index| {
                if (from_history and std.mem.startsWith(u8, self.sh.hist.get(index), self.buf.items)) {
                    self.sh.hist.noteAccepted(index);
                    self.hint_taken = true;
                }
            }
            return;
        }
    }
    self.cursor = self.wordEndAfter(self.cursor);
}

pub const KillDirection = enum { forward, backward };

/// Deletes `[start, end)` into the kill ring. Consecutive kills with
/// `merge` set grow one entry, so Ctrl-Y yanks them back together.
pub fn killRange(self: *Editor, start: usize, end: usize, direction: KillDirection, merge: bool) void {
    if (start >= end) return;
    self.pushKill(self.buf.items[start..end], direction, merge and self.last == .kill);
    self.removeRange(start, end);
    self.this_command = .kill;
}

pub fn pushKill(self: *Editor, text: []const u8, direction: KillDirection, append: bool) void {
    const gpa = self.sh.gpa;
    if (append and self.kill_ring.items.len > 0) {
        const top = &self.kill_ring.items[self.kill_ring.items.len - 1];
        const parts: []const []const u8 = if (direction == .forward) &.{ top.*, text } else &.{ text, top.* };
        const joined = std.mem.concat(gpa, u8, parts) catch return;
        gpa.free(top.*);
        top.* = joined;
        return;
    }
    const copy = gpa.dupe(u8, text) catch return;
    if (self.kill_ring.items.len == kill_ring_max) gpa.free(self.kill_ring.orderedRemove(0));
    self.kill_ring.append(gpa, copy) catch gpa.free(copy);
}

/// The newest kill-ring entry, for vi `p`/`P`.
pub fn lastKill(self: *const Editor) ?[]const u8 {
    if (self.kill_ring.items.len == 0) return null;
    return self.kill_ring.items[self.kill_ring.items.len - 1];
}

/// Ctrl-W: kill the whitespace-delimited word before the cursor.
pub fn killWordBackwardUnix(self: *Editor) void {
    const items = self.buf.items;
    var start = self.cursor;
    while (start > 0 and isBlank(items[start - 1])) start -= 1;
    while (start > 0 and !isBlank(items[start - 1])) start -= 1;
    self.killRange(start, self.cursor, .backward, true);
}

/// Alt-D: kill from the cursor to the end of the next word.
pub fn killWordForward(self: *Editor) void {
    self.killRange(self.cursor, self.wordEndAfter(self.cursor), .forward, true);
}

/// Alt-Backspace: kill from the start of the previous word to the cursor.
pub fn killWordBackward(self: *Editor) void {
    self.killRange(self.wordStartBefore(self.cursor), self.cursor, .backward, true);
}

pub fn yank(self: *Editor) void {
    const text = self.lastKill() orelse return;
    self.yank_start = self.cursor;
    self.insertSlice(text);
    self.yank_end = self.cursor;
    self.yank_index = self.kill_ring.items.len - 1;
    self.this_command = .yank;
}

/// Alt-Y: replace the text just yanked with the next older kill.
pub fn yankPop(self: *Editor) void {
    if (self.last != .yank or self.kill_ring.items.len == 0) return;
    const count = self.kill_ring.items.len;
    self.yank_index = (self.yank_index + count - 1) % count;
    const text = self.kill_ring.items[self.yank_index];
    self.replaceRange(self.yank_start, self.yank_end, text);
    self.yank_end = self.cursor;
    self.this_command = .yank;
}

/// Alt-. / Alt-_: insert the last word of the previous command; repeating
/// it replaces that word with the last word of an older command.
pub fn yankLastArg(self: *Editor) void {
    const count = self.sh.hist.count();
    if (count == 0) return;
    const repeating = self.last == .yank_arg;
    if (repeating and self.last_arg_index == 0) {
        self.this_command = .yank_arg;
        return;
    }
    const index = if (repeating) self.last_arg_index - 1 else count - 1;

    var arena_state = std.heap.ArenaAllocator.init(self.sh.gpa);
    defer arena_state.deinit();
    const words = histexpand.splitWords(arena_state.allocator(), self.sh.hist.get(index)) catch return;
    const word = if (words.len == 0) "" else words[words.len - 1];

    if (repeating) {
        self.replaceRange(self.last_arg_start, self.last_arg_end, word);
    } else {
        self.last_arg_start = self.cursor;
        self.insertSlice(word);
    }
    self.last_arg_end = self.cursor;
    self.last_arg_index = index;
    self.this_command = .yank_arg;
}

pub const Case = enum { upper, lower, capital };

/// Alt-U/L/C: change the case of the next word and move past it.
pub fn changeWordCase(self: *Editor, case: Case) void {
    const items = self.buf.items;
    var i = self.cursor;
    while (i < items.len and !isWordByte(items[i])) i += 1;
    var first = true;
    while (i < items.len and isWordByte(items[i])) : (i += 1) {
        items[i] = switch (case) {
            .upper => std.ascii.toUpper(items[i]),
            .lower => std.ascii.toLower(items[i]),
            .capital => if (first) std.ascii.toUpper(items[i]) else std.ascii.toLower(items[i]),
        };
        first = false;
    }
    self.cursor = i;
}

pub fn transpose(self: *Editor) void {
    const items = self.buf.items;
    if (items.len < 2 or self.cursor == 0) return;
    var middle = self.cursor;
    if (middle >= items.len) middle = wcwidth.prevCluster(items, items.len);
    if (middle == 0) return;
    const start = wcwidth.prevCluster(items, middle);
    const end = wcwidth.nextCluster(items, middle);
    var swapped: [64]u8 = undefined;
    const first = items[start..middle];
    const second = items[middle..end];
    if (first.len + second.len > swapped.len) return;
    @memcpy(swapped[0..second.len], second);
    @memcpy(swapped[second.len .. second.len + first.len], first);
    @memcpy(items[start..end], swapped[0 .. first.len + second.len]);
    self.cursor = end;
}

pub fn clearUndo(self: *Editor) void {
    for (self.undo_stack.items) |snapshot| self.sh.gpa.free(snapshot.text);
    self.undo_stack.clearRetainingCapacity();
    self.clearRedo();
}

pub fn clearRedo(self: *Editor) void {
    for (self.redo_stack.items) |snapshot| self.sh.gpa.free(snapshot.text);
    self.redo_stack.clearRetainingCapacity();
}

/// Records the line as it was before this key when the key changed it.
/// A run of typed characters is a single undo step.
pub fn recordUndo(self: *Editor, before_cursor: usize) void {
    if (self.this_command == .undo) return;
    if (std.mem.eql(u8, self.before.items, self.buf.items)) return;
    // A new edit forks the history: what undo stepped back from is gone.
    self.clearRedo();
    if (self.this_command == .insert and self.last == .insert and self.undo_stack.items.len > 0) return;
    const gpa = self.sh.gpa;
    const text = gpa.dupe(u8, self.before.items) catch return;
    if (self.undo_stack.items.len == undo_max) gpa.free(self.undo_stack.orderedRemove(0).text);
    self.undo_stack.append(gpa, .{ .text = text, .cursor = before_cursor }) catch gpa.free(text);
}

pub fn undo(self: *Editor) void {
    self.this_command = .undo;
    const snapshot = self.undo_stack.pop() orelse return;
    defer self.sh.gpa.free(snapshot.text);
    self.pushSnapshot(&self.redo_stack);
    self.setLine(snapshot.text);
    self.cursor = @min(snapshot.cursor, self.buf.items.len);
}

/// Steps forward again after an undo. It counts as an undo-family key,
/// so it is not itself recorded as an edit.
pub fn redo(self: *Editor) void {
    self.this_command = .undo;
    const snapshot = self.redo_stack.pop() orelse return;
    defer self.sh.gpa.free(snapshot.text);
    self.pushSnapshot(&self.undo_stack);
    self.setLine(snapshot.text);
    self.cursor = @min(snapshot.cursor, self.buf.items.len);
}

/// Puts the line as it stands, with the cursor, on `stack`.
pub fn pushSnapshot(self: *Editor, stack: *std.ArrayList(Snapshot)) void {
    const gpa = self.sh.gpa;
    const text = gpa.dupe(u8, self.buf.items) catch return;
    if (stack.items.len == undo_max) gpa.free(stack.orderedRemove(0).text);
    stack.append(gpa, .{ .text = text, .cursor = self.cursor }) catch gpa.free(text);
}

test "editor buffer editing helpers" {
    var sh = try testShell();
    defer sh.deinit();
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("echo hello");
    try testing.expectEqual(@as(usize, 10), ed.cursor);

    // Deleting at column 5 removes the space, giving "echohello".
    ed.cursor = 5;
    ed.deleteBefore();
    try testing.expectEqualStrings("echohello", ed.buf.items);
    try testing.expectEqual(@as(usize, 4), ed.cursor);

    ed.setLine("  foo bar");
    ed.cursor = ed.buf.items.len;
    ed.killWordBackwardUnix();
    try testing.expectEqualStrings("  foo ", ed.buf.items);

    ed.setLine("a b c");
    ed.cursor = 1;
    ed.killRange(ed.cursor, ed.buf.items.len, .forward, true);
    try testing.expectEqualStrings("a", ed.buf.items);
}

test "grapheme-free word movement" {
    var sh = try testShell();
    defer sh.deinit();
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("one two three");
    ed.moveWordLeft();
    try testing.expectEqual(@as(usize, 8), ed.cursor);
    ed.moveWordLeft();
    try testing.expectEqual(@as(usize, 4), ed.cursor);
    ed.moveWordLeft();
    try testing.expectEqual(@as(usize, 0), ed.cursor);
    ed.moveWordRight();
    try testing.expectEqual(@as(usize, 3), ed.cursor);
}

test "abbreviations expand on space and enter, and undo restores them" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.setAbbr("gco", "git checkout");
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    typeText(&ed, "gco ");
    try testing.expectEqualStrings("git checkout ", ed.buf.items);
    try testing.expectEqual(ed.buf.items.len, ed.cursor);
    _ = ed.handleKey(.{ .byte = 31 });
    try testing.expectEqualStrings("gco", ed.buf.items);

    ed.setLine("ls | gco");
    try testing.expectEqual(Outcome.accept, ed.handleKey(.{ .byte = '\r' }));
    try testing.expectEqualStrings("ls | git checkout", ed.buf.items);

    ed.setLine("echo gco");
    typeText(&ed, " ");
    try testing.expectEqualStrings("echo gco ", ed.buf.items);
    ed.setLine("'gco");
    typeText(&ed, "'");
    typeText(&ed, " ");
    try testing.expectEqualStrings("'gco' ", ed.buf.items);
}

test "bracketed paste inserts newlines instead of submitting" {
    var sh = try testShell();
    defer sh.deinit();
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.insertPaste("echo one\recho two\r\n");
    try testing.expectEqualStrings("echo one\necho two\n", ed.buf.items);
    try testing.expectEqual(ed.buf.items.len, ed.cursor);
}

test "Right and Alt-F on a history suggestion count as accepting it" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.hist.add(sh.gpa, "make tidy");
    try sh.hist.add(sh.gpa, "make test");

    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("make t");
    try testing.expectEqualStrings("est", ed.currentSuggestion().?);
    ed.moveWordRight();
    try testing.expect(ed.hint_taken);
    try testing.expectEqual(@as(usize, 1), sh.hist.feedback_len);
    try testing.expectEqual(@as(i32, 1), sh.hist.feedback[0].net);
    // Running it afterwards adds nothing: it was taken.
    ed.noteSuggestionRun();
    try testing.expectEqual(@as(i32, 1), sh.hist.feedback[0].net);

    ed.setLine("make ti");
    try testing.expectEqualStrings("dy", ed.currentSuggestion().?);
    ed.setLine("make tix");
    ed.noteSuggestionRun();
    try testing.expectEqual(@as(i32, -1), sh.hist.feedback[1].net);
}

test "a completion is the hint when history has none, and Alt-F takes a word of it" {
    var sh = try testShell();
    defer sh.deinit();

    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("cat src/interactive/hig");
    try testing.expectEqualStrings("hlight.zig", ed.currentSuggestion().?);
    ed.setLine("cat exa");
    try testing.expectEqualStrings("mples/", ed.currentSuggestion().?);
    ed.moveWordRight();
    try testing.expectEqualStrings("cat examples", ed.buf.items);
    ed.moveWordRight();
    try testing.expectEqualStrings("cat examples/", ed.buf.items);

    try sh.hist.add(sh.gpa, "cat src/main.zig");
    ed.setLine("cat src/m");
    try testing.expectEqualStrings("ain.zig", ed.currentSuggestion().?);
    ed.moveWordRight();
    try testing.expectEqualStrings("cat src/main", ed.buf.items);
}

test "up and down move between lines in a multiline command" {
    var sh = try testShell();
    defer sh.deinit();
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("if true {\nprint first\nprint second");
    ed.moveVertical(-1);
    ed.insertSlice("!");
    try testing.expectEqualStrings("if true {\nprint first!\nprint second", ed.buf.items);

    ed.moveVertical(1);
    try testing.expectEqual(ed.buf.items.len, ed.cursor);
}

test "up and down move by screen row in a wrapped line" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.hist.add(sh.gpa, "echo old");
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();
    ed.width = 10;
    ed.prompt_text = "$ ";

    // Rows: "$ echo aaa" | "aaaaaaaaaa" | "aaa".
    ed.setLine("echo aaaaaaaaaaaaaaaa");
    ed.moveVertical(-1);
    try testing.expectEqual(@as(usize, 11), ed.cursor);
    ed.moveVertical(-1);
    try testing.expectEqual(@as(usize, 1), ed.cursor);
    ed.moveVertical(1);
    try testing.expectEqual(@as(usize, 11), ed.cursor);
    // The last row is shorter: the cursor goes to its end.
    ed.cursor = 15;
    ed.moveVertical(1);
    try testing.expectEqual(ed.buf.items.len, ed.cursor);
    // From the first row, Up browses history, and keeps browsing while the
    // recalled entry is unedited.
    ed.cursor = 3;
    ed.moveVertical(-1);
    try testing.expectEqualStrings("echo old", ed.buf.items);
    ed.moveVertical(1);
    try testing.expectEqualStrings("echo aaaaaaaaaaaaaaaa", ed.buf.items);
}

test "the low confidence tier shows no inline completion extension" {
    var sh = try testShell();
    defer sh.deinit();
    try lowTierFixture(&sh);
    sh.config.autocomplete = .auto;

    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("echo $Z");
    ed.refreshLive(true);
    try testing.expect(ed.menu == null);
    try testing.expect(ed.currentSuggestion() == null);

    // The same line with the list switched off keeps the inline extension.
    sh.config.autocomplete = .tab;
    var plain = Editor.init(&sh, -1, -1);
    defer plain.deinit();
    plain.setLine("echo $Z");
    plain.refreshLive(true);
    try testing.expectEqualStrings("Q_", plain.currentSuggestion().?);
}

test "a history suggestion still shows inline in the low tier" {
    var sh = try testShell();
    defer sh.deinit();
    try lowTierFixture(&sh);
    try sh.hist.add(sh.gpa, "echo $ZQ_07 done");
    sh.config.autocomplete = .auto;

    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();
    ed.setLine("echo $Z");
    ed.refreshLive(true);
    try testing.expectEqualStrings("Q_07 done", ed.currentSuggestion().?);
}

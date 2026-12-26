//! Older entries: Up and Down, and the search with Ctrl-R.

const std = @import("std");
const highlight = @import("../highlight.zig");
const wcwidth = @import("../../base/wcwidth.zig");
const testShell = @import("../../testing.zig").shell;
const editor = @import("../editor.zig");

const testing = std.testing;

const Editor = editor.Editor;

/// True while the line is a history entry shown as it was recalled.
pub fn browsingHistory(self: *Editor) bool {
    self.syncHistory();
    const index = self.hist_index orelse return false;
    if (index >= self.sh.hist.count()) return false;
    return std.mem.eql(u8, self.buf.items, self.sh.hist.get(index));
}

/// The line Ctrl-C abandoned, when the line is empty and it was not
/// brought back already this prompt. It replaces the line (an edit, so
/// undo takes it away).
pub fn recallCancelled(self: *Editor) void {
    if (self.cancelled.items.len == 0 or self.recall_used) return;
    if (self.buf.items.len != 0 or self.hist_index != null) return;
    self.recall_used = true;
    self.setLine(self.cancelled.items);
}

pub fn historyPrev(self: *Editor) void {
    self.syncHistory();
    // First Up on an empty line: the line Ctrl-C threw away, then history.
    if (self.buf.items.len == 0 and self.hist_index == null and self.cancelled.items.len > 0 and !self.recall_used) {
        self.recallCancelled();
        return;
    }
    const count = self.sh.hist.count();
    if (count == 0) return;
    if (self.hist_index == null) {
        self.stashed.clearRetainingCapacity();
        self.stashed.appendSlice(self.sh.gpa, self.buf.items) catch return;
        self.hist_index = count;
    }
    const index = self.hist_index.?;
    if (index == 0) return;
    self.hist_index = index - 1;
    self.setLine(self.sh.hist.get(index - 1));
}

pub fn historyNext(self: *Editor) void {
    self.syncHistory();
    const index = self.hist_index orelse return;
    const count = self.sh.hist.count();
    if (index + 1 >= count) {
        self.hist_index = null;
        self.setLine(self.stashed.items);
        return;
    }
    self.hist_index = index + 1;
    self.setLine(self.sh.hist.get(index + 1));
}

/// Shows history entry `index`, stashing the edited line the first time.
pub fn showHistoryEntry(self: *Editor, index: usize) void {
    self.syncHistory();
    if (self.hist_index == null) {
        self.stashed.clearRetainingCapacity();
        self.stashed.appendSlice(self.sh.gpa, self.buf.items) catch return;
    }
    self.hist_index = index;
    self.setLine(self.sh.hist.get(index));
}

/// Draws the search frame for `query` and the matched history line; returns
/// where in the match the query starts, null when the label cannot be built.
fn drawSearch(self: *Editor, label: *std.ArrayList(u8), query: []const u8, match_text: []const u8) ?usize {
    label.clearRetainingCapacity();
    const coloured = highlight.colorEnabled(self.sh);
    label.print(self.sh.gpa, "{s}(reverse-i-search){s}`{s}': ", .{
        if (coloured) highlight.yellow else "",
        if (coloured) highlight.reset else "",
        query,
    }) catch return null;
    const at = if (query.len == 0) 0 else std.mem.indexOf(u8, match_text, query) orelse 0;
    self.renderFrame(label.items, match_text, at, .plain);
    return at;
}

pub fn reverseSearch(self: *Editor) void {
    var query: std.ArrayList(u8) = .empty;
    defer query.deinit(self.sh.gpa);
    var label: std.ArrayList(u8) = .empty;
    defer label.deinit(self.sh.gpa);

    var match_index: ?usize = null;

    while (true) {
        const match_text = if (match_index) |index| self.sh.hist.get(index) else "";
        const at = drawSearch(self, &label, query.items, match_text) orelse return;
        const key = self.readKey();
        switch (key) {
            .byte => |b| switch (b) {
                7, 3 => return, // Ctrl-G / Ctrl-C: cancel
                '\r', '\n' => {
                    if (match_index) |index| self.setLine(self.sh.hist.get(index));
                    return;
                },
                18 => { // Ctrl-R again: keep searching further back
                    if (match_index) |index| {
                        if (self.sh.hist.searchBackwardContains(index, query.items)) |next| {
                            match_index = next;
                        }
                    }
                },
                0x7f, 8 => {
                    if (query.items.len > 0) query.items.len = wcwidth.prevCluster(query.items, query.items.len);
                    match_index = self.sh.hist.searchBackwardContains(self.sh.hist.count(), query.items);
                },
                else => if (b >= 0x20) {
                    query.append(self.sh.gpa, b) catch {};
                    match_index = self.sh.hist.searchBackwardContains(self.sh.hist.count(), query.items);
                } else {
                    // Another control key ends the search on the match
                    // and then does its usual job, as in Bash.
                    self.takeMatch(match_index, at);
                    _ = self.handleControlOrByte(b);
                    return;
                },
            },
            .utf8 => |sequence| {
                query.appendSlice(self.sh.gpa, sequence.bytes[0..sequence.len]) catch {};
                match_index = self.sh.hist.searchBackwardContains(self.sh.hist.count(), query.items);
            },
            .resize => self.updateWidth(),
            // `set -b`: a finished job is reported, then the search
            // frame is drawn again below it.
            .child => self.reportJobs(),
            .eof => return,
            // Esc keeps the match for editing, and a movement key keeps
            // it and moves from where the query matched, as in Bash.
            .escape => {
                self.takeMatch(match_index, at);
                return;
            },
            .left, .right, .up, .down, .home, .end, .word_left, .word_right, .delete => {
                self.takeMatch(match_index, at);
                _ = self.handleInsertKey(key);
                return;
            },
            else => {},
        }
    }
}

pub fn takeMatch(self: *Editor, match_index: ?usize, at: usize) void {
    const index = match_index orelse return;
    self.setLine(self.sh.hist.get(index));
    self.cursor = at;
}

test "history navigation stashes the in-progress line" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.hist.add(sh.gpa, "first");
    try sh.hist.add(sh.gpa, "second");

    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("draft");
    ed.historyPrev();
    try testing.expectEqualStrings("second", ed.buf.items);
    ed.historyPrev();
    try testing.expectEqualStrings("first", ed.buf.items);
    ed.historyNext();
    try testing.expectEqualStrings("second", ed.buf.items);
    ed.historyNext();
    try testing.expectEqualStrings("draft", ed.buf.items);
}

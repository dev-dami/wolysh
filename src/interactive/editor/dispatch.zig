//! What each key does.

const std = @import("std");
const term = @import("../../base/term.zig");
const linux = @import("../../base/os.zig").linux;
const vi = @import("../vi.zig");
const bindings = @import("../../shell/bindings.zig");
const abbr = @import("../abbr.zig");
const pager = @import("../pager.zig");
const testShell = @import("../../testing.zig").shell;
const editor = @import("../editor.zig");
const fixture = @import("fixture.zig");
const keys = @import("keys.zig");

const testing = std.testing;

const Outcome = editor.Outcome;
const Editor = editor.Editor;
const typeText = fixture.typeText;
const Key = keys.Key;

/// Applies one key to the line. Separate from the read loop so the editing
/// logic can be driven directly.
/// Plain typing, Enter and Backspace: the keys a type-ahead burst is made of,
/// which do not need the live list refreshed between them.
fn defersLive(key: Key) bool {
    return switch (key) {
        .utf8 => true,
        .byte => |b| b >= 0x20 and b != 0x7f or b == '\r' or b == '\n' or b == 0x7f,
        else => false,
    };
}

pub fn flushLive(self: *Editor) void {
    const changed = self.live_changed;
    self.live_due = false;
    self.live_changed = false;
    self.refreshLive(changed);
}

pub fn handleKey(self: *Editor, key: Key) Outcome {
    if (key == .resize) {
        self.updateWidth();
        return .handled;
    }
    if (key == .child) {
        self.reportJobs();
        return .handled;
    }
    // A session request ended the key wait: leave the line exactly as it
    // is (vi's normal mode would otherwise treat the end as a key).
    if (key == .eof and self.woken) {
        if (self.menu != null) _ = self.dismissMenu();
        return .eof;
    }
    // Keys that read the live list or the hint need them current.
    if (self.live_due and !defersLive(key)) flushLive(self);
    self.before.clearRetainingCapacity();
    self.before.appendSlice(self.sh.gpa, self.buf.items) catch {};
    const before_cursor = self.cursor;
    self.this_command = .other;

    const outcome = if (self.menu != null and self.handleMenuKey(key))
        .handled
    else if (self.sh.options.vi and self.vi.mode == .normal)
        vi.handleNormal(self, key)
    else
        self.handleInsertKey(key);

    self.recordUndo(before_cursor);
    self.live_due = true;
    self.live_changed = self.live_changed or !std.mem.eql(u8, self.before.items, self.buf.items);
    // An accepted line is drawn once more without a list, so the build waits
    // for the unfinished-line path (Editor.finishLine) that needs it.
    if (outcome != .accept and !(defersLive(key) and term.inputWaiting(self.in_fd))) flushLive(self);
    // Any other move or an edit ends the run of vertical moves.
    if (self.this_command == .vertical) {
        self.goal_at = self.cursor;
    } else if (self.cursor != self.goal_at or !std.mem.eql(u8, self.before.items, self.buf.items)) {
        self.goal_col = null;
    }
    self.last = self.this_command;
    return outcome;
}

/// The key after Ctrl-X.
fn runCtrlXKey(self: *Editor, key: Key) Outcome {
    switch (key) {
        .byte => |b| switch (b) {
            0x15 => self.undo(), // Ctrl-X Ctrl-U
            0x05 => return self.editInEditor(), // Ctrl-X Ctrl-E
            else => {},
        },
        else => {},
    }
    return .handled;
}

/// Meta-key editing in emacs mode.
fn runAltKey(self: *Editor, c: u8) void {
    switch (c) {
        'b', 'B' => self.moveWordLeft(),
        'f', 'F' => self.moveWordRight(),
        'd', 'D' => self.killWordForward(),
        0x7f, 0x08 => self.killWordBackward(),
        'y', 'Y' => self.yankPop(),
        '/' => self.redo(),
        'r', 'R' => self.recallCancelled(),
        '.', '_' => self.yankLastArg(),
        'u', 'U' => self.changeWordCase(.upper),
        'l', 'L' => self.changeWordCase(.lower),
        'c', 'C' => self.changeWordCase(.capital),
        // Alt-Enter: a new line at the cursor, without running the
        // command, as fish does.
        '\r', '\n' => {
            self.insertSlice("\n");
            self.this_command = .insert;
        },
        else => {},
    }
}

pub fn handleInsertKey(self: *Editor, key: Key) Outcome {
    if (self.ctrl_x) {
        self.ctrl_x = false;
        return runCtrlXKey(self, key);
    }

    const chord: ?bindings.Chord = switch (key) {
        .byte => |b| .{ .byte = b },
        .alt => |c| .{ .meta = true, .byte = c },
        else => null,
    };
    if (chord) |c| {
        if (bindings.lookup(c)) |target| return self.runBinding(target, key);
    }

    switch (key) {
        // The terminal is gone or the shell got SIGHUP: no more keys will
        // come, even with text on the line (Ctrl-D arrives as a byte).
        .eof => {
            // A wake keeps the line on screen; the next edit redraws it.
            if (!self.woken) self.write("\r\n");
            return .eof;
        },
        .byte => |b| return self.handleControlOrByte(b),
        .utf8 => |sequence| {
            self.insertSlice(sequence.bytes[0..sequence.len]);
            self.this_command = .insert;
        },
        .literal => |b| {
            self.insertSlice(&.{b});
            self.this_command = .insert;
        },
        .escape => if (self.sh.options.vi) vi.enterNormal(self),
        // In vi mode a quick Esc-key pair is Esc followed by a command.
        .alt => |c| if (self.sh.options.vi) {
            vi.enterNormal(self);
            return vi.handleNormal(self, .{ .byte = c });
        } else runAltKey(self, c),
        .left => self.moveLeft(),
        .right => self.acceptSuggestionOrMoveRight(),
        .home => self.moveLineStart(),
        .end => self.moveLineEnd(),
        .delete => self.deleteAtCursor(),
        .word_left => self.moveWordLeft(),
        .word_right => self.moveWordRight(),
        .up => self.moveVertical(-1),
        .down => self.moveVertical(1),
        .paste_start => self.readPaste(),
        .redo => self.redo(),
        .page_up, .page_down, .back_tab, .resize, .child, .unknown => {},
    }
    return .handled;
}

/// A key rebound with `bind`.
pub fn runBinding(self: *Editor, target: bindings.Target, key: Key) Outcome {
    switch (target) {
        .unbound => return .handled,
        .function => |function| return self.runFunction(function, key),
        .command => |text| {
            self.runBoundCommand(text);
            return .handled;
        },
    }
}

pub fn runFunction(self: *Editor, function: bindings.Function, key: Key) Outcome {
    switch (function) {
        .accept_line => return self.acceptLine(),
        .abort => {},
        .backward_char => self.moveLeft(),
        .backward_delete_char => self.deleteBefore(),
        .backward_kill_word => self.killWordBackward(),
        .backward_word => self.moveWordLeft(),
        .beginning_of_line => self.moveLineStart(),
        .capitalize_word => self.changeWordCase(.capital),
        .clear_screen => self.clearScreen(),
        .complete => self.handleTab(),
        .delete_char => self.deleteAtCursor(),
        .downcase_word => self.changeWordCase(.lower),
        .end_of_line => self.moveLineEnd(),
        .forward_char => self.moveRight(),
        .forward_word => self.moveWordRight(),
        .kill_line => self.killLine(),
        .kill_word => self.killWordForward(),
        .next_history => self.historyNext(),
        .previous_history => self.historyPrev(),
        .recall_cancelled => self.recallCancelled(),
        .redo => self.redo(),
        .reverse_search_history => self.reverseSearch(),
        .self_insert => switch (key) {
            .byte => |b| if (b >= 0x20 and b != 0x7f) {
                self.insertSlice(&.{b});
                self.this_command = .insert;
            },
            .alt => |c| if (c >= 0x20 and c != 0x7f) {
                self.insertSlice(&.{c});
                self.this_command = .insert;
            },
            else => {},
        },
        .transpose_chars => self.transpose(),
        .undo => self.undo(),
        .unix_line_discard => self.killLineBackward(),
        .unix_word_rubout => self.killWordBackwardUnix(),
        .upcase_word => self.changeWordCase(.upper),
        .yank => self.yank(),
        .yank_last_arg => self.yankLastArg(),
        .yank_pop => self.yankPop(),
    }
    return .handled;
}

/// `bind -x`: runs a shell command with the line in `READLINE_LINE` and
/// the cursor in `READLINE_POINT`, then takes both back.
pub fn runBoundCommand(self: *Editor, command: []const u8) void {
    const runner = self.sh.trap_runner orelse return;
    const sh = self.sh;
    var cursor_text: [24]u8 = undefined;
    const point = std.fmt.bufPrint(&cursor_text, "{d}", .{self.cursor}) catch return;
    sh.setVar("READLINE_LINE", .{ .string = self.buf.items }) catch return;
    sh.setVar("READLINE_POINT", .{ .string = point }) catch return;

    self.leaveFrame();
    self.write(term.paste_off);
    if (self.raw) |raw| raw.disable();
    const saved_status = sh.last_status;
    _ = runner(sh, command, 1);
    sh.last_status = saved_status;
    if (self.raw) |raw| {
        if (term.RawMode.enable(self.in_fd)) |again| raw.* = again;
    }
    self.write(term.paste_on);

    if (sh.getVar("READLINE_LINE")) |line| {
        if (std.meta.activeTag(line) == .string) self.setLine(line.string);
    }
    if (sh.getVar("READLINE_POINT")) |position| {
        if (position.asInt()) |n| {
            if (n >= 0) self.cursor = @min(@as(usize, @intCast(n)), self.buf.items.len);
        }
    }
    _ = sh.unsetVar("READLINE_LINE");
    _ = sh.unsetVar("READLINE_POINT");
    // The command may have changed the history, the directory or the
    // settings while the line stayed the same: nothing cached for the
    // line still holds.
    self.syncHistory();
    self.pred_known = false;
    self.pred_hist = null;
    self.hint_hist = null;
    self.hint_taken = false;
    self.hint_known = false;
    self.glob_known = false;
}

pub fn handleControlOrByte(self: *Editor, b: u8) Outcome {
    switch (b) {
        '\r', '\n' => return self.acceptLine(),
        ' ' => self.typeSpace(),
        3 => return self.cancelLine(),
        4 => return self.endOfInput(), // Ctrl-D
        1 => self.moveLineStart(), // Ctrl-A
        5 => self.moveLineEnd(), // Ctrl-E
        2 => self.moveLeft(), // Ctrl-B
        6 => self.moveRight(), // Ctrl-F
        11 => self.killLine(), // Ctrl-K
        21 => self.killLineBackward(), // Ctrl-U
        23 => self.killWordBackwardUnix(), // Ctrl-W
        25 => self.yank(), // Ctrl-Y
        31 => self.undo(), // Ctrl-_
        24 => self.ctrl_x = true, // Ctrl-X prefix
        22 => self.quoted_insert = true, // Ctrl-V
        12 => self.clearScreen(), // Ctrl-L
        20 => self.transpose(), // Ctrl-T
        16 => self.historyPrev(), // Ctrl-P
        14 => self.historyNext(), // Ctrl-N
        18 => self.reverseSearch(), // Ctrl-R
        0x7f, 8 => self.deleteBefore(),
        '\t' => self.handleTab(),
        else => if (b >= 0x20) {
            self.insertSlice(&.{b});
            self.this_command = .insert;
        },
    }
    return .handled;
}

/// Enter: expands an abbreviation in the last word, then accepts the line.
pub fn acceptLine(self: *Editor) Outcome {
    _ = self.expandAbbr(self.buf.items.len);
    return .accept;
}

/// Space: expands an abbreviation before the cursor, then inserts the
/// blank. An expansion is its own undo step, so undo brings back the
/// abbreviation as typed.
pub fn typeSpace(self: *Editor) void {
    const expanded = self.expandAbbr(self.cursor);
    self.insertSlice(" ");
    self.this_command = if (expanded) .other else .insert;
}

/// Replaces the abbreviation ending at `at` with its expansion and puts
/// the cursor after it.
pub fn expandAbbr(self: *Editor, at: usize) bool {
    const m = abbr.find(self.sh, self.buf.items, at) orelse return false;
    const text = self.sh.gpa.dupe(u8, m.expansion) catch return false;
    defer self.sh.gpa.free(text);
    self.buf.replaceRange(self.sh.gpa, m.start, m.end - m.start, text) catch return false;
    self.cursor = m.start + text.len;
    return true;
}

/// Ctrl-D: end of input on an empty line, otherwise delete forward.
pub fn endOfInput(self: *Editor) Outcome {
    if (self.buf.items.len == 0) {
        self.write("\r\n");
        return .eof;
    }
    self.deleteAtCursor();
    return .handled;
}

/// Ctrl-C: abandon the line and give a fresh prompt.
pub fn cancelLine(self: *Editor) Outcome {
    // Redraw with the cursor at the end, without hints, so `^C` follows
    // the whole command instead of overwriting the lines after the
    // cursor (Bash also moves to the last row first).
    if (self.command_frame_active) {
        self.cursor = self.buf.items.len;
        self.hints = false;
        self.render();
        self.hints = true;
    }
    self.write("^C\r\n");
    if (self.buf.items.len > 0) {
        self.cancelled.clearRetainingCapacity();
        self.cancelled.appendSlice(self.sh.gpa, self.buf.items) catch {};
    }
    self.buf.clearRetainingCapacity();
    self.cursor = 0;
    self.command_frame_active = false;
    self.interrupted = true;
    self.sh.last_status = 130;
    return .cancel;
}

/// `set -b`: prints a line for each job that ended while the editor
/// waited, below the command being typed, as Bash does; the next render
/// draws the prompt and the line again under them.
pub fn reportJobs(self: *Editor) void {
    if (!self.sh.finishedUnreported()) return;
    if (self.menu != null) _ = self.dismissMenu();
    // Without hints, so a suggestion is not left on the screen.
    self.hints = false;
    self.render();
    self.hints = true;
    self.leaveFrame();
    self.sh.notifyFinishedJobs(self.out_fd);
}

test "editing steps over whole UTF-8 characters" {
    var sh = try testShell();
    defer sh.deinit();
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    typeText(&ed, "x\u{e9}");
    _ = ed.handleKey(.{ .byte = 0x7f });
    try testing.expectEqualStrings("x", ed.buf.items);

    // Left then typing inserts before the character, never inside it.
    ed.setLine("a\u{4e2d}");
    _ = ed.handleKey(.left);
    try testing.expectEqual(@as(usize, 1), ed.cursor);
    typeText(&ed, "b");
    try testing.expectEqualStrings("ab\u{4e2d}", ed.buf.items);

    // A combining mark goes with its base.
    ed.setLine("e\u{301}z");
    ed.cursor = 0;
    _ = ed.handleKey(.delete);
    try testing.expectEqualStrings("z", ed.buf.items);
    ed.setLine("ze\u{301}");
    _ = ed.handleKey(.{ .byte = 0x7f });
    try testing.expectEqualStrings("z", ed.buf.items);

    // Ctrl-T swaps characters, not bytes.
    ed.setLine("a\u{e9}");
    _ = ed.handleKey(.{ .byte = 20 });
    try testing.expectEqualStrings("\u{e9}a", ed.buf.items);
}

test "kill ring, yank and yank-pop" {
    var sh = try testShell();
    defer sh.deinit();
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("one two three");
    _ = ed.handleKey(.{ .byte = 23 }); // Ctrl-W kills "three"
    _ = ed.handleKey(.{ .byte = 23 }); // and again "two ", appended to the same kill
    try testing.expectEqualStrings("one ", ed.buf.items);
    _ = ed.handleKey(.{ .byte = 25 }); // Ctrl-Y
    try testing.expectEqualStrings("one two three", ed.buf.items);

    ed.setLine("alpha beta");
    ed.cursor = 0;
    _ = ed.handleKey(.{ .alt = 'd' }); // Alt-D kills forward
    try testing.expectEqualStrings(" beta", ed.buf.items);
    try testing.expectEqual(@as(usize, 0), ed.cursor);

    _ = ed.handleKey(.end);
    _ = ed.handleKey(.{ .alt = 0x7f }); // Alt-Backspace kills backward
    try testing.expectEqualStrings(" ", ed.buf.items);

    _ = ed.handleKey(.{ .byte = 25 }); // yanks "beta"
    try testing.expectEqualStrings(" beta", ed.buf.items);
    _ = ed.handleKey(.{ .alt = 'y' }); // rotates to "alpha"
    try testing.expectEqualStrings(" alpha", ed.buf.items);
    _ = ed.handleKey(.{ .alt = 'y' }); // and to "two three"
    try testing.expectEqualStrings(" two three", ed.buf.items);

    // Ctrl-K and Ctrl-U kill to the ends of the line, and back to back they
    // build one entry in buffer order.
    ed.setLine("abc def");
    ed.cursor = 3;
    _ = ed.handleKey(.{ .byte = 11 });
    try testing.expectEqualStrings("abc", ed.buf.items);
    _ = ed.handleKey(.{ .byte = 21 });
    try testing.expectEqualStrings("", ed.buf.items);
    _ = ed.handleKey(.{ .byte = 25 });
    try testing.expectEqualStrings("abc def", ed.buf.items);
}

test "undo restores earlier states" {
    var sh = try testShell();
    defer sh.deinit();
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    typeText(&ed, "echo hi");
    _ = ed.handleKey(.{ .byte = 23 });
    try testing.expectEqualStrings("echo ", ed.buf.items);
    _ = ed.handleKey(.{ .byte = 31 }); // Ctrl-_
    try testing.expectEqualStrings("echo hi", ed.buf.items);
    _ = ed.handleKey(.{ .byte = 24 }); // Ctrl-X Ctrl-U
    _ = ed.handleKey(.{ .byte = 21 });
    try testing.expectEqualStrings("", ed.buf.items);
}

test "yank-last-arg walks back through history" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.hist.add(sh.gpa, "cp a.txt /srv/old");
    try sh.hist.add(sh.gpa, "ls -la /tmp/new");

    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();
    typeText(&ed, "cd ");
    _ = ed.handleKey(.{ .alt = '.' });
    try testing.expectEqualStrings("cd /tmp/new", ed.buf.items);
    _ = ed.handleKey(.{ .alt = '.' });
    try testing.expectEqualStrings("cd /srv/old", ed.buf.items);
    _ = ed.handleKey(.{ .alt = '_' });
    try testing.expectEqualStrings("cd /srv/old", ed.buf.items);
}

test "word case commands and quoted insert" {
    var sh = try testShell();
    defer sh.deinit();
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("make some NOISE");
    ed.cursor = 0;
    _ = ed.handleKey(.{ .alt = 'u' });
    try testing.expectEqualStrings("MAKE some NOISE", ed.buf.items);
    _ = ed.handleKey(.{ .alt = 'c' });
    try testing.expectEqualStrings("MAKE Some NOISE", ed.buf.items);
    _ = ed.handleKey(.{ .alt = 'l' });
    try testing.expectEqualStrings("MAKE Some noise", ed.buf.items);

    _ = ed.handleKey(.{ .byte = 22 });
    try testing.expect(ed.quoted_insert);
    ed.quoted_insert = false;
    _ = ed.handleKey(.{ .literal = '\t' });
    try testing.expectEqualStrings("MAKE Some noise\t", ed.buf.items);
}

test "the completion menu replaces the word as the selection moves" {
    var sh = try testShell();
    defer sh.deinit();
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    typeText(&ed, "cat a | wc");
    ed.cursor = 5;
    ed.menu = try pager.Menu.init(testing.allocator, &.{ "apple ", "apricot ", "avocado " }, ed.buf.items, 4, 5);
    _ = ed.handleKey(.{ .byte = '\t' });
    try testing.expectEqualStrings("cat apple  | wc", ed.buf.items);
    try testing.expectEqual(@as(usize, 10), ed.cursor);
    _ = ed.handleKey(.{ .byte = '\t' });
    try testing.expectEqualStrings("cat apricot  | wc", ed.buf.items);
    _ = ed.handleKey(.back_tab);
    _ = ed.handleKey(.up);
    try testing.expectEqualStrings("cat avocado  | wc", ed.buf.items);
    // Esc puts the typed word back and closes the menu.
    _ = ed.handleKey(.escape);
    try testing.expectEqualStrings("cat a | wc", ed.buf.items);
    try testing.expectEqual(@as(usize, 5), ed.cursor);
    try testing.expect(ed.menu == null);
}

test "Enter keeps the menu selection and other keys close the menu" {
    var sh = try testShell();
    defer sh.deinit();
    // The menus here are built by hand; live completion would list the
    // working directory's files and make the test depend on them.
    sh.config.autocomplete = .tab;
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    typeText(&ed, "cat a");
    ed.menu = try pager.Menu.init(testing.allocator, &.{ "apple ", "apricot " }, ed.buf.items, 4, 5);
    _ = ed.handleKey(.{ .byte = '\t' });
    try testing.expectEqual(Outcome.handled, ed.handleKey(.{ .byte = '\r' }));
    try testing.expectEqualStrings("cat apple ", ed.buf.items);
    try testing.expect(ed.menu == null);

    // With nothing selected, Enter closes the menu and submits the line.
    ed.menu = try pager.Menu.init(testing.allocator, &.{ "x", "y" }, ed.buf.items, 10, 10);
    try testing.expectEqual(Outcome.accept, ed.handleKey(.{ .byte = '\r' }));
    try testing.expect(ed.menu == null);

    // A typed key closes the menu and is inserted.
    ed.menu = try pager.Menu.init(testing.allocator, &.{ "x", "y" }, ed.buf.items, 10, 10);
    _ = ed.handleKey(.{ .byte = '\t' });
    _ = ed.handleKey(.{ .byte = 'z' });
    try testing.expectEqualStrings("cat apple xz", ed.buf.items);
    try testing.expect(ed.menu == null);

    // Ctrl-G restores the word like Esc.
    ed.menu = try pager.Menu.init(testing.allocator, &.{ "q1", "q2" }, ed.buf.items, 10, 12);
    _ = ed.handleKey(.{ .byte = '\t' });
    try testing.expectEqualStrings("cat apple q1", ed.buf.items);
    _ = ed.handleKey(.{ .byte = 7 });
    try testing.expectEqualStrings("cat apple xz", ed.buf.items);
}

test "redo steps forward again and any new edit clears it" {
    var sh = try testShell();
    defer sh.deinit();
    sh.config.autocomplete = .tab;
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    typeText(&ed, "abc");
    _ = ed.handleKey(.{ .byte = 1 });
    typeText(&ed, "X");
    try testing.expectEqualStrings("Xabc", ed.buf.items);
    _ = ed.handleKey(.{ .byte = 31 });
    try testing.expectEqualStrings("abc", ed.buf.items);
    _ = ed.handleKey(.{ .byte = 31 });
    try testing.expectEqualStrings("", ed.buf.items);
    _ = ed.handleKey(.{ .alt = '/' });
    try testing.expectEqualStrings("abc", ed.buf.items);
    _ = ed.handleKey(.redo);
    try testing.expectEqualStrings("Xabc", ed.buf.items);
    // Nothing more to redo.
    _ = ed.handleKey(.{ .alt = '/' });
    try testing.expectEqualStrings("Xabc", ed.buf.items);

    // Undo, then type: the undone text cannot come back.
    _ = ed.handleKey(.{ .byte = 31 });
    typeText(&ed, "x");
    try testing.expectEqualStrings("xabc", ed.buf.items);
    try testing.expectEqual(@as(usize, 0), ed.redo_stack.items.len);
    _ = ed.handleKey(.{ .alt = '/' });
    try testing.expectEqualStrings("xabc", ed.buf.items);

    // Redo is a bindable function.
    try testing.expect(bindings.functionByName("redo").? == .redo);
    try testing.expect(bindings.functionByName("recall-cancelled").? == .recall_cancelled);
}

test "Ctrl-C keeps the line, Up on an empty line offers it first" {
    var sh = try testShell();
    defer sh.deinit();
    sh.config.autocomplete = .tab;
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    typeText(&ed, "git commit -m");
    try testing.expectEqual(Outcome.cancel, ed.handleKey(.{ .byte = 3 }));
    try testing.expectEqualStrings("", ed.buf.items);
    try testing.expectEqualStrings("git commit -m", ed.cancelled.items);

    // The next prompt starts empty (what `edit` does between lines).
    ed.resetLine();
    _ = ed.handleKey(.up);
    try testing.expectEqualStrings("git commit -m", ed.buf.items);
    // Up again goes to history (empty here, so the line stays).
    _ = ed.handleKey(.up);
    try testing.expectEqualStrings("git commit -m", ed.buf.items);
    try testing.expectEqualStrings("git commit -m", ed.cancelled.items);

    // An empty Ctrl-C does not lose it, the Alt-R key brings it back, and
    // undo takes it away again.
    ed.resetLine();
    try testing.expectEqual(Outcome.cancel, ed.handleKey(.{ .byte = 3 }));
    try testing.expectEqualStrings("git commit -m", ed.cancelled.items);
    ed.resetLine();
    _ = ed.handleKey(.{ .alt = 'r' });
    try testing.expectEqualStrings("git commit -m", ed.buf.items);
    _ = ed.handleKey(.{ .byte = 31 });
    try testing.expectEqualStrings("", ed.buf.items);
}

test "line keys act on the current line of a multi-line command" {
    var sh = try testShell();
    defer sh.deinit();
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("if true {\necho one\n}");
    ed.cursor = 12;
    _ = ed.handleKey(.{ .byte = 1 }); // Ctrl-A
    try testing.expectEqual(@as(usize, 10), ed.cursor);
    _ = ed.handleKey(.{ .byte = 5 }); // Ctrl-E
    try testing.expectEqual(@as(usize, 18), ed.cursor);
    _ = ed.handleKey(.{ .byte = 11 }); // Ctrl-K at the end joins the next line
    try testing.expectEqualStrings("if true {\necho one}", ed.buf.items);
    ed.cursor = 15;
    _ = ed.handleKey(.{ .byte = 21 }); // Ctrl-U kills to the line start
    try testing.expectEqualStrings("if true {\none}", ed.buf.items);
    _ = ed.handleKey(.{ .byte = 21 }); // and then joins the previous line
    try testing.expectEqualStrings("if true {one}", ed.buf.items);
    _ = ed.handleKey(.{ .alt = '\r' }); // Alt-Enter splits it again
    try testing.expectEqualStrings("if true {\none}", ed.buf.items);
}

test "typing ahead builds the live list once, after the last key" {
    var sh = try testShell();
    defer sh.deinit();
    try fixture.lowTierFixture(&sh);
    sh.config.autocomplete = .auto;
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{})) != .SUCCESS) return error.SkipZigTest;
    defer {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
    }
    var ed = Editor.init(&sh, fds[0], -1);
    defer ed.deinit();

    // Two bytes are still waiting: typing "$Z" builds nothing yet.
    _ = linux.write(fds[1], "ab", 2);
    ed.setLine("echo ");
    typeText(&ed, "$Z");
    try testing.expectEqual(@as(usize, 0), ed.candidate_builds);
    // Drained: the next key builds the list once, for the whole line.
    var sink: [2]u8 = undefined;
    _ = linux.read(fds[0], &sink, 2);
    typeText(&ed, "Q");
    try testing.expectEqual(@as(usize, 1), ed.candidate_builds);
    // Input waiting again: typing defers the list once more.
    _ = linux.write(fds[1], "a", 1);
    typeText(&ed, "_");
    try testing.expectEqual(@as(usize, 1), ed.candidate_builds);
}

test "Enter on a bare command name builds no live list" {
    var sh = try testShell();
    defer sh.deinit();
    try fixture.lowTierFixture(&sh);
    sh.config.autocomplete = .auto;
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{})) != .SUCCESS) return error.SkipZigTest;
    defer {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
    }
    var ed = Editor.init(&sh, fds[0], -1);
    defer ed.deinit();

    _ = linux.write(fds[1], "a", 1);
    typeText(&ed, "exi");
    var sink: [1]u8 = undefined;
    _ = linux.read(fds[0], &sink, 1);
    ed.setLine("exit");
    ed.live_due = true;
    ed.live_changed = true;
    try testing.expectEqual(Outcome.accept, ed.handleKey(.{ .byte = '\r' }));
    try testing.expectEqual(@as(usize, 0), ed.candidate_builds);
}

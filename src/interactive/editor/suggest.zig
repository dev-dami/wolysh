//! The hint after the cursor, from history, completion or a pattern.

const std = @import("std");
const complete = @import("../complete.zig");
const globhint = @import("../globhint.zig");
const testShell = @import("../../testing.zig").shell;
const editor = @import("../editor.zig");
const fixture = @import("fixture.zig");

const testing = std.testing;

const Editor = editor.Editor;
const lowTierFixture = fixture.lowTierFixture;

pub fn currentSuggestion(self: *Editor) ?[]const u8 {
    self.hint_is_hist = false;
    if (!self.sh.config.autosuggest) return null;
    if (self.cursor != self.buf.items.len) return null;
    if (self.buf.items.len == 0) return null;
    if (self.hist_index != null) {
        // A browsed entry is the user's own choice, not a suggestion.
        self.hint_hist = null;
        return null;
    }

    if (self.prediction()) |index| {
        self.hint_is_hist = true;
        if (self.hint_hist != index) {
            self.hint_hist = index;
            self.hint_taken = false;
        }
        return self.sh.hist.get(index)[self.buf.items.len..];
    }
    return self.completionHint();
}

/// Drops every history index the editor holds once the history has
/// changed under it: a `bind -x` command can run `history -c` or
/// `history -d` while a suggestion shows and the line stays the same.
pub fn syncHistory(self: *Editor) void {
    const gen = self.sh.hist.generation;
    if (gen == self.hist_gen) return;
    self.hist_gen = gen;
    self.pred_known = false;
    self.pred_hist = null;
    self.hint_hist = null;
    self.hint_taken = false;
    self.hist_index = null;
}

/// The history suggestion for the line as it stands, ranked once per
/// edit: the inline hint and the live list share it.
pub fn prediction(self: *Editor) ?usize {
    self.syncHistory();
    if (self.pred_known and std.mem.eql(u8, self.pred_line.items, self.buf.items)) return self.pred_hist;
    self.pred_known = false;
    self.pred_line.clearRetainingCapacity();
    self.pred_line.appendSlice(self.sh.gpa, self.buf.items) catch return null;
    self.pred_known = true;
    self.pred_low = false;
    self.hint_known = false;
    self.hist_ranks += 1;
    self.pred_hist = self.sh.hist.suggest(self.buf.items, self.sh.cwd, self.sh.config.suggest);
    return self.pred_hist;
}

/// What Tab would insert when that is unambiguous, as the hint when
/// history has none, as fish shows it. The low tier shows none.
pub fn completionHint(self: *Editor) ?[]const u8 {
    // The open menu already shows what Tab offers.
    if (!self.sh.config.completion or self.menu != null) return null;
    _ = self.prediction();
    if (self.pred_low) return null;
    const gpa = self.sh.gpa;
    if (self.hint_known and std.mem.eql(u8, self.hint_line.items, self.buf.items)) {
        return if (self.hint_text.items.len > 0) self.hint_text.items else null;
    }
    self.hint_known = false;
    self.hint_line.clearRetainingCapacity();
    self.hint_text.clearRetainingCapacity();
    self.hint_line.appendSlice(gpa, self.buf.items) catch return null;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    self.candidate_builds += 1;
    const hint = (complete.suggest(self.sh, arena_state.allocator(), self.buf.items) catch return null) orelse "";
    self.hint_text.appendSlice(gpa, hint) catch return null;
    self.hint_known = true;
    return if (hint.len > 0) self.hint_text.items else null;
}

/// How many paths the glob word under the cursor matches, as the dim
/// hint after the line. Worked out once per word, so redraws are free.
pub fn globPreview(self: *Editor) ?[]const u8 {
    if (!self.sh.config.autosuggest) return null;
    const line = self.buf.items;
    // `set -f`: Enter would not expand anything, so show nothing.
    if (self.sh.options.noglob) return null;
    const word = globhint.wordAt(line, self.cursor) orelse return null;
    // The key is the line up to the word's end: where the word sits in
    // the command decides whether it is previewed at all.
    const text = line[0..word.end];
    if (self.glob_known and std.mem.eql(u8, self.glob_word.items, text)) {
        return if (self.glob_text.items.len > 0) self.glob_text.items else null;
    }
    const gpa = self.sh.gpa;
    self.glob_known = false;
    self.glob_word.clearRetainingCapacity();
    self.glob_text.clearRetainingCapacity();
    self.glob_word.appendSlice(gpa, text) catch return null;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var buf: [64]u8 = undefined;
    if (globhint.hint(arena_state.allocator(), &buf, line, self.cursor, .{
        .dotglob = self.sh.options.dotglob,
        .nocaseglob = self.sh.options.nocaseglob,
        .extglob = self.sh.options.extglob,
    })) |shown| {
        self.glob_text.appendSlice(gpa, shown) catch return null;
    }
    self.glob_known = true;
    return if (self.glob_text.items.len > 0) self.glob_text.items else null;
}

pub fn acceptSuggestionOrMoveRight(self: *Editor) void {
    if (!self.acceptSuggestion()) self.moveRight();
}

/// Takes the shown correction or history suggestion into the line.
pub fn acceptSuggestion(self: *Editor) bool {
    if (self.currentCachedCorrection()) |command| {
        self.setLine(command);
        return true;
    }
    if (self.currentSuggestion()) |remaining| {
        const from_history = self.hint_is_hist;
        self.insertSlice(remaining);
        if (self.hint_hist) |index| if (from_history) {
            self.sh.hist.noteAccepted(index);
            self.hint_taken = true;
        };
        return true;
    }
    return false;
}

/// Tells the history what became of the suggestion this line was shown:
/// taken, typed out in full (with arguments or not), or passed over for
/// something else.
pub fn noteSuggestionRun(self: *Editor) void {
    self.syncHistory();
    const index = self.hint_hist orelse return;
    self.hint_hist = null;
    const taken = self.hint_taken;
    self.hint_taken = false;
    if (taken) return;
    if (std.mem.startsWith(u8, self.buf.items, self.sh.hist.get(index))) {
        self.sh.hist.noteAccepted(index);
    } else {
        self.sh.hist.noteRejected(index);
    }
}

pub fn currentCachedCorrection(self: *Editor) ?[]const u8 {
    if (!self.sh.config.autosuggest or self.cursor != self.buf.items.len or self.buf.items.len == 0) return null;
    if (self.hist_index != null) return null;
    if (std.mem.indexOfAny(u8, self.buf.items, " \t|&;<>()/\\") != null) return null;
    return self.sh.command_cache.correction(self.buf.items);
}

/// Keeps the inline completion hint worked out from the live candidates,
/// so the redraw builds none of its own.
pub fn keepHint(self: *Editor, hint: []const u8) void {
    const gpa = self.sh.gpa;
    self.hint_line.clearRetainingCapacity();
    self.hint_text.clearRetainingCapacity();
    self.hint_known = false;
    self.hint_line.appendSlice(gpa, self.buf.items) catch return;
    self.hint_text.appendSlice(gpa, hint) catch return;
    self.hint_known = true;
}

test "autosuggestion comes from history" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.hist.add(sh.gpa, "git checkout main");

    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("git ch");
    try testing.expectEqualStrings("eckout main", ed.currentSuggestion().?);
    ed.acceptSuggestionOrMoveRight();
    try testing.expectEqualStrings("git checkout main", ed.buf.items);
}

test "a suggestion cached before the history changes is dropped, not read" {
    var sh = try testShell();
    defer sh.deinit();
    sh.config.completion = false;
    try sh.hist.add(sh.gpa, "git checkout main");

    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("git ch");
    try testing.expectEqualStrings("eckout main", ed.currentSuggestion().?);
    // What `bind -x '...': history -c` does while the suggestion shows: the
    // line is the same, the entry the cache points at is gone.
    sh.hist.clear(sh.gpa);
    try testing.expect(ed.currentSuggestion() == null);
    ed.noteSuggestionRun();

    // An entry replaced at the same index is not the cached one either.
    try sh.hist.add(sh.gpa, "git cherry-pick x");
    try testing.expectEqualStrings("erry-pick x", ed.currentSuggestion().?);
    sh.hist.remove(sh.gpa, 0);
    try sh.hist.add(sh.gpa, "git checkout dev");
    try testing.expectEqualStrings("eckout dev", ed.currentSuggestion().?);

    // Browsing state does not outlive the entries it points at.
    ed.setLine("");
    ed.historyPrev();
    try testing.expectEqualStrings("git checkout dev", ed.buf.items);
    sh.hist.clear(sh.gpa);
    ed.historyPrev();
    ed.historyNext();
}

test "accepting a completion hint does not credit an earlier history hint" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.hist.add(sh.gpa, "cat src/lang/lexical");

    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    ed.setLine("cat src/lang/lex");
    try testing.expectEqualStrings("ical", ed.currentSuggestion().?);
    // One more character leaves the history entry behind; the completion of
    // `src/lang/lexer.zig` is what Right takes now.
    ed.setLine("cat src/lang/lexe");
    try testing.expectEqualStrings("r.zig", ed.currentSuggestion().?);
    try testing.expect(ed.acceptSuggestion());
    try testing.expectEqualStrings("cat src/lang/lexer.zig", ed.buf.items);
    try testing.expect(!ed.hint_taken);
    try testing.expectEqual(@as(usize, 0), sh.hist.feedback_len);
    // Running the line then tells the history its hint was passed over.
    ed.noteSuggestionRun();
    try testing.expectEqual(@as(i32, -1), sh.hist.feedback[0].net);
}

test "cached command correction appears inline and Right accepts it" {
    var sh = try testShell();
    defer sh.deinit();
    try sh.command_cache.remember(sh.gpa, "gti", &.{.{ .name = "git", .distance = 1 }});

    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();
    ed.setLine("gt");

    try testing.expectEqualStrings("git", ed.currentCachedCorrection().?);
    ed.acceptSuggestionOrMoveRight();
    try testing.expectEqualStrings("git", ed.buf.items);
}

test "one edit ranks history and builds candidates once" {
    var sh = try testShell();
    defer sh.deinit();
    try lowTierFixture(&sh);
    sh.config.autocomplete = .auto;

    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();
    ed.setLine("echo $Z");
    ed.refreshLive(true);
    _ = ed.currentSuggestion();
    _ = ed.currentSuggestion();
    try testing.expectEqual(@as(usize, 1), ed.hist_ranks);
    try testing.expectEqual(@as(usize, 1), ed.candidate_builds);
    // Another edit is another prediction.
    ed.setLine("echo $ZQ_0");
    ed.refreshLive(true);
    _ = ed.currentSuggestion();
    try testing.expectEqual(@as(usize, 2), ed.hist_ranks);
    try testing.expectEqual(@as(usize, 2), ed.candidate_builds);
}

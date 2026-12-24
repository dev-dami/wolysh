//! The completion menu, opened with Tab or shown while typing.

const std = @import("std");
const highlight = @import("../highlight.zig");
const complete = @import("../complete.zig");
const confidence = @import("../confidence.zig");
const pager = @import("../pager.zig");
const editor = @import("../editor.zig");
const frame_mod = @import("frame.zig");
const keys = @import("keys.zig");

const Editor = editor.Editor;
const menu_screen_min = frame_mod.menu_screen_min;
const Key = keys.Key;

pub fn handleTab(self: *Editor) void {
    if (!self.sh.config.completion) return;
    var arena_state = std.heap.ArenaAllocator.init(self.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = complete.complete(self.sh, arena, self.buf.items, self.cursor) catch return;
    if (result.items.len == 0) return;

    if (result.items.len == 1) {
        self.replaceRange(result.start, self.cursor, result.items[0]);
        return;
    }

    const prefix_len = complete.commonPrefix(result.items);
    const typed_len = self.cursor - result.start;
    if (prefix_len > typed_len) {
        self.replaceRange(result.start, self.cursor, result.items[0][0..prefix_len]);
        return;
    }

    // Ambiguous: open the menu below the line. Further keys go to
    // `handleMenuKey` while it is open. A screen with no room for it
    // only rings the bell, as Bash does before listing.
    self.closeMenu();
    if (self.height < menu_screen_min) {
        self.write("\x07");
        return;
    }
    self.menu = pager.Menu.init(self.sh.gpa, result.items, self.buf.items, result.start, self.cursor) catch return;
    // Descriptions are only worked out (and stat'ed) for a menu.
    self.decorateMenu(arena, result);
}

pub fn closeMenu(self: *Editor) void {
    if (self.menu) |*menu| menu.deinit();
    self.menu = null;
    self.menu_live = false;
}

/// Most candidates the live list copies; the rest only count in its
/// "…and N more" row.
pub const live_items = 400;

/// After an edit, lists the candidates for the word at the end of the
/// line below it, as zsh-autocomplete does. Only cheap sources take
/// part (see `complete.live`); a single candidate that the inline hint
/// already shows gets no list.
pub fn refreshLive(self: *Editor, changed: bool) void {
    if (self.menu != null and !self.menu_live) return;
    if (self.live_skip) {
        self.live_skip = false;
        self.live_hidden = true;
        return;
    }
    if (changed) self.live_hidden = false;
    // A move that leaves the end of the line drops the list; other keys
    // that change nothing keep it.
    if (!changed and (self.menu == null or self.cursor == self.buf.items.len)) return;
    const was_shown = self.live_shown;
    self.live_shown = false;
    self.closeMenu();
    if (!self.wantsLive()) return;

    var arena_state = std.heap.ArenaAllocator.init(self.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const hist_index = self.prediction();
    self.candidate_builds += 1;
    var result = complete.live(self.sh, arena, self.buf.items) catch return;
    self.keepHint(complete.hintOf(result, self.buf.items) orelse "");
    if (result.items.len == 0) return;
    const typed = self.buf.items[result.start..];
    if (result.items.len == 1 and std.mem.startsWith(u8, result.items[0], typed)) return;
    if (self.sh.config.autocomplete == .auto) {
        const ranked = self.sh.config.autosuggest and blk: {
            const index = hist_index orelse break :blk false;
            break :blk confidence.historyDominates(result.items, self.buf.items, result.start, self.sh.hist.get(index));
        };
        const shown = was_shown and self.live_start == result.start;
        const tier = confidence.classify(result.items, typed, ranked, self.sh.config.autocomplete_rows, shown);
        // Too many candidates to list also means none to extend the line
        // with; a history suggestion is unaffected.
        self.pred_low = tier == .low;
        if (tier != .medium) return;
    }
    self.live_shown = true;
    self.live_start = result.start;
    const total = result.items.len;
    if (total > live_items) {
        result.items = result.items[0..live_items];
        if (result.descriptions.len > live_items) result.descriptions = result.descriptions[0..live_items];
    }
    self.menu = pager.Menu.init(self.sh.gpa, result.items, self.buf.items, result.start, self.cursor) catch return;
    self.menu_live = true;
    self.menu.?.hidden = total - result.items.len;
    self.decorateMenu(arena, result);
}

pub fn wantsLive(self: *Editor) bool {
    const config = self.sh.config;
    if (config.autocomplete == .tab or !config.completion or self.live_hidden) return false;
    if (self.cursor != self.buf.items.len or self.buf.items.len == 0 or self.hist_index != null) return false;
    if (std.mem.indexOfScalar(u8, self.buf.items, '\n') != null) return false;
    if (self.sh.options.vi and self.vi.mode == .normal) return false;
    return self.height >= menu_screen_min;
}

/// Descriptions and file colours for a menu just opened on `result`.
pub fn decorateMenu(self: *Editor, arena: std.mem.Allocator, result: complete.Result) void {
    const menu = &(self.menu orelse return);
    const descriptions = complete.describe(self.sh, arena, result) catch &.{};
    menu.describe(descriptions) catch {};
    if (highlight.colorEnabled(self.sh) and self.sh.config.highlight) {
        const styles = complete.styles(self.sh, arena, result) catch &.{};
        menu.style(styles) catch {};
    }
}

/// A key while the live list shows. Tab completes as usual and then
/// selects the first candidate when that opens a menu; Down and
/// Shift-Tab start a selection at the first or last candidate; Esc hides
/// the list. Every other key goes to the line, which refreshes the list.
pub fn handleLiveKey(self: *Editor, key: Key) bool {
    switch (key) {
        .byte => |b| switch (b) {
            '\t' => {
                self.closeMenu();
                self.handleTab();
                if (self.menu) |*menu| {
                    menu.selected = 0;
                    self.replaceRange(menu.start, menu.end, menu.items[0].text);
                    menu.end = self.cursor;
                }
                return true;
            },
            // Edits and plain characters redraw the line anyway.
            0x7f, 8, 23, 21, 11 => {},
            else => if (b < 0x20) return self.dismissMenu(),
        },
        .down, .back_tab => {
            const menu = &(self.menu.?);
            self.menu_live = false;
            const index: usize = if (key == .down) 0 else menu.items.len - 1;
            menu.selected = index;
            self.replaceRange(menu.start, menu.end, menu.items[index].text);
            menu.end = self.cursor;
            return true;
        },
        .escape => if (!self.sh.options.vi) {
            self.closeMenu();
            self.live_hidden = true;
            return true;
        },
        .utf8, .left, .right, .home, .end, .delete, .word_left, .word_right, .resize => {},
        else => return self.dismissMenu(),
    }
    self.closeMenu();
    return false;
}

/// Rows the open menu needs to list every item on the current width,
/// laid out as `pager.draw` lays it out.
pub fn menuRowsWanted(self: *Editor) usize {
    const menu = &(self.menu orelse return 0);
    return pager.rowsWanted(menu, self.width);
}

/// Writes the menu rows below a frame that has `command_rows` rows and
/// returns how many it wrote.
pub fn writeMenuRows(self: *Editor, command_rows: usize) usize {
    const menu = &(self.menu orelse return 0);
    const limit = pager.maxRows(self.height, command_rows);
    return pager.draw(&self.frame.writer, menu, self.width, if (self.menu_live) @min(limit, self.sh.config.autocomplete_rows) else limit);
}

/// A key while the menu is open. Tab, Shift-Tab and the arrows move the
/// selection, which replaces the word in the line as it moves; Enter
/// keeps it and Esc or Ctrl-G puts the typed word back. Any other key
/// closes the menu, erases it, and returns false so the key then does
/// what it normally does.
pub fn handleMenuKey(self: *Editor, key: Key) bool {
    if (self.menu_live) return self.handleLiveKey(key);
    const menu = &(self.menu.?);
    const rows: isize = @intCast(@max(menu.rows, 1));
    const step: isize = switch (key) {
        .byte => |b| switch (b) {
            '\t' => 1,
            '\r', '\n' => {
                if (menu.selected == null) return self.dismissMenu();
                self.closeMenu();
                return true;
            },
            7 => return self.cancelMenu(), // Ctrl-G
            else => return self.dismissMenu(),
        },
        .escape => return self.cancelMenu(),
        .back_tab, .up => -1,
        .down => 1,
        .left => -rows,
        .right => rows,
        .resize => return true,
        else => return self.dismissMenu(),
    };
    const index = menu.stepped(step);
    menu.selected = index;
    self.replaceRange(menu.start, menu.end, menu.items[index].text);
    menu.end = self.cursor;
    return true;
}

pub fn cancelMenu(self: *Editor) bool {
    const menu = &(self.menu.?);
    self.replaceRange(menu.start, menu.end, menu.original);
    self.closeMenu();
    self.live_skip = true;
    return true;
}

/// Closes the menu and redraws without it, so whatever the key does next
/// (print `^C`, run a bound command, submit the line) starts below the
/// command line with no menu rows left on screen.
pub fn dismissMenu(self: *Editor) bool {
    self.closeMenu();
    if (self.command_frame_active) self.render();
    return false;
}

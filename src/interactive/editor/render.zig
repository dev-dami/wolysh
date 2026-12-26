//! Draws the prompt, the coloured line, the hint and the menu.

const std = @import("std");
const sys = @import("../../base/sys.zig");
const highlight = @import("../highlight.zig");
const wcwidth = @import("../../base/wcwidth.zig");
const pager = @import("../pager.zig");
const testShell = @import("../../testing.zig").shell;
const editor = @import("../editor.zig");
const frame_mod = @import("frame.zig");

const testing = std.testing;

const tryWrite = editor.Editor.tryWrite;
const Editor = editor.Editor;
const menu_screen_min = frame_mod.menu_screen_min;
const displayWidth = frame_mod.displayWidth;
const isControl = frame_mod.isControl;
const Pos = frame_mod.Pos;
const layoutStep = frame_mod.layoutStep;
const layout = frame_mod.layout;
const cursorCell = frame_mod.cursorCell;
const writeRows = frame_mod.writeRows;
const diffFrames = frame_mod.diffFrames;
const reflowedCursorRow = frame_mod.reflowedCursorRow;
const isBlank = frame_mod.isBlank;

/// How deeply the next line of a multi-line command nests, for the indent of
/// its continuation prompt: brackets and `then`/`do` blocks the lines so far
/// left open. Quotes and comments are skipped. It is an estimate for display,
/// not a parse, and never goes below zero.
const Nesting = struct {
    depth: usize = 0,
    /// The quote of a string still open at the end of the last line.
    quote: u8 = 0,

    fn feed(self: *Nesting, line: []const u8) void {
        var i: usize = 0;
        while (i < line.len) {
            const c = line[i];
            if (self.quote != 0) {
                if (c == '\\' and self.quote == '"') {
                    i += 2;
                    continue;
                }
                if (c == self.quote) self.quote = 0;
                i += 1;
                continue;
            }
            const word_start = i == 0 or isSeparator(line[i - 1]);
            switch (c) {
                '\\' => {
                    i += 2;
                    continue;
                },
                '\'', '"' => self.quote = c,
                '#' => if (word_start) return,
                '{', '(' => self.depth += 1,
                '}', ')' => self.depth -|= 1,
                'a'...'z' => if (word_start) {
                    var end = i;
                    while (end < line.len and std.ascii.isAlphanumeric(line[end])) end += 1;
                    if (end == line.len or isSeparator(line[end])) {
                        const word = line[i..end];
                        if (std.mem.eql(u8, word, "then") or std.mem.eql(u8, word, "do")) self.depth += 1;
                        if (std.mem.eql(u8, word, "fi") or std.mem.eql(u8, word, "done")) self.depth -|= 1;
                    }
                    i = end;
                    continue;
                },
                else => {},
            }
            i += 1;
        }
    }

    fn isSeparator(c: u8) bool {
        return isBlank(c) or c == ';' or c == '&' or c == '|' or c == '(' or c == ')';
    }
};

pub fn clearScreen(self: *Editor) void {
    self.write("\x1b[2J\x1b[H");
    // Raw mode leaves newlines alone, so each needs its carriage return.
    var lines = std.mem.splitScalar(u8, self.prompt_head, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) self.write("\r\n");
        first = false;
        self.write(line);
    }
    self.command_frame_active = false;
    self.command_cursor_row = 0;
}

pub fn updateWidth(self: *Editor) void {
    if (sys.windowSize(self.out_fd)) |ws| {
        self.width = ws.cols;
        self.height = ws.rows;
    }
    if (self.width == 0) self.width = 80;
    if (self.height == 0) self.height = 24;
}

pub fn render(self: *Editor) void {
    if (self.vi.searching) |direction| {
        const label: []const u8 = if (direction == '/') "/" else "?";
        self.renderFrame(label, self.vi.query.items, self.vi.query.items.len, .plain);
        return;
    }
    self.renderFrame(self.prompt_text, self.buf.items, self.cursor, if (self.hints) .full else .highlighted);
}

/// `text` with control characters spelled out in caret notation, which is
/// how the frame draws them and what `wcwidth.width` measures.
pub fn visible(self: *Editor, text: []const u8) []const u8 {
    for (text) |c| {
        if (isControl(c)) break;
    } else return text;
    self.visible_scratch.clearRetainingCapacity();
    for (text) |c| {
        if (isControl(c)) {
            self.visible_scratch.append(self.sh.gpa, '^') catch return text;
            self.visible_scratch.append(self.sh.gpa, if (c == 0x7f) '?' else c + 0x40) catch return text;
        } else {
            self.visible_scratch.append(self.sh.gpa, c) catch return text;
        }
    }
    return self.visible_scratch.items;
}

/// The prompt drawn before logical line `index` of a frame: `first` for
/// the first line, after that the continuation prompt, indented by how
/// deeply the lines before it nest.
pub fn linePrompt(self: *Editor, first: []const u8, index: usize, nesting: Nesting, scratch: *std.Io.Writer.Allocating) []const u8 {
    if (index == 0) return first;
    scratch.writer.end = 0;
    if (self.write_continuation) |write_prompt| write_prompt(&scratch.writer, self.sh, @max(nesting.depth, 1)) catch {};
    return scratch.writer.buffered();
}

/// Walks the cursor offsets of a frame (`prompt_text` and then `text`,
/// continuation prompts before later lines) in order, with the cell the
/// cursor shows on at each. Rendering and vertical motion share it, so
/// Up and Down land where the eye expects.
pub const Walk = struct {
    ed: *Editor,
    prompt_text: []const u8,
    text: []const u8,
    /// The cursor offset the frame makes room for (see `renderFrame`).
    cursor: usize,
    width: usize,
    scratch: std.Io.Writer.Allocating,
    offset: usize = 0,
    line_index: usize = 0,
    line_start: usize = 0,
    nesting: Nesting = .{},
    /// Where the text before `offset` ends.
    before: Pos = .{},

    pub fn init(ed: *Editor, prompt_text: []const u8, text: []const u8, cursor: usize) Walk {
        return .{
            .ed = ed,
            .prompt_text = prompt_text,
            .text = text,
            .cursor = cursor,
            .width = ed.width,
            .scratch = .init(ed.sh.gpa),
            .before = layout(.{}, prompt_text, ed.width, .prompt),
        };
    }

    pub fn deinit(self: *Walk) void {
        self.scratch.deinit();
    }

    pub fn cell(self: *const Walk) Pos {
        // The end of a full row that has no room after it: the last
        // cell of that row, after every other.
        if (!self.roomAfter()) return self.before;
        return cursorCell(self.before, self.text, self.offset, self.width);
    }

    /// False at the end of an earlier line that fills its last row
    /// without the cursor after it, so the next line follows directly.
    fn roomAfter(self: *const Walk) bool {
        if (self.offset >= self.text.len or self.text[self.offset] != '\n') return true;
        return self.before.col < self.width or self.offset == self.cursor;
    }

    /// Steps to the next cursor offset; false at the end of the text.
    pub fn next(self: *Walk) bool {
        if (self.offset >= self.text.len) return false;
        if (self.text[self.offset] == '\n') {
            const end = if (self.roomAfter()) self.before.settled(self.width) else self.before;
            self.nesting.feed(self.text[self.line_start..self.offset]);
            self.line_index += 1;
            self.offset += 1;
            self.line_start = self.offset;
            const prompt_text = self.ed.linePrompt(self.prompt_text, self.line_index, self.nesting, &self.scratch);
            self.before = layout(.{ .row = end.row + 1 }, prompt_text, self.width, .prompt);
            return true;
        }
        const step = layoutStep(self.before, self.text, self.offset, self.width, .buffer);
        self.before = step.pos;
        self.offset = step.next;
        return true;
    }
};

/// The cell the cursor shows on at `offset` of the edited line.
pub fn cellOf(self: *Editor, offset: usize) Pos {
    var walk: Walk = .init(self, self.prompt_text, self.buf.items, self.cursor);
    defer walk.deinit();
    while (walk.offset < offset and walk.next()) {}
    return walk.cell();
}

pub const Decoration = enum { plain, highlighted, full };

/// Draws the prompt and `text` with the cursor at `cursor`, replacing
/// the previous frame. Positions come from `layout`, which wraps the
/// way the terminal does (wide characters included). A line that fills
/// its last row exactly gets an empty row after it when the cursor is at
/// its end, so the cursor never shows on the following line (or past the
/// margin); the last line always has it. A frame taller than the
/// screen is drawn as a screen-high window around the cursor, because
/// the terminal cannot move the cursor above its top row to redraw it.
pub fn renderFrame(self: *Editor, prompt_text: []const u8, text: []const u8, cursor: usize, decoration: Decoration) void {
    self.updateWidth();
    if (self.command_frame_active and self.width != self.drawn_width) self.climbAfterResize();
    self.frame.writer.end = 0;
    self.out.writer.end = 0;
    const width = self.width;

    const end = composeLines(self, prompt_text, text, cursor, decoration);

    var walk: Walk = .init(self, prompt_text, text, cursor);
    defer walk.deinit();
    while (walk.offset < cursor and walk.next()) {}
    const cursor_cell = walk.cell();

    const view = chooseView(self, end, cursor_cell, decoration);
    const screen_rows = @max(self.height, 1);
    var end_row = view.last - view.first + view.menu_rows;
    const cursor_row = cursor_cell.row - view.first;
    const cursor_at: Pos = .{ .row = cursor_row, .col = cursor_cell.col };
    const diffed = drawBody(self, view, end.row, cursor_at, end_row, screen_rows);
    self.drawn_width = width;
    self.drawn_height = self.height;
    self.drawn_window = !(view.first == 0 and view.last == end.row);

    // Rows are counted from the top of what was drawn from here on.
    self.drawn_cursor = cursor_at;
    if (!diffed) {
        self.out.writer.writeAll("\r") catch {};
        var scratch: [64]u8 = undefined;
        if (end_row > cursor_row) {
            const sequence = std.fmt.bufPrint(&scratch, "\x1b[{d}A", .{end_row - cursor_row}) catch "";
            self.out.writer.writeAll(sequence) catch {};
        } else if (cursor_row > end_row) {
            const sequence = std.fmt.bufPrint(&scratch, "\x1b[{d}B", .{cursor_row - end_row}) catch "";
            self.out.writer.writeAll(sequence) catch {};
        }
        if (cursor_cell.col > 0) {
            const sequence = std.fmt.bufPrint(&scratch, "\x1b[{d}C", .{cursor_cell.col}) catch "";
            self.out.writer.writeAll(sequence) catch {};
        }
    }

    // One write per frame, not one per cursor move.
    self.write(self.out.writer.buffered());

    // A whole frame taller than the screen scrolled its top away: the
    // next redraw can only climb to the top row of the screen.
    var top_row = cursor_row;
    if (end_row >= screen_rows) {
        top_row = (screen_rows - 1) -| (end_row - cursor_row);
        end_row = top_row + (end_row - cursor_row);
    }
    self.command_frame_active = true;
    self.command_cursor_row = top_row;
    self.command_end_row = end_row;
}

/// Which rows of the frame are on screen, and how many menu rows follow them.
const View = struct {
    first: usize,
    last: usize,
    menu_rows: usize,
    /// Where the menu rows start in `frame`: the command ends here.
    command_len: usize,
};

/// Writes the prompt and every line of `text` into `frame`, highlighted and
/// with the hint after the last one. Returns the cell the frame ends in.
fn composeLines(self: *Editor, prompt_text: []const u8, text: []const u8, cursor: usize, decoration: Decoration) Pos {
    const width = self.width;
    var continuation: std.Io.Writer.Allocating = .init(self.sh.gpa);
    defer continuation.deinit();

    var line_start: usize = 0;
    var line_index: usize = 0;
    var line_pos: Pos = .{};
    var end: Pos = .{};
    var nesting: Nesting = .{};
    const multiline = std.mem.indexOfScalar(u8, text, '\n') != null;
    const colour = decoration != .plain and self.sh.config.highlight;
    // One stat budget for the whole frame, not for each line.
    var path_checks: u8 = highlight.max_path_checks;
    // Delimiters left open by earlier lines, for the lines after them.
    var carry: highlight.Carry = .{};

    while (true) : (line_index += 1) {
        const line_end = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse text.len;
        const line = text[line_start..line_end];
        const line_prompt = self.linePrompt(prompt_text, line_index, nesting, &continuation);
        tryWrite(&self.frame.writer, line_prompt);
        var pos = layout(line_pos, line_prompt, width, .prompt);
        pos = layout(pos, line, width, .buffer);

        const shown = self.visible(line);
        if (colour) {
            highlight.renderCarry(&self.frame.writer, self.sh, shown, &path_checks, &carry) catch {};
        } else {
            self.frame.writer.writeAll(shown) catch {};
        }

        if (line_end == text.len) {
            var correction_text: [320]u8 = undefined;
            const suggestion = if (decoration == .full and !multiline) blk: {
                if (self.currentCachedCorrection()) |name| {
                    break :blk std.fmt.bufPrint(&correction_text, "  => {s}", .{name}) catch null;
                }
                // A suggestion wins over the glob preview.
                break :blk self.currentSuggestion() orelse self.globPreview();
            } else null;
            if (suggestion) |hint_text| {
                pos = layout(pos, hint_text, width, .buffer);
                self.frame.writer.writeAll(if (highlight.colorEnabled(self.sh)) self.sh.config.theme.suggestion.orElse(highlight.gray) else highlight.dim) catch {};
                self.frame.writer.writeAll(self.visible(hint_text)) catch {};
                self.frame.writer.writeAll(highlight.reset) catch {};
            }
        }
        // At the exact right margin the terminal has not wrapped yet;
        // move to the next row so the row arithmetic holds.
        const room = pos.col >= width and (line_end == text.len or cursor == line_end);
        if (room) self.frame.writer.writeAll("\r\n") catch {};
        self.end_fresh = room;
        end = if (room) pos.settled(width) else pos;
        if (line_end == text.len) return end;
        self.frame.writer.writeAll("\r\n") catch {};
        nesting.feed(line);
        line_pos = .{ .row = end.row + 1 };
        line_start = line_end + 1;
    }
}

/// Picks the rows of the frame to show and appends the menu rows below them.
fn chooseView(self: *Editor, end: Pos, cursor_cell: Pos, decoration: Decoration) View {
    // A final frame (hints off: the line was submitted or cancelled) is
    // drawn whole, so all of it reaches the scrollback.
    const screen_rows = @max(self.height, 1);
    // A screen too small for a menu (it shrank while one was open)
    // keeps the selected word and drops the menu.
    if (self.menu != null and screen_rows < menu_screen_min) self.closeMenu();
    // While the menu is open it always keeps a few rows: the command is
    // windowed around the cursor in what is left, so a command that
    // fills the screen never hides the menu that Tab is cycling.
    const menu_open = decoration == .full and self.menu != null;
    const menu_room = if (menu_open) @min(pager.min_rows, screen_rows - 1, self.menuRowsWanted()) else 0;
    const command_screen = screen_rows - menu_room;
    var first: usize = 0;
    var last = end.row;
    if (self.hints and end.row >= command_screen) {
        first = @min(self.view_top, end.row + 1 - command_screen);
        if (cursor_cell.row < first) first = cursor_cell.row;
        if (cursor_cell.row >= first + command_screen) first = cursor_cell.row + 1 - command_screen;
        last = first + command_screen - 1;
    }
    self.view_top = first;
    // The completion menu is the frame's last rows, below the rows on
    // screen, so the next redraw repaints or clears it like the rest of
    // the frame.
    const command_len = self.frame.writer.end;
    var menu_rows: usize = 0;
    if (menu_open) menu_rows = self.writeMenuRows(last - first + 1);
    self.end_fresh = self.end_fresh and last == end.row and menu_rows == 0;
    return .{ .first = first, .last = last, .menu_rows = menu_rows, .command_len = command_len };
}

/// Puts the frame into `out`: only what changed when the frame on screen and
/// this one are alike, else the whole of it. True when it was a difference.
fn drawBody(self: *Editor, view: View, end_row_of_text: usize, cursor_at: Pos, end_row: usize, screen_rows: usize) bool {
    const width = self.width;
    const command_len = view.command_len;
    const whole = view.first == 0 and view.last == end_row_of_text and view.menu_rows == 0;
    // Typing usually changes only the cells at the end of the line, so
    // when the frame on screen and this one are both whole, short, and
    // drawn at the same size, write just the difference.
    var diffed = false;
    if (whole and self.prev_valid and self.command_frame_active and !self.drawn_window and
        width == self.drawn_width and self.height == self.drawn_height and
        end_row < screen_rows and self.command_cursor_row == self.drawn_cursor.row)
    {
        self.body.writer.end = 0;
        diffed = diffFrames(&self.body.writer, self.prev_frame.items, self.frame.writer.buffered()[0..command_len], self.drawn_cursor, cursor_at, width);
        if (diffed) self.out.writer.writeAll(self.body.writer.buffered()) catch {};
    }
    self.prev_valid = false;
    if (whole and self.hints and end_row < screen_rows) {
        self.prev_frame.clearRetainingCapacity();
        self.prev_frame.appendSlice(self.sh.gpa, self.frame.writer.buffered()[0..command_len]) catch {};
        self.prev_valid = self.prev_frame.items.len == command_len;
    }
    if (diffed) return true;

    self.out.writer.writeAll("\r") catch {};
    if (self.command_frame_active and self.command_cursor_row > 0) {
        var up: [64]u8 = undefined;
        const sequence = std.fmt.bufPrint(&up, "\x1b[{d}A", .{self.command_cursor_row}) catch "";
        self.out.writer.writeAll(sequence) catch {};
    }
    self.out.writer.writeAll("\x1b[J") catch {};
    if (view.first == 0 and view.last == end_row_of_text) {
        self.out.writer.writeAll(self.frame.writer.buffered()) catch {};
    } else {
        const frame = self.frame.writer.buffered();
        self.body.writer.end = 0;
        writeRows(&self.body.writer, frame[0..command_len], width, view.first, view.last);
        tryWrite(&self.body.writer, frame[command_len..]);
        self.out.writer.writeAll(self.body.writer.buffered()) catch {};
    }
    return false;
}

/// The width changed since the frame was drawn. A terminal that reflows
/// re-wrapped the frame's lines at the new width, one that does not (xterm)
/// kept its rows, and nothing tells the two apart. Climb to whichever top
/// row is higher, so no stale copy of the prompt is left above the
/// redraw: the reflowed count when narrower (lines take more rows), the
/// drawn count when wider (wrapped lines took more rows). The cost is
/// that the other kind of terminal loses as many rows of earlier output
/// above the prompt as the two counts differ.
pub fn climbAfterResize(self: *Editor) void {
    const drawn = if (self.drawn_window) self.body.writer.buffered() else self.frame.writer.buffered();
    const reflowed = reflowedCursorRow(drawn, self.drawn_width, self.width, self.drawn_cursor);
    self.command_cursor_row = @max(self.command_cursor_row, reflowed);
}

/// Moves below the current frame so output can follow it; the next render
/// starts a fresh frame there.
pub fn leaveFrame(self: *Editor) void {
    if (self.command_frame_active and self.command_end_row > self.command_cursor_row) {
        var scratch: [64]u8 = undefined;
        const sequence = std.fmt.bufPrint(&scratch, "\x1b[{d}B", .{self.command_end_row - self.command_cursor_row}) catch "";
        self.write(sequence);
    }
    // A last line that filled its row already moved to a fresh row, as
    // when a command is submitted; another newline would leave a blank.
    self.write(if (self.command_frame_active and self.end_fresh) "\r" else "\r\n");
    self.command_frame_active = false;
    self.command_cursor_row = 0;
}

test "measured prompt width drives cursor placement" {
    var sh = try testShell();
    defer sh.deinit();
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    // A highlighted body must measure the same as the raw text.
    var body: std.Io.Writer.Allocating = .init(testing.allocator);
    defer body.deinit();
    try highlight.render(&body.writer, &sh, "echo \"a b\"");
    try testing.expectEqual(displayWidth("echo \"a b\""), displayWidth(body.writer.buffered()));
}

test "control characters render in caret notation" {
    var sh = try testShell();
    defer sh.deinit();
    var ed = Editor.init(&sh, -1, -1);
    defer ed.deinit();

    try testing.expectEqualStrings("a^Ib", ed.visible("a\tb"));
    try testing.expectEqual(@as(usize, 4), wcwidth.width("a\tb"));
}

test "continuation prompts indent by open blocks" {
    var nesting: Nesting = .{};
    nesting.feed("if true {");
    try testing.expectEqual(@as(usize, 1), nesting.depth);
    nesting.feed("for x in a b; do # a { in a comment");
    try testing.expectEqual(@as(usize, 2), nesting.depth);
    nesting.feed("echo \"} (\" '{' done=1 ${#x}");
    try testing.expectEqual(@as(usize, 2), nesting.depth);
    nesting.feed("done; }");
    try testing.expectEqual(@as(usize, 0), nesting.depth);
    nesting.feed("fi )");
    try testing.expectEqual(@as(usize, 0), nesting.depth);
    nesting.feed("echo 'open");
    nesting.feed("{ still quoted' {");
    try testing.expectEqual(@as(usize, 1), nesting.depth);
}

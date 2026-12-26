//! Interactive line editor: cursor movement, history, tab completion,
//! autosuggestions, syntax highlighting, a kill ring with undo, bracketed
//! paste and an optional vi mode.
//!
//! Rendering is a full-line redraw. The editor tracks how many terminal rows the
//! previous frame occupied, moves back to the start of the input, clears, and
//! repaints — then walks the cursor to its logical position. That keeps wrapped
//! lines and long histories correct without incremental-diff bookkeeping.
//! Positions come from `layout`, which wraps exactly as the terminal does, and
//! a frame taller than the screen is drawn as a screen-high window around the
//! cursor. Up and Down use the same layout to move by screen row.
//!
//! The buffer is UTF-8. Every cursor movement and deletion steps over whole
//! characters (a code point plus its combining marks), and widths come from
//! `wcwidth.zig`, so wide and combining characters wrap and place the cursor
//! correctly. Control characters are drawn in caret notation (`^I`).

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const sys = @import("../base/sys.zig");
const fs = @import("../base/fs.zig");
const shellmod = @import("../shell/shell.zig");
const term = @import("../base/term.zig");
const vi = @import("vi.zig");
const pager = @import("pager.zig");
const frame_mod = @import("editor/frame.zig");
const keys = @import("editor/keys.zig");
const edit_mod = @import("editor/edit.zig");
const dispatch = @import("editor/dispatch.zig");
const render_mod = @import("editor/render.zig");
const suggest = @import("editor/suggest.zig");
const menu_mod = @import("editor/menu.zig");
const browse = @import("editor/history.zig");

const Shell = shellmod.Shell;

const escapeEnd = frame_mod.escapeEnd;

pub const displayWidth = frame_mod.displayWidth;
pub const Pos = frame_mod.Pos;
pub const Key = keys.Key;

pub const IsComplete = *const fn ([]const u8) bool;
pub const WriteContinuationPrompt = *const fn (*std.Io.Writer, *Shell, usize) anyerror!void;

pub const Outcome = enum { handled, accept, cancel, eof };

/// What the previous key did; consecutive kills append to one kill-ring
/// entry, Alt-Y only follows a yank, and typed characters undo as a group.
pub const Command = enum { other, insert, kill, yank, yank_arg, undo, vertical };

pub const Editor = struct {
    sh: *Shell,
    in_fd: i32,
    out_fd: i32,
    buf: std.ArrayList(u8) = .empty,
    cursor: usize = 0,
    /// Index into history while browsing; null means "editing a new line".
    hist_index: ?usize = null,
    /// The in-progress line, stashed when history browsing begins.
    stashed: std.ArrayList(u8) = .empty,
    width: usize = 80,
    height: usize = 24,
    /// The first frame row on screen when the frame is taller than the
    /// screen; kept between frames so the window only scrolls as needed.
    view_top: usize = 0,
    /// Scratch buffers reused between frames.
    body: std.Io.Writer.Allocating,
    /// What one redraw sends to the terminal, written in one call.
    out: std.Io.Writer.Allocating,
    frame: std.Io.Writer.Allocating,
    visible_scratch: std.ArrayList(u8) = .empty,
    command_frame_active: bool = false,
    command_cursor_row: usize = 0,
    command_end_row: usize = 0,
    /// How the frame on screen was drawn, for a redraw after a resize: the
    /// width, whether `body` (a window of rows) or `frame` holds the bytes,
    /// and the cursor's cell counted from the top of what was drawn.
    drawn_width: usize = 0,
    drawn_window: bool = false,
    drawn_cursor: Pos = .{},
    drawn_height: usize = 0,
    /// The command rows last drawn, kept so the next frame can be written as
    /// a difference (`diffFrames`). Only valid while `prev_valid` holds: it is
    /// cleared by any frame that was windowed, had a menu, or was the final
    /// one of a line.
    prev_frame: std.ArrayList(u8) = .empty,
    prev_valid: bool = false,
    /// The frame ends on a row of its own below its last line (that line
    /// filled its last row), so output after the frame starts right there.
    end_fresh: bool = false,
    /// The screen column Up / Down and vi j / k aim for, kept across a run
    /// of vertical moves so a short row on the way does not lose it, as vim
    /// does; `goal_at` is where the last vertical move left the cursor.
    goal_col: ?usize = null,
    goal_at: usize = 0,
    /// Set when the last line was cancelled with Ctrl-C.
    interrupted: bool = false,
    /// Set when `term.wake_fd` ended the last edit. The line is kept, and
    /// the next edit resumes it with the same cursor.
    woken: bool = false,
    /// Keys handled while more input was already waiting skip the live list
    /// (a directory scan per key); it is refreshed once the input is
    /// drained. `live_changed` is whether any of those keys edited the line.
    live_due: bool = false,
    live_changed: bool = false,

    prompt_text: []const u8 = "",
    /// The lines of a multi-line prompt before its last line. They are
    /// printed once, before editing starts, and again after Ctrl-L clears
    /// the screen.
    prompt_head: []const u8 = "",
    write_continuation: ?WriteContinuationPrompt = null,
    /// False for the final frame of a submitted line, which drops hints.
    hints: bool = true,
    /// Raw mode of the line being edited, so Ctrl-X Ctrl-E can leave it.
    raw: ?*term.RawMode = null,
    /// A byte read ahead while decoding a key.
    pending_byte: ?u8 = null,

    last: Command = .other,
    this_command: Command = .other,
    kill_ring: std.ArrayList([]u8) = .empty,
    yank_index: usize = 0,
    yank_start: usize = 0,
    yank_end: usize = 0,
    last_arg_index: usize = 0,
    last_arg_start: usize = 0,
    last_arg_end: usize = 0,
    undo_stack: std.ArrayList(Snapshot) = .empty,
    /// States an undo stepped back from, for redo. Any other edit clears it.
    redo_stack: std.ArrayList(Snapshot) = .empty,
    /// The line Ctrl-C last abandoned (never in history). It survives the
    /// next prompts until a command runs; Up on an empty line offers it
    /// first, once.
    cancelled: std.ArrayList(u8) = .empty,
    recall_used: bool = false,
    /// The buffer as it was before the current key, for undo.
    before: std.ArrayList(u8) = .empty,
    ctrl_x: bool = false,
    quoted_insert: bool = false,
    vi: vi.State = .{},
    /// The completion menu an ambiguous Tab opened, drawn below the line.
    menu: ?pager.Menu = null,
    /// The menu is the live list typing keeps up to date (zsh-autocomplete)
    /// rather than one Tab opened: keys go to the line, and Tab or Down
    /// starts a selection in it.
    menu_live: bool = false,
    /// Esc hid the live list; the next edit brings it back.
    live_hidden: bool = false,
    /// Esc put the typed word back from a menu: the edit that makes is not
    /// one that should list the candidates again.
    live_skip: bool = false,
    /// The live list showed for the word at `live_start` on the last refresh,
    /// so `confidence.classify` keeps it through a wobble in the count.
    live_shown: bool = false,
    live_start: usize = 0,
    /// The last completion hint and the line it was worked out for, so a
    /// redraw of the same line reads no directory again.
    hint_line: std.ArrayList(u8) = .empty,
    hint_text: std.ArrayList(u8) = .empty,
    hint_known: bool = false,
    /// The one prediction an edit gets: the history suggestion and the
    /// confidence tier, worked out once for `pred_line` and read by both the
    /// inline hint and the live list.
    pred_line: std.ArrayList(u8) = .empty,
    pred_known: bool = false,
    pred_hist: ?usize = null,
    /// The tier was low, so completion may not extend the line inline.
    pred_low: bool = false,
    /// Test hooks: how many times history ranking and candidate building ran.
    hist_ranks: usize = 0,
    candidate_builds: usize = 0,
    /// The glob preview for the word it was worked out for, so a redraw of
    /// the same word lists no directory again.
    glob_word: std.ArrayList(u8) = .empty,
    glob_text: std.ArrayList(u8) = .empty,
    glob_known: bool = false,
    /// The history entry whose suggestion this line was shown, and whether the
    /// line took it: what `noteAccepted` and `noteRejected` are told.
    hint_hist: ?usize = null,
    hint_taken: bool = false,
    /// Whether the suggestion last shown came from history, not completion:
    /// only then is accepting it credit for `hint_hist`.
    hint_is_hist: bool = false,
    /// `History.generation` when `pred_hist`, `hint_hist` and `hist_index`
    /// were taken; any other value means those indexes name entries that may
    /// be gone (see `syncHistory`).
    hist_gen: u64 = 0,

    pub const Snapshot = struct { text: []u8, cursor: usize };

    pub fn init(sh: *Shell, in_fd: i32, out_fd: i32) Editor {
        return .{
            .sh = sh,
            .in_fd = in_fd,
            .out_fd = out_fd,
            .body = .init(sh.gpa),
            .out = .init(sh.gpa),
            .frame = .init(sh.gpa),
        };
    }

    pub fn deinit(self: *Editor) void {
        const gpa = self.sh.gpa;
        self.buf.deinit(gpa);
        self.stashed.deinit(gpa);
        self.body.deinit();
        self.out.deinit();
        self.frame.deinit();
        self.visible_scratch.deinit(gpa);
        self.prev_frame.deinit(gpa);
        for (self.kill_ring.items) |entry| gpa.free(entry);
        self.kill_ring.deinit(gpa);
        self.clearUndo();
        self.undo_stack.deinit(gpa);
        self.redo_stack.deinit(gpa);
        self.cancelled.deinit(gpa);
        self.glob_word.deinit(gpa);
        self.glob_text.deinit(gpa);
        self.before.deinit(gpa);
        self.hint_line.deinit(gpa);
        self.pred_line.deinit(gpa);
        self.hint_text.deinit(gpa);
        self.vi.deinit(gpa);
        self.closeMenu();
    }

    pub fn resetLine(self: *Editor) void {
        self.closeMenu();
        self.live_shown = false;
        self.buf.clearRetainingCapacity();
        self.cursor = 0;
        self.hist_index = null;
        self.stashed.clearRetainingCapacity();
        self.interrupted = false;
        self.command_frame_active = false;
        self.command_cursor_row = 0;
        self.command_end_row = 0;
        self.view_top = 0;
        self.hints = true;
        self.goal_col = null;
        self.pending_byte = null;
        self.last = .other;
        self.ctrl_x = false;
        self.quoted_insert = false;
        self.clearUndo();
        self.vi.reset();
        self.hint_known = false;
        self.pred_known = false;
        self.glob_known = false;
        self.recall_used = false;
        self.hint_hist = null;
        self.hint_taken = false;
        self.live_due = false;
        self.live_changed = false;
    }

    /// Starts a fresh line, or restores the one a request interrupted.
    fn beginLine(self: *Editor) void {
        const gpa = self.sh.gpa;
        var kept: std.ArrayList(u8) = .empty;
        defer kept.deinit(gpa);
        const kept_cursor = self.cursor;
        const kept_vi = self.vi;
        const resuming = self.woken;
        self.woken = false;
        if (resuming) kept.appendSlice(gpa, self.buf.items) catch {};
        self.resetLine();
        if (resuming) {
            // The same line, cursor and vi mode the request interrupted.
            self.buf.appendSlice(gpa, kept.items) catch {};
            self.cursor = @min(kept_cursor, self.buf.items.len);
            self.vi = kept_vi;
        }
    }

    const Finished = enum { done, more, failed };

    /// Enter: draws the finished line, then either hands it back or, when
    /// `is_complete` says it is unfinished, starts a continuation line.
    fn finishLine(self: *Editor, is_complete: ?IsComplete) Finished {
        self.cursor = self.buf.items.len;
        self.hints = false;
        self.render();
        self.hints = true;
        // A line that filled the last row already moved the
        // cursor to a fresh row; another newline would leave a
        // blank line before the output.
        const below: usize = if (self.end_fresh) 0 else 1;
        if (below == 1) self.write("\r\n");
        if (is_complete) |check| {
            if (!check(self.buf.items)) {
                // The list the accepting key skipped, so the next frame is
                // the one it would have been.
                if (self.live_due) self.flushLive();
                // Each continuation line starts in vi insert mode.
                self.vi.reset();
                self.buf.append(self.sh.gpa, '\n') catch return .failed;
                self.cursor = self.buf.items.len;
                self.hist_index = null;
                self.command_cursor_row = self.command_end_row + below;
                self.command_frame_active = true;
                self.hint_hist = null;
                self.hint_taken = false;
                self.render();
                return .more;
            }
        }
        // Running a command lets the abandoned line go.
        if (self.buf.items.len > 0) self.cancelled.clearRetainingCapacity();
        self.noteSuggestionRun();
        return .done;
    }

    /// Reads a whole command, with editing when stdin is a terminal and
    /// continuing on further lines while `is_complete` says the input is
    /// unfinished. Returns null at end of input; the slice stays valid until
    /// the next call.
    pub fn readCommand(
        self: *Editor,
        prompt_text: []const u8,
        is_complete: ?IsComplete,
        write_continuation: ?WriteContinuationPrompt,
    ) ?[]const u8 {
        self.beginLine();
        self.prompt_text = prompt_text;
        self.write_continuation = write_continuation;
        // The head belongs to this prompt only; `read -e` has none.
        defer self.prompt_head = "";

        if (self.isDumbTerminal() and sys.isTty(self.in_fd)) return self.readDumb(is_complete);
        var raw = term.RawMode.enable(self.in_fd) orelse return self.readPlain(is_complete);
        self.raw = &raw;
        defer {
            self.raw = null;
            raw.disable();
        }
        self.write(term.paste_on);
        defer self.write(term.paste_off);
        term.watchResize(true);
        defer term.watchResize(false);
        term.watchChildren(self.sh.notifiesAtOnce());
        defer term.watchChildren(false);

        self.updateWidth();
        self.render();

        while (true) {
            if (term.takeResize()) {
                self.updateWidth();
                self.render();
            }
            const key = self.nextKey();
            switch (self.handleKey(key)) {
                .handled => {},
                .accept => switch (self.finishLine(is_complete)) {
                    .more => continue,
                    .done => return self.buf.items,
                    .failed => return null,
                },
                .cancel => return self.buf.items,
                .eof => return null,
            }
            // A line already waiting in the input (type-ahead, a paste) is
            // drawn once, after its last key, not once per key.
            if (!term.inputWaiting(self.in_fd)) self.render();
        }
    }

    fn nextKey(self: *Editor) Key {
        if (self.quoted_insert) {
            self.quoted_insert = false;
            const b = self.readRawByte() orelse return .eof;
            return .{ .literal = b };
        }
        return self.readKey();
    }

    fn isDumbTerminal(self: *Editor) bool {
        const value = self.sh.getEnv("TERM") orelse return false;
        return std.mem.eql(u8, value, "dumb");
    }

    /// TERM=dumb: the terminal (or Emacs, or `script`) does the line editing,
    /// so read cooked lines and print the prompts without escape sequences.
    fn readDumb(self: *Editor, is_complete: ?IsComplete) ?[]const u8 {
        self.writeStripped(self.prompt_text);
        var line_index: usize = 0;
        while (true) {
            const line_start = self.buf.items.len;
            while (true) {
                const byte = self.readRawByte() orelse {
                    if (self.buf.items.len == 0) return null;
                    self.cursor = self.buf.items.len;
                    return self.buf.items;
                };
                if (byte == '\n') break;
                self.buf.append(self.sh.gpa, byte) catch return null;
            }
            if (self.buf.items.len > line_start and self.buf.items[self.buf.items.len - 1] == '\r') {
                self.buf.items.len -= 1;
            }
            self.cursor = self.buf.items.len;
            const check = is_complete orelse return self.buf.items;
            if (check(self.buf.items)) return self.buf.items;
            self.buf.append(self.sh.gpa, '\n') catch return null;
            line_index += 1;
            if (self.write_continuation) |write_prompt| {
                var continuation: std.Io.Writer.Allocating = .init(self.sh.gpa);
                defer continuation.deinit();
                write_prompt(&continuation.writer, self.sh, line_index) catch {};
                self.writeStripped(continuation.writer.buffered());
            }
        }
    }

    fn writeStripped(self: *Editor, text: []const u8) void {
        var start: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            if (text[i] != 0x1b) {
                i += 1;
                continue;
            }
            self.write(text[start..i]);
            i = escapeEnd(text, i);
            start = i;
        }
        self.write(text[start..]);
    }

    /// Fallback for a non-terminal stdin: plain line reading, no editing.
    fn readPlain(self: *Editor, is_complete: ?IsComplete) ?[]const u8 {
        while (true) {
            const line_start = self.buf.items.len;
            while (true) {
                const byte = self.readRawByte() orelse {
                    if (self.buf.items.len == 0) return null;
                    self.cursor = self.buf.items.len;
                    return self.buf.items;
                };
                if (byte == '\n') break;
                self.buf.append(self.sh.gpa, byte) catch return null;
            }
            if (self.buf.items.len > line_start and self.buf.items[self.buf.items.len - 1] == '\r') {
                self.buf.items.len -= 1;
            }
            self.cursor = self.buf.items.len;
            const check = is_complete orelse return self.buf.items;
            if (check(self.buf.items)) return self.buf.items;
            self.buf.append(self.sh.gpa, '\n') catch return null;
        }
    }

    // --- key dispatch -------------------------------------------------------

    pub const handleKey = dispatch.handleKey;
    pub const handleInsertKey = dispatch.handleInsertKey;
    pub const runBinding = dispatch.runBinding;
    pub const runFunction = dispatch.runFunction;
    pub const runBoundCommand = dispatch.runBoundCommand;
    pub const handleControlOrByte = dispatch.handleControlOrByte;
    pub const acceptLine = dispatch.acceptLine;
    pub const flushLive = dispatch.flushLive;
    pub const typeSpace = dispatch.typeSpace;
    pub const expandAbbr = dispatch.expandAbbr;
    pub const endOfInput = dispatch.endOfInput;
    pub const cancelLine = dispatch.cancelLine;
    pub const reportJobs = dispatch.reportJobs;
    pub const clearScreen = render_mod.clearScreen;

    // --- rendering ----------------------------------------------------------

    pub const updateWidth = render_mod.updateWidth;
    pub const render = render_mod.render;
    pub const visible = render_mod.visible;
    pub const linePrompt = render_mod.linePrompt;
    const Walk = render_mod.Walk;
    pub const cellOf = render_mod.cellOf;
    const Decoration = render_mod.Decoration;
    pub const renderFrame = render_mod.renderFrame;
    pub const climbAfterResize = render_mod.climbAfterResize;
    pub const leaveFrame = render_mod.leaveFrame;

    pub fn tryWrite(writer: *std.Io.Writer, text: []const u8) void {
        writer.writeAll(text) catch {};
    }

    pub fn write(self: *Editor, text: []const u8) void {
        sys.writeStr(self.out_fd, text);
    }

    // --- reading keys -------------------------------------------------------

    const readRawByte = keys.readRawByte;
    pub const readByteTimeout = keys.readByteTimeout;
    pub const readKey = keys.readKey;
    pub const readUtf8 = keys.readUtf8;
    const decodeCsi = keys.decodeCsi;
    pub const readPaste = keys.readPaste;
    pub const insertPaste = edit_mod.insertPaste;

    // --- editing ------------------------------------------------------------

    pub const insertSlice = edit_mod.insertSlice;
    pub const setLine = edit_mod.setLine;
    pub const removeRange = edit_mod.removeRange;
    pub const replaceRange = edit_mod.replaceRange;
    pub const deleteBefore = edit_mod.deleteBefore;
    pub const deleteAtCursor = edit_mod.deleteAtCursor;
    pub const moveLeft = edit_mod.moveLeft;
    pub const moveRight = edit_mod.moveRight;
    pub const lineStartOf = edit_mod.lineStartOf;
    pub const lineEndOf = edit_mod.lineEndOf;
    pub const moveLineStart = edit_mod.moveLineStart;
    pub const moveLineEnd = edit_mod.moveLineEnd;
    pub const killLine = edit_mod.killLine;
    pub const killLineBackward = edit_mod.killLineBackward;
    pub const moveVertical = edit_mod.moveVertical;
    pub const browsingHistory = browse.browsingHistory;
    pub const verticalTarget = edit_mod.verticalTarget;
    pub const wordStartBefore = edit_mod.wordStartBefore;
    pub const wordEndAfter = edit_mod.wordEndAfter;
    pub const moveWordLeft = edit_mod.moveWordLeft;
    pub const moveWordRight = edit_mod.moveWordRight;
    pub const KillDirection = edit_mod.KillDirection;
    pub const killRange = edit_mod.killRange;
    pub const pushKill = edit_mod.pushKill;
    pub const lastKill = edit_mod.lastKill;
    pub const killWordBackwardUnix = edit_mod.killWordBackwardUnix;
    pub const killWordForward = edit_mod.killWordForward;
    pub const killWordBackward = edit_mod.killWordBackward;
    pub const yank = edit_mod.yank;
    pub const yankPop = edit_mod.yankPop;
    pub const yankLastArg = edit_mod.yankLastArg;
    const Case = edit_mod.Case;
    pub const changeWordCase = edit_mod.changeWordCase;
    pub const transpose = edit_mod.transpose;

    // --- undo ---------------------------------------------------------------

    const clearUndo = edit_mod.clearUndo;
    pub const clearRedo = edit_mod.clearRedo;
    pub const recordUndo = edit_mod.recordUndo;
    pub const undo = edit_mod.undo;
    pub const redo = edit_mod.redo;
    pub const pushSnapshot = edit_mod.pushSnapshot;

    // --- cancelled line -----------------------------------------------------

    pub const recallCancelled = browse.recallCancelled;

    // --- external editor ----------------------------------------------------

    /// Ctrl-X Ctrl-E: edit the line in $VISUAL, $EDITOR or vi, then run the
    /// result, as bash's edit-and-execute-command does.
    pub fn editInEditor(self: *Editor) Outcome {
        const runner = self.sh.trap_runner orelse return .handled;
        const gpa = self.sh.gpa;
        var arena_state = std.heap.ArenaAllocator.init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const tmpdir = self.sh.getEnv("TMPDIR") orelse "/tmp";
        var path: [:0]const u8 = undefined;
        var fd: i32 = -1;
        var attempt: usize = 0;
        while (attempt < 16) : (attempt += 1) {
            path = std.fmt.allocPrintSentinel(arena, "{s}/wsh-edit-{d}-{d}.sh", .{ tmpdir, sys.getpid(), attempt }, 0) catch return .handled;
            const rc = linux.openat(linux.AT.FDCWD, path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true }, 0o600);
            if (linux.errno(rc) == .SUCCESS) {
                fd = @intCast(rc);
                break;
            }
        }
        if (fd < 0) {
            self.leaveFrame();
            self.write("wsh: cannot create a temporary file for the editor\r\n");
            return .handled;
        }
        const wrote = sys.writeAll(fd, self.buf.items) == .ok and sys.writeAll(fd, "\n") == .ok;
        _ = linux.close(fd);
        defer _ = fs.removeFile(path);
        if (!wrote) return .handled;

        const editor_command = self.sh.getEnv("VISUAL") orelse self.sh.getEnv("EDITOR") orelse "vi";
        const source = std.fmt.allocPrint(arena, "{s} '{s}'", .{ editor_command, path }) catch return .handled;

        self.leaveFrame();
        self.write(term.paste_off);
        if (self.raw) |raw| raw.disable();
        const saved_status = self.sh.last_status;
        const status = runner(self.sh, source, 1);
        self.sh.last_status = saved_status;
        if (self.raw) |raw| {
            if (term.RawMode.enable(self.in_fd)) |again| raw.* = again;
        }
        self.write(term.paste_on);
        if (status != 0) return .handled;

        const contents = (fs.readFileAlloc(arena, path, 1 << 20) catch null) orelse return .handled;
        self.setLine(std.mem.trimEnd(u8, contents, "\n"));
        if (self.buf.items.len == 0) return .handled;
        return .accept;
    }

    // --- history ------------------------------------------------------------

    pub const historyPrev = browse.historyPrev;
    pub const historyNext = browse.historyNext;
    pub const showHistoryEntry = browse.showHistoryEntry;

    // --- autosuggestion -----------------------------------------------------

    pub const currentSuggestion = suggest.currentSuggestion;
    pub const syncHistory = suggest.syncHistory;
    pub const prediction = suggest.prediction;
    pub const completionHint = suggest.completionHint;
    pub const globPreview = suggest.globPreview;
    pub const acceptSuggestionOrMoveRight = suggest.acceptSuggestionOrMoveRight;
    pub const acceptSuggestion = suggest.acceptSuggestion;
    pub const noteSuggestionRun = suggest.noteSuggestionRun;
    pub const currentCachedCorrection = suggest.currentCachedCorrection;

    // --- completion ---------------------------------------------------------

    pub const handleTab = menu_mod.handleTab;
    pub const closeMenu = menu_mod.closeMenu;
    pub const live_items = menu_mod.live_items;
    pub const refreshLive = menu_mod.refreshLive;
    pub const keepHint = suggest.keepHint;
    pub const wantsLive = menu_mod.wantsLive;
    pub const decorateMenu = menu_mod.decorateMenu;
    pub const handleLiveKey = menu_mod.handleLiveKey;
    pub const menuRowsWanted = menu_mod.menuRowsWanted;
    pub const writeMenuRows = menu_mod.writeMenuRows;
    pub const handleMenuKey = menu_mod.handleMenuKey;
    pub const cancelMenu = menu_mod.cancelMenu;
    pub const dismissMenu = menu_mod.dismissMenu;

    // --- incremental reverse search ----------------------------------------

    pub const reverseSearch = browse.reverseSearch;
    pub const takeMatch = browse.takeMatch;
};

test {
    _ = @import("editor/frame.zig");
    _ = @import("editor/keys.zig");
    _ = @import("editor/edit.zig");
    _ = @import("editor/dispatch.zig");
    _ = @import("editor/render.zig");
    _ = @import("editor/suggest.zig");
    _ = @import("editor/menu.zig");
    _ = @import("editor/history.zig");
}

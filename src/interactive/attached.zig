//! The prompt of an attached session: the line editor on the session's
//! terminal, for `runtime/sessions/host.zig`.

const std = @import("std");
const sys = @import("../base/sys.zig");
const term = @import("../base/term.zig");
const Shell = @import("../shell/shell.zig").Shell;
const exec = @import("../exec/exec.zig");
const session_host = @import("../runtime/sessions/host.zig");
const Editor = @import("editor.zig").Editor;
const prompt = @import("prompt.zig");

/// A session host has one terminal at a time.
var editor: Editor = undefined;

pub fn install() void {
    session_host.prompt = .{ .open = open, .read = read, .close = close };
}

fn open(sh: *Shell, tty: i32) void {
    editor = Editor.init(sh, tty, tty);
}

fn close() void {
    editor.deinit();
}

fn read(sh: *Shell, name: []const u8) session_host.Prompt.Input {
    var text: std.Io.Writer.Allocating = .init(sh.gpa);
    defer text.deinit();
    text.writer.print("[{s}] ", .{name}) catch {};
    prompt.write(&text.writer, sh) catch {};
    const full = text.writer.buffered();
    const last_line = if (std.mem.lastIndexOfScalar(u8, full, '\n')) |newline| newline + 1 else 0;
    // A resumed line is still on screen under the earlier prompt lines.
    if (!editor.woken) sys.writeStr(2, full[0..last_line]);
    const line = editor.readCommand(full[last_line..], exec.isComplete, prompt.writeContinuation) orelse
        return if (editor.woken or term.wakePending()) .woken else .end;
    sh.interrupted = false;
    if (editor.interrupted or line.len == 0) return .nothing;
    return .{ .command = line };
}

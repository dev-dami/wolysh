//! The interactive loop: prompt, read a line, run it, record it.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const sys = @import("../base/sys.zig");
const shellmod = @import("../shell/shell.zig");
const exec = @import("../exec/exec.zig");
const strict = @import("../shell/strict.zig");
const proc = @import("../base/proc.zig");
const editor_mod = @import("editor.zig");
const prompt = @import("prompt.zig");
const session = @import("session.zig");
const history = @import("../shell/history.zig");
const universal = @import("../shell/universal.zig");
const histexpand = @import("../shell/histexpand.zig");
const recover = @import("recover.zig");
const config = @import("config.zig");

const Shell = shellmod.Shell;

const setupPaths = config.setupPaths;
const loadUserSettings = config.loadUserSettings;

pub fn runRepl(sh: *Shell, gpa: std.mem.Allocator, no_config: bool) u8 {
    proc.shellSignals(&sh.interrupted);
    // The editor and job control keep private copies of the terminal, so
    // `exec <file` or `exec 2>log` redirect commands without blinding the
    // prompt. They sit at 255 and up, out of the way of script descriptors.
    const term_in = sys.duplicateAbove(0, 255) orelse 0;
    const term_out = sys.duplicateAbove(2, 255) orelse 2;
    takeControllingTerminal(sh, term_in);

    loadSettings(sh, gpa, no_config) catch return 1;

    var editor_state = editor_mod.Editor.init(sh, term_in, term_out);
    defer editor_state.deinit();

    var prompt_allocating: std.Io.Writer.Allocating = .init(gpa);
    defer prompt_allocating.deinit();

    if (sh.login) sys.writeStr(1, "wolysh — type `help` in your shell for the language overview\n");

    session.begin(sh);
    defer session.end(sh);
    var history_error_reported = false;

    while (!sh.should_exit) {
        sh.resetLineArena();
        sh.reapJobs();
        sh.notifyFinishedJobs(2);
        if (proc.hangupPending()) return hangUp(sh);

        sh.interrupted = false;
        session.beforePrompt(sh);
        sh.interrupted = false;

        editor_state.prompt_head = drawPromptHead(sh, &prompt_allocating);
        const last_line = editor_state.prompt_head.len;
        const source = editor_state.readCommand(
            prompt_allocating.writer.buffered()[last_line..],
            exec.isComplete,
            prompt.writeContinuation,
        ) orelse {
            if (proc.hangupPending()) return hangUp(sh);
            sys.writeStr(1, "\n");
            if (strict.confirmExit(sh)) break;
            continue;
        };
        if (proc.hangupPending()) return hangUp(sh);
        // A SIGINT sent while the line was being typed must not cancel it.
        sh.interrupted = false;
        // A cancelled or empty line is not a repeated `exit`: disarm the warning.
        if (editor_state.interrupted or source.len == 0) {
            sh.exit_warned = false;
            continue;
        }

        runEntered(sh, source, &history_error_reported);
    }

    return strict.finish(sh, sh.exit_code);
}

/// Paths, built-in aliases, the user's configuration and the history.
fn loadSettings(sh: *Shell, gpa: std.mem.Allocator, no_config: bool) !void {
    setupPaths(sh, gpa) catch {};
    try sh.setAlias("la", "ls -A");
    try sh.setAlias("lh", "ls -lh");
    if (!no_config) {
        // Before the configuration, so that it can override them.
        universal.sync(sh);
        loadUserSettings(sh);
    }
    loadHistory(sh);
}

/// Prints the earlier lines of a multi-line prompt and leaves the last one
/// in `buf`, from where the editor draws it. Returns the printed head.
fn drawPromptHead(sh: *Shell, buf: *std.Io.Writer.Allocating) []const u8 {
    buf.writer.end = 0;
    prompt.write(&buf.writer, sh) catch {};
    buf.writer.writeAll(session.promptEnd()) catch {};
    // The editor redraws only the prompt's last line, so earlier lines of
    // a multi-line prompt are printed once, up front (and again by Ctrl-L).
    const full_prompt = buf.writer.buffered();
    const last_line = if (std.mem.lastIndexOfScalar(u8, full_prompt, '\n')) |newline| newline + 1 else 0;
    sys.writeStr(2, full_prompt[0..last_line]);
    return full_prompt[0..last_line];
}

/// Runs one entered line: history expansion, the history entry, the command,
/// and what follows it before the next prompt.
fn runEntered(sh: *Shell, source: []const u8, history_error_reported: *bool) void {
    const line = histexpand.apply(sh, source) orelse return;
    const entry = recordHistory(sh, line, history_error_reported);
    prompt.command_number += 1;
    session.beforeCommand(sh, line);
    const warned = sh.exit_warned;
    sh.entered_entry = entry orelse "";
    const started = monotonicMillis();
    var status = exec.runSource(sh, line);
    sh.entered_entry = "";
    // Only an immediately repeated `exit` gets past the stopped-jobs warning.
    if (warned) sh.exit_warned = false;
    if (sh.interrupted) {
        status = 130;
        sh.last_status = status;
        // Keep the echoed ^C on its own line, as bash does.
        sys.writeStr(2, "\n");
    }
    if (entry) |stored| finishHistory(sh, stored, status, monotonicMillis() -| started, history_error_reported);
    session.afterCommand(status);
    // Before the next prompt: what to try after a failure, on stderr.
    recover.report(sh, 2, line, status);
    // `let prompt = ...` or `let autosuggest = false` should take effect
    // on the very next prompt.
    sh.applyConfig();
}

/// SIGHUP: entries already reached the history file as they were entered, so
/// the jobs get the hangup, the EXIT trap runs and the shell exits.
fn hangUp(sh: *Shell) u8 {
    session.hangUpJobs(sh);
    strict.runExitTrap(sh);
    return 129;
}

/// Adds an entered line to the history under `HISTCONTROL` and appends it to
/// the history file at once. A file that cannot be written is reported once.
fn recordHistory(sh: *Shell, source: []const u8, reported: *bool) ?[]const u8 {
    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const control_text = prompt.textVar(sh, arena_state.allocator(), "HISTCONTROL") catch null;
    const entered = (sh.hist.recordEntered(sh.gpa, source, history.Control.parse(control_text), sh.cwd) catch return null) orelse return null;
    const entry = entered.entry;
    if (sh.history_path.len == 0 or !entered.fresh) return entry;
    sh.hist.appendToFile(sh.gpa, sh.history_path, entry) catch {
        if (reported.*) return entry;
        reported.* = true;
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "wsh: history: cannot write {s}\n", .{sh.history_path}) catch return entry;
        sys.writeStr(2, msg);
    };
    return entry;
}

/// Records how an entered line ended, for suggestion ranking, and appends its
/// status line to the history file.
fn finishHistory(sh: *Shell, entry: []const u8, status: u8, millis: u64, reported: *bool) void {
    sh.hist.finishEntered(sh.gpa, sh.history_path, entry, status, millis) catch {
        if (reported.*) return;
        reported.* = true;
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "wsh: history: cannot write {s}\n", .{sh.history_path}) catch return;
        sys.writeStr(2, msg);
    };
}

fn monotonicMillis() u64 {
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.MONOTONIC, &ts)) != .SUCCESS) return 0;
    return @as(u64, @intCast(ts.sec)) * 1000 + @as(u64, @intCast(ts.nsec)) / std.time.ns_per_ms;
}

/// Puts the shell in its own process group and claims the terminal, which is
/// what makes job control possible.
fn takeControllingTerminal(sh: *Shell, tty_fd: i32) void {
    if (!sys.isTty(tty_fd)) return;

    const my_pgid = sys.getpgid(0) orelse return;
    if (my_pgid != sys.getpid()) {
        sys.setpgid(0, 0);
    }
    sh.shell_pgid = sys.getpgid(0) orelse sh.pid;

    proc.waitForForeground(tty_fd, sh.shell_pgid);

    sh.tty_fd = tty_fd;
    sh.job_control = true;
    sh.options.monitor = true;
}

fn loadHistory(sh: *Shell) void {
    if (sh.history_path.len == 0) return;
    sh.hist.limit = sh.config.history_limit;
    sh.hist.load(sh.gpa, sh.history_path) catch {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "wsh: history: cannot load {s}\n", .{sh.history_path}) catch return;
        sys.writeStr(2, msg);
    };
    // Suggestion feedback is a nicety: a sidecar that cannot be read is none.
    sh.hist.loadFeedback(sh.gpa, sh.feedback_path) catch {};
}

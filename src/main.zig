//! wolysh (`wsh`) — a modern Unix shell with a sane scripting language.

const std = @import("std");
const linux = @import("base/os.zig").linux;
const build_options = @import("build_options");
const sys = @import("base/sys.zig");
const shellmod = @import("shell/shell.zig");
const exec = @import("exec/exec.zig");
const expand = @import("shell/expand.zig");
const strict = @import("shell/strict.zig");
const set_builtin = @import("builtins/set.zig");
const fs = @import("base/fs.zig");
const builtins = @import("exec/builtin.zig");
const builtin_table = @import("builtins/builtins.zig");
const proc = @import("base/proc.zig");
const editor_mod = @import("interactive/editor.zig");
const prompt = @import("interactive/prompt.zig");
const attached = @import("interactive/attached.zig");
const completion = @import("interactive/complete.zig");
const session = @import("interactive/session.zig");
const history = @import("shell/history.zig");
const login = @import("exec/login.zig");
const universal = @import("shell/universal.zig");
const stdin_script = @import("exec/stdin_script.zig");
const histexpand = @import("shell/histexpand.zig");
const recover = @import("interactive/recover.zig");
const agent = @import("builtins/agent.zig");
const update = @import("app/update.zig");
const config_cmd = @import("app/config_cmd.zig");
const settings = @import("shell/settings.zig");

const Shell = shellmod.Shell;

const version_text = "wolysh " ++ build_options.version ++ "\n";

const help_text =
    \\wsh — wolysh, a modern Unix shell
    \\
    \\usage: wsh [options] [script [arguments...]]
    \\       wsh [options] -c command [name [arguments...]]
    \\       wsh [options] -s [arguments...]
    \\       wsh run -d [--name NAME] [--tty] -- command...
    \\       wsh run status|wait|logs|kill|rm ...
    \\       wsh session new|ls|exec|attach|kill ...
    \\       wsh update [--check] [--force]
    \\       wsh config [list|get|set|unset|path|edit]
    \\
    \\options:
    \\  -c               run the first argument as a command; the next one is $0
    \\  -s               read commands from standard input; arguments are positional
    \\  -i               force interactive mode
    \\  -l, --login      run as a login shell
    \\  -n, --check      check syntax without executing commands
    \\  -e -u -x -f -C -a  set errexit, nounset, xtrace, noglob, noclobber, allexport
    \\  -o NAME, +o NAME   set or clear a shell option (errexit, pipefail, ...)
    \\      --norc, --no-config  skip the configuration file
    \\      --rcfile FILE  read FILE instead of the configuration file
    \\      --noprofile    skip login initialisation
    \\  -h, --help       show this help
    \\  -v, --version    show the version
    \\      --daemon     serve sessions (`wsh session` starts it when needed)
    \\
    \\`wsh run` keeps background commands and their output after the caller
    \\exits; `wsh session` keeps named shells. `wsh run --help` and
    \\`wsh session --help` list the subcommands. Run a script named `run`
    \\or `session` as `wsh ./run`.
    \\
    \\`wsh config` manages the interactive settings. A script named `config`
    \\in the current directory is run as one by `wsh config ARG...`; a bare
    \\`wsh config` and a word the command takes (`list`, `get`, `set`,
    \\`unset`, `path`, `edit`, `help`, `-h`, `--help`) always reach the
    \\command, and `wsh ./config` always runs the script.
    \\
    \\Short options combine (`-lc`, `-ec`), `+` clears a flag, and `--` or `-`
    \\ends the options.
    \\
    \\language:
    \\  let name = "value"            bind a variable
    \\  env PATH += "/opt/bin"        modify the environment
    \\  if count > 10 { ... } else { ... }
    \\  for f in src/*.rs { ... }
    \\  while n < 10 { let n = n + 1 }
    \\  fn build(mode = "debug") { cargo build --profile $mode }
    \\  (cd /tmp; pwd)               run an isolated subshell
    \\  command 2>&1 | grep error    merge stderr into stdout
    \\  command <<EOF               read a here-document
    \\
;

pub fn main(init: std.process.Init.Minimal) u8 {
    builtin_table.install();
    expand.render_prompt = prompt.render;
    attached.install();
    completion.install();
    const gpa = std.heap.smp_allocator;
    proc.recordEntryDispositions();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = init.args.toSlice(arena) catch {
        sys.writeStr(2, "wsh: cannot read arguments\n");
        return 1;
    };

    // `wsh run ...` and `wsh session ...` skip shell start-up entirely, so an
    // agent polling a run pays only for the files it reads.
    if (argv.len >= 2 and (agent.isCommand(argv[1]) or eql(argv[1], "--daemon"))) {
        return agent.main(gpa, argv[1..], init.environ.block.slice.ptr);
    }
    if (argv.len >= 2 and eql(argv[1], "update")) {
        return update.main(gpa, argv[2..], init.environ.block.slice.ptr);
    }
    if (argv.len >= 2 and eql(argv[1], "config") and isConfigCommand(argv)) {
        return config_cmd.main(gpa, argv[2..], init.environ.block.slice.ptr);
    }

    var options = Options{};
    const parsed = parseArgs(argv, &options) orelse {
        sys.writeStr(2, help_text);
        return 2;
    };
    if (parsed.stop) {
        if (parsed.show_help) sys.writeStr(1, help_text);
        if (parsed.show_version) sys.writeStr(1, version_text);
        return 0;
    }

    var sh = Shell.init(gpa, init) catch {
        sys.writeStr(2, "wsh: cannot initialise the shell\n");
        return 1;
    };
    defer sh.deinit();
    exec.install(&sh);

    const argv0: []const u8 = if (argv.len > 0) argv[0] else "wsh";
    // `login` and `sshd` start a login shell with a `-` in front of its name.
    sh.login = options.login or (argv0.len > 0 and argv0[0] == '-');
    sh.options = options.shell;
    sh.script_name = argv0;
    sh.positional = parsed.rest;
    bumpShellLevel(&sh) catch {
        sys.writeStr(2, "wsh: cannot initialise the shell\n");
        return 1;
    };

    importExportedFunctions(&sh, gpa);

    // bash's rule: interactive when commands come from a terminal and errors
    // go to one, or when `-i` asks for it. Standard output may be a pipe.
    const reads_input = options.command == null and options.script == null;
    sh.interactive = options.interactive or (reads_input and sys.isTty(0) and sys.isTty(2));
    // As in Bash, line editing, history and aliases are interactive
    // features; a script turns aliases on with `shopt -s expand_aliases`.
    if (!sh.interactive) {
        sh.options.emacs = false;
        sh.options.history = false;
        sh.options.histexpand = false;
        sh.options.expand_aliases = false;
        // wsh's `which` describes builtins and aliases for people; a script
        // gets the `which` program, as under Bash.
        _ = builtins.setEnabled("which", false);
    }

    if (!options.check) {
        if (sh.login) {
            if (sh.interactive) proc.shellSignals(&sh.interrupted);
            login.initialise(&sh, options.no_profile);
            if (sh.should_exit) return strict.finish(&sh, sh.exit_code);
        }
        if (options.rcfile) |path| {
            if (!useRcFile(&sh, gpa, path)) return 1;
        }
    }

    if (options.command) |command| {
        if (options.name) |name| sh.script_name = name;
        sh.command_string = true;
        if (options.check) return exec.checkSource(&sh, command);
        if (sh.interactive) loadInteractiveConfig(&sh, gpa, options.no_config);
        // As Bash does, `-i -c` execs its last command too.
        sh.exec_last = true;
        const status = exec.runSource(&sh, command);
        sh.notifyAtEnd(command);
        return strict.finish(&sh, status);
    }

    if (options.script) |script| {
        sh.script_name = script;
        sh.script_file = script;
        sh.source_file = script;
        // A script file is parsed as a whole: a syntax error anywhere means
        // none of it runs.
        if (scriptProblem(gpa, script)) |problem| {
            var buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "wsh: {s}: {s}\n", .{ script, problem.text }) catch return problem.status;
            sys.writeStr(2, msg);
            return problem.status;
        }
        const data = readWholeFile(gpa, script) orelse {
            var buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "wsh: {s}: cannot read script\n", .{script}) catch return 1;
            sys.writeStr(2, msg);
            return 1;
        };
        defer gpa.free(data);
        // Bash's test: a NUL before the first newline of the first 80 bytes
        // means a program, not a script.
        const head = data[0..@min(data.len, 80)];
        const first_line = head[0 .. std.mem.indexOfScalar(u8, head, '\n') orelse head.len];
        if (std.mem.indexOfScalar(u8, first_line, 0) != null) {
            var buf: [512]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "wsh: {s}: cannot execute binary file\n", .{script}) catch return 126;
            sys.writeStr(2, msg);
            return 126;
        }
        if (options.check) return exec.checkSource(&sh, data);
        if (sh.interactive) loadInteractiveConfig(&sh, gpa, options.no_config);
        const status = exec.runSource(&sh, data);
        sh.notifyAtEnd(data);
        return strict.finish(&sh, status);
    }

    if (options.check) {
        const data = readAllStdin(gpa) orelse return 1;
        defer gpa.free(data);
        return exec.checkSource(&sh, data);
    }
    if (!sh.interactive) return strict.finish(&sh, stdin_script.run(&sh));

    return runRepl(&sh, gpa, options.no_config);
}

const Options = struct {
    command: ?[]const u8 = null,
    script: ?[]const u8 = null,
    /// `$0` given after a `-c` command.
    name: ?[]const u8 = null,
    command_mode: bool = false,
    read_stdin: bool = false,
    interactive: bool = false,
    login: bool = false,
    no_config: bool = false,
    no_profile: bool = false,
    rcfile: ?[]const u8 = null,
    check: bool = false,
    shell: shellmod.Options = .{},
};

const ParsedArgs = struct {
    rest: []const []const u8 = &.{},
    show_help: bool = false,
    show_version: bool = false,
    stop: bool = false,
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

/// Whether `wsh config ...` is the subcommand rather than a script named
/// `config`. Bash runs any script file given by name, so `wsh config arg1`
/// runs `./config` with `arg1` when that file is there; a word `config`
/// accepts always means the subcommand. A bare `wsh config` is always the
/// subcommand (no stat), since the user's rc file is itself named `config`
/// in `~/.config/wsh`. One `statx`, and no memory: `config` is a literal, so
/// it is already null-terminated.
fn isConfigCommand(argv: []const [:0]const u8) bool {
    if (argv.len <= 2) return true;
    if (config_cmd.isSubcommand(argv[2])) return true;
    return fs.kind("config") != .file;
}

/// Options are read up to the first operand, `--` or `-`, as bash does. With
/// `-c` the first operand is the command and the next one `$0`; with `-s` all
/// operands are positional; otherwise the first operand is a script file.
fn parseArgs(argv: []const [:0]const u8, options: *Options) ?ParsedArgs {
    var rest: std.ArrayList([]const u8) = .empty;
    var i: usize = 1;
    var result = ParsedArgs{};

    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (eql(arg, "--") or eql(arg, "-")) {
            i += 1;
            break;
        }
        if (std.mem.startsWith(u8, arg, "--")) {
            if (eql(arg, "--check")) {
                options.check = true;
            } else if (eql(arg, "--login")) {
                options.login = true;
            } else if (eql(arg, "--no-config") or eql(arg, "--norc")) {
                options.no_config = true;
            } else if (eql(arg, "--noprofile")) {
                options.no_profile = true;
            } else if (eql(arg, "--rcfile")) {
                i += 1;
                if (i >= argv.len) return missingArgument(arg);
                options.rcfile = argv[i];
            } else if (eql(arg, "--help")) {
                result.show_help = true;
                result.stop = true;
                return result;
            } else if (eql(arg, "--version")) {
                result.show_version = true;
                result.stop = true;
                return result;
            } else {
                return unknownOption(arg);
            }
            continue;
        }
        // `-h` and `-v` only stand alone; `-v` is the version, not bash's verbose.
        if (eql(arg, "-h")) {
            result.show_help = true;
            result.stop = true;
            return result;
        }
        if (eql(arg, "-v")) {
            result.show_version = true;
            result.stop = true;
            return result;
        }
        if (arg.len < 2 or (arg[0] != '-' and arg[0] != '+')) break;

        const on = arg[0] == '-';
        for (arg[1..]) |letter| {
            if (letter == 'o') {
                i += 1;
                if (i >= argv.len) return missingArgument(if (on) "-o" else "+o");
                if (!setNamedOption(&options.shell, argv[i], on)) {
                    var buf: [256]u8 = undefined;
                    const msg = std.fmt.bufPrint(&buf, "wsh: {s}: invalid option name\n", .{argv[i]}) catch return null;
                    sys.writeStr(2, msg);
                    return null;
                }
            } else if (!setFlag(options, letter, on)) {
                return unknownOption(arg);
            }
        }
    }

    const operands = argv[i..];
    var params = operands;
    if (options.command_mode) {
        if (operands.len == 0) return missingArgument("-c");
        options.command = operands[0];
        params = operands[1..];
        if (params.len > 0) {
            options.name = params[0];
            params = params[1..];
        }
    } else if (!options.read_stdin and operands.len > 0) {
        options.script = operands[0];
        params = operands[1..];
    }

    for (params) |param| rest.append(gpaOf(argv), param) catch return null;
    result.rest = rest.toOwnedSlice(gpaOf(argv)) catch return null;
    return result;
}

/// One letter of a short-option group; `on` is false for the `+` form. The
/// shell options are the ones `set` takes.
fn setFlag(options: *Options, letter: u8, on: bool) bool {
    if (set_builtin.setByLetter(&options.shell, letter, on)) return true;
    // The invocation-only options have no `+` form.
    if (!on) return false;
    switch (letter) {
        'c' => options.command_mode = true,
        's' => options.read_stdin = true,
        'i' => options.interactive = true,
        'l' => options.login = true,
        'n' => options.check = true,
        else => return false,
    }
    return true;
}

/// `-o NAME`: the names `set -o` takes.
fn setNamedOption(shell: *shellmod.Options, name: []const u8, on: bool) bool {
    return set_builtin.setByName(shell, name, on);
}

fn unknownOption(arg: []const u8) ?ParsedArgs {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "wsh: unknown option: {s}\n", .{arg}) catch return null;
    sys.writeStr(2, msg);
    return null;
}

fn missingArgument(option: []const u8) ?ParsedArgs {
    var buf: [256]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, "wsh: {s}: option requires an argument\n", .{option}) catch return null;
    sys.writeStr(2, msg);
    return null;
}

/// `parseArgs` needs an allocator only for the positional list; the process
/// arena is not available here, so the arguments are copied into a small
/// leak-free page-backed list that lives as long as the process.
fn gpaOf(argv: []const [:0]const u8) std.mem.Allocator {
    _ = argv;
    return std.heap.smp_allocator;
}

/// Increments and exports `SHLVL`; a missing or malformed value counts as 0.
fn bumpShellLevel(sh: *Shell) !void {
    const current = std.mem.trim(u8, sh.getEnv("SHLVL") orelse "", " \t");
    var level = (std.fmt.parseInt(i64, current, 10) catch 0) +| 1;
    if (level < 0) level = 0;
    if (level >= 1000) {
        var warn: [96]u8 = undefined;
        sys.writeStr(2, std.fmt.bufPrint(&warn, "wsh: warning: shell level ({d}) too high, resetting to 1\n", .{level}) catch "");
        level = 1;
    }
    var buf: [24]u8 = undefined;
    try sh.setEnv("SHLVL", try std.fmt.bufPrint(&buf, "{d}", .{level}));
}

/// `--rcfile FILE` replaces the configuration file of an interactive shell.
fn useRcFile(sh: *Shell, gpa: std.mem.Allocator, path: []const u8) bool {
    if (!sh.interactive) return true;
    const z = gpa.dupeZ(u8, path) catch return false;
    defer gpa.free(z);
    if (!sys.canAccess(z, 4)) {
        var buf: [512]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "wsh: {s}: cannot read the configuration file\n", .{path}) catch "wsh: cannot read the configuration file\n";
        sys.writeStr(2, msg);
    }
    sh.config_path = gpa.dupe(u8, path) catch return false;
    return true;
}

/// `-i` with a command or a script: read the configuration as an interactive
/// shell would, then run.
fn loadInteractiveConfig(sh: *Shell, gpa: std.mem.Allocator, no_config: bool) void {
    setupPaths(sh, gpa) catch {};
    if (!no_config) {
        // Before the configuration, so that it can override them.
        universal.sync(sh);
        loadUserSettings(sh);
    }
}

const ScriptProblem = struct { text: []const u8, status: u8 };

/// Why a script file cannot be run, worded and numbered as Bash does it.
fn scriptProblem(gpa: std.mem.Allocator, path: []const u8) ?ScriptProblem {
    const z = gpa.dupeZ(u8, path) catch return null;
    defer gpa.free(z);
    var st: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, z.ptr, 0, .{ .TYPE = true }, &st);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        // A directory on the way that cannot be searched is not a missing file.
        .ACCES => return .{ .text = "Permission denied", .status = 126 },
        else => return .{ .text = "No such file or directory", .status = 127 },
    }
    if (st.mode & linux.S.IFMT == linux.S.IFDIR) return .{ .text = "Is a directory", .status = 126 };
    if (linux.errno(linux.access(z.ptr, linux.R_OK)) != .SUCCESS) return .{ .text = "Permission denied", .status = 126 };
    return null;
}

fn readWholeFile(gpa: std.mem.Allocator, path: []const u8) ?[]u8 {
    const z = gpa.dupeZ(u8, path) catch return null;
    defer gpa.free(z);
    return fs.readFileAlloc(gpa, z, 32 << 20) catch null orelse null;
}

fn readAllStdin(gpa: std.mem.Allocator) ?[]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = sys.readSome(0, &buf) orelse break;
        if (n == 0) break;
        out.appendSlice(gpa, buf[0..n]) catch return null;
    }
    return out.toOwnedSlice(gpa) catch null;
}

// --- interactive shell ------------------------------------------------------

fn runRepl(sh: *Shell, gpa: std.mem.Allocator, no_config: bool) u8 {
    proc.shellSignals(&sh.interrupted);
    // The editor and job control keep private copies of the terminal, so
    // `exec <file` or `exec 2>log` redirect commands without blinding the
    // prompt. They sit at 255 and up, out of the way of script descriptors.
    const term_in = sys.duplicateAbove(0, 255) orelse 0;
    const term_out = sys.duplicateAbove(2, 255) orelse 2;
    takeControllingTerminal(sh, term_in);

    setupPaths(sh, gpa) catch {};
    sh.setAlias("la", "ls -A") catch return 1;
    sh.setAlias("lh", "ls -lh") catch return 1;
    if (!no_config) {
        // Before the configuration, so that it can override them.
        universal.sync(sh);
        loadUserSettings(sh);
    }
    loadHistory(sh);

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

        prompt_allocating.writer.end = 0;
        prompt.write(&prompt_allocating.writer, sh) catch {};
        prompt_allocating.writer.writeAll(session.promptEnd()) catch {};
        // The editor redraws only the prompt's last line, so earlier lines of
        // a multi-line prompt are printed once, up front (and again by Ctrl-L).
        const full_prompt = prompt_allocating.writer.buffered();
        const last_line = if (std.mem.lastIndexOfScalar(u8, full_prompt, '\n')) |newline| newline + 1 else 0;
        sys.writeStr(2, full_prompt[0..last_line]);
        editor_state.prompt_head = full_prompt[0..last_line];
        const source = editor_state.readCommand(
            full_prompt[last_line..],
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

        const line = histexpand.apply(sh, source) orelse continue;
        const entry = recordHistory(sh, line, &history_error_reported);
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
        if (entry) |stored| finishHistory(sh, stored, status, monotonicMillis() -| started, &history_error_reported);
        session.afterCommand(status);
        // Before the next prompt: what to try after a failure, on stderr.
        recover.report(sh, 2, line, status);
        // `let prompt = ...` or `let autosuggest = false` should take effect
        // on the very next prompt.
        sh.applyConfig();
    }

    return strict.finish(sh, sh.exit_code);
}

/// Turns inherited `BASH_FUNC_name%%` entries (from `export -f`) back into
/// functions, still marked as exported. The entries leave the environment.
fn importExportedFunctions(sh: *Shell, gpa: std.mem.Allocator) void {
    const prefix = "BASH_FUNC_";
    const suffix = "%%";
    var keys: std.ArrayList([]const u8) = .empty;
    defer {
        for (keys.items) |key| gpa.free(key);
        keys.deinit(gpa);
    }
    var it = sh.env.keyIterator();
    while (it.next()) |key| {
        if (!std.mem.startsWith(u8, key.*, prefix) or !std.mem.endsWith(u8, key.*, suffix)) continue;
        const copy = gpa.dupe(u8, key.*) catch return;
        keys.append(gpa, copy) catch {
            gpa.free(copy);
            return;
        };
    }
    for (keys.items) |key| {
        const name = key[prefix.len .. key.len - suffix.len];
        const definition = gpa.dupe(u8, sh.getEnv(key) orelse "") catch return;
        defer gpa.free(definition);
        _ = sh.unsetEnv(key);
        if (name.len == 0 or !std.mem.startsWith(u8, definition, "()")) continue;
        if (exec.importFunction(sh, name, definition)) sh.exportFunc(name) catch {};
    }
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

    while (true) {
        const foreground = sys.tcgetpgrp(tty_fd) orelse break;
        if (foreground == sh.shell_pgid) break;
        proc.signalGroup(sh.shell_pgid, .TTOU);
    }

    sh.tty_fd = tty_fd;
    sh.job_control = true;
    sh.options.monitor = true;
}

fn setupPaths(sh: *Shell, gpa: std.mem.Allocator) !void {
    // From the incoming environment, before the universal store or the config
    // can export XDG_CONFIG_HOME or HOME: `wsh config` resolves it the same way.
    if (settingsPath(sh)) |p| {
        if (sh.settings_path.len != 0) sh.gpa.free(sh.settings_path);
        sh.settings_path = p;
    }
    const home = sh.getEnv("HOME") orelse return;

    const config_dir = sh.getEnv("XDG_CONFIG_HOME") orelse
        try std.fmt.allocPrint(gpa, "{s}/.config", .{home});
    // `--rcfile` has already chosen the file.
    if (sh.config_path.len == 0) sh.config_path = try std.fmt.allocPrint(gpa, "{s}/wsh/config", .{config_dir});

    const data_dir = sh.getEnv("XDG_DATA_HOME") orelse
        try std.fmt.allocPrint(gpa, "{s}/.local/share", .{home});
    sh.history_path = try std.fmt.allocPrint(gpa, "{s}/wsh/history", .{data_dir});
    sh.feedback_path = try std.fmt.allocPrint(gpa, "{s}/wsh/history.feedback", .{data_dir});
}

fn loadConfig(sh: *Shell) void {
    if (sh.config_path.len == 0) return;
    const z = sh.gpa.dupeZ(u8, sh.config_path) catch return;
    defer sh.gpa.free(z);
    // A config that is over the limit or cannot be read in full is skipped:
    // running a truncated prefix could leave half a setting in force.
    const data = fs.readRegularChecked(sh.gpa, z, settings.max_config_bytes) catch |err| {
        switch (err) {
            error.OutOfMemory => {},
            error.NotRegular => sys.writeStr(2, "wsh: config: the file is not a regular file; not running it\n"),
            error.TooLarge => sys.writeStr(2, "wsh: config: file is too large (over 16 MiB); not running it\n"),
            error.Unreadable => sys.writeStr(2, "wsh: config: cannot read the file in full; not running it\n"),
        }
        return;
    };
    defer sh.gpa.free(data);
    _ = exec.runSource(sh, data);
    sh.last_status = 0;
    sh.applyConfig();
}

/// The config, then `settings.wsh`. The settings path is fixed from the
/// environment first, so a config that changes XDG_CONFIG_HOME or HOME cannot
/// redirect it: `wsh config` resolves the path the same way.
fn loadUserSettings(sh: *Shell) void {
    loadConfig(sh);
    if (sh.settings_path.len != 0) loadSettings(sh, sh.settings_path);
}

fn settingsPath(sh: *Shell) ?[:0]u8 {
    if (sh.getEnv("XDG_CONFIG_HOME")) |d| return std.fmt.allocPrintSentinel(sh.gpa, "{s}/wsh/" ++ settings.settings_file, .{d}, 0) catch null;
    if (sh.getEnv("HOME")) |h| return std.fmt.allocPrintSentinel(sh.gpa, "{s}/.config/wsh/" ++ settings.settings_file, .{h}, 0) catch null;
    return null;
}

/// Applies `settings.wsh`, which `wsh config set` writes, after the config so
/// its values win. The file is parsed, never run: only `let NAME = '...'`
/// lines for known settings are accepted, and anything else skips the whole
/// file with a warning, as does a file that cannot be read in full or is not
/// a regular file.
fn loadSettings(sh: *Shell, path: [:0]const u8) void {
    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const data = fs.readRegularChecked(arena, path, settings.max_config_bytes) catch |err| {
        switch (err) {
            error.OutOfMemory => {},
            error.NotRegular => sys.writeStr(2, "wsh: config: settings.wsh is not a regular file; not loading it\n"),
            error.TooLarge => sys.writeStr(2, "wsh: config: settings.wsh is too large (over 16 MiB); not loading it\n"),
            error.Unreadable => sys.writeStr(2, "wsh: config: cannot read settings.wsh in full; not loading it\n"),
        }
        return;
    };
    if (data.len == 0) return;
    const parsed = switch (settings.parseSettings(arena, data) catch return) {
        .ok => |o| o,
        .bad_line => |n| {
            var buf: [256]u8 = undefined;
            const msg = std.fmt.bufPrint(&buf, "wsh: config: settings.wsh line {d} is not a line wsh config writes; not loading it\n", .{n}) catch return;
            sys.writeStr(2, msg);
            return;
        },
    };
    // A name from a newer wsh skips only its own line.
    for (parsed.unknown) |u| {
        var buf: [256]u8 = undefined;
        // A name longer than the buffer is cut with an ellipsis, not dropped.
        const shown = if (u.name.len > 120) u.name[0..120] else u.name;
        const dots = if (u.name.len > 120) "..." else "";
        const msg = std.fmt.bufPrint(&buf, "wsh: config: settings.wsh sets unknown setting '{s}{s}'; skipping it\n", .{ shown, dots }) catch continue;
        sys.writeStr(2, msg);
    }
    // A known name with a value `wsh config set` would refuse is skipped too.
    for (parsed.invalid) |u| {
        var buf: [256]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "wsh: config: settings.wsh sets an invalid value for '{s}'; skipping it\n", .{u.name}) catch continue;
        sys.writeStr(2, msg);
    }
    for (settings.all, parsed.values) |s, v| {
        const text = v orelse continue;
        sh.setVar(s.name(), .{ .string = text }) catch return;
    }
    sh.applyConfig();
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

test "argument parsing" {
    const argv = [_][:0]const u8{ "wsh", "-c", "echo hi" };
    var options = Options{};
    const parsed = parseArgs(&argv, &options).?;
    try std.testing.expectEqualStrings("echo hi", options.command.?);
    _ = parsed;

    const argv2 = [_][:0]const u8{ "wsh", "script.wsh", "a", "b" };
    var options2 = Options{};
    const parsed2 = parseArgs(&argv2, &options2).?;
    try std.testing.expectEqualStrings("script.wsh", options2.script.?);
    try std.testing.expectEqual(@as(usize, 2), parsed2.rest.len);
}

test "bundled options, -c operands and named options" {
    const argv = [_][:0]const u8{ "wsh", "-lec", "+e", "-o", "pipefail", "echo", "name", "one" };
    var options = Options{};
    const parsed = parseArgs(&argv, &options).?;
    try std.testing.expect(options.login);
    try std.testing.expect(!options.shell.errexit);
    try std.testing.expect(options.shell.pipefail);
    try std.testing.expectEqualStrings("echo", options.command.?);
    try std.testing.expectEqualStrings("name", options.name.?);
    try std.testing.expectEqual(@as(usize, 1), parsed.rest.len);
    try std.testing.expectEqualStrings("one", parsed.rest[0]);

    const stdin_argv = [_][:0]const u8{ "wsh", "-s", "--noprofile", "--rcfile", "rc", "a", "b" };
    var stdin_options = Options{};
    const stdin_parsed = parseArgs(&stdin_argv, &stdin_options).?;
    try std.testing.expect(stdin_options.read_stdin and stdin_options.no_profile);
    try std.testing.expectEqualStrings("rc", stdin_options.rcfile.?);
    try std.testing.expect(stdin_options.script == null);
    try std.testing.expectEqual(@as(usize, 2), stdin_parsed.rest.len);

    const dash_argv = [_][:0]const u8{ "wsh", "-x", "-", "-script" };
    var dash_options = Options{};
    _ = parseArgs(&dash_argv, &dash_options).?;
    try std.testing.expect(dash_options.shell.xtrace);
    try std.testing.expectEqualStrings("-script", dash_options.script.?);
}

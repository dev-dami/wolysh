//! wolysh (`wsh`) — a modern Unix shell with a sane scripting language.

const std = @import("std");
const stack = @import("base/stack.zig");
const sys = @import("base/sys.zig");
const shellmod = @import("shell/shell.zig");
const exec = @import("exec/exec.zig");
const expand = @import("shell/expand.zig");
const strict = @import("shell/strict.zig");
const builtins = @import("exec/builtin.zig");
const builtin_table = @import("builtins/builtins.zig");
const proc = @import("base/proc.zig");
const prompt = @import("interactive/prompt.zig");
const attached = @import("interactive/attached.zig");
const login = @import("exec/login.zig");
const stdin_script = @import("exec/stdin_script.zig");
const agent = @import("builtins/agent.zig");
const update = @import("app/update.zig");
const config_cmd = @import("app/config_cmd.zig");
const args = @import("app/args.zig");
const startup = @import("app/startup.zig");
const repl = @import("interactive/repl.zig");

const Shell = shellmod.Shell;

const version_text = args.version_text;
const help_text = args.help_text;
const Options = args.Options;
const isConfigCommand = args.isConfigCommand;
const parseArgs = args.parseArgs;
const bumpShellLevel = startup.bumpShellLevel;
const useRcFile = startup.useRcFile;
const loadInteractiveConfig = startup.loadInteractiveConfig;
const scriptProblem = startup.scriptProblem;
const readWholeFile = startup.readWholeFile;
const readAllStdin = startup.readAllStdin;
const importExportedFunctions = startup.importExportedFunctions;
const runRepl = repl.runRepl;

/// The standard library's alternate signal stack only serves its crash
/// handler, which exists in builds with safety checks. The 256 KB thread-local
/// array it reserves cost every start instructions in a build without one.
pub const std_options: std.Options = .{
    .signal_stack_size = if (std.debug.runtime_safety) 1 << 18 else null,
};

/// The shell lives in static memory: it is large, and on the stack it would
/// count against every level of nesting under a small `ulimit -s`.
var the_shell: Shell = undefined;

pub fn main(init: std.process.Init.Minimal) u8 {
    stack.begin(init.environ.block.slice.ptr);
    builtin_table.install();
    expand.render_prompt = prompt.render;
    attached.install();
    const gpa = std.heap.smp_allocator;
    proc.recordEntryDispositions();

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const argv = init.args.toSlice(arena) catch {
        sys.writeStr(2, "wsh: cannot read arguments\n");
        return 1;
    };

    if (runSubcommand(gpa, argv, init.environ.block.slice.ptr)) |status| return status;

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

    const sh = &the_shell;
    sh.init(gpa, init) catch {
        sys.writeStr(2, "wsh: cannot initialise the shell\n");
        return 1;
    };
    defer sh.deinit();
    exec.install(sh);

    if (prepare(sh, gpa, &options, parsed.rest, argv)) |status| return status;

    if (options.command) |command| return runCommandString(sh, gpa, &options, command);
    if (options.script) |script| return runScriptFile(sh, gpa, &options, script);

    if (options.check) {
        const data = readAllStdin(gpa) orelse return 1;
        defer gpa.free(data);
        return exec.checkSource(sh, data);
    }
    if (!sh.interactive) return strict.finish(sh, stdin_script.run(sh));

    return runRepl(sh, gpa, options.no_config);
}

/// `wsh run ...`, `wsh session ...`, `update` and `config` skip shell start-up
/// entirely, so an agent polling a run pays only for the files it reads.
/// Null when `argv` is not one of them.
fn runSubcommand(gpa: std.mem.Allocator, argv: []const [:0]const u8, environ: [*:null]const ?[*:0]const u8) ?u8 {
    if (argv.len < 2) return null;
    if (agent.isCommand(argv[1]) or std.mem.eql(u8, argv[1], "--daemon")) return agent.main(gpa, argv[1..], environ);
    if (std.mem.eql(u8, argv[1], "update")) return update.main(gpa, argv[2..], environ);
    if (std.mem.eql(u8, argv[1], "config") and isConfigCommand(argv)) return config_cmd.main(gpa, argv[2..], environ);
    return null;
}

/// Sets the shell up from the options: login profile, interactive or not, and
/// the rc file. Returns an exit status when the shell must stop right here.
fn prepare(sh: *Shell, gpa: std.mem.Allocator, options: *const Options, rest: []const []const u8, argv: []const [:0]const u8) ?u8 {
    const argv0: []const u8 = if (argv.len > 0) argv[0] else "wsh";
    // `login` and `sshd` start a login shell with a `-` in front of its name.
    sh.login = options.login or (argv0.len > 0 and argv0[0] == '-');
    sh.options = options.shell;
    sh.script_name = argv0;
    sh.positional = rest;
    bumpShellLevel(sh) catch {
        sys.writeStr(2, "wsh: cannot initialise the shell\n");
        return 1;
    };

    importExportedFunctions(sh, gpa);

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
            login.initialise(sh, options.no_profile);
            if (sh.should_exit) return strict.finish(sh, sh.exit_code);
        }
        if (options.rcfile) |path| {
            if (!useRcFile(sh, gpa, path)) return 1;
        }
    }
    return null;
}

fn runCommandString(sh: *Shell, gpa: std.mem.Allocator, options: *const Options, command: []const u8) u8 {
    if (options.name) |name| sh.script_name = name;
    sh.command_string = true;
    if (options.check) return exec.checkSource(sh, command);
    if (sh.interactive) loadInteractiveConfig(sh, gpa, options.no_config);
    // As Bash does, `-i -c` execs its last command too.
    sh.exec_last = true;
    const status = exec.runSource(sh, command);
    sh.notifyAtEnd(command);
    return strict.finish(sh, status);
}

fn runScriptFile(sh: *Shell, gpa: std.mem.Allocator, options: *const Options, script: []const u8) u8 {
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
    if (options.check) return exec.checkSource(sh, data);
    if (sh.interactive) loadInteractiveConfig(sh, gpa, options.no_config);
    const status = exec.runSource(sh, data);
    sh.notifyAtEnd(data);
    return strict.finish(sh, status);
}

test {
    _ = @import("app/args.zig");
    _ = @import("app/startup.zig");
    _ = @import("interactive/config.zig");
    _ = @import("interactive/repl.zig");
}

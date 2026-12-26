//! The command line of `wsh`: its options and their help.

const std = @import("std");
const build_options = @import("build_options");
const sys = @import("../base/sys.zig");
const shellmod = @import("../shell/shell.zig");
const set_builtin = @import("../builtins/set.zig");
const fs = @import("../base/fs.zig");
const config_cmd = @import("config_cmd.zig");
const startup = @import("startup.zig");

const gpaOf = startup.gpaOf;

pub const version_text = "wolysh " ++ build_options.version ++ "\n";

pub const help_text =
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

pub const Options = struct {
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

/// Whether `wsh config ...` is the subcommand rather than a script named
/// `config`. Bash runs any script file given by name, so `wsh config arg1`
/// runs `./config` with `arg1` when that file is there; a word `config`
/// accepts always means the subcommand. A bare `wsh config` is always the
/// subcommand (no stat), since the user's rc file is itself named `config`
/// in `~/.config/wsh`. One `statx`, and no memory: `config` is a literal, so
/// it is already null-terminated.
pub fn isConfigCommand(argv: []const [:0]const u8) bool {
    if (argv.len <= 2) return true;
    if (config_cmd.isSubcommand(argv[2])) return true;
    return fs.kind("config") != .file;
}

/// Options are read up to the first operand, `--` or `-`, as bash does. With
/// `-c` the first operand is the command and the next one `$0`; with `-s` all
/// operands are positional; otherwise the first operand is a script file.
pub fn parseArgs(argv: []const [:0]const u8, options: *Options) ?ParsedArgs {
    var i: usize = 1;
    var result = ParsedArgs{};

    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (std.mem.eql(u8, arg, "--") or std.mem.eql(u8, arg, "-")) {
            i += 1;
            break;
        }
        if (std.mem.startsWith(u8, arg, "--")) {
            if (std.mem.eql(u8, arg, "--check")) {
                options.check = true;
            } else if (std.mem.eql(u8, arg, "--login")) {
                options.login = true;
            } else if (std.mem.eql(u8, arg, "--no-config") or std.mem.eql(u8, arg, "--norc")) {
                options.no_config = true;
            } else if (std.mem.eql(u8, arg, "--noprofile")) {
                options.no_profile = true;
            } else if (std.mem.eql(u8, arg, "--rcfile")) {
                i += 1;
                if (i >= argv.len) return missingArgument(arg);
                options.rcfile = argv[i];
            } else if (std.mem.eql(u8, arg, "--help")) {
                result.show_help = true;
                result.stop = true;
                return result;
            } else if (std.mem.eql(u8, arg, "--version")) {
                result.show_version = true;
                result.stop = true;
                return result;
            } else {
                return unknownOption(arg);
            }
            continue;
        }
        // `-h` and `-v` only stand alone; `-v` is the version, not bash's verbose.
        if (std.mem.eql(u8, arg, "-h")) {
            result.show_help = true;
            result.stop = true;
            return result;
        }
        if (std.mem.eql(u8, arg, "-v")) {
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
                if (!set_builtin.setByName(&options.shell, argv[i], on)) {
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

    return takeOperands(argv, i, options);
}

/// What follows the options: the command and `$0` after `-c`, else the
/// script file, then the positional parameters.
fn takeOperands(argv: []const [:0]const u8, from: usize, options: *Options) ?ParsedArgs {
    var result = ParsedArgs{};
    const operands = argv[from..];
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

    var rest: std.ArrayList([]const u8) = .empty;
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

// --- interactive shell ------------------------------------------------------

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

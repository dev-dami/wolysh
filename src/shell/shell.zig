//! Shell state: variables, environment, functions, aliases, jobs and the
//! controlling terminal.
//!
//! Ownership rule: anything that outlives a single command line (a variable, an
//! environment entry, a function body, an alias) is owned by the shell's
//! long-lived allocator and is deep-copied on the way in. Anything used only
//! while evaluating one command line lives in the per-line arena and is
//! released wholesale.

const std = @import("std");
const os = @import("../base/os.zig");
const linux = os.linux;
const sys = @import("../base/sys.zig");
const value = @import("../base/value.zig");
const jobs = @import("jobs.zig");
const history = @import("history.zig");
const theme_mod = @import("theme.zig");
const fs = @import("../base/fs.zig");
const proc = @import("../base/proc.zig");
const command_cache = @import("command_cache.zig");
const autoload = @import("autoload.zig");
const special_vars = @import("special_vars.zig");
const arrays = @import("arrays.zig");
const strict = @import("strict.zig");
const settings = @import("settings.zig");

/// Runs `$(...)` and returns its stdout. Installed by `exec.zig`, which breaks
/// the otherwise circular dependency between expansion and execution.
pub const SubstFn = *const fn (*Shell, []const u8, std.mem.Allocator) anyerror![]const u8;

/// `<(list)`: the command reads what `list` writes. `>(list)`: the reverse.
pub const ProcsubDirection = enum { read, write };
pub const ProcsubError = error{ProcessSubstitutionFailed} || std.mem.Allocator.Error;
/// Starts the list of a process substitution and returns the path that stands
/// for it.
pub const ProcsubFn = *const fn (*Shell, std.mem.Allocator, []const u8, ProcsubDirection) ProcsubError![]const u8;

pub const Config = struct {
    /// Prompt prefix override; empty means the built-in prompt is used.
    prompt: []const u8 = "",
    autosuggest: bool = true,
    /// `let suggest = "recent"` picks the newest history match; anything
    /// else ranks matches by directory, previous command and status.
    suggest: history.Rank = .context,
    highlight: bool = true,
    /// Editor colours from the `color_*` variables, parsed in `applyConfig`.
    theme: theme_mod.Theme = .{},
    completion: bool = true,
    /// When to list the completions below the line as you type:
    /// `let autocomplete = "auto" | "always" | "tab"` (`true` and `false`
    /// mean always and tab).
    autocomplete: settings.AutoMode = .auto,
    /// Most rows that live list takes (`let autocomplete_rows = 4`).
    autocomplete_rows: usize = 4,
    /// Run commands PATH lacks from the nearest `node_modules/.bin`
    /// (`let node_bin = false` turns it off).
    node_bin: bool = true,
    /// Follow `.nvmrc` / `.node-version` on entering a directory
    /// (`let node_switch = false` turns it off).
    node_switch: bool = true,
    /// Enter a project's Python virtualenv on arriving in it and leave it on
    /// the way out, as `source .venv/bin/activate` would
    /// (`let python_venv = true` turns it on).
    python_venv: bool = false,
    /// Allow completion to run project code (`zig build -l`)
    /// (`let workspace_exec = true` turns it on).
    workspace_exec: bool = false,
    git_prompt: bool = true,
    /// Print up to two dim lines naming the next step after an interactive
    /// command fails (`let recovery_hints = false` turns it off).
    recovery_hints: bool = true,
    history_limit: usize = 5000,
};

/// Behaviour switches set by `set` and `shopt`; the executor and expander read
/// them.
pub const Options = struct {
    errexit: bool = false, // set -e
    nounset: bool = false, // set -u
    xtrace: bool = false, // set -x
    pipefail: bool = false, // set -o pipefail
    noglob: bool = false, // set -f
    noclobber: bool = false, // set -C
    allexport: bool = false, // set -a
    vi: bool = false, // set -o vi
    emacs: bool = true, // set -o emacs; off with vi, and in scripts
    histexpand: bool = true, // set -H
    ignoreeof: bool = false, // set -o ignoreeof
    errtrace: bool = false, // set -E
    braceexpand: bool = true, // set -B
    notify: bool = false, // set -b: report a finished job at once
    noexec: bool = false, // set -n
    physical: bool = false, // set -P
    // Accepted so scripts that set them run; wsh has no behaviour to change.
    hashall: bool = true, // set -h
    history: bool = true, // set -o history
    interactive_comments: bool = true, // set -o interactive-comments
    keyword: bool = false, // set -k
    monitor: bool = false, // set -m
    onecmd: bool = false, // set -t
    posix: bool = false, // set -o posix
    privileged: bool = false, // set -p
    verbose: bool = false, // set -v
    functrace: bool = false, // set -T
    nolog: bool = false, // set -o nolog

    // shopt
    nullglob: bool = false,
    failglob: bool = false,
    dotglob: bool = false,
    nocaseglob: bool = false,
    nocasematch: bool = false,
    globstar: bool = true,
    extglob: bool = true,
    expand_aliases: bool = true,
    inherit_errexit: bool = false,
    lastpipe: bool = false,
    promptvars: bool = true,
    huponexit: bool = false,
    // The remaining shopt names are accepted and remembered; they carry
    // Bash's defaults. Their features are interactive conveniences or
    // compatibility levels wsh does not have.
    array_expand_once: bool = false,
    assoc_expand_once: bool = false,
    autocd: bool = false,
    cdable_vars: bool = false,
    cdspell: bool = false,
    checkhash: bool = false,
    checkjobs: bool = false,
    checkwinsize: bool = true,
    cmdhist: bool = true,
    compat31: bool = false,
    compat32: bool = false,
    compat40: bool = false,
    compat41: bool = false,
    compat42: bool = false,
    compat43: bool = false,
    compat44: bool = false,
    complete_fullquote: bool = true,
    direxpand: bool = false,
    dirspell: bool = false,
    execfail: bool = false,
    extdebug: bool = false,
    extquote: bool = true,
    force_fignore: bool = true,
    globasciiranges: bool = true,
    globskipdots: bool = true,
    gnu_errfmt: bool = false,
    histappend: bool = false,
    histreedit: bool = false,
    histverify: bool = false,
    hostcomplete: bool = true,
    lithist: bool = false,
    localvar_inherit: bool = false,
    localvar_unset: bool = false,
    login_shell: bool = false,
    mailwarn: bool = false,
    no_empty_cmd_completion: bool = false,
    noexpand_translation: bool = false,
    patsub_replacement: bool = true,
    progcomp: bool = true,
    progcomp_alias: bool = false,
    restricted_shell: bool = false,
    shift_verbose: bool = false,
    sourcepath: bool = true,
    varredir_close: bool = false,
    xpg_echo: bool = false,
};

/// Bit `N` is set when signal `N + 1` arrives. Written only from a signal
/// handler, which is why it is a lock-free atomic rather than shell state.
var trap_pending: std.atomic.Value(u64) = std.atomic.Value(u64).init(0);

/// Handler installed for every trapped signal. Must stay async-signal-safe:
/// it only sets a bit for `Shell.runPendingTraps` to pick up later.
pub fn trapHandler(sig: linux.SIG) callconv(.c) void {
    const number = @intFromEnum(sig);
    if (number >= 1 and number <= Shell.max_signal) {
        _ = trap_pending.fetchOr(@as(u64, 1) << @intCast(number - 1), .monotonic);
    }
}

pub fn signalPending(sig: u32) bool {
    return trap_pending.load(.monotonic) & (@as(u64, 1) << @intCast(sig - 1)) != 0;
}

/// Forgets a caught signal that has not been handled yet.
pub fn discardPendingSignal(sig: u32) void {
    _ = trap_pending.fetchAnd(~(@as(u64, 1) << @intCast(sig - 1)), .monotonic);
}

/// One active function call: its name and the line it was called from.
pub const Frame = struct {
    name: []u8,
    call_line: u32,
    /// The file the function was defined in, or the file `source` reads;
    /// empty for `-c` strings and the prompt. `BASH_SOURCE` reports it.
    file: []u8,
};

pub const Shell = struct {
    gpa: std.mem.Allocator,

    vars: std.StringHashMap(value.Value),
    env: std.StringHashMap([]const u8),
    /// Function name -> source text of its `fn` declaration.
    funcs: std.StringHashMap([]const u8),
    /// Function name -> line its definition starts on, so a body re-parsed
    /// from `funcs` reports the original line numbers.
    func_lines: std.StringHashMap(u32),
    /// Function name -> the file it was defined in, for `BASH_SOURCE`.
    func_files: std.StringHashMap([]const u8),
    /// Functions marked by `export -f`; children receive them as
    /// `BASH_FUNC_name%%` environment entries.
    exported_funcs: std.StringHashMap(void),
    /// Functions locked by `readonly -f`; they cannot be redefined or unset.
    readonly_funcs: std.StringHashMap(void),
    aliases: std.StringHashMap([]const u8),
    /// Fish-style abbreviations (`abbr`): name to expansion. Only the line
    /// editor expands them, as you type.
    abbrs: std.StringHashMap([]const u8),
    /// Names locked by `readonly`; `setVar`/`setEnv` refuse to rebind them.
    readonly: std.StringHashMap(void),
    /// `declare -i/-l/-u` attributes, applied by `setVar` on every assignment.
    attrs: std.StringHashMap(Attrs),
    /// `$BASH_SUBSHELL`: how many subshells deep this process is.
    subshell_depth: u32 = 0,
    /// `$BASH_COMMAND`: the command being run, as written (truncated).
    command_text: [1024]u8 = undefined,
    command_len: usize = 0,
    /// Coprocesses started and not yet forgotten.
    coproc_list: std.ArrayList(struct { name: []u8, pid: i32 }) = .empty,
    /// How many variables carry the `nameref` attribute, so the common case
    /// of none skips every lookup in `deref`.
    nameref_count: u32 = 0,
    /// Saved bindings for nested `local` scopes, outermost frame first.
    scopes: std.ArrayList(Scope) = .empty,
    /// Trap handler source per trap id: `exit_trap`, the signal numbers, then
    /// the DEBUG, ERR and RETURN pseudo-signals. An empty handler ignores.
    traps: [trap_count]?[]const u8 = [_]?[]const u8{null} ** trap_count,
    /// Runs a trap handler's source, numbering its lines from the given one;
    /// installed by `exec.zig` (see `install`).
    trap_runner: ?*const fn (*Shell, []const u8, u32) u8 = null,
    /// Directories saved by `pushd`; index 0 is the most recent.
    dir_stack: std.ArrayList([]const u8) = .empty,

    jobs: jobs.Table,
    hist: history.History,
    command_cache: command_cache.Cache = .{},
    /// Autoloaded-function directory listings and misses (`autoload.zig`).
    autoload: autoload.State = .{},
    /// The memory behind `config.prompt`, owned by the shell.
    prompt_owned: []u8 = &.{},

    cwd: []u8,
    last_status: u8 = 0,
    last_bg_pid: i32 = 0,
    /// Command substitutions run so far (wrapping). A command without a
    /// command word compares it to know whether its status comes from one.
    substitutions: u32 = 0,

    interactive: bool = false,
    login: bool = false,
    should_exit: bool = false,
    exit_code: u8 = 0,
    /// Set when an interactive `exit` was refused because jobs are stopped;
    /// an immediately repeated `exit` or Ctrl-D then leaves anyway.
    exit_warned: bool = false,
    /// The history entry made for the interactive command line being run (empty
    /// when none was kept), so `fc` and `history -s` can tell which entry is the
    /// command itself. Borrowed from the history.
    entered_entry: []const u8 = "",

    pid: i32 = 0,
    shell_pgid: i32 = 0,
    tty_fd: i32 = -1,
    job_control: bool = false,
    /// The terminal's modes while the shell owns it, as Bash's
    /// `shell_tty_info`: read before the first foreground job and after
    /// each one that exits, put back after one that stops or dies of
    /// a signal.
    tty_modes: ?std.posix.termios = null,
    /// Running a `-c` command string. Bash never lists a finished job from
    /// one (it is dropped as soon as it is reaped), unlike a script file.
    command_string: bool = false,

    /// Descriptors inherited by commands that do not redirect them. `func >
    /// file` works because the body's commands pick these up.
    default_in: i32 = 0,
    default_out: i32 = 1,
    default_err: i32 = 2,
    /// Standard input is a pipe or a redirection made by an enclosing
    /// command, in this process or before it forked. An asynchronous command
    /// then keeps it instead of reading /dev/null (Bash's `stdin_redir`).
    stdin_redirected: bool = false,

    /// Loop-control flags.
    break_pending: bool = false,
    continue_pending: bool = false,
    /// Status produced by `return`.
    return_code: u8 = 0,
    /// Swap-in allocator used for loop bodies so iterations can be reclaimed.
    scratch_override: ?std.mem.Allocator = null,

    /// Guards against unbounded recursion through functions, `source` and
    /// command substitution.
    call_depth: u32 = 0,
    /// Non-zero while nested execution is running; only the outermost command
    /// may reset the line arena.
    exec_depth: u32 = 0,
    /// Set while executing a function, so `return` knows where to stop.
    return_pending: bool = false,

    /// Positional parameters (`$1`, `$2`, ...) for the current function or
    /// script. Owned by the caller's arena and saved/restored around calls.
    positional: []const []const u8 = &.{},
    /// The allocation behind `positional` when `set --` created it; each
    /// function call or `source` saves and restores its own.
    positional_owned: ?[]const []const u8 = null,
    /// `$0`.
    script_name: []const u8 = "",
    /// The script file being run, or empty for `-c` and the prompt.
    script_file: []const u8 = "",
    /// The file whose commands are running now: the script, or a file that
    /// `source` is reading. Borrowed; `source` restores it on the way out.
    source_file: []const u8 = "",

    line_arena: std.heap.ArenaAllocator,

    config: Config = .{},
    options: Options = .{},
    /// Source line of the statement being executed, for `$LINENO`.
    current_line: u32 = 0,
    /// The line Bash's reader has reached, which a kill notice names: the
    /// end of the top-level command being run (its closing `}`, `fi` or
    /// `done`), or the header line of the `for`, `case` or function running.
    /// 0 until a command has run.
    notice_line: u32 = 0,
    /// Set for `-c` until its text starts running: its last command is
    /// where Bash execs instead of forking.
    exec_last: bool = false,
    /// Set in a forked `( ... )` subshell until its list starts running: Bash execs the last external command there too, and the
    /// command may carry redirections, as the subshell is a process of its
    /// own.
    subshell_exec: bool = false,
    /// This process is the shell of a command or process substitution: Bash
    /// tells nothing there about jobs a signal killed (a `( ... )` subshell
    /// inside it does).
    quiet_notices: bool = false,
    /// This process is such a subshell, so its exec'd command may have
    /// redirections to apply first.
    subshell_process: bool = false,
    /// The last command of `-c` is running and may be one Bash execs
    /// (`exec.forkFree`).
    exec_candidate: bool = false,
    /// That command turned out to be an external one, which Bash runs
    /// with `exec`, and its `execve` failed: nothing waited for a child, so
    /// no job notice follows.
    final_exec: bool = false,
    /// Active function calls, outermost first, for `caller`.
    call_frames: std.ArrayList(Frame) = .empty,
    /// Non-zero while running a condition: an `if`/`while`/`until` test, a
    /// non-final part of an `&&`/`||` list, or a `!` pipeline. `set -e` and the
    /// ERR trap do not fire there.
    condition_depth: u32 = 0,
    /// Set when Ctrl-C interrupts the running command line. Statement lists and
    /// loops stop while it is set; the REPL clears it before the next prompt.
    interrupted: bool = false,
    hostname: []const u8 = "",
    history_path: []const u8 = "",
    /// `history.feedback` beside the history file, for suggestion feedback.
    feedback_path: []const u8 = "",
    config_path: []const u8 = "",
    /// `settings.wsh`, fixed at startup from the incoming environment.
    settings_path: [:0]const u8 = "",

    subst_runner: ?SubstFn = null,
    /// Installed by `exec.zig`, like `subst_runner`.
    procsub_opener: ?ProcsubFn = null,
    /// Checks for a new working directory after each statement, to run `chpwd`.
    /// Set only while a prompt is running (see `interactive/session.zig`).
    directory_check: ?*const fn (*Shell) void = null,

    pub const max_call_depth = 256;
    pub const max_signal = os.max_signal;
    pub const exit_trap: u32 = 0;
    pub const debug_trap: u32 = max_signal + 1;
    pub const err_trap: u32 = max_signal + 2;
    pub const return_trap: u32 = max_signal + 3;
    pub const trap_count = max_signal + 4;
    pub const max_dirs = 32;

    /// One `local` scope: the bindings it shadowed, innermost last.
    pub const Scope = struct {
        saved: std.ArrayList(SavedVar) = .empty,
    };

    pub const SavedVar = struct {
        name: []const u8,
        was_set: bool,
        previous: value.Value = .none,
        attrs: Attrs = .{},
        /// The environment entry the local shadowed, restored with it, so
        /// `local x; export x=1` does not outlive the function.
        env_previous: ?[]u8 = null,
    };

    pub const Attrs = packed struct(u8) {
        integer: bool = false,
        lower: bool = false,
        upper: bool = false,
        /// `declare -n`: the value is the name of the variable to use instead.
        nameref: bool = false,
        /// Bound by `let` to a wsh list, where `$name` is every element; a
        /// Bash array gives its first element instead.
        native_list: bool = false,
        _pad: u3 = 0,

        pub fn any(self: Attrs) bool {
            return self.integer or self.lower or self.upper or self.nameref or self.native_list;
        }

        /// Whether storing a value converts it (`declare -i/-l/-u`).
        pub fn converts(self: Attrs) bool {
            return self.integer or self.lower or self.upper;
        }
    };

    fn blank(gpa: std.mem.Allocator) Shell {
        return .{
            .gpa = gpa,
            .vars = std.StringHashMap(value.Value).init(gpa),
            .env = std.StringHashMap([]const u8).init(gpa),
            .funcs = std.StringHashMap([]const u8).init(gpa),
            .func_lines = std.StringHashMap(u32).init(gpa),
            .func_files = std.StringHashMap([]const u8).init(gpa),
            .exported_funcs = std.StringHashMap(void).init(gpa),
            .readonly_funcs = std.StringHashMap(void).init(gpa),
            .aliases = std.StringHashMap([]const u8).init(gpa),
            .abbrs = std.StringHashMap([]const u8).init(gpa),
            .readonly = std.StringHashMap(void).init(gpa),
            .attrs = std.StringHashMap(Attrs).init(gpa),
            .jobs = .{},
            .hist = .{},
            .cwd = &.{},
            .line_arena = std.heap.ArenaAllocator.init(gpa),
            .pid = sys.getpid(),
        };
    }

    /// A shell with no environment, for tests and for embedding.
    pub fn initBare(gpa: std.mem.Allocator) !Shell {
        var sh = blank(gpa);
        errdefer sh.deinit();
        sh.cwd = try gpa.dupe(u8, ".");
        sh.hostname = try gpa.dupe(u8, "localhost");
        return sh;
    }

    pub fn init(gpa: std.mem.Allocator, init_args: std.process.Init.Minimal) !Shell {
        var sh = blank(gpa);
        errdefer sh.deinit();
        special_vars.start();

        sh.cwd = (try fs.getCwd(gpa)) orelse (try gpa.dupe(u8, "/"));
        sh.shell_pgid = sys.getpgid(0) orelse sh.pid;

        var env_map = try std.process.Environ.createMap(init_args.environ, gpa);
        defer env_map.deinit();
        var it = env_map.iterator();
        while (it.next()) |entry| {
            try sh.setEnv(entry.key_ptr.*, entry.value_ptr.*);
        }

        if (sh.env.get("PATH") == null) try sh.setEnv("PATH", "/usr/local/bin:/usr/bin:/bin");
        if (sh.env.get("PWD")) |pwd| {
            if (inheritedPwd(pwd)) {
                const owned = try gpa.dupe(u8, pwd);
                gpa.free(sh.cwd);
                sh.cwd = owned;
            }
        }
        try sh.setEnv("PWD", sh.cwd);
        if (sh.env.get("SHELL") == null) {
            var exe_buf: [linux.PATH_MAX]u8 = undefined;
            if (os.selfExe(&exe_buf)) |exe| try sh.setEnv("SHELL", exe);
        }

        var host_buf: [linux.HOST_NAME_MAX]u8 = undefined;
        if (std.posix.gethostname(&host_buf) catch null) |name| {
            sh.hostname = try gpa.dupe(u8, name);
        } else {
            sh.hostname = try gpa.dupe(u8, "localhost");
        }

        return sh;
    }

    pub fn deinit(self: *Shell) void {
        for (self.call_frames.items) |frame| {
            self.gpa.free(frame.name);
            self.gpa.free(frame.file);
        }
        self.call_frames.deinit(self.gpa);

        var vit = self.vars.iterator();
        while (vit.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            freeValue(self.gpa, entry.value_ptr.*);
        }
        self.vars.deinit();

        var eit = self.env.iterator();
        while (eit.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        self.env.deinit();

        var fit = self.funcs.iterator();
        while (fit.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        self.funcs.deinit();

        var xit = self.exported_funcs.keyIterator();
        while (xit.next()) |key| self.gpa.free(key.*);
        self.exported_funcs.deinit();

        var rfit = self.readonly_funcs.keyIterator();
        while (rfit.next()) |key| self.gpa.free(key.*);
        self.readonly_funcs.deinit();

        var lit = self.func_lines.keyIterator();
        while (lit.next()) |key| self.gpa.free(key.*);
        self.func_lines.deinit();

        var file_it = self.func_files.iterator();
        while (file_it.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        self.func_files.deinit();

        var ait = self.aliases.iterator();
        while (ait.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        self.aliases.deinit();

        var abit = self.abbrs.iterator();
        while (abit.next()) |entry| {
            self.gpa.free(entry.key_ptr.*);
            self.gpa.free(entry.value_ptr.*);
        }
        self.abbrs.deinit();

        var rit = self.readonly.iterator();
        while (rit.next()) |entry| self.gpa.free(entry.key_ptr.*);
        self.readonly.deinit();

        var attr_it = self.attrs.iterator();
        while (attr_it.next()) |entry| self.gpa.free(entry.key_ptr.*);
        self.attrs.deinit();

        for (self.scopes.items) |*scope| {
            for (scope.saved.items) |saved| {
                self.gpa.free(saved.name);
                freeValue(self.gpa, saved.previous);
                if (saved.env_previous) |text| self.gpa.free(text);
            }
            scope.saved.deinit(self.gpa);
        }
        self.scopes.deinit(self.gpa);
        for (self.coproc_list.items) |entry| self.gpa.free(entry.name);
        self.coproc_list.deinit(self.gpa);

        for (self.traps) |maybe| {
            if (maybe) |text| self.gpa.free(text);
        }
        self.freeOwnedPositional();

        for (self.dir_stack.items) |dir| self.gpa.free(dir);
        self.dir_stack.deinit(self.gpa);

        self.jobs.deinit(self.gpa);
        self.hist.deinit(self.gpa);
        self.command_cache.deinit(self.gpa);
        self.autoload.deinit(self.gpa);
        if (self.prompt_owned.len != 0) self.gpa.free(self.prompt_owned);
        if (self.cwd.len != 0) self.gpa.free(self.cwd);
        if (self.hostname.len != 0) self.gpa.free(self.hostname);
        if (self.history_path.len != 0) self.gpa.free(self.history_path);
        if (self.feedback_path.len != 0) self.gpa.free(self.feedback_path);
        if (self.config_path.len != 0) self.gpa.free(self.config_path);
        if (self.settings_path.len != 0) self.gpa.free(self.settings_path);
        self.line_arena.deinit();
    }

    /// Allocator for values and expansions that only need to survive the
    /// current command line.
    pub fn scratch(self: *Shell) std.mem.Allocator {
        return self.scratch_override orelse self.line_arena.allocator();
    }

    pub fn resetLineArena(self: *Shell) void {
        _ = self.line_arena.reset(.free_all);
    }

    // --- variables ----------------------------------------------------------

    /// A stored variable, else a computed one such as `RANDOM` or `UID`.
    pub fn getVar(self: *const Shell, name_in: []const u8) ?value.Value {
        const name = self.deref(name_in);
        return self.vars.get(name) orelse special_vars.get(self, name);
    }

    pub fn hasVar(self: *const Shell, name: []const u8) bool {
        return self.vars.contains(self.deref(name));
    }

    /// The variable a name stands for: follows `declare -n` references until
    /// a name that is not one. A reference to nothing (or to itself, or one
    /// that loops) is the name itself, so assigning to it sets the reference.
    pub fn deref(self: *const Shell, name: []const u8) []const u8 {
        if (self.nameref_count == 0) return name;
        var current = name;
        var hops: u8 = 0;
        while (hops < max_nameref_depth) : (hops += 1) {
            const attrs = self.attrs.get(current) orelse return current;
            if (!attrs.nameref) return current;
            const target = switch (self.vars.get(current) orelse return current) {
                .string => |text| text,
                else => return current,
            };
            if (target.len == 0 or std.mem.eql(u8, target, current)) return current;
            current = target;
        }
        return name;
    }

    /// True when `name` itself (not what it refers to) is a nameref.
    pub fn isNameref(self: *const Shell, name: []const u8) bool {
        if (self.nameref_count == 0) return false;
        return (self.attrs.get(name) orelse return false).nameref;
    }

    /// `declare -n name=target`: stores the reference without following it.
    pub fn setNameref(self: *Shell, name: []const u8, target: []const u8) !void {
        var attrs = self.getAttrs(name);
        attrs.nameref = false;
        try self.setAttrs(name, attrs);
        try self.storeVar(name, .{ .string = target });
        attrs.nameref = true;
        try self.setAttrs(name, attrs);
    }

    /// `unset -n name`: removes the reference, not the variable it names.
    pub fn unsetNameref(self: *Shell, name: []const u8) bool {
        if (!self.isNameref(name)) return false;
        var attrs = self.getAttrs(name);
        attrs.nameref = false;
        self.setAttrs(name, attrs) catch {};
        if (self.vars.fetchRemove(name)) |kv| {
            self.gpa.free(kv.key);
            freeValue(self.gpa, kv.value);
        }
        return true;
    }

    pub const max_nameref_depth = 16;

    /// Stores `val`, deep-copying it so the caller's arena can be reset. The
    /// variable's `declare` attributes apply first; `RANDOM` and `SECONDS`
    /// take the assignment without storing it.
    pub fn setVar(self: *Shell, name_in: []const u8, val: value.Value) !void {
        const name = self.deref(name_in);
        if (special_vars.assign(self, name, val)) return;
        // Whatever is stored next is no longer the list `let` made.
        if (self.attrs.count() != 0) if (self.attrs.get(name)) |old| if (old.native_list) {
            var attrs = old;
            attrs.native_list = false;
            try self.setAttrs(name, attrs);
        };
        const stored = try arrays.applyAttrs(self, name, val);
        try self.storeVar(name, stored);
        // An exported variable's new value is what children see, as in Bash.
        if (self.env.getPtr(name)) |slot| try self.updateExported(slot, stored);
    }

    fn updateExported(self: *Shell, slot: *[]const u8, val: value.Value) !void {
        var buf: [64]u8 = undefined;
        const text: []const u8 = switch (val) {
            .string => |s| s,
            .int => |n| std.fmt.bufPrint(&buf, "{d}", .{n}) catch return,
            // Arrays are not exported; `none` (declared, unset) keeps the old text.
            else => return,
        };
        if (std.mem.eql(u8, slot.*, text)) return;
        const owned = try self.gpa.dupe(u8, text);
        self.gpa.free(slot.*);
        slot.* = owned;
    }

    pub fn noteCommand(self: *Shell, words: []const []const u8) void {
        var len: usize = 0;
        for (words, 0..) |word, index| {
            if (index != 0 and len < self.command_text.len) {
                self.command_text[len] = ' ';
                len += 1;
            }
            const n = @min(word.len, self.command_text.len - len);
            @memcpy(self.command_text[len..][0..n], word[0..n]);
            len += n;
        }
        self.command_len = len;
    }

    /// This shell's own executable, for running scripts that have no `#!`
    /// line; `/bin/sh` if it cannot be found.
    pub fn shellExecutable(self: *const Shell) []const u8 {
        return switch (special_vars.get(self, "BASH") orelse return "/bin/sh") {
            .string => |path| path,
            else => "/bin/sh",
        };
    }

    /// True when `$name` stands for every element: a list made by `let`.
    pub fn isNativeList(self: *const Shell, name: []const u8) bool {
        return (self.attrs.get(self.deref(name)) orelse return false).native_list;
    }

    /// `let name = [...]`: stores the value and, for a list, marks it as one
    /// of wsh's own.
    pub fn bindNative(self: *Shell, name: []const u8, val: value.Value) !void {
        try self.setVar(name, val);
        if (val != .list) return;
        const target = self.deref(name);
        var attrs = self.getAttrs(target);
        attrs.native_list = true;
        try self.setAttrs(target, attrs);
    }

    /// Stores `val` under exactly `name`, without following references.
    fn storeVar(self: *Shell, name: []const u8, val: value.Value) !void {
        const owned = try cloneValue(self.gpa, val);
        errdefer freeValue(self.gpa, owned);
        const gop = try self.vars.getOrPut(name);
        if (gop.found_existing) {
            freeValue(self.gpa, gop.value_ptr.*);
        } else {
            gop.key_ptr.* = try self.gpa.dupe(u8, name);
        }
        gop.value_ptr.* = owned;
    }

    pub fn unsetVar(self: *Shell, name_in: []const u8) bool {
        const name = self.deref(name_in);
        if (self.isReadonly(name)) return false;
        if (self.attrs.fetchRemove(name)) |kv| self.gpa.free(kv.key);
        if (self.vars.fetchRemove(name)) |kv| {
            self.gpa.free(kv.key);
            freeValue(self.gpa, kv.value);
            return true;
        }
        return false;
    }

    pub fn getAttrs(self: *const Shell, name: []const u8) Attrs {
        return self.attrs.get(name) orelse .{};
    }

    pub fn setAttrs(self: *Shell, name: []const u8, attrs: Attrs) !void {
        if (self.attrs.get(name)) |old| {
            if (old.nameref and !attrs.nameref) self.nameref_count -= 1;
            if (!old.nameref and attrs.nameref) self.nameref_count += 1;
        } else if (attrs.nameref) {
            self.nameref_count += 1;
        }
        if (!attrs.any()) {
            if (self.attrs.fetchRemove(name)) |kv| self.gpa.free(kv.key);
            return;
        }
        const gop = try self.attrs.getOrPut(name);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.gpa.dupe(u8, name) catch |err| {
                self.attrs.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = attrs;
    }

    // --- readonly -----------------------------------------------------------

    /// Marks exactly `name` readonly, without following a reference.
    pub fn markReadonlyRaw(self: *Shell, name: []const u8) !void {
        if (self.readonly.contains(name)) return;
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        try self.readonly.put(owned, {});
    }

    pub fn markReadonly(self: *Shell, name_in: []const u8) !void {
        const name = self.deref(name_in);
        if (self.readonly.contains(name)) return;
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        try self.readonly.put(owned, {});
    }

    pub fn isReadonly(self: *const Shell, name: []const u8) bool {
        return self.readonly.contains(self.deref(name));
    }

    /// `setVar` for a name the user asked for: refuses a `readonly` binding.
    /// Builtins use this; the internal assignment paths do not, so restoring a
    /// shadowed binding still works.
    pub fn assignVar(self: *Shell, name: []const u8, val: value.Value) !void {
        if (self.isReadonly(name)) return error.ReadonlyVariable;
        return self.setVar(name, val);
    }

    /// `setEnv` counterpart of `assignVar`.
    pub fn assignEnv(self: *Shell, name: []const u8, val: []const u8) !void {
        if (self.isReadonly(name)) return error.ReadonlyVariable;
        return self.setEnv(name, val);
    }

    // --- local scopes -------------------------------------------------------

    /// Pushes a scope for `local`. The function executor calls this on entry to
    /// a function body and `endScope` on the way out.
    pub fn beginScope(self: *Shell) !void {
        try self.scopes.append(self.gpa, .{});
    }

    /// Restores every binding the innermost scope shadowed.
    pub fn endScope(self: *Shell) void {
        if (self.scopes.items.len == 0) return;
        var scope = self.scopes.pop().?;
        while (scope.saved.pop()) |saved| {
            // The saved value is restored as it was, then its attributes.
            self.setAttrs(saved.name, .{}) catch {};
            if (saved.was_set) {
                self.setVar(saved.name, saved.previous) catch {};
            } else if (self.vars.fetchRemove(saved.name)) |kv| {
                self.gpa.free(kv.key);
                freeValue(self.gpa, kv.value);
            }
            self.setAttrs(saved.name, saved.attrs) catch {};
            if (saved.env_previous) |text| {
                self.setEnv(saved.name, text) catch {};
                self.gpa.free(text);
            } else if (self.env.fetchRemove(saved.name)) |kv| {
                self.gpa.free(kv.key);
                self.gpa.free(kv.value);
            }
            self.gpa.free(saved.name);
            freeValue(self.gpa, saved.previous);
        }
        scope.saved.deinit(self.gpa);
    }

    /// `local name=value`: remembers the enclosing binding, then assigns.
    pub fn setLocal(self: *Shell, name: []const u8, val: value.Value) !void {
        if (self.scopes.items.len != 0) try self.rememberLocal(name);
        try self.setVar(name, val);
    }

    fn rememberLocal(self: *Shell, name: []const u8) !void {
        const scope = &self.scopes.items[self.scopes.items.len - 1];
        for (scope.saved.items) |saved| {
            if (std.mem.eql(u8, saved.name, name)) return;
        }
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        const previous = self.vars.get(name);
        const copy = if (previous) |v| try cloneValue(self.gpa, v) else value.Value.none;
        errdefer if (previous != null) freeValue(self.gpa, copy);
        const env_copy: ?[]u8 = if (self.env.get(name)) |text| try self.gpa.dupe(u8, text) else null;
        errdefer if (env_copy) |text| self.gpa.free(text);
        try scope.saved.append(self.gpa, .{
            .name = owned,
            .was_set = previous != null,
            .previous = copy,
            .attrs = self.getAttrs(name),
            .env_previous = env_copy,
        });
        // A local starts without the attributes of the binding it shadows.
        try self.setAttrs(name, .{});
    }

    // --- traps --------------------------------------------------------------

    /// `id` is a signal number or one of `exit_trap`, `debug_trap`,
    /// `err_trap` and `return_trap`.
    pub fn setTrap(self: *Shell, id: u32, handler: []const u8) !void {
        if (id >= trap_count) return error.InvalidSignal;
        // Children reaped while no CHLD trap existed are not owed a run, as
        // in Bash, which only counts a child it reaps with a trap in place.
        if (id == @intFromEnum(linux.SIG.CHLD) and self.traps[id] == null) _ = proc.takeReapedCount();
        self.putTrap(id, try self.gpa.dupe(u8, handler));
    }

    pub fn getTrap(self: *const Shell, id: u32) ?[]const u8 {
        if (id >= trap_count) return null;
        return self.traps[id];
    }

    pub fn clearTrap(self: *Shell, id: u32) bool {
        const old = self.takeTrap(id) orelse return false;
        self.gpa.free(old);
        return true;
    }

    /// Removes a handler and hands its ownership to the caller.
    pub fn takeTrap(self: *Shell, id: u32) ?[]const u8 {
        if (id >= trap_count) return null;
        const old = self.traps[id];
        self.traps[id] = null;
        return old;
    }

    /// Installs a handler the shell's allocator already owns.
    pub fn putTrap(self: *Shell, id: u32, owned: []const u8) void {
        std.debug.assert(id < trap_count);
        if (self.traps[id]) |old| self.gpa.free(old);
        self.traps[id] = owned;
    }

    /// Runs handlers for signals caught since the last call. Safe to call
    /// between statements.
    pub fn runPendingTraps(self: *Shell) void {
        const bits = trap_pending.swap(0, .monotonic);
        if (bits == 0) return;
        var sig: u32 = 1;
        while (sig <= max_signal) : (sig += 1) {
            const bit: u6 = @intCast(sig - 1);
            if ((bits >> bit) & 1 == 0) continue;
            if (sig == @intFromEnum(linux.SIG.CHLD) and self.getTrap(sig) != null) {
                // Bash reaps every exited child in its SIGCHLD handler and
                // runs the trap once for each; here background children are
                // reaped now, and the kernel's coalesced signal is expanded
                // to one run per child reaped since the last run.
                //
                // The pending bit is cleared before each reap, so an exit that
                // lands after the bit was taken is reaped and counted here
                // and its own bit is dropped by the next round, not left to
                // run the fallback a second time for the same child. Traps
                // run only after the rounds, so a trap that starts children
                // cannot keep them going.
                var runs: u32 = 0;
                while (true) {
                    discardPendingSignal(sig);
                    self.reapJobs();
                    runs += proc.takeReapedCount();
                    if (!signalPending(sig)) break;
                }
                const late = proc.lateChildSignal();
                if (runs == 0 and !late) runs = 1;
                while (runs > 0) : (runs -= 1) strict.signalArrived(self, sig);
                continue;
            }
            strict.signalArrived(self, sig);
        }
    }

    // --- positional parameters ----------------------------------------------

    /// `set -- args`: replaces the positional parameters with copies the
    /// shell owns, so they outlive the command line that set them.
    pub fn setPositional(self: *Shell, args: []const []const u8) !void {
        const items = try self.gpa.alloc([]const u8, args.len);
        var copied: usize = 0;
        errdefer {
            for (items[0..copied]) |item| self.gpa.free(item);
            self.gpa.free(items);
        }
        for (args, 0..) |arg, index| {
            items[index] = try self.gpa.dupe(u8, arg);
            copied = index + 1;
        }
        self.freeOwnedPositional();
        self.positional_owned = items;
        self.positional = items;
    }

    pub const SavedPositional = struct {
        positional: []const []const u8,
        owned: ?[]const []const u8,
    };

    /// Gives a function call or `source` its own positional parameters.
    pub fn pushPositional(self: *Shell, args: []const []const u8) SavedPositional {
        const saved = SavedPositional{ .positional = self.positional, .owned = self.positional_owned };
        self.positional = args;
        self.positional_owned = null;
        return saved;
    }

    pub fn popPositional(self: *Shell, saved: SavedPositional) void {
        self.freeOwnedPositional();
        self.positional = saved.positional;
        self.positional_owned = saved.owned;
    }

    fn freeOwnedPositional(self: *Shell) void {
        const items = self.positional_owned orelse return;
        for (items) |item| self.gpa.free(item);
        self.gpa.free(items);
        self.positional_owned = null;
    }

    // --- directory stack ----------------------------------------------------

    /// `pushd <dir>`: remembers the current directory, then changes to `dir`.
    pub fn pushDir(self: *Shell, path: [:0]const u8) !bool {
        const previous = try self.currentDir(self.gpa);
        errdefer self.gpa.free(previous);
        if (!try self.setCwd(path)) {
            self.gpa.free(previous);
            return false;
        }
        if (self.dir_stack.items.len >= max_dirs) {
            const oldest = self.dir_stack.orderedRemove(self.dir_stack.items.len - 1);
            self.gpa.free(oldest);
        }
        try self.dir_stack.insert(self.gpa, 0, previous);
        return true;
    }

    /// `pushd` with no argument: swaps the current directory with the top.
    pub fn swapDirs(self: *Shell) !bool {
        if (self.dir_stack.items.len == 0) return false;
        const top = self.dir_stack.items[0];
        const z = try self.gpa.dupeZ(u8, top);
        defer self.gpa.free(z);
        const previous = try self.currentDir(self.gpa);
        errdefer self.gpa.free(previous);
        if (!try self.setCwd(z)) {
            self.gpa.free(previous);
            return false;
        }
        self.gpa.free(self.dir_stack.items[0]);
        self.dir_stack.items[0] = previous;
        return true;
    }

    /// `popd`: drops the top of the stack and changes to it.
    pub fn popDir(self: *Shell) !bool {
        if (self.dir_stack.items.len == 0) return false;
        const top = self.dir_stack.orderedRemove(0);
        defer self.gpa.free(top);
        const z = try self.gpa.dupeZ(u8, top);
        defer self.gpa.free(z);
        return self.setCwd(z);
    }

    /// Replaces a leading `$HOME` with `~`, for `dirs` and the prompt.
    pub fn shortenHome(self: *const Shell, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
        const home = self.getEnv("HOME") orelse return path;
        if (home.len == 0) return path;
        if (std.mem.eql(u8, path, home)) return "~";
        if (path.len > home.len and std.mem.startsWith(u8, path, home) and path[home.len] == '/') {
            return std.fmt.allocPrint(arena, "~{s}", .{path[home.len..]});
        }
        return path;
    }

    /// Variable names, for completion.
    pub fn varNames(self: *const Shell, out: *std.ArrayList([]const u8)) !void {
        var it = self.vars.iterator();
        while (it.next()) |entry| try out.append(self.gpa, entry.key_ptr.*);
    }

    // --- environment --------------------------------------------------------

    pub fn getEnv(self: *const Shell, name: []const u8) ?[]const u8 {
        return self.env.get(self.deref(name));
    }

    pub fn setEnv(self: *Shell, name_in: []const u8, val: []const u8) !void {
        const name = self.deref(name_in);
        const owned_val = try self.gpa.dupe(u8, val);
        errdefer self.gpa.free(owned_val);
        const gop = try self.env.getOrPut(name);
        if (gop.found_existing) {
            self.gpa.free(gop.value_ptr.*);
        } else {
            gop.key_ptr.* = try self.gpa.dupe(u8, name);
        }
        gop.value_ptr.* = owned_val;
    }

    pub fn unsetEnv(self: *Shell, name_in: []const u8) bool {
        const name = self.deref(name_in);
        if (self.env.fetchRemove(name)) |kv| {
            self.gpa.free(kv.key);
            self.gpa.free(kv.value);
            return true;
        }
        return false;
    }

    pub fn pathEnv(self: *const Shell) []const u8 {
        return self.env.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    }

    pub fn envNames(self: *const Shell, out: *std.ArrayList([]const u8)) !void {
        var it = self.env.iterator();
        while (it.next()) |entry| try out.append(self.gpa, entry.key_ptr.*);
    }

    /// Builds the `envp` array passed to children, including the functions
    /// marked by `export -f`.
    pub fn buildEnvp(self: *const Shell, arena: std.mem.Allocator) ![*:null]const ?[*:0]const u8 {
        const arr = try arena.alloc(?[*:0]const u8, self.env.count() + self.exported_funcs.count() + 1);
        var i: usize = 0;
        var it = self.env.iterator();
        while (it.next()) |entry| {
            const pair = try std.fmt.allocPrintSentinel(arena, "{s}={s}", .{
                entry.key_ptr.*,
                entry.value_ptr.*,
            }, 0);
            arr[i] = pair.ptr;
            i += 1;
        }
        var fit = self.exported_funcs.keyIterator();
        while (fit.next()) |name| {
            // Bash's `() { body; }` form; functions without one are not exported.
            const body = (try self.exportForm(arena, name.*)) orelse continue;
            const pair = try std.fmt.allocPrintSentinel(arena, "BASH_FUNC_{s}%%={s}", .{ name.*, body }, 0);
            arr[i] = pair.ptr;
            i += 1;
        }
        arr[i] = null;
        return @ptrCast(arr.ptr);
    }

    // --- functions and aliases ---------------------------------------------

    pub fn defineFunc(self: *Shell, name: []const u8, source: []const u8) !void {
        if (self.readonly_funcs.contains(name)) return error.ReadonlyFunction;
        const owned = try self.gpa.dupe(u8, source);
        errdefer self.gpa.free(owned);
        const gop = try self.funcs.getOrPut(name);
        if (gop.found_existing) {
            self.gpa.free(gop.value_ptr.*);
        } else {
            gop.key_ptr.* = try self.gpa.dupe(u8, name);
        }
        gop.value_ptr.* = owned;
    }

    /// `export -f` / `readonly -f`: the name of an existing function is added to `set`.
    fn markFunc(self: *Shell, set: *std.StringHashMap(void), name: []const u8) !void {
        if (set.contains(name)) return;
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        try set.put(owned, {});
    }

    pub fn exportFunc(self: *Shell, name: []const u8) !void {
        try self.markFunc(&self.exported_funcs, name);
    }

    pub fn unexportFunc(self: *Shell, name: []const u8) void {
        if (self.exported_funcs.fetchRemove(name)) |kv| self.gpa.free(kv.key);
    }

    pub fn readonlyFunc(self: *Shell, name: []const u8) !void {
        try self.markFunc(&self.readonly_funcs, name);
    }

    pub fn isFuncReadonly(self: *const Shell, name: []const u8) bool {
        return self.readonly_funcs.contains(name);
    }

    pub fn pushFrame(self: *Shell, name: []const u8, call_line: u32, file: []const u8) !void {
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        const owned_file = try self.gpa.dupe(u8, file);
        errdefer self.gpa.free(owned_file);
        try self.call_frames.append(self.gpa, .{ .name = owned, .call_line = call_line, .file = owned_file });
    }

    pub fn popFrame(self: *Shell) void {
        const frame = self.call_frames.pop() orelse return;
        self.gpa.free(frame.name);
        self.gpa.free(frame.file);
    }

    /// Records where a function was defined.
    pub fn setFuncFile(self: *Shell, name: []const u8, file: []const u8) !void {
        const owned = try self.gpa.dupe(u8, file);
        errdefer self.gpa.free(owned);
        const gop = try self.func_files.getOrPut(name);
        if (gop.found_existing) {
            self.gpa.free(gop.value_ptr.*);
        } else {
            gop.key_ptr.* = self.gpa.dupe(u8, name) catch |err| {
                self.func_files.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = owned;
    }

    pub fn getFuncFile(self: *const Shell, name: []const u8) []const u8 {
        return self.func_files.get(name) orelse "";
    }

    /// Whether a history entry is the one made for the command line being run
    /// right now, by identity: an identical earlier entry does not count.
    pub fn isEnteredLine(self: *const Shell, entry: []const u8) bool {
        return self.entered_entry.len != 0 and entry.ptr == self.entered_entry.ptr and entry.len == self.entered_entry.len;
    }

    /// The function as `() { ... }` for `BASH_FUNC_name%%`, or null for a
    /// declaration that has no such form (named parameters).
    pub fn exportForm(self: *const Shell, arena: std.mem.Allocator, name: []const u8) !?[]const u8 {
        const source = self.funcs.get(name) orelse return null;
        var rest: []const u8 = std.mem.trim(u8, source, " \t\r\n");
        inline for (.{ "function", "fn" }) |keyword| {
            if (std.mem.startsWith(u8, rest, keyword) and rest.len > keyword.len and (rest[keyword.len] == ' ' or rest[keyword.len] == '\t')) {
                rest = std.mem.trimStart(u8, rest[keyword.len..], " \t");
                break;
            }
        }
        if (!std.mem.startsWith(u8, rest, name)) return null;
        rest = std.mem.trimStart(u8, rest[name.len..], " \t");
        if (std.mem.startsWith(u8, rest, "()")) return rest;
        if (std.mem.startsWith(u8, rest, "{")) return try std.fmt.allocPrint(arena, "() {s}", .{rest});
        return null;
    }

    pub fn getFunc(self: *const Shell, name: []const u8) ?[]const u8 {
        return self.funcs.get(name);
    }

    pub fn setFuncLine(self: *Shell, name: []const u8, line: u32) !void {
        const gop = try self.func_lines.getOrPut(name);
        if (!gop.found_existing) {
            gop.key_ptr.* = self.gpa.dupe(u8, name) catch |err| {
                self.func_lines.removeByPtr(gop.key_ptr);
                return err;
            };
        }
        gop.value_ptr.* = line;
    }

    /// Line a function's definition starts on; 1 when it is not known.
    pub fn getFuncLine(self: *const Shell, name: []const u8) u32 {
        const line = self.func_lines.get(name) orelse 0;
        return if (line == 0) 1 else line;
    }

    pub fn setAlias(self: *Shell, name: []const u8, val: []const u8) !void {
        const owned = try self.gpa.dupe(u8, val);
        errdefer self.gpa.free(owned);
        const gop = try self.aliases.getOrPut(name);
        if (gop.found_existing) {
            self.gpa.free(gop.value_ptr.*);
        } else {
            gop.key_ptr.* = try self.gpa.dupe(u8, name);
        }
        gop.value_ptr.* = owned;
    }

    pub fn getAlias(self: *const Shell, name: []const u8) ?[]const u8 {
        return self.aliases.get(name);
    }

    pub fn setAbbr(self: *Shell, name: []const u8, val: []const u8) !void {
        const owned = try self.gpa.dupe(u8, val);
        errdefer self.gpa.free(owned);
        const gop = try self.abbrs.getOrPut(name);
        if (gop.found_existing) {
            self.gpa.free(gop.value_ptr.*);
        } else {
            gop.key_ptr.* = self.gpa.dupe(u8, name) catch |err| {
                _ = self.abbrs.remove(name);
                return err;
            };
        }
        gop.value_ptr.* = owned;
    }

    pub fn getAbbr(self: *const Shell, name: []const u8) ?[]const u8 {
        return self.abbrs.get(name);
    }

    pub fn eraseAbbr(self: *Shell, name: []const u8) bool {
        const kv = self.abbrs.fetchRemove(name) orelse return false;
        self.gpa.free(kv.key);
        self.gpa.free(kv.value);
        return true;
    }

    // --- working directory --------------------------------------------------
    //
    // `cwd` (and `PWD`) is the logical working directory: like bash, it keeps
    // the symlinks a path came through, so it can differ from `getcwd`.

    /// Re-reads the process working directory and keeps `PWD` in sync.
    pub fn updateCwd(self: *Shell) !void {
        const cwd = (try fs.getCwd(self.gpa)) orelse return;
        self.gpa.free(self.cwd);
        self.cwd = cwd;
        try self.setEnv("PWD", cwd);
    }

    /// Changes directory the way `cd` does and returns the `chdir` error.
    /// Logical by default: `path` is resolved against `cwd` as text, so `..`
    /// drops the last component even after following a symlink. `physical`
    /// (`cd -P`) resolves symlinks and takes `PWD` from `getcwd`. On success
    /// `OLDPWD` holds the previous directory.
    pub fn changeDir(self: *Shell, path: []const u8, physical: bool) !linux.E {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const previous = try self.currentDir(arena);

        if (!physical) {
            if (try self.logicalPath(arena, path)) |logical| {
                if (chdirError(try arena.dupeZ(u8, logical)) == .SUCCESS) {
                    try self.setLogicalCwd(logical);
                    try self.setEnv("OLDPWD", previous);
                    return .SUCCESS;
                }
            }
        }
        // `-P`, or the logical path did not work out: bash then tries the
        // path as given.
        const err = chdirError(try arena.dupeZ(u8, path));
        if (err != .SUCCESS) return err;
        try self.updateCwd();
        try self.setEnv("OLDPWD", previous);
        return .SUCCESS;
    }

    pub fn setCwd(self: *Shell, path: [:0]const u8) !bool {
        return try self.changeDir(path, false) == .SUCCESS;
    }

    /// The logical working directory, or `getcwd` when `cwd` is not absolute
    /// (a bare test shell).
    fn currentDir(self: *const Shell, allocator: std.mem.Allocator) ![]const u8 {
        if (self.cwd.len != 0 and self.cwd[0] == '/') return allocator.dupe(u8, self.cwd);
        return (try fs.getCwd(allocator)) orelse try allocator.dupe(u8, self.cwd);
    }

    fn setLogicalCwd(self: *Shell, path: []const u8) !void {
        const owned = try self.gpa.dupe(u8, path);
        self.gpa.free(self.cwd);
        self.cwd = owned;
        try self.setEnv("PWD", owned);
    }

    /// `path` resolved against the logical working directory without reading
    /// symlinks: empty and `.` components drop and `..` removes the component
    /// before it. Null when that component is not a directory, where bash
    /// refuses the logical path (`cd missing/..` fails).
    pub fn logicalPath(self: *const Shell, arena: std.mem.Allocator, path: []const u8) !?[]const u8 {
        var out: std.ArrayList(u8) = .empty;
        if (path.len == 0 or path[0] != '/') {
            const base = try self.currentDir(arena);
            if (base.len == 0 or base[0] != '/') return null;
            try out.appendSlice(arena, std.mem.trimEnd(u8, base, "/"));
        }
        var it = std.mem.splitScalar(u8, path, '/');
        while (it.next()) |part| {
            if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
            if (std.mem.eql(u8, part, "..")) {
                const here = if (out.items.len == 0) "/" else out.items;
                if (!fs.isDir(try arena.dupeZ(u8, here))) return null;
                out.shrinkRetainingCapacity(std.mem.lastIndexOfScalar(u8, out.items, '/') orelse 0);
                continue;
            }
            try out.append(arena, '/');
            try out.appendSlice(arena, part);
        }
        if (out.items.len == 0) return "/";
        return out.items;
    }

    /// `~/src` -> `<HOME>/src`, leaving other paths untouched.
    pub fn tildeExpand(self: *const Shell, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
        if (path.len == 0 or path[0] != '~') return path;
        if (path.len == 1 or path[1] == '/') {
            const home = self.getEnv("HOME") orelse return path;
            if (path.len == 1) return home;
            return std.fmt.allocPrint(arena, "{s}{s}", .{ home, path[1..] });
        }
        return path;
    }

    /// The path shown in the prompt, with `$HOME` collapsed to `~`.
    pub fn shortCwd(self: *const Shell, arena: std.mem.Allocator) ![]const u8 {
        const cwd = self.cwd;
        const home = self.getEnv("HOME");

        // Prefer `~` for the home directory or anything beneath it.
        if (home) |h| {
            if (cwd.len == h.len and std.mem.eql(u8, cwd, h)) return arena.dupe(u8, "~");
            if (cwd.len > h.len and std.mem.startsWith(u8, cwd, h) and cwd[h.len] == '/') {
                return std.fmt.allocPrint(arena, "~{s}", .{cwd[h.len..]});
            }
        }

        // Otherwise show the trailing components when the path is deep.
        const parts = [_][]const u8{ "/", "tmp", "usr", "var", "opt", "home", "dev", "etc" };
        for (parts) |p| {
            if (cwd.len == p.len + 1 and cwd[0] == '/' and std.mem.eql(u8, cwd[1..], p)) {
                return std.fmt.allocPrint(arena, "/{s}", .{p});
            }
        }

        var depth: usize = 0;
        for (cwd) |c| {
            if (c == '/') depth += 1;
        }
        if (depth >= 3) {
            const last = std.mem.lastIndexOfScalar(u8, cwd, '/').?;
            const prev = std.mem.lastIndexOfScalar(u8, cwd[0..last], '/') orelse 0;
            return std.fmt.allocPrint(arena, "…{s}", .{cwd[prev..]});
        }
        return arena.dupe(u8, cwd);
    }

    /// Name of the current git branch, or null when not inside a repository.
    /// Reads `.git/HEAD` directly so no `git` process is needed.
    pub fn gitBranch(self: *const Shell, arena: std.mem.Allocator) !?[]const u8 {
        var current: []const u8 = self.cwd;

        var levels: usize = 0;
        while (levels < 32) : (levels += 1) {
            const head = (try readGitHead(arena, current)) orelse {
                // `dirname` returns a prefix of its argument, so no copy is needed.
                const parent = std.fs.path.dirname(current) orelse return null;
                if (parent.len == 0 or std.mem.eql(u8, parent, current)) return null;
                current = parent;
                continue;
            };
            const trimmed = std.mem.trim(u8, head, " \t\r\n");
            const prefix = "ref: refs/heads/";
            if (std.mem.startsWith(u8, trimmed, prefix)) {
                return try arena.dupe(u8, trimmed[prefix.len..]);
            }
            if (trimmed.len >= 7) return try arena.dupe(u8, trimmed[0..7]);
            return null;
        }
        return null;
    }

    // --- job control --------------------------------------------------------

    /// Puts the shell in its own process group and takes over the terminal.
    pub fn setupJobControl(self: *Shell, tty_fd: i32) void {
        if (!sys.isTty(tty_fd)) return;
        self.tty_fd = tty_fd;
        self.job_control = true;

        while (true) {
            const fg = sys.tcgetpgrp(tty_fd) orelse break;
            const mine = sys.getpgid(0) orelse break;
            if (fg == mine) break;
            proc.signalGroup(mine, .TTOU);
        }
    }

    /// After a foreground job, as Bash's `wait_for`: a job that stopped or
    /// died of a signal (an editor on Ctrl-Z, `stty raw` then `kill -9`)
    /// may have left the terminal raw, so the saved modes go back; one that
    /// exited normally changed them on purpose (`stty -echo`), so they are
    /// read again and kept. `fg` does not give a job back its own modes,
    /// as in Bash: the program sets them again on SIGCONT.
    fn settleTerminalModes(self: *Shell, job: *const jobs.Job, abnormal: bool) void {
        if (!self.interactive or !self.job_control or self.tty_fd < 0 or !job.foreground) return;
        if (abnormal) {
            if (self.tty_modes) |modes| sys.tcsetattr(self.tty_fd, modes);
        } else {
            self.tty_modes = sys.tcgetattr(self.tty_fd);
        }
    }

    pub fn giveTerminal(self: *Shell, pgid: i32) void {
        if (!self.job_control or self.tty_fd < 0) return;
        sys.tcsetpgrp(self.tty_fd, pgid);
    }

    pub fn takeTerminal(self: *Shell) void {
        if (!self.job_control or self.tty_fd < 0) return;
        sys.tcsetpgrp(self.tty_fd, self.shell_pgid);
    }

    pub const WaitOutcome = struct {
        status: u8,
        signal: ?u32 = null,
        stopped: bool = false,
        stopped_signal: ?u32 = null,
    };

    /// Waits for every process in a foreground job, handing it the terminal
    /// first. Pids are zeroed as they are reaped, so a stopped job can be
    /// resumed without losing track of the survivors. `wait`, `fg`,
    /// `command NAME` and `parallel` use it.
    pub fn waitForeground(self: *Shell, job: *jobs.Job) WaitOutcome {
        return self.waitJob(job, null);
    }

    /// `waitForeground` that also records each process's status, in pipeline
    /// order, for PIPESTATUS and `set -o pipefail`.
    pub fn waitForegroundStages(self: *Shell, job: *jobs.Job, statuses: ?[]u8) WaitOutcome {
        return self.waitJob(job, statuses);
    }

    /// The `waitpid` flags that ask for stop reports. Only a shell with job
    /// control asks, as in Bash: without it (a script, `-c`, a subshell, a
    /// `parallel` worker) a stopped child just stays stopped and is waited
    /// on until it exits, so `kill -CONT` lets it finish with its own status.
    /// Reporting the stop would also make this process SIGSTOP a group it
    /// shares with an interactive shell, stopping the job again right after
    /// that shell's `fg` sent SIGCONT.
    fn stopReports(self: *const Shell) u32 {
        return if (self.job_control) linux.W.UNTRACED else 0;
    }

    /// Reads the terminal's modes once, while the shell still owns it in its
    /// cooked state. Call this before a foreground job launches: a child that
    /// runs `stty raw` and dies at once would otherwise be snapshotted raw.
    pub fn captureTerminalModes(self: *Shell) void {
        if (self.tty_modes == null and self.interactive and self.job_control and self.tty_fd >= 0) {
            self.tty_modes = sys.tcgetattr(self.tty_fd);
        }
    }

    fn waitJob(self: *Shell, job: *jobs.Job, statuses: ?[]u8) WaitOutcome {
        // The first foreground job finds the terminal as the shell started
        // with it (the editor has left raw mode), which Bash reads when job
        // control starts.
        if (job.foreground) self.captureTerminalModes();
        self.giveTerminal(job.pgid);

        var last_status: u8 = job.status;
        var last_signal: ?u32 = job.signal;
        var stopped_signal: ?u32 = null;
        // Any process of the job, not just the last, as Bash's
        // `job_signal_status`.
        var signaled = false;
        const wait_flags = self.stopReports();
        // With `set -b` the wait also wakes for the other jobs, so one that
        // finishes meanwhile is reported at once, as Bash does.
        var watching = self.notifiesAtOnce();
        if (watching) self.reportCollected(job);

        while (true) {
            var reaped_any = false;
            const flags = wait_flags | @as(u32, if (watching) linux.W.NOHANG else 0);
            for (job.pids, 0..) |pid, idx| {
                if (pid == 0) continue;
                const st = takeForegroundExit(job, idx, flags) orelse continue;
                reaped_any = true;
                switch (st.kind) {
                    .exited, .signaled => {
                        if (st.kind == .signaled) signaled = true;
                        if (idx + 1 == job.pids.len) {
                            last_status = st.exitCode();
                            last_signal = if (st.kind == .signaled) st.sig else null;
                        }
                        if (statuses) |out| {
                            if (idx < out.len) out[idx] = st.exitCode();
                        }
                        endProcess(job, idx, st);
                    },
                    .stopped => {
                        stopped_signal = st.sig;
                    },
                    .continued => {},
                }
                break;
            }

            if (stopped_signal) |sig| {
                // Stop the rest of the pipeline too, so the job is coherent.
                proc.signalGroup(job.pgid, .STOP);
                self.takeTerminal();
                self.settleTerminalModes(job, true);
                const status = 128 +% @as(u8, @intCast(@min(sig, 127)));
                if (statuses) |out| {
                    for (job.pids, 0..) |pid, idx| {
                        if (pid != 0 and idx < out.len) out[idx] = status;
                    }
                }
                return .{
                    .status = status,
                    .stopped = true,
                    .stopped_signal = sig,
                };
            }

            if (!reaped_any) {
                var all_gone = true;
                for (job.pids) |pid| {
                    if (pid != 0) {
                        all_gone = false;
                        break;
                    }
                }
                if (all_gone) break;
                if (watching) watching = self.awaitChildEvent(job);
            }
        }

        self.takeTerminal();
        self.settleTerminalModes(job, signaled);
        // Bash reaps every finished child while it waits for a foreground
        // one, so a coprocess that exited meanwhile loses its variables here.
        // The sweep of reported jobs waits for the caller: dropping a job
        // here would move `job` in the table under it.
        if (self.coproc_list.items.len != 0) self.reapJobs();
        self.notifyKilledJobs();
        // Ctrl-C reached the job, not the shell; stop the command line too,
        // unless the user trapped SIGINT.
        if (self.interactive and last_signal == @intFromEnum(linux.SIG.INT) and self.getTrap(@intFromEnum(linux.SIG.INT)) == null) {
            self.interrupted = true;
        }
        return .{ .status = last_status, .signal = last_signal };
    }

    /// Copies well-known shell variables into `config`. Called after the
    /// configuration file runs and after every interactive command, so
    /// `let autosuggest = false` takes effect immediately.
    pub fn applyConfig(self: *Shell) void {
        // A colour variable that is unset (or `unset` later) falls back to the
        // built-in colour, so every slot is cleared before the loop sets the
        // ones that still have a value.
        inline for (@typeInfo(@TypeOf(self.config.theme)).@"struct".fields) |f| {
            @field(self.config.theme, f.name).len = 0;
        }
        // Likewise a prompt that is no longer set falls back to the built-in.
        self.setPromptCopy("");
        // Every other setting too: one that was unset (or `let` away) must
        // not keep its old value.
        const defaults: Config = .{};
        inline for (@typeInfo(Config).@"struct".fields) |f| {
            if (comptime !std.mem.eql(u8, f.name, "prompt") and !std.mem.eql(u8, f.name, "theme")) {
                @field(self.config, f.name) = @field(defaults, f.name);
            }
        }
        self.hist.limit = defaults.history_limit;
        inline for (settings.all) |s| {
            if (self.getVar(s.name())) |v| self.applySetting(s.id, v);
        }
    }

    fn setPromptCopy(self: *Shell, text: []const u8) void {
        if (std.mem.eql(u8, self.config.prompt, text)) return;
        const copy: []u8 = if (text.len == 0) &.{} else self.gpa.dupe(u8, text) catch return;
        if (self.prompt_owned.len != 0) self.gpa.free(self.prompt_owned);
        self.prompt_owned = copy;
        self.config.prompt = copy;
    }

    /// One arm per setting in `settings.zig`; the switch is exhaustive, so a
    /// new setting cannot be added without its reader.
    fn applySetting(self: *Shell, id: settings.Id, v: value.Value) void {
        switch (id) {
            .prompt => {
                // A copy, not the variable's own string: a universal refresh
                // or an `unset` frees that one while the editor still holds
                // `config.prompt`.
                if (std.meta.activeTag(v) == .string) self.setPromptCopy(v.string);
            },
            .git_prompt => self.config.git_prompt = settingBool(v, self.config.git_prompt),
            .autosuggest => self.config.autosuggest = settingBool(v, self.config.autosuggest),
            .suggest => {
                const recent = std.meta.activeTag(v) == .string and std.mem.eql(u8, v.string, "recent");
                self.config.suggest = if (recent) .recent else .context;
            },
            .highlight => self.config.highlight = settingBool(v, self.config.highlight),
            .completion => self.config.completion = settingBool(v, self.config.completion),
            .autocomplete => {
                self.config.autocomplete = switch (v) {
                    .boolean => |b| if (b) .always else .tab,
                    .string => |text| settings.AutoMode.parse(text) orelse .auto,
                    else => if (v.truthy()) .always else .tab,
                };
            },
            .autocomplete_rows => {
                if (v.asInt()) |n| {
                    if (n > 0) self.config.autocomplete_rows = @intCast(@min(n, 100));
                }
            },
            .node_bin => self.config.node_bin = settingBool(v, self.config.node_bin),
            .node_switch => self.config.node_switch = settingBool(v, self.config.node_switch),
            .recovery_hints => self.config.recovery_hints = settingBool(v, self.config.recovery_hints),
            .python_venv => self.config.python_venv = settingBool(v, self.config.python_venv),
            .workspace_exec => self.config.workspace_exec = settingBool(v, self.config.workspace_exec),
            .history_limit => {
                if (v.asInt()) |n| {
                    if (n > 0) {
                        self.config.history_limit = @intCast(n);
                        self.hist.limit = @intCast(n);
                    }
                }
            },
            .color_command => setColor(&self.config.theme.command, v),
            .color_error => setColor(&self.config.theme.@"error", v),
            .color_param => setColor(&self.config.theme.param, v),
            .color_quote => setColor(&self.config.theme.quote, v),
            .color_operator => setColor(&self.config.theme.operator, v),
            .color_comment => setColor(&self.config.theme.comment, v),
            .color_suggestion => setColor(&self.config.theme.suggestion, v),
            .color_path => setColor(&self.config.theme.path, v),
        }
    }

    /// A boolean setting: a real boolean, or the strings Bash-style scripts
    /// write for one. Anything else (a non-empty "banana") keeps `fallback`
    /// rather than counting as true, so `"false"` is false.
    fn settingBool(v: value.Value, fallback: bool) bool {
        switch (v) {
            .boolean => |b| return b,
            .int => |i| return switch (i) {
                0 => false,
                1 => true,
                else => fallback,
            },
            .string => |text| {
                const on = [_][]const u8{ "true", "1", "yes", "on" };
                const off = [_][]const u8{ "false", "0", "no", "off" };
                for (on) |w| if (std.ascii.eqlIgnoreCase(text, w)) return true;
                for (off) |w| if (std.ascii.eqlIgnoreCase(text, w)) return false;
                return fallback;
            },
            else => return fallback,
        }
    }

    fn setColor(slot: anytype, v: value.Value) void {
        if (std.meta.activeTag(v) == .string) slot.set(v.string);
    }

    /// Reaps finished and stopped background jobs without blocking.
    pub fn reapJobs(self: *Shell) void {
        self.reapJobStates(false);
        self.forgetFinishedCoprocs();
        self.reapDisowned();
    }

    /// Reaps the processes of disowned jobs that have exited, as Bash does.
    fn reapDisowned(self: *Shell) void {
        const list = &self.jobs.disowned;
        var i: usize = 0;
        while (i < list.items.len) {
            const pid = list.items[i];
            var wstatus: u32 = 0;
            const rc = linux.waitpid(pid, &wstatus, linux.W.NOHANG);
            switch (linux.errno(rc)) {
                .INTR => continue,
                .SUCCESS => {
                    if (rc == 0) {
                        i += 1;
                        continue;
                    }
                    // Bash runs the CHLD trap for this exit too.
                    proc.countReaped(proc.decode(wstatus));
                    // Bash keeps no status for a disowned job: `wait $pid`
                    // reports 0, as it does while the process still runs.
                    self.jobs.rememberPid(pid, 0);
                },
                // Reaped elsewhere (`wait $pid`) or not ours any more.
                else => {},
            }
            _ = list.swapRemove(i);
        }
    }

    /// `reapJobs` without the coprocess cleanup, optionally leaving the
    /// foreground job to its own wait.
    fn reapJobStates(self: *Shell, skip_foreground: bool) void {
        for (self.jobs.jobs.items) |*job| {
            if (job.state == .done or (skip_foreground and job.foreground)) continue;
            self.reapJobState(job);
        }
    }

    /// Collects whatever `job`'s processes have to report, without blocking.
    fn reapJobState(self: *Shell, job: *jobs.Job) void {
        var any_stopped = false;

        for (job.pids, 0..) |pid, idx| {
            if (pid == 0) continue;
            const st = takeExit(job, idx, linux.W.NOHANG | self.stopReports()) orelse continue;
            switch (st.kind) {
                .exited, .signaled => endProcess(job, idx, st),
                .stopped => {
                    any_stopped = true;
                    job.signal = st.sig;
                },
                .continued => {},
            }
        }

        var all_gone = true;
        for (job.pids) |pid| {
            if (pid != 0) {
                all_gone = false;
                break;
            }
        }
        if (all_gone) {
            job.state = .done;
        } else if (any_stopped and job.state != .stopped) {
            self.jobs.markStopped(job);
        }
    }

    /// A shell without a terminal tells about a background job a signal
    /// killed after its next foreground wait, as Bash's
    /// `notify_of_job_status` does: `NAME: line N: 4242 Killed  sleep 5`.
    /// The job is then marked reported, so it leaves the table at the next
    /// sweep. Jobs that ended normally stay unreported, as in Bash.
    pub fn notifyKilledJobs(self: *Shell) void {
        if (self.interactive or self.final_exec or self.quiet_notices or self.jobs.count() == 0) return;
        self.reapJobStates(true);
        for (self.jobs.jobs.items) |*job| {
            if (job.foreground or job.state != .done or job.notified or job.signal == null) continue;
            self.reportKilled(job);
        }
    }

    /// Reports one finished background job a signal killed, in a shell
    /// without a terminal, and marks it reported. Bash says nothing for
    /// SIGINT, SIGPIPE and SIGTERM, nor for a signal the shell traps.
    pub fn reportKilled(self: *Shell, job: *jobs.Job) void {
        if (self.interactive) return;
        const sig = job.signal orelse return;
        job.notified = true;
        if (self.quiet_notices) return;
        if (sig == 2 or sig == 13 or sig == 15 or self.getTrap(sig) != null) return;
        self.writeKilledNotice(job);
    }

    /// Tells how a foreground job a signal killed ended, before it leaves
    /// the table. Bash prints the bare signal name interactively, and for
    /// SIGTERM or a trapped signal in a script; otherwise a script gets the
    /// `NAME: line N: 4242 Killed  cmd` notice. SIGINT and SIGPIPE are
    /// silent.
    pub fn reportForegroundSignal(self: *Shell, job: *jobs.Job) void {
        const sig = job.signal orelse return;
        job.state = .done;
        // Bash exec'd this command, so its own parent reports the signal.
        if (sig == 2 or sig == 13 or self.final_exec or self.quiet_notices) return;
        if (self.interactive or sig == 15 or self.getTrap(sig) != null) {
            var buf: [64]u8 = undefined;
            const core: []const u8 = if (job.core) " (core dumped)" else "";
            const line = std.fmt.bufPrint(&buf, "{s}{s}\n", .{ jobs.signalDescription(sig), core }) catch return;
            sys.writeStr(self.default_err, line);
            return;
        }
        self.writeKilledNotice(job);
    }

    /// True when an EXIT, ERR, DEBUG or RETURN trap is set: a nested subshell
    /// then needs its own process boundary, which drops those traps.
    pub fn hasScopedTraps(self: *const Shell) bool {
        return self.traps[exit_trap] != null or self.traps[err_trap] != null or
            self.traps[debug_trap] != null or self.traps[return_trap] != null;
    }

    /// True when the external command `stage`, the last command of `-c`
    /// (`exec_candidate`), may replace the shell, as Bash decides in
    /// `should_suppress_fork` once the command runs: no EXIT or ERR trap,
    /// even an ignoring one, and no signal with a handler (a signal
    /// `trap ''` ignores stays ignored across `execve`). The command must
    /// run on the shell's own descriptors, as it has no redirections.
    /// True when an asynchronous command with `redirects` keeps the shell's
    /// standard input: job control is on, or the input is already a pipe or
    /// a redirection (`{ cmd & } <file`, `cmd <file &`). Otherwise it reads
    /// /dev/null, as POSIX asks and Bash does.
    pub fn asyncKeepsStdin(self: *const Shell, redirects: []const proc.Redirection) bool {
        if (self.job_control or self.options.monitor) return true;
        return self.stdinRedirected(redirects);
    }

    /// Whether standard input, after `redirects`, differs from the input the
    /// shell itself started with. A simple command's own redirection
    /// (`f <file`, `eval 'cat &' <file`) sets `default_in` but does not
    /// count, as in Bash, where only a compound command's redirection sets
    /// `stdin_redir`: an asynchronous command inside `f` reads /dev/null and
    /// leaves the file to `f`'s foreground readers.
    pub fn stdinRedirected(self: *const Shell, redirects: []const proc.Redirection) bool {
        if (self.stdin_redirected) return true;
        for (redirects) |redirect| {
            if (redirect.target == 0) return true;
        }
        return false;
    }

    pub fn mayExecInPlace(self: *const Shell, stage: proc.Stage) bool {
        if (!self.exec_candidate) return false;
        // Bash execs even with background jobs still running, which leaves
        // them to a program that will never reap them: they stay zombies
        // once they exit. Keeping the fork lets this shell reap them.
        if (self.jobs.hasLiveProcesses()) return false;
        if (stage.exec == null or stage.child_fn != null) return false;
        if (stage.redirects.len != 0 and !self.subshell_process) return false;
        if (stage.stdio.in != 0 or stage.stdio.out != 1 or stage.stdio.err != 2) return false;
        if (self.traps[exit_trap] != null or self.traps[err_trap] != null) return false;
        for (self.traps[1 .. max_signal + 1]) |trap| {
            if (trap != null and trap.?.len != 0) return false;
        }
        return true;
    }

    /// Bash execs the last command of `-c` when it is an external one: the
    /// program takes over the shell's process, so its parent sees its exit
    /// or signal directly and its `$PPID` is the shell's parent. Returns
    /// only when `execve` fails, with the status a child would have had.
    pub fn execInPlace(self: *Shell, stage: proc.Stage) u8 {
        self.final_exec = true;
        return proc.execInPlace(stage);
    }

    /// A script or `-c` text has run to its end: Bash reads past its last
    /// line, so a pending notice names the line after it.
    /// `exit` ends the shell without reading on, so it reports nothing.
    pub fn notifyAtEnd(self: *Shell, text: []const u8) void {
        if (self.should_exit) return;
        var lines: usize = std.mem.count(u8, text, "\n");
        if (text.len != 0 and text[text.len - 1] != '\n') lines += 1;
        self.current_line = @intCast(@min(lines + 1, std.math.maxInt(u32)));
        self.notice_line = self.current_line;
        self.notifyKilledJobs();
    }

    fn writeKilledNotice(self: *Shell, job: *const jobs.Job) void {
        var buf: [4096]u8 = undefined;
        var name = if (self.script_name.len != 0) self.script_name else "wsh";
        // A function a `-c` text defines has no source file, and Bash names
        // it `environment` while one runs.
        if (self.command_string and self.call_depth > 0) name = "environment";
        // Bash does not print `0` for a line number.
        const prefix = std.fmt.bufPrint(&buf, "{s}: line {d}: ", .{ name, @max(if (self.notice_line != 0) self.notice_line else self.current_line, 1) }) catch return;
        const line = jobs.formatJob(buf[prefix.len..], job, ' ', .notice);
        sys.writeStr(self.default_err, buf[0 .. prefix.len + line.len]);
    }

    /// Takes the kernel's exit status of background processes that have
    /// finished, so they do not stay zombies, but leaves the jobs as they
    /// were: the status waits in `Job.exits` until `reapJobs` or a wait
    /// applies it. Bash reaps in its SIGCHLD handler the same way and only
    /// marks a job done, reports it and unsets a coprocess's variables at its
    /// own later points, which stay where they are. Called before forks.
    pub fn collectExits(self: *Shell) void {
        self.reapDisowned();
        for (self.jobs.jobs.items) |*job| {
            if (job.state == .done or job.foreground or job.exits.len != job.pids.len) continue;
            for (job.pids, job.exits) |pid, *slot| {
                if (pid == 0 or slot.* != null) continue;
                // No stop or continue reports: those stay for `reapJobs`.
                const st = proc.waitPid(pid, linux.W.NOHANG) orelse continue;
                slot.* = .{ .status = st.exitCode(), .signal = if (st.kind == .signaled) st.sig else null, .core = st.core };
            }
        }
    }

    /// Records that `job.pids[idx]` ended: the job's status when it is the
    /// last process, and the process's own end for the long listings.
    fn endProcess(job: *jobs.Job, idx: usize, st: proc.Status) void {
        const signal: ?u32 = if (st.kind == .signaled) st.sig else null;
        if (idx + 1 == job.pids.len) {
            job.status = st.exitCode();
            job.signal = signal;
            job.core = st.core;
        }
        if (idx < job.exits.len) job.exits[idx] = .{ .status = st.exitCode(), .signal = signal, .core = st.core };
        job.pids[idx] = 0;
    }

    /// The status of `job.pids[idx]`: the exit `collectExits` kept, else
    /// what `waitpid` with `flags` returns.
    fn takeExit(job: *jobs.Job, idx: usize, flags: u32) ?proc.Status {
        if (idx < job.exits.len) {
            if (job.exits[idx]) |kept| {
                job.exits[idx] = null;
                if (kept.signal) |sig| return .{ .kind = .signaled, .sig = sig, .core = kept.core };
                return .{ .kind = .exited, .code = kept.status };
            }
        }
        return proc.waitPid(job.pids[idx], flags);
    }

    /// `takeExit` for the foreground job this process just started: a
    /// process the kernel already reaped counts as gone rather than as
    /// still running, or the wait would never end.
    fn takeForegroundExit(job: *jobs.Job, idx: usize, flags: u32) ?proc.Status {
        if (idx < job.exits.len and job.exits[idx] != null) return takeExit(job, idx, flags);
        return proc.waitOwnChild(job.pids[idx], flags);
    }

    /// An exit `collectExits` kept, as the event `waitpid(-1)` would give.
    fn takeAnyExit(self: *Shell) ?proc.ChildEvent {
        for (self.jobs.jobs.items) |*job| {
            if (job.exits.len != job.pids.len) continue;
            for (job.exits, 0..) |slot, idx| {
                if (slot == null or job.pids[idx] == 0) continue;
                const pid = job.pids[idx];
                return .{ .pid = pid, .status = takeExit(job, idx, 0).? };
            }
        }
        return null;
    }

    /// With `-c` and no job control (`set -m`), Bash drops a finished job
    /// from the table as soon as it is reaped, so `jobs`, `wait %N` and
    /// `kill %N` no longer find it (a script file keeps it until it has been
    /// reported). `wait $pid` still reports its remembered status. This reaps
    /// and drops; the job builtins call it first, and pipelines and `$(...)`
    /// call it before forking, since a forked stage cannot reap the shell's
    /// children and would still see the finished jobs as running. Any other
    /// shell only collects the exits there (`collectExits`).
    pub fn reapForCommandString(self: *Shell) void {
        self.reapDisowned();
        if (self.jobs.count() == 0) return;
        if (!self.command_string or self.interactive or self.job_control) return self.collectExits();
        self.reapJobs();
        // A job a signal killed stays until its notice is printed.
        for (self.jobs.jobs.items) |*job| {
            if (job.state == .done and job.signal == null) job.notified = true;
        }
        self.jobs.sweep(self.gpa);
    }

    /// A coprocess that has exited loses its `NAME` and `NAME_PID` variables
    /// and the shell's ends of its pipes, as in Bash.
    pub fn forgetFinishedCoprocs(self: *Shell) void {
        var i: usize = 0;
        while (i < self.coproc_list.items.len) {
            const entry = self.coproc_list.items[i];
            if (self.coprocAlive(entry.pid)) {
                i += 1;
                continue;
            }
            _ = self.coproc_list.orderedRemove(i);
            defer self.gpa.free(entry.name);
            var buf: [256]u8 = undefined;
            const pid_name = std.fmt.bufPrint(&buf, "{s}_PID", .{entry.name}) catch continue;
            // A newer coprocess under the same name owns the variables now.
            const current = (self.vars.get(pid_name) orelse continue).asInt() orelse continue;
            if (current != entry.pid) continue;
            if (self.vars.get(entry.name)) |ends| switch (ends) {
                .list => |items| for (items) |item| {
                    const number = item.asInt() orelse continue;
                    if (number > 2) sys.closeFd(@intCast(number));
                },
                else => {},
            };
            _ = self.unsetVar(entry.name);
            _ = self.unsetVar(pid_name);
        }
    }

    /// Reaps finished jobs when a coprocess is running, so an exited one
    /// drops its variables. Callers pick the points where Bash reaps. A
    /// script also drops the jobs `wait %N` has reported here, as Bash's
    /// `cleanup_dead_jobs` does, so they stay findable only until then.
    pub fn reapCoprocs(self: *Shell) void {
        if (self.coproc_list.items.len != 0) self.reapJobs();
        if (!self.interactive) self.jobs.sweep(self.gpa);
    }

    fn coprocAlive(self: *const Shell, pid: i32) bool {
        for (self.jobs.jobs.items) |job| {
            if (job.last_pid == pid) return job.state != .done;
        }
        return false;
    }

    /// Remembers a coprocess so its variables go when it exits.
    pub fn trackCoproc(self: *Shell, name: []const u8, pid: i32) !void {
        const owned = try self.gpa.dupe(u8, name);
        errdefer self.gpa.free(owned);
        try self.coproc_list.append(self.gpa, .{ .name = owned, .pid = pid });
    }

    /// Block in the kernel until a child changes state, preserving statuses
    /// for jobs other than the one a caller is waiting for.
    pub fn waitJobEvent(self: *Shell) bool {
        const continued: u32 = if (self.job_control) linux.W.CONTINUED else 0;
        const event = self.takeAnyExit() orelse proc.waitAny(self.stopReports() | continued) orelse return false;
        for (self.jobs.jobs.items) |*job| {
            for (job.pids, 0..) |*pid, index| {
                if (pid.* != event.pid) continue;
                const status = event.status;
                switch (status.kind) {
                    .exited, .signaled => {
                        endProcess(job, index, status);
                        var alive = false;
                        for (job.pids) |candidate| {
                            if (candidate != 0) alive = true;
                        }
                        if (!alive) job.state = .done;
                    },
                    .stopped => {
                        job.signal = status.sig;
                        if (job.state != .stopped) self.jobs.markStopped(job);
                    },
                    .continued => job.state = .running,
                }
                return true;
            }
        }
        return true;
    }

    /// Prints a line for every job that finished since the last call, as
    /// Bash does before a prompt: `[1]+  Done                    sleep 1`.
    /// Every line is written before the reported jobs are dropped, so each
    /// keeps the mark it had when it finished.
    pub fn notifyFinishedJobs(self: *Shell, fd: i32) void {
        self.printFinishedJobs(fd, null);
        self.jobs.sweep(self.gpa);
    }

    /// The lines of `notifyFinishedJobs` for every job but `skip`, without
    /// dropping any job, so pointers into the table stay valid.
    fn printFinishedJobs(self: *Shell, fd: i32, skip: ?*const jobs.Job) void {
        for (self.jobs.jobs.items) |*job| {
            if (job.state != .done or job.notified or job == skip) continue;
            job.notified = true;
            var buf: [4096]u8 = undefined;
            sys.writeStr(fd, jobs.formatJob(&buf, job, self.jobs.marker(job), .short));
        }
    }

    /// `set -b` in an interactive shell with job control: a finished job is
    /// reported as soon as the shell sees it end, not at the next prompt.
    pub fn notifiesAtOnce(self: *const Shell) bool {
        return self.options.notify and self.interactive and self.job_control;
    }

    /// `set -b` while the editor waits for a key: reaps the jobs that ended
    /// and tells whether any has a line `notifyFinishedJobs` would print.
    pub fn finishedUnreported(self: *Shell) bool {
        if (!self.notifiesAtOnce()) return false;
        self.reapJobs();
        for (self.jobs.jobs.items) |job| {
            if (job.state == .done and !job.notified) return true;
        }
        return false;
    }

    /// Reports the jobs that ended before the foreground command was started:
    /// `collectExits` has their status, so no wait will see them end.
    fn reportCollected(self: *Shell, waited: *jobs.Job) void {
        var any = false;
        for (self.jobs.jobs.items) |*other| {
            if (other == waited or other.exits.len == 0) continue;
            const collected = for (other.exits) |slot| {
                if (slot != null) break true;
            } else false;
            if (!collected) continue;
            self.reapJobState(other);
            any = true;
        }
        if (any) self.printFinishedJobs(2, waited);
    }

    /// Blocks until any child changes state, leaving it unreaped (`WNOWAIT`)
    /// unless it belongs to another job: then that job is reaped and, when
    /// it is done, reported. False when the wait cannot tell (no children
    /// left, or a child that no job owns), so the caller falls back to
    /// waiting on its own pids alone.
    fn awaitChildEvent(self: *Shell, waited: *jobs.Job) bool {
        var info = std.mem.zeroes(linux.siginfo_t);
        const stops: u32 = if (self.job_control) linux.W.STOPPED else 0;
        const rc = linux.waitid(.ALL, 0, &info, linux.W.EXITED | stops | linux.W.NOWAIT, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => return true,
            else => return false,
        }
        const pid = os.waitedPid(&info);
        if (std.mem.indexOfScalar(i32, waited.pids, pid) != null) return true;
        for (self.jobs.jobs.items) |*other| {
            if (other == waited or std.mem.indexOfScalar(i32, other.pids, pid) == null) continue;
            self.reapJobState(other);
            self.printFinishedJobs(2, waited);
            return true;
        }
        return false;
    }

    /// Records that a foreground job stopped and tells the user, as Bash
    /// does on Ctrl-Z: `[1]+  Stopped                 sleep 10`.
    pub fn reportStopped(self: *Shell, job: *jobs.Job) void {
        self.jobs.markStopped(job);
        job.notified = true;
        var buf: [4096]u8 = undefined;
        buf[0] = '\n';
        const line = jobs.formatJob(buf[1..], job, self.jobs.marker(job), .short);
        sys.writeStr(self.default_err, buf[0 .. line.len + 1]);
    }
};

fn chdirError(path: [:0]const u8) linux.E {
    return linux.errno(linux.chdir(path.ptr));
}

/// An inherited `PWD` is kept when it is absolute, has no `.` or `..`
/// components and still names the current directory, as in bash; that keeps
/// a symlinked path across `wsh` invocations.
fn inheritedPwd(pwd: []const u8) bool {
    if (pwd.len == 0 or pwd[0] != '/') return false;
    if (std.mem.indexOf(u8, pwd, "//") != null or (pwd.len > 1 and pwd[pwd.len - 1] == '/')) return false;
    var it = std.mem.splitScalar(u8, pwd, '/');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    var buf: [linux.PATH_MAX]u8 = undefined;
    if (pwd.len >= buf.len) return false;
    @memcpy(buf[0..pwd.len], pwd);
    buf[pwd.len] = 0;
    return sameFile(buf[0..pwd.len :0], ".");
}

fn sameFile(a: [:0]const u8, b: [:0]const u8) bool {
    var sa: linux.Statx = undefined;
    var sb: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, a.ptr, 0, .{ .INO = true }, &sa)) != .SUCCESS) return false;
    if (linux.errno(linux.statx(linux.AT.FDCWD, b.ptr, 0, .{ .INO = true }, &sb)) != .SUCCESS) return false;
    return sa.ino == sb.ino and sa.dev_major == sb.dev_major and sa.dev_minor == sb.dev_minor;
}

/// The HEAD file of the repository rooted at `dir`, following the `gitdir:`
/// pointer a worktree or submodule keeps in a `.git` file.
fn readGitHead(arena: std.mem.Allocator, dir: []const u8) !?[]const u8 {
    const head_path = try std.fmt.allocPrintSentinel(arena, "{s}/.git/HEAD", .{dir}, 0);
    if (try fs.readFileAlloc(arena, head_path, 4096)) |data| return data;

    const dot_git = try std.fmt.allocPrintSentinel(arena, "{s}/.git", .{dir}, 0);
    const pointer = (try fs.readFileAlloc(arena, dot_git, 4096)) orelse return null;
    const line = std.mem.trim(u8, pointer, " \t\r\n");
    const marker = "gitdir: ";
    if (!std.mem.startsWith(u8, line, marker)) return null;
    const target = line[marker.len..];
    const git_dir = if (std.fs.path.isAbsolute(target)) target else try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, target });
    const worktree_head = try std.fmt.allocPrintSentinel(arena, "{s}/HEAD", .{git_dir}, 0);
    return fs.readFileAlloc(arena, worktree_head, 4096);
}

pub fn cloneValue(allocator: std.mem.Allocator, v: value.Value) std.mem.Allocator.Error!value.Value {
    return switch (v) {
        .string => |s| value.Value{ .string = try allocator.dupe(u8, s) },
        .list => |items| blk: {
            const out = try allocator.alloc(value.Value, items.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |item| freeValue(allocator, item);
                allocator.free(out);
            }
            while (done < items.len) : (done += 1) out[done] = try cloneValue(allocator, items[done]);
            break :blk value.Value{ .list = out };
        },
        .map => |entries| blk: {
            const out = try allocator.alloc(value.Entry, entries.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |entry| freeEntry(allocator, entry);
                allocator.free(out);
            }
            while (done < entries.len) : (done += 1) out[done] = try cloneEntry(allocator, entries[done]);
            break :blk value.Value{ .map = out };
        },
        else => v,
    };
}

pub fn cloneEntry(allocator: std.mem.Allocator, entry: value.Entry) std.mem.Allocator.Error!value.Entry {
    const key = try allocator.dupe(u8, entry.key);
    errdefer allocator.free(key);
    return .{ .key = key, .value = try cloneValue(allocator, entry.value) };
}

pub fn freeEntry(allocator: std.mem.Allocator, entry: value.Entry) void {
    allocator.free(entry.key);
    freeValue(allocator, entry.value);
}

pub fn freeValue(allocator: std.mem.Allocator, v: value.Value) void {
    switch (v) {
        .string => |s| if (s.len != 0) allocator.free(s),
        .list => |items| {
            if (items.len == 0) return;
            for (items) |item| freeValue(allocator, item);
            allocator.free(items);
        },
        .map => |entries| {
            if (entries.len == 0) return;
            for (entries) |entry| freeEntry(allocator, entry);
            allocator.free(entries);
        },
        else => {},
    }
}

test "config.prompt survives its variable changing or going away" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    try sh.setVar("prompt", .{ .string = "one> " });
    sh.applyConfig();
    try std.testing.expectEqualStrings("one> ", sh.config.prompt);
    // What a universal refresh does between applyConfig and the next prompt.
    try sh.setVar("prompt", .{ .string = "two> " });
    try std.testing.expectEqualStrings("one> ", sh.config.prompt);
    sh.applyConfig();
    try std.testing.expectEqualStrings("two> ", sh.config.prompt);
    _ = sh.unsetVar("prompt");
    try std.testing.expectEqualStrings("two> ", sh.config.prompt);
    sh.applyConfig();
    try std.testing.expectEqualStrings("", sh.config.prompt);
}

test "settings return to their defaults when unset and read booleans strictly" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    // The string "false" is a false setting, not a truthy string.
    try sh.setVar("workspace_exec", .{ .string = "true" });
    try sh.setVar("node_bin", .{ .string = "false" });
    try sh.setVar("git_prompt", .{ .string = "off" });
    try sh.setVar("python_venv", .{ .string = "banana" });
    try sh.setVar("history_limit", .{ .int = 77 });
    sh.applyConfig();
    try std.testing.expect(sh.config.workspace_exec);
    try std.testing.expect(!sh.config.node_bin);
    try std.testing.expect(!sh.config.git_prompt);
    try std.testing.expect(!sh.config.python_venv);
    try std.testing.expectEqual(@as(usize, 77), sh.config.history_limit);
    // Unset, every one goes back to its default.
    _ = sh.unsetVar("workspace_exec");
    _ = sh.unsetVar("node_bin");
    _ = sh.unsetVar("git_prompt");
    _ = sh.unsetVar("history_limit");
    sh.applyConfig();
    try std.testing.expect(!sh.config.workspace_exec);
    try std.testing.expect(sh.config.node_bin);
    try std.testing.expect(sh.config.git_prompt);
    try std.testing.expectEqual(@as(usize, 5000), sh.config.history_limit);
    try std.testing.expectEqual(@as(usize, 5000), sh.hist.limit);
    // A real boolean works too.
    try sh.setVar("workspace_exec", .{ .boolean = false });
    sh.applyConfig();
    try std.testing.expect(!sh.config.workspace_exec);
}

test "variables are deep-copied and freed" {
    const a = std.testing.allocator;
    var vars = std.StringHashMap(value.Value).init(a);
    defer {
        var it = vars.iterator();
        while (it.next()) |e| {
            a.free(e.key_ptr.*);
            freeValue(a, e.value_ptr.*);
        }
        vars.deinit();
    }

    const source = try a.dupe(u8, "hello");
    const owned = try cloneValue(a, value.Value{ .string = source });
    try vars.put(try a.dupe(u8, "greeting"), owned);
    a.free(source);

    try std.testing.expectEqualStrings("hello", vars.get("greeting").?.string);
}

test "local scopes restore shadowed bindings" {
    const a = std.testing.allocator;
    var sh = try Shell.initBare(a);
    defer sh.deinit();

    try sh.setVar("x", .{ .string = "outer" });
    try sh.beginScope();
    try sh.setLocal("x", .{ .string = "inner" });
    try sh.setLocal("y", .{ .string = "fresh" });
    try std.testing.expectEqualStrings("inner", sh.getVar("x").?.string);
    try std.testing.expectEqualStrings("fresh", sh.getVar("y").?.string);
    sh.endScope();

    try std.testing.expectEqualStrings("outer", sh.getVar("x").?.string);
    try std.testing.expect(sh.getVar("y") == null);
}

test "readonly names reject writes and removal" {
    const a = std.testing.allocator;
    var sh = try Shell.initBare(a);
    defer sh.deinit();

    try sh.setVar("locked", .{ .string = "kept" });
    try sh.markReadonly("locked");
    try std.testing.expectError(error.ReadonlyVariable, sh.assignVar("locked", .{ .string = "no" }));
    try std.testing.expectError(error.ReadonlyVariable, sh.assignEnv("locked", "no"));
    try std.testing.expect(!sh.unsetVar("locked"));
    try std.testing.expectEqualStrings("kept", sh.getVar("locked").?.string);
}

test "traps are stored and cleared by signal number" {
    const a = std.testing.allocator;
    var sh = try Shell.initBare(a);
    defer sh.deinit();

    try sh.setTrap(2, "echo interrupted");
    try std.testing.expectEqualStrings("echo interrupted", sh.getTrap(2).?);
    try std.testing.expect(sh.clearTrap(2));
    try std.testing.expect(sh.getTrap(2) == null);
    try sh.setTrap(Shell.exit_trap, "echo bye");
    const taken = sh.takeTrap(Shell.exit_trap).?;
    defer a.free(taken);
    try std.testing.expectEqualStrings("echo bye", taken);
    try std.testing.expect(sh.getTrap(Shell.exit_trap) == null);
    try std.testing.expectError(error.InvalidSignal, sh.setTrap(Shell.trap_count, "x"));
}

test "set -- positional parameters are owned and restored around calls" {
    const a = std.testing.allocator;
    var sh = try Shell.initBare(a);
    defer sh.deinit();

    try sh.setPositional(&.{ "a", "b" });
    const saved = sh.pushPositional(&.{"call"});
    try sh.setPositional(&.{"inner"});
    try std.testing.expectEqualStrings("inner", sh.positional[0]);
    sh.popPositional(saved);
    try std.testing.expectEqual(@as(usize, 2), sh.positional.len);
    try std.testing.expectEqualStrings("b", sh.positional[1]);
    try sh.setPositional(&.{});
    try std.testing.expectEqual(@as(usize, 0), sh.positional.len);
}

test "shortenHome collapses the home prefix" {
    const a = std.testing.allocator;
    var sh = try Shell.initBare(a);
    defer sh.deinit();
    try sh.setEnv("HOME", "/home/dev");

    var arena_state = std.heap.ArenaAllocator.init(a);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("~", try sh.shortenHome(arena, "/home/dev"));
    try std.testing.expectEqualStrings("~/src", try sh.shortenHome(arena, "/home/dev/src"));
    try std.testing.expectEqualStrings("/home/devother", try sh.shortenHome(arena, "/home/devother"));
}

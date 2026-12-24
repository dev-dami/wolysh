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
const sys = @import("../base/sys.zig");
const value = @import("../base/value.zig");
const jobs = @import("jobs.zig");
const history = @import("history.zig");
const fs = @import("../base/fs.zig");
const command_cache = @import("command_cache.zig");
const autoload = @import("autoload.zig");
const special_vars = @import("special_vars.zig");
const options_mod = @import("shell/options.zig");
const vars = @import("shell/vars.zig");
const env = @import("shell/env.zig");
const funcs = @import("shell/funcs.zig");
const traps = @import("shell/traps.zig");
const cwd_mod = @import("shell/cwd.zig");
const wait_mod = @import("shell/wait.zig");
const reap = @import("shell/reap.zig");

const linux = os.linux;

const inheritedPwd = cwd_mod.inheritedPwd;

pub const Config = options_mod.Config;
pub const Options = options_mod.Options;
pub const cloneValue = vars.cloneValue;
pub const cloneEntry = vars.cloneEntry;
pub const freeEntry = vars.freeEntry;
pub const freeValue = vars.freeValue;
pub const trapHandler = traps.trapHandler;
pub const signalPending = traps.signalPending;
pub const discardPendingSignal = traps.discardPendingSignal;

/// Runs `$(...)` and returns its stdout. Installed by `exec.zig`, which breaks
/// the otherwise circular dependency between expansion and execution.
pub const SubstFn = *const fn (*Shell, []const u8, std.mem.Allocator) anyerror![]const u8;

/// `<(list)`: the command reads what `list` writes. `>(list)`: the reverse.
pub const ProcsubDirection = enum { read, write };
pub const ProcsubError = error{ProcessSubstitutionFailed} || std.mem.Allocator.Error;
/// Starts the list of a process substitution and returns the path that stands
/// for it.
pub const ProcsubFn = *const fn (*Shell, std.mem.Allocator, []const u8, ProcsubDirection) ProcsubError![]const u8;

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

    pub const getVar = vars.getVar;
    pub const hasVar = vars.hasVar;
    pub const deref = vars.deref;
    pub const isNameref = vars.isNameref;
    pub const setNameref = vars.setNameref;
    pub const unsetNameref = vars.unsetNameref;

    pub const max_nameref_depth = 16;

    pub const setVar = vars.setVar;
    pub const updateExported = vars.updateExported;
    pub const noteCommand = env.noteCommand;
    pub const shellExecutable = env.shellExecutable;
    pub const isNativeList = vars.isNativeList;
    pub const bindNative = vars.bindNative;
    pub const storeVar = vars.storeVar;
    pub const unsetVar = vars.unsetVar;
    pub const getAttrs = vars.getAttrs;
    pub const setAttrs = vars.setAttrs;

    // --- readonly -----------------------------------------------------------

    pub const markReadonlyRaw = vars.markReadonlyRaw;
    pub const markReadonly = vars.markReadonly;
    pub const isReadonly = vars.isReadonly;
    pub const assignVar = vars.assignVar;
    pub const assignEnv = vars.assignEnv;

    // --- local scopes -------------------------------------------------------

    pub const beginScope = vars.beginScope;
    pub const endScope = vars.endScope;
    pub const setLocal = vars.setLocal;
    pub const rememberLocal = vars.rememberLocal;

    // --- traps --------------------------------------------------------------

    pub const setTrap = traps.setTrap;
    pub const getTrap = traps.getTrap;
    pub const clearTrap = traps.clearTrap;
    pub const takeTrap = traps.takeTrap;
    pub const putTrap = traps.putTrap;
    pub const runPendingTraps = traps.runPendingTraps;

    // --- positional parameters ----------------------------------------------

    pub const setPositional = vars.setPositional;

    pub const SavedPositional = struct {
        positional: []const []const u8,
        owned: ?[]const []const u8,
    };

    pub const pushPositional = vars.pushPositional;
    pub const popPositional = vars.popPositional;
    pub const freeOwnedPositional = vars.freeOwnedPositional;

    // --- directory stack ----------------------------------------------------

    pub const pushDir = cwd_mod.pushDir;
    pub const swapDirs = cwd_mod.swapDirs;
    pub const popDir = cwd_mod.popDir;
    pub const shortenHome = cwd_mod.shortenHome;
    pub const varNames = vars.varNames;

    // --- environment --------------------------------------------------------

    pub const getEnv = env.getEnv;
    pub const setEnv = env.setEnv;
    pub const unsetEnv = env.unsetEnv;
    pub const pathEnv = env.pathEnv;
    pub const envNames = env.envNames;
    pub const buildEnvp = env.buildEnvp;

    // --- functions and aliases ---------------------------------------------

    pub const defineFunc = funcs.defineFunc;
    pub const markFunc = funcs.markFunc;
    pub const exportFunc = funcs.exportFunc;
    pub const unexportFunc = funcs.unexportFunc;
    pub const readonlyFunc = funcs.readonlyFunc;
    pub const isFuncReadonly = funcs.isFuncReadonly;
    pub const pushFrame = funcs.pushFrame;
    pub const popFrame = funcs.popFrame;
    pub const setFuncFile = funcs.setFuncFile;
    pub const getFuncFile = funcs.getFuncFile;
    pub const isEnteredLine = funcs.isEnteredLine;
    pub const exportForm = funcs.exportForm;
    pub const getFunc = funcs.getFunc;
    pub const setFuncLine = funcs.setFuncLine;
    pub const getFuncLine = funcs.getFuncLine;
    pub const setAlias = funcs.setAlias;
    pub const getAlias = funcs.getAlias;
    pub const setAbbr = funcs.setAbbr;
    pub const getAbbr = funcs.getAbbr;
    pub const eraseAbbr = funcs.eraseAbbr;

    // --- working directory --------------------------------------------------
    //
    // `cwd` (and `PWD`) is the logical working directory: like bash, it keeps
    // the symlinks a path came through, so it can differ from `getcwd`.

    pub const updateCwd = cwd_mod.updateCwd;
    pub const changeDir = cwd_mod.changeDir;
    pub const setCwd = cwd_mod.setCwd;
    pub const currentDir = cwd_mod.currentDir;
    pub const setLogicalCwd = cwd_mod.setLogicalCwd;
    pub const logicalPath = cwd_mod.logicalPath;
    pub const tildeExpand = cwd_mod.tildeExpand;
    pub const shortCwd = cwd_mod.shortCwd;
    pub const gitBranch = cwd_mod.gitBranch;

    // --- job control --------------------------------------------------------

    pub const setupJobControl = wait_mod.setupJobControl;
    pub const settleTerminalModes = wait_mod.settleTerminalModes;
    pub const giveTerminal = wait_mod.giveTerminal;
    pub const takeTerminal = wait_mod.takeTerminal;
    pub const WaitOutcome = wait_mod.WaitOutcome;
    pub const waitForeground = wait_mod.waitForeground;
    pub const waitForegroundStages = wait_mod.waitForegroundStages;
    pub const stopReports = wait_mod.stopReports;
    pub const captureTerminalModes = wait_mod.captureTerminalModes;
    pub const waitJob = wait_mod.waitJob;
    pub const applyConfig = options_mod.applyConfig;
    pub const setPromptCopy = options_mod.setPromptCopy;
    pub const applySetting = options_mod.applySetting;
    const settingBool = options_mod.settingBool;
    const setColor = options_mod.setColor;
    pub const reapJobs = reap.reapJobs;
    pub const reapDisowned = reap.reapDisowned;
    pub const reapJobStates = reap.reapJobStates;
    pub const reapJobState = reap.reapJobState;
    pub const notifyKilledJobs = reap.notifyKilledJobs;
    pub const reportKilled = reap.reportKilled;
    pub const reportForegroundSignal = reap.reportForegroundSignal;
    pub const hasScopedTraps = traps.hasScopedTraps;
    pub const asyncKeepsStdin = wait_mod.asyncKeepsStdin;
    pub const stdinRedirected = wait_mod.stdinRedirected;
    pub const mayExecInPlace = wait_mod.mayExecInPlace;
    pub const execInPlace = wait_mod.execInPlace;
    pub const notifyAtEnd = reap.notifyAtEnd;
    pub const writeKilledNotice = reap.writeKilledNotice;
    pub const collectExits = reap.collectExits;
    const endProcess = reap.endProcess;
    const takeExit = reap.takeExit;
    const takeForegroundExit = reap.takeForegroundExit;
    pub const takeAnyExit = reap.takeAnyExit;
    pub const reapForCommandString = reap.reapForCommandString;
    pub const forgetFinishedCoprocs = reap.forgetFinishedCoprocs;
    pub const reapCoprocs = reap.reapCoprocs;
    pub const coprocAlive = reap.coprocAlive;
    pub const trackCoproc = reap.trackCoproc;
    pub const waitJobEvent = reap.waitJobEvent;
    pub const notifyFinishedJobs = reap.notifyFinishedJobs;
    pub const printFinishedJobs = reap.printFinishedJobs;
    pub const notifiesAtOnce = reap.notifiesAtOnce;
    pub const finishedUnreported = reap.finishedUnreported;
    pub const reportCollected = reap.reportCollected;
    pub const awaitChildEvent = reap.awaitChildEvent;
    pub const reportStopped = reap.reportStopped;
};

test {
    _ = @import("shell/options.zig");
    _ = @import("shell/vars.zig");
    _ = @import("shell/env.zig");
    _ = @import("shell/funcs.zig");
    _ = @import("shell/traps.zig");
    _ = @import("shell/cwd.zig");
    _ = @import("shell/wait.zig");
    _ = @import("shell/reap.zig");
}

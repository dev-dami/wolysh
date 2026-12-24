//! The switches of `set` and `shopt`, and the settings read from `let` variables.

const std = @import("std");
const value = @import("../../base/value.zig");
const history = @import("../history.zig");
const theme_mod = @import("../theme.zig");
const settings = @import("../settings.zig");
const shell = @import("../shell.zig");

const Shell = shell.Shell;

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

pub fn setPromptCopy(self: *Shell, text: []const u8) void {
    if (std.mem.eql(u8, self.config.prompt, text)) return;
    const copy: []u8 = if (text.len == 0) &.{} else self.gpa.dupe(u8, text) catch return;
    if (self.prompt_owned.len != 0) self.gpa.free(self.prompt_owned);
    self.prompt_owned = copy;
    self.config.prompt = copy;
}

/// One arm per setting in `settings.zig`; the switch is exhaustive, so a
/// new setting cannot be added without its reader.
pub fn applySetting(self: *Shell, id: settings.Id, v: value.Value) void {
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
pub fn settingBool(v: value.Value, fallback: bool) bool {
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

pub fn setColor(slot: anytype, v: value.Value) void {
    if (std.meta.activeTag(v) == .string) slot.set(v.string);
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

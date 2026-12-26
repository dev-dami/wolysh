//! What a builtin is, and finding one by name.
//!
//! A builtin receives explicit input/output descriptors rather than writing to
//! its own fds, so redirects (`echo hi > file`) work without the executor
//! having to temporarily rearrange the shell's own descriptors.
//!
//! The builtins themselves live a layer up, in `builtins/`, so their table is
//! handed over at start-up.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const message = @import("../base/message.zig");
const sys = @import("../base/sys.zig");
const Shell = @import("../shell/shell.zig").Shell;

pub const Ctx = struct {
    sh: *Shell,
    /// Expanded arguments; `argv[0]` is the builtin name.
    argv: []const []const u8,
    stdin: i32 = 0,
    stdout: i32 = 1,
    stderr: i32 = 2,
    run_source: ?*const fn (*Shell, []const u8) u8 = null,

    pub fn arg(self: Ctx, index: usize) ?[]const u8 {
        if (index >= self.argv.len) return null;
        return self.argv[index];
    }

    pub fn out(self: Ctx, bytes: []const u8) void {
        sys.writeStr(self.stdout, bytes);
    }

    pub fn err(self: Ctx, bytes: []const u8) void {
        sys.writeStr(self.stderr, bytes);
    }

    pub fn errFmt(self: Ctx, comptime fmt: []const u8, args: anytype) void {
        var buf: [512]u8 = undefined;
        const text = message.bufPrint(&buf, fmt, args) catch return;
        self.err(text);
    }

    pub fn outFmt(self: Ctx, comptime fmt: []const u8, args: anytype) void {
        var buf: [1024]u8 = undefined;
        const text = message.bufPrint(&buf, fmt, args) catch return;
        self.out(text);
    }
};

pub const Builtin = struct {
    name: []const u8,
    summary: []const u8,
    run: *const fn (Ctx) u8,
    /// Off after `enable -n`.
    enabled: bool = true,
};

pub const IndexOf = *const fn ([]const u8) ?usize;

var table: []Builtin = &.{};
/// Where a name is in `table`.
var index_of: IndexOf = undefined;

pub fn install(all_builtins: []Builtin, indexOf: IndexOf) void {
    table = all_builtins;
    index_of = indexOf;
}

/// Every builtin, turned off or not.
pub fn all() []const Builtin {
    return installed();
}

fn installed() []Builtin {
    // Without this check every builtin would be a "command not found". Not
    // `@panic`, whose stack-trace printer would add 200 KB to the binary.
    if (table.len == 0) {
        sys.writeStr(2, "wsh: no builtins: builtins.install was not called\n");
        linux.exit(1);
    }
    return table;
}

fn find(name: []const u8) ?*Builtin {
    const builtins = installed();
    return &builtins[index_of(name) orelse return null];
}

/// The builtin called `name` unless `enable -n` turned it off.
pub fn lookup(name: []const u8) ?*const Builtin {
    const b = find(name) orelse return null;
    return if (b.enabled) b else null;
}

/// `enable` / `enable -n`. False when `name` is not a builtin.
pub fn setEnabled(name: []const u8, on: bool) bool {
    const b = find(name) orelse return false;
    b.enabled = on;
    return true;
}

pub fn isEnabled(name: []const u8) bool {
    return lookup(name) != null;
}

pub fn isBuiltin(name: []const u8) bool {
    return lookup(name) != null;
}

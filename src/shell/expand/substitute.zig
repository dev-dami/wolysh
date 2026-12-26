//! Command and process substitution.

const std = @import("std");
const os = @import("../../base/os.zig");
const shell = @import("../shell.zig");
const sys = @import("../../base/sys.zig");
const errnoText = @import("../../base/errno.zig").errnoText;
const expand = @import("../expand.zig");
const scan = @import("scan.zig");

const linux = os.linux;

const expandLiteral = expand.expandLiteral;
const Expander = expand.Expander;
const Error = scan.Error;
const inputRedirectOnly = scan.inputRedirectOnly;

pub fn openProcsub(self: *Expander, list: []const u8, direction: shell.ProcsubDirection) shell.ProcsubError![]const u8 {
    const open = self.sh.procsub_opener orelse return error.ProcessSubstitutionFailed;
    return open(self.sh, self.arena, list, direction);
}

pub fn substitute(self: *Expander, src: []const u8, quoted: bool) Error!void {
    const trimmed = std.mem.trim(u8, src, " \t\r\n");
    if (trimmed.len == 0) return;
    if (inputRedirectOnly(trimmed)) |target| return self.substituteFile(target, quoted);
    const runner = self.sh.subst_runner orelse return;
    if (self.sh.expansion_depth >= shell.max_expansion_depth) {
        self.report("$()", "nested too deeply");
        return Error.BadSubstitution;
    }
    self.sh.expansion_depth += 1;
    defer self.sh.expansion_depth -= 1;
    // The body runs as written: trimming it would turn a final
    // `\`-newline continuation into a literal backslash.
    const result = runner(self.sh, src, self.arena) catch return Error.SubstitutionFailed;
    // Only trailing newlines are stripped, like every other shell.
    try self.emit(std.mem.trimEnd(u8, result, "\n"), quoted);
}

/// `$(< file)`: the file's contents, read without starting a process.
pub fn substituteFile(self: *Expander, target: []const u8, quoted: bool) Error!void {
    const path = try expandLiteral(self.sh, self.arena, target);
    const z = try self.arena.dupeZ(u8, path);
    const rc = linux.openat(linux.AT.FDCWD, z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    const err = linux.errno(rc);
    if (err != .SUCCESS) {
        self.report(path, errnoText(err));
        self.sh.last_status = 1;
        return;
    }
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    var data: std.ArrayList(u8) = .empty;
    var buf: [8192]u8 = undefined;
    while (true) {
        const n = sys.readSome(fd, &buf) orelse {
            self.report(path, "read error");
            self.sh.last_status = 1;
            return;
        };
        if (n == 0) break;
        try data.appendSlice(self.arena, buf[0..n]);
    }
    self.sh.last_status = 0;
    try self.emit(std.mem.trimEnd(u8, data.items, "\n"), quoted);
}

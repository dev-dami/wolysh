//! The operators that `test`, `[` and `[[ ]]` share, applied to operands that
//! are already expanded. `lang/test_ops.zig` has their names.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const set_options = @import("../shell/set_options.zig");
const Shell = @import("../shell/shell.zig").Shell;
const sys = @import("../base/sys.zig");

pub const IntegerError = error{IntegerExpected};

/// A decimal integer with optional sign and surrounding whitespace, as bash's
/// `test` accepts; null when the text is anything else or overflows.
pub fn parseInteger(text: []const u8) ?i64 {
    const trimmed = std.mem.trim(u8, text, " \t\n\r\x0b\x0c");
    var digits = trimmed;
    if (digits.len > 0 and (digits[0] == '+' or digits[0] == '-')) digits = digits[1..];
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(i64, trimmed, 10) catch null;
}

/// Applies an integer comparison operator (`isIntegerOp`).
pub fn compareIntegers(op: []const u8, a: i64, b: i64) bool {
    if (std.mem.eql(u8, op, "-eq")) return a == b;
    if (std.mem.eql(u8, op, "-ne")) return a != b;
    if (std.mem.eql(u8, op, "-lt")) return a < b;
    if (std.mem.eql(u8, op, "-le")) return a <= b;
    if (std.mem.eql(u8, op, "-gt")) return a > b;
    if (std.mem.eql(u8, op, "-ge")) return a >= b;
    unreachable;
}

/// Evaluates a unary primary (`isUnaryOp`). Only `-t` with a non-integer
/// operand fails.
pub fn unary(sh: *const Shell, op: []const u8, operand: []const u8) IntegerError!bool {
    switch (op[1]) {
        'z' => return operand.len == 0,
        'n' => return operand.len != 0,
        'v' => return sh.getVar(operand) != null or sh.getEnv(operand) != null,
        'o' => return optionEnabled(sh, operand),
        't' => {
            const fd = parseInteger(operand) orelse return error.IntegerExpected;
            if (fd < 0 or fd > std.math.maxInt(i32)) return false;
            var termios: linux.termios = undefined;
            return linux.errno(linux.tcgetattr(@intCast(fd), &termios)) == .SUCCESS;
        },
        'r', 'w', 'x' => {
            var buf: [linux.PATH_MAX]u8 = undefined;
            const path = pathZ(&buf, operand) orelse return false;
            const mode: u32 = switch (op[1]) {
                'r' => 4,
                'w' => 2,
                else => 1,
            };
            return sys.canAccess(path, mode);
        },
        'h', 'L' => {
            const st = statPath(operand, false) orelse return false;
            return linux.S.ISLNK(st.mode);
        },
        else => {},
    }
    const st = statPath(operand, true) orelse return false;
    return switch (op[1]) {
        'a', 'e' => true,
        'f' => linux.S.ISREG(st.mode),
        'd' => linux.S.ISDIR(st.mode),
        'b' => linux.S.ISBLK(st.mode),
        'c' => linux.S.ISCHR(st.mode),
        'p' => linux.S.ISFIFO(st.mode),
        'S' => linux.S.ISSOCK(st.mode),
        's' => st.size > 0,
        'g' => st.mode & linux.S.ISGID != 0,
        'u' => st.mode & linux.S.ISUID != 0,
        'k' => st.mode & linux.S.ISVTX != 0,
        'O' => st.uid == linux.geteuid(),
        'G' => st.gid == linux.getegid(),
        'N' => timeOrder(st.mtime, st.atime) == .gt,
        else => unreachable,
    };
}

/// Evaluates a binary primary (`isBinaryOp`). Integer operators fail on an
/// operand `parseInteger` rejects.
pub fn binary(lhs: []const u8, op: []const u8, rhs: []const u8) IntegerError!bool {
    if (std.mem.eql(u8, op, "=") or std.mem.eql(u8, op, "==")) return std.mem.eql(u8, lhs, rhs);
    if (std.mem.eql(u8, op, "!=")) return !std.mem.eql(u8, lhs, rhs);
    if (std.mem.eql(u8, op, "<")) return std.mem.order(u8, lhs, rhs) == .lt;
    if (std.mem.eql(u8, op, ">")) return std.mem.order(u8, lhs, rhs) == .gt;
    if (std.mem.eql(u8, op, "-nt") or std.mem.eql(u8, op, "-ot")) {
        // A file that exists is newer than one that does not.
        const left = statPath(lhs, true);
        const right = statPath(rhs, true);
        const newer = std.mem.eql(u8, op, "-nt");
        const a = (if (newer) left else right) orelse return false;
        const b = (if (newer) right else left) orelse return true;
        return timeOrder(a.mtime, b.mtime) == .gt;
    }
    if (std.mem.eql(u8, op, "-ef")) {
        const a = statPath(lhs, true) orelse return false;
        const b = statPath(rhs, true) orelse return false;
        return a.dev_major == b.dev_major and a.dev_minor == b.dev_minor and a.ino == b.ino;
    }
    const a = parseInteger(lhs) orelse return error.IntegerExpected;
    const b = parseInteger(rhs) orelse return error.IntegerExpected;
    return compareIntegers(op, a, b);
}

/// `set -o` names that `test -o` can query.
fn optionEnabled(sh: *const Shell, name: []const u8) bool {
    return set_options.get(&sh.options, set_options.byName(name) orelse return false);
}

fn timeOrder(a: linux.statx_timestamp, b: linux.statx_timestamp) std.math.Order {
    const by_sec = std.math.order(a.sec, b.sec);
    return if (by_sec != .eq) by_sec else std.math.order(a.nsec, b.nsec);
}

fn pathZ(buf: []u8, path: []const u8) ?[:0]const u8 {
    if (path.len == 0 or path.len + 1 > buf.len) return null;
    if (std.mem.indexOfScalar(u8, path, 0) != null) return null;
    @memcpy(buf[0..path.len], path);
    buf[path.len] = 0;
    return buf[0..path.len :0];
}

fn statPath(path: []const u8, follow: bool) ?linux.Statx {
    var buf: [linux.PATH_MAX]u8 = undefined;
    const z = pathZ(&buf, path) orelse return null;
    var st: linux.Statx = undefined;
    const flags: u32 = if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW;
    const mask = linux.STATX{ .TYPE = true, .MODE = true, .UID = true, .GID = true, .INO = true, .SIZE = true, .ATIME = true, .MTIME = true };
    if (linux.errno(linux.statx(linux.AT.FDCWD, z.ptr, flags, mask, &st)) != .SUCCESS) return null;
    return st;
}

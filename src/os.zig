//! The kernel interface the shell is written against.
//!
//! On Linux this is `std.os.linux`: raw syscalls, no C library. macOS has no
//! stable syscall ABI, so there `os/darwin.zig` offers the same functions
//! under the same names on top of libSystem, results encoded the Linux way
//! (`errno(rc)`). Code imports it as `linux` and stays free of platform
//! checks; what the two systems do not share goes through the functions here.

const std = @import("std");
const builtin = @import("builtin");

pub const is_darwin = builtin.os.tag.isDarwin();
pub const linux = if (is_darwin) @import("os/darwin.zig") else std.os.linux;

/// A pidfd is a descriptor like any other, and a forked child has it too. The
/// kqueue that stands in for one on macOS stays with the process that made it.
pub const pidfd_inherited = !is_darwin;

/// The highest signal number: Linux has real-time signals up to 64.
pub const max_signal: u32 = if (is_darwin) 31 else 64;

/// The directory whose entries reopen the caller's own descriptors.
pub const fd_dir = if (is_darwin) "/dev/fd" else "/proc/self/fd";

/// `OSTYPE` as Bash sets it: `linux-gnu`, or `darwin24` on macOS 15.
pub fn osType() []const u8 {
    return if (is_darwin) linux.osType() else "linux-gnu";
}

/// `MACHTYPE`'s part before the system.
pub const machine = @tagName(builtin.cpu.arch) ++ if (is_darwin) "-apple-" else "-pc-";

/// Signal names without the `SIG` prefix, by number; empty where there is
/// none (on Linux, 32 and 33 belong to the C library).
pub const signal_names: [max_signal + 1][]const u8 = if (is_darwin) .{
    "",     "HUP", "INT",  "QUIT", "ILL",    "TRAP", "ABRT",  "EMT",  "FPE",  "KILL", "BUS",
    "SEGV", "SYS", "PIPE", "ALRM", "TERM",   "URG",  "STOP",  "TSTP", "CONT", "CHLD", "TTIN",
    "TTOU", "IO",  "XCPU", "XFSZ", "VTALRM", "PROF", "WINCH", "INFO", "USR1", "USR2",
} else blk: {
    var names: [max_signal + 1][]const u8 = undefined;
    const fixed = [_][]const u8{
        "",     "HUP",  "INT",  "QUIT", "ILL",    "TRAP",   "ABRT",  "BUS",  "FPE",  "KILL", "USR1",
        "SEGV", "USR2", "PIPE", "ALRM", "TERM",   "STKFLT", "CHLD",  "CONT", "STOP", "TSTP", "TTIN",
        "TTOU", "URG",  "XCPU", "XFSZ", "VTALRM", "PROF",   "WINCH", "IO",   "PWR",  "SYS",  "",
        "",
    };
    for (fixed, 0..) |name, index| names[index] = name;
    names[34] = "RTMIN";
    for (35..50) |index| names[index] = std.fmt.comptimePrint("RTMIN+{d}", .{index - 34});
    for (50..64) |index| names[index] = std.fmt.comptimePrint("RTMAX-{d}", .{64 - index});
    names[64] = "RTMAX";
    break :blk names;
};

/// `kill(2)` with any signal number, 0 and the real-time ones included, which
/// the `SIG` enum of the std wrapper cannot carry.
pub fn kill(pid: i32, sig: u32) usize {
    if (is_darwin) return linux.killRaw(pid, sig);
    return linux.syscall2(.kill, @bitCast(@as(isize, pid)), sig);
}

pub fn umask(mask: u32) u32 {
    if (is_darwin) return linux.umask(mask);
    return @truncate(linux.syscall1(.umask, mask));
}

pub fn getsid(pid: i32) usize {
    if (is_darwin) return linux.getsid(pid);
    return linux.syscall1(.getsid, @bitCast(@as(isize, pid)));
}

/// A descriptor that can be neither read nor written (`EBADF`).
pub fn openInert() usize {
    // `O_SEARCH`, a directory open for looking names up in and nothing else.
    if (is_darwin) return linux.openat(linux.AT.FDCWD, "/", @bitCast(@as(u32, 0x40100000) | @as(u32, @bitCast(linux.O{ .CLOEXEC = true }))), 0);
    return linux.openat(linux.AT.FDCWD, "/", .{ .PATH = true, .CLOEXEC = true }, 0);
}

/// `struct itimerval`. Darwin's `tv_usec` is 32 bits wide with 32 bits of
/// padding after it, which on a little-endian machine reads the same.
pub const Itimerval = extern struct {
    interval_sec: i64 = 0,
    interval_usec: i64 = 0,
    value_sec: i64 = 0,
    value_usec: i64 = 0,
};

/// `setitimer(ITIMER_REAL)`.
pub fn setRealTimer(new: *const Itimerval, old: ?*Itimerval) usize {
    if (is_darwin) {
        const rc = linux.setitimer(0, new, old);
        // The kernel leaves the padding as it was.
        if (old) |timer| {
            timer.interval_usec &= 0xffff_ffff;
            timer.value_usec &= 0xffff_ffff;
        }
        return rc;
    }
    return linux.syscall3(.setitimer, 0, @intFromPtr(new), @intFromPtr(old));
}

/// Whether the process behind a pidfd is still there: signal 0 through it.
pub fn pidfdProbe(fd: i32) usize {
    if (is_darwin) return linux.pidfdProbe(fd);
    return linux.syscall4(.pidfd_send_signal, @as(usize, @bitCast(@as(isize, fd))), 0, 0, 0);
}

/// The process a `waitid` result describes, 0 when it describes none.
pub fn waitedPid(info: *const linux.siginfo_t) i32 {
    if (is_darwin) return info.pid;
    return info.fields.common.first.piduid.pid;
}

/// The path of the running binary.
pub fn selfExe(buf: *[linux.PATH_MAX]u8) ?[]const u8 {
    if (is_darwin) return linux.selfExe(buf);
    const rc = linux.readlink("/proc/self/exe", buf, buf.len);
    return if (linux.errno(rc) == .SUCCESS) buf[0..rc] else null;
}

/// Replaces this process with a fresh copy of the shell. On Linux the link
/// still works after the file it names was replaced by an update.
pub fn execSelf(argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) usize {
    if (!is_darwin) return linux.execve("/proc/self/exe", argv, envp);
    var buf: [linux.PATH_MAX]u8 = undefined;
    const path = linux.selfExe(&buf) orelse return linux.fail(.NOENT);
    buf[path.len] = 0;
    return linux.execve(buf[0..path.len :0], argv, envp);
}

/// Which accounts a caller of `passwdText` looks for.
pub const Account = union(enum) { all, uid: u32, name: []const u8 };

/// At least the wanted accounts as `/etc/passwd` text. macOS keeps its users
/// in Directory Services, and the file there lists only the system ones.
pub fn passwdText(arena: std.mem.Allocator, wanted: Account) !?[]const u8 {
    if (is_darwin) return try linux.passwdText(arena, wanted);
    return try @import("fs.zig").readFileAlloc(arena, "/etc/passwd", 16 << 20);
}

/// Whether `path` is on a network file system.
pub fn onNetworkFs(path: [*:0]const u8) bool {
    if (is_darwin) return linux.onNetworkFs(path);
    var buf: [15]u64 = undefined;
    const rc = linux.syscall2(.statfs, @intFromPtr(path), @intFromPtr(&buf));
    return linux.errno(rc) == .SUCCESS and isNetworkType(buf[0]);
}

/// The file systems whose listings may block: NFS, SMB, CIFS, 9P, AFS,
/// Ceph, FUSE (sshfs and friends) and Lustre.
fn isNetworkType(f_type: u64) bool {
    return switch (f_type) {
        0x6969, 0x517B, 0xFF534D42, 0xFE534D42, 0x01021997, 0x5346414F, 0x00C36400, 0x65735546, 0x0BD00BD0 => true,
        else => false,
    };
}

/// Every group as `/etc/group` text.
pub fn groupText(arena: std.mem.Allocator) !?[]const u8 {
    if (is_darwin) return try linux.groupText(arena);
    return try @import("fs.zig").readFileAlloc(arena, "/etc/group", 16 << 20);
}

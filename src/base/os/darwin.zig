//! macOS behind the interface of `std.os.linux` (see `os.zig`).
//!
//! Each function takes what its Linux namesake takes and returns a `usize`
//! that `errno` decodes, so callers cannot tell the difference. Where macOS
//! lacks the call, the nearest thing it has stands in:
//!
//! - a pidfd is a kqueue that watches the process for its exit
//! - `ppoll` is `pselect`, `waitid`'s and `wait4`'s results are converted
//! - `memfd_create` is an unlinked temporary file
//! - `close_range` closes what the process table says is open
//! - the process list comes from `sysctl`, sockets from `libproc`

const std = @import("std");
const c = std.c;
const system = std.os.linux;

pub const fd_t = c.fd_t;
pub const pid_t = c.pid_t;
pub const uid_t = c.uid_t;
pub const mode_t = c.mode_t;
pub const socklen_t = c.socklen_t;
pub const timespec = c.timespec;
pub const timeval = c.timeval;
pub const pollfd = c.pollfd;
pub const rusage = c.rusage;
pub const rlimit = c.rlimit;
pub const rlimit_resource = c.rlimit_resource;
pub const sigset_t = c.sigset_t;
pub const siginfo_t = c.siginfo_t;
pub const Sigaction = c.Sigaction;
pub const termios = c.termios;
pub const sockaddr = c.sockaddr;
pub const msghdr = c.msghdr;
pub const msghdr_const = c.msghdr_const;
pub const dirent64 = c.dirent;
pub const cmsghdr = extern struct { len: u32, level: c_int, type: c_int };

pub const E = c.E;
pub const O = c.O;
pub const S = c.S;
pub const F = c.F;
pub const DT = c.DT;
pub const SA = c.SA;
pub const POLL = c.POLL;
pub const RLIM = c.RLIM;
pub const SIG = c.SIG;
pub const AF = c.AF;
pub const SOL = c.SOL;
pub const SHUT = c.SHUT;
pub const NSIG = 32;
pub const PATH_MAX = 1024;
pub const HOST_NAME_MAX = std.posix.HOST_NAME_MAX;
pub const FD_CLOEXEC = 1;
pub const R_OK = 4;
pub const W_OK = 2;

/// `Statx` and its mask are plain data; `statx` below fills them from `fstat`.
pub const Statx = system.Statx;
pub const STATX = system.STATX;
pub const statx_timestamp = system.statx_timestamp;

pub const AT = struct {
    pub const FDCWD = c.AT.FDCWD;
    pub const SYMLINK_NOFOLLOW = c.AT.SYMLINK_NOFOLLOW;
    pub const REMOVEDIR = c.AT.REMOVEDIR;
    /// Not a macOS flag: `statx` turns it into `fstat`.
    pub const EMPTY_PATH = 0x1000_0000;
};

/// Terminal `ioctl` requests, from `sys/ttycom.h`.
pub const T = struct {
    pub const IOCSCTTY = 0x20007461;
    pub const IOCNOTTY = 0x20007471;
    pub const IOCGWINSZ = 0x40087468;
    pub const IOCSWINSZ = 0x80087467;
    pub const IOCSTI = 0x80017472;
};

pub const SEEK = struct {
    pub const SET = 0;
    pub const CUR = 1;
    pub const END = 2;
};

/// The kernel has no close-on-exec socket type; `socket` and the others set
/// the flag themselves.
pub const SOCK = struct {
    pub const STREAM = 1;
    pub const CLOEXEC = 0x1000_0000;
};

pub const SO = struct {
    pub const RCVTIMEO = 0x1006;
};
pub const SCM = struct {
    pub const RIGHTS = 1;
};

pub const MSG = struct {
    pub const CTRUNC = c.MSG.CTRUNC;
    pub const DONTWAIT = c.MSG.DONTWAIT;
    /// Set per socket with `SO_NOSIGPIPE` instead, which every macOS has.
    pub const NOSIGNAL = 0;
    pub const CMSG_CLOEXEC = 0x1000_0000;
};

pub const MFD = struct {
    pub const CLOEXEC = 1;
};

/// Statuses are converted to the Linux encoding by `wait4`; the options are
/// macOS's own.
pub const W = struct {
    pub const NOHANG = 1;
    pub const UNTRACED = 2;
    pub const EXITED = 4;
    pub const STOPPED = 8;
    pub const CONTINUED = 0x10;
    pub const NOWAIT = 0x20;

    pub fn EXITSTATUS(s: u32) u8 {
        return @truncate(s >> 8);
    }
    pub fn TERMSIG(s: u32) SIG {
        return @enumFromInt(s & 0x7f);
    }
    pub fn STOPSIG(s: u32) SIG {
        return @enumFromInt(EXITSTATUS(s));
    }
    pub fn IFEXITED(s: u32) bool {
        return s & 0x7f == 0;
    }
    pub fn IFSTOPPED(s: u32) bool {
        return s & 0xff == 0x7f;
    }
    pub fn IFSIGNALED(s: u32) bool {
        return s & 0x7f != 0 and s & 0x7f != 0x7f;
    }
};

const ext = struct {
    extern "c" fn __getdirentries64(fd: c_int, buf: [*]u8, len: usize, base: *i64) isize;
    extern "c" fn _NSGetExecutablePath(buf: [*]u8, len: *u32) c_int;
    extern "c" fn _exit(status: c_int) noreturn;
    extern "c" fn access(path: [*:0]const u8, mode: c_int) c_int;
    extern "c" fn chdir(path: [*:0]const u8) c_int;
    extern "c" fn chmod(path: [*:0]const u8, mode: mode_t) c_int;
    extern "c" fn connect(fd: c_int, addr: *const anyopaque, len: socklen_t) c_int;
    extern "c" fn bind(fd: c_int, addr: *const anyopaque, len: socklen_t) c_int;
    extern "c" fn listen(fd: c_int, backlog: c_int) c_int;
    extern "c" fn accept(fd: c_int, addr: ?*anyopaque, len: ?*socklen_t) c_int;
    extern "c" fn dup(fd: c_int) c_int;
    extern "c" fn dup2(old: c_int, new: c_int) c_int;
    extern "c" fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) c_int;
    extern "c" fn faccessat(dirfd: c_int, path: [*:0]const u8, mode: c_int, flags: c_int) c_int;
    extern "c" fn fchdir(fd: c_int) c_int;
    extern "c" fn fchmod(fd: c_int, mode: mode_t) c_int;
    extern "c" fn fchmodat(dirfd: c_int, path: [*:0]const u8, mode: mode_t, flags: c_int) c_int;
    extern "c" fn flock(fd: c_int, op: c_int) c_int;
    extern "c" fn fork() c_int;
    extern "c" fn fsync(fd: c_int) c_int;
    extern "c" fn getcwd(buf: [*]u8, len: usize) ?[*:0]u8;
    extern "c" fn getgroups(len: c_int, list: [*]u32) c_int;
    extern "c" fn getpeereid(fd: c_int, uid: *u32, gid: *u32) c_int;
    extern "c" fn getpgid(pid: pid_t) pid_t;
    extern "c" fn getsid(pid: pid_t) pid_t;
    extern "c" fn getsockopt(fd: c_int, level: c_int, name: c_int, val: *anyopaque, len: *socklen_t) c_int;
    extern "c" fn grantpt(fd: c_int) c_int;
    extern "c" fn unlockpt(fd: c_int) c_int;
    extern "c" fn ptsname(fd: c_int) ?[*:0]u8;
    extern "c" fn posix_openpt(flags: c_int) c_int;
    extern "c" fn ioctl(fd: c_int, request: c_ulong, ...) c_int;
    extern "c" fn kill(pid: pid_t, sig: c_int) c_int;
    extern "c" fn lseek(fd: c_int, offset: i64, whence: c_int) i64;
    extern "c" fn mkdir(path: [*:0]const u8, mode: mode_t) c_int;
    extern "c" fn mkdirat(dirfd: c_int, path: [*:0]const u8, mode: mode_t) c_int;
    extern "c" fn mkstemp(template: [*:0]u8) c_int;
    extern "c" fn mmap(addr: ?*anyopaque, len: usize, prot: c_int, flags: c_int, fd: c_int, offset: i64) *anyopaque;
    extern "c" fn munmap(addr: *const anyopaque, len: usize) c_int;
    extern "c" fn nanosleep(req: *const timespec, rem: ?*timespec) c_int;
    extern "c" fn pause() c_int;
    extern "c" fn pipe(fds: *[2]c_int) c_int;
    extern "c" fn pread(fd: c_int, buf: [*]u8, len: usize, offset: i64) isize;
    extern "c" fn proc_pidinfo(pid: c_int, flavor: c_int, arg: u64, buf: ?*anyopaque, len: c_int) c_int;
    extern "c" fn proc_pidfdinfo(pid: c_int, fd: c_int, flavor: c_int, buf: ?*anyopaque, len: c_int) c_int;
    extern "c" fn proc_listallpids(buf: ?[*]pid_t, len: c_int) c_int;
    extern "c" fn proc_pidpath(pid: c_int, buf: [*]u8, len: u32) c_int;
    // This variant takes descriptors past 1023.
    extern "c" fn @"pselect$DARWIN_EXTSN"(n: c_int, r: ?*FdSet, w: ?*FdSet, e: ?*FdSet, timeout: ?*const timespec, mask: ?*const sigset_t) c_int;
    extern "c" fn read(fd: c_int, buf: [*]u8, len: usize) isize;
    extern "c" fn write(fd: c_int, buf: [*]const u8, len: usize) isize;
    extern "c" fn readlink(path: [*:0]const u8, buf: [*]u8, len: usize) isize;
    extern "c" fn realpath(path: [*:0]const u8, buf: [*]u8) ?[*:0]u8;
    extern "c" fn rename(from: [*:0]const u8, to: [*:0]const u8) c_int;
    extern "c" fn renameat(from_fd: c_int, from: [*:0]const u8, to_fd: c_int, to: [*:0]const u8) c_int;
    extern "c" fn rmdir(path: [*:0]const u8) c_int;
    extern "c" fn setitimer(which: c_int, new: *const anyopaque, old: ?*anyopaque) c_int;
    extern "c" fn setpgid(pid: pid_t, pgid: pid_t) c_int;
    extern "c" fn setsockopt(fd: c_int, level: c_int, name: c_int, val: *const anyopaque, len: socklen_t) c_int;
    extern "c" fn shutdown(fd: c_int, how: c_int) c_int;
    extern "c" fn statfs(path: [*:0]const u8, buf: *Statfs) c_int;
    extern "c" fn @"statfs$INODE64"(path: [*:0]const u8, buf: *Statfs) c_int;
    extern "c" fn symlink(target: [*:0]const u8, path: [*:0]const u8) c_int;
    extern "c" fn symlinkat(target: [*:0]const u8, dirfd: c_int, path: [*:0]const u8) c_int;
    extern "c" fn sysctl(name: [*]c_int, len: c_uint, old: ?*anyopaque, old_len: ?*usize, new: ?*anyopaque, new_len: usize) c_int;
    extern "c" fn tcgetattr(fd: c_int, modes: *termios) c_int;
    extern "c" fn tcsetattr(fd: c_int, action: c_int, modes: *const termios) c_int;
    extern "c" fn tcgetpgrp(fd: c_int) pid_t;
    extern "c" fn tcsetpgrp(fd: c_int, pgrp: pid_t) c_int;
    extern "c" fn ttyname(fd: c_int) ?[*:0]u8;
    extern "c" fn umask(mask: mode_t) mode_t;
    extern "c" fn unlink(path: [*:0]const u8) c_int;
    extern "c" fn unlinkat(dirfd: c_int, path: [*:0]const u8, flags: c_int) c_int;
    extern "c" fn utimensat(dirfd: c_int, path: [*:0]const u8, times: *const [2]timespec, flags: c_int) c_int;
    extern "c" fn wait4(pid: pid_t, status: *c_int, options: c_int, usage: ?*rusage) pid_t;
    extern "c" fn waitid(kind: c_int, id: c_uint, info: *siginfo_t, options: c_int) c_int;
    extern "c" fn getpwent() ?*Passwd;
    extern "c" fn getpwuid(uid: u32) ?*Passwd;
    extern "c" fn getpwnam(name: [*:0]const u8) ?*Passwd;
    extern "c" fn setpwent() void;
    extern "c" fn endpwent() void;
    extern "c" fn getgrent() ?*Group;
    extern "c" fn setgrent() void;
    extern "c" fn endgrent() void;
};

// --- results -------------------------------------------------------------------

pub fn fail(err: E) usize {
    return @bitCast(-@as(isize, @intCast(@intFromEnum(err))));
}

/// A C result as a Linux one: -1 becomes the negated `errno`.
fn ret(rc: anytype) usize {
    if (rc == -1) return fail(@enumFromInt(c._errno().*));
    return @intCast(rc);
}

pub fn errno(rc: usize) E {
    const signed: isize = @bitCast(rc);
    return if (signed > -4096 and signed < 0) @enumFromInt(-signed) else .SUCCESS;
}

/// Marks each new descriptor close-on-exec. Not atomic, as on every macOS
/// program: the shell has one thread, so nothing can fork in between.
fn closeOnExec(fd: c_int) void {
    _ = c.fcntl(fd, F.SETFD, @as(c_int, FD_CLOEXEC));
}

// --- files ---------------------------------------------------------------------

pub fn openat(dirfd: i32, path: [*:0]const u8, flags: O, mode: mode_t) usize {
    return ret(c.openat(dirfd, path, flags, @as(c_uint, mode)));
}
pub fn close(fd: i32) usize {
    return ret(c.close(fd));
}
pub fn read(fd: i32, buf: [*]u8, len: usize) usize {
    return ret(ext.read(fd, buf, len));
}
pub fn write(fd: i32, buf: [*]const u8, len: usize) usize {
    return ret(ext.write(fd, buf, len));
}
pub fn pread(fd: i32, buf: [*]u8, len: usize, offset: i64) usize {
    return ret(ext.pread(fd, buf, len, offset));
}
pub fn lseek(fd: i32, offset: i64, whence: usize) usize {
    return ret(ext.lseek(fd, offset, @intCast(whence)));
}
pub fn fsync(fd: i32) usize {
    return ret(ext.fsync(fd));
}
pub fn flock(fd: i32, op: i32) usize {
    return ret(ext.flock(fd, op));
}
pub fn fcntl(fd: i32, cmd: i32, arg: usize) usize {
    return ret(c.fcntl(fd, cmd, arg));
}
pub fn dup(fd: i32) usize {
    return ret(ext.dup(fd));
}
pub fn dup3(old: i32, new: i32, flags: u32) usize {
    if (old == new) return fail(.INVAL);
    const rc = ret(ext.dup2(old, new));
    const wanted: O = @bitCast(flags);
    if (errno(rc) == .SUCCESS and wanted.CLOEXEC) closeOnExec(new);
    return rc;
}
pub fn pipe2(fds: *[2]i32, flags: O) usize {
    const rc = ret(ext.pipe(fds));
    if (errno(rc) != .SUCCESS) return rc;
    for (fds) |fd| {
        if (flags.CLOEXEC) closeOnExec(fd);
        if (flags.NONBLOCK) setNonBlocking(fd);
    }
    return rc;
}
fn setNonBlocking(fd: i32) void {
    const now = c.fcntl(fd, F.GETFL);
    const nonblock: u32 = @bitCast(O{ .NONBLOCK = true });
    if (now >= 0) _ = c.fcntl(fd, F.SETFL, now | @as(c_int, @intCast(nonblock)));
}

/// Closes every open descriptor from `first` to `last`. The descriptor limit
/// may be a million, so this asks which ones are open.
pub fn close_range(first: i32, last: i32, _: anytype) usize {
    const FdInfo = extern struct { fd: i32, kind: u32 };
    var list: [4096]FdInfo = undefined;
    while (true) {
        const got = ext.proc_pidinfo(c.getpid(), 1, 0, &list, @sizeOf(@TypeOf(list)));
        if (got <= 0) return fail(.NOSYS);
        const count = @as(usize, @intCast(got)) / @sizeOf(FdInfo);
        var closed: usize = 0;
        for (list[0..count]) |entry| {
            if (entry.fd < first or entry.fd > last) continue;
            if (c.close(entry.fd) == 0) closed += 1;
        }
        // A full buffer may have left some out; go again while it helps.
        if (count < list.len) return 0;
        if (closed == 0) return fail(.NOSYS);
    }
}

pub fn unlink(path: [*:0]const u8) usize {
    return ret(ext.unlink(path));
}
pub fn unlinkat(dirfd: i32, path: [*:0]const u8, flags: u32) usize {
    return ret(ext.unlinkat(dirfd, path, @intCast(flags)));
}
pub fn rmdir(path: [*:0]const u8) usize {
    return ret(ext.rmdir(path));
}
pub fn mkdir(path: [*:0]const u8, mode: mode_t) usize {
    return ret(ext.mkdir(path, mode));
}
pub fn mkdirat(dirfd: i32, path: [*:0]const u8, mode: mode_t) usize {
    return ret(ext.mkdirat(dirfd, path, mode));
}
pub fn rename(from: [*:0]const u8, to: [*:0]const u8) usize {
    return ret(ext.rename(from, to));
}
pub fn renameat(from_fd: i32, from: [*:0]const u8, to_fd: i32, to: [*:0]const u8) usize {
    return ret(ext.renameat(from_fd, from, to_fd, to));
}
pub fn symlink(target: [*:0]const u8, path: [*:0]const u8) usize {
    return ret(ext.symlink(target, path));
}
pub fn symlinkat(target: [*:0]const u8, dirfd: i32, path: [*:0]const u8) usize {
    return ret(ext.symlinkat(target, dirfd, path));
}
pub fn readlink(path: [*:0]const u8, buf: [*]u8, len: usize) usize {
    return ret(ext.readlink(path, buf, len));
}
pub fn access(path: [*:0]const u8, mode: u32) usize {
    return ret(ext.access(path, @intCast(mode)));
}
pub fn faccessat(dirfd: i32, path: [*:0]const u8, mode: u32, flags: u32) usize {
    return ret(ext.faccessat(dirfd, path, @intCast(mode), @intCast(flags)));
}
pub fn chmod(path: [*:0]const u8, mode: mode_t) usize {
    return ret(ext.chmod(path, mode));
}
pub fn fchmod(fd: i32, mode: mode_t) usize {
    return ret(ext.fchmod(fd, mode));
}
pub fn fchmodat(dirfd: i32, path: [*:0]const u8, mode: mode_t) usize {
    return ret(ext.fchmodat(dirfd, path, mode, 0));
}
pub fn utimensat(dirfd: i32, path: [*:0]const u8, times: *const [2]timespec, flags: u32) usize {
    return ret(ext.utimensat(dirfd, path, times, @intCast(flags)));
}
pub fn chdir(path: [*:0]const u8) usize {
    return ret(ext.chdir(path));
}
pub fn fchdir(fd: i32) usize {
    return ret(ext.fchdir(fd));
}
/// Returns the length with the final NUL, as the Linux syscall does.
pub fn getcwd(buf: [*]u8, len: usize) usize {
    const path = ext.getcwd(buf, len) orelse return ret(@as(c_int, -1));
    return std.mem.span(path).len + 1;
}
pub fn umask(mask: u32) u32 {
    return ext.umask(@truncate(mask));
}

pub fn getdents64(fd: i32, buf: [*]u8, len: usize) usize {
    var base: i64 = 0;
    return ret(ext.__getdirentries64(fd, buf, len, &base));
}

pub fn statx(dirfd: i32, path: [*:0]const u8, flags: u32, _: STATX, out: *Statx) usize {
    var st: c.Stat = undefined;
    const rc = if (flags & AT.EMPTY_PATH != 0 and path[0] == 0)
        ret(c.fstat(dirfd, &st))
    else
        ret(c.fstatat(dirfd, path, &st, flags & ~@as(u32, AT.EMPTY_PATH)));
    if (errno(rc) != .SUCCESS) return rc;
    out.* = std.mem.zeroes(Statx);
    out.mode = st.mode;
    out.nlink = st.nlink;
    out.uid = st.uid;
    out.gid = st.gid;
    out.ino = st.ino;
    out.size = @intCast(st.size);
    out.blocks = @intCast(st.blocks);
    out.atime = .{ .sec = st.atimespec.sec, .nsec = @intCast(st.atimespec.nsec), .__pad1 = 0 };
    out.mtime = .{ .sec = st.mtimespec.sec, .nsec = @intCast(st.mtimespec.nsec), .__pad1 = 0 };
    out.ctime = .{ .sec = st.ctimespec.sec, .nsec = @intCast(st.ctimespec.nsec), .__pad1 = 0 };
    const dev: u32 = @bitCast(st.dev);
    out.dev_major = dev >> 24;
    out.dev_minor = dev & 0xff_ffff;
    return rc;
}

/// A file with no name. macOS has no memory-only one that can be mapped,
/// seeked and inherited like a file, so this is a temporary file already
/// unlinked, in `/tmp` or, where a sandbox closes that, in `$TMPDIR`.
pub fn memfd_create(_: [*:0]const u8, flags: u32) usize {
    var buf: [1024]u8 = undefined;
    var path = std.fmt.bufPrintZ(&buf, "/tmp/wsh-anon.XXXXXXXX", .{}) catch unreachable;
    var rc = ret(ext.mkstemp(path.ptr));
    if (errno(rc) != .SUCCESS) {
        const dir = c.getenv("TMPDIR") orelse return rc;
        path = std.fmt.bufPrintZ(&buf, "{s}/wsh-anon.XXXXXXXX", .{std.mem.span(dir)}) catch return rc;
        rc = ret(ext.mkstemp(path.ptr));
        if (errno(rc) != .SUCCESS) return rc;
    }
    _ = ext.unlink(path.ptr);
    if (flags & MFD.CLOEXEC != 0) closeOnExec(@intCast(rc));
    return rc;
}

/// Maps the first `len` bytes of `fd` read-only.
pub fn mapFile(fd: i32, len: usize) usize {
    const addr = @intFromPtr(ext.mmap(null, len, 1, 2, fd, 0));
    return if (addr == std.math.maxInt(usize)) ret(@as(c_int, -1)) else addr;
}
pub fn munmap(ptr: [*]const u8, len: usize) usize {
    return ret(ext.munmap(ptr, len));
}

/// `struct statfs`, of which only the flags are read.
const Statfs = extern struct {
    before: [64]u8,
    flags: u32,
    after: [2100]u8,
};

/// Whether `path` is on a file system that is not local (`MNT_LOCAL`).
pub fn onNetworkFs(path: [*:0]const u8) bool {
    var buf: Statfs align(8) = undefined;
    const rc = if (@import("builtin").cpu.arch == .x86_64) ext.@"statfs$INODE64"(path, &buf) else ext.statfs(path, &buf);
    return rc == 0 and buf.flags & 0x1000 == 0;
}

// --- time ----------------------------------------------------------------------

pub fn clock_gettime(id: c.clockid_t, out: *timespec) usize {
    return ret(c.clock_gettime(id, out));
}
pub fn nanosleep(req: *const timespec, rem: ?*timespec) usize {
    return ret(ext.nanosleep(req, rem));
}
pub fn setitimer(which: c_int, new: *const anyopaque, old: ?*anyopaque) usize {
    return ret(ext.setitimer(which, new, old));
}

// --- signals -------------------------------------------------------------------

pub fn sigaction(sig: SIG, act: ?*const Sigaction, old: ?*Sigaction) usize {
    return ret(c.sigaction(sig, act, old));
}
pub fn sigprocmask(how: u32, set: ?*const sigset_t, old: ?*sigset_t) usize {
    return ret(c.sigprocmask(@intCast(how), set, old));
}
pub fn sigemptyset() sigset_t {
    return 0;
}
pub fn sigfillset() sigset_t {
    return std.math.maxInt(sigset_t);
}
pub fn sigaddset(set: *sigset_t, sig: SIG) void {
    set.* |= @as(sigset_t, 1) << @intCast(@intFromEnum(sig) - 1);
}
pub fn kill(pid: pid_t, sig: SIG) usize {
    return killRaw(pid, @intFromEnum(sig));
}
pub fn killRaw(pid: pid_t, sig: u32) usize {
    return ret(ext.kill(pid, @intCast(@min(sig, 1000))));
}
pub fn pause() usize {
    return ret(ext.pause());
}

// --- processes -----------------------------------------------------------------

pub fn exit(status: i32) noreturn {
    ext._exit(status);
}
pub fn exit_group(status: i32) noreturn {
    ext._exit(status);
}
pub fn fork() usize {
    return ret(ext.fork());
}
pub fn execve(path: [*:0]const u8, argv: [*:null]const ?[*:0]const u8, envp: [*:null]const ?[*:0]const u8) usize {
    return ret(ext.execve(path, argv, envp));
}
pub fn getpid() pid_t {
    return c.getpid();
}
pub fn getppid() pid_t {
    return c.getppid();
}
pub fn getuid() uid_t {
    return c.getuid();
}
pub fn geteuid() uid_t {
    return c.geteuid();
}
pub fn getgid() c.gid_t {
    return c.getgid();
}
pub fn getegid() c.gid_t {
    return c.getegid();
}
pub fn getgroups(len: usize, list: [*]u32) usize {
    return ret(ext.getgroups(@intCast(len), list));
}
pub fn getpgid(pid: pid_t) usize {
    return ret(ext.getpgid(pid));
}
pub fn setpgid(pid: pid_t, pgid: pid_t) usize {
    return ret(ext.setpgid(pid, pgid));
}
pub fn getsid(pid: pid_t) usize {
    return ret(ext.getsid(pid));
}
pub fn setsid() usize {
    return ret(c.setsid());
}
pub fn getrusage(who: i32, usage: *rusage) usize {
    return ret(c.getrusage(who, usage));
}
pub fn getrlimit(resource: rlimit_resource, out: *rlimit) usize {
    return ret(c.getrlimit(resource, out));
}
pub fn prlimit(_: pid_t, resource: rlimit_resource, new: ?*const rlimit, old: ?*rlimit) usize {
    if (old) |out| {
        const rc = getrlimit(resource, out);
        if (errno(rc) != .SUCCESS) return rc;
    }
    if (new) |limit| return ret(c.setrlimit(resource, limit));
    return 0;
}
pub fn getrandom(buf: [*]u8, len: usize, _: u32) usize {
    c.arc4random_buf(buf, len);
    return len;
}

pub fn waitpid(pid: pid_t, status: *u32, options: u32) usize {
    return wait4(pid, status, options, null);
}

/// macOS reports a continued child as stopped by SIGCONT; Linux has a status
/// of its own for it.
pub fn wait4(pid: pid_t, status: *u32, options: u32, usage: ?*rusage) usize {
    var raw: c_int = 0;
    const rc = ret(ext.wait4(pid, &raw, @intCast(options), usage));
    if (errno(rc) != .SUCCESS or rc == 0) return rc;
    const bits: u32 = @bitCast(raw);
    const continued = bits & 0xff == 0x7f and W.STOPSIG(bits) == .CONT;
    status.* = if (continued) 0xffff else bits;
    return rc;
}

pub const P = enum(c_int) { ALL = 0, PID = 1, PGID = 2 };

pub fn waitid(kind: P, id: i32, info: *siginfo_t, options: u32, _: ?*rusage) usize {
    return ret(ext.waitid(@intFromEnum(kind), @bitCast(id), info, @intCast(options)));
}

// --- pidfd -----------------------------------------------------------------------

/// The process each kqueue made by `pidfd_open` watches, by descriptor.
var watched: [4096]pid_t = @splat(0);

/// A descriptor that polls readable once `pid` has exited. Unlike a pidfd it
/// is not inherited by `fork` (`os.pidfd_inherited`).
pub fn pidfd_open(pid: pid_t, _: u32) usize {
    const rc = ret(c.kqueue());
    if (errno(rc) != .SUCCESS) return rc;
    const fd: i32 = @intCast(rc);
    if (rc >= watched.len) {
        _ = c.close(fd);
        return fail(.MFILE);
    }
    closeOnExec(fd);
    var change = std.mem.zeroes(c.Kevent);
    change.ident = @intCast(pid);
    change.filter = c.EVFILT.PROC;
    change.flags = c.EV.ADD;
    change.fflags = c.NOTE.EXIT;
    const none = [0]c.Kevent{};
    var out: [0]c.Kevent = .{};
    var err = errno(ret(c.kevent(fd, @ptrCast(&change), 1, &out, 0, null)));
    // A process that exited but is not reaped cannot be watched, though it
    // is still there: a queue that is ready from the start says the same.
    if (err == .SRCH and ext.kill(pid, 0) == 0) {
        change.filter = c.EVFILT.USER;
        change.fflags = 0;
        err = errno(ret(c.kevent(fd, @ptrCast(&change), 1, &out, 0, null)));
        change.flags = 0;
        change.fflags = c.NOTE.TRIGGER;
        if (err == .SUCCESS) err = errno(ret(c.kevent(fd, @ptrCast(&change), 1, &out, 0, null)));
    }
    _ = none;
    if (err != .SUCCESS) {
        _ = c.close(fd);
        return fail(err);
    }
    watched[rc] = pid;
    return rc;
}

/// Success while the process behind `fd` runs, `SRCH` once it has exited.
pub fn pidfdProbe(fd: i32) usize {
    if (fd < 0 or fd >= watched.len) return fail(.BADF);
    var fds = [_]pollfd{.{ .fd = fd, .events = POLL.IN, .revents = 0 }};
    const ready = ret(c.poll(&fds, 1, 0));
    if (errno(ready) != .SUCCESS) return ready;
    return if (ready == 0) 0 else fail(.SRCH);
}

pub fn pidfd_send_signal(fd: i32, sig: SIG, _: ?*siginfo_t, _: u32) usize {
    const alive = pidfdProbe(fd);
    if (errno(alive) != .SUCCESS) return alive;
    return kill(watched[@intCast(fd)], sig);
}

// --- the process table ------------------------------------------------------------

pub const Process = struct {
    pid: pid_t,
    parent: pid_t,
    group: pid_t,
    uid: uid_t,
    zombie: bool,
    /// Microseconds since the epoch.
    start: u64,
    comm_buf: [17]u8,

    pub fn comm(self: *const Process) []const u8 {
        return std.mem.sliceTo(&self.comm_buf, 0);
    }
};

/// `struct kinfo_proc`: 648 bytes on both architectures. The offsets are
/// those of the SDK's `sys/sysctl.h` (`offsetof`).
const kinfo_size = 648;

fn parseKinfo(raw: *const [kinfo_size]u8) Process {
    const Read = struct {
        fn at(comptime Int: type, bytes: *const [kinfo_size]u8, offset: usize) Int {
            return std.mem.readInt(Int, bytes[offset..][0..@sizeOf(Int)], .little);
        }
    };
    return .{
        .pid = Read.at(i32, raw, 40),
        .parent = Read.at(i32, raw, 560),
        .group = Read.at(i32, raw, 564),
        .uid = Read.at(u32, raw, 392),
        .zombie = raw[36] == 5,
        .start = Read.at(u64, raw, 0) * 1_000_000 + Read.at(u32, raw, 8),
        .comm_buf = raw[243..][0..17].*,
    };
}

pub fn process(pid: pid_t) ?Process {
    var name = [_]c_int{ 1, 14, 1, pid };
    var raw: [kinfo_size]u8 align(8) = undefined;
    var len: usize = raw.len;
    if (ext.sysctl(&name, name.len, &raw, &len, null, 0) != 0 or len != kinfo_size) return null;
    return parseKinfo(&raw);
}

/// Every process, or an empty list when it cannot be read.
pub fn processes(arena: std.mem.Allocator) ![]Process {
    var name = [_]c_int{ 1, 14, 0, 0 };
    var attempt: usize = 0;
    while (attempt < 4) : (attempt += 1) {
        var len: usize = 0;
        if (ext.sysctl(&name, 3, null, &len, null, 0) != 0) return &.{};
        // Room for what starts between the two calls.
        len += 64 * kinfo_size;
        const raw = try arena.alignedAlloc(u8, .@"8", len);
        if (ext.sysctl(&name, 3, raw.ptr, &len, null, 0) != 0) continue;
        const out = try arena.alloc(Process, len / kinfo_size);
        for (out, 0..) |*entry, index| entry.* = parseKinfo(raw[index * kinfo_size ..][0..kinfo_size]);
        return out;
    }
    return &.{};
}

/// The ids of every process.
pub fn processIds(arena: std.mem.Allocator) ![]pid_t {
    var room: usize = 4096;
    while (room <= 1 << 20) : (room *= 2) {
        const list = try arena.alloc(pid_t, room);
        const got = ext.proc_listallpids(list.ptr, @intCast(room * @sizeOf(pid_t)));
        if (got <= 0) break;
        // A full list may have left some out.
        if (got < room) return list[0..@intCast(got)];
    }
    return error.Unavailable;
}

pub const ListenSocket = struct {
    port: u16,
    /// Network byte order; IPv4 fills the first four bytes.
    addr: [16]u8,
    v6: bool,
};

/// The TCP sockets `pid` listens on. Other users' processes show none.
pub fn listenSockets(arena: std.mem.Allocator, pid: pid_t, out: *std.ArrayList(ListenSocket)) !void {
    const FdInfo = extern struct { fd: i32, kind: u32 };
    var room: usize = 256;
    const list = while (true) : (room *= 4) {
        const list = try arena.alloc(FdInfo, room);
        const got = ext.proc_pidinfo(pid, 1, 0, list.ptr, @intCast(room * @sizeOf(FdInfo)));
        if (got <= 0) return;
        const count = @as(usize, @intCast(got)) / @sizeOf(FdInfo);
        if (count < room or room > 1 << 16) break list[0..count];
    };
    for (list) |entry| {
        if (entry.kind != 2) continue; // PROX_FDTYPE_SOCKET
        // `struct socket_fdinfo`, offsets from the SDK's `sys/proc_info.h`.
        var raw: [792]u8 align(8) = undefined;
        if (ext.proc_pidfdinfo(pid, entry.fd, 3, &raw, raw.len) != raw.len) continue;
        const tcp = std.mem.readInt(i32, raw[256..260], .little) == 2;
        const listening = std.mem.readInt(i32, raw[344..348], .little) == 1;
        if (!tcp or !listening) continue;
        // An `int` that holds the port in network byte order.
        const port = std.mem.readInt(u16, raw[268..270], .big);
        if (port == 0) continue;
        var socket_: ListenSocket = .{ .port = port, .addr = @splat(0), .v6 = raw[288] & 2 != 0 };
        // An IPv4 address sits in the last four of the sixteen bytes.
        if (socket_.v6) socket_.addr = raw[312..328].* else socket_.addr[0..4].* = raw[324..328].*;
        try out.append(arena, socket_);
    }
}

var os_type_buf: [32]u8 = undefined;

/// `darwin` and the kernel's major version, as in `OSTYPE`.
pub fn osType() []const u8 {
    var name = [_]c_int{ 1, 2 }; // kern.osrelease: `24.6.0`
    var release: [32]u8 = undefined;
    var len: usize = release.len;
    if (ext.sysctl(&name, name.len, &release, &len, null, 0) != 0) return "darwin";
    const major = std.mem.sliceTo(std.mem.sliceTo(release[0..len], 0), '.');
    return std.fmt.bufPrint(&os_type_buf, "darwin{s}", .{major}) catch "darwin";
}

/// The path of the running binary, symbolic links resolved. The kernel knows
/// it; the path the shell was started by may be a link that has moved on to
/// another binary since, and only stands in when the kernel has no answer.
pub fn selfExe(buf: *[PATH_MAX]u8) ?[]const u8 {
    const known = ext.proc_pidpath(c.getpid(), buf, buf.len);
    if (known > 0 and known < buf.len) return buf[0..@intCast(known)];
    var raw: [PATH_MAX]u8 = undefined;
    var len: u32 = raw.len;
    if (ext._NSGetExecutablePath(&raw, &len) != 0) return null;
    const path = ext.realpath(@ptrCast(&raw), buf) orelse return null;
    return std.mem.span(path);
}

// --- waiting -------------------------------------------------------------------

/// How many descriptors `ppoll` can wait on.
const max_waited = 1 << 14;

const FdSet = extern struct {
    bits: [max_waited / 32]u32 = @splat(0),

    fn add(self: *FdSet, fd: i32) void {
        const n: u32 = @intCast(fd);
        self.bits[n / 32] |= @as(u32, 1) << @intCast(n % 32);
    }
    fn has(self: *const FdSet, fd: i32) bool {
        const n: u32 = @intCast(fd);
        return self.bits[n / 32] & (@as(u32, 1) << @intCast(n % 32)) != 0;
    }
};

pub fn poll(fds: [*]pollfd, count: c.nfds_t, timeout: i32) usize {
    const rc = ret(c.poll(fds, count, timeout));
    if (errno(rc) != .SUCCESS or rc == 0) return rc;
    // `poll` refuses `/dev/tty`, which `select` can wait on.
    for (fds[0..count]) |entry| {
        if (entry.revents & POLL.NVAL == 0 or entry.fd >= max_waited) continue;
        if (c.fcntl(entry.fd, F.GETFD) < 0) continue;
        if (timeout < 0) return ppoll(fds, count, null, null);
        const limit: timespec = .{ .sec = @divTrunc(timeout, 1000), .nsec = @as(isize, @rem(timeout, 1000)) * 1_000_000 };
        return ppoll(fds, count, &limit, null);
    }
    return rc;
}

pub fn ppoll(fds: [*]pollfd, count: c.nfds_t, timeout: ?*const timespec, mask: ?*const sigset_t) usize {
    var readable: FdSet = .{};
    var writable: FdSet = .{};
    var top: i32 = -1;
    for (fds[0..count]) |*entry| {
        entry.revents = 0;
        if (entry.fd < 0) continue;
        if (entry.fd >= max_waited) return fail(.INVAL);
        if (entry.events & POLL.IN != 0) readable.add(entry.fd);
        if (entry.events & POLL.OUT != 0) writable.add(entry.fd);
        top = @max(top, entry.fd);
    }
    const rc = ret(ext.@"pselect$DARWIN_EXTSN"(top + 1, &readable, &writable, null, timeout, mask));
    if (errno(rc) != .SUCCESS) return rc;
    var ready: usize = 0;
    for (fds[0..count]) |*entry| {
        if (entry.fd < 0) continue;
        if (readable.has(entry.fd)) entry.revents |= POLL.IN;
        if (writable.has(entry.fd)) entry.revents |= POLL.OUT;
        if (entry.revents != 0) ready += 1;
    }
    return ready;
}

// --- terminals -----------------------------------------------------------------

pub fn tcgetattr(fd: i32, modes: *termios) usize {
    return ret(ext.tcgetattr(fd, modes));
}
pub fn tcsetattr(fd: i32, action: std.posix.TCSA, modes: *const termios) usize {
    return ret(ext.tcsetattr(fd, @intCast(@intFromEnum(action)), modes));
}
pub fn tcgetpgrp(fd: i32, out: *pid_t) usize {
    const rc = ret(ext.tcgetpgrp(fd));
    if (errno(rc) != .SUCCESS) return rc;
    out.* = @intCast(rc);
    return 0;
}
pub fn tcsetpgrp(fd: i32, pgrp: *const pid_t) usize {
    return ret(ext.tcsetpgrp(fd, pgrp.*));
}
pub fn ioctl(fd: i32, request: u32, arg: usize) usize {
    return ret(ext.ioctl(fd, request, arg));
}

/// The path of the terminal `fd` is.
pub fn ttyName(fd: i32) ?[]const u8 {
    return std.mem.span(ext.ttyname(fd) orelse return null);
}

pub const Pty = struct { master: i32, slave: i32 };

/// A new pseudo-terminal, both ends close-on-exec.
pub fn openPty() ?Pty {
    const flags: u32 = @bitCast(O{ .ACCMODE = .RDWR, .NOCTTY = true });
    const master = ext.posix_openpt(@intCast(flags));
    if (master < 0) return null;
    closeOnExec(master);
    const slave: usize = slave: {
        if (ext.grantpt(master) != 0 or ext.unlockpt(master) != 0) break :slave fail(.IO);
        const path = ext.ptsname(master) orelse break :slave fail(.IO);
        break :slave openat(AT.FDCWD, path, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0);
    };
    if (errno(slave) != .SUCCESS) {
        _ = c.close(master);
        return null;
    }
    return .{ .master = master, .slave = @intCast(slave) };
}

// --- sockets -------------------------------------------------------------------

/// Writing to a socket whose peer is gone must fail, not raise SIGPIPE.
fn prepareSocket(fd: i32, kind: u32) void {
    const on: c_int = 1;
    _ = ext.setsockopt(fd, SOL.SOCKET, c.SO.NOSIGPIPE, &on, @sizeOf(c_int));
    if (kind & SOCK.CLOEXEC != 0) closeOnExec(fd);
}
pub fn socket(domain: u32, kind: u32, protocol: u32) usize {
    const rc = ret(c.socket(domain, kind & ~@as(u32, SOCK.CLOEXEC), protocol));
    if (errno(rc) == .SUCCESS) prepareSocket(@intCast(rc), kind);
    return rc;
}
pub fn socketpair(domain: u32, kind: u32, protocol: u32, fds: *[2]i32) usize {
    const rc = ret(c.socketpair(domain, kind & ~@as(u32, SOCK.CLOEXEC), protocol, fds));
    if (errno(rc) == .SUCCESS) for (fds) |fd| prepareSocket(fd, kind);
    return rc;
}
pub fn accept4(fd: i32, addr: ?*sockaddr, len: ?*socklen_t, flags: u32) usize {
    const rc = ret(ext.accept(fd, addr, len));
    if (errno(rc) == .SUCCESS) prepareSocket(@intCast(rc), flags);
    return rc;
}
pub fn connect(fd: i32, addr: *const anyopaque, len: socklen_t) usize {
    return ret(ext.connect(fd, addr, len));
}
pub fn bind(fd: i32, addr: *const anyopaque, len: socklen_t) usize {
    return ret(ext.bind(fd, addr, len));
}
pub fn listen(fd: i32, backlog: u32) usize {
    return ret(ext.listen(fd, @intCast(backlog)));
}
pub fn shutdown(fd: i32, how: i32) usize {
    return ret(ext.shutdown(fd, how));
}
pub fn setsockopt(fd: i32, level: i32, name: u32, val: [*]const u8, len: socklen_t) usize {
    return ret(ext.setsockopt(fd, level, @intCast(name), val, len));
}
pub fn peerUid(fd: i32) ?u32 {
    var uid: u32 = 0;
    var gid: u32 = 0;
    return if (ext.getpeereid(fd, &uid, &gid) == 0) uid else null;
}
pub fn sendmsg(fd: i32, msg: *const msghdr_const, flags: u32) usize {
    if (flags & MSG.DONTWAIT == 0) return ret(c.sendmsg(fd, msg, flags));
    // Sending ignores `MSG_DONTWAIT` here; only the descriptor's own flag
    // keeps a full socket from blocking.
    const nonblock: c_int = @bitCast(O{ .NONBLOCK = true });
    const before = c.fcntl(fd, F.GETFL);
    if (before < 0) return ret(before);
    if (before & nonblock == 0) _ = c.fcntl(fd, F.SETFL, before | nonblock);
    const rc = ret(c.sendmsg(fd, msg, flags));
    if (before & nonblock == 0) _ = c.fcntl(fd, F.SETFL, before);
    return rc;
}
pub fn recvmsg(fd: i32, msg: *msghdr, flags: u32) usize {
    const rc = ret(c.recvmsg(fd, msg, flags & ~@as(u32, MSG.CMSG_CLOEXEC)));
    if (errno(rc) != .SUCCESS or flags & MSG.CMSG_CLOEXEC == 0) return rc;
    const control: [*]const u8 = @ptrCast(msg.control orelse return rc);
    var at: usize = 0;
    while (at + @sizeOf(cmsghdr) <= msg.controllen) {
        const head: *align(1) const cmsghdr = @ptrCast(control + at);
        if (head.len < @sizeOf(cmsghdr) or at + head.len > msg.controllen) break;
        if (head.level == SOL.SOCKET and head.type == SCM.RIGHTS) {
            var i: usize = at + @sizeOf(cmsghdr);
            while (i + 4 <= at + head.len) : (i += 4) closeOnExec(std.mem.readInt(i32, (control + i)[0..4], .little));
        }
        at += std.mem.alignForward(usize, head.len, 4);
    }
    return rc;
}

// --- accounts ------------------------------------------------------------------

const Passwd = extern struct {
    name: ?[*:0]const u8,
    passwd: ?[*:0]const u8,
    uid: u32,
    gid: u32,
    change: i64,
    class: ?[*:0]const u8,
    gecos: ?[*:0]const u8,
    dir: ?[*:0]const u8,
    shell: ?[*:0]const u8,
    expire: i64,
};
const Group = extern struct {
    name: ?[*:0]const u8,
    passwd: ?[*:0]const u8,
    gid: u32,
    members: ?[*:null]const ?[*:0]const u8,
};

fn text(field: ?[*:0]const u8) []const u8 {
    return if (field) |f| std.mem.span(f) else "";
}

fn passwdLine(arena: std.mem.Allocator, out: *std.ArrayList(u8), entry: *const Passwd) !void {
    try out.print(arena, "{s}:x:{d}:{d}:{s}:{s}:{s}\n", .{ text(entry.name), entry.uid, entry.gid, text(entry.gecos), text(entry.dir), text(entry.shell) });
}

/// Asks for one account when only one is wanted: listing a company directory
/// can take seconds.
pub fn passwdText(arena: std.mem.Allocator, wanted: @import("../os.zig").Account) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    switch (wanted) {
        .uid => |uid| if (ext.getpwuid(uid)) |entry| try passwdLine(arena, &out, entry),
        .name => |name| if (ext.getpwnam(try arena.dupeZ(u8, name))) |entry| try passwdLine(arena, &out, entry),
        .all => {
            ext.setpwent();
            defer ext.endpwent();
            while (ext.getpwent()) |entry| try passwdLine(arena, &out, entry);
        },
    }
    return out.items;
}

pub fn groupText(arena: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    ext.setgrent();
    defer ext.endgrent();
    while (ext.getgrent()) |entry| {
        try out.print(arena, "{s}:x:{d}:\n", .{ text(entry.name), entry.gid });
    }
    return out.items;
}

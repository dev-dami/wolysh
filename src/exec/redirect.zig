const std = @import("std");
const os = @import("../base/os.zig");
const linux = os.linux;
const ast = @import("../lang/ast.zig");
const expand_mod = @import("../shell/expand.zig");
const proc = @import("../base/proc.zig");
const shellmod = @import("../shell/shell.zig");
const errnoText = @import("../base/errno.zig").errnoText;
const sys = @import("../base/sys.zig");
const value_mod = @import("../base/value.zig");

const Shell = shellmod.Shell;

pub const Error = expand_mod.Error || std.Io.Writer.Error || error{ExecutionFailed};

/// Temporary descriptors live at or above this number, clear of the ones
/// scripts name, so the child can put each redirection in place without
/// overwriting the source of a later one.
const temp_floor = 64;
/// `{name}>file` descriptors are allocated from here, as in bash.
const named_floor = 10;

pub const Fds = struct {
    in: i32,
    out: i32,
    err: i32,
};

/// A logical descriptor above 2 and what backs it while an in-process command
/// runs; `actual` is -1 when the command closes it.
pub const High = struct {
    fd: i32,
    actual: i32,
};

/// A `{name}>file` descriptor allocated in the shell (-1 when only the
/// command has it, see `placeNamed`), and what `name` held before (null when
/// it was unset). `previous` is the whole value, so an
/// array named by `{v}` comes back as an array.
pub const Named = struct {
    fd: i32,
    name: []const u8,
    previous: ?value_mod.Value,

    /// Bash performs the redirection in the forked child, so the shell keeps
    /// neither the descriptor nor the variable once the child has started.
    pub fn release(self: Named, sh: *Shell) void {
        if (self.fd >= 0) _ = linux.close(self.fd);
        if (self.previous) |previous| {
            sh.assignVar(self.name, previous) catch {};
        } else {
            _ = sh.unsetVar(self.name);
        }
    }
};

pub fn releaseNamed(sh: *Shell, named: []const Named) void {
    var index = named.len;
    while (index > 0) {
        index -= 1;
        named[index].release(sh);
    }
}

pub const Prepared = struct {
    fds: Fds,
    redirects: []const proc.Redirection,
    high: []const High = &.{},
    /// `{name}` descriptors this command allocated in the shell, for the
    /// caller to release when the command runs in a forked child.
    named: []const Named = &.{},

    /// Puts the descriptors above 2 in place for a builtin, function or group
    /// that runs in the shell itself. Standard descriptors travel through
    /// `Shell.default_*` instead. Call `restore` on the result afterwards.
    pub fn enter(self: *const Prepared, arena: std.mem.Allocator) Error!Saved {
        var saved: std.ArrayList(SavedFd) = .empty;
        errdefer (Saved{ .entries = saved.items }).restore();
        for (self.high) |entry| {
            var previous: i32 = -1;
            var cloexec = false;
            const flags = linux.fcntl(entry.fd, linux.F.GETFD, 0);
            if (linux.errno(flags) == .SUCCESS) {
                cloexec = flags & linux.FD_CLOEXEC != 0;
                previous = sys.duplicateAbove(entry.fd, temp_floor) orelse return error.ExecutionFailed;
            }
            try saved.append(arena, .{ .fd = entry.fd, .saved = previous, .cloexec = cloexec });
            if (entry.actual < 0) {
                _ = linux.close(entry.fd);
            } else if (linux.errno(linux.dup3(entry.actual, entry.fd, 0)) != .SUCCESS) {
                return error.ExecutionFailed;
            }
        }
        return .{ .entries = saved.items };
    }
};

/// What the child must reopen itself when the path named one of the shell's
/// descriptors (`/dev/stdout`, `/dev/fd/N`) or a FIFO: see
/// `proc.Redirection.reopen`.
const Reopen = struct {
    /// Set by the caller.
    runner: Runner = .shell,
    fd: i32 = -1,
    flags: u32 = 0,
    path: [:0]const u8 = "",
    /// `{v}<&N`: the logical descriptor the child duplicates onto `v`'s, when
    /// the parent's copy may not be what the child has at `N`.
    dup: i32 = -1,
};

/// Who runs the command whose redirections are applied.
pub const Runner = enum {
    /// This process, or a child it waits for.
    shell,
    /// A child the shell does not wait for: a FIFO is opened there.
    background,
    /// A pipeline stage or coprocess: as `background`, and the child wires its
    /// own pipes before the redirections, so a path naming one of its
    /// descriptors is opened there, not against the shell's.
    stage,
};

const SavedFd = struct { fd: i32, saved: i32, cloexec: bool };

pub const Saved = struct {
    entries: []const SavedFd,

    pub fn restore(self: Saved) void {
        var index = self.entries.len;
        while (index > 0) {
            index -= 1;
            const entry = self.entries[index];
            if (entry.saved < 0) {
                _ = linux.close(entry.fd);
                continue;
            }
            const flags: u32 = if (entry.cloexec) @bitCast(linux.O{ .CLOEXEC = true }) else 0;
            _ = linux.dup3(entry.saved, entry.fd, flags);
            _ = linux.close(entry.saved);
        }
    }
};

/// Logical descriptor -> the descriptor that currently backs it, in the order
/// the command's redirections set them.
const Map = struct {
    entries: std.ArrayList(High) = .empty,
    /// Descriptors this command closed that it never saw open. Nothing is
    /// closed for them, but a later `/dev/fd/N` must still find them closed
    /// rather than a shell temporary that happens to hold the number
    /// (`v=64; cmd >f {v}>&- >/dev/fd/64`), as in Bash.
    closed: std.ArrayList(i32) = .empty,

    fn set(self: *Map, arena: std.mem.Allocator, fd: i32, actual: i32) Error!void {
        self.reopen(fd);
        for (self.entries.items) |*entry| {
            if (entry.fd == fd) {
                entry.actual = actual;
                return;
            }
        }
        try self.entries.append(arena, .{ .fd = fd, .actual = actual });
    }

    fn closeFree(self: *Map, arena: std.mem.Allocator, fd: i32) Error!void {
        if (!self.isClosed(fd)) try self.closed.append(arena, fd);
    }

    fn reopen(self: *Map, fd: i32) void {
        for (self.closed.items, 0..) |item, index| {
            if (item == fd) {
                _ = self.closed.swapRemove(index);
                return;
            }
        }
    }

    /// True when this command closed `fd`, whether or not it was open.
    fn isClosed(self: *const Map, fd: i32) bool {
        if (self.get(fd)) |actual| return actual < 0;
        return std.mem.indexOfScalar(i32, self.closed.items, fd) != null;
    }

    fn get(self: *const Map, fd: i32) ?i32 {
        for (self.entries.items) |entry| {
            if (entry.fd == fd) return entry.actual;
        }
        return null;
    }

    /// What `fd` names right now: an earlier redirection of this command, or
    /// a descriptor the shell keeps open for scripts.
    fn resolve(self: *const Map, fd: i32) ?i32 {
        if (self.get(fd)) |actual| return if (actual >= 0) actual else null;
        if (std.mem.indexOfScalar(i32, self.closed.items, fd) != null) return null;
        if (fd > 2 and isScriptFd(fd)) return fd;
        return null;
    }

    fn high(self: *const Map, arena: std.mem.Allocator) Error![]const High {
        var out: std.ArrayList(High) = .empty;
        for (self.entries.items) |entry| {
            if (entry.fd > 2) try out.append(arena, entry);
        }
        return out.toOwnedSlice(arena);
    }
};

/// True for an open descriptor a script may name. The shell's own descriptors
/// are close-on-exec; `exec 3>file`, `{fd}>file` and inherited ones are not.
fn isScriptFd(fd: i32) bool {
    const flags = linux.fcntl(fd, linux.F.GETFD, 0);
    if (linux.errno(flags) != .SUCCESS) return false;
    return flags & linux.FD_CLOEXEC == 0;
}

pub fn apply(
    sh: *Shell,
    arena: std.mem.Allocator,
    redirects: []const ast.Redirect,
    opened: *std.ArrayList(i32),
    runner: Runner,
) Error!Prepared {
    if (redirects.len == 0) return .{ .fds = .{ .in = sh.default_in, .out = sh.default_out, .err = sh.default_err }, .redirects = &.{} };
    return applyEach(sh, arena, redirects, opened, runner);
}

/// Not inlined: a command without redirections must not carry this frame.
noinline fn applyEach(sh: *Shell, arena: std.mem.Allocator, redirects: []const ast.Redirect, opened: *std.ArrayList(i32), runner: Runner) Error!Prepared {
    var work: Work = .{ .opened = opened };
    try work.map.set(arena, 0, sh.default_in);
    try work.map.set(arena, 1, sh.default_out);
    try work.map.set(arena, 2, sh.default_err);
    const floor = tempFloor(redirects);
    // A later redirection may fail (`{v}>file <missing`): nothing is returned
    // for the caller to release, so give back what was allocated so far. Bash
    // forks first, so the shell keeps neither the descriptor nor `v`.
    errdefer releaseNamed(sh, work.named.items);

    for (redirects) |redirect| {
        if (redirect.fd_var.len != 0) {
            try applyNamed(sh, arena, redirect, floor, runner, &work);
            continue;
        }
        const target_fd = redirect.targetFd();
        try checkTarget(sh, target_fd);

        if (redirect.kind.duplicates()) {
            try duplicate(sh, arena, redirect, target_fd, floor, &work.map, opened, &work.actions, runner);
            continue;
        }

        var reopen: Reopen = .{ .runner = runner };
        const source = try openTarget(sh, arena, redirect, floor, &work.map, &reopen);
        try opened.append(arena, source);
        try bind(arena, &work.map, &work.actions, target_fd, source, reopen);
    }

    return .{ .fds = try current(sh, &work.map, floor, opened, arena), .redirects = try work.actions.toOwnedSlice(arena), .high = try work.map.high(arena), .named = try work.named.toOwnedSlice(arena) };
}

/// What `apply` builds up while it walks a command's redirections.
const Work = struct {
    map: Map = .{},
    actions: std.ArrayList(proc.Redirection) = .empty,
    named: std.ArrayList(Named) = .empty,
    opened: *std.ArrayList(i32),
};

/// `{v}>file`, `{v}>&-`: a descriptor the shell picks and names in `v`.
fn applyNamed(sh: *Shell, arena: std.mem.Allocator, redirect: ast.Redirect, floor: i32, runner: Runner, work: *Work) Error!void {
    const map = &work.map;
    const actions = &work.actions;
    const previous: ?value_mod.Value = if (sh.getVar(redirect.fd_var)) |v| try shellmod.cloneValue(arena, v) else null;
    // Room first: once `openNamed` has allocated the descriptor, an
    // allocation failure would abandon it.
    try work.named.ensureUnusedCapacity(arena, 1);
    var reopen: Reopen = .{ .runner = runner };
    switch (try namedSource(sh, arena, redirect, map, &reopen)) {
        // Under a command the close belongs to that command, as Bash
        // does it: the shell keeps its copy (`exec {v}>&-` closes it).
        .close => |fd| try closeLogical(arena, fd, map, actions),
        .open => |source| {
            defer if (source.owned) {
                _ = linux.close(source.fd);
            };
            const slot = try placeNamed(sh, arena, redirect.fd_var, source.fd, floor, map, work.opened, actions);
            work.named.appendAssumeCapacity(.{ .fd = if (slot.in_shell) slot.fd else -1, .name = redirect.fd_var, .previous = previous });
            // `{v}</dev/stdin` in a forked stage names the stream the
            // stage wires, which only the child sees: it reopens it
            // over `v`'s descriptor.
            if (reopen.dup >= 0) try actions.append(arena, .{ .target = slot.fd, .source = reopen.dup });
            if (reopen.fd >= 0) try actions.append(arena, .{ .target = slot.fd, .source = slot.fd, .reopen = reopen.fd, .reopen_flags = reopen.flags, .reopen_path = reopen.path });
            // Then `v`'s descriptor is one the child wires, so a later
            // copy of it (`{v}<&0 3<&$v`) or `/dev/fd/$v` names the
            // child's stream, not the parent's, as in Bash. Only a
            // forked stage runs these actions; `enter` never sees it.
            if (((runner == .stage and (reopen.dup >= 0 or reopen.fd >= 0)) or reopen.fd == proc.Redirection.named_path) and map.get(slot.fd) == null) try map.set(arena, slot.fd, slot.fd);
            if (source.moved) |moved| try closeLogical(arena, moved, map, actions);
        },
    }
}

/// Dups `source` onto `target_fd` in the child, then releases the temporary
/// descriptor immediately: later duplications name a descriptor by its
/// logical number, which the child has already put in place by then.
fn bind(arena: std.mem.Allocator, map: *Map, actions: *std.ArrayList(proc.Redirection), target_fd: i32, source: i32, reopen: Reopen) Error!void {
    try map.set(arena, target_fd, source);
    try actions.append(arena, .{ .target = target_fd, .source = source, .reopen = reopen.fd, .reopen_flags = reopen.flags, .reopen_path = reopen.path });
    try actions.append(arena, .{ .target = source, .source = source, .close_source = true });
}

/// `N>&M` / `N<&M`: point descriptor N at whatever M currently names. `-`
/// closes N, `M-` moves M to N, and `>&file` is `&>file`.
fn duplicate(
    sh: *Shell,
    arena: std.mem.Allocator,
    redirect: ast.Redirect,
    target_fd: i32,
    floor: i32,
    map: *Map,
    opened: *std.ArrayList(i32),
    actions: *std.ArrayList(proc.Redirection),
    runner: Runner,
) Error!void {
    const text = try expand_mod.expandLiteral(sh, arena, redirect.target);
    const spec = parseDupTarget(text) orelse {
        if (redirect.kind != .out_dup or target_fd != 1) return reportAmbiguous(sh, text);
        var reopen: Reopen = .{ .runner = runner };
        const source = try openPath(sh, arena, .out, text, floor, map, &reopen);
        try opened.append(arena, source);
        try bind(arena, map, actions, 1, source, reopen);
        try map.set(arena, 2, source);
        try actions.append(arena, .{ .target = 2, .source = 1 });
        return;
    };

    switch (spec) {
        .close => try closeLogical(arena, target_fd, map, actions),
        .fd, .move => |source_fd| {
            // A descriptor the shell never opened cannot be duplicated: `2>&9`
            // is an error rather than a silent no-op.
            const actual = map.resolve(source_fd) orelse return reportFd(sh, source_fd, "Bad file descriptor");
            // Later redirections of this command may repoint `source_fd`; the
            // copy keeps what it names now for in-process commands.
            const snapshot = sys.duplicateAbove(actual, @intCast(floor)) orelse return reportFd(sh, source_fd, "Bad file descriptor");
            try opened.append(arena, snapshot);
            try map.set(arena, target_fd, snapshot);
            // The child applies this after its own descriptors are wired
            // (pipeline pipes, earlier in this list), so it names the logical
            // descriptor rather than the concrete one the parent resolved.
            // A script descriptor this command never touched is the same in
            // both, and a later `{v}>&N-` may close the shell's copy before
            // the child starts, so the child takes the snapshot instead.
            const child_source = if (source_fd > 2 and map.get(source_fd) == null) snapshot else source_fd;
            try actions.append(arena, .{ .target = target_fd, .source = child_source });
            if (spec == .move and source_fd != target_fd) {
                try closeLogical(arena, source_fd, map, actions);
            }
        },
    }
}

/// Closes logical `fd` for this command: the child closes it, standard
/// descriptors included, and an in-process command finds it closed (`enter`).
/// Closing what the command does not see open does nothing, as in Bash. No
/// action is queued then, so a temporary that took the free number (`v=64;
/// cmd {v}>&- >f`) is not closed before the child duplicates it; the map
/// only notes that the number is closed for this command.
fn closeLogical(arena: std.mem.Allocator, fd: i32, map: *Map, actions: *std.ArrayList(proc.Redirection)) Error!void {
    if (map.resolve(fd) == null) return map.closeFree(arena, fd);
    try map.set(arena, fd, -1);
    try actions.append(arena, .{ .target = fd, .source = -1 });
}

/// The descriptors an in-process command uses for 0-2. One this command
/// closed is an inert descriptor there: reading or writing it fails with
/// EBADF, just as a closed descriptor would. The child closes the real one.
fn current(sh: *Shell, map: *const Map, floor: i32, opened: *std.ArrayList(i32), arena: std.mem.Allocator) Error!Fds {
    var fds: [3]i32 = undefined;
    for (&fds, 0..) |*slot, index| {
        const fd: i32 = @intCast(index);
        slot.* = map.get(fd).?;
        if (slot.* >= 0) continue;
        const rc = os.openInert();
        const err = linux.errno(rc);
        if (err != .SUCCESS) return reportFd(sh, fd, errnoText(err));
        slot.* = try moveAbove(sh, @intCast(rc), floor);
        try opened.append(arena, slot.*);
    }
    return .{ .in = fds[0], .out = fds[1], .err = fds[2] };
}

/// Temporaries go above every descriptor the command names explicitly.
fn tempFloor(redirects: []const ast.Redirect) i32 {
    var floor: i32 = temp_floor;
    for (redirects) |redirect| {
        if (redirect.fd >= floor) floor = redirect.fd + 1;
    }
    return floor;
}

const DupTarget = union(enum) {
    close,
    fd: i32,
    /// `N>&M-`: duplicate M, then close it.
    move: i32,
};

fn parseDupTarget(text: []const u8) ?DupTarget {
    if (std.mem.eql(u8, text, "-")) return .close;
    if (text.len > 1 and text[text.len - 1] == '-') {
        return .{ .move = parseFd(text[0 .. text.len - 1]) orelse return null };
    }
    return .{ .fd = parseFd(text) orelse return null };
}

fn parseFd(text: []const u8) ?i32 {
    if (text.len == 0 or text.len > 9) return null;
    var value: i32 = 0;
    for (text) |c| {
        if (c < '0' or c > '9') return null;
        value = value * 10 + (c - '0');
    }
    return value;
}

/// A target descriptor must exist in the process's descriptor table.
fn checkTarget(sh: *Shell, fd: i32) Error!void {
    var limit: linux.rlimit = undefined;
    const too_big = fd >= 0 and linux.errno(linux.getrlimit(.NOFILE, &limit)) == .SUCCESS and
        @as(u64, @intCast(fd)) >= limit.cur;
    if (fd >= 0 and !too_big) return;
    return reportFd(sh, fd, "Bad file descriptor");
}

fn reportFd(sh: *Shell, fd: i32, reason: []const u8) Error {
    var buf: [128]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, "wsh: {d}: {s}\n", .{ fd, reason }) catch "wsh: bad file descriptor\n";
    sys.writeStr(sh.default_err, message);
    return error.ExecutionFailed;
}

fn reportAmbiguous(sh: *Shell, text: []const u8) Error {
    reportPath(sh, text, "ambiguous redirect");
    return error.ExecutionFailed;
}

fn reportPath(sh: *Shell, path: []const u8, reason: []const u8) void {
    var buf: [640]u8 = undefined;
    const message = std.fmt.bufPrint(&buf, "wsh: {s}: {s}\n", .{ path, reason }) catch "wsh: cannot open file\n";
    sys.writeStr(sh.default_err, message);
}

/// Opens the file, here-document or here-string a redirection names, as a
/// close-on-exec descriptor at or above `floor`.
fn openTarget(sh: *Shell, arena: std.mem.Allocator, redirect: ast.Redirect, floor: i32, map: ?*const Map, reopen: ?*Reopen) Error!i32 {
    switch (redirect.kind) {
        .here_doc, .here_string => {
            const body = if (redirect.kind == .here_doc)
                try hereDocBody(sh, arena, redirect)
            else
                try std.fmt.allocPrint(arena, "{s}\n", .{try expand_mod.expandLiteral(sh, arena, redirect.target)});
            const fd = sys.createAnonymousFile(body) orelse {
                sys.writeStr(sh.default_err, "wsh: cannot prepare here-document\n");
                return error.ExecutionFailed;
            };
            return moveAbove(sh, fd, floor);
        },
        else => {
            const path = try expand_mod.expandLiteral(sh, arena, redirect.target);
            return openPath(sh, arena, redirect.kind, path, floor, map, reopen);
        },
    }
}

/// `/dev/stdin`, `/dev/stdout`, `/dev/stderr` and `/dev/fd/N` name the shell's
/// own descriptors as a redirection sees them, as in Bash. A function or group
/// redirection only repoints the shell's logical 0-2 (`default_in` and
/// friends), so the literal path would reach the process's real descriptor
/// instead. Reopen through `/proc/self/fd` on the descriptor the logical one
/// stands for, which keeps open-by-path semantics (pipes, truncation).
fn specialFdPath(sh: *Shell, arena: std.mem.Allocator, map: ?*const Map, path: []const u8) Error!?SpecialFd {
    const logical: i32 = if (std.mem.eql(u8, path, "/dev/stdin"))
        0
    else if (std.mem.eql(u8, path, "/dev/stdout"))
        1
    else if (std.mem.eql(u8, path, "/dev/stderr"))
        2
    else if (std.mem.startsWith(u8, path, "/dev/fd/"))
        parseFd(path["/dev/fd/".len..]) orelse return null
    else
        return null;
    // A descriptor this command closed (`3>&- >/dev/fd/3`) is not the parent's
    // descriptor of that number any more; as in Bash the open fails.
    if (map) |m| {
        if (m.isClosed(logical)) {
            reportPath(sh, path, "No such file or directory");
            return error.ExecutionFailed;
        }
    }
    const actual = if (map) |m| (m.resolve(logical) orelse switch (logical) {
        0, 1, 2 => shellFd(sh, logical),
        else => return null,
    }) else switch (logical) {
        0, 1, 2 => shellFd(sh, logical),
        else => return null,
    };
    return .{
        .path = try std.fmt.allocPrintSentinel(arena, os.fd_dir ++ "/{d}", .{actual}, 0),
        .logical = logical,
        // A script descriptor the command has not redirected is the shell's
        // own in the child too. Later `{v}` redirections, which the parent
        // performs, may close or reuse its number before the child starts,
        // so only what the child wires itself is reopened there.
        .child_wired = logical <= 2 or (if (map) |m| m.get(logical) != null else false),
    };
}

const SpecialFd = struct { path: [:0]const u8, logical: i32, child_wired: bool };

fn openPath(sh: *Shell, arena: std.mem.Allocator, kind: ast.RedirectKind, path: []const u8, floor: i32, map: ?*const Map, reopen: ?*Reopen) Error!i32 {
    const special = try specialFdPath(sh, arena, map, path);
    const name = try arena.dupeZ(u8, path);
    const z = if (special) |s| s.path else name;
    // Only what the child wires itself is reopened there (see `SpecialFd`).
    const child = if (special) |s| (if (s.child_wired) s else null) else null;
    const fifo = special == null and reopen != null and reopen.?.runner != .shell and isFifo(z);
    const base: linux.O = .{ .CLOEXEC = true };
    var flags = base;
    switch (kind) {
        .in, .in_dup => flags.ACCMODE = .RDONLY,
        .read_write => {
            flags.ACCMODE = .RDWR;
            flags.CREAT = true;
        },
        .out_append, .err_append => {
            flags.ACCMODE = .WRONLY;
            flags.CREAT = true;
            flags.APPEND = true;
        },
        .out, .err_out, .out_dup => {
            if (sh.options.noclobber and !fifo) return finishSpecial(openNoClobber(sh, z, path, floor), child, reopen, flags, .out, name);
            flags.ACCMODE = .WRONLY;
            flags.CREAT = true;
            flags.TRUNC = true;
        },
        else => {
            flags.ACCMODE = .WRONLY;
            flags.CREAT = true;
            flags.TRUNC = true;
        },
    }
    if (fifo) {
        const note = reopen.?;
        note.fd = proc.Redirection.named_path;
        var child_flags = flags;
        child_flags.CLOEXEC = false;
        note.flags = @bitCast(child_flags);
        note.path = name;
    }
    // In a pipeline stage `/dev/stdout` may be the stage's pipe rather than
    // the shell's file, so truncating here would empty the wrong one (`echo
    // a >/dev/fd/1 | cat` inside `{ ...; } >o`). The parent's open only holds
    // the place; the child truncates what the path names for it.
    var parent_flags = flags;
    if (child != null and reopen != null and reopen.?.runner == .stage) parent_flags.TRUNC = false;
    // /dev/null holds the place of a FIFO: opening one can wait for good.
    const rc = linux.openat(linux.AT.FDCWD, if (fifo) "/dev/null" else z.ptr, parent_flags, 0o644);
    const err = linux.errno(rc);
    if (err != .SUCCESS) {
        reportPath(sh, path, errnoText(err));
        return error.ExecutionFailed;
    }
    return finishSpecial(moveAbove(sh, @intCast(rc), floor), child, reopen, flags, kind, name);
}

fn isFifo(path: [:0]const u8) bool {
    var st: linux.Statx = undefined;
    return linux.errno(linux.statx(linux.AT.FDCWD, path.ptr, 0, .{ .TYPE = true }, &st)) == .SUCCESS and linux.S.ISFIFO(st.mode);
}

/// Tells the caller to have the child reopen the descriptor a special path
/// named, against the child's own descriptors. The child never creates: the
/// path names an open descriptor. It truncates only in a forked stage, where
/// the parent did not; elsewhere the parent's open already did.
fn finishSpecial(result: Error!i32, special: ?SpecialFd, reopen: ?*Reopen, flags: linux.O, kind: ast.RedirectKind, path: [:0]const u8) Error!i32 {
    const fd = try result;
    const note = reopen orelse return fd;
    const info = special orelse return fd;
    var child = flags;
    child.CREAT = false;
    child.TRUNC = flags.TRUNC and note.runner == .stage;
    child.EXCL = false;
    child.CLOEXEC = false;
    switch (kind) {
        .in, .in_dup => child.ACCMODE = .RDONLY,
        .read_write => child.ACCMODE = .RDWR,
        else => child.ACCMODE = .WRONLY,
    }
    note.fd = info.logical;
    note.flags = @bitCast(child);
    note.path = path;
    return fd;
}

/// `set -C`: `>` creates a new file but refuses to truncate an existing
/// regular one. Devices such as /dev/null stay writable.
fn openNoClobber(sh: *Shell, z: [:0]const u8, path: []const u8, floor: i32) Error!i32 {
    const create: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true, .CLOEXEC = true };
    const rc = linux.openat(linux.AT.FDCWD, z.ptr, create, 0o644);
    var err = linux.errno(rc);
    if (err == .SUCCESS) return moveAbove(sh, @intCast(rc), floor);
    if (err == .EXIST) {
        var st: linux.Statx = undefined;
        if (linux.errno(linux.statx(linux.AT.FDCWD, z.ptr, 0, .{ .TYPE = true, .MODE = true }, &st)) == .SUCCESS and
            st.mode & linux.S.IFMT == linux.S.IFREG)
        {
            reportPath(sh, path, "cannot overwrite existing file");
            return error.ExecutionFailed;
        }
        const existing = linux.openat(linux.AT.FDCWD, z.ptr, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
        err = linux.errno(existing);
        if (err == .SUCCESS) return moveAbove(sh, @intCast(existing), floor);
    }
    reportPath(sh, path, errnoText(err));
    return error.ExecutionFailed;
}

fn moveAbove(sh: *Shell, fd: i32, floor: i32) Error!i32 {
    if (fd >= floor) return fd;
    const moved = sys.duplicateAbove(fd, @intCast(floor));
    _ = linux.close(fd);
    return moved orelse return reportFd(sh, floor, "Too many open files");
}

fn hereDocBody(sh: *Shell, arena: std.mem.Allocator, redirect: ast.Redirect) Error![]const u8 {
    if (redirect.expand_body) return expand_mod.expandHereDoc(sh, arena, redirect.body);
    return redirect.body;
}

// --- persistent redirections ------------------------------------------------

/// The descriptor that stands for logical `fd` in this shell right now: a
/// braced group or function call may have pointed 0-2 elsewhere.
fn shellFd(sh: *const Shell, fd: i32) i32 {
    return switch (fd) {
        0 => sh.default_in,
        1 => sh.default_out,
        2 => sh.default_err,
        else => fd,
    };
}

/// `exec` with redirections: each one changes the shell's own descriptors, in
/// order, so builtins and every later child see the result.
pub fn applyPersistent(sh: *Shell, arena: std.mem.Allocator, redirects: []const ast.Redirect) Error!void {
    for (redirects) |redirect| try persistOne(sh, arena, redirect);
}

fn persistOne(sh: *Shell, arena: std.mem.Allocator, redirect: ast.Redirect) Error!void {
    if (redirect.fd_var.len != 0) {
        switch (try namedSource(sh, arena, redirect, null, null)) {
            .close => |fd| _ = linux.close(fd),
            .open => |source| {
                defer if (source.owned) {
                    _ = linux.close(source.fd);
                };
                const rc = linux.fcntl(source.fd, linux.F.DUPFD, named_floor);
                const err = linux.errno(rc);
                if (err != .SUCCESS) return reportFd(sh, named_floor, errnoText(err));
                try assignNamed(sh, redirect.fd_var, @intCast(rc), true);
                // `exec {v}>&4-` leaves the shell without 4, as Bash does.
                if (source.moved) |moved| _ = linux.close(shellFd(sh, moved));
            },
        }
        return;
    }
    const target_fd = redirect.targetFd();
    try checkTarget(sh, target_fd);

    if (!redirect.kind.duplicates()) {
        const source = try openTarget(sh, arena, redirect, temp_floor, null, null);
        defer _ = linux.close(source);
        return install(sh, source, target_fd);
    }

    const text = try expand_mod.expandLiteral(sh, arena, redirect.target);
    const spec = parseDupTarget(text) orelse {
        if (redirect.kind != .out_dup or target_fd != 1) return reportAmbiguous(sh, text);
        const source = try openPath(sh, arena, .out, text, temp_floor, null, null);
        defer _ = linux.close(source);
        try install(sh, source, 1);
        return install(sh, source, 2);
    };
    switch (spec) {
        .close => _ = linux.close(shellFd(sh, target_fd)),
        .fd, .move => |source_fd| {
            const source = shellFd(sh, source_fd);
            const usable = if (source_fd > 2) isScriptFd(source) else linux.errno(linux.fcntl(source, linux.F.GETFD, 0)) == .SUCCESS;
            if (!usable) return reportFd(sh, source_fd, "Bad file descriptor");
            try install(sh, source, target_fd);
            if (spec == .move and source_fd != target_fd) _ = linux.close(source);
        },
    }
}

/// Points logical descriptor `target_fd` at `source` for good.
fn install(sh: *Shell, source: i32, target_fd: i32) Error!void {
    const real = shellFd(sh, target_fd);
    if (real == source) return;
    const err = linux.errno(linux.dup3(source, real, 0));
    if (err != .SUCCESS) return reportFd(sh, target_fd, errnoText(err));
    // A descriptor standing in for 0-2 inside a group stays private to the
    // shell, like the one it replaced.
    if (target_fd <= 2 and real != target_fd) _ = linux.fcntl(real, linux.F.SETFD, linux.FD_CLOEXEC);
}

const NamedSource = union(enum) {
    /// `{name}>&-`: the descriptor `name` holds.
    close: i32,
    /// What `{name}` gets a copy of; `owned` when it was opened for this,
    /// `moved` the descriptor a `{name}>&N-` closes afterwards.
    open: struct { fd: i32, owned: bool, moved: ?i32 = null },
};

/// What a `{name}` redirection points `name` at. `map` is the command's
/// descriptor state for one that is not `exec`.
fn namedSource(sh: *Shell, arena: std.mem.Allocator, redirect: ast.Redirect, map: ?*const Map, reopen: ?*Reopen) Error!NamedSource {
    if (!redirect.kind.duplicates()) {
        return .{ .open = .{ .fd = try openTarget(sh, arena, redirect, temp_floor, map, reopen), .owned = true } };
    }
    const text = try expand_mod.expandLiteral(sh, arena, redirect.target);
    const spec = parseDupTarget(text) orelse return reportAmbiguous(sh, text);
    const source_fd = switch (spec) {
        .close => return .{ .close = namedFd(sh, arena, redirect.fd_var) orelse return reportAmbiguous(sh, redirect.fd_var) },
        .fd, .move => |fd| fd,
    };
    const moved: ?i32 = if (spec == .move) source_fd else null;
    if (map) |m| {
        // As `duplicate` does: the child's 0-2 are wired by the stage
        // (pipes), so it duplicates its own, not the parent's.
        if (reopen) |note| {
            if (source_fd <= 2 or m.get(source_fd) != null) note.dup = source_fd;
        }
        // What an earlier redirection of this command made of it.
        const actual = m.resolve(source_fd) orelse return reportFd(sh, source_fd, "Bad file descriptor");
        return .{ .open = .{ .fd = actual, .owned = false, .moved = moved } };
    }
    const actual = shellFd(sh, source_fd);
    const usable = if (source_fd > 2) isScriptFd(actual) else linux.errno(linux.fcntl(actual, linux.F.GETFD, 0)) == .SUCCESS;
    if (!usable) return reportFd(sh, source_fd, "Bad file descriptor");
    return .{ .open = .{ .fd = actual, .owned = false, .moved = moved } };
}

const NamedSlot = struct { fd: i32, in_shell: bool };

/// Gives a command's `{name}` the lowest descriptor at 10 or above that is
/// free as the command sees it, as Bash allocates after the command's earlier
/// redirections: one the command closed counts as free (`{v}>&- {w}>g`).
/// A number the shell has no use for is taken in the shell, where the child
/// inherits it and Bash leaves it open after a builtin or group. One the
/// shell still holds is the command's alone: a temporary the child, or
/// `enter`, puts in place, and the shell's own is back once the command ends.
fn placeNamed(
    sh: *Shell,
    arena: std.mem.Allocator,
    name: []const u8,
    source: i32,
    floor: i32,
    map: *Map,
    opened: *std.ArrayList(i32),
    actions: *std.ArrayList(proc.Redirection),
) Error!NamedSlot {
    var fd: i32 = named_floor;
    while (true) : (fd += 1) {
        if (map.get(fd)) |actual| {
            if (actual < 0) break;
            continue;
        }
        if (linux.errno(linux.fcntl(fd, linux.F.GETFD, 0)) != .SUCCESS) break;
    }
    if (map.get(fd) == null) {
        const rc = linux.fcntl(source, linux.F.DUPFD, @intCast(fd));
        const err = linux.errno(rc);
        if (err != .SUCCESS) return reportFd(sh, named_floor, errnoText(err));
        try assignNamed(sh, name, @intCast(rc), true);
        return .{ .fd = @intCast(rc), .in_shell = true };
    }
    const temp = sys.duplicateAbove(source, @intCast(floor)) orelse return reportFd(sh, named_floor, "Too many open files");
    try opened.append(arena, temp);
    try bind(arena, map, actions, fd, temp, .{});
    try assignNamed(sh, name, fd, false);
    return .{ .fd = fd, .in_shell = false };
}

/// Records `fd` in `name`. On failure a descriptor `owned` by the shell is
/// closed again.
fn assignNamed(sh: *Shell, name: []const u8, fd: i32, owned: bool) Error!void {
    var buf: [16]u8 = undefined;
    const digits = std.fmt.bufPrint(&buf, "{d}", .{fd}) catch unreachable;
    sh.assignVar(name, .{ .string = digits }) catch {
        if (owned) _ = linux.close(fd);
        reportPath(sh, name, "readonly variable");
        return error.ExecutionFailed;
    };
}

fn namedFd(sh: *Shell, arena: std.mem.Allocator, name: []const u8) ?i32 {
    const text = if (sh.getVar(name)) |v| v.renderAlloc(arena) catch return null else sh.getEnv(name) orelse return null;
    return parseFd(std.mem.trim(u8, text, " \t"));
}

// --- tests ------------------------------------------------------------------

const testing = std.testing;
const testShell = @import("../testing.zig").shell;
const exec = @import("exec.zig");
const fs = @import("../base/fs.zig");

/// A shell whose error output goes to /dev/null, so expected failures stay
/// quiet. The descriptors used below sit well above anything the test runner
/// holds open.
fn quietShell() !Shell {
    var sh = try testShell();
    exec.install(&sh);
    sh.default_err = sys.openWrite("/dev/null", false) orelse return error.SkipZigTest;
    return sh;
}

fn expectFile(path: [:0]const u8, expected: []const u8) !void {
    const data = (try fs.readFileAlloc(testing.allocator, path, 4096)) orelse return error.TestUnexpectedResult;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings(expected, data);
}

test "noclobber refuses to truncate an existing regular file" {
    var sh = try quietShell();
    defer sh.deinit();
    defer _ = linux.close(sh.default_err);
    const path = "zig-cache-noclobber-test.txt";
    defer _ = fs.removeFile(path);

    try testing.expectEqual(@as(u8, 0), exec.runSource(&sh, "echo one > zig-cache-noclobber-test.txt\n"));
    sh.options.noclobber = true;
    try testing.expectEqual(@as(u8, 1), exec.runSource(&sh, "echo two > zig-cache-noclobber-test.txt\n"));
    try testing.expectEqual(@as(u8, 1), exec.runSource(&sh, "echo two &> zig-cache-noclobber-test.txt\n"));
    try expectFile(path, "one\n");
    try testing.expectEqual(@as(u8, 0), exec.runSource(&sh, "echo three >> zig-cache-noclobber-test.txt\n"));
    try testing.expectEqual(@as(u8, 0), exec.runSource(&sh, "echo quiet > /dev/null\n"));
    try testing.expectEqual(@as(u8, 0), exec.runSource(&sh, "echo four >| zig-cache-noclobber-test.txt\n"));
    try expectFile(path, "four\n");
}

// The children write through /dev/fd because dash, Ubuntu's /bin/sh, only
// accepts descriptors 0-9 in a redirection.
test "exec redirections persist for builtins and children" {
    var sh = try quietShell();
    defer sh.deinit();
    defer _ = linux.close(sh.default_err);
    const path = "zig-cache-exec-redirect-test.txt";
    defer _ = fs.removeFile(path);

    try testing.expectEqual(@as(u8, 0), exec.runSource(&sh, "exec 47>zig-cache-exec-redirect-test.txt\n"));
    try testing.expectEqual(@as(u8, 0), exec.runSource(&sh, "echo builtin >&47\n/bin/sh -c 'echo child >>/dev/fd/47'\n"));
    try testing.expectEqual(@as(u8, 0), exec.runSource(&sh, "exec 47>&-\n"));
    try expectFile(path, "builtin\nchild\n");
    try testing.expectEqual(@as(u8, 1), exec.runSource(&sh, "echo gone >&47\n"));
}

test "named descriptors are allocated, recorded and closed" {
    var sh = try quietShell();
    defer sh.deinit();
    defer _ = linux.close(sh.default_err);
    const path = "zig-cache-named-fd-test.txt";
    defer _ = fs.removeFile(path);

    try testing.expectEqual(@as(u8, 0), exec.runSource(&sh, "exec {wshfd}>zig-cache-named-fd-test.txt\necho named >&$wshfd\n"));
    const fd = try std.fmt.parseInt(i32, sh.getVar("wshfd").?.string, 10);
    try testing.expect(fd >= named_floor);
    try testing.expect(isScriptFd(fd));
    try testing.expectEqual(@as(u8, 0), exec.runSource(&sh, "exec {wshfd}>&-\n"));
    try testing.expect(!isScriptFd(fd));
    try expectFile(path, "named\n");
}

test "a group's numbered descriptor reaches the commands inside it" {
    var sh = try quietShell();
    defer sh.deinit();
    defer _ = linux.close(sh.default_err);
    const path = "zig-cache-group-fd-test.txt";
    defer _ = fs.removeFile(path);

    const status = exec.runSource(&sh, "{ echo inner >&48; /bin/sh -c 'echo child >>/dev/fd/48'; } 48>zig-cache-group-fd-test.txt\n");
    try testing.expectEqual(@as(u8, 0), status);
    try expectFile(path, "inner\nchild\n");
    // The descriptor does not outlive the group.
    try testing.expect(!isScriptFd(48));
}

test "exec inside a redirected group changes only the group's output" {
    var sh = try quietShell();
    defer sh.deinit();
    defer _ = linux.close(sh.default_err);
    const outer = "zig-cache-exec-group-outer.txt";
    const inner = "zig-cache-exec-group-inner.txt";
    defer _ = fs.removeFile(outer);
    defer _ = fs.removeFile(inner);

    const status = exec.runSource(&sh, "{ echo first; exec >zig-cache-exec-group-inner.txt; echo second; } >zig-cache-exec-group-outer.txt\n");
    try testing.expectEqual(@as(u8, 0), status);
    try expectFile(outer, "first\n");
    try expectFile(inner, "second\n");
    try testing.expectEqual(@as(i32, 1), sh.default_out);
}

test "duplicating an unopened descriptor fails" {
    var sh = try quietShell();
    defer sh.deinit();
    defer _ = linux.close(sh.default_err);
    try testing.expectEqual(@as(u8, 1), exec.runSource(&sh, "echo hi >&49\n"));
    // Only `>&word` (descriptor 1) means `&>word`; elsewhere a word is ambiguous.
    try testing.expectEqual(@as(u8, 1), exec.runSource(&sh, "echo hi 2>&not-a-descriptor\n"));
}

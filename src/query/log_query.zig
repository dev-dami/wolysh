//! Answers small questions about command output (a summary within a
//! byte budget, the failed tests, the lines matching a query) so an agent
//! does not have to read a whole log. The `out` builtin and `run logs` both ask
//! here. Files are mapped rather than read, and the queries themselves live in
//! `output_query.zig`.

const std = @import("std");
const os = @import("../base/os.zig");
const linux = os.linux;
const sys = @import("../base/sys.zig");
const proc = @import("../base/proc.zig");
const regex = @import("../base/regex.zig");
const log_args = @import("log_args.zig");
const log_report = @import("log_report.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
pub const Call = log_args.Call;
pub const Options = log_args.Options;

/// Answers the question in `call.argv` about a file or standard input. Returns
/// the exit status.
pub fn run(call: Call) u8 {
    var arena_state = std.heap.ArenaAllocator.init(call.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    return switch (parse(call, arena)) {
        .status => |status| status,
        .options => |opts| answer(call, arena, opts),
    };
}

pub const Parsed = union(enum) {
    options: Options,
    /// Nothing left to do: help was shown, or the arguments were wrong.
    status: u8,
};

pub fn parse(call: Call, arena: Allocator) Parsed {
    const opts = log_args.parse(call, arena) catch |err| switch (err) {
        error.Help => {
            sys.writeStr(call.stdout, log_args.usage);
            return .{ .status = 0 };
        },
        error.Usage => return .{ .status = 2 },
        error.OutOfMemory => return .{ .status = 1 },
    };
    return .{ .options = opts };
}

pub fn answer(call: Call, arena: Allocator, opts: Options) u8 {
    var input = loadInput(call, arena, opts) orelse return 2;
    defer input.deinit(call.gpa);

    var buf: [64 * 1024]u8 = undefined;
    var out = FdWriter.init(call.stdout, &buf);
    const status = log_report.write(call, arena, opts, input.bytes, &out.interface) catch |err| switch (err) {
        error.WriteFailed => if (out.broken_pipe) 1 else {
            call.err("wsh: out: write error\n");
            return 1;
        },
        error.OutOfMemory => {
            call.err("wsh: out: out of memory\n");
            return 1;
        },
        else => {
            log_args.fail(call, &.{regex.errorMessage(@errorCast(err))});
            return 2;
        },
    };
    out.interface.flush() catch {
        if (!out.broken_pipe) call.err("wsh: out: write error\n");
        return 1;
    };
    return status;
}

const Input = struct {
    bytes: []const u8 = "",
    mapped: ?[]const u8 = null,
    owned: ?[]u8 = null,

    fn deinit(self: *Input, gpa: Allocator) void {
        if (self.mapped) |m| _ = linux.munmap(m.ptr, m.len);
        if (self.owned) |o| gpa.free(o);
    }
};

noinline fn loadInput(call: Call, arena: Allocator, opts: Options) ?Input {
    if (opts.file) |file| {
        const path = arena.dupeZ(u8, file) catch return null;
        return loadPath(call, path, opts.run orelse file);
    }
    if (sys.isTty(call.stdin)) {
        call.err("wsh: out: standard input is a terminal; pipe output in or use --file or --run\n");
        return null;
    }
    return loadFd(call, call.stdin, "standard input");
}

noinline fn loadPath(call: Call, path: [:0]const u8, label: []const u8) ?Input {
    const rc = linux.openat(linux.AT.FDCWD, path.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    const err = linux.errno(rc);
    if (err != .SUCCESS) {
        log_args.fail(call, &.{ label, ": ", proc.errorText(err) });
        return null;
    }
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    return loadFd(call, fd, label);
}

/// Maps a regular file (from the descriptor's current offset) and reads
/// anything else, such as a pipe.
noinline fn loadFd(call: Call, fd: i32, label: []const u8) ?Input {
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .MODE = true, .SIZE = true }, &st)) == .SUCCESS) {
        const kind = st.mode & linux.S.IFMT;
        if (kind == linux.S.IFDIR) {
            log_args.fail(call, &.{ label, ": Is a directory" });
            return null;
        }
        if (kind == linux.S.IFREG and st.size > 0) {
            const offset_rc = linux.lseek(fd, 0, linux.SEEK.CUR);
            const offset: u64 = if (linux.errno(offset_rc) == .SUCCESS) @intCast(offset_rc) else 0;
            const size: usize = @intCast(st.size);
            const addr = if (os.is_darwin) linux.mapFile(fd, size) else linux.mmap(null, size, .{ .READ = true }, .{ .TYPE = .PRIVATE, .POPULATE = true }, fd, 0);
            if (linux.errno(addr) == .SUCCESS) {
                const ptr: [*]const u8 = @ptrFromInt(addr);
                const mapped = ptr[0..size];
                // Consume the input, as reading it would.
                _ = linux.lseek(fd, 0, linux.SEEK.END);
                return .{ .bytes = mapped[@min(offset, size)..], .mapped = mapped };
            }
        }
    }
    // A bigger pipe buffer means fewer wakeups while a writer streams a
    // large log in; it is only a hint, so failure does not matter.
    if (!os.is_darwin) _ = linux.fcntl(fd, linux.F.SETPIPE_SZ, 1 << 20);
    var data: std.ArrayList(u8) = .empty;
    while (true) {
        data.ensureUnusedCapacity(call.gpa, 1 << 20) catch {
            data.deinit(call.gpa);
            call.err("wsh: out: out of memory\n");
            return null;
        };
        const spare = data.unusedCapacitySlice();
        const rc = linux.read(fd, spare.ptr, spare.len);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS) {
            data.deinit(call.gpa);
            log_args.fail(call, &.{ label, ": ", proc.errorText(err) });
            return null;
        }
        if (rc == 0) break;
        data.items.len += rc;
    }
    const owned = data.toOwnedSlice(call.gpa) catch {
        data.deinit(call.gpa);
        return null;
    };
    return .{ .bytes = owned, .owned = owned };
}

/// A buffered writer onto a descriptor through `sys.writeAll`.
const FdWriter = struct {
    fd: i32,
    broken_pipe: bool = false,
    interface: Writer,

    fn init(fd: i32, buffer: []u8) FdWriter {
        return .{ .fd = fd, .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn send(self: *FdWriter, bytes: []const u8) Writer.Error!void {
        switch (sys.writeAll(self.fd, bytes)) {
            .ok => {},
            .broken_pipe => {
                self.broken_pipe = true;
                return error.WriteFailed;
            },
            .failed => return error.WriteFailed,
        }
    }

    fn drain(w: *Writer, data: []const []const u8, splat: usize) Writer.Error!usize {
        const self: *FdWriter = @alignCast(@fieldParentPtr("interface", w));
        try self.send(w.buffer[0..w.end]);
        w.end = 0;
        var written: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.send(bytes);
            written += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| try self.send(pattern);
        return written + pattern.len * splat;
    }
};

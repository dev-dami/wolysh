//! `read` and `mapfile`/`readarray`: delimited input from a file descriptor.
//!
//! Pipes and terminals are read one byte at a time so nothing past the
//! delimiter is consumed; seekable inputs (files, here-documents) are read in
//! chunks and the unused tail is given back with `lseek`, like bash does.

const std = @import("std");
const linux = @import("../base/os.zig").linux;
const validName = @import("../base/names.zig").validName;
const common = @import("common.zig");
const Ctx = @import("../exec/builtin.zig").Ctx;
const options = @import("options.zig");
const shellmod = @import("../shell/shell.zig");
const value = @import("../base/value.zig");
const sys = @import("../base/sys.zig");
const arith = @import("../shell/arith.zig");
const input_mod = @import("read/input.zig");
const mapfile_mod = @import("read/mapfile.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const interrupt_status = input_mod.interrupt_status;
const Input = input_mod.Input;
const now = input_mod.now;
const parseFd = input_mod.parseFd;
const parseTimeout = input_mod.parseTimeout;
const TerminalMode = input_mod.TerminalMode;
const readRecord = input_mod.readRecord;

pub const mapfile = mapfile_mod.mapfile;

/// Current `IFS`: a shell variable first, then the environment (where
/// command-prefix assignments live), then the POSIX default.
pub fn currentIfs(sh: *Shell, arena: Allocator) Allocator.Error![]const u8 {
    if (sh.getVar("IFS")) |v| {
        return switch (v) {
            .string => |s| s,
            else => v.renderAlloc(arena) catch return error.OutOfMemory,
        };
    }
    return sh.getEnv("IFS") orelse " \t\n";
}

// --- read --------------------------------------------------------------------

const read_usage = "wsh: read: usage: read [-rseE] [-i text] [-a array] [-d delim] [-n nchars] [-N nchars] [-p prompt] [-t timeout] [-u fd] [name ...]\n";

/// The bytes of one record, with a flag per byte saying whether a backslash
/// escaped it (escaped bytes never split fields).
pub const Line = struct {
    bytes: std.ArrayList(u8) = .empty,
    escaped: std.ArrayList(bool) = .empty,

    pub fn append(self: *Line, arena: Allocator, c: u8, escaped: bool) Allocator.Error!void {
        try self.bytes.append(arena, c);
        try self.escaped.append(arena, escaped);
    }
};

const Options = struct {
    raw: bool = false,
    silent: bool = false,
    array: ?[]const u8 = null,
    delim: u8 = '\n',
    nchars: ?usize = null,
    exact: bool = false,
    prompt: ?[]const u8 = null,
    timeout: ?i128 = null,
    fd: i32 = 0,
    shown: i32 = 0,
    editing: bool = false,
    initial: ?[]const u8 = null,
    names: []const []const u8 = &.{},
};

/// Fills `opts` from the command line; the status to exit with once an error
/// has been reported.
fn parseArgs(ctx: Ctx, opts: *Options) ?u8 {
    opts.fd = ctx.stdin;
    var parser = options.Parser.init(ctx.argv, "ra:d:n:N:p:st:u:ei:E");
    while (true) {
        switch (parser.next()) {
            .end => break,
            .invalid => |c| return common.badOption(ctx, "read", c, read_usage),
            .missing => |c| {
                ctx.errFmt("wsh: read: -{c}: option requires an argument\n", .{c});
                ctx.err(read_usage);
                return 2;
            },
            .option => |c| switch (c) {
                'r' => opts.raw = true,
                's' => opts.silent = true,
                'a' => opts.array = parser.optarg,
                'd' => opts.delim = if (parser.optarg.len == 0) 0 else parser.optarg[0],
                'n', 'N' => {
                    opts.nchars = std.fmt.parseInt(usize, parser.optarg, 10) catch {
                        ctx.errFmt("wsh: read: {s}: invalid number\n", .{parser.optarg});
                        return 1;
                    };
                    opts.exact = c == 'N';
                },
                'p' => opts.prompt = parser.optarg,
                't' => opts.timeout = parseTimeout(parser.optarg) orelse {
                    ctx.errFmt("wsh: read: {s}: invalid timeout specification\n", .{parser.optarg});
                    return 1;
                },
                'u' => {
                    opts.fd = parseFd(ctx, "read", parser.optarg) orelse return 1;
                    opts.shown = opts.fd;
                },
                // Line editing is the terminal driver's (erase, kill-word,
                // kill-line); `-i` queues its text as if it had been typed.
                'e', 'E' => opts.editing = true,
                'i' => opts.initial = parser.optarg,
                else => unreachable,
            },
        }
    }

    opts.names = parser.rest();
    for (opts.names) |name| {
        if (!validName(name)) {
            ctx.errFmt("wsh: read: `{s}': not a valid identifier\n", .{name});
            return 1;
        }
    }
    if (opts.array) |name| {
        if (!validName(name)) {
            ctx.errFmt("wsh: read: `{s}': not a valid identifier\n", .{name});
            return 1;
        }
    }
    return null;
}

pub fn read(ctx: Ctx) u8 {
    var opts: Options = .{};
    if (parseArgs(ctx, &opts)) |status| return status;
    const fd = opts.fd;
    const nchars = opts.nchars;
    const delim = opts.delim;

    // `-t 0` only asks whether input is waiting.
    if (opts.timeout) |t| {
        if (t == 0) {
            var fds = [_]linux.pollfd{.{ .fd = fd, .events = linux.POLL.IN, .revents = 0 }};
            const rc = linux.poll(&fds, 1, 0);
            return if (linux.errno(rc) == .SUCCESS and rc != 0) 0 else 1;
        }
    }

    const is_tty = sys.isTty(fd);
    // Clear ECHO before the prompt appears, as Bash does: anyone who types as
    // soon as they see the prompt (a script on a pty, a fast typist) must not
    // have the first bytes echoed because the mode change came a moment late.
    const terminal = if (is_tty) TerminalMode.enter(fd, opts.silent, nchars != null or delim != '\n') else TerminalMode{ .fd = fd };
    defer terminal.leave();
    if (opts.prompt) |text| {
        if (is_tty) ctx.err(text);
    }
    if (opts.editing and is_tty) {
        if (opts.initial) |text| queueInput(fd, text, nchars, delim);
    }

    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var input = Input.init(ctx.sh, fd);
    input.shown = opts.shown;
    if (opts.timeout) |t| input.deadline = now() + t;
    var line = Line{};
    const status = readRecord(ctx, &input, arena, &line, .{
        .raw = opts.raw,
        .delim = delim,
        .nchars = nchars,
        .exact = opts.exact,
    }) catch {
        input.finish();
        ctx.err("wsh: read: out of memory\n");
        return 1;
    };
    input.finish();
    if (status == interrupt_status) return status;
    if (status == 2) return 1;

    const assigned = assignRecord(ctx, arena, &line, opts.names, opts.array, opts.exact) catch {
        ctx.err("wsh: read: out of memory\n");
        return 1;
    };
    return if (assigned) status else 1;
}

/// Pushes `text` onto the terminal's input queue (`TIOCSTI`), so it appears
/// on the line being read. Best effort: some kernels disable the ioctl.
fn queueInput(fd: i32, text: []const u8, limit: ?usize, delim: u8) void {
    // Only what `read` will consume may be queued: anything past `-n`/`-N`
    // characters or the delimiter would be left for the next command.
    const capped = if (limit) |n| text[0..@min(n, text.len)] else text;
    for (capped) |*byte| {
        if (byte.* == delim) return;
        // A control byte would act on the line discipline (newline submits,
        // Ctrl-D ends input) or leave commands queued, so queueing stops there.
        if ((byte.* < 0x20 and byte.* != '\t') or byte.* == 0x7f) return;
        if (linux.errno(linux.ioctl(fd, linux.T.IOCSTI, @intFromPtr(byte))) != .SUCCESS) return;
    }
}

fn isIfsWhitespace(c: u8, ifs: []const u8) bool {
    return (c == ' ' or c == '\t' or c == '\n') and std.mem.indexOfScalar(u8, ifs, c) != null;
}

/// Splits records the way bash's `read` does.
const Splitter = struct {
    line: *const Line,
    ifs: []const u8,
    pos: usize = 0,

    fn isDelim(self: *const Splitter, i: usize) bool {
        return !self.line.escaped.items[i] and std.mem.indexOfScalar(u8, self.ifs, self.line.bytes.items[i]) != null;
    }

    fn isSpace(self: *const Splitter, i: usize) bool {
        return !self.line.escaped.items[i] and isIfsWhitespace(self.line.bytes.items[i], self.ifs);
    }

    fn skipSpace(self: *Splitter) void {
        while (self.pos < self.line.bytes.items.len and self.isSpace(self.pos)) self.pos += 1;
    }

    fn atEnd(self: *const Splitter) bool {
        return self.pos >= self.line.bytes.items.len;
    }

    /// One field, then its delimiter: IFS whitespace, at most one other IFS
    /// character, and the whitespace after it.
    fn field(self: *Splitter) []const u8 {
        const bytes = self.line.bytes.items;
        const start = self.pos;
        while (self.pos < bytes.len and !self.isDelim(self.pos)) self.pos += 1;
        const word = bytes[start..self.pos];
        self.skipSpace();
        if (self.pos < bytes.len and self.isDelim(self.pos) and !self.isSpace(self.pos)) {
            self.pos += 1;
            self.skipSpace();
        }
        return word;
    }

    /// The rest of the record for the last name: a lone trailing field loses
    /// its delimiter, otherwise only trailing IFS whitespace is removed.
    fn remainder(self: *Splitter) []const u8 {
        const bytes = self.line.bytes.items;
        const start = self.pos;
        const word = self.field();
        if (self.atEnd()) return word;
        var end = bytes.len;
        while (end > start and self.isSpace(end - 1)) end -= 1;
        self.pos = bytes.len;
        return bytes[start..end];
    }
};

/// Assigns a record to the requested variables. Returns false after
/// reporting a readonly variable.
fn assignRecord(ctx: Ctx, arena: Allocator, line: *const Line, names: []const []const u8, array: ?[]const u8, exact: bool) Allocator.Error!bool {
    const sh = ctx.sh;
    if (array) |name| {
        const ifs = try currentIfs(sh, arena);
        var items: std.ArrayList(value.Value) = .empty;
        var splitter = Splitter{ .line = line, .ifs = ifs };
        splitter.skipSpace();
        while (!splitter.atEnd()) try items.append(arena, .{ .string = splitter.field() });
        return assign(ctx, name, .{ .list = items.items });
    }
    if (names.len == 0) return assign(ctx, "REPLY", .{ .string = line.bytes.items });
    if (exact) {
        // `-N` assigns exactly what was read, unsplit.
        if (!try assign(ctx, names[0], .{ .string = line.bytes.items })) return false;
        for (names[1..]) |name| {
            if (!try assign(ctx, name, .{ .string = "" })) return false;
        }
        return true;
    }

    const ifs = try currentIfs(sh, arena);
    var splitter = Splitter{ .line = line, .ifs = ifs };
    splitter.skipSpace();
    for (names, 0..) |name, i| {
        const text = if (i + 1 == names.len) splitter.remainder() else splitter.field();
        if (!try assign(ctx, name, .{ .string = text })) return false;
    }
    return true;
}

fn assign(ctx: Ctx, name: []const u8, val: value.Value) Allocator.Error!bool {
    ctx.sh.assignVar(name, val) catch |err| switch (err) {
        error.ReadonlyVariable => {
            ctx.errFmt("wsh: {s}: {s}: readonly variable\n", .{ ctx.argv[0], name });
            return false;
        },
        error.OutOfMemory => return error.OutOfMemory,
        // A `declare -i` variable's arithmetic failed.
        error.InvalidArithmetic, error.DivisionByZero => {
            ctx.errFmt("wsh: {s}\n", .{arith.errorMessage()});
            return false;
        },
        // Already reported by the expansion that failed.
        else => return false,
    };
    return true;
}

pub fn inputPipe(input: []const u8) !i32 {
    var fds: [2]i32 = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    if (input.len != 0) _ = linux.write(fds[1], input.ptr, input.len);
    _ = linux.close(fds[1]);
    return fds[0];
}

fn runRead(sh: *Shell, input: []const u8, argv: []const []const u8) !u8 {
    const fd = try inputPipe(input);
    defer _ = linux.close(fd);
    return read(.{ .sh = sh, .argv = argv, .stdin = fd, .stderr = -1 });
}

test "read splits on IFS, honours -r and returns 1 at end of input" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();

    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "one two three\n", &.{ "read", "a", "b" }));
    try testing.expectEqualStrings("one", sh.getVar("a").?.string);
    try testing.expectEqualStrings("two three", sh.getVar("b").?.string);

    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "  hello  \n", &.{ "read", "line" }));
    try testing.expectEqualStrings("hello", sh.getVar("line").?.string);

    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "  hello  \n", &.{"read"}));
    try testing.expectEqualStrings("  hello  ", sh.getVar("REPLY").?.string);

    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "x\\ y z\n", &.{ "read", "p", "q" }));
    try testing.expectEqualStrings("x y", sh.getVar("p").?.string);
    try testing.expectEqualStrings("z", sh.getVar("q").?.string);

    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "a\\b\n", &.{ "read", "-r", "raw" }));
    try testing.expectEqualStrings("a\\b", sh.getVar("raw").?.string);

    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "one \\\ntwo\n", &.{ "read", "joined" }));
    try testing.expectEqualStrings("one two", sh.getVar("joined").?.string);

    // A partial last line is assigned, but the status reports end of input.
    try testing.expectEqual(@as(u8, 1), try runRead(&sh, "tail", &.{ "read", "last" }));
    try testing.expectEqualStrings("tail", sh.getVar("last").?.string);
    try testing.expectEqual(@as(u8, 1), try runRead(&sh, "", &.{ "read", "last" }));
    try testing.expectEqualStrings("", sh.getVar("last").?.string);

    try sh.setVar("IFS", .{ .string = ":" });
    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "a::b\n", &.{ "read", "x", "y", "z" }));
    try testing.expectEqualStrings("", sh.getVar("y").?.string);
    try testing.expectEqualStrings("b", sh.getVar("z").?.string);
    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "x:y:\n", &.{ "read", "x", "y" }));
    try testing.expectEqualStrings("y", sh.getVar("y").?.string);
    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "x:y::\n", &.{ "read", "x", "y" }));
    try testing.expectEqualStrings("y::", sh.getVar("y").?.string);
    _ = sh.unsetVar("IFS");
}

test "read options: -n, -N, -d, -a and invalid input" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();

    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "abcdef", &.{ "read", "-n", "3", "x" }));
    try testing.expectEqualStrings("abc", sh.getVar("x").?.string);
    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "ab\ncd", &.{ "read", "-N4", "x" }));
    try testing.expectEqualStrings("ab\nc", sh.getVar("x").?.string);
    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "a:b", &.{ "read", "-d", ":", "x" }));
    try testing.expectEqualStrings("a", sh.getVar("x").?.string);
    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "a\x00b", &.{ "read", "-rd", "", "x" }));
    try testing.expectEqualStrings("a", sh.getVar("x").?.string);

    try testing.expectEqual(@as(u8, 0), try runRead(&sh, "a b  c\n", &.{ "read", "-a", "arr" }));
    const items = sh.getVar("arr").?.list;
    try testing.expectEqual(@as(usize, 3), items.len);
    try testing.expectEqualStrings("c", items[2].string);

    try testing.expectEqual(@as(u8, 1), try runRead(&sh, "x\n", &.{ "read", "1x" }));
    try testing.expectEqual(@as(u8, 2), try runRead(&sh, "x\n", &.{ "read", "-z" }));
    try testing.expectEqual(@as(u8, 1), try runRead(&sh, "x\n", &.{ "read", "-t", "abc" }));
    try testing.expectEqual(@as(u8, 1), try runRead(&sh, "x\n", &.{ "read", "-u", "999", "x" }));
}

test {
    _ = @import("read/input.zig");
    _ = @import("read/mapfile.zig");
}

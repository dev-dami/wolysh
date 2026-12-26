//! `run logs`: a run's output, or an answer about it.

const std = @import("std");
const os = @import("../../base/os.zig");
const sys = @import("../../base/sys.zig");
const state = @import("../state.zig");
const log_query = @import("../../query/log_query.zig");
const common = @import("common.zig");

const linux = os.linux;
const Context = state.Context;
const testing = std.testing;

const usageError = common.usageError;
const optionValue = common.optionValue;
const isOption = common.isOption;
const loadNamed = common.loadNamed;

// --- logs ----------------------------------------------------------------------

const LogsMode = union(enum) { all, head: u64, tail: u64, since: u64 };

const LogsArgs = struct {
    name: []const u8,
    mode: LogsMode = .all,
    json: bool = false,
    query: Query = .{},
};

/// Reads `NAME [--tail N | --head N | --since N] [--json] [query options]`;
/// null with the error printed, and its status in `status`, when they are bad.
fn parseLogsArgs(ctx: Context, args: []const []const u8, status: *u8) ?LogsArgs {
    var name: ?[]const u8 = null;
    var parsed = LogsArgs{ .name = "" };
    status.* = 2;
    var index: usize = 0;
    while (index < args.len) : (index += 1) {
        const arg = args[index];
        if (std.mem.eql(u8, arg, "--json")) {
            parsed.json = true;
            continue;
        }
        if (parsed.query.take(args, &index)) |taken| {
            if (!taken) return usageFail(ctx, status);
            continue;
        }
        const kinds = [_][]const u8{ "--tail", "--head", "--since" };
        const kind = for (kinds, 0..) |long, k| {
            if (isOption(arg, long)) break k;
        } else null;
        if (kind) |k| {
            if (std.meta.activeTag(parsed.mode) != .all) return usageFail(ctx, status);
            const text = optionValue(args, &index, kinds[k]) orelse return usageFail(ctx, status);
            const n = std.fmt.parseInt(u64, text, 10) catch {
                ctx.errFmt("wsh: run: {s}: invalid number\n", .{text});
                return null;
            };
            parsed.mode = switch (k) {
                0 => .{ .tail = n },
                1 => .{ .head = n },
                else => .{ .since = n },
            };
            continue;
        }
        if (arg.len != 0 and arg[0] == '-') return usageFail(ctx, status);
        if (name != null) return usageFail(ctx, status);
        name = arg;
    }
    parsed.name = name orelse return usageFail(ctx, status);
    return parsed;
}

fn usageFail(ctx: Context, status: *u8) ?LogsArgs {
    status.* = usageError(ctx);
    return null;
}

/// One JSON object with the byte range read and where to continue from.
fn printJsonRange(ctx: Context, run: common.Run, fd: i32, start: u64, end: u64) u8 {
    const arena = ctx.arena;
    const data = arena.alloc(u8, end - start) catch return 1;
    const n = preadAll(fd, data, start);
    const text = std.json.Stringify.valueAlloc(arena, .{
        .name = run.meta.name,
        .state = @tagName(run.state),
        .offset = start,
        .next_offset = start + n,
        .data = validUtf8(arena, data[0..n]) catch return 1,
    }, .{}) catch return 1;
    ctx.outFmt("{s}\n", .{text});
    return 0;
}

pub fn logs(ctx: Context, args: []const []const u8) u8 {
    var status: u8 = 2;
    const parsed = parseLogsArgs(ctx, args, &status) orelse return status;
    const mode = parsed.mode;
    const run_name = parsed.name;
    const run = loadNamed(ctx, run_name) orelse return 1;
    const log_path = std.fmt.allocPrintSentinel(ctx.arena, "{s}/output.log", .{run.dir}, 0) catch return 1;
    if (parsed.query.wanted()) {
        // Questions about the whole log; a byte range would cut lines apart.
        if (std.meta.activeTag(mode) != .all) return usageError(ctx);
        return parsed.query.answer(ctx, log_path, parsed.json);
    }
    const fd = sys.openRead(log_path) orelse {
        ctx.errFmt("wsh: run: {s}: cannot read the output log\n", .{run_name});
        return 1;
    };
    defer sys.closeFd(fd);
    const size = run.bytes;

    const range: struct { start: u64, end: u64 } = switch (mode) {
        .all => .{ .start = 0, .end = size },
        .since => |offset| .{ .start = @min(offset, size), .end = size },
        .head => |lines| .{ .start = 0, .end = headEnd(fd, size, lines) },
        .tail => |lines| .{ .start = tailStart(fd, size, lines), .end = size },
    };
    if (parsed.json) return printJsonRange(ctx, run, fd, range.start, range.end);
    var buf: [65536]u8 = undefined;
    var offset = range.start;
    while (offset < range.end) {
        const want: usize = @intCast(@min(buf.len, range.end - offset));
        const n = preadAll(fd, buf[0..want], offset);
        if (n == 0) break;
        if (sys.writeAll(ctx.stdout, buf[0..n]) != .ok) return 1;
        offset += n;
    }
    if (std.meta.activeTag(mode) == .since) ctx.errFmt("next_offset={d}\n", .{offset});
    return 0;
}

/// `run logs --budget/--find/--grep/--failures/--stats`: the log is handed
/// to the `out` builtin, which answers within a byte budget.
const Query = struct {
    budget: ?[]const u8 = null,
    find: ?[]const u8 = null,
    grep: ?[]const u8 = null,
    failures: bool = false,
    stats: bool = false,
    limit: ?[]const u8 = null,
    context: ?[]const u8 = null,

    /// Consumes a query option at `args[index.*]`: null when it is not one,
    /// false when it is malformed or repeats another question.
    fn take(self: *Query, args: []const []const u8, index: *usize) ?bool {
        const arg = args[index.*];
        if (std.mem.eql(u8, arg, "--failures") or std.mem.eql(u8, arg, "--stats")) {
            if (self.question() != null) return false;
            if (std.mem.eql(u8, arg, "--failures")) self.failures = true else self.stats = true;
            return true;
        }
        const options = [_][]const u8{ "--budget", "--find", "--grep", "--limit", "--context" };
        for (options, 0..) |long, k| {
            if (!isOption(arg, long)) continue;
            const value = optionValue(args, index, long) orelse return false;
            switch (k) {
                0 => self.budget = value,
                3 => self.limit = value,
                4 => self.context = value,
                1 => {
                    if (self.question() != null) return false;
                    self.find = value;
                },
                else => {
                    if (self.question() != null) return false;
                    self.grep = value;
                },
            }
            return true;
        }
        return null;
    }

    fn question(self: Query) ?[]const u8 {
        if (self.find != null) return "find";
        if (self.grep != null) return "grep";
        if (self.failures) return "failures";
        if (self.stats) return "stats";
        return null;
    }

    fn wanted(self: Query) bool {
        return self.budget != null or self.question() != null;
    }

    fn answer(self: Query, ctx: Context, log_path: [:0]const u8, json: bool) u8 {
        const arena = ctx.arena;
        var argv: std.ArrayList([]const u8) = .empty;
        const subcommand = self.question() orelse "budget";
        argv.appendSlice(arena, &.{ "out", subcommand }) catch return 1;
        if (self.find) |text| argv.append(arena, text) catch return 1;
        if (self.grep) |text| argv.append(arena, text) catch return 1;
        if (self.budget) |size| {
            if (self.question() == null) {
                argv.append(arena, size) catch return 1;
            } else {
                argv.appendSlice(arena, &.{ "--budget", size }) catch return 1;
            }
        }
        if (self.limit) |n| argv.appendSlice(arena, &.{ "--limit", n }) catch return 1;
        if (self.context) |n| argv.appendSlice(arena, &.{ "--context", n }) catch return 1;
        if (json) argv.append(arena, "--json") catch return 1;
        argv.appendSlice(arena, &.{ "--file", log_path }) catch return 1;

        return log_query.run(.{ .gpa = ctx.gpa, .argv = argv.items, .stdin = ctx.stdin, .stdout = ctx.stdout, .stderr = ctx.stderr });
    }
};

fn preadAll(fd: i32, buf: []u8, offset: u64) usize {
    var total: usize = 0;
    while (total < buf.len) {
        const rc = linux.pread(fd, buf[total..].ptr, buf.len - total, @intCast(offset + total));
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                total += rc;
            },
            .INTR => continue,
            else => break,
        }
    }
    return total;
}

/// The offset just past the `lines`-th newline, or `size`.
fn headEnd(fd: i32, size: u64, lines: u64) u64 {
    if (lines == 0) return 0;
    var buf: [65536]u8 = undefined;
    var offset: u64 = 0;
    var seen: u64 = 0;
    while (offset < size) {
        const n = preadAll(fd, buf[0..@intCast(@min(buf.len, size - offset))], offset);
        if (n == 0) break;
        for (buf[0..n], 0..) |c, i| {
            if (c != '\n') continue;
            seen += 1;
            if (seen == lines) return offset + i + 1;
        }
        offset += n;
    }
    return size;
}

/// The offset where the last `lines` lines begin. A final line without a
/// newline counts as a line.
fn tailStart(fd: i32, size: u64, lines: u64) u64 {
    if (lines == 0 or size == 0) return size;
    var buf: [65536]u8 = undefined;
    var end = size;
    var seen: u64 = 0;
    var last_byte: [1]u8 = undefined;
    // A trailing newline ends the last line rather than starting a new one.
    const skip_final = preadAll(fd, &last_byte, size - 1) == 1 and last_byte[0] == '\n';
    while (end > 0) {
        const len: usize = @intCast(@min(buf.len, end));
        const begin = end - len;
        const n = preadAll(fd, buf[0..len], begin);
        if (n != len) return 0;
        var i = len;
        while (i > 0) {
            i -= 1;
            if (buf[i] != '\n') continue;
            if (skip_final and begin + i == size - 1) continue;
            seen += 1;
            if (seen == lines) return begin + i + 1;
        }
        end = begin;
    }
    return 0;
}

/// `bytes` with each invalid UTF-8 sequence replaced by U+FFFD, so JSON
/// output always carries a string.
fn validUtf8(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < bytes.len) {
        const len = std.unicode.utf8ByteSequenceLength(bytes[i]) catch {
            try out.appendSlice(arena, "\u{FFFD}");
            i += 1;
            continue;
        };
        if (i + len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + len])) {
            try out.appendSlice(arena, bytes[i .. i + len]);
            i += len;
        } else {
            try out.appendSlice(arena, "\u{FFFD}");
            i += 1;
        }
    }
    return out.items;
}

// --- kill and rm ----------------------------------------------------------------

test "invalid UTF-8 is replaced for JSON output" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("ok é", try validUtf8(arena, "ok é"));
    try testing.expectEqualStrings("a\u{FFFD}b", try validUtf8(arena, "a\xffb"));
}

test "head and tail find line boundaries" {
    const fd_rc = linux.memfd_create("wsh-test", linux.MFD.CLOEXEC);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(fd_rc));
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    try testing.expectEqual(sys.WriteResult.ok, sys.writeAll(fd, "one\ntwo\nthree\n"));
    try testing.expectEqual(@as(u64, 4), headEnd(fd, 14, 1));
    try testing.expectEqual(@as(u64, 14), headEnd(fd, 14, 9));
    try testing.expectEqual(@as(u64, 8), tailStart(fd, 14, 1));
    try testing.expectEqual(@as(u64, 4), tailStart(fd, 14, 2));
    try testing.expectEqual(@as(u64, 0), tailStart(fd, 14, 5));
    try testing.expectEqual(@as(u64, 8), tailStart(fd, 13, 1));
}

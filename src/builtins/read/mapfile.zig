//! `mapfile`, also called `readarray`.

const std = @import("std");
const linux = @import("../../base/os.zig").linux;
const validName = @import("../../base/names.zig").validName;
const Ctx = @import("../../exec/builtin.zig").Ctx;
const common = @import("../common.zig");
const options = @import("../options.zig");
const printf = @import("../printf.zig");
const shellmod = @import("../../shell/shell.zig");
const value = @import("../../base/value.zig");
const read = @import("../read.zig");
const input_mod = @import("input.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const inputPipe = read.inputPipe;
const interrupt_status = input_mod.interrupt_status;
const Input = input_mod.Input;
const parseFd = input_mod.parseFd;
const readErrorText = input_mod.readErrorText;

// --- mapfile -----------------------------------------------------------------

const mapfile_usage = "wsh: mapfile: usage: mapfile [-d delim] [-n count] [-O origin] [-s count] [-t] [-u fd] [-C callback] [-c quantum] [array]\n";

fn parseCount(ctx: Ctx, text: []const u8, what: []const u8) ?usize {
    return std.fmt.parseInt(usize, text, 10) catch {
        ctx.errFmt("wsh: {s}: {s}: {s}\n", .{ ctx.argv[0], text, what });
        return null;
    };
}

const Options = struct {
    delim: u8 = '\n',
    limit: usize = 0,
    origin: ?usize = null,
    skip: usize = 0,
    trim: bool = false,
    fd: i32 = 0,
    shown: i32 = 0,
    callback: ?[]const u8 = null,
    quantum: usize = 5000,
    name: []const u8 = "MAPFILE",
};

/// Fills `opts` from the command line; the status to exit with once an error
/// has been reported.
fn parseArgs(ctx: Ctx, opts: *Options) ?u8 {
    opts.fd = ctx.stdin;
    var parser = options.Parser.init(ctx.argv, "d:n:O:s:tu:C:c:");
    while (true) {
        switch (parser.next()) {
            .end => break,
            .invalid => |c| return common.badOption(ctx, ctx.argv[0], c, mapfile_usage),
            .missing => |c| {
                ctx.errFmt("wsh: {s}: -{c}: option requires an argument\n", .{ ctx.argv[0], c });
                ctx.err(mapfile_usage);
                return 2;
            },
            .option => |c| switch (c) {
                'd' => opts.delim = if (parser.optarg.len == 0) 0 else parser.optarg[0],
                'n' => opts.limit = parseCount(ctx, parser.optarg, "invalid line count") orelse return 1,
                'O' => opts.origin = parseCount(ctx, parser.optarg, "invalid array origin") orelse return 1,
                's' => opts.skip = parseCount(ctx, parser.optarg, "invalid line count") orelse return 1,
                't' => opts.trim = true,
                'u' => {
                    opts.fd = parseFd(ctx, ctx.argv[0], parser.optarg) orelse return 1;
                    opts.shown = opts.fd;
                },
                'C' => opts.callback = parser.optarg,
                'c' => {
                    opts.quantum = parseCount(ctx, parser.optarg, "invalid callback quantum") orelse return 1;
                    if (opts.quantum == 0) {
                        ctx.errFmt("wsh: {s}: {s}: invalid callback quantum\n", .{ ctx.argv[0], parser.optarg });
                        return 1;
                    }
                },
                else => unreachable,
            },
        }
    }
    const operands = parser.rest();
    if (operands.len > 1) {
        ctx.errFmt("wsh: {s}: too many arguments\n", .{ctx.argv[0]});
        return 2;
    }
    if (operands.len == 1) opts.name = operands[0];
    if (!validName(opts.name)) {
        ctx.errFmt("wsh: {s}: `{s}': not a valid identifier\n", .{ ctx.argv[0], opts.name });
        return 1;
    }
    if (ctx.sh.isReadonly(opts.name)) {
        ctx.errFmt("wsh: {s}: {s}: readonly variable\n", .{ ctx.argv[0], opts.name });
        return 1;
    }
    return null;
}

/// Reads the records into `lines`; the status is `interrupt_status` after an
/// interrupt and 1 after a read error, in which case the lines read so far
/// still count.
fn readLines(ctx: Ctx, arena: Allocator, opts: Options, first: usize, lines: *std.ArrayList(value.Value)) Allocator.Error!u8 {
    var input = Input.init(ctx.sh, opts.fd);
    defer input.finish();
    input.shown = opts.shown;
    // Without a line limit everything is consumed, so a pipe can be drained
    // in chunks.
    input.greedy = opts.limit == 0;
    var seen: usize = 0;
    while (opts.limit == 0 or lines.items.len < opts.limit) {
        var record: std.ArrayList(u8) = .empty;
        var ended = false;
        while (true) {
            switch (input.next()) {
                .byte => |c| {
                    if (c == opts.delim) {
                        ended = true;
                        if (!opts.trim) try record.append(arena, c);
                        break;
                    }
                    try record.append(arena, c);
                },
                .eof => break,
                .timeout => unreachable,
                .interrupted => return interrupt_status,
                .failed => |e| {
                    ctx.errFmt("wsh: {s}: read error: {d}: {s}\n", .{ ctx.argv[0], input.shown, readErrorText(e) });
                    return 1;
                },
            }
        }
        if (!ended and record.items.len == 0) break;
        seen += 1;
        if (seen > opts.skip) {
            if (opts.callback) |command| {
                if (lines.items.len % opts.quantum == opts.quantum - 1) {
                    try runCallback(ctx, arena, command, first + lines.items.len, record.items);
                }
            }
            try lines.append(arena, .{ .string = record.items });
        }
        if (!ended) break;
    }
    return 0;
}

pub fn mapfile(ctx: Ctx) u8 {
    var opts: Options = .{};
    if (parseArgs(ctx, &opts)) |status| return status;
    const name = opts.name;

    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var existing: []const value.Value = &.{};
    if (opts.origin) |start| {
        if (ctx.sh.getVar(name)) |current| {
            existing = switch (current) {
                .list => |items| items,
                .none => &.{},
                else => &.{current},
            };
        }
        if (start > existing.len) {
            ctx.errFmt("wsh: {s}: {d}: origin is past the end of {s} (wsh arrays are not sparse)\n", .{ ctx.argv[0], start, name });
            return 1;
        }
    }
    const first = opts.origin orelse 0;

    var lines: std.ArrayList(value.Value) = .empty;
    const status = readLines(ctx, arena, opts, first, &lines) catch return mapfileOutOfMemory(ctx);
    if (status == interrupt_status) return status;

    var result: std.ArrayList(value.Value) = .empty;
    result.appendSlice(arena, existing[0..@min(first, existing.len)]) catch return mapfileOutOfMemory(ctx);
    result.appendSlice(arena, lines.items) catch return mapfileOutOfMemory(ctx);
    const end = first + lines.items.len;
    if (end < existing.len) result.appendSlice(arena, existing[end..]) catch return mapfileOutOfMemory(ctx);
    ctx.sh.assignVar(name, .{ .list = result.items }) catch {
        ctx.errFmt("wsh: {s}: {s}: cannot assign\n", .{ ctx.argv[0], name });
        return 1;
    };
    return status;
}

fn mapfileOutOfMemory(ctx: Ctx) u8 {
    ctx.errFmt("wsh: {s}: out of memory\n", .{ctx.argv[0]});
    return 1;
}

/// Evaluates `callback index line`, quoting the line so it arrives as one
/// argument.
fn runCallback(ctx: Ctx, arena: Allocator, command: []const u8, index: usize, line: []const u8) Allocator.Error!void {
    const run_source = ctx.run_source orelse return;
    var source: std.ArrayList(u8) = .empty;
    try source.print(arena, "{s} {d} ", .{ command, index });
    try printf.quote(arena, &source, line);
    _ = run_source(ctx.sh, source.items);
}

test "mapfile reads lines into a list" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();

    const fd = try inputPipe("l1\nl2\nl3\nl4\n");
    defer _ = linux.close(fd);
    const argv = [_][]const u8{ "mapfile", "-t", "-s", "1", "-n", "2", "lines" };
    try testing.expectEqual(@as(u8, 0), mapfile(.{ .sh = &sh, .argv = &argv, .stdin = fd, .stderr = -1 }));
    const items = sh.getVar("lines").?.list;
    try testing.expectEqual(@as(usize, 2), items.len);
    try testing.expectEqualStrings("l2", items[0].string);
    try testing.expectEqualStrings("l3", items[1].string);

    const fd2 = try inputPipe("a\nb");
    defer _ = linux.close(fd2);
    const keep = [_][]const u8{"readarray"};
    try testing.expectEqual(@as(u8, 0), mapfile(.{ .sh = &sh, .argv = &keep, .stdin = fd2, .stderr = -1 }));
    const kept = sh.getVar("MAPFILE").?.list;
    try testing.expectEqualStrings("a\n", kept[0].string);
    try testing.expectEqualStrings("b", kept[1].string);
}

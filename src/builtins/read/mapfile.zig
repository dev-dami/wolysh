//! `mapfile`, also called `readarray`.

const std = @import("std");
const linux = @import("../../base/os.zig").linux;
const validName = @import("../../base/names.zig").validName;
const Ctx = @import("../../exec/builtin.zig").Ctx;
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
const outOfMemory = input_mod.outOfMemory;

// --- mapfile -----------------------------------------------------------------

const mapfile_usage = "wsh: mapfile: usage: mapfile [-d delim] [-n count] [-O origin] [-s count] [-t] [-u fd] [-C callback] [-c quantum] [array]\n";

fn parseCount(ctx: Ctx, text: []const u8, what: []const u8) ?usize {
    return std.fmt.parseInt(usize, text, 10) catch {
        ctx.errFmt("wsh: {s}: {s}: {s}\n", .{ ctx.argv[0], text, what });
        return null;
    };
}

pub fn mapfile(ctx: Ctx) u8 {
    var delim: u8 = '\n';
    var limit: usize = 0;
    var origin: ?usize = null;
    var skip: usize = 0;
    var trim = false;
    var fd = ctx.stdin;
    var shown: i32 = 0;
    var callback: ?[]const u8 = null;
    var quantum: usize = 5000;

    var parser = options.Parser.init(ctx.argv, "d:n:O:s:tu:C:c:");
    while (true) {
        switch (parser.next()) {
            .end => break,
            .invalid => |c| {
                ctx.errFmt("wsh: {s}: -{c}: invalid option\n", .{ ctx.argv[0], c });
                ctx.err(mapfile_usage);
                return 2;
            },
            .missing => |c| {
                ctx.errFmt("wsh: {s}: -{c}: option requires an argument\n", .{ ctx.argv[0], c });
                ctx.err(mapfile_usage);
                return 2;
            },
            .option => |c| switch (c) {
                'd' => delim = if (parser.optarg.len == 0) 0 else parser.optarg[0],
                'n' => limit = parseCount(ctx, parser.optarg, "invalid line count") orelse return 1,
                'O' => origin = parseCount(ctx, parser.optarg, "invalid array origin") orelse return 1,
                's' => skip = parseCount(ctx, parser.optarg, "invalid line count") orelse return 1,
                't' => trim = true,
                'u' => {
                    fd = parseFd(ctx, ctx.argv[0], parser.optarg) orelse return 1;
                    shown = fd;
                },
                'C' => callback = parser.optarg,
                'c' => {
                    quantum = parseCount(ctx, parser.optarg, "invalid callback quantum") orelse return 1;
                    if (quantum == 0) {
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
    const name = if (operands.len == 1) operands[0] else "MAPFILE";
    if (!validName(name)) {
        ctx.errFmt("wsh: {s}: `{s}': not a valid identifier\n", .{ ctx.argv[0], name });
        return 1;
    }
    if (ctx.sh.isReadonly(name)) {
        ctx.errFmt("wsh: {s}: {s}: readonly variable\n", .{ ctx.argv[0], name });
        return 1;
    }

    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var existing: []const value.Value = &.{};
    if (origin) |start| {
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
    const first = origin orelse 0;

    var input = Input.init(ctx.sh, fd);
    input.shown = shown;
    // Without a line limit everything is consumed, so a pipe can be drained
    // in chunks.
    input.greedy = limit == 0;
    var lines: std.ArrayList(value.Value) = .empty;
    var status: u8 = 0;
    var seen: usize = 0;
    read_loop: while (limit == 0 or lines.items.len < limit) {
        var record: std.ArrayList(u8) = .empty;
        var ended = false;
        while (true) {
            switch (input.next()) {
                .byte => |c| {
                    if (c == delim) {
                        ended = true;
                        if (!trim) record.append(arena, c) catch return outOfMemory(ctx, &input);
                        break;
                    }
                    record.append(arena, c) catch return outOfMemory(ctx, &input);
                },
                .eof => break,
                .timeout => unreachable,
                .interrupted => {
                    status = interrupt_status;
                    break :read_loop;
                },
                .failed => |e| {
                    ctx.errFmt("wsh: {s}: read error: {d}: {s}\n", .{ ctx.argv[0], input.shown, readErrorText(e) });
                    status = 1;
                    break :read_loop;
                },
            }
        }
        if (!ended and record.items.len == 0) break;
        seen += 1;
        if (seen > skip) {
            const index = first + lines.items.len;
            if (callback) |command| {
                if (lines.items.len % quantum == quantum - 1) {
                    runCallback(ctx, arena, command, index, record.items) catch return outOfMemory(ctx, &input);
                }
            }
            lines.append(arena, .{ .string = record.items }) catch return outOfMemory(ctx, &input);
        }
        if (!ended) break;
    }
    input.finish();
    if (status == interrupt_status) return status;

    var result: std.ArrayList(value.Value) = .empty;
    result.appendSlice(arena, existing[0..@min(first, existing.len)]) catch return outOfMemory(ctx, &input);
    result.appendSlice(arena, lines.items) catch return outOfMemory(ctx, &input);
    const end = first + lines.items.len;
    if (end < existing.len) result.appendSlice(arena, existing[end..]) catch return outOfMemory(ctx, &input);
    ctx.sh.assignVar(name, .{ .list = result.items }) catch {
        ctx.errFmt("wsh: {s}: {s}: cannot assign\n", .{ ctx.argv[0], name });
        return 1;
    };
    return status;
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

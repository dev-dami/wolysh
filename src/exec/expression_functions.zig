const std = @import("std");
const linux = @import("../base/os.zig").linux;
const ast = @import("../lang/ast.zig");
const expand_mod = @import("../shell/expand.zig");
const fs = @import("../base/fs.zig");
const shellmod = @import("../shell/shell.zig");
const value = @import("../base/value.zig");
const sys = @import("../base/sys.zig");
const param_ops = @import("../shell/param_ops.zig");
const operations = @import("operations.zig");

const Shell = shellmod.Shell;
const Value = value.Value;

pub const Error = expand_mod.Error || std.Io.Writer.Error || error{ CommandNotFound, ExecutionFailed };
pub const Evaluator = *const fn (*anyopaque, *Shell, std.mem.Allocator, *const ast.Expr) Error!Value;

const names = [_][]const u8{
    "exists",      "is_dir",    "is_file",  "is_link", "len",    "empty",
    "int",         "str",       "abs",      "min",     "max",    "upper",
    "lower",       "trim",      "basename", "dirname", "env",    "contains",
    "starts_with", "ends_with", "split",    "join",    "append", "slice",
    "replace",     "index",     "keys",     "values",
};

pub fn isFunction(name: []const u8) bool {
    for (names) |candidate| {
        if (std.mem.eql(u8, name, candidate)) return true;
    }
    return false;
}

/// One call's arguments and the callback that evaluates them. A missing
/// argument evaluates as null (`argAt`), as it always has.
const Call = struct {
    sh: *Shell,
    arena: std.mem.Allocator,
    args: []const *ast.Expr,
    context: *anyopaque,
    eval: Evaluator,

    fn evalExpr(c: Call, expr: *const ast.Expr) Error!Value {
        return c.eval(c.context, c.sh, c.arena, expr);
    }

    fn value(c: Call, index: usize) Error!Value {
        return c.evalExpr(argAt(c.args, index));
    }

    fn number(c: Call, expr: *const ast.Expr) Error!i64 {
        return (try c.evalExpr(expr)).asInt() orelse 0;
    }

    fn string(c: Call, index: usize) Error![]const u8 {
        if (index >= c.args.len) return "";
        return (try c.evalExpr(c.args[index])).renderAlloc(c.arena);
    }

    fn int(c: Call, index: usize, default: i64) Error!i64 {
        if (index >= c.args.len) return default;
        const result = try c.evalExpr(c.args[index]);
        return result.asInt() orelse fail(c.sh, "expected an integer, got '{s}'\n", .{try renderValue(c.arena, result)});
    }

    fn path(c: Call, predicate: *const fn ([:0]const u8) bool) Error!Value {
        const text = try c.string(0);
        if (text.len + 1 > linux.PATH_MAX) return Value{ .boolean = false };
        const z = try c.arena.dupeZ(u8, text);
        return Value{ .boolean = predicate(z) };
    }
};

pub fn evaluate(
    sh: *Shell,
    arena: std.mem.Allocator,
    callee: []const u8,
    args: []const *ast.Expr,
    eval_context: *anyopaque,
    eval: Evaluator,
) Error!?Value {
    const call: Call = .{ .sh = sh, .arena = arena, .args = args, .context = eval_context, .eval = eval };
    if (try fileFunction(call, callee)) |result| return result;
    if (try collectionFunction(call, callee)) |result| return result;
    if (try numberFunction(call, callee)) |result| return result;
    return textFunction(call, callee);
}

fn fileFunction(c: Call, callee: []const u8) Error!?Value {
    if (std.mem.eql(u8, callee, "exists")) return try c.path(&fs.exists);
    if (std.mem.eql(u8, callee, "is_dir")) return try c.path(&fs.isDir);
    if (std.mem.eql(u8, callee, "is_file")) return try c.path(&isRegularFile);
    if (std.mem.eql(u8, callee, "is_link")) return try c.path(&isSymlink);
    return null;
}

fn collectionFunction(c: Call, callee: []const u8) Error!?Value {
    if (std.mem.eql(u8, callee, "len")) return lenOf(try c.value(0));
    if (std.mem.eql(u8, callee, "empty")) return Value{ .boolean = (try c.value(0)).isNull() };
    if (std.mem.eql(u8, callee, "append")) return try appendTo(c);
    if (std.mem.eql(u8, callee, "slice")) return try sliceOf(c);
    if (std.mem.eql(u8, callee, "index")) return try indexOf(c);
    if (std.mem.eql(u8, callee, "keys")) return try keysOrValues(c, callee, true);
    if (std.mem.eql(u8, callee, "values")) return try keysOrValues(c, callee, false);
    if (std.mem.eql(u8, callee, "split")) return try splitText(c);
    if (std.mem.eql(u8, callee, "join")) return try joinList(c);
    return null;
}

fn numberFunction(c: Call, callee: []const u8) Error!?Value {
    if (std.mem.eql(u8, callee, "int")) return Value{ .int = try c.number(argAt(c.args, 0)) };
    if (std.mem.eql(u8, callee, "str")) return Value{ .string = try (try c.value(0)).renderAlloc(c.arena) };
    if (std.mem.eql(u8, callee, "abs")) {
        const n = try c.number(argAt(c.args, 0));
        // Wraps like bash: the minimum integer has no positive counterpart.
        return Value{ .int = if (n < 0) 0 -% n else n };
    }
    if (std.mem.eql(u8, callee, "min")) return try extreme(c, true);
    if (std.mem.eql(u8, callee, "max")) return try extreme(c, false);
    return null;
}

fn textFunction(c: Call, callee: []const u8) Error!?Value {
    if (std.mem.eql(u8, callee, "replace")) return try replaceText(c);
    if (std.mem.eql(u8, callee, "upper")) return try changeCase(c, true);
    if (std.mem.eql(u8, callee, "lower")) return try changeCase(c, false);
    if (std.mem.eql(u8, callee, "trim")) return Value{ .string = std.mem.trim(u8, try c.string(0), " \t\r\n") };
    if (std.mem.eql(u8, callee, "basename")) return Value{ .string = std.fs.path.basename(try c.string(0)) };
    if (std.mem.eql(u8, callee, "dirname")) return Value{ .string = try c.arena.dupe(u8, std.fs.path.dirname(try c.string(0)) orelse ".") };
    if (std.mem.eql(u8, callee, "env")) return try envValue(c);
    if (std.mem.eql(u8, callee, "contains")) return try textTest(c, .contains);
    if (std.mem.eql(u8, callee, "starts_with")) return try textTest(c, .starts_with);
    if (std.mem.eql(u8, callee, "ends_with")) return try textTest(c, .ends_with);
    return null;
}

fn lenOf(v: Value) Value {
    return Value{ .int = switch (v) {
        .string => |text| @intCast(param_ops.charCount(text)),
        .list => |items| @intCast(items.len),
        .map => |entries| @intCast(entries.len),
        else => 0,
    } };
}

fn appendTo(c: Call) Error!Value {
    const target = try c.value(0);
    const item = try c.value(1);
    const items: []const Value = switch (target) {
        .list => |list| list,
        .none => &.{},
        else => return fail(c.sh, "append: expected a list, got {s}\n", .{target.typeName()}),
    };
    const out = try c.arena.alloc(Value, items.len + 1);
    @memcpy(out[0..items.len], items);
    out[items.len] = item;
    return Value{ .list = out };
}

fn sliceOf(c: Call) Error!Value {
    const target = try c.value(0);
    const start = try c.int(1, 0);
    switch (target) {
        .none => return .none,
        .list => |items| {
            const end = try c.int(2, @intCast(items.len));
            const range = clampRange(items.len, start, end);
            return Value{ .list = items[range.from..range.to] };
        },
        else => {
            const text = try renderValue(c.arena, target);
            const count = param_ops.charCount(text);
            const end = try c.int(2, @intCast(count));
            const range = clampRange(count, start, end);
            return Value{ .string = text[param_ops.charOffset(text, range.from)..param_ops.charOffset(text, range.to)] };
        },
    }
}

fn indexOf(c: Call) Error!Value {
    const target = try c.value(0);
    const needle = try c.value(1);
    if (target == .list) {
        for (target.list, 0..) |item, i| {
            // Equality never needs numbers, so only allocation can fail.
            const same = operations.binary(c.arena, .eq, item, needle) catch return error.OutOfMemory;
            if (same.boolean) return Value{ .int = @intCast(i) };
        }
        return Value{ .int = -1 };
    }
    const text = try renderValue(c.arena, target);
    const sub = try renderValue(c.arena, needle);
    const at = std.mem.indexOf(u8, text, sub) orelse return Value{ .int = -1 };
    return Value{ .int = @intCast(param_ops.charCount(text[0..at])) };
}

fn keysOrValues(c: Call, callee: []const u8, want_keys: bool) Error!Value {
    const target = try c.value(0);
    var out: std.ArrayList(Value) = .empty;
    switch (target) {
        .map => |entries| for (entries) |entry| {
            try out.append(c.arena, if (want_keys) Value{ .string = entry.key } else entry.value);
        },
        .list => |items| for (items, 0..) |item, i| {
            if (item == .none) continue;
            try out.append(c.arena, if (want_keys) Value{ .int = @intCast(i) } else item);
        },
        .none => {},
        else => return fail(c.sh, "{s}: expected a map or a list, got {s}\n", .{ callee, target.typeName() }),
    }
    return Value{ .list = try out.toOwnedSlice(c.arena) };
}

fn splitText(c: Call) Error!Value {
    if (c.args.len < 2) return Value{ .list = &.{} };
    const text = try c.string(0);
    const sep = try c.string(1);
    var out: std.ArrayList(Value) = .empty;
    if (sep.len == 0) {
        for (text) |ch| try out.append(c.arena, Value{ .string = try c.arena.dupe(u8, &[_]u8{ch}) });
    } else {
        var it = std.mem.splitSequence(u8, text, sep);
        while (it.next()) |part| try out.append(c.arena, Value{ .string = try c.arena.dupe(u8, part) });
    }
    return Value{ .list = try out.toOwnedSlice(c.arena) };
}

fn joinList(c: Call) Error!Value {
    if (c.args.len < 2) return Value{ .string = "" };
    const list = try c.value(0);
    const sep = try c.string(1);
    if (std.meta.activeTag(list) != .list) return Value{ .string = "" };
    var out: std.Io.Writer.Allocating = .init(c.arena);
    errdefer out.deinit();
    for (list.list, 0..) |item, i| {
        if (i != 0) try out.writer.writeAll(sep);
        try item.render(&out.writer);
    }
    return Value{ .string = try out.toOwnedSlice() };
}

fn extreme(c: Call, want_min: bool) Error!Value {
    if (c.args.len == 0) return Value{ .int = 0 };
    var best = try c.number(c.args[0]);
    for (c.args[1..]) |arg| {
        const n = try c.number(arg);
        if (want_min) {
            if (n < best) best = n;
        } else if (n > best) best = n;
    }
    return Value{ .int = best };
}

fn replaceText(c: Call) Error!Value {
    const text = try c.string(0);
    const old = try c.string(1);
    const new = try c.string(2);
    if (old.len == 0) return Value{ .string = text };
    return Value{ .string = try std.mem.replaceOwned(u8, c.arena, text, old, new) };
}

fn changeCase(c: Call, want_upper: bool) Error!Value {
    const out = try c.arena.dupe(u8, try c.string(0));
    for (out) |*ch| ch.* = if (want_upper) std.ascii.toUpper(ch.*) else std.ascii.toLower(ch.*);
    return Value{ .string = out };
}

fn envValue(c: Call) Error!Value {
    const name = try c.string(0);
    if (c.sh.getEnv(name)) |entry| return Value{ .string = try c.arena.dupe(u8, entry) };
    if (c.args.len >= 2) return Value{ .string = try c.string(1) };
    return Value{ .string = "" };
}

fn textTest(c: Call, comptime test_kind: enum { contains, starts_with, ends_with }) Error!Value {
    if (c.args.len < 2) return Value{ .boolean = false };
    const haystack = try c.string(0);
    const needle = try c.string(1);
    return Value{ .boolean = switch (test_kind) {
        .contains => std.mem.indexOf(u8, haystack, needle) != null,
        .starts_with => std.mem.startsWith(u8, haystack, needle),
        .ends_with => std.mem.endsWith(u8, haystack, needle),
    } };
}

/// `list[i]` (negative counts from the end), `map["key"]` and `text[i]` (by
/// character). A missing element is null.
pub fn indexValue(sh: *Shell, arena: std.mem.Allocator, target: Value, key: Value) Error!Value {
    switch (target) {
        .none => return .none,
        .map => |entries| {
            const name = try renderValue(arena, key);
            for (entries) |entry| {
                if (std.mem.eql(u8, entry.key, name)) return entry.value;
            }
            return .none;
        },
        .list => |items| {
            const index = position(key, items.len) orelse return fail(sh, "a list index must be an integer, got '{s}'\n", .{try renderValue(arena, key)});
            return if (index) |i| items[i] else .none;
        },
        .string => |text| {
            const count = param_ops.charCount(text);
            const index = position(key, count) orelse return fail(sh, "a string index must be an integer, got '{s}'\n", .{try renderValue(arena, key)});
            const i = index orelse return .none;
            return Value{ .string = text[param_ops.charOffset(text, i)..param_ops.charOffset(text, i + 1)] };
        },
        else => return fail(sh, "cannot index a value of type {s}\n", .{target.typeName()}),
    }
}

/// An integer index into `len` items: null when `key` is not an integer, and
/// an inner null when the index is out of range.
fn position(key: Value, len: usize) ??usize {
    const n = key.asInt() orelse return null;
    const index = if (n < 0) n + @as(i64, @intCast(len)) else n;
    if (index < 0 or index >= len) return @as(?usize, null);
    return @as(?usize, @intCast(index));
}

/// `slice` bounds: negatives count from the end, and both clamp to `len`.
fn clampRange(len: usize, start: i64, end: i64) struct { from: usize, to: usize } {
    const n: i64 = @intCast(len);
    const from = std.math.clamp(if (start < 0) start + n else start, 0, n);
    const to = std.math.clamp(if (end < 0) end + n else end, from, n);
    return .{ .from = @intCast(from), .to = @intCast(to) };
}

fn renderValue(arena: std.mem.Allocator, v: Value) Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        else => try v.renderAlloc(arena),
    };
}

fn fail(sh: *Shell, comptime fmt: []const u8, args: anytype) Error {
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.print("wsh: " ++ fmt, args) catch {};
    sys.writeStr(sh.default_err, w.buffered());
    return error.ExecutionFailed;
}

fn argAt(args: []const *ast.Expr, index: usize) *const ast.Expr {
    if (index < args.len) return args[index];
    return &null_expr;
}

const null_expr: ast.Expr = .null_lit;

fn isRegularFile(z: [:0]const u8) bool {
    return fs.kind(z) == .file;
}

fn isSymlink(z: [:0]const u8) bool {
    return fs.kind(z) == .symlink;
}

fn evalNone(_: *anyopaque, _: *Shell, _: std.mem.Allocator, _: *const ast.Expr) Error!Value {
    return .none;
}

test "expression function registry has implementations" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    for (names) |name| {
        var context: u8 = 0;
        const result = try evaluate(&sh, arena_state.allocator(), name, &.{}, &context, &evalNone);
        try std.testing.expect(result != null);
    }
    try std.testing.expect(!isFunction("unknown"));
}

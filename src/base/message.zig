//! Formats messages without a copy of the formatter per message.
//!
//! `std.fmt` compiles a new function for every format string, and the builtins
//! have hundreds, nearly all plain names and numbers. Here such a call only
//! packs its arguments; one function, compiled once, reads the format at run
//! time. Anything beyond `{s}`, `{d}` and `{c}` still goes to `std.fmt`, so the
//! text is always the same.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const Arg = union(enum) {
    text: []const u8,
    positive: u64,
    negative: u64,
};

/// `std.fmt.bufPrint`.
pub inline fn bufPrint(buf: []u8, comptime fmt: []const u8, args: anytype) error{NoSpaceLeft}![]u8 {
    if (comptime !isPlain(fmt, @TypeOf(args))) return std.fmt.bufPrint(buf, fmt, args);
    return bufPrintPacked(buf, fmt, &pack(args));
}

/// `std.fmt.allocPrint`.
pub inline fn allocPrint(gpa: Allocator, comptime fmt: []const u8, args: anytype) Allocator.Error![]u8 {
    if (comptime !isPlain(fmt, @TypeOf(args))) return std.fmt.allocPrint(gpa, fmt, args);
    return allocPrintPacked(gpa, fmt, &pack(args));
}

noinline fn bufPrintPacked(buf: []u8, fmt: []const u8, args: []const Arg) error{NoSpaceLeft}![]u8 {
    var w: Writer = .fixed(buf);
    write(&w, fmt, args) catch return error.NoSpaceLeft;
    return w.buffered();
}

noinline fn allocPrintPacked(gpa: Allocator, fmt: []const u8, args: []const Arg) Allocator.Error![]u8 {
    var w: Writer.Allocating = try .initCapacity(gpa, fmt.len);
    defer w.deinit();
    write(&w.writer, fmt, args) catch return error.OutOfMemory;
    return w.toOwnedSlice();
}

fn write(w: *Writer, fmt: []const u8, args: []const Arg) Writer.Error!void {
    var next: usize = 0;
    var rest = fmt;
    while (std.mem.indexOfAny(u8, rest, "{}")) |at| {
        try w.writeAll(rest[0..at]);
        const spec = rest[at + 1];
        if (spec == rest[at]) { // `{{` or `}}`
            try w.writeByte(spec);
            rest = rest[at + 2 ..];
            continue;
        }
        switch (args[next]) {
            .text => |text| try w.writeAll(text),
            .positive => |n| if (spec == 'c') try w.writeByte(@intCast(n)) else try w.printInt(n, 10, .lower, .{}),
            .negative => |n| {
                try w.writeByte('-');
                try w.printInt(n, 10, .lower, .{});
            },
        }
        next += 1;
        rest = rest[at + 3 ..];
    }
    try w.writeAll(rest);
}

inline fn pack(args: anytype) [@typeInfo(@TypeOf(args)).@"struct".fields.len]Arg {
    var out: [@typeInfo(@TypeOf(args)).@"struct".fields.len]Arg = undefined;
    inline for (&out, args) |*slot, arg| {
        slot.* = switch (@typeInfo(@TypeOf(arg))) {
            .pointer => |p| .{ .text = if (p.size == .many) std.mem.span(arg) else arg },
            else => if (arg < 0) .{ .negative = @abs(arg) } else .{ .positive = @intCast(arg) },
        };
    }
    return out;
}

/// Whether `write` can stand in for `std.fmt`: only `{s}` of strings and
/// `{d}` or `{c}` of integers up to 64 bits, one for each argument.
fn isPlain(comptime fmt: []const u8, comptime Args: type) bool {
    @setEvalBranchQuota(10_000);
    const fields = @typeInfo(Args).@"struct".fields;
    var next: usize = 0;
    var i: usize = 0;
    while (i < fmt.len) : (i += 1) {
        if (fmt[i] != '{' and fmt[i] != '}') continue;
        if (i + 1 < fmt.len and fmt[i + 1] == fmt[i]) {
            i += 1;
            continue;
        }
        if (i + 2 >= fmt.len or fmt[i + 2] != '}' or next == fields.len) return false;
        const fits = switch (fmt[i + 1]) {
            's' => isString(fields[next].type),
            'd' => isInteger(fields[next].type),
            'c' => fields[next].type == u8,
            else => false,
        };
        if (!fits) return false;
        next += 1;
        i += 2;
    }
    return next == fields.len;
}

fn isString(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .pointer => |p| switch (p.size) {
            .slice => p.child == u8,
            .many => p.child == u8 and p.sentinel() != null and p.sentinel().? == 0,
            .one => @typeInfo(p.child) == .array and @typeInfo(p.child).array.child == u8,
            .c => false,
        },
        else => false,
    };
}

fn isInteger(comptime T: type) bool {
    return switch (@typeInfo(T)) {
        .int => |int| int.bits <= 64,
        .comptime_int => true,
        else => false,
    };
}

const testing = std.testing;

fn expectSame(comptime plain: bool, comptime fmt: []const u8, args: anytype) !void {
    try testing.expectEqual(plain, comptime isPlain(fmt, @TypeOf(args)));
    const want = try std.fmt.allocPrint(testing.allocator, fmt, args);
    defer testing.allocator.free(want);
    const got = try allocPrint(testing.allocator, fmt, args);
    defer testing.allocator.free(got);
    try testing.expectEqualStrings(want, got);
    var buf: [128]u8 = undefined;
    try testing.expectEqualStrings(want, try bufPrint(&buf, fmt, args));
    try testing.expectError(error.NoSpaceLeft, bufPrint(buf[0 .. want.len - 1], fmt, args));
}

test "messages read as std.fmt writes them" {
    const slice: []const u8 = "slice";
    const z: [*:0]const u8 = "z-string";
    try expectSame(true, "wsh: plain\n", .{});
    try expectSame(true, "{s}", .{slice});
    try expectSame(true, "a {s}: {s}{s}!\n", .{ slice, "literal", z });
    try expectSame(true, "{d} {d} {d}", .{ @as(i64, std.math.minInt(i64)), @as(u64, std.math.maxInt(u64)), -7 });
    try expectSame(true, "{c}{d}{c}", .{ @as(u8, 'x'), @as(u8, 'x'), @as(u8, 0xff) });
    try expectSame(true, "{{{s}}} }}{{", .{slice});
    try expectSame(false, "{d:0>2}:{s: <8}|", .{ @as(u8, 7), slice });
    try expectSame(false, "{x} {d}", .{ @as(u32, 255), @as(f64, 1.5) });
    try expectSame(false, "{?s} {t}", .{ @as(?[]const u8, null), @as(enum { on }, .on) });
}

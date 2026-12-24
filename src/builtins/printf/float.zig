//! Writes floating-point numbers as C does.

const std = @import("std");

const Allocator = std.mem.Allocator;
const Managed = std.math.big.int.Managed;

/// The exact decimal value of a finite, non-negative float: `digits` is an
/// integer without leading zeros and the value is `digits * 10^exponent`.
const Exact = struct {
    digits: []const u8,
    exponent: i64,
};

fn exactDecimal(arena: Allocator, value: f80) Allocator.Error!Exact {
    if (value == 0) return .{ .digits = "0", .exponent = 0 };
    const bits: u80 = @bitCast(value);
    var mantissa: u64 = @truncate(bits);
    const biased: i64 = @intCast((bits >> 64) & 0x7fff);
    var exp2: i64 = (if (biased == 0) 1 else biased) - 16383 - 63;
    const zeros = @ctz(mantissa);
    mantissa >>= @intCast(zeros);
    exp2 += zeros;

    var number = try Managed.initSet(arena, mantissa);
    var exponent: i64 = 0;
    if (exp2 >= 0) {
        var shifted = try Managed.init(arena);
        try shifted.shiftLeft(&number, @intCast(exp2));
        number = shifted;
    } else {
        // m / 2^k == m * 5^k / 10^k
        const k: u32 = @intCast(-exp2);
        const five = try Managed.initSet(arena, 5);
        var power = try Managed.init(arena);
        try power.pow(&five, k);
        var product = try Managed.init(arena);
        try product.mul(&number, &power);
        number = product;
        exponent = exp2;
    }
    const digits = number.toString(arena, 10, .lower) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidBase => unreachable,
    };
    return .{ .digits = digits, .exponent = exponent };
}

/// Keeps the leading `keep` digits of `digits`, rounding half to even on the
/// exact remainder. The result can be one digit longer after a carry; with
/// `keep <= 0` it is "0" or "1".
fn roundDigits(arena: Allocator, digits: []const u8, keep: i64) Allocator.Error![]u8 {
    if (keep >= digits.len) {
        const out = try arena.alloc(u8, @intCast(keep));
        @memcpy(out[0..digits.len], digits);
        @memset(out[digits.len..], '0');
        return out;
    }
    if (keep < 0) return arena.dupe(u8, "0");

    const k: usize = @intCast(keep);
    const dropped = digits[k..];
    const last_odd = k > 0 and (digits[k - 1] - '0') % 2 == 1;
    const round_up = switch (std.math.order(dropped[0], '5')) {
        .gt => true,
        .lt => false,
        .eq => std.mem.indexOfNone(u8, dropped[1..], "0") != null or last_odd,
    };
    if (k == 0) return arena.dupe(u8, if (round_up) "1" else "0");

    var out = try arena.alloc(u8, k + 1);
    @memcpy(out[1..], digits[0..k]);
    out[0] = '0';
    if (round_up) {
        var j = k;
        while (true) : (j -= 1) {
            if (out[j] == '9') {
                out[j] = '0';
                continue;
            }
            out[j] += 1;
            break;
        }
    }
    return if (out[0] == '0') out[1..] else out;
}

pub fn fixedNotation(arena: Allocator, out: *std.ArrayList(u8), value: f80, precision: usize, alt: bool) Allocator.Error!void {
    const exact = try exactDecimal(arena, value);
    const keep = @as(i64, @intCast(exact.digits.len)) + exact.exponent + @as(i64, @intCast(precision));
    var scaled: []const u8 = try roundDigits(arena, exact.digits, keep);
    if (scaled.len <= precision) {
        const padded = try arena.alloc(u8, precision + 1);
        @memset(padded[0 .. padded.len - scaled.len], '0');
        @memcpy(padded[padded.len - scaled.len ..], scaled);
        scaled = padded;
    }
    try out.appendSlice(arena, scaled[0 .. scaled.len - precision]);
    if (precision != 0 or alt) try out.append(arena, '.');
    try out.appendSlice(arena, scaled[scaled.len - precision ..]);
}

/// Rounds to `significant` digits and returns them with the decimal exponent
/// of the first one.
fn significantDigits(arena: Allocator, value: f80, significant: usize) Allocator.Error!struct { digits: []const u8, exponent: i64 } {
    const exact = try exactDecimal(arena, value);
    var exponent = @as(i64, @intCast(exact.digits.len)) - 1 + exact.exponent;
    if (value == 0) exponent = 0;
    var digits = try roundDigits(arena, exact.digits, @intCast(significant));
    if (digits.len > significant) {
        exponent += 1;
        digits = digits[0..significant];
    }
    return .{ .digits = digits, .exponent = exponent };
}

pub fn scientificNotation(arena: Allocator, out: *std.ArrayList(u8), value: f80, precision: usize, alt: bool, upper: bool) Allocator.Error!void {
    const rounded = try significantDigits(arena, value, precision + 1);
    try writeScientific(arena, out, rounded.digits, rounded.exponent, alt, upper);
}

fn writeScientific(arena: Allocator, out: *std.ArrayList(u8), digits: []const u8, exponent: i64, alt: bool, upper: bool) Allocator.Error!void {
    try out.append(arena, digits[0]);
    if (digits.len > 1 or alt) try out.append(arena, '.');
    try out.appendSlice(arena, digits[1..]);
    try out.append(arena, if (upper) 'E' else 'e');
    try out.append(arena, if (exponent < 0) '-' else '+');
    try out.print(arena, "{d:0>2}", .{@abs(exponent)});
}

pub fn generalNotation(arena: Allocator, out: *std.ArrayList(u8), value: f80, requested: usize, alt: bool, upper: bool) Allocator.Error!void {
    const precision = @max(requested, 1);
    const rounded = try significantDigits(arena, value, precision);
    const start = out.items.len;
    if (rounded.exponent < precision and rounded.exponent >= -4) {
        const fraction: usize = @intCast(@as(i64, @intCast(precision)) - 1 - rounded.exponent);
        try fixedNotation(arena, out, value, fraction, alt);
        if (!alt) stripFraction(out, start, out.items.len);
        return;
    }
    try writeScientific(arena, out, rounded.digits, rounded.exponent, alt, upper);
    if (!alt) {
        const e = std.mem.lastIndexOfScalar(u8, out.items[start..], if (upper) 'E' else 'e').? + start;
        const tail = try arena.dupe(u8, out.items[e..]);
        stripFraction(out, start, e);
        try out.appendSlice(arena, tail);
    }
}

/// Drops trailing zeros (and a bare decimal point) from the number in
/// `out.items[start..end]`, which must be the end of the buffer.
fn stripFraction(out: *std.ArrayList(u8), start: usize, end: usize) void {
    const number = out.items[start..end];
    if (std.mem.indexOfScalar(u8, number, '.') == null) {
        out.shrinkRetainingCapacity(end);
        return;
    }
    var len = number.len;
    while (len > 0 and number[len - 1] == '0') len -= 1;
    if (len > 0 and number[len - 1] == '.') len -= 1;
    out.shrinkRetainingCapacity(start + len);
}

/// `%a` the way glibc prints a `long double`: the leading hex digit is the
/// top nibble of the 64-bit significand.
pub fn hexNotation(arena: Allocator, out: *std.ArrayList(u8), value: f80, precision: ?usize, alt: bool, upper: bool) Allocator.Error!void {
    const bits: u80 = @bitCast(value);
    const mantissa: u64 = @truncate(bits);
    const biased: i64 = @intCast((bits >> 64) & 0x7fff);
    var exponent: i64 = if (value == 0) 0 else (if (biased == 0) 1 else biased) - 16383 - 3;

    var digits: [17]u8 = undefined;
    var count: usize = 16;
    var kept: u128 = mantissa;
    if (precision) |p| {
        if (p < 15) {
            count = p + 1;
            const shift: u7 = @intCast(4 * (16 - count));
            const rest = kept & ((@as(u128, 1) << shift) - 1);
            const half = @as(u128, 1) << (shift - 1);
            kept >>= shift;
            if (rest > half or (rest == half and kept & 1 == 1)) kept += 1;
            if (kept >> @intCast(4 * count) != 0) {
                // A carry out of the leading digit renormalises to 0x1.
                kept = @as(u128, 1) << @intCast(4 * (count - 1));
                exponent += 4;
            }
        }
    }
    const case: std.fmt.Case = if (upper) .upper else .lower;
    _ = std.fmt.printInt(&digits, kept, 16, case, .{ .width = count, .fill = '0' });
    if (value == 0) @memset(digits[0..count], '0');

    var fraction: []const u8 = digits[1..count];
    if (precision) |p| {
        if (p > fraction.len) {
            try out.append(arena, digits[0]);
            try out.append(arena, '.');
            try out.appendSlice(arena, fraction);
            try out.appendNTimes(arena, '0', p - fraction.len);
            return finishHex(arena, out, exponent, upper);
        }
    } else {
        fraction = std.mem.trimEnd(u8, fraction, "0");
    }
    try out.append(arena, digits[0]);
    if (fraction.len != 0 or alt) try out.append(arena, '.');
    try out.appendSlice(arena, fraction);
    try finishHex(arena, out, exponent, upper);
}

fn finishHex(arena: Allocator, out: *std.ArrayList(u8), exponent: i64, upper: bool) Allocator.Error!void {
    try out.append(arena, if (upper) 'P' else 'p');
    try out.append(arena, if (exponent < 0) '-' else '+');
    try out.print(arena, "{d}", .{@abs(exponent)});
}

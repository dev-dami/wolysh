//! Reads what stands inside `${...}`.

const std = @import("std");
const compound = @import("../../base/compound.zig");
const param_ops = @import("../param_ops.zig");
const scan = @import("scan.zig");

const isIdentStart = scan.isIdentStart;
const isIdentChar = scan.isIdentChar;
const findTopLevel = scan.findTopLevel;

pub fn isAllSubscript(subscript: []const u8) bool {
    return std.mem.eql(u8, subscript, "@") or std.mem.eql(u8, subscript, "*");
}

fn isName(text: []const u8) bool {
    if (text.len == 0 or !isIdentStart(text[0])) return false;
    for (text[1..]) |c| {
        if (!isIdentChar(c)) return false;
    }
    return true;
}

/// Length of the parameter at the start of `s`: a name with an optional
/// `[subscript]`, a run of digits, or one special character.
pub fn paramLength(s: []const u8) ?usize {
    if (s.len == 0) return null;
    if (isIdentStart(s[0])) {
        var i: usize = 1;
        while (i < s.len and isIdentChar(s[i])) i += 1;
        if (i < s.len and s[i] == '[') return (compound.closeBracket(s, i) orelse return null) + 1;
        return i;
    }
    if (std.ascii.isDigit(s[0])) {
        var i: usize = 1;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        return i;
    }
    if (std.mem.indexOfScalar(u8, "@*#?-$!", s[0]) != null) return 1;
    return null;
}

const ParamRef = struct { name: []const u8, subscript: ?[]const u8 };

/// Splits a parameter that `paramLength` accepted into name and subscript.
pub fn splitParam(s: []const u8) ParamRef {
    if (s.len > 0 and s[s.len - 1] == ']') {
        if (std.mem.indexOfScalar(u8, s, '[')) |open| return .{ .name = s[0..open], .subscript = s[open + 1 .. s.len - 1] };
    }
    return .{ .name = s, .subscript = null };
}

const Op = enum {
    none,
    length,
    names,
    keys,
    use_default,
    assign_default,
    fail_unset,
    use_alternate,
    remove_prefix,
    remove_suffix,
    replace,
    substring,
    upper,
    lower,
    transform,
};

/// A parsed `${...}`:
///
///     ${p} ${#p} ${!p} ${!prefix*} ${!a[@]}
///     ${p-w} ${p=w} ${p?w} ${p+w}, each also with `:`
///     ${p#pat} ${p##pat} ${p%pat} ${p%%pat}
///     ${p/pat/rep} ${p//pat/rep} ${p/#pat/rep} ${p/%pat/rep}
///     ${p:off} ${p:off:len} ${p^} ${p^^} ${p,} ${p,,} ${p@X}
pub const Braced = struct {
    name: []const u8 = "",
    subscript: ?[]const u8 = null,
    /// `${!name}`: the parameter that `name`'s value names.
    indirect: bool = false,
    op: Op = .none,
    /// `${p:-w}` rather than `${p-w}`: an empty value counts as unset.
    colon: bool = false,
    /// The doubled operators `##`, `%%`, `^^` and `,,`.
    twice: bool = false,
    /// `${!prefix*}` and `${!a[*]}` rather than their `@` forms.
    star: bool = false,
    mode: param_ops.ReplaceMode = .first,
    /// The word, pattern, transform letter or substring offset.
    word: []const u8 = "",
    /// The replacement or substring length, when present.
    word2: ?[]const u8 = null,
};

pub fn parseBraced(inner: []const u8) ?Braced {
    var b = Braced{};
    var rest = inner;
    if (rest.len > 1 and rest[0] == '#') {
        if (paramLength(rest[1..])) |n| {
            if (n == rest.len - 1) {
                const ref = splitParam(rest[1..]);
                return .{ .name = ref.name, .subscript = ref.subscript, .op = .length };
            }
        }
    }
    if (rest.len > 1 and rest[0] == '!') {
        rest = rest[1..];
        const last = rest[rest.len - 1];
        if ((last == '*' or last == '@') and isName(rest[0 .. rest.len - 1])) {
            return .{ .name = rest[0 .. rest.len - 1], .op = .names, .star = last == '*' };
        }
        b.indirect = true;
    }
    const n = paramLength(rest) orelse return null;
    const ref = splitParam(rest[0..n]);
    b.name = ref.name;
    b.subscript = ref.subscript;
    rest = rest[n..];
    if (rest.len == 0) {
        if (b.indirect) {
            if (ref.subscript) |sub| {
                if (isAllSubscript(sub)) return .{ .name = ref.name, .op = .keys, .star = sub[0] == '*' };
            }
        }
        return b;
    }
    if (!parseOperator(&b, rest)) return null;
    return b;
}

/// Reads the operator and operands after the name in `rest` into `b`. False
/// when `rest` is not a valid operator.
fn parseOperator(b: *Braced, rest: []const u8) bool {
    switch (rest[0]) {
        ':' => {
            if (rest.len > 1 and std.mem.indexOfScalar(u8, "-=?+", rest[1]) != null) {
                b.colon = true;
                b.op = wordOp(rest[1]);
                b.word = rest[2..];
                return true;
            }
            b.op = .substring;
            const body = rest[1..];
            if (findTopLevel(body, ':')) |at| {
                b.word = body[0..at];
                b.word2 = body[at + 1 ..];
            } else {
                if (std.mem.trim(u8, body, " \t").len == 0) return false;
                b.word = body;
            }
        },
        '-', '=', '?', '+' => {
            b.op = wordOp(rest[0]);
            b.word = rest[1..];
        },
        '#', '%', '^', ',' => {
            b.op = switch (rest[0]) {
                '#' => .remove_prefix,
                '%' => .remove_suffix,
                '^' => .upper,
                else => .lower,
            };
            b.twice = rest.len > 1 and rest[1] == rest[0];
            b.word = rest[if (b.twice) 2 else 1..];
        },
        '/' => {
            b.op = .replace;
            var body = rest[1..];
            if (body.len > 0) {
                b.mode = switch (body[0]) {
                    '/' => .all,
                    '#' => .prefix,
                    '%' => .suffix,
                    else => .first,
                };
                if (b.mode != .first) body = body[1..];
            }
            if (findTopLevel(body, '/')) |at| {
                b.word = body[0..at];
                b.word2 = body[at + 1 ..];
            } else {
                b.word = body;
            }
        },
        '@' => {
            if (rest.len != 2 or std.mem.indexOfScalar(u8, "QEPULuaAK", rest[1]) == null) return false;
            b.op = .transform;
            b.word = rest[1..2];
        },
        else => return false,
    }
    return true;
}

fn wordOp(c: u8) Op {
    return switch (c) {
        '-' => .use_default,
        '=' => .assign_default,
        '?' => .fail_unset,
        else => .use_alternate,
    };
}

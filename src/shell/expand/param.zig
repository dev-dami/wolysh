//! The value of a parameter, and what its operator does to it.

const std = @import("std");
const shell = @import("../shell.zig");
const arith = @import("../arith.zig");
const value = @import("../../base/value.zig");
const arrays = @import("../arrays.zig");
const param_ops = @import("../param_ops.zig");
const special_vars = @import("../special_vars.zig");
const expand = @import("../expand.zig");
const scan = @import("scan.zig");
const param_syntax = @import("param_syntax.zig");

const printError = expand.printError;
const expandLiteral = expand.expandLiteral;
const Expander = expand.Expander;
const Error = scan.Error;
const isIdentStart = scan.isIdentStart;
const findClosingDouble = scan.findClosingDouble;
const skipBacktick = scan.skipBacktick;
const skipExpansion = scan.skipExpansion;
const isAllSubscript = param_syntax.isAllSubscript;
const paramLength = param_syntax.paramLength;
const splitParam = param_syntax.splitParam;
const Braced = param_syntax.Braced;
const parseBraced = param_syntax.parseBraced;

/// `$-`: the option letters the shell is running with.
pub fn optionLetters(self: *Expander) []const u8 {
    const o = self.sh.options;
    const flags = [_]struct { u8, bool }{
        .{ 'a', o.allexport },
        .{ 'e', o.errexit },
        .{ 'f', o.noglob },
        .{ 'i', self.sh.interactive },
        .{ 'l', self.sh.login },
        .{ 'm', self.sh.job_control },
        .{ 'u', o.nounset },
        .{ 'x', o.xtrace },
        .{ 'C', o.noclobber },
        .{ 'E', o.errtrace },
        // History expansion only ever applies to interactive input.
        .{ 'H', o.histexpand and self.sh.interactive },
    };
    var n: usize = 0;
    for (flags) |flag| {
        if (!flag[1]) continue;
        self.scratch[n] = flag[0];
        n += 1;
    }
    return self.scratch[0..n];
}

/// The value of one parameter: a single string, or the fields of `$@`,
/// `${name[@]}` and the other multi-field forms.
pub const Param = struct {
    set: bool,
    list: bool = false,
    /// `*` rather than `@`: quoted, the fields join into one.
    star: bool = false,
    text: []const u8 = "",
    items: []const []const u8 = &.{},
    /// Each item's array index, for `${name[@]:offset}` on a sparse array;
    /// null means the items are numbered from 0.
    indices: ?[]const usize = null,
    /// `$@` and `$*`, where offset 0 of `${@:offset}` is `$0`.
    positional: bool = false,
    /// `${scalar[@]}`, whose `${x[@]:offset}` slices the string.
    scalar: bool = false,
    /// `${name[@]}` of a variable that does not exist, as opposed to an
    /// empty array; `set -u` rejects only the former's length.
    undeclared: bool = false,
};

/// `$name`, `$1`, `$!` and the other unbraced forms.
pub fn expandSimple(self: *Expander, name: []const u8, quoted: bool) Error!void {
    try self.emitParam(try namedParam(self, name), quoted);
}

/// The value of an unbraced parameter, which `set -u` may reject.
pub fn namedParam(self: *Expander, name: []const u8) Error!Param {
    const p = try self.resolve(name, null);
    try self.requireSet(p, .{ .name = name, .subscript = null });
    return p;
}

/// `${...}`; `Braced` lists the forms.
pub fn expandBraced(self: *Expander, inner: []const u8, quoted: bool) Error!void {
    const b = parseBraced(inner) orelse {
        printError(self.sh, "wsh: ${{{s}}}: bad substitution\n", .{inner});
        return error.BadSubstitution;
    };
    switch (b.op) {
        .names => return self.emitList(try self.namesWithPrefix(b.name), b.star, quoted),
        .keys => return self.emitList(try self.keysOf(b.name), b.star, quoted),
        else => {},
    }
    const ref = Label{ .name = b.name, .subscript = b.subscript };
    const p = if (b.indirect) try self.resolveIndirect(b.name, b.subscript) else try self.resolve(b.name, b.subscript);
    switch (b.op) {
        .names, .keys => unreachable,
        .none => {
            try self.requireSet(p, ref);
            return self.emitParam(p, quoted);
        },
        .length => {
            if (p.list) {
                if (p.undeclared) try self.requireSet(.{ .set = false }, .{ .name = b.name, .subscript = null });
                return self.emit(try self.number(p.items.len), quoted);
            }
            try self.requireSet(p, ref);
            return self.emit(try self.number(param_ops.charCount(p.text)), quoted);
        },
        .use_default => {
            if (isMissing(p, b.colon)) return self.emitOperand(b.word, quoted);
            return self.emitParam(p, quoted);
        },
        .use_alternate => {
            if (!isMissing(p, b.colon)) return self.emitOperand(b.word, quoted);
        },
        .assign_default => {
            if (!isMissing(p, b.colon)) return self.emitParam(p, quoted);
            if (b.indirect or !isIdentStart(b.name[0])) {
                printError(self.sh, "wsh: {f}: cannot assign in this way\n", .{ref});
                return error.BadSubstitution;
            }
            try self.assignParam(b.name, b.subscript, try self.operandText(b.word));
            return self.emitParam(try self.resolve(b.name, b.subscript), quoted);
        },
        .fail_unset => {
            if (!isMissing(p, b.colon)) return self.emitParam(p, quoted);
            const message = if (b.word.len != 0)
                try self.operandText(b.word)
            else if (b.colon) "parameter null or not set" else "parameter not set";
            printError(self.sh, "wsh: {f}: {s}\n", .{ ref, message });
            return error.UnboundVariable;
        },
        .substring => {
            try self.requireSet(p, ref);
            return self.emitParam(try self.substring(p, b.word, b.word2), quoted);
        },
        .transform => {
            try self.requireSet(p, ref);
            switch (b.word[0]) {
                'A' => return self.emit(try self.assignmentText(b.name, p), quoted),
                'K' => return self.emit(try self.keyValueText(b.name, p), quoted),
                else => return self.emitParam(try self.applyOperator(p, b), quoted),
            }
        },
        .remove_prefix, .remove_suffix, .replace, .upper, .lower => {
            try self.requireSet(p, ref);
            return self.emitParam(try self.applyOperator(p, b), quoted);
        },
    }
}

pub fn emitParam(self: *Expander, p: Param, quoted: bool) Error!void {
    if (p.list) return self.emitList(p.items, p.star, quoted);
    return self.emit(p.text, quoted);
}

/// `set -u`: an unset parameter is an error, except the multi-field forms.
pub fn requireSet(self: *Expander, p: Param, ref: Label) Error!void {
    if (p.set or p.list or !self.sh.options.nounset) return;
    printError(self.sh, "wsh: {f}: unbound variable\n", .{ref});
    return error.UnboundVariable;
}

pub fn resolve(self: *Expander, name: []const u8, subscript: ?[]const u8) Error!Param {
    const sh = self.sh;
    if (std.ascii.isDigit(name[0])) {
        const idx = std.fmt.parseInt(usize, name, 10) catch return .{ .set = false };
        if (idx == 0) return .{ .set = true, .text = sh.script_name };
        if (idx <= sh.positional.len) return .{ .set = true, .text = sh.positional[idx - 1] };
        return .{ .set = false };
    }
    if (!isIdentStart(name[0])) {
        return switch (name[0]) {
            '@', '*' => .{
                .set = sh.positional.len != 0,
                .list = true,
                .star = name[0] == '*',
                .items = sh.positional,
                .positional = true,
            },
            '#' => .{ .set = true, .text = try self.number(sh.positional.len) },
            '?' => .{ .set = true, .text = try self.number(sh.last_status) },
            '$' => .{ .set = true, .text = try self.number(sh.pid) },
            '!' => if (sh.last_bg_pid == 0) .{ .set = false } else .{ .set = true, .text = try self.number(sh.last_bg_pid) },
            '-' => .{ .set = true, .text = try self.arena.dupe(u8, self.optionLetters()) },
            else => .{ .set = false },
        };
    }
    const v = variable(sh, name);
    const sub = subscript orelse {
        const val = v orelse return .{ .set = false };
        // A wsh list (made by `let`) is every element; a Bash array or
        // map is its element 0, as in Bash.
        if ((val == .list or val == .map) and !sh.isNativeList(name)) return self.element(name, v, "0");
        return .{ .set = true, .text = try self.textOf(val) };
    };
    if (isAllSubscript(sub)) return self.allItems(v, sub[0] == '*');
    return self.element(name, v, sub);
}

/// `${name[@]}`: the set elements in index order. A scalar is a
/// one-element array.
pub fn allItems(self: *Expander, v: ?value.Value, star: bool) Error!Param {
    const val = v orelse return .{ .set = false, .list = true, .star = star, .undeclared = true };
    var items: std.ArrayList([]const u8) = .empty;
    var indices: std.ArrayList(usize) = .empty;
    switch (val) {
        .list => |list| for (list, 0..) |item, i| {
            if (item == .none) continue;
            try items.append(self.arena, try self.textOf(item));
            try indices.append(self.arena, i);
        },
        .map => |entries| for (entries, 0..) |entry, i| {
            if (entry.value == .none) continue;
            try items.append(self.arena, try self.textOf(entry.value));
            try indices.append(self.arena, i);
        },
        else => {
            try items.append(self.arena, try self.textOf(val));
            try indices.append(self.arena, 0);
        },
    }
    return .{
        .set = items.items.len != 0,
        .list = true,
        .star = star,
        .items = items.items,
        .indices = indices.items,
        .scalar = val != .list and val != .map,
    };
}

/// `${name[subscript]}`: an arithmetic index for an indexed array (negative
/// counts from the end), a key for an associative one.
pub fn element(self: *Expander, name: []const u8, v: ?value.Value, subscript: []const u8) Error!Param {
    const val = v orelse return .{ .set = false };
    if (val == .map) {
        const key = try expandLiteral(self.sh, self.arena, subscript);
        for (val.map) |entry| {
            if (!std.mem.eql(u8, entry.key, key)) continue;
            if (entry.value == .none) break;
            return .{ .set = true, .text = try self.textOf(entry.value) };
        }
        return .{ .set = false };
    }
    const n = try self.arithOperand(subscript);
    const len: usize = if (val == .list) val.list.len else 1;
    const index: i64 = if (n < 0) n + @as(i64, @intCast(len)) else n;
    if (index < 0) {
        printError(self.sh, "wsh: {s}: bad array subscript\n", .{name});
        return .{ .set = false };
    }
    if (index >= len) return .{ .set = false };
    const item = if (val == .list) val.list[@intCast(index)] else val;
    if (item == .none) return .{ .set = false };
    return .{ .set = true, .text = try self.textOf(item) };
}

/// `${!name}`: the parameter that `name`'s value names.
pub fn resolveIndirect(self: *Expander, name: []const u8, subscript: ?[]const u8) Error!Param {
    // A nameref's `${!ref}` is the name it refers to.
    if (subscript == null and self.sh.isNameref(name)) {
        if (self.sh.vars.get(name)) |stored| switch (stored) {
            .string => |target| return .{ .set = true, .text = target },
            else => {},
        };
        return .{ .set = false };
    }
    const ref = try self.resolve(name, subscript);
    if (!ref.set or ref.list) {
        printError(self.sh, "wsh: {f}: invalid indirect expansion\n", .{Label{ .name = name, .subscript = subscript }});
        return error.BadSubstitution;
    }
    const target = ref.text;
    if ((paramLength(target) orelse 0) != target.len or target.len == 0) {
        printError(self.sh, "wsh: {s}: invalid variable name\n", .{target});
        return error.BadSubstitution;
    }
    const t = splitParam(target);
    return self.resolve(t.name, t.subscript);
}

/// `${!prefix*}`: the names of set variables starting with `prefix`.
pub fn namesWithPrefix(self: *Expander, prefix: []const u8) Error![]const []const u8 {
    const sh = self.sh;
    var names: std.ArrayList([]const u8) = .empty;
    var vars = sh.vars.iterator();
    while (vars.next()) |entry| {
        if (entry.value_ptr.* == .none or !std.mem.startsWith(u8, entry.key_ptr.*, prefix)) continue;
        try names.append(self.arena, entry.key_ptr.*);
    }
    var env = sh.env.iterator();
    while (env.next()) |entry| {
        const name = entry.key_ptr.*;
        if (std.mem.startsWith(u8, name, prefix) and !sh.vars.contains(name)) try names.append(self.arena, name);
    }
    for (special_vars.names) |name| {
        if (std.mem.startsWith(u8, name, prefix) and !sh.vars.contains(name) and sh.env.get(name) == null) {
            try names.append(self.arena, name);
        }
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);
    return names.items;
}

/// `${!name[@]}`: the indices of the set elements, or the keys.
pub fn keysOf(self: *Expander, name: []const u8) Error![]const []const u8 {
    const val = variable(self.sh, name) orelse return &.{};
    var keys: std.ArrayList([]const u8) = .empty;
    switch (val) {
        .list => |list| for (list, 0..) |item, i| {
            if (item != .none) try keys.append(self.arena, try self.number(i));
        },
        .map => |entries| for (entries) |entry| try keys.append(self.arena, entry.key),
        else => try keys.append(self.arena, "0"),
    }
    return keys.items;
}

/// `${name:offset}` and `${name:offset:length}`: characters of a string,
/// or elements of a list (`$@` counts `$0` as offset 0).
pub fn substring(self: *Expander, p: Param, offset_text: []const u8, length_text: ?[]const u8) Error!Param {
    const offset = try self.arithOperand(offset_text);
    const length: ?i64 = if (length_text) |text| try self.arithOperand(text) else null;
    if (!p.list) return .{ .set = true, .text = try self.substringText(p.text, offset, length) };
    if (p.scalar) {
        const text = try self.substringText(p.items[0], offset, length);
        return .{ .set = true, .list = true, .star = p.star, .items = try self.arena.dupe([]const u8, &.{text}) };
    }
    if (length) |l| {
        if (l < 0) return self.negativeLength(l);
    }
    var items: std.ArrayList([]const u8) = .empty;
    if (p.positional) {
        const count: i64 = @intCast(p.items.len);
        const start = if (offset < 0) offset + count + 1 else offset;
        if (start == 0) try items.append(self.arena, self.sh.script_name);
        if (start >= 0 and start <= count) try items.appendSlice(self.arena, p.items[@intCast(@max(start, 1) - 1)..]);
    } else if (p.items.len != 0) {
        const last_index: i64 = @intCast(if (p.indices) |ix| ix[ix.len - 1] else p.items.len - 1);
        const start = if (offset < 0) offset + last_index + 1 else offset;
        if (start >= 0) {
            for (p.items, 0..) |item, i| {
                const index: i64 = @intCast(if (p.indices) |ix| ix[i] else i);
                if (index >= start) try items.append(self.arena, item);
            }
        }
    }
    if (length) |l| items.items.len = @min(items.items.len, @as(usize, @intCast(l)));
    return .{ .set = true, .list = true, .star = p.star, .items = items.items };
}

/// Characters `offset` onwards; a negative offset counts from the end and
/// a negative length stops that many characters before it.
pub fn substringText(self: *Expander, text: []const u8, offset: i64, length: ?i64) Error![]const u8 {
    const count: i64 = @intCast(param_ops.charCount(text));
    const start = if (offset < 0) offset + count else offset;
    if (start < 0 or start > count) return "";
    var end = count;
    if (length) |l| {
        end = if (l < 0) count + l else start + @min(l, count - start);
        if (end < start) return self.negativeLength(l);
    }
    return text[param_ops.charOffset(text, @intCast(start))..param_ops.charOffset(text, @intCast(end))];
}

pub fn negativeLength(self: *Expander, length: i64) Error {
    printError(self.sh, "wsh: {d}: substring expression < 0\n", .{length});
    return error.BadSubstitution;
}

/// The pattern and case operators and `@` transforms, applied to the value
/// or to each element.
pub fn applyOperator(self: *Expander, p: Param, b: Braced) Error!Param {
    const pattern = if (b.op == .transform) "" else try self.patternText(b.word);
    const replacement = if (b.word2) |w| try self.patternText(w) else "";
    var out = p;
    if (p.list) {
        const items = try self.arena.alloc([]const u8, p.items.len);
        for (p.items, 0..) |item, i| items[i] = try self.applyText(item, b, pattern, replacement);
        out.items = items;
    } else {
        out.text = try self.applyText(p.text, b, pattern, replacement);
    }
    return out;
}

pub fn applyText(self: *Expander, text: []const u8, b: Braced, pattern: []const u8, replacement: []const u8) Error![]const u8 {
    const a = self.arena;
    return switch (b.op) {
        .remove_prefix => param_ops.removePrefix(a, text, pattern, b.twice),
        .remove_suffix => param_ops.removeSuffix(a, text, pattern, b.twice),
        .replace => param_ops.replace(a, text, pattern, replacement, b.mode),
        .upper => param_ops.convertCase(a, text, pattern, true, !b.twice),
        .lower => param_ops.convertCase(a, text, pattern, false, !b.twice),
        .transform => switch (b.word[0]) {
            'Q' => param_ops.quoteSingle(a, text),
            'E' => param_ops.expandEscapes(a, text),
            'P' => blk: {
                const render = expand.render_prompt orelse {
                    self.report("cannot render a prompt string", b.name);
                    return error.ExecutionFailed;
                };
                break :blk render(self.sh, a, text, b.name) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => text,
                };
            },
            'U' => param_ops.caseAll(a, text, true),
            'L' => param_ops.caseAll(a, text, false),
            'u' => param_ops.capitalize(a, text),
            'a' => a.dupe(u8, arrays.flagLetters(self.sh, b.name, &self.flag_buf)),
            else => unreachable,
        },
        else => unreachable,
    };
}

/// `${name@A}`: an assignment that recreates the variable.
pub fn assignmentText(self: *Expander, name: []const u8, p: Param) Error![]const u8 {
    if (variable(self.sh, name)) |v| {
        if (v == .list or v == .map) return (try arrays.describe(self.sh, self.arena, name)) orelse "";
    }
    const quoted = try param_ops.quoteSingle(self.arena, p.text);
    const flags = arrays.flagLetters(self.sh, name, &self.flag_buf);
    if (flags.len == 0) return std.fmt.allocPrint(self.arena, "{s}={s}", .{ name, quoted });
    return std.fmt.allocPrint(self.arena, "declare -{s} {s}={s}", .{ flags, name, quoted });
}

/// `${name@K}`: the value quoted, or an array's keys and quoted values.
pub fn keyValueText(self: *Expander, name: []const u8, p: Param) Error![]const u8 {
    const v = variable(self.sh, name) orelse return param_ops.quoteSingle(self.arena, p.text);
    var out: std.ArrayList(u8) = .empty;
    switch (v) {
        .list => |list| for (list, 0..) |item, i| {
            if (item == .none) continue;
            if (out.items.len != 0) try out.append(self.arena, ' ');
            try out.print(self.arena, "{d} {s}", .{ i, try param_ops.quoteDouble(self.arena, try self.textOf(item)) });
        },
        .map => |entries| for (entries) |entry| {
            if (out.items.len != 0) try out.append(self.arena, ' ');
            try out.print(self.arena, "{s} {s}", .{
                try param_ops.quoteKey(self.arena, entry.key),
                try param_ops.quoteDouble(self.arena, try self.textOf(entry.value)),
            });
        },
        else => return param_ops.quoteSingle(self.arena, p.text),
    }
    return out.items;
}

/// `${name:=word}`.
pub fn assignParam(self: *Expander, name: []const u8, subscript: ?[]const u8, text: []const u8) Error!void {
    const result = if (subscript) |sub|
        arrays.assignElement(self.sh, self.arena, name, sub, text, false)
    else if (self.sh.isReadonly(name))
        error.ReadonlyVariable
    else
        self.sh.setVar(name, .{ .string = text });
    result catch |err| switch (err) {
        error.ReadonlyVariable => {
            printError(self.sh, "wsh: {s}: readonly variable\n", .{name});
            return error.BadSubstitution;
        },
        else => |e| return e,
    };
}

/// A `${name:-word}` operand, expanded in place: inside double quotes it
/// stays one field, unquoted it splits like any other expansion.
pub fn emitOperand(self: *Expander, word: []const u8, quoted: bool) Error!void {
    const saved = self.bare_vars;
    self.bare_vars = false;
    defer self.bare_vars = saved;
    if (quoted) try self.scanOperandQuoted(word) else try self.scanText(word);
}

/// An operand inside double quotes: single quotes are literal and inner
/// double quotes only group, as in bash.
pub fn scanOperandQuoted(self: *Expander, word: []const u8) Error!void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < word.len) {
        switch (word[i]) {
            '\\' => i += 2,
            '`' => i = skipBacktick(word, i + 1),
            '$' => i = skipExpansion(word, i) orelse i + 1,
            '"' => {
                try self.scanDouble(word[start..i]);
                const end = findClosingDouble(word, i + 1);
                try self.scanDouble(word[i + 1 .. end]);
                i = if (end < word.len) end + 1 else word.len;
                start = i;
            },
            else => i += 1,
        }
    }
    try self.scanDouble(word[start..]);
}

/// An operand as one string, quotes removed.
pub fn operandText(self: *Expander, word: []const u8) Error![]const u8 {
    var sub = Expander{ .sh = self.sh, .arena = self.arena, .mode = .literal };
    try sub.scanText(word);
    return sub.buf.items;
}

/// An operand as a pattern, with quoted characters escaped.
pub fn patternText(self: *Expander, word: []const u8) Error![]const u8 {
    var sub = Expander{ .sh = self.sh, .arena = self.arena, .mode = .pattern };
    try sub.scanText(word);
    return sub.buf.items;
}

/// An arithmetic operand: a subscript, offset or length.
pub fn arithOperand(self: *Expander, text: []const u8) Error!i64 {
    return arith.evaluate(self.sh, self.arena, text);
}

pub fn number(self: *Expander, n: anytype) Error![]const u8 {
    return std.fmt.allocPrint(self.arena, "{d}", .{n});
}

pub fn textOf(self: *Expander, v: value.Value) Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        else => v.renderAlloc(self.arena) catch return error.OutOfMemory,
    };
}

/// The first character of `IFS` that `"$*"` joins with.
pub fn starSeparator(self: *Expander) Error![]const u8 {
    const seps = try self.separators();
    if (seps.len == 0) return "";
    const c = seps[0];
    return all_bytes[c .. @as(usize, c) + 1];
}

/// Lists and floats have no length bound, so values render into the arena.
pub fn renderValue(self: *Expander, v: value.Value) Error![]const u8 {
    return switch (v) {
        .string => |s| s,
        .none => "",
        .boolean => |b| if (b) "true" else "false",
        // The allocating writer fails only when allocation does.
        .int, .float, .list, .map => v.renderAlloc(self.arena) catch error.OutOfMemory,
    };
}

/// Every byte value once, so a one-byte separator can be returned by slice.
const all_bytes = blk: {
    var bytes: [256]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(i);
    break :blk bytes;
};

/// A variable's value, falling back to the environment. A declared but unset
/// variable (`local x`) holds `none` and counts as unset.
fn variable(sh: *shell.Shell, name: []const u8) ?value.Value {
    if (sh.getVar(name)) |v| return if (v == .none) null else v;
    if (sh.getEnv(name)) |text| return .{ .string = text };
    return null;
}

/// Whether `${name-word}` (or, with `colon`, `${name:-word}`) uses its word.
fn isMissing(p: Expander.Param, colon: bool) bool {
    if (!p.set) return true;
    if (!colon) return false;
    if (p.list) return p.items.len == 0 or (p.items.len == 1 and p.items[0].len == 0);
    return p.text.len == 0;
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}

/// How an error message names a parameter: `name`, `name[sub]` or `$1`.
const Label = struct {
    name: []const u8,
    subscript: ?[]const u8,

    pub fn format(self: Label, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (!isIdentStart(self.name[0])) try w.writeByte('$');
        try w.writeAll(self.name);
        if (self.subscript) |sub| try w.print("[{s}]", .{sub});
    }
};

//! `unset`, `alias` and `unalias`.

const std = @import("std");
const validName = @import("../base/names.zig").validName;
const arrays = @import("../shell/arrays.zig");
const exports_builtin = @import("exports.zig");
const builtins = @import("../exec/builtin.zig");

const Ctx = builtins.Ctx;

const UnsetMode = enum {
    /// No option: a variable, or else a function of that name (bash).
    either,
    variable,
    function,
    /// `unset -n`: the reference itself, not what it names.
    nameref,
};

/// `unset [-v|-f] [--] NAME...`.
pub fn builtinUnset(ctx: Ctx) u8 {
    var mode: UnsetMode = .either;
    var index: usize = 1;
    while (index < ctx.argv.len) : (index += 1) {
        const arg = ctx.argv[index];
        if (std.mem.eql(u8, arg, "--")) {
            index += 1;
            break;
        }
        if (arg.len < 2 or arg[0] != '-') break;
        for (arg[1..]) |flag| {
            switch (flag) {
                'v' => mode = .variable,
                'f' => mode = .function,
                'n' => mode = .nameref,
                else => {
                    ctx.errFmt("wsh: unset: -{c}: invalid option\nunset: usage: unset [-f] [-v] [-n] [name ...]\n", .{flag});
                    return 2;
                },
            }
        }
    }
    var status: u8 = 0;
    for (ctx.argv[index..]) |name| {
        const function_only = validName(name) and !ctx.sh.hasVar(name) and
            ctx.sh.getEnv(name) == null and ctx.sh.getFunc(name) != null;
        const ok = switch (mode) {
            .variable => unsetVariable(ctx, name),
            .nameref => if (ctx.sh.isNameref(name)) unsetNameref(ctx, name) else unsetVariable(ctx, name),
            .function => unsetFunction(ctx, name),
            .either => if (function_only) unsetFunction(ctx, name) else unsetVariable(ctx, name),
        };
        if (!ok) status = 1;
    }
    return status;
}

/// Removes a variable from the shell and the environment alike; an unset
/// name is not an error.
fn unsetVariable(ctx: Ctx, name: []const u8) bool {
    if (arrays.unsetElement(ctx.sh, name)) |element_status| return element_status == 0;
    if (!validName(name)) {
        ctx.errFmt("wsh: unset: `{s}': not a valid identifier\n", .{name});
        return false;
    }
    if (ctx.sh.isReadonly(name)) {
        ctx.errFmt("wsh: unset: {s}: cannot unset: readonly variable\n", .{name});
        return false;
    }
    _ = ctx.sh.unsetVar(name);
    _ = ctx.sh.unsetEnv(name);
    return true;
}

/// `unset -n NAME`: the reference itself, unless `declare -rn` locked it.
fn unsetNameref(ctx: Ctx, name: []const u8) bool {
    if (ctx.sh.readonly.contains(name)) {
        ctx.errFmt("wsh: unset: {s}: cannot unset: readonly variable\n", .{name});
        return false;
    }
    return ctx.sh.unsetNameref(name);
}

fn unsetFunction(ctx: Ctx, name: []const u8) bool {
    if (ctx.sh.isFuncReadonly(name)) {
        ctx.errFmt("wsh: unset: {s}: cannot unset: readonly function\n", .{name});
        return false;
    }
    ctx.sh.unexportFunc(name);
    if (ctx.sh.funcs.fetchRemove(name)) |kv| {
        ctx.sh.gpa.free(kv.key);
        ctx.sh.gpa.free(kv.value);
    }
    return true;
}

pub fn builtinAlias(ctx: Ctx) u8 {
    if (ctx.argv.len >= 2 and std.mem.eql(u8, ctx.argv[1], "-p")) {
        if (exports_builtin.listAliases(ctx) != 0) return 1;
        if (ctx.argv.len == 2) return 0;
        var rest = ctx;
        rest.argv = ctx.argv[1..];
        return builtinAlias(rest);
    }
    if (ctx.argv.len == 1) {
        var it = ctx.sh.aliases.iterator();
        while (it.next()) |entry| {
            ctx.outFmt("{s} = {s}\n", .{ entry.key_ptr.*, entry.value_ptr.* });
        }
        return 0;
    }
    var i: usize = 1;
    while (i < ctx.argv.len) : (i += 1) {
        const spec = ctx.argv[i];
        if (std.mem.indexOfScalar(u8, spec, '=')) |at| {
            ctx.sh.setAlias(spec[0..at], spec[at + 1 ..]) catch return 1;
        } else if (ctx.sh.getAlias(spec)) |text| {
            ctx.outFmt("{s}\n", .{text});
        } else {
            ctx.errFmt("wsh: alias: {s}: not found\n", .{spec});
            return 1;
        }
    }
    return 0;
}

pub fn builtinUnalias(ctx: Ctx) u8 {
    if (ctx.argv.len >= 2 and std.mem.eql(u8, ctx.argv[1], "-a")) {
        var it = ctx.sh.aliases.iterator();
        while (it.next()) |entry| {
            ctx.sh.gpa.free(entry.key_ptr.*);
            ctx.sh.gpa.free(entry.value_ptr.*);
        }
        ctx.sh.aliases.clearRetainingCapacity();
        return 0;
    }
    if (ctx.argv.len < 2) {
        ctx.err("wsh: unalias: expected a name\n");
        return 1;
    }
    var status: u8 = 0;
    var i: usize = 1;
    while (i < ctx.argv.len) : (i += 1) {
        if (ctx.sh.aliases.fetchRemove(ctx.argv[i])) |kv| {
            ctx.sh.gpa.free(kv.key);
            ctx.sh.gpa.free(kv.value);
        } else {
            ctx.errFmt("wsh: unalias: {s}: not found\n", .{ctx.argv[i]});
            status = 1;
        }
    }
    return status;
}

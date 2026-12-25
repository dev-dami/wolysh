//! Functions, the frames of running ones, aliases and abbreviations.

const std = @import("std");
const ast = @import("../../lang/ast.zig");
const shell = @import("../shell.zig");

const Shell = shell.Shell;

/// A function's definition. The table holds one reference and each running
/// call another, because a body may `unset -f` or redefine its own function
/// while its statements are still in use.
pub const Function = struct {
    gpa: std.mem.Allocator,
    refs: u32 = 1,
    /// Text of the declaration; `parsed` points into it.
    source: []const u8,
    /// Line the definition starts on, so the body reports the original lines.
    line: u32 = 1,
    /// The file it was defined in, for `BASH_SOURCE`.
    file: []const u8 = "",
    /// `source` as statements, made by the first call.
    parsed: ?[]const ast.Stmt = null,
    parsed_arena: std.heap.ArenaAllocator,

    pub fn retain(self: *Function) void {
        self.refs += 1;
    }

    pub fn release(self: *Function) void {
        self.refs -= 1;
        if (self.refs != 0) return;
        self.parsed_arena.deinit();
        self.gpa.free(self.source);
        self.gpa.free(self.file);
        self.gpa.destroy(self);
    }
};

pub fn defineFunc(self: *Shell, name: []const u8, source: []const u8) !void {
    if (self.readonly_funcs.contains(name)) return error.ReadonlyFunction;
    const function = try self.gpa.create(Function);
    errdefer self.gpa.destroy(function);
    const owned = try self.gpa.dupe(u8, source);
    errdefer self.gpa.free(owned);
    function.* = .{ .gpa = self.gpa, .source = owned, .parsed_arena = .init(self.gpa) };
    const gop = try self.funcs.getOrPut(name);
    if (gop.found_existing) {
        gop.value_ptr.*.release();
    } else {
        gop.key_ptr.* = self.gpa.dupe(u8, name) catch |err| {
            self.funcs.removeByPtr(gop.key_ptr);
            return err;
        };
    }
    gop.value_ptr.* = function;
}

/// Records where the function just defined as `name` came from.
pub fn setFuncOrigin(self: *Shell, name: []const u8, line: u32, file: []const u8) !void {
    const function = self.funcs.get(name) orelse return;
    const owned = try self.gpa.dupe(u8, file);
    self.gpa.free(function.file);
    function.file = owned;
    function.line = @max(line, 1);
}

pub fn unsetFunc(self: *Shell, name: []const u8) void {
    self.unexportFunc(name);
    const kv = self.funcs.fetchRemove(name) orelse return;
    self.gpa.free(kv.key);
    kv.value.release();
}

/// `export -f` / `readonly -f`: the name of an existing function is added to `set`.
pub fn markFunc(self: *Shell, set: *std.StringHashMap(void), name: []const u8) !void {
    if (set.contains(name)) return;
    const owned = try self.gpa.dupe(u8, name);
    errdefer self.gpa.free(owned);
    try set.put(owned, {});
}

pub fn exportFunc(self: *Shell, name: []const u8) !void {
    try self.markFunc(&self.exported_funcs, name);
}

pub fn unexportFunc(self: *Shell, name: []const u8) void {
    if (self.exported_funcs.fetchRemove(name)) |kv| self.gpa.free(kv.key);
}

pub fn readonlyFunc(self: *Shell, name: []const u8) !void {
    try self.markFunc(&self.readonly_funcs, name);
}

pub fn isFuncReadonly(self: *const Shell, name: []const u8) bool {
    return self.readonly_funcs.contains(name);
}

pub fn pushFrame(self: *Shell, name: []const u8, call_line: u32, file: []const u8) !void {
    const owned = try self.gpa.dupe(u8, name);
    errdefer self.gpa.free(owned);
    const owned_file = try self.gpa.dupe(u8, file);
    errdefer self.gpa.free(owned_file);
    try self.call_frames.append(self.gpa, .{ .name = owned, .call_line = call_line, .file = owned_file });
}

pub fn popFrame(self: *Shell) void {
    const frame = self.call_frames.pop() orelse return;
    self.gpa.free(frame.name);
    self.gpa.free(frame.file);
}

/// Whether a history entry is the one made for the command line being run
/// right now, by identity: an identical earlier entry does not count.
pub fn isEnteredLine(self: *const Shell, entry: []const u8) bool {
    return self.entered_entry.len != 0 and entry.ptr == self.entered_entry.ptr and entry.len == self.entered_entry.len;
}

/// The function as `() { ... }` for `BASH_FUNC_name%%`, or null for a
/// declaration that has no such form (named parameters).
pub fn exportForm(self: *const Shell, arena: std.mem.Allocator, name: []const u8) !?[]const u8 {
    const source = self.getFunc(name) orelse return null;
    var rest: []const u8 = std.mem.trim(u8, source, " \t\r\n");
    inline for (.{ "function", "fn" }) |keyword| {
        if (std.mem.startsWith(u8, rest, keyword) and rest.len > keyword.len and (rest[keyword.len] == ' ' or rest[keyword.len] == '\t')) {
            rest = std.mem.trimStart(u8, rest[keyword.len..], " \t");
            break;
        }
    }
    if (!std.mem.startsWith(u8, rest, name)) return null;
    rest = std.mem.trimStart(u8, rest[name.len..], " \t");
    if (std.mem.startsWith(u8, rest, "()")) return rest;
    if (std.mem.startsWith(u8, rest, "{")) return try std.fmt.allocPrint(arena, "() {s}", .{rest});
    return null;
}

/// The text of the function's declaration.
pub fn getFunc(self: *const Shell, name: []const u8) ?[]const u8 {
    const function = self.funcs.get(name) orelse return null;
    return function.source;
}

pub fn setAlias(self: *Shell, name: []const u8, val: []const u8) !void {
    const owned = try self.gpa.dupe(u8, val);
    errdefer self.gpa.free(owned);
    const gop = try self.aliases.getOrPut(name);
    if (gop.found_existing) {
        self.gpa.free(gop.value_ptr.*);
    } else {
        gop.key_ptr.* = try self.gpa.dupe(u8, name);
    }
    gop.value_ptr.* = owned;
}

pub fn getAlias(self: *const Shell, name: []const u8) ?[]const u8 {
    return self.aliases.get(name);
}

pub fn setAbbr(self: *Shell, name: []const u8, val: []const u8) !void {
    const owned = try self.gpa.dupe(u8, val);
    errdefer self.gpa.free(owned);
    const gop = try self.abbrs.getOrPut(name);
    if (gop.found_existing) {
        self.gpa.free(gop.value_ptr.*);
    } else {
        gop.key_ptr.* = self.gpa.dupe(u8, name) catch |err| {
            _ = self.abbrs.remove(name);
            return err;
        };
    }
    gop.value_ptr.* = owned;
}

pub fn getAbbr(self: *const Shell, name: []const u8) ?[]const u8 {
    return self.abbrs.get(name);
}

pub fn eraseAbbr(self: *Shell, name: []const u8) bool {
    const kv = self.abbrs.fetchRemove(name) orelse return false;
    self.gpa.free(kv.key);
    self.gpa.free(kv.value);
    return true;
}

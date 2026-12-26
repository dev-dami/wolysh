//! Variables: values, attributes, name references and local scopes.

const std = @import("std");
const value = @import("../../base/value.zig");
const special_vars = @import("../special_vars.zig");
const arrays = @import("../arrays.zig");
const shell = @import("../shell.zig");

const Attrs = shell.Shell.Attrs;
const SavedPositional = shell.Shell.SavedPositional;
const max_nameref_depth = shell.Shell.max_nameref_depth;
const Shell = shell.Shell;

/// A stored variable, else a computed one such as `RANDOM` or `UID`.
pub fn getVar(self: *const Shell, name_in: []const u8) ?value.Value {
    const name = self.deref(name_in);
    return self.vars.get(name) orelse special_vars.get(self, name);
}

pub fn hasVar(self: *const Shell, name: []const u8) bool {
    return self.vars.contains(self.deref(name));
}

/// The variable a name stands for: follows `declare -n` references until
/// a name that is not one. A reference to nothing (or to itself, or one
/// that loops) is the name itself, so assigning to it sets the reference.
pub fn deref(self: *const Shell, name: []const u8) []const u8 {
    if (self.nameref_count == 0) return name;
    var current = name;
    var hops: u8 = 0;
    while (hops < max_nameref_depth) : (hops += 1) {
        const attrs = self.attrs.get(current) orelse return current;
        if (!attrs.nameref) return current;
        const target = switch (self.vars.get(current) orelse return current) {
            .string => |text| text,
            else => return current,
        };
        if (target.len == 0 or std.mem.eql(u8, target, current)) return current;
        current = target;
    }
    return name;
}

/// True when `name` itself (not what it refers to) is a nameref.
pub fn isNameref(self: *const Shell, name: []const u8) bool {
    if (self.nameref_count == 0) return false;
    return (self.attrs.get(name) orelse return false).nameref;
}

/// `declare -n name=target`: stores the reference without following it.
pub fn setNameref(self: *Shell, name: []const u8, target: []const u8) !void {
    var attrs = self.getAttrs(name);
    attrs.nameref = false;
    try self.setAttrs(name, attrs);
    try self.storeVar(name, .{ .string = target });
    attrs.nameref = true;
    try self.setAttrs(name, attrs);
}

/// `unset -n name`: removes the reference, not the variable it names.
pub fn unsetNameref(self: *Shell, name: []const u8) bool {
    if (!self.isNameref(name)) return false;
    var attrs = self.getAttrs(name);
    attrs.nameref = false;
    self.setAttrs(name, attrs) catch {};
    if (self.vars.fetchRemove(name)) |kv| {
        self.gpa.free(kv.key);
        freeValue(self.gpa, kv.value);
    }
    return true;
}

/// Stores `val`, deep-copying it so the caller's arena can be reset. The
/// variable's `declare` attributes apply first; `RANDOM` and `SECONDS`
/// take the assignment without storing it.
pub fn setVar(self: *Shell, name_in: []const u8, val: value.Value) !void {
    const name = self.deref(name_in);
    if (special_vars.assign(self, name, val)) return;
    // Whatever is stored next is no longer the list `let` made.
    if (self.attrs.count() != 0) if (self.attrs.get(name)) |old| if (old.native_list) {
        var attrs = old;
        attrs.native_list = false;
        try self.setAttrs(name, attrs);
    };
    const stored = try arrays.applyAttrs(self, name, val);
    try self.storeVar(name, stored);
    // An exported variable's new value is what children see, as in Bash.
    if (self.env.getPtr(name)) |slot| try self.updateExported(slot, stored);
}

pub fn updateExported(self: *Shell, slot: *[]const u8, val: value.Value) !void {
    var buf: [64]u8 = undefined;
    const text: []const u8 = switch (val) {
        .string => |s| s,
        .int => |n| std.fmt.bufPrint(&buf, "{d}", .{n}) catch return,
        // Arrays are not exported; `none` (declared, unset) keeps the old text.
        else => return,
    };
    if (std.mem.eql(u8, slot.*, text)) return;
    const owned = try self.gpa.dupe(u8, text);
    self.gpa.free(slot.*);
    slot.* = owned;
}

/// True when `$name` stands for every element: a list made by `let`.
pub fn isNativeList(self: *const Shell, name: []const u8) bool {
    return (self.attrs.get(self.deref(name)) orelse return false).native_list;
}

/// `let name = [...]`: stores the value and, for a list, marks it as one
/// of wsh's own.
pub fn bindNative(self: *Shell, name: []const u8, val: value.Value) !void {
    try self.setVar(name, val);
    if (val != .list) return;
    const target = self.deref(name);
    var attrs = self.getAttrs(target);
    attrs.native_list = true;
    try self.setAttrs(target, attrs);
}

/// Stores `val` under exactly `name`, without following references.
pub fn storeVar(self: *Shell, name: []const u8, val: value.Value) !void {
    const owned = try cloneValue(self.gpa, val);
    errdefer freeValue(self.gpa, owned);
    const gop = try self.vars.getOrPut(name);
    if (gop.found_existing) {
        freeValue(self.gpa, gop.value_ptr.*);
    } else {
        gop.key_ptr.* = try self.gpa.dupe(u8, name);
    }
    gop.value_ptr.* = owned;
}

pub fn unsetVar(self: *Shell, name_in: []const u8) bool {
    const name = self.deref(name_in);
    if (self.isReadonly(name)) return false;
    if (self.attrs.fetchRemove(name)) |kv| self.gpa.free(kv.key);
    if (self.vars.fetchRemove(name)) |kv| {
        self.gpa.free(kv.key);
        freeValue(self.gpa, kv.value);
        return true;
    }
    return false;
}

/// Forgets the stored value of exactly `name`, keeping its attributes and its
/// environment entry.
pub fn dropVar(self: *Shell, name: []const u8) void {
    const kv = self.vars.fetchRemove(name) orelse return;
    self.gpa.free(kv.key);
    freeValue(self.gpa, kv.value);
}

pub fn getAttrs(self: *const Shell, name: []const u8) Attrs {
    return self.attrs.get(name) orelse .{};
}

pub fn setAttrs(self: *Shell, name: []const u8, attrs: Attrs) !void {
    if (self.attrs.get(name)) |old| {
        if (old.nameref and !attrs.nameref) self.nameref_count -= 1;
        if (!old.nameref and attrs.nameref) self.nameref_count += 1;
    } else if (attrs.nameref) {
        self.nameref_count += 1;
    }
    if (!attrs.any()) {
        if (self.attrs.fetchRemove(name)) |kv| self.gpa.free(kv.key);
        return;
    }
    const gop = try self.attrs.getOrPut(name);
    if (!gop.found_existing) {
        gop.key_ptr.* = self.gpa.dupe(u8, name) catch |err| {
            self.attrs.removeByPtr(gop.key_ptr);
            return err;
        };
    }
    gop.value_ptr.* = attrs;
}

/// Marks exactly `name` readonly, without following a reference.
pub fn markReadonlyRaw(self: *Shell, name: []const u8) !void {
    if (self.readonly.contains(name)) return;
    const owned = try self.gpa.dupe(u8, name);
    errdefer self.gpa.free(owned);
    try self.readonly.put(owned, {});
}

pub fn markReadonly(self: *Shell, name_in: []const u8) !void {
    const name = self.deref(name_in);
    if (self.readonly.contains(name)) return;
    const owned = try self.gpa.dupe(u8, name);
    errdefer self.gpa.free(owned);
    try self.readonly.put(owned, {});
}

pub fn isReadonly(self: *const Shell, name: []const u8) bool {
    return self.readonly.contains(self.deref(name));
}

/// `setVar` for a name the user asked for: refuses a `readonly` binding.
/// Builtins use this; the internal assignment paths do not, so restoring a
/// shadowed binding still works.
pub fn assignVar(self: *Shell, name: []const u8, val: value.Value) !void {
    if (self.isReadonly(name)) return error.ReadonlyVariable;
    return self.setVar(name, val);
}

/// `setEnv` counterpart of `assignVar`.
pub fn assignEnv(self: *Shell, name: []const u8, val: []const u8) !void {
    if (self.isReadonly(name)) return error.ReadonlyVariable;
    return self.setEnv(name, val);
}

/// Pushes a scope for `local`. The function executor calls this on entry to
/// a function body and `endScope` on the way out.
pub fn beginScope(self: *Shell) !void {
    try self.scopes.append(self.gpa, .{});
}

/// Restores every binding the innermost scope shadowed.
pub fn endScope(self: *Shell) void {
    if (self.scopes.items.len == 0) return;
    var scope = self.scopes.pop().?;
    while (scope.saved.pop()) |saved| {
        // The saved value is restored as it was, then its attributes.
        self.setAttrs(saved.name, .{}) catch {};
        if (saved.was_set) {
            self.setVar(saved.name, saved.previous) catch {};
        } else {
            self.dropVar(saved.name);
        }
        self.setAttrs(saved.name, saved.attrs) catch {};
        if (saved.env_previous) |text| {
            self.setEnv(saved.name, text) catch {};
            self.gpa.free(text);
        } else if (self.env.fetchRemove(saved.name)) |kv| {
            self.gpa.free(kv.key);
            self.gpa.free(kv.value);
        }
        self.gpa.free(saved.name);
        freeValue(self.gpa, saved.previous);
    }
    scope.saved.deinit(self.gpa);
}

/// `local name=value`: remembers the enclosing binding, then assigns.
pub fn setLocal(self: *Shell, name: []const u8, val: value.Value) !void {
    if (self.scopes.items.len != 0) try self.rememberLocal(name);
    try self.setVar(name, val);
}

pub fn rememberLocal(self: *Shell, name: []const u8) !void {
    const scope = &self.scopes.items[self.scopes.items.len - 1];
    for (scope.saved.items) |saved| {
        if (std.mem.eql(u8, saved.name, name)) return;
    }
    const owned = try self.gpa.dupe(u8, name);
    errdefer self.gpa.free(owned);
    const previous = self.vars.get(name);
    const copy = if (previous) |v| try cloneValue(self.gpa, v) else value.Value.none;
    errdefer if (previous != null) freeValue(self.gpa, copy);
    const env_copy: ?[]u8 = if (self.env.get(name)) |text| try self.gpa.dupe(u8, text) else null;
    errdefer if (env_copy) |text| self.gpa.free(text);
    try scope.saved.append(self.gpa, .{
        .name = owned,
        .was_set = previous != null,
        .previous = copy,
        .attrs = self.getAttrs(name),
        .env_previous = env_copy,
    });
    // A local starts without the attributes of the binding it shadows.
    try self.setAttrs(name, .{});
}

/// `set -- args`: replaces the positional parameters with copies the
/// shell owns, so they outlive the command line that set them.
pub fn setPositional(self: *Shell, args: []const []const u8) !void {
    const items = try self.gpa.alloc([]const u8, args.len);
    var copied: usize = 0;
    errdefer {
        for (items[0..copied]) |item| self.gpa.free(item);
        self.gpa.free(items);
    }
    for (args, 0..) |arg, index| {
        items[index] = try self.gpa.dupe(u8, arg);
        copied = index + 1;
    }
    self.freeOwnedPositional();
    self.positional_owned = items;
    self.positional = items;
}

/// Gives a function call or `source` its own positional parameters.
pub fn pushPositional(self: *Shell, args: []const []const u8) SavedPositional {
    const saved = SavedPositional{ .positional = self.positional, .owned = self.positional_owned };
    self.positional = args;
    self.positional_owned = null;
    return saved;
}

pub fn popPositional(self: *Shell, saved: SavedPositional) void {
    self.freeOwnedPositional();
    self.positional = saved.positional;
    self.positional_owned = saved.owned;
}

pub fn freeOwnedPositional(self: *Shell) void {
    const items = self.positional_owned orelse return;
    for (items) |item| self.gpa.free(item);
    self.gpa.free(items);
    self.positional_owned = null;
}

/// Variable names, for completion.
pub fn varNames(self: *const Shell, out: *std.ArrayList([]const u8)) !void {
    var it = self.vars.iterator();
    while (it.next()) |entry| try out.append(self.gpa, entry.key_ptr.*);
}

pub fn cloneValue(allocator: std.mem.Allocator, v: value.Value) std.mem.Allocator.Error!value.Value {
    return switch (v) {
        .string => |s| value.Value{ .string = try allocator.dupe(u8, s) },
        .list => |items| blk: {
            const out = try allocator.alloc(value.Value, items.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |item| freeValue(allocator, item);
                allocator.free(out);
            }
            while (done < items.len) : (done += 1) out[done] = try cloneValue(allocator, items[done]);
            break :blk value.Value{ .list = out };
        },
        .map => |entries| blk: {
            const out = try allocator.alloc(value.Entry, entries.len);
            var done: usize = 0;
            errdefer {
                for (out[0..done]) |entry| freeEntry(allocator, entry);
                allocator.free(out);
            }
            while (done < entries.len) : (done += 1) out[done] = try cloneEntry(allocator, entries[done]);
            break :blk value.Value{ .map = out };
        },
        else => v,
    };
}

pub fn cloneEntry(allocator: std.mem.Allocator, entry: value.Entry) std.mem.Allocator.Error!value.Entry {
    const key = try allocator.dupe(u8, entry.key);
    errdefer allocator.free(key);
    return .{ .key = key, .value = try cloneValue(allocator, entry.value) };
}

pub fn freeEntry(allocator: std.mem.Allocator, entry: value.Entry) void {
    allocator.free(entry.key);
    freeValue(allocator, entry.value);
}

pub fn freeValue(allocator: std.mem.Allocator, v: value.Value) void {
    switch (v) {
        .string => |s| if (s.len != 0) allocator.free(s),
        .list => |items| {
            if (items.len == 0) return;
            for (items) |item| freeValue(allocator, item);
            allocator.free(items);
        },
        .map => |entries| {
            if (entries.len == 0) return;
            for (entries) |entry| freeEntry(allocator, entry);
            allocator.free(entries);
        },
        else => {},
    }
}

test "settings return to their defaults when unset and read booleans strictly" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    // The string "false" is a false setting, not a truthy string.
    try sh.setVar("workspace_exec", .{ .string = "true" });
    try sh.setVar("node_bin", .{ .string = "false" });
    try sh.setVar("git_prompt", .{ .string = "off" });
    try sh.setVar("python_venv", .{ .string = "banana" });
    try sh.setVar("history_limit", .{ .int = 77 });
    sh.applyConfig();
    try std.testing.expect(sh.config.workspace_exec);
    try std.testing.expect(!sh.config.node_bin);
    try std.testing.expect(!sh.config.git_prompt);
    try std.testing.expect(!sh.config.python_venv);
    try std.testing.expectEqual(@as(usize, 77), sh.config.history_limit);
    // Unset, every one goes back to its default.
    _ = sh.unsetVar("workspace_exec");
    _ = sh.unsetVar("node_bin");
    _ = sh.unsetVar("git_prompt");
    _ = sh.unsetVar("history_limit");
    sh.applyConfig();
    try std.testing.expect(!sh.config.workspace_exec);
    try std.testing.expect(sh.config.node_bin);
    try std.testing.expect(sh.config.git_prompt);
    try std.testing.expectEqual(@as(usize, 5000), sh.config.history_limit);
    try std.testing.expectEqual(@as(usize, 5000), sh.hist.limit);
    // A real boolean works too.
    try sh.setVar("workspace_exec", .{ .boolean = false });
    sh.applyConfig();
    try std.testing.expect(!sh.config.workspace_exec);
}

test "variables are deep-copied and freed" {
    const a = std.testing.allocator;
    var vars = std.StringHashMap(value.Value).init(a);
    defer {
        var it = vars.iterator();
        while (it.next()) |e| {
            a.free(e.key_ptr.*);
            freeValue(a, e.value_ptr.*);
        }
        vars.deinit();
    }

    const source = try a.dupe(u8, "hello");
    const owned = try cloneValue(a, value.Value{ .string = source });
    try vars.put(try a.dupe(u8, "greeting"), owned);
    a.free(source);

    try std.testing.expectEqualStrings("hello", vars.get("greeting").?.string);
}

test "local scopes restore shadowed bindings" {
    const a = std.testing.allocator;
    var sh = try Shell.initBare(a);
    defer sh.deinit();

    try sh.setVar("x", .{ .string = "outer" });
    try sh.beginScope();
    try sh.setLocal("x", .{ .string = "inner" });
    try sh.setLocal("y", .{ .string = "fresh" });
    try std.testing.expectEqualStrings("inner", sh.getVar("x").?.string);
    try std.testing.expectEqualStrings("fresh", sh.getVar("y").?.string);
    sh.endScope();

    try std.testing.expectEqualStrings("outer", sh.getVar("x").?.string);
    try std.testing.expect(sh.getVar("y") == null);
}

test "readonly names reject writes and removal" {
    const a = std.testing.allocator;
    var sh = try Shell.initBare(a);
    defer sh.deinit();

    try sh.setVar("locked", .{ .string = "kept" });
    try sh.markReadonly("locked");
    try std.testing.expectError(error.ReadonlyVariable, sh.assignVar("locked", .{ .string = "no" }));
    try std.testing.expectError(error.ReadonlyVariable, sh.assignEnv("locked", "no"));
    try std.testing.expect(!sh.unsetVar("locked"));
    try std.testing.expectEqualStrings("kept", sh.getVar("locked").?.string);
}

test "set -- positional parameters are owned and restored around calls" {
    const a = std.testing.allocator;
    var sh = try Shell.initBare(a);
    defer sh.deinit();

    try sh.setPositional(&.{ "a", "b" });
    const saved = sh.pushPositional(&.{"call"});
    try sh.setPositional(&.{"inner"});
    try std.testing.expectEqualStrings("inner", sh.positional[0]);
    sh.popPositional(saved);
    try std.testing.expectEqual(@as(usize, 2), sh.positional.len);
    try std.testing.expectEqualStrings("b", sh.positional[1]);
    try sh.setPositional(&.{});
    try std.testing.expectEqual(@as(usize, 0), sh.positional.len);
}

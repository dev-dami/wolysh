//! What `declare -g` writes to: the binding under every `local` and every
//! `NAME=value command` that shadows it.

const std = @import("std");
const shellmod = @import("../shell.zig");
const value = @import("../../base/value.zig");

const Shell = shellmod.Shell;

/// The shadowed bindings of one command with prefix assignments, linked to
/// those of the commands it runs inside.
pub const Prefix = struct {
    /// Owns the shadowed values; it lives as long as the command.
    arena: std.mem.Allocator,
    saved: []Entry,
    outer: ?*Prefix,
    /// How many `local` scopes were open when the command started.
    scopes: usize,

    pub const Entry = struct {
        name: []const u8,
        /// The environment value the assignment shadowed, or null when there
        /// was none.
        value: ?[]const u8,
        assigned: []const u8,
        /// A shell variable of the same name, shadowed for the command so
        /// builtins such as `IFS=: read` see the assignment.
        variable: ?value.Value,
    };
};

const Slot = union(enum) {
    local: *Shell.SavedVar,
    prefix: struct { arena: std.mem.Allocator, entry: *Prefix.Entry },
};

const Binding = struct {
    value: ?value.Value,
    env: ?[]const u8,
    /// Null where the shadow shares the attributes of what it hides.
    attrs: ?Shell.Attrs,
};

/// The outermost shadow of `name`, which holds its global binding.
fn outermost(sh: *Shell, name: []const u8) ?Slot {
    var found: ?Slot = null;
    var depth: usize = sh.scopes.items.len;
    for (sh.scopes.items, 0..) |scope, index| {
        for (scope.saved.items) |*saved| if (std.mem.eql(u8, saved.name, name)) {
            found = .{ .local = saved };
            depth = index;
            break;
        };
        if (found != null) break;
    }
    var next = sh.prefixes;
    while (next) |prefix| : (next = prefix.outer) {
        // Opened inside the scope that already holds the global.
        if (prefix.scopes > depth) continue;
        // `x=1 x=2 f`: the first saved what was there before the command.
        for (prefix.saved) |*entry| if (std.mem.eql(u8, entry.name, name)) {
            found = .{ .prefix = .{ .arena = prefix.arena, .entry = entry } };
            break;
        };
    }
    return found;
}

fn current(sh: *Shell, arena: std.mem.Allocator, name: []const u8) !Binding {
    const copy: ?value.Value = if (sh.vars.get(name)) |v| try shellmod.cloneValue(arena, v) else null;
    errdefer if (copy) |v| shellmod.freeValue(arena, v);
    return .{
        .value = copy,
        .env = if (sh.getEnv(name)) |text| try arena.dupe(u8, text) else null,
        .attrs = sh.getAttrs(name),
    };
}

fn install(sh: *Shell, name: []const u8, binding: Binding) !void {
    // The value goes in as it was, then its attributes.
    const attrs = binding.attrs orelse sh.getAttrs(name);
    try sh.setAttrs(name, .{});
    if (binding.value) |v| try sh.setVar(name, v) else sh.dropVar(name);
    if (binding.env) |text| try sh.setEnv(name, text) else _ = sh.unsetEnv(name);
    try sh.setAttrs(name, attrs);
}

fn read(slot: Slot) Binding {
    return switch (slot) {
        .local => |saved| .{
            .value = if (saved.was_set) saved.previous else null,
            .env = saved.env_previous,
            .attrs = saved.attrs,
        },
        .prefix => |at| .{ .value = at.entry.variable, .env = at.entry.value, .attrs = null },
    };
}

fn write(sh: *Shell, slot: Slot, name: []const u8) !void {
    switch (slot) {
        .local => |saved| {
            const now = try current(sh, sh.gpa, name);
            shellmod.freeValue(sh.gpa, saved.previous);
            if (saved.env_previous) |text| sh.gpa.free(text);
            saved.was_set = now.value != null;
            saved.previous = now.value orelse .none;
            saved.env_previous = if (now.env) |text| @constCast(text) else null;
            saved.attrs = now.attrs.?;
        },
        .prefix => |at| {
            const now = try current(sh, at.arena, name);
            at.entry.variable = now.value;
            at.entry.value = now.env;
        },
    }
}

/// The global binding of a shadowed name, put in place of the visible one
/// until `leave`.
pub const Global = struct {
    slot: Slot,
    visible: Binding,

    /// Null when nothing shadows `name`: it already is the global.
    pub fn enter(sh: *Shell, arena: std.mem.Allocator, name: []const u8) !?Global {
        const slot = outermost(sh, name) orelse return null;
        var visible = try current(sh, arena, name);
        if (slot == .prefix) visible.attrs = null;
        try install(sh, name, read(slot));
        return .{ .slot = slot, .visible = visible };
    }

    /// Keeps what was done to the global and shows the shadow again.
    pub fn leave(self: Global, sh: *Shell, name: []const u8) !void {
        const kept = write(sh, self.slot, name);
        try install(sh, name, self.visible);
        return kept;
    }
};

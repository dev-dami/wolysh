//! Command-prefix assignments: `NAME=value cmd` applies the assignments to that
//! command's environment only, and `NAME=value` alone keeps them in the shell.

const std = @import("std");
const ast = @import("../lang/ast.zig");
const expand_mod = @import("../shell/expand.zig");
const shellmod = @import("../shell/shell.zig");
const arrays = @import("../shell/arrays.zig");
const value_mod = @import("../base/value.zig");
const strict = @import("../shell/strict.zig");

const Shell = shellmod.Shell;
const Prefix = @import("../shell/shell/shadow.zig").Prefix;

pub const Error = expand_mod.Error || std.Io.Writer.Error || error{ ExecutionFailed, ReadonlyVariable };

pub const State = struct {
    sh: *Shell,
    saved: []const Prefix.Entry,
    /// What `declare -g` finds the assignments by, while they are in place.
    prefix: ?*Prefix = null,

    pub fn apply(self: State) !void {
        for (self.saved) |entry| {
            try self.sh.setEnv(entry.name, entry.assigned);
            if (entry.variable != null) try self.sh.setVar(entry.name, .{ .string = entry.assigned });
        }
    }

    /// The shell variable `name` held before the prefix assignments, when one
    /// shadowed it.
    pub fn shadowed(self: State, name: []const u8) ?value_mod.Value {
        for (self.saved) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.variable;
        }
        return null;
    }

    /// Puts the shadowed environment back. Call after the command has been
    /// launched, so children still inherit the temporary values.
    pub fn restore(self: State) void {
        if (self.prefix) |prefix| self.sh.prefixes = prefix.outer;
        if (self.saved.len != 0) self.restoreEach();
    }

    /// A variable the call created is dropped with the assignment, as the
    /// call's own scope is in Bash: `x=1 f` leaves nothing of an `x=2` in `f`.
    noinline fn restoreEach(self: State) void {
        var index = self.saved.len;
        while (index > 0) {
            index -= 1;
            const entry = self.saved[index];
            if (entry.value) |value| {
                self.sh.setEnv(entry.name, value) catch {};
            } else {
                _ = self.sh.unsetEnv(entry.name);
            }
            if (entry.variable) |previous| {
                self.sh.setVar(entry.name, previous) catch {};
            } else {
                self.sh.dropVar(self.sh.deref(entry.name));
            }
        }
    }
};

/// Applies `cmd`'s prefix assignments to the shell environment. The caller
/// restores them once the command has started.
pub fn enter(sh: *Shell, arena: std.mem.Allocator, assigns: []const ast.PrefixAssign) Error!State {
    if (assigns.len == 0) return .{ .sh = sh, .saved = &.{} };
    return enterEach(sh, arena, assigns);
}

/// Not inlined: a command without assignments must not carry this frame.
noinline fn enterEach(sh: *Shell, arena: std.mem.Allocator, assigns: []const ast.PrefixAssign) Error!State {
    var saved: std.ArrayList(Prefix.Entry) = .empty;
    // A failure part-way through must not leave half the assignments applied.
    errdefer (State{ .sh = sh, .saved = saved.items }).restoreEach();
    for (assigns) |assignment| {
        if (sh.isReadonly(assignment.name)) {
            expand_mod.printError(sh, "wsh: {s}: readonly variable\n", .{assignment.name});
            return error.ExecutionFailed;
        }
        if (assignment.compound or assignment.index != null) {
            expand_mod.printError(sh, "wsh: {s}: an array assignment cannot prefix a command\n", .{assignment.name});
            return error.BadSubstitution;
        }
        const previous = if (sh.getEnv(assignment.name)) |old| try arena.dupe(u8, old) else null;
        var assigned = try expand_mod.expandAssignment(sh, arena, assignment.value);
        const variable = if (sh.getVar(assignment.name)) |v| try shellmod.cloneValue(arena, v) else null;
        if (assignment.append) {
            const base = previous orelse if (variable) |v| try v.renderAlloc(arena) else "";
            assigned = try std.mem.concat(arena, u8, &.{ base, assigned });
        }
        strict.traceAssignment(sh, assignment.name, assigned);
        try saved.append(arena, .{ .name = assignment.name, .value = previous, .assigned = assigned, .variable = variable });
        try sh.setEnv(assignment.name, assigned);
        if (variable != null) try sh.setVar(assignment.name, .{ .string = assigned });
    }
    const prefix = try arena.create(Prefix);
    prefix.* = .{ .arena = arena, .saved = saved.items, .outer = sh.prefixes, .scopes = sh.scopes.items.len };
    sh.prefixes = prefix;
    return .{ .sh = sh, .saved = saved.items, .prefix = prefix };
}

/// `NAME=value` with no command word: the assignment outlives the line. It
/// sets the shell variable, and reaches the environment only when NAME is
/// already exported or `set -a` is on.
pub fn persist(sh: *Shell, arena: std.mem.Allocator, assigns: []const ast.PrefixAssign) Error!void {
    for (assigns) |assignment| {
        // Like Bash, a script that assigns to a readonly variable stops.
        if (sh.isReadonly(assignment.name)) {
            // A nameref's target is what is readonly; name it, as Bash does.
            expand_mod.printError(sh, "wsh: {s}: readonly variable\n", .{sh.deref(assignment.name)});
            if (!sh.interactive) {
                sh.should_exit = true;
                sh.exit_code = 1;
            }
            return error.ExecutionFailed;
        }
        if (try arrays.persist(sh, arena, assignment)) continue;
        const text = try expand_mod.expandAssignment(sh, arena, assignment.value);
        strict.traceAssignment(sh, assignment.name, text);
        const exported = sh.options.allexport or sh.getEnv(assignment.name) != null;
        try sh.assignVar(assignment.name, .{ .string = text });
        if (exported) try sh.assignEnv(assignment.name, text);
    }
}

test "temporary assignments shadow the environment and are restored" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try sh.setEnv("KEEP", "old");
    var assigns = [_]ast.PrefixAssign{
        .{ .name = "KEEP", .value = "new" },
        .{ .name = "FRESH", .value = "1" },
    };
    const scope = try enter(&sh, arena, &assigns);
    try std.testing.expectEqualStrings("new", sh.getEnv("KEEP").?);
    try std.testing.expectEqualStrings("1", sh.getEnv("FRESH").?);
    scope.restore();
    try std.testing.expectEqualStrings("old", sh.getEnv("KEEP").?);
    try std.testing.expect(sh.getEnv("FRESH") == null);
}

test "persistent assignments become a shell variable" {
    var sh = try Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    var state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();

    try persist(&sh, arena, &.{.{ .name = "ONLY", .value = "yes" }});
    try std.testing.expectEqualStrings("yes", sh.getVar("ONLY").?.string);
    try std.testing.expect(sh.getEnv("ONLY") == null);

    // An exported name keeps its environment entry in step.
    try sh.setEnv("SHARED", "old");
    try persist(&sh, arena, &.{.{ .name = "SHARED", .value = "new" }});
    try std.testing.expectEqualStrings("new", sh.getEnv("SHARED").?);

    sh.options.allexport = true;
    try persist(&sh, arena, &.{.{ .name = "AUTO", .value = "1" }});
    try std.testing.expectEqualStrings("1", sh.getEnv("AUTO").?);
}

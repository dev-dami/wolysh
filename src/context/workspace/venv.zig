//! Switches the Python virtualenv when the shell enters a project.

const std = @import("std");
const universal = @import("../../shell/universal.zig");
const shellmod = @import("../../shell/shell.zig");
const project_mod = @import("project.zig");
const fixtures = @import("fixture.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const current = project_mod.current;
const reset = project_mod.reset;
const scratch = fixtures.scratch;
const fixture = fixtures.fixture;
const removeTree = fixtures.removeTree;
const shellAt = fixtures.shellAt;

// --- virtualenvs ------------------------------------------------------------

/// Puts the current project's virtualenv first on PATH and sets
/// `VIRTUAL_ENV`, or puts back what was there before, as `node_switch` does
/// for `.nvmrc`. Interactive shells only: scripts resolve commands as Bash
/// does, and Bash does none of this.
pub fn switchVenv(sh: *Shell) void {
    // `let python_venv = true` typed at the prompt takes effect in place, as
    // the other configuration variables do.
    if (sh.config.python_venv != switch_enabled) {
        switch_enabled = sh.config.python_venv;
        checked_cwd.clearRetainingCapacity();
    }
    if (!sh.interactive) return;
    if (!sh.config.python_venv) {
        // Turning the setting off inside a project takes its activation back.
        if (active_bin.items.len > 0) {
            var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
            defer arena_state.deinit();
            announce(sh, arena_state.allocator(), null) catch {};
        }
        return;
    }
    if (std.mem.eql(u8, checked_cwd.items, sh.cwd)) return;
    checked_cwd.clearRetainingCapacity();
    checked_cwd.appendSlice(sh.gpa, sh.cwd) catch return;

    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const project = current(sh) catch return;
    const venv = project.venv orelse {
        announce(sh, arena, null) catch {};
        return;
    };
    announce(sh, arena, venv) catch {};
}

/// The directory this module last compared against `cwd`.
var checked_cwd: std.ArrayList(u8) = .empty;
/// Whether `python_venv` was on the last time; a change re-checks at once.
var switch_enabled: bool = false;
/// The PATH entry this module prepended, empty when it added none: an entry
/// that was already on PATH when the venv was entered is the user's own, and
/// is neither duplicated nor taken off again.
var added_entry: std.ArrayList(u8) = .empty;
/// The `bin` directory of the venv this module has activated, empty when
/// none is active. Tracked apart from `added_entry` because an inherited
/// entry activates without adding anything.
var active_bin: std.ArrayList(u8) = .empty;
/// The `VIRTUAL_ENV` in force before the first switch, and whether there was
/// one, so leaving the project puts the user's own virtualenv back.
var saved_virtual_env: std.ArrayList(u8) = .empty;
var saved_any: bool = false;

fn announce(sh: *Shell, arena: Allocator, venv: ?[]const u8) !void {
    const bin = if (venv) |dir| try std.fmt.allocPrint(arena, "{s}/bin", .{dir}) else "";
    if (venv == null and active_bin.items.len == 0) return;
    if (venv != null and std.mem.eql(u8, active_bin.items, bin)) return;

    // Undo the previous activation first, so each starts from the user's own
    // PATH and VIRTUAL_ENV.
    if (active_bin.items.len > 0) {
        try removeAddedEntry(sh, arena);
        if (venv == null) {
            if (saved_any) try sh.setEnv("VIRTUAL_ENV", saved_virtual_env.items) else _ = sh.unsetEnv("VIRTUAL_ENV");
            active_bin.clearRetainingCapacity();
            return;
        }
    } else {
        saved_virtual_env.clearRetainingCapacity();
        const inherited = sh.getEnv("VIRTUAL_ENV") orelse "";
        try saved_virtual_env.appendSlice(sh.gpa, inherited);
        saved_any = inherited.len > 0;
    }
    try prependEntry(sh, arena, bin);
    active_bin.clearRetainingCapacity();
    try active_bin.appendSlice(sh.gpa, bin);
    try sh.setEnv("VIRTUAL_ENV", venv.?);
}

fn pathHas(path: []const u8, entry: []const u8) bool {
    var it = std.mem.splitScalar(u8, path, ':');
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, entry)) return true;
    }
    return false;
}

/// Puts `entry` first on PATH unless it is already there, and remembers it
/// only when this call added it.
fn prependEntry(sh: *Shell, arena: Allocator, entry: []const u8) !void {
    added_entry.clearRetainingCapacity();
    const old = sh.getEnv("PATH") orelse "";
    if (pathHas(old, entry)) return;
    try added_entry.appendSlice(sh.gpa, entry);
    const new_path = if (old.len == 0) entry else try std.fmt.allocPrint(arena, "{s}:{s}", .{ entry, old });
    try sh.setEnv("PATH", new_path);
}

/// The PATH entry a virtualenv activation added for now, or "" for none.
pub fn temporaryPathEntry() []const u8 {
    return added_entry.items;
}

/// `path add` took the temporary entry over: leaving the project keeps it.
pub fn keepTemporaryPathEntry() void {
    added_entry.clearRetainingCapacity();
}

/// Takes the one PATH entry this module prepended back off, if any: its
/// first occurrence, which is where it was put.
fn removeAddedEntry(sh: *Shell, arena: Allocator) !void {
    defer added_entry.clearRetainingCapacity();
    if (added_entry.items.len == 0) return;
    // Another terminal ran `path add` on it meanwhile: it is the user's now.
    if (universal.isUserPath(arena, added_entry.items)) return;
    const old = sh.getEnv("PATH") orelse "";
    var parts: std.ArrayList([]const u8) = .empty;
    var removed = false;
    var it = std.mem.splitScalar(u8, old, ':');
    while (it.next()) |part| {
        if (!removed and std.mem.eql(u8, part, added_entry.items)) {
            removed = true;
            continue;
        }
        try parts.append(arena, part);
    }
    if (!removed) return;
    try sh.setEnv("PATH", try std.mem.join(arena, ":", parts.items));
}

test "entering a virtualenv project puts its bin first on PATH" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "venv");
    try fixture(arena, root, ".venv/bin/activate", "# a virtualenv\n");
    var sh = try shellAt(root);
    defer sh.deinit();
    defer reset();
    defer {
        checked_cwd.deinit(sh.gpa);
        checked_cwd = .empty;
        added_entry.deinit(sh.gpa);
        added_entry = .empty;
        active_bin.deinit(sh.gpa);
        active_bin = .empty;
        saved_virtual_env.deinit(sh.gpa);
        saved_virtual_env = .empty;
        saved_any = false;
        switch_enabled = false;
    }
    sh.interactive = true;
    sh.config.python_venv = true;
    try sh.setEnv("PATH", "/usr/bin:/bin");

    const bin = try std.fmt.allocPrint(arena, "{s}/.venv/bin:/usr/bin:/bin", .{root});
    const venv = try std.fmt.allocPrint(arena, "{s}/.venv", .{root});
    switchVenv(&sh);
    try testing.expectEqualStrings(bin, sh.getEnv("PATH").?);
    try testing.expectEqualStrings(venv, sh.getEnv("VIRTUAL_ENV").?);

    // Leaving the project takes both back off again.
    const outside = try scratch(arena, "outside");
    testing.allocator.free(sh.cwd);
    sh.cwd = try testing.allocator.dupe(u8, outside);
    switchVenv(&sh);
    try testing.expectEqualStrings("/usr/bin:/bin", sh.getEnv("PATH").?);
    try testing.expect(sh.getEnv("VIRTUAL_ENV") == null);

    removeTree(arena, root);
    removeTree(arena, outside);
}

test "the virtualenv switch is off unless the project asks for it" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "novenv");
    try fixture(arena, root, "venv/bin/activate", "# a virtualenv\n");
    var sh = try shellAt(root);
    defer sh.deinit();
    defer reset();
    sh.interactive = true;
    try sh.setEnv("PATH", "/usr/bin:/bin");

    switchVenv(&sh);
    try testing.expectEqualStrings("/usr/bin:/bin", sh.getEnv("PATH").?);
    try testing.expect(sh.getEnv("VIRTUAL_ENV") == null);

    removeTree(arena, root);
}

fn clearVenvState(sh: *Shell) void {
    checked_cwd.deinit(sh.gpa);
    checked_cwd = .empty;
    added_entry.deinit(sh.gpa);
    added_entry = .empty;
    active_bin.deinit(sh.gpa);
    active_bin = .empty;
    saved_virtual_env.deinit(sh.gpa);
    saved_virtual_env = .empty;
    saved_any = false;
    switch_enabled = false;
}

test "an inherited virtualenv entry is neither duplicated nor removed" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "venvinherit");
    try fixture(arena, root, ".venv/bin/activate", "# a virtualenv\n");
    var sh = try shellAt(root);
    defer sh.deinit();
    defer reset();
    defer clearVenvState(&sh);
    sh.interactive = true;
    sh.config.python_venv = true;
    // The user activated this venv before starting wsh.
    const inherited = try std.fmt.allocPrint(arena, "{s}/.venv/bin:/usr/bin:/bin", .{root});
    try sh.setEnv("PATH", inherited);
    try sh.setEnv("VIRTUAL_ENV", "/somewhere/else");

    const venv = try std.fmt.allocPrint(arena, "{s}/.venv", .{root});
    switchVenv(&sh);
    try testing.expectEqualStrings(inherited, sh.getEnv("PATH").?);
    try testing.expectEqualStrings(venv, sh.getEnv("VIRTUAL_ENV").?);

    // Leaving puts the user's own VIRTUAL_ENV back and keeps their PATH entry.
    const outside = try scratch(arena, "venvinherit-out");
    testing.allocator.free(sh.cwd);
    sh.cwd = try testing.allocator.dupe(u8, outside);
    switchVenv(&sh);
    try testing.expectEqualStrings(inherited, sh.getEnv("PATH").?);
    try testing.expectEqualStrings("/somewhere/else", sh.getEnv("VIRTUAL_ENV").?);

    removeTree(arena, root);
    removeTree(arena, outside);
}

test "turning python_venv off inside the project undoes the activation" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "venvoff");
    try fixture(arena, root, ".venv/bin/activate", "# a virtualenv\n");
    var sh = try shellAt(root);
    defer sh.deinit();
    defer reset();
    defer clearVenvState(&sh);
    sh.interactive = true;
    sh.config.python_venv = true;
    try sh.setEnv("PATH", "/usr/bin:/bin");

    switchVenv(&sh);
    try testing.expect(sh.getEnv("VIRTUAL_ENV") != null);

    sh.config.python_venv = false;
    switchVenv(&sh);
    try testing.expectEqualStrings("/usr/bin:/bin", sh.getEnv("PATH").?);
    try testing.expect(sh.getEnv("VIRTUAL_ENV") == null);

    removeTree(arena, root);
}

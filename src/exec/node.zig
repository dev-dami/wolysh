//! Native support for Node projects in the interactive shell, which fish
//! and zsh leave to plugins:
//!
//! - A command PATH does not have runs from the nearest
//!   `node_modules/.bin`, as `npx` would find it (`vite`, `eslint`, `tsc`).
//!   PATH always wins, so a project cannot replace `ls` or `git`.
//! - Entering a directory with `.nvmrc` or `.node-version` puts the bin
//!   directory of that Node version, as nvm or fnm installed it, first on
//!   PATH; leaving the project takes it off again. No nvm code runs.
//!
//! Scripts see neither: they resolve commands as Bash does.

const std = @import("std");
const fs = @import("../base/fs.zig");
const sys = @import("../base/sys.zig");
const proc = @import("../base/proc.zig");
const compareVersions = @import("../base/version.zig").compareVersions;
const shellmod = @import("../shell/shell.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;

/// The nearest `node_modules/.bin` at or above `cwd` that exists.
pub fn binDir(arena: Allocator, cwd: []const u8) Allocator.Error!?[]const u8 {
    var dir = cwd;
    while (true) {
        const candidate = try std.fmt.allocPrint(arena, "{s}/node_modules/.bin", .{if (std.mem.eql(u8, dir, "/")) "" else dir});
        if (fs.isDir(try arena.dupeZ(u8, candidate))) return candidate;
        dir = parent(dir) orelse return null;
    }
}

fn parent(dir: []const u8) ?[]const u8 {
    if (dir.len <= 1) return null;
    const slash = std.mem.lastIndexOfScalar(u8, dir, '/') orelse return null;
    return if (slash == 0) "/" else dir[0..slash];
}

/// Whether local commands are looked up for `sh`.
pub fn enabled(sh: *const Shell) bool {
    return sh.interactive and sh.config.node_bin;
}

/// The project-local executable `name`, when local commands are on and
/// `name` is a plain command name.
pub fn localCommand(sh: *Shell, arena: Allocator, name: []const u8) Allocator.Error!?[]const u8 {
    if (!enabled(sh) or name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return null;
    const dir = try binDir(arena, sh.cwd) orelse return null;
    const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name });
    return if (fs.isExecutable(try arena.dupeZ(u8, path))) path else null;
}

/// `name` on PATH, else in the project's `node_modules/.bin`.
pub fn resolve(sh: *Shell, arena: Allocator, name: []const u8) !?[]const u8 {
    if (try proc.resolve(arena, name, sh.pathEnv())) |path| return path;
    return localCommand(sh, arena, name);
}

// --- Node version files -------------------------------------------------------------------

/// The directory the version switch last looked at, the PATH entry it
/// added, and the version file it last warned about.
var checked_cwd: std.ArrayList(u8) = .empty;
var added_entry: std.ArrayList(u8) = .empty;
var warned_about: std.ArrayList(u8) = .empty;

pub const VersionFile = struct { path: []const u8, spec: []const u8 };

/// The nearest `.nvmrc` or `.node-version` at or above `cwd`, and the
/// version it asks for (its first line that is not a comment).
pub fn versionFile(arena: Allocator, cwd: []const u8) Allocator.Error!?VersionFile {
    var dir = cwd;
    while (true) {
        for ([_][]const u8{ ".nvmrc", ".node-version" }) |name| {
            const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ if (std.mem.eql(u8, dir, "/")) "" else dir, name });
            const text = (fs.readRegularAlloc(arena, try arena.dupeZ(u8, path), 4096) catch null) orelse continue;
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |line| {
                const spec = std.mem.trim(u8, line, " \t\r");
                if (spec.len == 0 or spec[0] == '#') continue;
                return .{ .path = path, .spec = spec };
            }
        }
        dir = parent(dir) orelse return null;
    }
}

const Install = struct { version: []const u8, bin: []const u8 };

/// The Node versions nvm and fnm installed, with their bin directories.
fn installs(sh: *Shell, arena: Allocator) Allocator.Error![]const Install {
    var out: std.ArrayList(Install) = .empty;
    const home = sh.getEnv("HOME") orelse "";
    const nvm_dir = sh.getEnv("NVM_DIR") orelse try std.fmt.allocPrint(arena, "{s}/.nvm", .{home});
    const fnm_dirs = [_][]const u8{
        sh.getEnv("FNM_DIR") orelse "",
        try std.fmt.allocPrint(arena, "{s}/.local/share/fnm", .{home}),
        try std.fmt.allocPrint(arena, "{s}/.fnm", .{home}),
    };
    try collect(arena, try std.fmt.allocPrint(arena, "{s}/versions/node", .{nvm_dir}), "bin", &out);
    for (fnm_dirs) |dir| {
        if (dir.len == 0) continue;
        try collect(arena, try std.fmt.allocPrint(arena, "{s}/node-versions", .{dir}), "installation/bin", &out);
    }
    return out.items;
}

fn collect(arena: Allocator, root: []const u8, bin: []const u8, out: *std.ArrayList(Install)) Allocator.Error!void {
    var dir = fs.openDir(try arena.dupeZ(u8, root)) orelse return;
    defer dir.close();
    while (dir.next()) |entry| {
        if (entry.name.len < 2 or entry.name[0] != 'v' or !std.ascii.isDigit(entry.name[1])) continue;
        const path = try std.fmt.allocPrint(arena, "{s}/{s}/{s}", .{ root, entry.name, bin });
        if (!fs.isDir(try arena.dupeZ(u8, path))) continue;
        try out.append(arena, .{ .version = try arena.dupe(u8, entry.name[1..]), .bin = path });
    }
}

/// The newest install that `spec` names: `20`, `v20.11`, `20.11.0`,
/// `node` / `latest` / `stable` for the newest, or an nvm alias such as
/// `lts/iron` or `lts/*`, read from nvm's alias files.
pub fn pick(sh: *Shell, arena: Allocator, available: []const Install, spec_in: []const u8) Allocator.Error!?Install {
    var spec = spec_in;
    var hops: usize = 0;
    while (hops < 4 and !isVersion(spec) and !isNewest(spec)) : (hops += 1) {
        // nvm keeps an alias as a file holding what it stands for.
        const home = sh.getEnv("HOME") orelse "";
        const nvm_dir = sh.getEnv("NVM_DIR") orelse try std.fmt.allocPrint(arena, "{s}/.nvm", .{home});
        const path = try std.fmt.allocPrint(arena, "{s}/alias/{s}", .{ nvm_dir, spec });
        const text = (fs.readRegularAlloc(arena, try arena.dupeZ(u8, path), 256) catch null) orelse return null;
        spec = std.mem.trim(u8, text, " \t\r\n");
    }
    const wanted = std.mem.trimStart(u8, spec, "v");
    var best: ?Install = null;
    for (available) |install| {
        const fits = isNewest(spec) or std.mem.eql(u8, install.version, wanted) or
            (std.mem.startsWith(u8, install.version, wanted) and install.version.len > wanted.len and install.version[wanted.len] == '.');
        if (!fits) continue;
        if (best == null or compareVersions(install.version, best.?.version) == .gt) best = install;
    }
    return best;
}

fn isVersion(spec: []const u8) bool {
    const text = std.mem.trimStart(u8, spec, "v");
    return text.len > 0 and std.mem.indexOfNone(u8, text, "0123456789.") == null;
}

fn isNewest(spec: []const u8) bool {
    for ([_][]const u8{ "node", "latest", "stable", "current" }) |name| {
        if (std.mem.eql(u8, spec, name)) return true;
    }
    return false;
}

/// Called before each prompt: when the directory changed, puts the Node
/// version its version file asks for first on PATH, or takes the one an
/// earlier directory put there off again.
pub fn switchVersion(sh: *Shell) void {
    if (!sh.interactive or !sh.config.node_switch) return;
    if (std.mem.eql(u8, checked_cwd.items, sh.cwd)) return;
    const gpa = sh.gpa;
    checked_cwd.clearRetainingCapacity();
    checked_cwd.appendSlice(gpa, sh.cwd) catch return;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const file = (versionFile(arena, sh.cwd) catch return) orelse {
        _ = setEntry(sh, arena, null) catch false;
        return;
    };
    const install = (pick(sh, arena, installs(sh, arena) catch return, file.spec) catch return) orelse {
        // Said once per file, so every prompt in the project stays quiet.
        if (!std.mem.eql(u8, warned_about.items, file.path)) {
            warned_about.clearRetainingCapacity();
            warned_about.appendSlice(gpa, file.path) catch {};
            const line = std.fmt.allocPrint(arena, "wsh: node {s} ({s}) is not installed; `nvm install` or `fnm install` adds it\n", .{ file.spec, std.fs.path.basename(file.path) }) catch return;
            sys.writeStr(sh.default_err, line);
        }
        return;
    };
    const changed = setEntry(sh, arena, install.bin) catch return;
    if (changed) {
        const line = std.fmt.allocPrint(arena, "wsh: node v{s} ({s})\n", .{ install.version, std.fs.path.basename(file.path) }) catch return;
        sys.writeStr(sh.default_err, line);
    }
}

/// Makes `entry` the PATH entry this module added, first on PATH, in place
/// of the one it added before (none for null). Returns whether PATH changed.
fn setEntry(sh: *Shell, arena: Allocator, entry: ?[]const u8) !bool {
    const old = sh.getEnv("PATH") orelse "";
    if (entry) |dir| {
        if (std.mem.startsWith(u8, old, dir) and (old.len == dir.len or old[dir.len] == ':') and std.mem.eql(u8, added_entry.items, dir)) return false;
    } else if (added_entry.items.len == 0) return false;

    var parts: std.ArrayList([]const u8) = .empty;
    if (entry) |dir| try parts.append(arena, dir);
    var it = std.mem.splitScalar(u8, old, ':');
    while (it.next()) |part| {
        if (added_entry.items.len > 0 and std.mem.eql(u8, part, added_entry.items)) continue;
        if (entry != null and std.mem.eql(u8, part, entry.?)) continue;
        try parts.append(arena, part);
    }
    const new_path = try std.mem.join(arena, ":", parts.items);
    added_entry.clearRetainingCapacity();
    if (entry) |dir| try added_entry.appendSlice(sh.gpa, dir);
    if (std.mem.eql(u8, new_path, old)) return false;
    try sh.setEnv("PATH", new_path);
    return true;
}

/// Forgets what the version switch remembered (for tests and `exec`).
pub fn reset(gpa: Allocator) void {
    checked_cwd.deinit(gpa);
    added_entry.deinit(gpa);
    warned_about.deinit(gpa);
    checked_cwd = .empty;
    added_entry = .empty;
    warned_about = .empty;
}

const testing = std.testing;

test "the nearest node_modules/.bin and version file are found from below" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expect((try binDir(arena, "/")) == null);
    try testing.expect(parent("/a/b").?.len == 2);
    try testing.expectEqualStrings("/", parent("/a").?);
    try testing.expect(parent("/") == null);
}

test "a version spec picks the newest matching install" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.setEnv("NVM_DIR", "/nonexistent-nvm");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const available = [_]Install{
        .{ .version = "18.19.0", .bin = "/n/18/bin" },
        .{ .version = "20.9.0", .bin = "/n/20.9/bin" },
        .{ .version = "20.11.1", .bin = "/n/20.11/bin" },
        .{ .version = "200.0.0", .bin = "/n/200/bin" },
    };
    try testing.expectEqualStrings("20.11.1", (try pick(&sh, arena, &available, "20")).?.version);
    try testing.expectEqualStrings("20.9.0", (try pick(&sh, arena, &available, "v20.9")).?.version);
    try testing.expectEqualStrings("18.19.0", (try pick(&sh, arena, &available, "18.19.0")).?.version);
    try testing.expectEqualStrings("200.0.0", (try pick(&sh, arena, &available, "node")).?.version);
    try testing.expect((try pick(&sh, arena, &available, "16")) == null);
    // An alias nvm has no file for names nothing.
    try testing.expect((try pick(&sh, arena, &available, "lts/iron")) == null);
}

test "the version switch replaces its own PATH entry only" {
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    defer reset(testing.allocator);
    try sh.setEnv("PATH", "/usr/bin:/bin");
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expect(try setEntry(&sh, arena, "/n/20/bin"));
    try testing.expectEqualStrings("/n/20/bin:/usr/bin:/bin", sh.getEnv("PATH").?);
    try testing.expect(!try setEntry(&sh, arena, "/n/20/bin"));
    try testing.expect(try setEntry(&sh, arena, "/n/18/bin"));
    try testing.expectEqualStrings("/n/18/bin:/usr/bin:/bin", sh.getEnv("PATH").?);
    try testing.expect(try setEntry(&sh, arena, null));
    try testing.expectEqualStrings("/usr/bin:/bin", sh.getEnv("PATH").?);
}

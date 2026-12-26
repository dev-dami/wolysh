//! Finds the project around the working directory and remembers it.

const std = @import("std");
const fs = @import("../../base/fs.zig");
const shellmod = @import("../../shell/shell.zig");
const types = @import("types.zig");
const parse = @import("parse.zig");
const fixtures = @import("fixture.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Named = types.Named;
const Project = types.Project;
const parsePackageJson = parse.parsePackageJson;
const parseCargoToml = parse.parseCargoToml;
const parseComposeServices = parse.parseComposeServices;
const parseMakeTargets = parse.parseMakeTargets;
const sortNamed = parse.sortNamed;
const scratch = fixtures.scratch;
const makeDirs = fixtures.makeDirs;
const fixture = fixtures.fixture;
const setMtime = fixtures.setMtime;
const removeTree = fixtures.removeTree;
const shellAt = fixtures.shellAt;

// --- the cache --------------------------------------------------------------

/// Everything a cached project points into, so one `deinit` releases it all.
pub var cache_arena: ?std.heap.ArenaAllocator = null;
pub var cached: ?Project = null;
var cached_cwd: []const u8 = &.{};
/// Files and directories whose mtime decides whether the cache still holds.
var watched: std.ArrayList(Watched) = .empty;

const Watched = struct { path: [:0]const u8, mtime: i128 };

/// The cached project for `cwd`, detected or re-detected as needed.
pub fn current(sh: *Shell) Allocator.Error!*const Project {
    if (cached != null and std.mem.eql(u8, cached_cwd, sh.cwd) and !stale()) return &cached.?;
    reset();
    if (cache_arena == null) cache_arena = std.heap.ArenaAllocator.init(sh.gpa);
    const arena = cache_arena.?.allocator();
    cached_cwd = try arena.dupe(u8, sh.cwd);
    // The cache's own copy: detection keeps slices of it (the root).
    cached = try detect(arena, cached_cwd, &watched);
    return &cached.?;
}

/// Forgets the cached project, releasing everything it pointed at. The next
/// `current` detects afresh.
pub fn reset() void {
    if (cache_arena) |*arena| arena.deinit();
    cache_arena = null;
    cached = null;
    cached_cwd = &.{};
    watched = .empty;
}

fn stale() bool {
    for (watched.items) |entry| {
        const now = fs.mtime(entry.path) orelse return true;
        if (now != entry.mtime) return true;
    }
    return false;
}

fn watch(arena: Allocator, list: *std.ArrayList(Watched), path: [:0]const u8) Allocator.Error!void {
    if (fs.mtime(path)) |mtime| try list.append(arena, .{ .path = path, .mtime = mtime });
}

// --- detection --------------------------------------------------------------

/// Names that mark a project root. `.git` counts, so a plain repository is a
/// project; `.venv` and `venv` count, so a Python project needs no file.
const marker_names = [_][]const u8{
    "package.json",        "Cargo.toml",
    "build.zig",           "compose.yaml",
    "compose.yml",         "docker-compose.yml",
    "docker-compose.yaml", "Makefile",
    "makefile",            "GNUmakefile",
    "pyproject.toml",      "requirements.txt",
    ".venv",               "venv",
    ".git",
};

const compose_names = [_][]const u8{ "compose.yaml", "compose.yml", "docker-compose.yml", "docker-compose.yaml" };
const makefile_names = [_][]const u8{ "Makefile", "makefile", "GNUmakefile" };
pub const marker_max = 1 << 20;

fn detect(arena: Allocator, cwd: []const u8, list: *std.ArrayList(Watched)) Allocator.Error!Project {
    var project: Project = .{ .root = cwd, .found = true };
    const root = (try findRoot(arena, list, cwd)) orelse blk: {
        project.found = false;
        break :blk cwd;
    };
    project.root = root;

    if (try readMarker(arena, list, root, "package.json")) |text| {
        const package = try parsePackageJson(arena, text);
        project.kinds.insert(.node);
        project.name = package.name;
        project.scripts = package.scripts;
    }
    if (try readMarker(arena, list, root, "Cargo.toml")) |text| {
        const cargo = try parseCargoToml(arena, text);
        project.kinds.insert(.cargo);
        project.cargo_name = cargo.package;
        project.members = try memberPackages(arena, list, root, cargo.members);
        project.bins = cargo.bins;
    }
    if (fs.exists(try joinPath(arena, root, "build.zig"))) {
        project.kinds.insert(.zig);
        try watch(arena, list, try joinPath(arena, root, "build.zig"));
    }
    if (try readFirst(arena, list, root, &compose_names)) |text| {
        project.kinds.insert(.compose);
        project.services = try parseComposeServices(arena, text);
    }
    if (try readFirst(arena, list, root, &makefile_names)) |text| {
        project.kinds.insert(.make);
        var targets: std.ArrayList([]const u8) = .empty;
        try parseMakeTargets(arena, text, &targets);
        var named: std.ArrayList(Named) = .empty;
        for (targets.items) |target| try named.append(arena, .{ .name = target });
        project.targets = named.items;
    }
    for ([_][]const u8{ "pyproject.toml", "requirements.txt" }) |name| {
        if (!fs.exists(try joinPath(arena, root, name))) continue;
        project.kinds.insert(.python);
        try watch(arena, list, try joinPath(arena, root, name));
        project.python_files = try appendNamed(arena, project.python_files, name);
    }
    project.venv = try venvAbove(arena, cwd, root);
    if (project.venv != null) project.kinds.insert(.venv);

    if (try findGit(arena, list, cwd)) |git| {
        project.git_root = git.root;
        project.branch = git.branch;
    }
    return project;
}

/// The Cargo package names of a workspace's `members`, which are paths:
/// `cargo -p` takes the package name from each member's own `Cargo.toml`. A
/// trailing `/*` lists the subdirectories that hold one. A member that has no
/// readable manifest is left out, since `-p` would reject its path. The path
/// stays in the description.
fn memberPackages(arena: Allocator, list: *std.ArrayList(Watched), root: []const u8, members: []const Named) Allocator.Error![]const Named {
    var out: std.ArrayList(Named) = .empty;
    for (members) |member| {
        if (std.mem.endsWith(u8, member.name, "/*")) {
            const base = member.name[0 .. member.name.len - 2];
            const dir_path = try joinPath(arena, root, base);
            try watchDir(arena, list, dir_path);
            var handle = fs.openDir(dir_path) orelse continue;
            defer handle.close();
            var found: std.ArrayList(Named) = .empty;
            while (handle.next()) |entry| {
                if (entry.kind != .dir and entry.kind != .unknown) continue;
                const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ base, entry.name });
                if (try memberPackage(arena, list, root, path)) |named| try found.append(arena, named);
            }
            try sortNamed(arena, found.items);
            try out.appendSlice(arena, found.items);
        } else if (try memberPackage(arena, list, root, member.name)) |named| {
            try out.append(arena, named);
        }
    }
    return out.items;
}

fn memberPackage(arena: Allocator, list: *std.ArrayList(Watched), root: []const u8, path: []const u8) Allocator.Error!?Named {
    const dir = try joinPath(arena, root, path);
    // Watched before the manifest is read, so a manifest created later in a
    // directory that has none yet is noticed.
    try watchDir(arena, list, dir);
    const text = (try readMarker(arena, list, dir, "Cargo.toml")) orelse return null;
    const package = (try parseCargoToml(arena, text)).package orelse return null;
    return .{ .name = package, .description = path };
}

fn appendNamed(arena: Allocator, list: []const Named, name: []const u8) Allocator.Error![]const Named {
    const grown = try arena.alloc(Named, list.len + 1);
    @memcpy(grown[0..list.len], list);
    grown[list.len] = .{ .name = name };
    return grown;
}

pub fn joinPath(arena: Allocator, dir: []const u8, name: []const u8) Allocator.Error![:0]u8 {
    return std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ if (std.mem.eql(u8, dir, "/")) "" else dir, name }, 0);
}

fn parent(dir: []const u8) ?[]const u8 {
    if (dir.len <= 1) return null;
    const slash = std.mem.lastIndexOfScalar(u8, dir, '/') orelse return null;
    return if (slash == 0) "/" else dir[0..slash];
}

fn watchDir(arena: Allocator, list: *std.ArrayList(Watched), dir: []const u8) Allocator.Error!void {
    const z = try arena.dupeZ(u8, dir);
    if (fs.mtime(z)) |mtime| try list.append(arena, .{ .path = z, .mtime = mtime });
}

/// The nearest directory at or above `cwd` with a marker. Every directory it
/// looks in is watched, so a marker created in one of them later is seen: a
/// directory nearer than the chosen root, or any ancestor when none was found.
fn findRoot(arena: Allocator, list: *std.ArrayList(Watched), cwd: []const u8) Allocator.Error!?[]const u8 {
    var dir = cwd;
    while (true) {
        try watchDir(arena, list, dir);
        for (marker_names) |name| {
            if (fs.exists(try joinPath(arena, dir, name))) return dir;
        }
        dir = parent(dir) orelse return null;
    }
}

fn readMarker(arena: Allocator, list: *std.ArrayList(Watched), dir: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    const path = try joinPath(arena, dir, name);
    const text = (fs.readRegularAlloc(arena, path, marker_max) catch null) orelse return null;
    try watch(arena, list, path);
    return text;
}

fn readFirst(arena: Allocator, list: *std.ArrayList(Watched), dir: []const u8, names: []const []const u8) Allocator.Error!?[]const u8 {
    for (names) |name| {
        if (try readMarker(arena, list, dir, name)) |text| return text;
    }
    return null;
}

// --- git --------------------------------------------------------------------

const Git = struct { root: []const u8, branch: ?[]const u8 = null };

/// The nearest `.git` at or above `cwd` and the branch its HEAD names. A
/// worktree keeps `.git` as a file holding `gitdir: <path>`, so the HEAD of
/// that directory is read instead.
fn findGit(arena: Allocator, list: *std.ArrayList(Watched), cwd: []const u8) Allocator.Error!?Git {
    var dir = cwd;
    while (true) {
        const dot_git = try joinPath(arena, dir, ".git");
        switch (fs.kind(dot_git) orelse .unknown) {
            .dir => return .{ .root = dir, .branch = try readHead(arena, list, dot_git) },
            .file => {
                const text = (fs.readRegularAlloc(arena, dot_git, 4096) catch null) orelse return .{ .root = dir };
                try watch(arena, list, dot_git);
                const line = std.mem.trim(u8, text, " \t\r\n");
                const prefix = "gitdir:";
                if (!std.mem.startsWith(u8, line, prefix)) return .{ .root = dir };
                const target = std.mem.trim(u8, line[prefix.len..], " \t");
                const git_dir = if (target.len > 0 and target[0] == '/')
                    target
                else
                    try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, target });
                return .{ .root = dir, .branch = try readHead(arena, list, git_dir) };
            },
            else => {},
        }
        dir = parent(dir) orelse return null;
    }
}

fn readHead(arena: Allocator, list: *std.ArrayList(Watched), git_dir: []const u8) Allocator.Error!?[]const u8 {
    const head = try std.fmt.allocPrint(arena, "{s}/HEAD", .{git_dir});
    const text = (fs.readRegularAlloc(arena, try arena.dupeZ(u8, head), 4096) catch null) orelse return null;
    try watch(arena, list, try arena.dupeZ(u8, head));
    const line = std.mem.trim(u8, text, " \t\r\n");
    if (line.len == 0) return null;
    const prefix = "ref:";
    if (std.mem.startsWith(u8, line, prefix)) {
        const ref = std.mem.trim(u8, line[prefix.len..], " \t");
        // Only the `refs/heads/` prefix goes: `feature/login` is one name.
        const heads = "refs/heads/";
        if (std.mem.startsWith(u8, ref, heads) and ref.len > heads.len) return try arena.dupe(u8, ref[heads.len..]);
        const cut = std.mem.lastIndexOfScalar(u8, ref, '/') orelse 0;
        return try arena.dupe(u8, if (cut + 1 < ref.len) ref[cut + 1 ..] else ref);
    }
    return try arena.dupe(u8, line[0..@min(line.len, 7)]);
}

// --- virtualenvs ------------------------------------------------------------

/// `.venv` or `venv` in `dir`, when it holds `bin/activate`.
fn venvIn(arena: Allocator, dir: []const u8) Allocator.Error!?[]const u8 {
    for ([_][]const u8{ ".venv", "venv" }) |name| {
        const base = try joinPath(arena, dir, name);
        if (!fs.isDir(base)) continue;
        if (!fs.exists(try joinPath(arena, base, "bin/activate"))) continue;
        return base;
    }
    return null;
}

/// The nearest virtualenv from `cwd` up to and including the project root.
fn venvAbove(arena: Allocator, cwd: []const u8, root: []const u8) Allocator.Error!?[]const u8 {
    var dir = cwd;
    while (true) {
        if (try venvIn(arena, dir)) |found| return found;
        if (std.mem.eql(u8, dir, root)) return null;
        dir = parent(dir) orelse return null;
    }
}

test "a project root is the nearest directory with a marker" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "root");
    try fixture(arena, root, "package.json", "{\"name\":\"app\"}");
    var sh = try shellAt(root);
    defer sh.deinit();
    defer reset();

    const project = try current(&sh);
    try testing.expectEqualStrings(root, project.root);
    try testing.expect(project.kinds.contains(.node));
    try testing.expectEqualStrings("app", project.name.?);

    // A subdirectory sees the same root, from the cache.
    const deeper = try std.fmt.allocPrint(arena, "{s}/src/deep", .{root});
    try makeDirs(arena, deeper);
    testing.allocator.free(sh.cwd);
    sh.cwd = try testing.allocator.dupe(u8, deeper);
    const again = try current(&sh);
    try testing.expectEqualStrings(root, again.root);
    try testing.expectEqualStrings("app", again.name.?);

    removeTree(arena, root);
}

test "a marker created after the first look is noticed" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "later");
    try fixture(arena, root, "package.json", "{\"name\":\"first\"}");
    try setMtime(arena, root, 1_000_000_000);
    var sh = try shellAt(root);
    defer sh.deinit();
    defer reset();

    try testing.expectEqualStrings("first", (try current(&sh)).name.?);
    // The directory's own mtime changes when a file is added, which is what
    // saves a walk up the tree on every keystroke. Set it, so the change does
    // not depend on the filesystem's timestamp tick.
    try fixture(arena, root, "Cargo.toml", "[package]\nname = \"later\"\n");
    try setMtime(arena, root, 1_000_000_100);
    const project = try current(&sh);
    try testing.expect(project.kinds.contains(.cargo));
    try testing.expectEqualStrings("later", project.cargo_name.?);

    removeTree(arena, root);
}

test "the cached project does not point into the shell's cwd" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "owned");
    try fixture(arena, root, "package.json", "{\"name\":\"app\"}");
    var sh = try shellAt(root);
    defer sh.deinit();
    defer reset();

    _ = try current(&sh);
    // `cd .` replaces the cwd string with an identical one and frees the
    // old; the cache still holds.
    const fresh = try testing.allocator.dupe(u8, root);
    testing.allocator.free(sh.cwd);
    sh.cwd = fresh;
    const project = try current(&sh);
    try testing.expectEqualStrings(root, project.root);

    removeTree(arena, root);
}

test "a marker that appears between the directory and the root is noticed" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "between");
    try makeDirs(arena, try std.fmt.allocPrint(arena, "{s}/.git", .{root}));
    const middle = try std.fmt.allocPrint(arena, "{s}/src", .{root});
    const deep = try std.fmt.allocPrint(arena, "{s}/deep", .{middle});
    try makeDirs(arena, deep);
    try setMtime(arena, middle, 1_000_000_000);
    var sh = try shellAt(deep);
    defer sh.deinit();
    defer reset();

    try testing.expectEqualStrings(root, (try current(&sh)).root);
    // `src` now holds the nearest marker. Neither the working directory nor
    // the old root changed, so only a watch on `src` can see it.
    try fixture(arena, middle, "Cargo.toml", "[package]\nname = \"mid\"\n");
    try setMtime(arena, middle, 1_000_000_100);
    try testing.expectEqualStrings(middle, (try current(&sh)).root);

    removeTree(arena, root);
}

test "a branch name keeps its slashes" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "branch");
    try fixture(arena, root, ".git/HEAD", "ref: refs/heads/feature/login\n");
    var sh = try shellAt(root);
    defer sh.deinit();
    defer reset();

    try testing.expectEqualStrings("feature/login", (try current(&sh)).branch.?);

    removeTree(arena, root);
}

test "workspace members complete as package names, not paths" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "members");
    try fixture(arena, root, "Cargo.toml", "[workspace]\nmembers = [\"crates/core\", \"tools/*\"]\n");
    try fixture(arena, root, "crates/core/Cargo.toml", "[package]\nname = \"my-core\"\n");
    try fixture(arena, root, "tools/gen/Cargo.toml", "[package]\nname = \"my-gen\"\n");
    var sh = try shellAt(root);
    defer sh.deinit();
    defer reset();

    const members = (try current(&sh)).members;
    try testing.expectEqual(@as(usize, 2), members.len);
    try testing.expectEqualStrings("my-core", members[0].name);
    try testing.expectEqualStrings("crates/core", members[0].description);
    try testing.expectEqualStrings("my-gen", members[1].name);

    removeTree(arena, root);
}

test "a member manifest created after the first look is noticed" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "member-later");
    try fixture(arena, root, "Cargo.toml", "[workspace]\nmembers = [\"crates/core\", \"tools/*\"]\n");
    try makeDirs(arena, try std.fmt.allocPrint(arena, "{s}/crates/core", .{root}));
    try makeDirs(arena, try std.fmt.allocPrint(arena, "{s}/tools/gen", .{root}));
    try setMtime(arena, try std.fmt.allocPrint(arena, "{s}/crates/core", .{root}), 1_000_000_000);
    try setMtime(arena, try std.fmt.allocPrint(arena, "{s}/tools/gen", .{root}), 1_000_000_000);
    var sh = try shellAt(root);
    defer sh.deinit();
    defer reset();

    try testing.expectEqual(@as(usize, 0), (try current(&sh)).members.len);
    try fixture(arena, root, "crates/core/Cargo.toml", "[package]\nname = \"my-core\"\n");
    try setMtime(arena, try std.fmt.allocPrint(arena, "{s}/crates/core", .{root}), 1_000_000_100);
    try testing.expectEqual(@as(usize, 1), (try current(&sh)).members.len);
    try fixture(arena, root, "tools/gen/Cargo.toml", "[package]\nname = \"my-gen\"\n");
    try setMtime(arena, try std.fmt.allocPrint(arena, "{s}/tools/gen", .{root}), 1_000_000_100);
    try testing.expectEqual(@as(usize, 2), (try current(&sh)).members.len);

    removeTree(arena, root);
}

//! What the project around the current directory is, worked out once per
//! directory: the nearest directory above `cwd` that holds a marker
//! (`package.json`, `Cargo.toml`, `build.zig`, a compose file, a Makefile,
//! `pyproject.toml` or `requirements.txt`, a virtualenv, or a git
//! repository), and what those markers say.
//!
//! Completion reads it for `zig build <step>`, `docker compose up <service>`
//! and `cargo run -p <member>`, and the `workspace` builtin prints it. None
//! of that should cost a walk up the tree on every keystroke, so detection
//! runs once per directory and re-reads a marker only when its mtime moves;
//! a file that appears in the root counts too, because the directory's own
//! mtime changes when its entries do.
//!
//! `zig build -l` is the one expensive answer: it runs on the first
//! completion that asks for it, never on the prompt path, and stays cached
//! until `build.zig` changes.

const std = @import("std");
const linux = std.os.linux;
const posix = std.posix;
const fs = @import("fs.zig");
const sys = @import("sys.zig");
const proc = @import("proc.zig");
const helper_proc = @import("helper_proc.zig");
const shellmod = @import("shell.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;

/// A name with a one-line description: a script, a build step, a service, a
/// crate. The description is what the completion menu shows.
pub const Named = struct {
    name: []const u8,
    description: []const u8 = "",
};

/// What a project root holds. One directory can hold several.
pub const Kind = enum { node, cargo, zig, compose, make, python, venv };

pub const Project = struct {
    /// The directory detection stopped at: the nearest one with a marker,
    /// or `cwd` when nothing above it is marked.
    root: []const u8,
    /// Whether any marker was found; without one there is no project to
    /// describe, only the directory the shell is in.
    found: bool = true,
    kinds: std.EnumSet(Kind) = .initEmpty(),
    /// The repository the project is in, which may be above the root, and
    /// its branch (or a short commit id when HEAD is detached).
    git_root: ?[]const u8 = null,
    branch: ?[]const u8 = null,
    /// `package.json` `name` and `scripts`.
    name: ?[]const u8 = null,
    scripts: []const Named = &.{},
    /// `Cargo.toml` `package.name`, `[workspace] members` and `[[bin]]` names.
    cargo_name: ?[]const u8 = null,
    members: []const Named = &.{},
    bins: []const Named = &.{},
    /// `zig build -l`, once something asked for it.
    steps: []const Named = &.{},
    /// Set once a lookup succeeded; a failed one stays retryable.
    steps_loaded: bool = false,
    /// After a lookup that stalled, none is started before this time (ms on
    /// the monotonic clock), so a hung `zig` costs one wait, not one per Tab.
    steps_retry_at: i64 = 0,
    /// Which mode `steps` came from: the text scan or `zig build -l`.
    steps_exec: bool = false,
    /// The compose file's services.
    services: []const Named = &.{},
    /// The Makefile's targets.
    targets: []const Named = &.{},
    /// Python project files found in the root.
    python_files: []const Named = &.{},
    /// A virtualenv directory with `bin/activate`.
    venv: ?[]const u8 = null,
};

// --- the cache --------------------------------------------------------------

/// Everything a cached project points into, so one `deinit` releases it all.
var cache_arena: ?std.heap.ArenaAllocator = null;
var cached: ?Project = null;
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
const marker_max = 1 << 20;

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
            sortNamed(found.items);
            try out.appendSlice(arena, found.items);
        } else if (try memberPackage(arena, list, root, member.name)) |named| {
            try out.append(arena, named);
        }
    }
    return out.items;
}

fn memberPackage(arena: Allocator, list: *std.ArrayList(Watched), root: []const u8, path: []const u8) Allocator.Error!?Named {
    const dir = try joinPath(arena, root, path);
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

fn joinPath(arena: Allocator, dir: []const u8, name: []const u8) Allocator.Error![:0]u8 {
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

/// Takes the one PATH entry this module prepended back off, if any: its
/// first occurrence, which is where it was put.
fn removeAddedEntry(sh: *Shell, arena: Allocator) !void {
    defer added_entry.clearRetainingCapacity();
    if (added_entry.items.len == 0) return;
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

// --- completion's questions -------------------------------------------------

/// The project's `zig build` steps, read from `build.zig` as text (it is never
/// run) unless `workspace_exec` allows `zig build -l`, and kept until
/// `build.zig` changes.
pub fn zigSteps(sh: *Shell) Allocator.Error![]const Named {
    if (!(try current(sh)).kinds.contains(.zig)) return &.{};
    const project = &cached.?;
    // Keyed by the mode too: toggling `workspace_exec` must not keep the
    // other mode's answer.
    if (project.steps_loaded and project.steps_exec == sh.config.workspace_exec) return project.steps;
    project.steps_exec = sh.config.workspace_exec;
    project.steps = &.{};
    if (nowMs() < project.steps_retry_at) return &.{};

    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (!sh.config.workspace_exec) {
        // Read build.zig as text: `zig build -l` would run project code.
        const path = try joinPath(arena, project.root, "build.zig");
        const text = (fs.readRegularAlloc(arena, path, marker_max) catch null) orelse return &.{};
        project.steps_loaded = true;
        const found = try scanBuildSteps(arena, text);
        const keep = cache_arena.?.allocator();
        const copy = try keep.alloc(Named, found.len);
        for (found, copy) |f, *d| d.* = .{ .name = try keep.dupe(u8, f.name), .description = try keep.dupe(u8, f.description) };
        project.steps = copy;
        return project.steps;
    }
    const started = nowMs();
    const listing = runList(sh, arena, &.{ "zig", "build", "-l" }, steps_timeout_ms) catch null;
    const text = listing orelse {
        // A missing `zig` fails at once and is tried again next call; a run
        // that hung is left alone for a while.
        if (nowMs() - started >= 1000) project.steps_retry_at = nowMs() + steps_retry_backoff_ms;
        return &.{};
    };
    project.steps_loaded = true;
    project.steps = try parseZigSteps(cache_arena.?.allocator(), text);
    return project.steps;
}

/// Steps `zig build -l` may take: it compiles `build.zig` on a cold cache,
/// and completion must not hang on a build script that does not finish.
const steps_timeout_ms = 10_000;
/// How long a stalled `zig build -l` is left alone before the next try.
const steps_retry_backoff_ms = 30_000;
const steps_output_max = 1 << 18;

fn nowMs() i64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), 1_000_000);
}

/// Runs `argv` with stdin and stderr on /dev/null and returns what it
/// printed, or null when it cannot start or runs past `timeout_ms`. The run is
/// bounded by the shared helper runner: its group is killed at the deadline.
fn runList(sh: *Shell, arena: Allocator, argv: []const []const u8, timeout_ms: i64) !?[]const u8 {
    const path = (try proc.resolve(arena, argv[0], sh.pathEnv())) orelse return null;
    const envp = try sh.buildEnvp(arena);
    return helper_proc.run(arena, path, argv, envp, .{ .timeout_ms = timeout_ms, .max_output = steps_output_max });
}

// --- parsers ----------------------------------------------------------------

pub const Package = struct { name: ?[]const u8 = null, scripts: []const Named = &.{} };

/// `package.json`: `name`, and `scripts` sorted by name.
pub fn parsePackageJson(arena: Allocator, text: []const u8) Allocator.Error!Package {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return .{};
    const root = switch (parsed) {
        .object => |object| object,
        else => return .{},
    };
    var package: Package = .{};
    if (root.get("name")) |value| switch (value) {
        .string => |name| package.name = name,
        else => {},
    };
    const scripts = switch (root.get("scripts") orelse return package) {
        .object => |object| object,
        else => return package,
    };
    var out: std.ArrayList(Named) = .empty;
    var it = scripts.iterator();
    while (it.next()) |entry| {
        const command = switch (entry.value_ptr.*) {
            .string => |body| body,
            else => "",
        };
        try out.append(arena, .{ .name = entry.key_ptr.*, .description = command });
    }
    sortNamed(out.items);
    package.scripts = out.items;
    return package;
}

pub const Cargo = struct {
    package: ?[]const u8 = null,
    /// `[workspace] members`: the crates of a monorepo.
    members: []const Named = &.{},
    /// `[[bin]] name`: the executables a crate builds.
    bins: []const Named = &.{},
};

/// The keys of `Cargo.toml` a shell can offer: the package name, the
/// workspace members and the binaries. Other sections and keys are skipped.
pub fn parseCargoToml(arena: Allocator, text: []const u8) Allocator.Error!Cargo {
    const Section = enum { other, package, workspace, bin };
    var cargo: Cargo = .{};
    var members: std.ArrayList(Named) = .empty;
    var bins: std.ArrayList(Named) = .empty;
    var section: Section = .other;
    // Inside a `members = [` list that runs over several lines.
    var collecting = false;

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (collecting) {
            try quotedInto(arena, &members, line);
            if (std.mem.indexOfScalar(u8, line, ']') != null) collecting = false;
            continue;
        }
        if (line[0] == '#') continue;
        if (line[0] == '[') {
            section = if (std.mem.eql(u8, line, "[package]"))
                .package
            else if (std.mem.eql(u8, line, "[workspace]"))
                .workspace
            else if (std.mem.eql(u8, line, "[[bin]]"))
                .bin
            else
                .other;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        const value = std.mem.trim(u8, stripComment(line[eq + 1 ..]), " \t");
        switch (section) {
            .package => if (std.mem.eql(u8, key, "name")) {
                cargo.package = try tomlString(arena, value);
            },
            .bin => if (std.mem.eql(u8, key, "name")) {
                if (try tomlString(arena, value)) |name| try bins.append(arena, .{ .name = name });
            },
            .workspace => if (std.mem.eql(u8, key, "members")) {
                try quotedInto(arena, &members, value);
                if (std.mem.indexOfScalar(u8, value, ']') == null) collecting = true;
            },
            .other => {},
        }
    }
    cargo.members = members.items;
    cargo.bins = bins.items;
    return cargo;
}

fn stripComment(text: []const u8) []const u8 {
    var quote: ?u8 = null;
    for (text, 0..) |c, index| {
        if (quote) |open| {
            if (c == open) quote = null;
        } else if (c == '"' or c == '\'') {
            quote = c;
        } else if (c == '#') {
            return text[0..index];
        }
    }
    return text;
}

fn tomlString(arena: Allocator, value: []const u8) Allocator.Error!?[]const u8 {
    if (value.len < 2) return null;
    const quote = value[0];
    if (quote != '"' and quote != '\'') return null;
    const close = std.mem.indexOfScalarPos(u8, value, 1, quote) orelse return null;
    return try arena.dupe(u8, value[1..close]);
}

/// Appends every quoted string in `text`, which is how TOML arrays of names
/// are written.
fn quotedInto(arena: Allocator, list: *std.ArrayList(Named), text: []const u8) Allocator.Error!void {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (c != '"' and c != '\'') continue;
        const close = std.mem.indexOfScalarPos(u8, text, i + 1, c) orelse return;
        try list.append(arena, .{ .name = try arena.dupe(u8, text[i + 1 .. close]) });
        i = close;
    }
}

/// Service names from the top-level `services:` mapping of a compose file.
/// Only the layout Docker itself writes is understood: a `services:` key and
/// one key per service, indented further. An `image:` line describes the
/// service in the completion menu.
pub fn parseComposeServices(arena: Allocator, text: []const u8) Allocator.Error![]const Named {
    var out: std.ArrayList(Named) = .empty;
    var in_services = false;
    var services_indent: usize = 0;
    var key_indent: ?usize = null;
    var name: ?[]const u8 = null;
    var image: []const u8 = "";

    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \t\r");
        const body = std.mem.trimStart(u8, line, " ");
        if (body.len == 0 or body[0] == '#') continue;
        const indent = line.len - body.len;
        if (!in_services) {
            if (std.mem.eql(u8, body, "services:")) {
                in_services = true;
                services_indent = indent;
            }
            continue;
        }
        // The next top-level key (`volumes:`, `networks:`) ends the mapping.
        if (indent <= services_indent) break;
        const level = key_indent orelse blk: {
            key_indent = indent;
            break :blk indent;
        };
        if (indent == level) {
            try flushService(arena, &out, &name, image);
            image = "";
            name = try yamlKey(arena, body);
        } else if (name != null and std.mem.startsWith(u8, body, "image:")) {
            image = try yamlScalar(arena, std.mem.trim(u8, body["image:".len..], " \t"));
        }
    }
    try flushService(arena, &out, &name, image);
    return out.items;
}

fn flushService(arena: Allocator, out: *std.ArrayList(Named), name: *?[]const u8, image: []const u8) Allocator.Error!void {
    const found = name.* orelse return;
    try out.append(arena, .{ .name = found, .description = image });
    name.* = null;
}

fn yamlKey(arena: Allocator, body: []const u8) Allocator.Error!?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, body, ':') orelse return null;
    var key = std.mem.trim(u8, body[0..colon], " \t");
    if (key.len >= 2 and (key[0] == '"' or key[0] == '\'') and key[key.len - 1] == key[0]) key = key[1 .. key.len - 1];
    if (key.len == 0) return null;
    return try arena.dupe(u8, key);
}

fn yamlScalar(arena: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var value = std.mem.trim(u8, text, " \t");
    if (value.len >= 2 and (value[0] == '"' or value[0] == '\'') and value[value.len - 1] == value[0]) value = value[1 .. value.len - 1];
    return try arena.dupe(u8, value);
}

/// `zig build -l` output: a name column and a description column. The
/// `(default)` note belongs to the description, so the menu keeps it.
pub fn parseZigSteps(arena: Allocator, text: []const u8) Allocator.Error![]const Named {
    var out: std.ArrayList(Named) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, " \t\r");
        const body = std.mem.trimStart(u8, line, " \t");
        // A name column is indented; anything flush left is prose.
        if (body.len == 0 or body.len == line.len) continue;
        const name_end = std.mem.indexOfAny(u8, body, " \t") orelse body.len;
        const name = body[0..name_end];
        if (std.mem.endsWith(u8, name, ":")) continue;
        if (std.mem.indexOfNone(u8, name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_.:") != null) continue;
        var rest = collapseSpaces(try arena.dupe(u8, std.mem.trim(u8, body[name_end..], " \t")));
        const default_note = "(default)";
        if (std.mem.startsWith(u8, rest, default_note)) {
            const tail = std.mem.trimStart(u8, rest[default_note.len..], " ");
            rest = try std.fmt.allocPrint(arena, "default: {s}", .{tail});
        }
        try out.append(arena, .{ .name = name, .description = rest });
    }
    return out.items;
}

/// Reads the steps a `build.zig` declares with `b.step("name", "description")`
/// without running it: completion must not execute project code.
pub fn scanBuildSteps(arena: Allocator, text: []const u8) Allocator.Error![]const Named {
    var out: std.ArrayList(Named) = .empty;
    const needle = ".step(";
    var i: usize = 0;
    while (i < text.len) {
        const c = text[i];
        if (c == '/' and i + 1 < text.len and text[i + 1] == '/') {
            i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        } else if (c == '\\' and i + 1 < text.len and text[i + 1] == '\\') {
            // A multiline string line: its text is data.
            i = std.mem.indexOfScalarPos(u8, text, i, '\n') orelse text.len;
        } else if (c == '"') {
            i = (stringEnd(text, i) orelse text.len);
        } else if (std.mem.startsWith(u8, text[i..], needle)) {
            i += needle.len;
            var at = skipSpace(text, i);
            const name = (try stringLiteral(arena, text, &at)) orelse continue;
            at = skipSpace(text, at);
            if (at >= text.len or text[at] != ',') continue;
            at = skipSpace(text, at + 1);
            const description = (try stringLiteral(arena, text, &at)) orelse "";
            if (name.len == 0) continue;
            try out.append(arena, .{ .name = name, .description = description });
            i = at;
        } else i += 1;
    }
    return out.items;
}

/// Index just past the string literal that opens at `start`, or null if
/// unterminated.
fn stringEnd(text: []const u8, start: usize) ?usize {
    var i = start + 1;
    while (i < text.len) : (i += 1) {
        switch (text[i]) {
            '\\' => i += 1,
            '"' => return i + 1,
            '\n' => return null,
            else => {},
        }
    }
    return null;
}

fn skipSpace(text: []const u8, from: usize) usize {
    var i = from;
    while (i < text.len and std.mem.indexOfScalar(u8, " \t\r\n", text[i]) != null) i += 1;
    return i;
}

/// Reads a `"..."` literal at `at.*`, undoing `\\"` and `\\\\`, and moves `at`
/// past it. Null when no literal starts there.
fn stringLiteral(arena: Allocator, text: []const u8, at: *usize) Allocator.Error!?[]const u8 {
    if (at.* >= text.len or text[at.*] != '"') return null;
    const end = stringEnd(text, at.*) orelse return null;
    const body = text[at.* + 1 .. end - 1];
    at.* = end;
    var out: std.ArrayList(u8) = .empty;
    var k: usize = 0;
    while (k < body.len) : (k += 1) {
        if (body[k] == '\\' and k + 1 < body.len) k += 1;
        try out.append(arena, body[k]);
    }
    return out.items;
}

/// Replaces runs of blanks with one space, in place.
fn collapseSpaces(text: []u8) []u8 {
    var out: usize = 0;
    var pending = false;
    for (text) |c| {
        if (c == ' ' or c == '\t') {
            pending = out > 0;
            continue;
        }
        if (pending) {
            text[out] = ' ';
            out += 1;
            pending = false;
        }
        text[out] = c;
        out += 1;
    }
    return text[0..out];
}

/// Explicit targets of a makefile: rule heads that are not special
/// (`.PHONY`), pattern (`%.o`) or variable-built targets.
pub fn parseMakeTargets(arena: Allocator, text: []const u8, out: *std.ArrayList([]const u8)) !void {
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        if (raw_line.len == 0 or raw_line[0] == '\t' or raw_line[0] == '#') continue;
        const line = if (std.mem.indexOfScalar(u8, raw_line, '#')) |hash| raw_line[0..hash] else raw_line;
        const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
        if (std.mem.indexOfScalar(u8, line[0..colon], '=') != null) continue;
        var after = colon + 1;
        if (after < line.len and line[after] == ':') after += 1;
        if (after < line.len and line[after] == '=') continue;
        var targets = std.mem.tokenizeAny(u8, line[0..colon], " \t");
        while (targets.next()) |target| {
            if (target[0] == '.' or std.mem.indexOfAny(u8, target, "%$()") != null) continue;
            const gop = try seen.getOrPut(arena, target);
            if (gop.found_existing) continue;
            try out.append(arena, target);
        }
    }
}

fn sortNamed(items: []Named) void {
    std.mem.sort(Named, items, {}, struct {
        fn lessThan(_: void, a: Named, b: Named) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
}

// --- the summary ------------------------------------------------------------

/// The compact block `workspace` prints: the root, then one indented line per
/// thing found in it.
pub fn summary(arena: Allocator, project: Project) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "root: ");
    try out.appendSlice(arena, project.root);
    try out.append(arena, '\n');

    if (project.branch) |branch| {
        try out.appendSlice(arena, "  git: ");
        try out.appendSlice(arena, branch);
        if (project.git_root) |root| {
            if (!std.mem.eql(u8, root, project.root)) {
                try out.appendSlice(arena, " (");
                try out.appendSlice(arena, root);
                try out.append(arena, ')');
            }
        }
        try out.append(arena, '\n');
    }
    if (project.kinds.contains(.node)) {
        try out.appendSlice(arena, "  node: ");
        try out.appendSlice(arena, project.name orelse "package.json");
        try out.append(arena, '\n');
        if (project.scripts.len > 0) {
            try out.appendSlice(arena, "  scripts: ");
            try appendNames(arena, &out, project.scripts);
            try out.append(arena, '\n');
        }
    }
    if (project.kinds.contains(.cargo)) {
        try out.appendSlice(arena, "  cargo: ");
        try out.appendSlice(arena, project.cargo_name orelse "Cargo.toml");
        try out.append(arena, '\n');
        if (project.members.len > 0) {
            try out.appendSlice(arena, "  members: ");
            try appendNames(arena, &out, project.members);
            try out.append(arena, '\n');
        }
        if (project.bins.len > 0) {
            try out.appendSlice(arena, "  bins: ");
            try appendNames(arena, &out, project.bins);
            try out.append(arena, '\n');
        }
    }
    if (project.kinds.contains(.zig)) {
        if (project.steps.len > 0) {
            try out.appendSlice(arena, "  zig steps: ");
            try appendNames(arena, &out, project.steps);
        } else {
            try out.appendSlice(arena, "  zig: build.zig");
        }
        try out.append(arena, '\n');
    }
    if (project.kinds.contains(.make) and project.targets.len > 0) {
        try out.appendSlice(arena, "  make: ");
        try appendNames(arena, &out, project.targets);
        try out.append(arena, '\n');
    }
    if (project.kinds.contains(.compose) and project.services.len > 0) {
        try out.appendSlice(arena, "  compose: ");
        try appendNames(arena, &out, project.services);
        try out.append(arena, '\n');
    }
    if (project.python_files.len > 0) {
        try out.appendSlice(arena, "  python: ");
        try appendNames(arena, &out, project.python_files);
        try out.append(arena, '\n');
    }
    if (project.venv) |venv| {
        try out.appendSlice(arena, "  venv: ");
        try out.appendSlice(arena, venv);
        try out.append(arena, '\n');
    }
    return out.items;
}

fn appendNames(arena: Allocator, out: *std.ArrayList(u8), entries: []const Named) Allocator.Error!void {
    for (entries, 0..) |entry, index| {
        if (index > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, entry.name);
    }
}

// --- tests ------------------------------------------------------------------

const testing = std.testing;

/// A fresh directory under /tmp for one test, so fixtures never collide with
/// the repository or with each other.
fn scratch(arena: Allocator, name: []const u8) ![]const u8 {
    const base = try std.fmt.allocPrint(arena, "/tmp/wsh-ws-{d}-{s}", .{ sys.getpid(), name });
    removeTree(arena, base);
    try makeDirs(arena, base);
    return base;
}

fn makeDirs(arena: Allocator, path: []const u8) !void {
    var i: usize = 1;
    while (i <= path.len) : (i += 1) {
        if (i != path.len and path[i] != '/') continue;
        const z = try arena.dupeZ(u8, path[0..i]);
        _ = linux.mkdir(z.ptr, 0o755);
    }
}

fn fixture(arena: Allocator, dir: []const u8, name: []const u8, text: []const u8) !void {
    const path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir, name });
    try makeDirs(arena, std.fs.path.dirname(path) orelse dir);
    if (!fs.writeFile(try arena.dupeZ(u8, path), text)) return error.WriteFailed;
}

/// Sets a path's mtime to `sec` seconds past the epoch. A test that needs two
/// looks to differ must set the times itself: a second write can land in the
/// same filesystem timestamp tick under load, and a sleep only makes that rarer.
fn setMtime(arena: Allocator, path: []const u8, sec: i64) !void {
    const z = try arena.dupeZ(u8, path);
    const times = [2]linux.timespec{
        .{ .sec = sec, .nsec = 0 },
        .{ .sec = sec, .nsec = 0 },
    };
    if (linux.errno(linux.utimensat(linux.AT.FDCWD, z.ptr, &times, 0)) != .SUCCESS) return error.SetMtimeFailed;
}

fn removeTree(arena: Allocator, path: []const u8) void {
    const z = arena.dupeZ(u8, path) catch return;
    if (fs.openDir(z)) |handle| {
        var dir = handle;
        defer dir.close();
        while (dir.next()) |entry| {
            const child = std.fmt.allocPrint(arena, "{s}/{s}", .{ path, entry.name }) catch continue;
            if (entry.kind == .dir) removeTree(arena, child) else _ = fs.removeFile(arena.dupeZ(u8, child) catch continue);
        }
    }
    _ = linux.rmdir(z.ptr);
}

/// A shell whose `cwd` is `dir`, with nothing in its environment.
fn shellAt(dir: []const u8) !Shell {
    var sh = try Shell.initBare(testing.allocator);
    errdefer sh.deinit();
    testing.allocator.free(sh.cwd);
    sh.cwd = try testing.allocator.dupe(u8, dir);
    return sh;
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

test "package.json gives a name and sorted scripts" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const package = try parsePackageJson(arena,
        \\{"name":"web","scripts":{"test":"vitest","dev":"vite --port 3000"}}
    );
    try testing.expectEqualStrings("web", package.name.?);
    try testing.expectEqual(@as(usize, 2), package.scripts.len);
    try testing.expectEqualStrings("dev", package.scripts[0].name);
    try testing.expectEqualStrings("vite --port 3000", package.scripts[0].description);
    try testing.expectEqualStrings("test", package.scripts[1].name);
    // Anything else is not a package.json: no answer, not a crash.
    try testing.expect((try parsePackageJson(arena, "not json")).name == null);
}

test "Cargo.toml gives the package, the members and the bins" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const cargo = try parseCargoToml(arena,
        \\[workspace]
        \\members = [
        \\    "crates/core",   # the library
        \\    "crates/cli",
        \\]
        \\
        \\[package]
        \\name = "tool" # the name `cargo run` prints
        \\
        \\[[bin]]
        \\name = "tool"
        \\path = "src/main.rs"
        \\
        \\[[bin]]
        \\name = "admin"
    );
    try testing.expectEqualStrings("tool", cargo.package.?);
    try testing.expectEqual(@as(usize, 2), cargo.members.len);
    try testing.expectEqualStrings("crates/core", cargo.members[0].name);
    try testing.expectEqualStrings("crates/cli", cargo.members[1].name);
    try testing.expectEqual(@as(usize, 2), cargo.bins.len);
    try testing.expectEqualStrings("admin", cargo.bins[1].name);
}

test "compose services come from the top-level mapping only" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const services = try parseComposeServices(arena,
        \\name: shop
        \\services:
        \\  web:
        \\    image: "nginx:1.27"
        \\    ports:
        \\      - "8080:80"
        \\  db:
        \\    image: postgres
        \\    environment:
        \\      POSTGRES_PASSWORD: secret
        \\  # a comment, and a blank line
        \\
        \\  cache:
        \\    image: redis
        \\volumes:
        \\  data:
        \\networks:
        \\  back:
    );
    try testing.expectEqual(@as(usize, 3), services.len);
    try testing.expectEqualStrings("web", services[0].name);
    try testing.expectEqualStrings("nginx:1.27", services[0].description);
    try testing.expectEqualStrings("db", services[1].name);
    try testing.expectEqualStrings("postgres", services[1].description);
    try testing.expectEqualStrings("cache", services[2].name);
    try testing.expectEqualStrings("redis", services[2].description);
    // A file without `services:` offers nothing.
    try testing.expectEqual(@as(usize, 0), (try parseComposeServices(arena, "version: \"3\"\n")).len);
}

test "zig build -l gives steps and their descriptions" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const steps = try parseZigSteps(arena,
        \\  install (default)            Copy build artifacts to prefix path
        \\  test                         Run unit tests
        \\  run                          Run the program
        \\
    );
    try testing.expectEqual(@as(usize, 3), steps.len);
    try testing.expectEqualStrings("install", steps[0].name);
    try testing.expectEqualStrings("default: Copy build artifacts to prefix path", steps[0].description);
    try testing.expectEqualStrings("test", steps[1].name);
    try testing.expectEqualStrings("Run unit tests", steps[1].description);
}

test "makefile targets are explicit rules only" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var targets: std.ArrayList([]const u8) = .empty;
    try parseMakeTargets(arena,
        \\.PHONY: all clean
        \\all: build
        \\%.o: %.c
        \\clean:
        \\OTHER = 1
    , &targets);
    try testing.expectEqual(@as(usize, 2), targets.items.len);
    try testing.expectEqualStrings("all", targets.items[0]);
    try testing.expectEqualStrings("clean", targets.items[1]);
}

test "the summary lists the root and what it holds" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const project: Project = .{
        .root = "/work/shop",
        .kinds = std.EnumSet(Kind).initFull(),
        .git_root = "/work",
        .branch = "main",
        .name = "shop",
        .scripts = &.{ .{ .name = "dev" }, .{ .name = "test" } },
        .cargo_name = "shop-cli",
        .members = &.{.{ .name = "core" }},
        .bins = &.{.{ .name = "shop" }},
        .steps = &.{ .{ .name = "install" }, .{ .name = "test" } },
        .targets = &.{.{ .name = "all" }},
        .services = &.{ .{ .name = "web" }, .{ .name = "db" } },
        .python_files = &.{.{ .name = "pyproject.toml" }},
        .venv = "/work/shop/.venv",
    };
    const text = try summary(arena, project);
    try testing.expect(std.mem.startsWith(u8, text, "root: /work/shop\n"));
    for ([_][]const u8{
        "  git: main (/work)\n",
        "  node: shop\n",
        "  scripts: dev test\n",
        "  cargo: shop-cli\n",
        "  members: core\n",
        "  bins: shop\n",
        "  zig steps: install test\n",
        "  make: all\n",
        "  compose: web db\n",
        "  python: pyproject.toml\n",
        "  venv: /work/shop/.venv\n",
    }) |line| {
        try testing.expect(std.mem.indexOf(u8, text, line) != null);
    }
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

test "a helper that closes stdout and keeps running is killed at the deadline" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.setEnv("PATH", "/usr/bin:/bin");
    const started = nowMs();
    const out = try runList(&sh, arena, &.{ "/bin/sh", "-c", "exec 1>&-; sleep 30" }, 300);
    try testing.expect(out == null);
    try testing.expect(nowMs() - started < 1500);
}

test "a helper that floods its output is killed at the deadline" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var sh = try Shell.initBare(testing.allocator);
    defer sh.deinit();
    try sh.setEnv("PATH", "/usr/bin:/bin");
    const started = nowMs();
    const out = try runList(&sh, arena, &.{ "/bin/sh", "-c", "trap '' PIPE; while :; do echo xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx 2>/dev/null; done" }, 300);
    try testing.expect(out == null);
    try testing.expect(nowMs() - started < 1500);
}

test "build.zig steps are scanned without running it" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const steps = try scanBuildSteps(arena,
        \\const std = @import("std");
        \\pub fn build(b: *std.Build) void {
        \\    // b.step("commented", "no");
        \\    const t = b.step("test", "Run unit tests");
        \\    const x = b.step(
        \\        "check",
        \\        "Format \"and\" test",
        \\    );
        \\    const s = "b.step(\"inside\", \"string\")";
        \\    _ = b.step("bare", name_var);
        \\    _ = t; _ = x; _ = s;
        \\}
        \\
    );
    try testing.expectEqual(@as(usize, 3), steps.len);
    try testing.expectEqualStrings("test", steps[0].name);
    try testing.expectEqualStrings("Run unit tests", steps[0].description);
    try testing.expectEqualStrings("check", steps[1].name);
    try testing.expectEqualStrings("Format \"and\" test", steps[1].description);
    try testing.expectEqualStrings("bare", steps[2].name);
    try testing.expectEqualStrings("", steps[2].description);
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

test "the steps follow workspace_exec on every call" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "execmode");
    try fixture(arena, root, "build.zig",
        \\pub fn build(b: *std.Build) void {
        \\    _ = b.step("sparkle", "Make it shine");
        \\}
        \\
    );
    // A fake `zig` on PATH lists a second step the text scan cannot see, so
    // the two modes are told apart without running a real build.zig.
    const bin = try scratch(arena, "execbin");
    defer removeTree(arena, bin);
    try fixture(arena, bin, "zig", "#!/bin/sh\necho '  sparkle   Make it shine'\necho '  glow   Extra'\n");
    const zig_path = try std.fmt.allocPrintSentinel(arena, "{s}/zig", .{bin}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(linux.AT.FDCWD, zig_path.ptr, 0o755)));
    var sh = try shellAt(root);
    defer sh.deinit();
    defer reset();
    try sh.setEnv("PATH", bin);

    try testing.expectEqual(@as(usize, 1), (try zigSteps(&sh)).len);
    sh.config.workspace_exec = true;
    try testing.expectEqual(@as(usize, 2), (try zigSteps(&sh)).len);
    sh.config.workspace_exec = false;
    try testing.expectEqual(@as(usize, 1), (try zigSteps(&sh)).len);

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

test "a failed step listing is tried again on the next call" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const root = try scratch(arena, "retry");
    try fixture(arena, root, "build.zig", "pub fn build(b: *std.Build) void { _ = b; }\n");
    var sh = try shellAt(root);
    defer sh.deinit();
    defer reset();
    sh.config.workspace_exec = true;

    // No `zig` yet: nothing to list.
    try sh.setEnv("PATH", "/nonexistent");
    try testing.expectEqual(@as(usize, 0), (try zigSteps(&sh)).len);

    // Once it exists the next call finds it, without touching build.zig.
    // The directory sits outside the project, so nothing watched changes.
    const bin = try scratch(arena, "retrybin");
    defer removeTree(arena, bin);
    try fixture(arena, bin, "zig", "#!/bin/sh\necho '  sparkle   Make it shine'\n");
    const zig_path = try std.fmt.allocPrintSentinel(arena, "{s}/zig", .{bin}, 0);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.fchmodat(linux.AT.FDCWD, zig_path.ptr, 0o755)));
    try sh.setEnv("PATH", bin);
    const steps = try zigSteps(&sh);
    try testing.expectEqual(@as(usize, 1), steps.len);
    try testing.expectEqualStrings("sparkle", steps[0].name);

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

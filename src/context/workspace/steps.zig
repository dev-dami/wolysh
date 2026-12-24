//! The steps of `zig build`, listed in the background.

const std = @import("std");
const linux = @import("../../base/os.zig").linux;
const fs = @import("../../base/fs.zig");
const proc = @import("../../base/proc.zig");
const helper_proc = @import("../../base/helper_proc.zig");
const shellmod = @import("../../shell/shell.zig");
const types = @import("types.zig");
const parse = @import("parse.zig");
const project_mod = @import("project.zig");
const fixtures = @import("fixture.zig");

const Shell = shellmod.Shell;
const Allocator = std.mem.Allocator;
const testing = std.testing;

const Named = types.Named;
const Project = types.Project;
const parseZigSteps = parse.parseZigSteps;
const scanBuildSteps = parse.scanBuildSteps;
const current = project_mod.current;
const reset = project_mod.reset;
const marker_max = project_mod.marker_max;
const joinPath = project_mod.joinPath;
const scratch = fixtures.scratch;
const fixture = fixtures.fixture;
const setMtime = fixtures.setMtime;
const removeTree = fixtures.removeTree;
const shellAt = fixtures.shellAt;
const slowZigProject = fixtures.slowZigProject;

// --- completion's questions -------------------------------------------------

/// The project's `zig build` steps for Tab, read from `build.zig` as text (it
/// is never run) unless `workspace_exec` allows `zig build -l`, and kept until
/// `build.zig` changes. Tab never waits on `zig build -l` for more than
/// `tab_wait_ms`: the listing runs in the background, the text scan answers
/// meanwhile, and a later Tab (or the next prompt, `collectSteps`) picks the
/// listing up.
pub fn zigSteps(sh: *Shell) Allocator.Error![]const Named {
    return zigStepsWithin(sh, tab_wait_ms);
}

/// `zigSteps`, waiting up to `wait_ms` for a `zig build -l` that is running.
/// The `workspace` builtin waits longer than Tab: the user asked for it.
pub fn zigStepsWithin(sh: *Shell, wait_ms: i64) Allocator.Error![]const Named {
    if (!(try current(sh)).kinds.contains(.zig)) return &.{};
    const project = &project_mod.cached.?;
    // Keyed by the mode too: toggling `workspace_exec` must not keep the
    // other mode's answer.
    if (project.steps_loaded and project.steps_exec == sh.config.workspace_exec) return project.steps;
    project.steps_loaded = false;
    project.steps = &.{};
    if (sh.config.workspace_exec) {
        if (try listingFor(sh, .list, project.root, wait_ms)) |text| {
            project.steps = try parseZigSteps(project_mod.cache_arena.?.allocator(), text);
            project.steps_exec = true;
            project.steps_loaded = true;
            return project.steps;
        }
        // Until the listing arrives, or when `zig` cannot run, the text scan
        // answers; it is not marked as this mode's answer.
        project.steps = (try scannedSteps(sh, project)) orelse &.{};
        return project.steps;
    }
    const scanned = (try scannedSteps(sh, project)) orelse return &.{};
    project.steps = scanned;
    project.steps_exec = false;
    project.steps_loaded = true;
    return scanned;
}

/// `build.zig` read as text, `b.step` calls picked out; null when it cannot
/// be read. Cached with the project, so it goes when `build.zig` changes.
fn scannedSteps(sh: *Shell, project: *Project) Allocator.Error!?[]const Named {
    if (project.scanned) |steps| return steps;
    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try joinPath(arena, project.root, "build.zig");
    const text = (fs.readRegularAlloc(arena, path, marker_max) catch null) orelse return null;
    const found = try scanBuildSteps(arena, text);
    const keep = project_mod.cache_arena.?.allocator();
    const copy = try keep.alloc(Named, found.len);
    for (found, copy) |f, *d| d.* = .{ .name = try keep.dupe(u8, f.name), .description = try keep.dupe(u8, f.description) };
    project.scanned = copy;
    return copy;
}

/// How long Tab waits for `zig build -l` before answering from the text scan.
/// A warm listing took 50-60 ms here, so 150 ms lets it land on the first Tab
/// with room for a loaded machine. That is above the 50 ms completion target
/// of benchmarks/ux_bench.py, but it is spent at most once per `build.zig`
/// change; every later Tab answers from the cache. A cold listing (5 s idle,
/// 11-45 s loaded) arrives on a later Tab instead.
pub const tab_wait_ms = 150;
/// How long the `workspace` builtin waits for a listing before printing the
/// text scan; the run goes on in the background after that.
pub const builtin_wait_ms = 10_000;
/// The hard limit on one `zig build -l`: past it the group is killed. A cold
/// compile on a loaded machine took up to 45 s. `WSH_STEPS_LIMIT_MS` (internal,
/// for the tests) overrides it.
const steps_limit_ms = 120_000;
/// How long a listing killed at the limit is left alone before the next try.
const steps_retry_backoff_ms = 30_000;
const steps_output_max = 1 << 18;

/// The `zig build` runs Tab reads in the background: the step list, and the
/// help that `zig build -<Tab>` reads its options from.
pub const ZigRun = enum {
    list,
    help,

    fn argv(self: ZigRun) []const []const u8 {
        return switch (self) {
            .list => &.{ "zig", "build", "-l" },
            .help => &.{ "zig", "build", "--help" },
        };
    }
};

/// One `ZigRun` for one `build.zig` (its root and mtime): the run while it
/// goes, then what it printed. Kept outside the project cache, so a `cd`
/// within the project or another marker's change does not lose it, and owned
/// by the shell's allocator.
const Listing = struct {
    root: []u8,
    mtime: i128,
    run: ?helper_proc.Background = null,
    text: ?[]u8 = null,
    /// After a run that failed or was killed at the limit, none starts
    /// before this time.
    retry_at: i64 = 0,
    /// Whether a Tab already waited for this run and gave up. One Tab can ask
    /// several times (`zig build -<Tab>` reads the help for the options, the
    /// hint and the list), and only the first may wait.
    tab_waited: bool = false,
};

var listings: [2]?Listing = .{ null, null };

/// The finished output of `which` for `root`, starting the run when none is
/// going and waiting up to `wait_ms` for it; null while it runs or when it
/// cannot.
fn listingFor(sh: *Shell, which: ZigRun, root: []const u8, wait_ms: i64) Allocator.Error!?[]const u8 {
    var arena_state = std.heap.ArenaAllocator.init(sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const mtime = fs.mtime(try joinPath(arena, root, "build.zig")) orelse 0;
    const slot = &listings[@intFromEnum(which)];
    if (slot.*) |*l| {
        // A forked subshell inherits the parent's run but did not start it:
        // it forgets it (`stop` leaves a run it does not own alone) and
        // starts its own.
        const foreign = if (l.run) |*run| !run.owned() else false;
        if (foreign or !std.mem.eql(u8, l.root, root) or l.mtime != mtime) stopListing(sh.gpa, slot);
    }
    if (slot.* == null) slot.* = .{ .root = try sh.gpa.dupe(u8, root), .mtime = mtime };
    const l = &slot.*.?;
    if (l.text) |text| return text;
    if (l.run == null) {
        if (nowMs() < l.retry_at) return null;
        const path = (try proc.resolve(arena, "zig", sh.pathEnv())) orelse return null;
        const envp = try sh.buildEnvp(arena);
        l.run = helper_proc.Background.start(arena, path, which.argv(), envp, limitMs(sh), steps_output_max) orelse return null;
        l.tab_waited = false;
    }
    const tab = wait_ms <= tab_wait_ms;
    try collect(sh.gpa, l, if (tab and l.tab_waited) 0 else wait_ms);
    if (tab and l.run != null) l.tab_waited = true;
    return l.text;
}

/// Polls the run for up to `wait_ms` and keeps its output once it is done.
fn collect(gpa: Allocator, l: *Listing, wait_ms: i64) Allocator.Error!void {
    const run = &(l.run orelse return);
    switch (run.poll(gpa, wait_ms)) {
        .running => return,
        // Only a clean exit is kept: a listing that failed, was killed or
        // was cut can be a partial step list. The status comes from the
        // run's supervisor (`Background.status`).
        .done => if (run.status == 0) {
            l.text = try gpa.dupe(u8, run.output.items);
        } else {
            l.retry_at = nowMs() + steps_retry_backoff_ms;
        },
        // Killed at the limit: leave it alone for a while, so a hung build
        // script costs one run, not one per Tab.
        .failed => l.retry_at = nowMs() + steps_retry_backoff_ms,
    }
    run.stop(gpa);
    l.run = null;
}

fn limitMs(sh: *Shell) i64 {
    const text = std.mem.trim(u8, sh.getEnv("WSH_STEPS_LIMIT_MS") orelse "", " ");
    const value = std.fmt.parseInt(i64, text, 10) catch return steps_limit_ms;
    return if (value > 0) value else steps_limit_ms;
}

/// `zig build --help` for the current project, run like the step list: Tab
/// waits at most `wait_ms`, then gets null and a later Tab the text. Null
/// outside a Zig project.
pub fn zigBuildHelp(sh: *Shell, wait_ms: i64) Allocator.Error!?[]const u8 {
    if (!sh.config.workspace_exec) return null;
    if (!(try current(sh)).kinds.contains(.zig)) return null;
    return listingFor(sh, .help, project_mod.cached.?.root, wait_ms);
}

/// Before each prompt: picks up a `zig build` run that finished meanwhile,
/// and kills one past its limit, without waiting.
pub fn collectSteps(sh: *Shell) void {
    for (&listings) |*slot| {
        const l = &(slot.* orelse continue);
        const run = &(l.run orelse continue);
        if (!run.owned()) continue;
        collect(sh.gpa, l, 0) catch {};
    }
}

/// Kills the `zig build` runs still going and forgets their output. The
/// interactive shell calls it when it exits and before `exec`.
pub fn stopSteps(gpa: Allocator) void {
    for (&listings) |*slot| stopListing(gpa, slot);
}

fn stopListing(gpa: Allocator, slot: *?Listing) void {
    const l = &(slot.* orelse return);
    if (l.run) |*run| run.stop(gpa);
    if (l.text) |text| gpa.free(text);
    gpa.free(l.root);
    slot.* = null;
}

fn nowMs() i64 {
    return helper_proc.monotonicMs();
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
    defer stopSteps(testing.allocator);
    try sh.setEnv("PATH", bin);

    try testing.expectEqual(@as(usize, 1), (try zigSteps(&sh)).len);
    sh.config.workspace_exec = true;
    // Waits for the fake as long as a loaded machine may need.
    try testing.expectEqual(@as(usize, 2), (try zigStepsWithin(&sh, 5000)).len);
    sh.config.workspace_exec = false;
    try testing.expectEqual(@as(usize, 1), (try zigSteps(&sh)).len);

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
    defer stopSteps(testing.allocator);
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
    const steps = try zigStepsWithin(&sh, 5000);
    try testing.expectEqual(@as(usize, 1), steps.len);
    try testing.expectEqualStrings("sparkle", steps[0].name);

    removeTree(arena, root);
}

test "a slow zig build -l does not hold Tab; a later call gets its steps" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const p = try slowZigProject(arena, "slowlist", "sleep 1");
    defer removeTree(arena, p.bin);
    var sh = try shellAt(p.root);
    defer sh.deinit();
    defer reset();
    defer stopSteps(testing.allocator);
    sh.config.workspace_exec = true;
    try sh.setEnv("PATH", try std.fmt.allocPrint(arena, "{s}:/usr/bin:/bin", .{p.bin}));

    const started = nowMs();
    const first = try zigSteps(&sh);
    try testing.expect(nowMs() - started < 900);
    // The text scan answers meanwhile.
    try testing.expectEqual(@as(usize, 1), first.len);
    try testing.expectEqualStrings("sparkle", first[0].name);
    // Not a child `wait` or job reaping can see.
    var status: u32 = 0;
    try testing.expectEqual(linux.E.CHILD, linux.errno(linux.wait4(-1, &status, linux.W.NOHANG, null)));

    try testing.expectEqual(@as(usize, 2), (try zigStepsWithin(&sh, 5000)).len);
    try helper_proc.expectNoChildren();
    try testing.expect(listings[0].?.run == null);

    removeTree(arena, p.root);
}

test "a zig build -l that never ends is killed at the limit and not retried at once" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const p = try slowZigProject(arena, "hunglist", "sleep 30");
    defer removeTree(arena, p.bin);
    var sh = try shellAt(p.root);
    defer sh.deinit();
    defer reset();
    defer stopSteps(testing.allocator);
    sh.config.workspace_exec = true;
    try sh.setEnv("PATH", try std.fmt.allocPrint(arena, "{s}:/usr/bin:/bin", .{p.bin}));
    try sh.setEnv("WSH_STEPS_LIMIT_MS", "300");

    try testing.expectEqual(@as(usize, 1), (try zigSteps(&sh)).len);
    const leader = listings[0].?.run.?.pid;
    const started = nowMs();
    try testing.expectEqual(@as(usize, 1), (try zigStepsWithin(&sh, 5000)).len);
    try testing.expect(nowMs() - started < 1500);
    // Killed and reaped; the backoff keeps the next call from starting another.
    try testing.expect(listings[0].?.run == null);
    try testing.expect(listings[0].?.retry_at > nowMs());
    try helper_proc.expectGone(leader);
    try helper_proc.expectNoChildren();
    _ = try zigSteps(&sh);
    try testing.expect(listings[0].?.run == null);

    removeTree(arena, p.root);
}

test "zig build --help for Tab runs in the background like the step list" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const p = try slowZigProject(arena, "slowhelp", "sleep 1");
    defer removeTree(arena, p.bin);
    var sh = try shellAt(p.root);
    defer sh.deinit();
    defer reset();
    defer stopSteps(testing.allocator);
    try sh.setEnv("PATH", try std.fmt.allocPrint(arena, "{s}:/usr/bin:/bin", .{p.bin}));

    // Never without workspace_exec.
    try testing.expect((try zigBuildHelp(&sh, tab_wait_ms)) == null);
    try testing.expect(listings[1] == null);
    sh.config.workspace_exec = true;
    const started = nowMs();
    try testing.expect((try zigBuildHelp(&sh, tab_wait_ms)) == null);
    try testing.expect(nowMs() - started < 900);
    try helper_proc.expectNoChildren();
    // One Tab asks again for the hint and the list: only the first waited.
    const again = nowMs();
    try testing.expect((try zigBuildHelp(&sh, tab_wait_ms)) == null);
    try testing.expect(nowMs() - again < tab_wait_ms / 2);
    const text = (try zigBuildHelp(&sh, 5000)) orelse return error.NoHelp;
    try testing.expect(std.mem.indexOf(u8, text, "glow") != null);

    removeTree(arena, p.root);
}

test "a changed build.zig drops the old listing and its run" {
    var state = std.heap.ArenaAllocator.init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const p = try slowZigProject(arena, "changedlist", "sleep 30");
    defer removeTree(arena, p.bin);
    var sh = try shellAt(p.root);
    defer sh.deinit();
    defer reset();
    defer stopSteps(testing.allocator);
    sh.config.workspace_exec = true;
    try sh.setEnv("PATH", try std.fmt.allocPrint(arena, "{s}:/usr/bin:/bin", .{p.bin}));

    _ = try zigSteps(&sh);
    const leader = listings[0].?.run.?.pid;
    try setMtime(arena, try std.fmt.allocPrint(arena, "{s}/build.zig", .{p.root}), 1_000_000_000);
    _ = try zigSteps(&sh);
    try helper_proc.expectGone(leader);
    try testing.expect(listings[0].?.run.?.pid != leader);
    stopSteps(testing.allocator);
    try helper_proc.expectNoChildren();

    removeTree(arena, p.root);
}

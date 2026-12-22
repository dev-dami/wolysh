//! `wsh update`: replaces this binary with the latest release from GitHub.
//!
//! The release list comes from the GitHub API (or `WSH_UPDATE_URL`, which
//! tests point at a local file). The archive and its `.sha256` file are
//! fetched with curl (or wget), the checksum is checked here, the new `wsh`
//! must report the release's version, and only then does one `rename`
//! put it in place of the running binary. Any failure leaves the installed
//! binary as it was.

const std = @import("std");
const builtin = @import("builtin");
const build_options = @import("build_options");
const os = @import("os.zig");
const linux = os.linux;
const fs = @import("fs.zig");
const sys = @import("sys.zig");
const proc = @import("proc.zig");
const state = @import("agent/state.zig");

const Allocator = std.mem.Allocator;
const Envp = [*:null]const ?[*:0]const u8;

const default_url = "https://api.github.com/repos/dev-dami/wolysh/releases/latest";
const output_max = 64 << 20;

/// The end of this platform's archive name, null when none is published.
const release_platform: ?[]const u8 = switch (builtin.os.tag) {
    .linux => if (builtin.cpu.arch == .x86_64) "linux-x86_64" else null,
    .macos => switch (builtin.cpu.arch) {
        .aarch64 => "macos-arm64",
        .x86_64 => "macos-x86_64",
        else => null,
    },
    else => null,
};

const usage =
    \\usage: wsh update [--check] [--force]
    \\
    \\Replaces this wsh with the latest release from GitHub.
    \\
    \\  --check   only report the installed and the latest version
    \\  --force   install the latest release even if it is not newer
    \\
;

pub fn main(gpa: Allocator, args: []const [:0]const u8, envp: Envp) u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var check = false;
    var force = false;
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "--check")) {
            check = true;
        } else if (std.mem.eql(u8, arg, "--force")) {
            force = true;
        } else if (std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help")) {
            sys.writeStr(1, usage);
            return 0;
        } else {
            sys.writeStr(2, usage);
            return 2;
        }
    }
    return run(arena, envp, check, force) catch |err| switch (err) {
        error.OutOfMemory => fail("out of memory"),
    };
}

fn fail(message: []const u8) u8 {
    sys.writeStr(2, "wsh: update: ");
    sys.writeStr(2, message);
    sys.writeStr(2, "\n");
    return 1;
}

fn say(arena: Allocator, comptime format: []const u8, args: anytype) void {
    sys.writeStr(1, std.fmt.allocPrint(arena, format ++ "\n", args) catch return);
}

fn run(arena: Allocator, envp: Envp, check: bool, force: bool) Allocator.Error!u8 {
    const platform = release_platform orelse {
        return fail("no release is built for this platform; build it from source");
    };
    const path_env = state.envLookup(envp, "PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    const fetcher = try Fetcher.find(arena, path_env) orelse return fail("needs curl or wget on PATH");

    const url = state.envLookup(envp, "WSH_UPDATE_URL") orelse default_url;
    const listing = fetcher.text(arena, envp, url) orelse return fail("cannot read the latest release from GitHub");
    const release = try parseRelease(arena, listing) orelse return fail("unexpected answer from GitHub");

    const current = build_options.version;
    const latest = std.mem.trimStart(u8, release.tag, "v");
    say(arena, "installed: {s}\nlatest:    {s}", .{ current, latest });
    const newer = compareVersions(latest, current) == .gt;
    if (check) {
        say(arena, "{s}", .{if (newer) "an update is available: run `wsh update`" else "wsh is up to date"});
        return 0;
    }
    if (!newer and !force) {
        say(arena, "wsh is up to date", .{});
        return 0;
    }

    const archive_name = try std.fmt.allocPrint(arena, "wolysh-{s}-{s}", .{ release.tag, platform });
    const archive_file = try std.mem.concat(arena, u8, &.{ archive_name, ".tar.gz" });
    const sum_file = try std.mem.concat(arena, u8, &.{ archive_file, ".sha256" });
    const archive_url = release.asset(archive_file) orelse return fail("the release has no " ++ (release_platform orelse "") ++ " archive");
    const sum_url = release.asset(sum_file) orelse return fail("the release has no checksum file");

    // The new binary is staged next to the installed one, so the final
    // rename stays on one file system and is atomic.
    var exe_buf: [linux.PATH_MAX]u8 = undefined;
    const exe = os.selfExe(&exe_buf) orelse return fail("cannot find this binary");
    const dir = std.fs.path.dirname(exe) orelse "/";
    const dir_z = try arena.dupeZ(u8, dir);
    if (linux.errno(linux.access(dir_z.ptr, linux.W_OK)) != .SUCCESS) {
        const message = try std.fmt.allocPrint(arena, "cannot write {s}; run `sudo wsh update` or reinstall by hand", .{dir});
        return fail(message);
    }
    const stage = try std.fmt.allocPrint(arena, "{s}/.wsh-update-{d}", .{ dir, sys.getpid() });
    const stage_z = try arena.dupeZ(u8, stage);
    if (linux.errno(linux.mkdir(stage_z.ptr, 0o700)) != .SUCCESS) return fail("cannot create a staging directory");
    defer removeTree(arena, stage);

    const archive_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ stage, archive_file });
    const sum_path = try std.fmt.allocPrint(arena, "{s}/{s}", .{ stage, sum_file });
    say(arena, "downloading {s}", .{archive_file});
    if (!fetcher.file(arena, envp, archive_url, archive_path)) return fail("download failed");
    if (!fetcher.file(arena, envp, sum_url, sum_path)) return fail("checksum download failed");

    const archive = (fs.readFileAlloc(arena, try arena.dupeZ(u8, archive_path), output_max) catch null) orelse return fail("cannot read the archive");
    const sum_text = (fs.readFileAlloc(arena, try arena.dupeZ(u8, sum_path), 4096) catch null) orelse return fail("cannot read the checksum file");
    if (!checksumMatches(archive, sum_text)) return fail("checksum mismatch; nothing was changed");

    const member = try std.fmt.allocPrint(arena, "{s}/wsh", .{archive_name});
    const tar = (proc.resolve(arena, "tar", path_env) catch null) orelse return fail("needs tar on PATH");
    if (runQuiet(arena, envp, &.{ tar, "-xzf", archive_path, "-C", stage, member }, null) != 0) return fail("cannot unpack the archive");

    const new_binary = try std.fmt.allocPrint(arena, "{s}/{s}", .{ stage, member });
    const new_z = try arena.dupeZ(u8, new_binary);
    if (!fs.isExecutable(new_z)) return fail("the archive holds no runnable wsh");
    var reported: std.ArrayList(u8) = .empty;
    _ = runQuiet(arena, envp, &.{ new_binary, "--version" }, &reported);
    const expected = try std.fmt.allocPrint(arena, "wolysh {s}", .{latest});
    if (!std.mem.eql(u8, std.mem.trim(u8, reported.items, " \n"), expected)) return fail("the new binary does not report the release version; nothing was changed");

    const exe_z = try arena.dupeZ(u8, exe);
    if (linux.errno(linux.rename(new_z.ptr, exe_z.ptr)) != .SUCCESS) return fail("cannot replace the binary; nothing was changed");
    say(arena, "updated {s} to {s}: {s}", .{ current, latest, exe });
    return 0;
}

pub const Release = struct {
    tag: []const u8,
    names: []const []const u8,
    urls: []const []const u8,

    fn asset(self: Release, name: []const u8) ?[]const u8 {
        for (self.names, self.urls) |asset_name, url| {
            if (std.mem.eql(u8, asset_name, name)) return url;
        }
        return null;
    }
};

/// The tag and the asset download URLs of a GitHub release object.
pub fn parseRelease(arena: Allocator, text: []const u8) Allocator.Error!?Release {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return null;
    const root = switch (parsed) {
        .object => |object| object,
        else => return null,
    };
    const tag = switch (root.get("tag_name") orelse return null) {
        .string => |t| t,
        else => return null,
    };
    var names: std.ArrayList([]const u8) = .empty;
    var urls: std.ArrayList([]const u8) = .empty;
    if (root.get("assets")) |assets| if (assets == .array) {
        for (assets.array.items) |item| {
            if (item != .object) continue;
            const name = item.object.get("name") orelse continue;
            const url = item.object.get("browser_download_url") orelse continue;
            if (name != .string or url != .string) continue;
            try names.append(arena, name.string);
            try urls.append(arena, url.string);
        }
    };
    return .{ .tag = tag, .names = names.items, .urls = urls.items };
}

/// Compares dotted version numbers (`0.10.0` is newer than `0.9.2`). A
/// part that is not a number counts as zero.
pub fn compareVersions(a: []const u8, b: []const u8) std.math.Order {
    var left = std.mem.splitScalar(u8, a, '.');
    var right = std.mem.splitScalar(u8, b, '.');
    while (true) {
        const l = left.next();
        const r = right.next();
        if (l == null and r == null) return .eq;
        const x = std.fmt.parseInt(u64, l orelse "0", 10) catch 0;
        const y = std.fmt.parseInt(u64, r orelse "0", 10) catch 0;
        if (x != y) return std.math.order(x, y);
    }
}

/// Whether the first field of a `sha256sum` line is the SHA-256 of `data`.
pub fn checksumMatches(data: []const u8, sum_text: []const u8) bool {
    var fields = std.mem.tokenizeAny(u8, sum_text, " \t\r\n");
    const wanted = fields.next() orelse return false;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(data, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    return std.ascii.eqlIgnoreCase(wanted, &hex);
}

const Fetcher = struct {
    path: []const u8,
    curl: bool,

    fn find(arena: Allocator, path_env: []const u8) Allocator.Error!?Fetcher {
        if (proc.resolve(arena, "curl", path_env) catch null) |path| return .{ .path = path, .curl = true };
        if (proc.resolve(arena, "wget", path_env) catch null) |path| return .{ .path = path, .curl = false };
        return null;
    }

    fn text(self: Fetcher, arena: Allocator, envp: Envp, url: []const u8) ?[]const u8 {
        var out: std.ArrayList(u8) = .empty;
        const argv: []const []const u8 = if (self.curl)
            &.{ self.path, "-fsSL", "-H", "Accept: application/vnd.github+json", url }
        else
            &.{ self.path, "-qO-", url };
        if (runQuiet(arena, envp, argv, &out) != 0) return null;
        return out.items;
    }

    fn file(self: Fetcher, arena: Allocator, envp: Envp, url: []const u8, dest: []const u8) bool {
        const argv: []const []const u8 = if (self.curl)
            &.{ self.path, "-fsSL", "-o", dest, url }
        else
            &.{ self.path, "-qO", dest, url };
        return runQuiet(arena, envp, argv, null) == 0;
    }
};

/// Runs `argv` (a full path first) with stdin on /dev/null and stderr on
/// ours, collecting stdout into `out` when given. Returns the exit status.
fn runQuiet(arena: Allocator, envp: Envp, argv: []const []const u8, out: ?*std.ArrayList(u8)) u8 {
    const null_fd = sys.openRead("/dev/null") orelse return 1;
    defer sys.closeFd(null_fd);
    var fds: [2]i32 = .{ -1, -1 };
    if (out != null and linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return 1;
    const exec = arena.create(proc.Exec) catch return 1;
    exec.* = .{
        .path = (arena.dupeZ(u8, argv[0]) catch return 1).ptr,
        .argv = proc.buildArgv(arena, argv) catch return 1,
        .envp = envp,
    };
    const stage = proc.Stage{ .exec = exec, .stdio = .{ .in = null_fd, .out = if (out != null) fds[1] else 1, .err = 2 } };
    const launched = proc.launch(arena, &.{stage}, .{ .new_group = false }) catch {
        if (out != null) {
            sys.closeFd(fds[0]);
            sys.closeFd(fds[1]);
        }
        return 1;
    };
    if (out) |list| {
        sys.closeFd(fds[1]);
        var buf: [8192]u8 = undefined;
        while (sys.readSome(fds[0], &buf)) |n| {
            if (n == 0 or list.items.len + n > output_max) break;
            list.appendSlice(arena, buf[0..n]) catch break;
        }
        sys.closeFd(fds[0]);
    }
    const status = proc.waitPid(launched.pids[0], 0) orelse return 1;
    return status.exitCode();
}

/// Removes the staging directory and what the update left in it.
fn removeTree(arena: Allocator, path: []const u8) void {
    const z = arena.dupeZ(u8, path) catch return;
    if (fs.openDir(z)) |dir_handle| {
        var dir = dir_handle;
        defer dir.close();
        while (dir.next()) |entry| {
            if (std.mem.eql(u8, entry.name, ".") or std.mem.eql(u8, entry.name, "..")) continue;
            const child = std.fmt.allocPrint(arena, "{s}/{s}", .{ path, entry.name }) catch continue;
            if (entry.kind == .dir) {
                removeTree(arena, child);
            } else {
                _ = fs.removeFile(arena.dupeZ(u8, child) catch continue);
            }
        }
    }
    _ = linux.rmdir(z.ptr);
}

const testing = std.testing;

test "versions compare by number" {
    try testing.expectEqual(std.math.Order.gt, compareVersions("0.10.0", "0.9.2"));
    try testing.expectEqual(std.math.Order.eq, compareVersions("0.7.0", "0.7"));
    try testing.expectEqual(std.math.Order.lt, compareVersions("0.6.0", "0.7.0"));
}

test "a release lists its tag and asset URLs" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const release = (try parseRelease(arena_state.allocator(),
        \\{"tag_name":"v0.8.0","assets":[{"name":"a.tar.gz","browser_download_url":"https://x/a.tar.gz"}]}
    )).?;
    try testing.expectEqualStrings("v0.8.0", release.tag);
    try testing.expectEqualStrings("https://x/a.tar.gz", release.asset("a.tar.gz").?);
    try testing.expect(release.asset("b") == null);
    try testing.expect((try parseRelease(arena_state.allocator(), "not json")) == null);
}

test "checksums are compared with the sha256sum line" {
    // sha256("abc")
    const line = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  file.tar.gz\n";
    try testing.expect(checksumMatches("abc", line));
    try testing.expect(!checksumMatches("abd", line));
    try testing.expect(!checksumMatches("abc", ""));
}

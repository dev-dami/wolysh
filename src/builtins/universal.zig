//! `universal` (variables that persist and are shared between shells) and
//! `path` (`add`, `remove` and `list` for PATH, persisting through the
//! universal variable `wsh_user_paths`). The store is `src/shell/universal.zig`.

const std = @import("std");
const validName = @import("../base/names.zig").validName;
const Ctx = @import("../exec/builtin.zig").Ctx;
const options = @import("options.zig");
const workspace = @import("../context/workspace.zig");
const store = @import("../shell/universal.zig");
const fs = @import("../base/fs.zig");
const sort = @import("../base/sort.zig");

const Allocator = std.mem.Allocator;

const universal_usage = "wsh: universal: usage: universal [-x] NAME=VALUE | universal [-x] NAME VALUE | universal -e NAME... | universal\n";
const path_usage = "wsh: path: usage: path add [-a|--append] [--session] DIR... | path remove DIR... | path list\n";

/// `NAME='value'` with embedded single quotes as `'\''`.
fn writeQuoted(arena: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    try out.append(arena, '\'');
    for (text) |c| {
        if (c == '\'') {
            try out.appendSlice(arena, "'\\''");
        } else try out.append(arena, c);
    }
    try out.append(arena, '\'');
}

fn storeFailure(ctx: Ctx, name: []const u8, err: store.StoreError) u8 {
    switch (err) {
        // Ctrl-C during the lock wait: quiet, with the status of an
        // interrupted command.
        error.Interrupted => return 130,
        error.LockUnavailable => {
            var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
            defer arena_state.deinit();
            ctx.errFmt("wsh: universal: {s}; {s} not changed\n", .{ store.lockFailure(arena_state.allocator()), name });
        },
        error.StoreTooLarge => ctx.errFmt("wsh: universal: the store would be too large (over 8 MiB); left untouched, {s} not changed\n", .{name}),
        error.ReadonlyVariable => ctx.errFmt("wsh: universal: {s}: readonly variable\n", .{name}),
        error.CannotWrite => ctx.errFmt("wsh: universal: cannot write the store for {s}\n", .{name}),
        error.StoreBusy => ctx.errFmt("wsh: universal: the store is locked by another shell; {s} not changed\n", .{name}),
        error.StoreUnreadable => ctx.errFmt("wsh: universal: cannot read the store (unreadable or too large); left untouched, {s} not changed\n", .{name}),
    }
    return 1;
}

pub fn universal(ctx: Ctx) u8 {
    var parser = options.Parser.init(ctx.argv, "xe");
    var export_flag = false;
    var erase = false;
    while (true) switch (parser.next()) {
        .option => |c| if (c == 'x') {
            export_flag = true;
        } else {
            erase = true;
        },
        .end => break,
        .invalid, .missing => {
            ctx.err(universal_usage);
            return 2;
        },
    };
    const args = parser.rest();

    if (erase) {
        if (args.len == 0 or export_flag) {
            ctx.err(universal_usage);
            return 2;
        }
        var status: u8 = 0;
        for (args) |name| {
            if (!validName(name)) {
                ctx.errFmt("wsh: universal: `{s}': not a valid identifier\n", .{name});
                status = 1;
                continue;
            }
            _ = store.erase(ctx.sh, name, true) catch |err| {
                status = storeFailure(ctx, name, err);
                // Ctrl-C ends the command: the remaining names are left alone.
                if (err == error.Interrupted) return status;
            };
        }
        return status;
    }

    if (args.len == 0) {
        if (export_flag) {
            ctx.err(universal_usage);
            return 2;
        }
        return list(ctx);
    }

    var name: []const u8 = args[0];
    var value: []const u8 = "";
    if (std.mem.indexOfScalar(u8, args[0], '=')) |at| {
        if (args.len != 1) {
            ctx.err(universal_usage);
            return 2;
        }
        name = args[0][0..at];
        value = args[0][at + 1 ..];
    } else if (args.len == 2) {
        value = args[1];
    } else if (args.len > 2) {
        ctx.err(universal_usage);
        return 2;
    }
    if (!validName(name)) {
        ctx.errFmt("wsh: universal: `{s}': not a valid identifier\n", .{name});
        return 1;
    }
    store.set(ctx.sh, name, value, if (export_flag) true else null, true) catch |err| return storeFailure(ctx, name, err);
    return 0;
}

/// Every stored variable as a line that sets it again.
fn list(ctx: Ctx) u8 {
    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const entries = store.readEntries(ctx.sh, arena) catch return 1;
    sort.stable(store.Entry, arena, entries, struct {
        fn less(a: store.Entry, b: store.Entry) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less) catch return 1;
    var out: std.ArrayList(u8) = .empty;
    for (entries) |e| {
        out.appendSlice(arena, if (e.exported) "universal -x " else "universal ") catch return 1;
        out.appendSlice(arena, e.name) catch return 1;
        out.append(arena, '=') catch return 1;
        writeQuoted(arena, &out, e.value) catch return 1;
        out.append(arena, '\n') catch return 1;
    }
    ctx.out(out.items);
    return 0;
}

// --- path --------------------------------------------------------------------

/// `dir` made absolute against the working directory, without a trailing
/// slash. Null for a directory that cannot sit in a colon list.
fn normalise(ctx: Ctx, arena: Allocator, dir: []const u8) ?[]const u8 {
    if (dir.len == 0 or std.mem.indexOfScalar(u8, dir, ':') != null) return null;
    var text = dir;
    while (text.len > 1 and text[text.len - 1] == '/') text = text[0 .. text.len - 1];
    if (text[0] == '/') return text;
    if (std.mem.eql(u8, text, ".")) return ctx.sh.cwd;
    const trimmed = if (std.mem.startsWith(u8, text, "./")) text[2..] else text;
    return std.fmt.allocPrint(arena, "{s}/{s}", .{ if (std.mem.eql(u8, ctx.sh.cwd, "/")) "" else ctx.sh.cwd, trimmed }) catch null;
}

fn isDir(arena: Allocator, dir: []const u8) bool {
    const z = arena.dupeZ(u8, dir) catch return false;
    return fs.isDir(z);
}

fn inList(list_items: []const []const u8, item: []const u8) bool {
    for (list_items) |x| if (std.mem.eql(u8, x, item)) return true;
    return false;
}

/// The stored `wsh_user_paths`, as a list.
fn storedPaths(ctx: Ctx, arena: Allocator) store.ReadError![]const []const u8 {
    for (try store.readEntries(ctx.sh, arena)) |e| {
        if (std.mem.eql(u8, e.name, store.user_paths_name)) return store.splitList(arena, e.value);
    }
    return &.{};
}

fn saveStoredPaths(ctx: Ctx, arena: Allocator, dirs: []const []const u8) bool {
    if (dirs.len == 0) {
        _ = store.erase(ctx.sh, store.user_paths_name, false) catch return false;
        return true;
    }
    const text = store.joinList(arena, dirs) catch return false;
    store.set(ctx.sh, store.user_paths_name, text, false, false) catch return false;
    return true;
}

/// Takes the store lock for a read-change-write of the stored path list, or
/// says why it cannot. Session-only changes never call this.
fn lockStore(ctx: Ctx, arena: Allocator) ?store.Lock {
    return store.acquire(ctx.sh, arena) catch |err| {
        switch (err) {
            error.StoreBusy => ctx.err("wsh: path: the store is locked by another shell; nothing changed\n"),
            error.LockUnavailable => ctx.errFmt("wsh: path: {s}; nothing changed\n", .{store.lockFailure(arena)}),
            error.Interrupted => {},
        }
        return null;
    };
}

pub fn path(ctx: Ctx) u8 {
    const sub = ctx.arg(1) orelse {
        ctx.err(path_usage);
        return 2;
    };
    var arena_state = std.heap.ArenaAllocator.init(ctx.sh.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    if (std.mem.eql(u8, sub, "add")) return pathAdd(ctx, arena);
    if (std.mem.eql(u8, sub, "remove")) return pathRemove(ctx, arena);
    if (std.mem.eql(u8, sub, "list") and ctx.argv.len == 2) return pathList(ctx, arena);
    ctx.err(path_usage);
    return 2;
}

fn pathAdd(ctx: Ctx, arena: Allocator) u8 {
    var append = false;
    var session = false;
    var i: usize = 2;
    while (i < ctx.argv.len) : (i += 1) {
        const word = ctx.argv[i];
        if (std.mem.eql(u8, word, "-a") or std.mem.eql(u8, word, "--append")) {
            append = true;
        } else if (std.mem.eql(u8, word, "--session")) {
            session = true;
        } else if (std.mem.eql(u8, word, "--")) {
            i += 1;
            break;
        } else if (word.len > 1 and word[0] == '-') {
            ctx.err(path_usage);
            return 2;
        } else break;
    }
    const dirs = ctx.argv[i..];
    if (dirs.len == 0) {
        ctx.err(path_usage);
        return 2;
    }

    // Diagnostics are written only after the store lock is released: a
    // stalled stderr reader would otherwise keep the lock held and make
    // every other shell fail with StoreBusy.
    var diags: std.ArrayList(u8) = .empty;
    const status = pathAddLocked(ctx, arena, append, session, dirs, &diags);
    if (diags.items.len > 0) ctx.err(diags.items);
    return status;
}

fn pathAddLocked(ctx: Ctx, arena: Allocator, append: bool, session: bool, dirs: []const []const u8, diags: *std.ArrayList(u8)) u8 {
    // A persistent change reads the stored list, so take the lock and catch
    // up with other shells' changes first: PATH is then built from what the
    // store holds now, and no change made elsewhere is overwritten.
    const lock: ?store.Lock = if (session) null else (lockStore(ctx, arena) orelse return 1);
    defer if (lock) |l| l.release();
    if (!session) store.resyncIfLoaded(ctx.sh);
    var current = store.splitPath(arena, ctx.sh.pathEnv()) catch return 1;
    // A virtualenv's `bin` is on PATH only until the user leaves the project,
    // so adding it is not a repeat: it becomes the user's own entry.
    const temporary = arena.dupe(u8, workspace.temporaryPathEntry()) catch return 1;
    var added: std.ArrayList([]const u8) = .empty;
    var status: u8 = 0;
    for (dirs) |raw| {
        const dir = normalise(ctx, arena, raw) orelse {
            diags.print(arena, "wsh: path: `{s}': not a usable directory name\n", .{raw}) catch {};
            status = 1;
            continue;
        };
        const taken_over = temporary.len > 0 and std.mem.eql(u8, dir, temporary);
        if ((inList(current, dir) and !taken_over) or inList(added.items, dir)) continue;
        if (!isDir(arena, dir)) diags.print(arena, "wsh: path: warning: {s}: no such directory\n", .{dir}) catch {};
        added.append(arena, dir) catch return 1;
    }
    if (added.items.len == 0) return status;
    const takes_over = temporary.len > 0 and inList(added.items, temporary);
    if (takes_over) {
        var rest: std.ArrayList([]const u8) = .empty;
        for (current) |d| if (!std.mem.eql(u8, d, temporary)) rest.append(arena, d) catch return 1;
        current = rest.items;
    }

    const merged = if (append) std.mem.concat(arena, []const u8, &.{ current, added.items }) else std.mem.concat(arena, []const u8, &.{ added.items, current });
    const joined = store.joinList(arena, merged catch return 1) catch return 1;
    if (session) {
        ctx.sh.setEnv("PATH", joined) catch return 1;
        if (takes_over) workspace.keepTemporaryPathEntry();
        return status;
    }

    // PATH changes only once the store write has succeeded, so a lock or
    // storage failure leaves it as it was and a retry is not seen as
    // "already present". The list is read, changed and stored back: hold the store lock across
    // all of it so a concurrent shell's change is not lost.
    const stored = storedPaths(ctx, arena) catch return 1;
    var keep: std.ArrayList([]const u8) = .empty;
    if (!append) keep.appendSlice(arena, added.items) catch return 1;
    for (stored) |d| if (!inList(added.items, d)) keep.append(arena, d) catch return 1;
    if (append) keep.appendSlice(arena, added.items) catch return 1;
    if (!saveStoredPaths(ctx, arena, keep.items)) {
        diags.appendSlice(arena, "wsh: path: cannot save wsh_user_paths\n") catch {};
        return 1;
    }
    ctx.sh.setEnv("PATH", joined) catch return 1;
    if (takes_over) workspace.keepTemporaryPathEntry();
    return status;
}

fn pathRemove(ctx: Ctx, arena: Allocator) u8 {
    var dirs = ctx.argv[2..];
    if (dirs.len > 0 and std.mem.eql(u8, dirs[0], "--")) dirs = dirs[1..];
    if (dirs.len == 0) {
        ctx.err(path_usage);
        return 2;
    }
    // As in `path add`: diagnostics wait until the store lock is released.
    var diags: std.ArrayList(u8) = .empty;
    const status = pathRemoveLocked(ctx, arena, dirs, &diags);
    if (diags.items.len > 0) ctx.err(diags.items);
    return status;
}

fn pathRemoveLocked(ctx: Ctx, arena: Allocator, dirs: []const []const u8, diags: *std.ArrayList(u8)) u8 {
    const lock = lockStore(ctx, arena) orelse return 1;
    defer lock.release();
    store.resyncIfLoaded(ctx.sh);
    var current: std.ArrayList([]const u8) = .empty;
    current.appendSlice(arena, store.splitPath(arena, ctx.sh.pathEnv()) catch return 1) catch return 1;
    var stored: std.ArrayList([]const u8) = .empty;
    stored.appendSlice(arena, storedPaths(ctx, arena) catch return 1) catch return 1;
    var stored_changed = false;
    var status: u8 = 0;
    for (dirs) |raw| {
        const dir = normalise(ctx, arena, raw) orelse raw;
        var found = false;
        found = dropAll(&current, dir) or found;
        found = dropAll(&current, raw) or found;
        // Both run: `dir` and `raw` can name different stored entries.
        const dropped_dir = dropAll(&stored, dir);
        const dropped_raw = dropAll(&stored, raw);
        if (dropped_dir or dropped_raw) {
            found = true;
            stored_changed = true;
        }
        if (!found) {
            diags.print(arena, "wsh: path: {s}: not in PATH\n", .{dir}) catch {};
            status = 1;
        }
    }
    const joined = store.joinList(arena, current.items) catch return 1;
    if (stored_changed and !saveStoredPaths(ctx, arena, stored.items)) {
        diags.appendSlice(arena, "wsh: path: cannot save wsh_user_paths\n") catch {};
        return 1;
    }
    ctx.sh.setEnv("PATH", joined) catch return 1;
    return status;
}

/// Removes every `item` from `list_items`; true when there was one.
fn dropAll(list_items: *std.ArrayList([]const u8), item: []const u8) bool {
    var found = false;
    var w: usize = 0;
    for (list_items.items) |x| {
        if (std.mem.eql(u8, x, item)) {
            found = true;
            continue;
        }
        list_items.items[w] = x;
        w += 1;
    }
    list_items.shrinkRetainingCapacity(w);
    return found;
}

fn pathList(ctx: Ctx, arena: Allocator) u8 {
    var out: std.ArrayList(u8) = .empty;
    var seen: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, ctx.sh.pathEnv(), ':');
    var n: usize = 0;
    while (it.next()) |part| {
        n += 1;
        // An empty entry means the working directory, as in Bash.
        const shown = if (part.len == 0) "." else part;
        out.print(arena, "{d:>3}  {s}", .{ n, shown }) catch return 1;
        if (!isDir(arena, shown)) out.appendSlice(arena, "  (missing)") catch return 1;
        if (inList(seen.items, part)) out.appendSlice(arena, "  (duplicate)") catch return 1;
        seen.append(arena, part) catch return 1;
        out.append(arena, '\n') catch return 1;
    }
    ctx.out(out.items);
    return 0;
}

test "path add prepends, appends and skips duplicates" {
    var sh = try @import("../shell/shell.zig").Shell.initBare(std.testing.allocator);
    defer sh.deinit();
    try sh.setEnv("PATH", "/usr/bin:/bin");
    const none = [_][]const u8{ "path", "add", "--session", "/x", "/usr/bin", "/y" };
    try std.testing.expectEqual(@as(u8, 0), path(Ctx{ .sh = &sh, .argv = &none, .stderr = -1 }));
    try std.testing.expectEqualStrings("/x:/y:/usr/bin:/bin", sh.getEnv("PATH").?);
    const app = [_][]const u8{ "path", "add", "--session", "-a", "/z", "/x" };
    try std.testing.expectEqual(@as(u8, 0), path(Ctx{ .sh = &sh, .argv = &app, .stderr = -1 }));
    try std.testing.expectEqualStrings("/x:/y:/usr/bin:/bin:/z", sh.getEnv("PATH").?);
    const rm = [_][]const u8{ "path", "remove", "/y", "/z" };
    try std.testing.expectEqual(@as(u8, 0), path(Ctx{ .sh = &sh, .argv = &rm, .stderr = -1 }));
    try std.testing.expectEqualStrings("/x:/usr/bin:/bin", sh.getEnv("PATH").?);
    const gone = [_][]const u8{ "path", "remove", "/nope" };
    try std.testing.expectEqual(@as(u8, 1), path(Ctx{ .sh = &sh, .argv = &gone, .stderr = -1 }));
    const bad = [_][]const u8{ "path", "frob" };
    try std.testing.expectEqual(@as(u8, 2), path(Ctx{ .sh = &sh, .argv = &bad, .stderr = -1 }));
}

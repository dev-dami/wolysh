//! Reads the manifests that name a project's scripts, targets and members.

const std = @import("std");
const types = @import("types.zig");
const sort = @import("../../base/sort.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

const Named = types.Named;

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
    try sortNamed(arena, out.items);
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
        // Copied: the cache holds these past the listing text, which
        // `stopSteps` frees.
        try out.append(arena, .{ .name = try arena.dupe(u8, name), .description = rest });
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

pub fn sortNamed(gpa: Allocator, items: []Named) Allocator.Error!void {
    try sort.stable(Named, gpa, items, struct {
        fn lessThan(a: Named, b: Named) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);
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

test "step names outlive the listing text they were parsed from" {
    var cache = std.heap.ArenaAllocator.init(testing.allocator);
    defer cache.deinit();
    const text = try testing.allocator.dupe(u8, "  install (default)   Copy build artifacts\n  test   Run unit tests\n");
    const steps = try parseZigSteps(cache.allocator(), text);
    // `stopSteps` frees the listing while the cached steps stay in use.
    @memset(text, 'X');
    testing.allocator.free(text);
    try testing.expectEqualStrings("install", steps[0].name);
    try testing.expectEqualStrings("test", steps[1].name);
}

//! Describes the project in a few lines, for people and agents.

const std = @import("std");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

const Named = types.Named;
const Kind = types.Kind;
const Project = types.Project;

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
        try textLine(arena, &out, "node", project.name orelse "package.json");
        try namesLine(arena, &out, "scripts", project.scripts);
    }
    if (project.kinds.contains(.cargo)) {
        try textLine(arena, &out, "cargo", project.cargo_name orelse "Cargo.toml");
        try namesLine(arena, &out, "members", project.members);
        try namesLine(arena, &out, "bins", project.bins);
    }
    if (project.kinds.contains(.zig)) {
        if (project.steps.len > 0) {
            try namesLine(arena, &out, "zig steps", project.steps);
        } else try out.appendSlice(arena, "  zig: build.zig\n");
    }
    if (project.kinds.contains(.make)) try namesLine(arena, &out, "make", project.targets);
    if (project.kinds.contains(.compose)) try namesLine(arena, &out, "compose", project.services);
    try namesLine(arena, &out, "python", project.python_files);
    if (project.venv) |venv| try textLine(arena, &out, "venv", venv);
    return out.items;
}

/// `  label: text`, always.
fn textLine(arena: Allocator, out: *std.ArrayList(u8), label: []const u8, text: []const u8) Allocator.Error!void {
    try out.appendSlice(arena, "  ");
    try out.appendSlice(arena, label);
    try out.appendSlice(arena, ": ");
    try out.appendSlice(arena, text);
    try out.append(arena, '\n');
}

/// `  label: name name ...`, left out when there are no names.
fn namesLine(arena: Allocator, out: *std.ArrayList(u8), label: []const u8, entries: []const Named) Allocator.Error!void {
    if (entries.len == 0) return;
    try out.appendSlice(arena, "  ");
    try out.appendSlice(arena, label);
    try out.appendSlice(arena, ": ");
    for (entries, 0..) |entry, index| {
        if (index > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, entry.name);
    }
    try out.append(arena, '\n');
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

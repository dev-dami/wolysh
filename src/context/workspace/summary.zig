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

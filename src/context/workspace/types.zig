//! What is known about a project.

const std = @import("std");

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
    /// `build.zig`'s `b.step` calls, read as text.
    scanned: ?[]const Named = null,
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

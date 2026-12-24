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

const types = @import("workspace/types.zig");
const parse = @import("workspace/parse.zig");
const project_mod = @import("workspace/project.zig");
const venv_mod = @import("workspace/venv.zig");
const steps_mod = @import("workspace/steps.zig");
const summary_mod = @import("workspace/summary.zig");

pub const Named = types.Named;
pub const Kind = types.Kind;
pub const Project = types.Project;
pub const Package = parse.Package;
pub const parsePackageJson = parse.parsePackageJson;
pub const Cargo = parse.Cargo;
pub const parseCargoToml = parse.parseCargoToml;
pub const parseComposeServices = parse.parseComposeServices;
pub const parseZigSteps = parse.parseZigSteps;
pub const scanBuildSteps = parse.scanBuildSteps;
pub const parseMakeTargets = parse.parseMakeTargets;
pub const current = project_mod.current;
pub const reset = project_mod.reset;
pub const switchVenv = venv_mod.switchVenv;
pub const temporaryPathEntry = venv_mod.temporaryPathEntry;
pub const keepTemporaryPathEntry = venv_mod.keepTemporaryPathEntry;
pub const zigSteps = steps_mod.zigSteps;
pub const zigStepsWithin = steps_mod.zigStepsWithin;
pub const tab_wait_ms = steps_mod.tab_wait_ms;
pub const builtin_wait_ms = steps_mod.builtin_wait_ms;
pub const ZigRun = steps_mod.ZigRun;
pub const zigBuildHelp = steps_mod.zigBuildHelp;
pub const collectSteps = steps_mod.collectSteps;
pub const stopSteps = steps_mod.stopSteps;
pub const summary = summary_mod.summary;

test {
    _ = @import("workspace/types.zig");
    _ = @import("workspace/parse.zig");
    _ = @import("workspace/project.zig");
    _ = @import("workspace/venv.zig");
    _ = @import("workspace/steps.zig");
    _ = @import("workspace/summary.zig");
}

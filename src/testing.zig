//! Set-up shared by the unit tests.

const std = @import("std");
const builtins = @import("builtins/builtins.zig");
const Shell = @import("shell/shell.zig").Shell;

comptime {
    if (!@import("builtin").is_test) @compileError("testing.zig is only for unit tests");
}

/// A bare shell that finds its builtins, as `main` sets it up.
pub fn shell() !Shell {
    builtins.install();
    return Shell.initBare(std.testing.allocator);
}

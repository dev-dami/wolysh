//! What counts as a name in the shell language.

const std = @import("std");

/// A variable name: letters, digits and `_`, not starting with a digit.
pub fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    if (!std.ascii.isAlphabetic(name[0]) and name[0] != '_') return false;
    for (name[1..]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    }
    return true;
}

test "variable names" {
    for ([_][]const u8{ "a", "_", "PATH", "x1", "_9" }) |name| try std.testing.expect(validName(name));
    for ([_][]const u8{ "", "1a", "a-b", "a.b", "a b", "é" }) |name| try std.testing.expect(!validName(name));
}

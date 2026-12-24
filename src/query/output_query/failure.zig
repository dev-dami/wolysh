//! What a report of failed tests holds, and the frameworks it knows.

const std = @import("std");

pub const Framework = enum { cargo, pytest, go, jest, vitest, zig, unittest, junit, mocha, rspec, generic };
pub const FrameworkSet = std.EnumSet(Framework);

pub const Failure = struct {
    framework: Framework,
    /// The test's name, or for a generic error its location.
    name: []const u8,
    /// One-based line where the failure was first reported.
    line: u64,
    /// `file:line[:column]`, when the output names one.
    location: ?[]const u8 = null,
    /// One line of explanation (the assertion or error message).
    reason: ?[]const u8 = null,
};

pub const Counts = struct {
    passed: ?u64 = null,
    failed: ?u64 = null,
    skipped: ?u64 = null,
};

pub const Report = struct {
    failures: []const Failure,
    /// Failures past `max_failures`, counted but not kept.
    omitted: u64,
    /// Totals from the summaries the frameworks print; null when none did.
    counts: Counts,
    /// Frameworks whose output was recognised.
    frameworks: FrameworkSet,

    pub fn anyFailed(self: Report) bool {
        return self.failures.len != 0 or self.omitted != 0 or (self.counts.failed orelse 0) != 0;
    }

    /// 1 when anything failed, 0 when test output was recognised and nothing
    /// failed, 2 when there was no recognisable test output at all.
    pub fn status(self: Report) u8 {
        if (self.anyFailed()) return 1;
        return if (self.frameworks.count() == 0) 2 else 0;
    }
};

/// More failures than this are counted in `Report.omitted`.
pub const max_failures = 10_000;

/// Reasons and names longer than this are cut.
pub const max_field = 300;

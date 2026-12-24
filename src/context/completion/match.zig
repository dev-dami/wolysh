//! How a candidate matches the typed word, and how much a scan may read.

const std = @import("std");
const builtin = @import("builtin");
const fuzzy = @import("../../base/fuzzy.zig");

/// Most directory entries one preview reads, and most directories it opens.
/// The cap is on the walk, not on the matches: `*.unlikely` in a directory
/// of a million files matches nothing and would still read them all.
pub const max_entries = 5000;

/// How the built-in sources compare a name with the typed word. `complete`
/// widens it pass by pass when the word matches nothing.
pub const MatchMode = enum { prefix, prefix_icase, substring, subsequence };

/// What the scan under way may do and has used up. There is one at a time.
pub const Scan = struct {
    match_mode: MatchMode = .prefix,
    /// False while `suggest` works out an inline hint on a key press: no helper
    /// process, no completion function and nothing slower than a directory read.
    helpers_allowed: bool = true,
    /// Directory entries a live call may still read, and whether it ran out.
    /// Only `live` sets them (`live_bound`); other callers leave the scan
    /// unbounded.
    live_bound: bool = false,
    scan_left: usize = std.math.maxInt(usize),
    scan_exceeded: bool = false,
    /// Entries of `PATH` directories a live call may still read. A `PATH` is
    /// read in full (it is not a "directory too big"), so running out only
    /// stops the list there.
    /// A variable so a test can lower it.
    path_scan_limit: usize = 4 * max_entries,
    path_left: usize = 0,
    /// Set when the `PATH` budget ran out: the list may lack later matches, so
    /// the result is partial and offers no inline extension.
    path_exceeded: bool = false,
    /// Test counters: directory listings opened and entries read by the path
    /// completers.
    dir_listings: usize = 0,
    listed_entries: usize = 0,
};
pub var scan: Scan = .{};

pub fn wordMatches(name: []const u8, typed: []const u8) bool {
    return switch (scan.match_mode) {
        .prefix => std.mem.startsWith(u8, name, typed),
        .prefix_icase => startsWithIgnoreCase(name, typed),
        .substring => containsIgnoreCase(name, typed),
        .subsequence => isSubsequenceIgnoreCase(name, typed),
    };
}

/// `matches` for file names, which match without case even on the first pass.
pub fn pathMatches(name: []const u8, typed: []const u8) bool {
    return if (scan.match_mode == .prefix) startsWithIgnoreCase(name, typed) else wordMatches(name, typed);
}

fn containsIgnoreCase(text: []const u8, part: []const u8) bool {
    if (part.len > text.len) return false;
    var i: usize = 0;
    while (i + part.len <= text.len) : (i += 1) {
        if (startsWithIgnoreCase(text[i..], part)) return true;
    }
    return false;
}

/// A fuzzy match must also start with the same character, which keeps
/// the list short enough to read.
fn isSubsequenceIgnoreCase(text: []const u8, pattern: []const u8) bool {
    if (pattern.len > 0 and (text.len == 0 or std.ascii.toLower(text[0]) != std.ascii.toLower(pattern[0]))) return false;
    var at: usize = 0;
    for (pattern) |wanted| {
        at = (fuzzy.indexOfFolded(text, at, std.ascii.toLower(wanted)) orelse return false) + 1;
    }
    return true;
}

pub fn startsWithIgnoreCase(text: []const u8, prefix: []const u8) bool {
    if (prefix.len > text.len) return false;
    for (text[0..prefix.len], prefix) |text_byte, prefix_byte| {
        if (std.ascii.toLower(text_byte) != std.ascii.toLower(prefix_byte)) return false;
    }
    return true;
}

// --- entry point ----------------------------------------------------------------------

pub fn countListing() void {
    if (builtin.is_test) scan.dir_listings += 1;
}

/// Counts one entry read and reports whether the scan may go on.
pub fn scanEntry() bool {
    if (builtin.is_test) scan.listed_entries += 1;
    if (!scan.live_bound) return true;
    if (scan.scan_left == 0) {
        scan.scan_exceeded = true;
        return false;
    }
    scan.scan_left -= 1;
    return true;
}

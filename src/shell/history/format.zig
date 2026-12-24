//! The history file's lines: how an entry is written and read back.

const std = @import("std");
const sys = @import("../../base/sys.zig");

pub const header = "#wsh-history v3";
pub const header_v4 = "#wsh-history v4";
pub const header_v2 = "#wsh-history v2";

/// What the history knows about an entry besides its text.
pub const Meta = struct {
    /// When it was entered, in Unix seconds; 0 when unknown.
    time: i64 = 0,
    /// The directory it was entered in, owned by the history; empty when
    /// unknown.
    cwd: []const u8 = "",
    /// The git branch checked out in `cwd` when it was entered, owned by the
    /// history; empty outside a repository, on a detached HEAD or when unknown.
    branch: []const u8 = "",
    /// `fingerprint` of the command the same shell ran before it; 0 for none.
    prev: u32 = 0,
    /// This shell's sequence number for it, which tags its status line in
    /// the file; 0 when it gets none.
    seq: u32 = 0,
    /// Its run exited non-zero.
    failed: bool = false,
};

/// A short, stable hash of a command, for `Meta.prev`. Never 0.
pub fn fingerprint(text: []const u8) u32 {
    const hash: u32 = @truncate(std.hash.Wyhash.hash(0, text));
    return if (hash == 0) 1 else hash;
}

pub fn freeCwd(allocator: std.mem.Allocator, m: Meta) void {
    if (m.cwd.len != 0) allocator.free(m.cwd);
    if (m.branch.len != 0) allocator.free(m.branch);
}

/// Escapes `\` and newline so an entry fits on one line.
pub fn encode(allocator: std.mem.Allocator, out: *std.ArrayList(u8), entry: []const u8) !void {
    for (entry) |c| switch (c) {
        '\\' => try out.appendSlice(allocator, "\\\\"),
        '\n' => try out.appendSlice(allocator, "\\n"),
        else => try out.append(allocator, c),
    };
}

/// `encode` that also escapes tab, for a v3 or v4 field other than the last.
fn encodeField(allocator: std.mem.Allocator, out: *std.ArrayList(u8), field: []const u8) !void {
    for (field) |c| switch (c) {
        '\t' => try out.appendSlice(allocator, "\\t"),
        else => try encode(allocator, out, &.{c}),
    };
}

/// Reverses `encode`. Any other backslash is kept as written.
pub fn decode(allocator: std.mem.Allocator, line: []const u8) ![]u8 {
    return decodeWith(allocator, line, false);
}

fn decodeWith(allocator: std.mem.Allocator, line: []const u8, tabs: bool) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, line.len);
    errdefer out.deinit(allocator);
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] == '\\' and i + 1 < line.len) {
            const next = line[i + 1];
            if (next == 'n' or next == '\\' or (tabs and next == 't')) {
                out.appendAssumeCapacity(switch (next) {
                    'n' => '\n',
                    't' => '\t',
                    else => '\\',
                });
                i += 1;
                continue;
            }
        }
        out.appendAssumeCapacity(line[i]);
    }
    return out.toOwnedSlice(allocator);
}

/// One v3 entry line and, for a tagged entry on a branch, its branch side
/// line, newlines included.
pub fn writeEntryLine(allocator: std.mem.Allocator, out: *std.ArrayList(u8), entry: []const u8, m: Meta) !void {
    try out.print(allocator, "+{d}\t", .{m.time});
    if (m.seq != 0) try out.print(allocator, "{x}.{x}", .{ sys.getpid(), m.seq });
    try out.print(allocator, "\t{x}\t", .{m.prev});
    try encodeField(allocator, out, m.cwd);
    try out.append(allocator, '\t');
    try encode(allocator, out, entry);
    try out.append(allocator, '\n');
    if (m.seq != 0 and m.branch.len != 0) {
        try out.print(allocator, "=@{x}.{x}\t", .{ sys.getpid(), m.seq });
        try encodeField(allocator, out, m.branch);
        try out.append(allocator, '\n');
    }
}

/// The fields of a v3 or v4 entry line: time, tag, prev, cwd, (v4: branch,)
/// command. A line without the `+` marker is a bare command.
const EntryFields = struct { time: []const u8 = "", tag: []const u8 = "", prev: []const u8 = "", cwd: []const u8 = "", branch: []const u8 = "", command: []const u8 };

pub fn splitEntry(line: []const u8, format: Format) EntryFields {
    if (line.len == 0 or line[0] != '+') return .{ .command = line };
    var fields: [5][]const u8 = .{""} ** 5;
    const wanted: usize = if (format == .v4) 5 else 4;
    var rest = line[1..];
    for (fields[0..wanted]) |*field| {
        const tab = std.mem.indexOfScalar(u8, rest, '\t') orelse return .{ .command = line };
        field.* = rest[0..tab];
        rest = rest[tab + 1 ..];
    }
    return .{ .time = fields[0], .tag = fields[1], .prev = fields[2], .cwd = fields[3], .branch = fields[4], .command = rest };
}

/// A v4 entry line as v3: the same fields without the branch after the
/// directory. Anything that is not a full v4 entry is returned as it is.
pub fn v4LineAsV3(allocator: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8) !void {
    if (line.len != 0 and line[0] == '+') {
        var at: usize = 0;
        var tabs: usize = 0;
        var branch_start: usize = 0;
        while (std.mem.indexOfScalarPos(u8, line, at, '\t')) |tab| {
            tabs += 1;
            at = tab + 1;
            if (tabs == 4) branch_start = at;
            if (tabs == 5) {
                try out.appendSlice(allocator, line[0..branch_start]);
                try out.appendSlice(allocator, line[at..]);
                return;
            }
        }
    }
    try out.appendSlice(allocator, line);
}

pub fn parseMeta(allocator: std.mem.Allocator, line: []const u8, status_line: ?[]const u8, branch: []const u8, format: Format) !Meta {
    const fields = splitEntry(line, format);
    var m = Meta{
        .time = std.fmt.parseInt(i64, fields.time, 10) catch 0,
        .prev = std.fmt.parseInt(u32, fields.prev, 16) catch 0,
    };
    if (status_line) |status| {
        // `=TAG<TAB>STATUS<TAB>MS`
        var parts = std.mem.splitScalar(u8, status, '\t');
        _ = parts.next();
        const code = std.fmt.parseInt(u32, parts.next() orelse "0", 10) catch 0;
        m.failed = code != 0;
    }
    if (fields.cwd.len != 0) m.cwd = try decodeWith(allocator, fields.cwd, true);
    errdefer freeCwd(allocator, m);
    if (branch.len != 0) m.branch = try decodeWith(allocator, branch, true);
    return m;
}

/// The text of entry `index` of a parsed file, owned by the caller.
pub fn entryText(allocator: std.mem.Allocator, lines: *const Lines, index: usize) ![]u8 {
    const line = lines.list.items[index];
    return switch (lines.format) {
        .plain => allocator.dupe(u8, line),
        .v2 => decode(allocator, line),
        .v3, .v4 => decode(allocator, splitEntry(line, lines.format).command),
    };
}

const Format = enum {
    plain,
    v2,
    v3,
    v4,

    /// Entries carry time, directory and so on, and status lines.
    pub fn hasMeta(self: Format) bool {
        return self == .v3 or self == .v4;
    }
};

pub const Lines = struct {
    /// Slices into the file data, one per entry, still encoded unless plain.
    list: std.ArrayList([]const u8) = .empty,
    /// v3 and v4: each entry's status line, when one was found.
    status: std.ArrayList(?[]const u8) = .empty,
    /// v3 and v4: each entry's branch, still encoded, or empty. In v3 it comes
    /// from the `=@TAG` side line, in v4 from the entry line itself.
    branch: std.ArrayList([]const u8) = .empty,
    format: Format = .plain,

    pub fn deinit(self: *Lines, allocator: std.mem.Allocator) void {
        self.list.deinit(allocator);
        self.status.deinit(allocator);
        self.branch.deinit(allocator);
    }
};

fn startsWithHeader(data: []const u8, text: []const u8) bool {
    if (!std.mem.startsWith(u8, data, text)) return false;
    return data.len == text.len or data[text.len] == '\n';
}

pub fn formatOf(data: []const u8) Format {
    if (startsWithHeader(data, header)) return .v3;
    if (startsWithHeader(data, header_v4)) return .v4;
    if (startsWithHeader(data, header_v2)) return .v2;
    return .plain;
}

test "encoding round-trips backslashes and newlines" {
    const a = std.testing.allocator;
    const entry = "if true {\n  printf 'a\\nb\\\\'\n}";
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(a);
    try encode(a, &out, entry);
    try std.testing.expect(std.mem.indexOfScalar(u8, out.items, '\n') == null);
    const back = try decode(a, out.items);
    defer a.free(back);
    try std.testing.expectEqualStrings(entry, back);
}

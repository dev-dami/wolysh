//! The arguments of `out`, and its messages about them.

const std = @import("std");
const sys = @import("../base/sys.zig");
const oq = @import("output_query.zig");
const put = oq.put;
const putByte = oq.putByte;

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const usage =
    \\usage: out SUBCOMMAND [options] [--file FILE | --run NAME]
    \\
    \\Answers questions about command output without reading all of it. Input
    \\is stdin unless --file or --run names a log.
    \\
    \\  out budget [N]           first and last lines, errors, failures and
    \\                           summaries, within N bytes (default 4096;
    \\                           accepts 2k, 64K, 1M); elided runs are marked
    \\                           with their exact line numbers
    \\  out find QUERY...        fuzzy-find the best lines (fzf-style; smart
    \\                           case; every word must match)
    \\  out grep PATTERN         lines containing PATTERN (--regex: an
    \\                           extended regex; -i: ignore case)
    \\  out failures             failed tests and checks, with summary counts;
    \\                           status 1 if any failed, 0 if none, 2 if no
    \\                           test output was recognised
    \\  out lines A-B            lines A to B (also A, A-, A..B)
    \\  out stats                lines, bytes, error/warning/failure lines,
    \\                           test frameworks seen
    \\
    \\Options:
    \\  --file FILE              read FILE
    \\  --run NAME               read the log of background run NAME
    \\  --json                   JSON lines for programs
    \\  --raw                    keep ANSI escapes in the lines shown
    \\  --budget N               cap the output at N bytes
    \\  --limit K                find: lines shown (default 20); grep: 100
    \\  --context C, -C C        find, grep: C lines of context
    \\
;

/// Who asks: where the question comes from and where the answer goes.
pub const Call = struct {
    gpa: Allocator,
    /// `argv[0]` is the command name.
    argv: []const []const u8,
    stdin: i32,
    stdout: i32,
    stderr: i32,

    pub fn err(self: Call, bytes: []const u8) void {
        sys.writeStr(self.stderr, bytes);
    }
};

pub const Command = enum { budget, find, grep, failures, lines, stats };

pub const Options = struct {
    command: Command,
    operands: std.ArrayList([]const u8) = .empty,
    file: ?[]const u8 = null,
    /// The background run whose log to read. The caller finds the log, sets
    /// `file` to it and leaves `run` as the name to show.
    run: ?[]const u8 = null,
    json: bool = false,
    raw: bool = false,
    budget: ?usize = null,
    limit: ?usize = null,
    context: usize = 0,
    regex: bool = false,
    ignore_case: bool = false,
};

/// Writes `wsh: out: `, then `parts`, as one line on stderr. Messages are
/// pieced together rather than formatted so that each one does not
/// instantiate its own formatting code.
pub noinline fn fail(call: Call, parts: []const []const u8) void {
    var buf: [1024]u8 = undefined;
    var w: Writer = .fixed(&buf);
    put(&w, "wsh: out: ") catch {};
    for (parts) |part| put(&w, part) catch {};
    putByte(&w, '\n') catch {
        buf[buf.len - 1] = '\n';
    };
    call.err(w.buffered());
}

fn usageError(call: Call, parts: []const []const u8) error{Usage} {
    fail(call, parts);
    call.err("wsh: out: usage: out budget|find|grep|failures|lines|stats [options] [--file FILE | --run NAME]; see `out --help`\n");
    return error.Usage;
}

pub noinline fn parse(call: Call, arena: Allocator) error{ Help, Usage, OutOfMemory }!Options {
    const argv = call.argv;
    if (argv.len < 2) return usageError(call, &.{"expected a subcommand"});
    if (std.mem.eql(u8, argv[1], "--help") or std.mem.eql(u8, argv[1], "-h") or std.mem.eql(u8, argv[1], "help")) return error.Help;
    var opts = Options{ .command = std.meta.stringToEnum(Command, argv[1]) orelse
        return usageError(call, &.{ argv[1], ": unknown subcommand" }) };

    var i: usize = 2;
    var operands_only = false;
    while (i < argv.len) : (i += 1) {
        const arg = argv[i];
        if (operands_only or arg.len < 2 or arg[0] != '-') {
            try opts.operands.append(arena, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            operands_only = true;
            continue;
        }
        // `--name=value` or `--name value`.
        const eq = std.mem.indexOfScalar(u8, arg, '=');
        const name = if (eq) |at| arg[0..at] else arg;
        const Flag = enum { file, run, json, raw, budget, limit, context, regex, ignore_case, help };
        const flags = [_]struct { []const u8, Flag }{
            .{ "--file", .file },       .{ "--run", .run },                 .{ "--json", .json },
            .{ "--raw", .raw },         .{ "--budget", .budget },           .{ "--limit", .limit },
            .{ "--context", .context }, .{ "-C", .context },                .{ "--regex", .regex },
            .{ "-E", .regex },          .{ "--ignore-case", .ignore_case }, .{ "-i", .ignore_case },
            .{ "--help", .help },       .{ "-h", .help },
        };
        const flag = for (flags) |entry| {
            if (std.mem.eql(u8, entry[0], name)) break entry[1];
        } else return usageError(call, &.{ arg, ": unknown option" });
        const takes_value = switch (flag) {
            .file, .run, .budget, .limit, .context => true,
            else => false,
        };
        var value: []const u8 = "";
        if (takes_value) {
            if (eq) |at| {
                value = arg[at + 1 ..];
            } else {
                i += 1;
                if (i >= argv.len) return usageError(call, &.{ arg, ": option requires an argument" });
                value = argv[i];
            }
        } else if (eq != null) return usageError(call, &.{ name, ": option takes no argument" });
        switch (flag) {
            .file => opts.file = value,
            .run => opts.run = value,
            .json => opts.json = true,
            .raw => opts.raw = true,
            .budget => opts.budget = parseSize(value) orelse return usageError(call, &.{ value, ": invalid size" }),
            .limit => opts.limit = parseCount(value) orelse return usageError(call, &.{ value, ": invalid count" }),
            .context => opts.context = parseCount(value) orelse return usageError(call, &.{ value, ": invalid count" }),
            .regex => opts.regex = true,
            .ignore_case => opts.ignore_case = true,
            .help => return error.Help,
        }
    }
    if (opts.file != null and opts.run != null) return usageError(call, &.{"--file and --run are exclusive"});

    const n = opts.operands.items.len;
    switch (opts.command) {
        .budget => {
            if (n > 1) return usageError(call, &.{"budget: expected at most one size"});
            if (n == 1) opts.budget = parseSize(opts.operands.items[0]) orelse
                return usageError(call, &.{ opts.operands.items[0], ": invalid size" });
        },
        .find => if (n == 0) return usageError(call, &.{"find: expected a query"}),
        .grep => if (n != 1) return usageError(call, &.{"grep: expected one pattern"}),
        .lines => {
            if (n != 1) return usageError(call, &.{"lines: expected a range such as 41-60"});
            if (parseRange(opts.operands.items[0]) == null) return usageError(call, &.{ opts.operands.items[0], ": invalid range" });
        },
        .failures, .stats => if (n != 0) return usageError(call, &.{ @tagName(opts.command), ": unexpected argument ", opts.operands.items[0] }),
    }
    return opts;
}

/// `4096`, `2k`, `64K`, `1M`, `1g`: bytes, in powers of 1024.
fn parseSize(text: []const u8) ?usize {
    if (text.len == 0) return null;
    const unit: usize = switch (text[text.len - 1]) {
        'k', 'K' => 1 << 10,
        'm', 'M' => 1 << 20,
        'g', 'G' => 1 << 30,
        else => 1,
    };
    const digits = if (unit == 1) text else text[0 .. text.len - 1];
    const n = parseCount(digits) orelse return null;
    return std.math.mul(usize, n, unit) catch null;
}

fn parseCount(text: []const u8) ?usize {
    return std.math.cast(usize, oq.parseNumber(text) orelse return null);
}

pub const Range = struct { from: u64, to: ?u64 };

/// `41-60`, `41–60` (as printed in elision markers), `41..60`, `41,60`,
/// `41` and `41-` (to the end).
pub noinline fn parseRange(text: []const u8) ?Range {
    const separators = [_][]const u8{ "–", "..", "-", "," };
    for (separators) |sep| {
        if (std.mem.indexOf(u8, text, sep)) |at| {
            const from = oq.parseNumber(text[0..at]) orelse return null;
            const rest = text[at + sep.len ..];
            if (from == 0) return null;
            if (rest.len == 0) return .{ .from = from, .to = null };
            const to = oq.parseNumber(rest) orelse return null;
            if (to < from) return null;
            return .{ .from = from, .to = to };
        }
    }
    const line = oq.parseNumber(text) orelse return null;
    if (line == 0) return null;
    return .{ .from = line, .to = line };
}

test "sizes and ranges parse" {
    try std.testing.expectEqual(@as(?usize, 4096), parseSize("4096"));
    try std.testing.expectEqual(@as(?usize, 2048), parseSize("2k"));
    try std.testing.expectEqual(@as(?usize, 64 * 1024), parseSize("64K"));
    try std.testing.expectEqual(@as(?usize, 1 << 20), parseSize("1M"));
    try std.testing.expectEqual(@as(?usize, null), parseSize("lots"));
    try std.testing.expectEqual(@as(?usize, null), parseSize(""));

    try std.testing.expectEqual(Range{ .from = 41, .to = 9852 }, parseRange("41–9852").?);
    try std.testing.expectEqual(Range{ .from = 41, .to = 60 }, parseRange("41-60").?);
    try std.testing.expectEqual(Range{ .from = 41, .to = 60 }, parseRange("41..60").?);
    try std.testing.expectEqual(Range{ .from = 7, .to = 7 }, parseRange("7").?);
    try std.testing.expectEqual(Range{ .from = 7, .to = null }, parseRange("7-").?);
    try std.testing.expect(parseRange("9-3") == null);
    try std.testing.expect(parseRange("0-3") == null);
    try std.testing.expect(parseRange("x") == null);
}

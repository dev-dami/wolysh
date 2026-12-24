//! Writes the answers of `out`: excerpts, matches, failures and counts, as text
//! or as JSON lines, within a byte budget.

const std = @import("std");
const oq = @import("output_query.zig");
const log_args = @import("log_args.zig");

const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const Call = log_args.Call;
const Options = log_args.Options;

/// Lines longer than this are shown as an excerpt around the match.
const max_shown = 1024;

/// Output under construction. Writes return nothing: the first failure is
/// remembered and checked once with `check`, which spares each of the many
/// writes its own error test, and a label with its number is one call.
const Out = struct {
    w: *Writer,
    failed: bool = false,

    noinline fn str(o: *Out, bytes: []const u8) void {
        o.w.writeAll(bytes) catch {
            o.failed = true;
        };
    }

    noinline fn byte(o: *Out, c: u8) void {
        o.w.writeByte(c) catch {
            o.failed = true;
        };
    }

    noinline fn num(o: *Out, n: u64) void {
        oq.writeNumber(o.w, n) catch {
            o.failed = true;
        };
    }

    /// `label` then `n`: `,"line":42`, `] line 42`.
    noinline fn field(o: *Out, label: []const u8, n: u64) void {
        o.str(label);
        o.num(n);
    }

    /// `label` then `n`, or `null`.
    noinline fn optField(o: *Out, label: []const u8, n: ?u64) void {
        o.str(label);
        if (n) |v| o.num(v) else o.str("null");
    }

    /// `label` then `text` as a JSON string, or `null`.
    noinline fn json(o: *Out, label: []const u8, text: ?[]const u8) void {
        o.str(label);
        const v = text orelse return o.str("null");
        oq.writeJsonString(o.w, v) catch {
            o.failed = true;
        };
    }

    fn check(o: Out) Writer.Error!void {
        if (o.failed) return error.WriteFailed;
    }
};

/// Output collected as separate records, so `--budget` can drop whole
/// records and say how many.
const Records = struct {
    arena: Allocator,
    items: std.ArrayList([]const u8) = .empty,
    current: Writer.Allocating,
    o: Out = .{ .w = undefined },

    fn init(arena: Allocator) Records {
        return .{ .arena = arena, .current = .init(arena) };
    }

    /// Where the current record is written.
    fn out(self: *Records) *Out {
        self.o = .{ .w = &self.current.writer, .failed = self.o.failed };
        return &self.o;
    }

    /// Ends the record written so far.
    fn finish(self: *Records) Allocator.Error!void {
        // Writing into memory fails only for want of it.
        if (self.o.failed) return error.OutOfMemory;
        const bytes = try self.current.toOwnedSlice();
        if (bytes.len != 0) try self.items.append(self.arena, bytes);
    }
};

/// Writes `records` then `footer`, dropping trailing records that would
/// take the total past `max` and noting how many were dropped.
noinline fn emitCapped(o: *Out, records: []const []const u8, footer: []const u8, max: ?usize, json: bool) void {
    const limit = max orelse {
        for (records) |record| o.str(record);
        o.str(footer);
        return;
    };
    var note_buf: [128]u8 = undefined;
    const reserve = footer.len + noteText(&note_buf, records.len, json).len;
    var used: usize = 0;
    var kept: usize = 0;
    for (records) |record| {
        if (used + record.len + reserve > limit) break;
        o.str(record);
        used += record.len;
        kept += 1;
    }
    if (kept < records.len) {
        const note = noteText(&note_buf, records.len - kept, json);
        if (used + note.len <= limit) {
            o.str(note);
            used += note.len;
        }
    }
    if (used + footer.len <= limit) o.str(footer);
}

noinline fn noteText(buf: *[128]u8, omitted: usize, json: bool) []const u8 {
    var w: Writer = .fixed(buf);
    var o: Out = .{ .w = &w };
    o.field(if (json) "{\"type\":\"truncated\",\"omitted\":" else "[… ", omitted);
    o.str(if (json) "}\n" else " more not shown; raise --budget …]\n");
    return w.buffered();
}

/// The part of `line` to show: all of it, or `max_shown` bytes starting a
/// little before `focus` when it is longer.
noinline fn excerpt(line: []const u8, focus: usize) struct { start: usize, end: usize } {
    if (line.len <= max_shown) return .{ .start = 0, .end = line.len };
    var start = if (focus > 64) focus - 64 else 0;
    if (start + max_shown > line.len) start = line.len - max_shown;
    while (start > 0 and (line[start] & 0xc0) == 0x80) start -= 1;
    var end = @min(line.len, start + max_shown);
    while (end < line.len and (line[end] & 0xc0) == 0x80) end -= 1;
    return .{ .start = start, .end = end };
}

/// `N:text` for a match or `N-text` for context, as grep prints them, with
/// cut ends marked with how many bytes were left out.
noinline fn writeNumbered(o: *Out, number: u64, mark: u8, line: []const u8, start: usize, end: usize) void {
    o.num(number);
    o.byte(mark);
    if (start > 0) {
        o.field("[+", start);
        o.str(" bytes] … ");
    }
    o.str(line[start..end]);
    if (end < line.len) {
        o.field(" … [+", line.len - end);
        o.str(" bytes]");
    }
    o.byte('\n');
}

/// `{"type":"match","line":N,"offset":O,"text":"…"` and, for an excerpt,
/// where it starts.
noinline fn writeMatchHead(o: *Out, line: oq.Line, display: []const u8, start: usize, end: usize) void {
    o.field("{\"type\":\"match\",\"line\":", line.number);
    o.field(",\"offset\":", line.start);
    o.json(",\"text\":", display[start..end]);
    if (start != 0 or end != display.len) o.field(",\"excerpt_start\":", start);
}

fn shown(opts: Options, text: []const u8, line: oq.Line, cleaned: []const u8) []const u8 {
    return if (opts.raw) line.bytes(text) else cleaned;
}

// --- subcommands -----------------------------------------------------------------

/// Answers one question about `text`; returns the exit status.
pub fn write(call: Call, arena: Allocator, opts: Options, text: []const u8, w: *Writer) !u8 {
    var o: Out = .{ .w = w };
    const status = switch (opts.command) {
        .budget => blk: {
            o.str(try oq.budget(arena, text, opts.budget orelse 4096, .{
                .format = if (opts.json) .json else .text,
                .raw = opts.raw,
            }));
            break :blk 0;
        },
        .find => try find(arena, opts, text, &o),
        .grep => try grep(arena, opts, text, &o),
        .failures => try failures(arena, opts, text, &o),
        .lines => try lines(call, arena, opts, text, &o),
        .stats => try stats(arena, opts, text, &o),
    };
    try o.check();
    return status;
}

fn find(arena: Allocator, opts: Options, text: []const u8, o: *Out) !u8 {
    const query = try std.mem.join(arena, " ", opts.operands.items);
    const result = try oq.fuzzyFind(arena, text, query, opts.limit orelse 20);
    var records = Records.init(arena);
    for (result.matches) |match| {
        const r = records.out();
        if (opts.context > 0) try writeContext(r, arena, opts, text, match.line, .before);
        const focus = if (match.positions.len != 0) match.positions[0] else 0;
        const display = shown(opts, text, match.line, match.text);
        const cut = excerpt(display, if (opts.raw) 0 else focus);
        if (opts.json) {
            writeMatchHead(r, match.line, display, cut.start, cut.end);
            r.str(",\"score\":");
            if (match.score < 0) r.byte('-');
            r.num(@abs(match.score));
            r.str(",\"positions\":[");
            var first = true;
            // Positions index the cleaned line; with --raw they are left out
            // when the raw line differs (escapes), as they would be wrong.
            const positions = if (std.mem.eql(u8, display, match.text)) match.positions else &.{};
            for (positions) |pos| {
                if (pos < cut.start or pos >= cut.end) continue;
                if (!first) r.byte(',');
                first = false;
                r.num(pos - cut.start);
            }
            r.str("]}\n");
        } else {
            writeNumbered(r, match.line.number, ':', display, cut.start, cut.end);
        }
        if (opts.context > 0) {
            try writeContext(r, arena, opts, text, match.line, .after);
            if (!opts.json) r.str("--\n");
        }
        try records.finish();
    }
    emitCapped(o, records.items.items, try matchFooter(arena, opts, result.total, result.matches.len), opts.budget, opts.json);
    return if (result.total == 0) 1 else 0;
}

/// How many lines matched in all; in text form only when some are not shown.
noinline fn matchFooter(arena: Allocator, opts: Options, total: u64, kept: usize) ![]const u8 {
    const more = total - kept;
    if (!opts.json and more == 0) return "";
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var o: Out = .{ .w = &w };
    if (opts.json) {
        o.field("{\"type\":\"summary\",\"matches\":", total);
        o.field(",\"shown\":", kept);
        o.str("}\n");
    } else {
        o.field("[… ", more);
        o.str(if (more == 1) " more matching line; raise --limit …]\n" else " more matching lines; raise --limit …]\n");
    }
    return arena.dupe(u8, w.buffered());
}

const Side = enum { before, after };

noinline fn writeContext(o: *Out, arena: Allocator, opts: Options, text: []const u8, line: oq.Line, side: Side) !void {
    const around = try oq.context(arena, text, line, if (side == .before) opts.context else 0, if (side == .after) opts.context else 0);
    for (around) |l| {
        if (l.number == line.number) continue;
        try writeContextLine(o, arena, opts, text, l);
    }
}

noinline fn writeContextLine(o: *Out, arena: Allocator, opts: Options, text: []const u8, l: oq.Line) !void {
    const display = if (opts.raw) l.bytes(text) else try oq.cleanAlloc(arena, l.bytes(text));
    const cut = excerpt(display, 0);
    if (opts.json) {
        o.field("{\"type\":\"context\",\"line\":", l.number);
        o.json(",\"text\":", display[cut.start..cut.end]);
        o.str("}\n");
    } else {
        writeNumbered(o, l.number, '-', display, cut.start, cut.end);
    }
}

fn grep(arena: Allocator, opts: Options, text: []const u8, o: *Out) !u8 {
    const result = try oq.grep(arena, text, opts.operands.items[0], .{
        .regex = opts.regex,
        .ignore_case = opts.ignore_case,
        .limit = opts.limit orelse 100,
    });
    var records = Records.init(arena);
    // As in grep, context windows that touch merge and others are separated.
    var printed: u64 = 0;
    for (result.matches) |match| {
        const r = records.out();
        if (opts.context > 0) {
            const before = try oq.context(arena, text, match.line, opts.context, 0);
            if (printed != 0 and before[0].number > printed + 1 and !opts.json) r.str("--\n");
            for (before) |l| {
                if (l.number == match.line.number or l.number <= printed) continue;
                try writeContextLine(r, arena, opts, text, l);
            }
        }
        const display = shown(opts, text, match.line, match.text);
        const focus = if (match.spans.len != 0) match.spans[0].start else 0;
        const cut = excerpt(display, if (opts.raw) 0 else focus);
        if (opts.json) {
            writeMatchHead(r, match.line, display, cut.start, cut.end);
            r.str(",\"spans\":[");
            var first = true;
            // As for `find`: spans index the cleaned line.
            const spans = if (std.mem.eql(u8, display, match.text)) match.spans else &.{};
            for (spans) |span| {
                if (span.start < cut.start or span.end > cut.end) continue;
                r.str(if (first) "[" else ",[");
                first = false;
                r.field("", span.start - cut.start);
                r.field(",", span.end - cut.start);
                r.byte(']');
            }
            r.str("]}\n");
        } else {
            writeNumbered(r, match.line.number, ':', display, cut.start, cut.end);
        }
        printed = @max(printed, match.line.number);
        if (opts.context > 0) {
            const after = try oq.context(arena, text, match.line, 0, opts.context);
            for (after) |l| {
                if (l.number <= printed) continue;
                // A later match inside this window prints itself.
                if (isMatchLine(result.matches, l.number)) break;
                try writeContextLine(r, arena, opts, text, l);
                printed = l.number;
            }
        }
        try records.finish();
    }
    emitCapped(o, records.items.items, try matchFooter(arena, opts, result.total, result.matches.len), opts.budget, opts.json);
    return if (result.total == 0) 1 else 0;
}

noinline fn isMatchLine(matches: []const oq.GrepMatch, number: u64) bool {
    for (matches) |m| {
        if (m.line.number == number) return true;
        if (m.line.number > number) return false;
    }
    return false;
}

fn failures(arena: Allocator, opts: Options, text: []const u8, o: *Out) !u8 {
    const report = try oq.failures(arena, text);
    var records = Records.init(arena);
    for (report.failures) |f| {
        const r = records.out();
        if (opts.json) {
            r.str("{\"type\":\"failure\",\"framework\":\"");
            r.str(@tagName(f.framework));
            r.json("\",\"name\":", f.name);
            r.field(",\"line\":", f.line);
            r.json(",\"location\":", f.location);
            r.json(",\"reason\":", f.reason);
            r.str("}\n");
        } else {
            r.str("FAILED ");
            r.str(f.name);
            r.str(" [");
            r.str(@tagName(f.framework));
            r.field("] line ", f.line);
            if (f.location) |location| {
                if (!std.mem.eql(u8, location, f.name)) {
                    r.str(" at ");
                    r.str(location);
                }
            }
            if (f.reason) |reason| {
                r.str(": ");
                r.str(reason);
            }
            r.byte('\n');
        }
        try records.finish();
    }

    const r = records.out();
    const status = report.status();
    const listed = report.failures.len + report.omitted;
    if (opts.json) {
        r.str("{\"type\":\"summary\",\"status\":\"");
        r.str(switch (status) {
            0 => "passed",
            1 => "failed",
            else => "unrecognized",
        });
        r.str("\",\"frameworks\":[");
        writeFrameworks(r, report.frameworks, true);
        r.optField("],\"passed\":", report.counts.passed);
        r.optField(",\"failed\":", report.counts.failed);
        r.optField(",\"skipped\":", report.counts.skipped);
        r.field(",\"failures\":", listed);
        r.field(",\"omitted\":", report.omitted);
        r.str("}\n");
    } else if (status == 2) {
        r.str("no recognizable test output\n");
    } else {
        if (listed == 0) {
            r.str("no failures");
        } else {
            r.num(listed);
            r.str(if (listed == 1) " failure" else " failures");
        }
        if (report.omitted != 0) {
            r.field(" (", report.omitted);
            r.str(" not listed)");
        }
        var sep: []const u8 = "; ";
        const fields = [_]struct { ?u64, []const u8 }{
            .{ report.counts.passed, " passed" },
            .{ report.counts.failed, " failed" },
            .{ report.counts.skipped, " skipped" },
        };
        for (fields) |field| {
            if (field[0]) |n| {
                r.field(sep, n);
                r.str(field[1]);
                sep = ", ";
            }
        }
        r.str(" [");
        writeFrameworks(r, report.frameworks, false);
        r.str("]\n");
    }
    if (r.failed) return error.OutOfMemory;
    emitCapped(o, records.items.items, records.current.written(), opts.budget, opts.json);
    return status;
}

/// The frameworks seen: `"cargo","go"` for JSON, `cargo, go` (or `none`)
/// for text.
noinline fn writeFrameworks(o: *Out, set: oq.FrameworkSet, json: bool) void {
    var it = set.iterator();
    var first = true;
    while (it.next()) |framework| {
        if (!first) o.str(if (json) "," else ", ");
        first = false;
        if (json) o.byte('"');
        o.str(@tagName(framework));
        if (json) o.byte('"');
    }
    if (first and !json) o.str("none");
}

fn lines(call: Call, arena: Allocator, opts: Options, text: []const u8, o: *Out) !u8 {
    const range = log_args.parseRange(opts.operands.items[0]).?;
    const first = oq.lineAt(text, range.from) orelse {
        var from_buf: [20]u8 = undefined;
        var count_buf: [20]u8 = undefined;
        log_args.fail(call, &.{ "lines: line ", oq.formatNumber(&from_buf, range.from), " is past the end (", oq.formatNumber(&count_buf, oq.countLines(text)), " lines)" });
        return 1;
    };
    var it = oq.LineIterator.initAt(text, first.start, first.number - 1);
    var cleaner = oq.Cleaner.init(arena);
    // Without a budget, lines stream straight out.
    var records = Records.init(arena);
    while (it.next()) |line| {
        if (range.to) |to| {
            if (line.number > to) break;
        }
        const target = if (opts.budget != null) records.out() else o;
        const display = if (opts.raw) line.bytes(text) else try cleaner.cleanLine(text, line);
        if (opts.json) {
            target.field("{\"type\":\"line\",\"line\":", line.number);
            target.json(",\"text\":", display);
            target.str("}\n");
        } else {
            target.str(display);
            target.byte('\n');
        }
        if (opts.budget != null) try records.finish();
    }
    if (opts.budget != null) emitCapped(o, records.items.items, "", opts.budget, opts.json);
    return 0;
}

fn stats(arena: Allocator, opts: Options, text: []const u8, o: *Out) !u8 {
    const s = try oq.stats(arena, text);
    var records = Records.init(arena);
    const r = records.out();
    if (opts.json) {
        const fields = [_]struct { []const u8, ?u64 }{
            .{ "{\"type\":\"stats\",\"lines\":", s.lines },
            .{ ",\"bytes\":", s.bytes },
            .{ ",\"errors\":", s.error_lines },
            .{ ",\"failures\":", s.failure_lines },
            .{ ",\"warnings\":", s.warning_lines },
            .{ ",\"first_error\":", s.first_error },
            .{ ",\"first_failure\":", s.first_failure },
            .{ ",\"first_warning\":", s.first_warning },
            .{ ",\"longest_line\":", s.longest_line },
        };
        for (fields) |field| r.optField(field[0], field[1]);
        r.str(",\"frameworks\":[");
        writeFrameworks(r, s.frameworks, true);
        r.str("]}\n");
    } else {
        r.field("lines: ", s.lines);
        r.field("\nbytes: ", s.bytes);
        const rows = [_]struct { []const u8, u64, ?u64 }{
            .{ "\nerrors: ", s.error_lines, s.first_error },
            .{ "\nfailures: ", s.failure_lines, s.first_failure },
            .{ "\nwarnings: ", s.warning_lines, s.first_warning },
        };
        for (rows) |row| {
            r.field(row[0], row[1]);
            if (row[2]) |at| {
                r.field(" (first at line ", at);
                r.byte(')');
            }
        }
        r.field("\nlongest line: ", s.longest_line);
        r.str(" bytes\nframeworks: ");
        writeFrameworks(r, s.frameworks, false);
        r.byte('\n');
    }
    if (r.failed) return error.OutOfMemory;
    emitCapped(o, &.{}, records.current.written(), opts.budget, opts.json);
    return 0;
}

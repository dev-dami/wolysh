//! Reads the output of each test framework, one line at a time.

const std = @import("std");
const text_mod = @import("text.zig");
const classify_mod = @import("classify.zig");
const format = @import("format.zig");
const failure = @import("failure.zig");
const recognizer_text = @import("recognizer_text.zig");

const Allocator = std.mem.Allocator;

const startsWith = text_mod.startsWith;
const endsWith = text_mod.endsWith;
const trimLeft = text_mod.trimLeft;
const trim = text_mod.trim;
const find = text_mod.find;
const findPos = text_mod.findPos;
const findLast = text_mod.findLast;
const Kind = classify_mod.Kind;
const utf8Prefix = format.utf8Prefix;
const parseNumber = format.parseNumber;
const Framework = failure.Framework;
const FrameworkSet = failure.FrameworkSet;
const Failure = failure.Failure;
const Counts = failure.Counts;
const Report = failure.Report;
const max_failures = failure.max_failures;
const max_field = failure.max_field;
const parseCounts = recognizer_text.parseCounts;
const isPytestSummary = recognizer_text.isPytestSummary;
const keyedCount = recognizer_text.keyedCount;
const leadingNumber = recognizer_text.leadingNumber;
const parseGoLog = recognizer_text.parseGoLog;
const parsePythonFrame = recognizer_text.parsePythonFrame;
const parseZigHeader = recognizer_text.parseZigHeader;
const parenthesised = recognizer_text.parenthesised;
const numberedEntry = recognizer_text.numberedEntry;
const stripDuration = recognizer_text.stripDuration;
const looksLikePath = recognizer_text.looksLikePath;
const looksLikeLocation = recognizer_text.looksLikeLocation;

const Pending = union(enum) {
    /// The next non-blank line explains failure `index`.
    reason: u32,
    /// The next line explains failure `index` if it is a Go log line.
    go_log: u32,
    /// The next line explains failure `index` if it starts with `→`.
    arrow: u32,
    /// A rustc-style error waiting for its `--> file:line:col` line.
    rust_location: struct { message: []const u8, line: u64 },
};

/// The per-framework state machines behind `failures` and `stats`.
pub const Recognizer = struct {
    arena: Allocator,
    list: std.ArrayList(Failure) = .empty,
    by_name: std.StringHashMapUnmanaged(u32) = .empty,
    omitted: u64 = 0,
    counts: Counts = .{},
    frameworks: FrameworkSet = .initEmpty(),

    pending: ?Pending = null,
    /// Inside cargo's `---- name stdout ----` section for this failure.
    cargo_section: ?u32 = null,
    /// Inside cargo's closing `failures:` list of names.
    cargo_list: bool = false,
    /// `go test -v`: the test whose `=== RUN` came last, and the first log
    /// line each test printed.
    go_current: ?[]const u8 = null,
    go_logs: std.ArrayList(GoLog) = .empty,
    /// Index into `go_logs` by test name. The same map type as `by_name`,
    /// so its code is shared.
    go_log_index: std.StringHashMapUnmanaged(u32) = .empty,
    /// Zig's `N/M name...` header, when its result is still to come.
    zig_name: ?[]const u8 = null,
    zig_message: ?[]const u8 = null,
    zig_line: u64 = 0,
    unittest_ran: ?u64 = null,
    /// Reading the traceback of this unittest failure.
    unittest_failure: ?u32 = null,
    /// Reading a Python traceback outside unittest; its innermost frame.
    traceback: bool = false,
    traceback_location: ?[]const u8 = null,
    /// Mocha's and RSpec's numbered failure details.
    numbered: enum { none, mocha, rspec } = .none,
    numbered_name: std.ArrayList(u8) = .empty,
    numbered_line: u64 = 0,
    numbered_open: bool = false,
    last_jest_suite: ?u32 = null,
    /// An allocation failed. Rather than every call returning an error
    /// union, the recogniser carries on keeping less and `failures` reports
    /// the failure at the end.
    out_of_memory: bool = false,

    const GoLog = struct { location: []const u8, message: []const u8 };

    pub fn report(self: *Recognizer) Report {
        return .{
            .failures = self.list.items,
            .omitted = self.omitted,
            .counts = self.counts,
            .frameworks = self.frameworks,
        };
    }

    noinline fn dupe(self: *Recognizer, s: []const u8) []const u8 {
        return self.arena.dupe(u8, utf8Prefix(trim(s), max_field)) catch self.noMemory("");
    }

    noinline fn concat(self: *Recognizer, parts: []const []const u8) []const u8 {
        return std.mem.concat(self.arena, u8, parts) catch self.noMemory("");
    }

    /// Notes an allocation failure and returns `value`.
    fn noMemory(self: *Recognizer, value: anytype) @TypeOf(value) {
        self.out_of_memory = true;
        return value;
    }

    /// Records a failure, or returns the one already recorded under `name`.
    noinline fn add(self: *Recognizer, framework: Framework, name_text: []const u8, line: u64) ?u32 {
        self.frameworks.insert(framework);
        const name = utf8Prefix(trim(name_text), max_field);
        if (self.by_name.get(name)) |index| return index;
        if (self.list.items.len >= max_failures) {
            self.omitted += 1;
            return null;
        }
        const owned = self.arena.dupe(u8, name) catch return self.noMemory(@as(?u32, null));
        const index: u32 = @intCast(self.list.items.len);
        self.list.append(self.arena, .{ .framework = framework, .name = owned, .line = line }) catch return self.noMemory(@as(?u32, null));
        self.by_name.put(self.arena, owned, index) catch return self.noMemory(@as(?u32, index));
        return index;
    }

    /// Like `add`, for runners that print a short name first (`✕ adds`) and
    /// the full path later (`● sum › adds`): the full name replaces the
    /// short one instead of making a second entry.
    noinline fn addNested(self: *Recognizer, framework: Framework, name_text: []const u8, line: u64) ?u32 {
        const name = utf8Prefix(trim(name_text), max_field);
        if (self.by_name.get(name) == null) {
            for ([_][]const u8{ " › ", " > " }) |separator| {
                var from: usize = 0;
                while (findPos(name, from, separator)) |at| {
                    const suffix = name[at + separator.len ..];
                    if (self.by_name.get(suffix)) |index| {
                        const owned = self.arena.dupe(u8, name) catch return self.noMemory(@as(?u32, index));
                        self.list.items[index].name = owned;
                        self.by_name.put(self.arena, owned, index) catch return self.noMemory(@as(?u32, index));
                        self.frameworks.insert(framework);
                        return index;
                    }
                    from = at + separator.len;
                }
            }
        }
        return self.add(framework, name, line);
    }

    noinline fn setReason(self: *Recognizer, index: ?u32, reason: []const u8) void {
        const i = index orelse return;
        const text = trim(reason);
        if (text.len == 0 or self.list.items[i].reason != null) return;
        self.list.items[i].reason = self.dupe(text);
    }

    noinline fn setLocation(self: *Recognizer, index: ?u32, location: []const u8) void {
        const i = index orelse return;
        self.list.items[i].location = self.dupe(location);
    }

    noinline fn addCounts(self: *Recognizer, framework: Framework, counts: Counts) void {
        self.frameworks.insert(framework);
        if (counts.passed) |n| self.counts.passed = (self.counts.passed orelse 0) + n;
        if (counts.failed) |n| self.counts.failed = (self.counts.failed orelse 0) + n;
        if (counts.skipped) |n| self.counts.skipped = (self.counts.skipped orelse 0) + n;
    }

    pub fn feed(self: *Recognizer, number: u64, line: []const u8, kind: Kind) void {
        const t = trimLeft(line);
        if (t.len == 0) {
            self.cargo_list = false;
            if (self.pending) |p| switch (p) {
                .reason => {},
                else => self.pending = null,
            };
            return;
        }
        if (self.pending != null and self.consumePending(t)) return;
        if (self.unittest_failure != null and self.unittestTrace(line, t)) return;
        if (self.traceback and self.pythonTrace(number, line, t)) return;
        if (self.numbered != .none and self.numberedLine(number, line, t)) return;
        if (self.cargo_list) {
            if (startsWith(line, "    ")) {
                _ = self.add(.cargo, t, number);
                return;
            }
            self.cargo_list = false;
        }
        if (self.cargo_section) |index| {
            if (startsWith(t, "thread '")) {
                if (find(t, "panicked at ")) |at| {
                    self.cargoPanic(index, t[at + "panicked at ".len ..]);
                    return;
                }
            }
        }

        // Maven prefixes its lines with a level.
        var body = t;
        var bracketed = false;
        if (t[0] == '[') {
            for ([_][]const u8{ "[ERROR] ", "[INFO] ", "[WARNING] ", "[WARN] " }) |prefix| {
                if (std.mem.startsWith(u8, t, prefix)) {
                    body = trimLeft(t[prefix.len..]);
                    bracketed = true;
                    break;
                }
            }
        }
        if (body.len == 0) return;

        if (self.cargo(number, line, body)) return;
        if (self.pytest(number, line, body)) return;
        if (self.goTest(number, line, body)) return;
        if (self.jest(number, body)) return;
        if (self.zigTest(number, body)) return;
        if (self.unittest(number, line)) return;
        if (self.junit(number, line, body, bracketed)) return;
        if (self.mochaOrRspec(number, line, body)) return;
        if (kind == .@"error") _ = self.generic(number, line, t);
    }

    noinline fn consumePending(self: *Recognizer, t: []const u8) bool {
        const p = self.pending.?;
        self.pending = null;
        switch (p) {
            .reason => |index| {
                self.setReason(index, t);
                return true;
            },
            .go_log => |index| {
                const log = parseGoLog(t) orelse return false;
                self.setLocation(index, log.location);
                self.setReason(index, log.message);
                return true;
            },
            .arrow => |index| {
                if (!startsWith(t, "→ ")) return false;
                self.setReason(index, t["→ ".len..]);
                return true;
            },
            .rust_location => |info| {
                if (!startsWith(t, "--> ")) return false;
                const location = trim(t[4..]);
                const index = self.add(.generic, location, info.line);
                self.setLocation(index, location);
                self.setReason(index, info.message);
                return true;
            },
        }
    }

    // cargo test
    fn cargo(self: *Recognizer, number: u64, line: []const u8, t: []const u8) bool {
        switch (t[0]) {
            'r' => if (startsWith(t, "running ") and (endsWith(t, " tests") or endsWith(t, " test"))) {
                self.frameworks.insert(.cargo);
                return true;
            },
            't' => {
                if (startsWith(t, "test result: ")) {
                    self.cargo_section = null;
                    self.addCounts(.cargo, parseCounts(t));
                    return true;
                }
                if (startsWith(line, "test ")) {
                    if (endsWith(line, " ... ok") or endsWith(line, " ... ignored")) {
                        self.frameworks.insert(.cargo);
                        return true;
                    }
                    const at = find(line, " ... ") orelse return false;
                    const outcome = line[at + 5 ..];
                    if (startsWith(outcome, "FAILED")) {
                        _ = self.add(.cargo, line[5..at], number);
                    } else if (startsWith(outcome, "ok") or startsWith(outcome, "ignored") or startsWith(outcome, "bench")) {
                        self.frameworks.insert(.cargo);
                    } else return false;
                    return true;
                }
            },
            '-' => if (startsWith(t, "---- ") and endsWith(t, " ----") and t.len > 10) {
                var name = t[5 .. t.len - 5];
                if (endsWith(name, " stdout") or endsWith(name, " stderr")) name = name[0 .. name.len - " stdout".len];
                self.cargo_section = self.add(.cargo, name, number);
                return true;
            },
            'f' => if (std.mem.eql(u8, t, "failures:") and self.frameworks.contains(.cargo)) {
                self.cargo_section = null;
                self.cargo_list = true;
                return true;
            },
            else => {},
        }
        return false;
    }

    /// `thread 'x' panicked at src/lib.rs:6:29:` with the message on the next
    /// line, or the older `panicked at 'message', src/lib.rs:6:29`.
    noinline fn cargoPanic(self: *Recognizer, index: u32, rest: []const u8) void {
        if (rest.len > 0 and rest[0] == '\'') {
            if (findLast(rest, "', ")) |close| {
                self.setReason(index, rest[1..close]);
                self.setLocation(index, rest[close + 3 ..]);
                return;
            }
        }
        self.setLocation(index, std.mem.trimEnd(u8, rest, ":"));
        self.pending = .{ .reason = index };
    }

    // pytest
    fn pytest(self: *Recognizer, number: u64, line: []const u8, t: []const u8) bool {
        // Each recogniser first rules lines out by their first byte, which
        // settles nearly every line of a long log with one comparison.
        switch (t[0]) {
            'F', 'E', 'P', 'S', 'c', '=', '0'...'9' => {},
            else => if (!endsWith(t, "%]")) return false,
        }
        // Each check picks the length of the literal it matched, so the
        // rule's body exists once rather than once per spelling.
        const result_len: usize = if (startsWith(line, "FAILED ")) 7 else if (startsWith(line, "ERROR ")) 6 else 0;
        if (result_len != 0 and line.len > result_len and line[result_len] != '(') {
            const rest = line[result_len..];
            const dash = find(rest, " - ");
            const index = self.add(.pytest, if (dash) |at| rest[0..at] else rest, number);
            if (dash) |at| self.setReason(index, rest[at + 3 ..]);
            return true;
        }
        if (startsWith(t, "collected ") or startsWith(t, "collecting ") or
            startsWith(line, "PASSED ") or startsWith(line, "SKIPPED "))
        {
            self.frameworks.insert(.pytest);
            return true;
        }
        // Verbose and progress lines end with a percentage.
        if (endsWith(t, "%]")) {
            for ([_][]const u8{ " FAILED", " ERROR" }) |word| {
                if (find(t, word)) |at| {
                    if (find(t[0..at], "::") != null) {
                        _ = self.add(.pytest, t[0..at], number);
                        return true;
                    }
                }
            }
            if (find(t, ".py") != null) {
                self.frameworks.insert(.pytest);
                return true;
            }
            return false;
        }
        // `==== 2 failed, 1 passed in 0.02s ====`, or the same unframed with -q.
        if (t[0] != '=' and !std.ascii.isDigit(t[0])) return false;
        const inner = std.mem.trim(u8, t, "= ");
        if (inner.len > 0 and isPytestSummary(inner)) {
            self.addCounts(.pytest, parseCounts(inner));
            return true;
        }
        return false;
    }

    // go test
    fn goTest(self: *Recognizer, number: u64, line: []const u8, t: []const u8) bool {
        switch (t[0]) {
            '=', '-', 'o', 'F', 'P' => {},
            // Otherwise only the indented log lines of a run already seen.
            else => if (line.len == t.len or !self.frameworks.contains(.go)) return false,
        }
        if (startsWith(t, "=== RUN ")) {
            self.frameworks.insert(.go);
            self.go_current = self.dupe(t["=== RUN ".len..]);
            return true;
        }
        if (startsWith(t, "=== PAUSE ") or startsWith(t, "=== CONT ")) return true;
        if (startsWith(t, "--- FAIL: ")) {
            const rest = t["--- FAIL: ".len..];
            const name = if (findLast(rest, " (")) |at| rest[0..at] else rest;
            const index = self.add(.go, name, number);
            self.addCounts(.go, .{ .failed = 1 });
            if (self.go_log_index.get(utf8Prefix(trim(name), max_field))) |log_index| {
                const log = self.go_logs.items[log_index];
                self.setLocation(index, log.location);
                self.setReason(index, log.message);
            } else if (index) |i| {
                self.pending = .{ .go_log = i };
            }
            return true;
        }
        if (startsWith(t, "--- PASS: ")) {
            self.addCounts(.go, .{ .passed = 1 });
            return true;
        }
        if (startsWith(t, "--- SKIP: ")) {
            self.addCounts(.go, .{ .skipped = 1 });
            return true;
        }
        if (startsWith(line, "ok  \t") or startsWith(line, "FAIL\t")) {
            self.frameworks.insert(.go);
            if (find(line, " [build failed]") orelse find(line, " [setup failed]")) |at| {
                const index = self.add(.go, line[5..at], number);
                self.setReason(index, line[at + 2 .. line.len - 1]);
            }
            return true;
        }
        if (self.frameworks.contains(.go)) {
            if (std.mem.eql(u8, line, "PASS") or std.mem.eql(u8, line, "FAIL")) return true;
            if (line.len > t.len) {
                if (parseGoLog(t)) |log| {
                    if (self.go_current) |name| {
                        const entry = self.go_log_index.getOrPut(self.arena, name) catch return self.noMemory(true);
                        if (!entry.found_existing) {
                            entry.value_ptr.* = @intCast(self.go_logs.items.len);
                            self.go_logs.append(self.arena, .{
                                .location = self.dupe(log.location),
                                .message = self.dupe(log.message),
                            }) catch {
                                _ = self.go_log_index.remove(name);
                                return self.noMemory(true);
                            };
                        }
                    }
                    return true;
                }
            }
        }
        return false;
    }

    // Jest and Vitest
    fn jest(self: *Recognizer, number: u64, t: []const u8) bool {
        switch (t[0]) {
            // `●`, `✕`, `✗` and `❯` start with 0xe2, `×` with 0xc3.
            'P', 'F', 'T', 0xc3, 0xe2 => {},
            else => return false,
        }
        const vitest_seen = self.frameworks.contains(.vitest);
        if (startsWith(t, "PASS ") and looksLikePath(trimLeft(t[5..]))) {
            self.frameworks.insert(if (vitest_seen) .vitest else .jest);
            return true;
        }
        if (startsWith(t, "FAIL ")) {
            const rest = trimLeft(t[5..]);
            if (rest.len == 0 or rest[0] == '(' or !looksLikePath(rest)) return false;
            if (find(rest, " > ") != null) {
                const index = self.addNested(.vitest, rest, number);
                if (index) |i| self.pending = .{ .reason = i };
            } else {
                self.last_jest_suite = self.add(if (vitest_seen) .vitest else .jest, rest, number);
            }
            return true;
        }
        if (startsWith(t, "● ")) {
            const name = t["● ".len..];
            if (startsWith(name, "Console")) return true;
            if (std.mem.eql(u8, trim(name), "Test suite failed to run")) {
                if (self.last_jest_suite) |i| self.pending = .{ .reason = i };
                return true;
            }
            const index = self.addNested(.jest, name, number);
            if (index) |i| self.pending = .{ .reason = i };
            return true;
        }
        if (startsWith(t, "✕ ") or startsWith(t, "✗ ")) {
            _ = self.addNested(.jest, stripDuration(t["✕ ".len..]), number);
            return true;
        }
        if (startsWith(t, "× ")) {
            const index = self.addNested(.vitest, stripDuration(t["× ".len..]), number);
            if (index) |i| self.pending = .{ .arrow = i };
            return true;
        }
        if (startsWith(t, "Tests:")) {
            self.addCounts(.jest, parseCounts(t));
            return true;
        }
        if (startsWith(t, "Test Suites:")) {
            self.frameworks.insert(.jest);
            return true;
        }
        if (startsWith(t, "Tests ") and leadingNumber(trimLeft(t[6..])) != null) {
            self.addCounts(.vitest, parseCounts(t));
            return true;
        }
        if (startsWith(t, "Test Files ") or startsWith(t, "❯ ")) {
            self.frameworks.insert(.vitest);
            return true;
        }
        return false;
    }

    // Zig: the test runner (`2/3 main.test.fails...FAIL (TestExpectedEqual)`)
    // and the build system (`error: 'main.test.fails' failed:`).
    fn zigTest(self: *Recognizer, number: u64, t: []const u8) bool {
        switch (t[0]) {
            '0'...'9', 'F', 'A', 'e', 'B' => {},
            else => return false,
        }
        if (std.ascii.isDigit(t[0])) {
            if (parseZigHeader(t)) |header| {
                self.frameworks.insert(.zig);
                self.zig_name = null;
                if (std.mem.eql(u8, header.rest, "OK") or std.mem.eql(u8, header.rest, "SKIP")) return true;
                if (startsWith(header.rest, "FAIL (")) {
                    const index = self.add(.zig, header.name, number);
                    self.setReason(index, parenthesised(header.rest));
                    return true;
                }
                // The failure message interrupts the header; `FAIL (...)` follows.
                self.zig_name = self.dupe(header.name);
                self.zig_line = number;
                self.zig_message = if (trim(header.rest).len != 0) self.dupe(header.rest) else null;
                return true;
            }
            // `1 passed; 1 skipped; 1 failed.`
            if (find(t, " passed; ") != null and endsWith(t, ".")) {
                self.addCounts(.zig, parseCounts(t));
                return true;
            }
        }
        if (startsWith(t, "FAIL (")) {
            const name = self.zig_name orelse return false;
            const index = self.add(.zig, name, self.zig_line);
            self.setReason(index, self.zig_message orelse parenthesised(t));
            self.zig_name = null;
            return true;
        }
        if (startsWith(t, "All ") and endsWith(t, " tests passed.")) {
            const n = parseNumber(t[4 .. t.len - " tests passed.".len]) orelse return false;
            self.addCounts(.zig, .{ .passed = n, .failed = 0 });
            return true;
        }
        if (startsWith(t, "error: '")) {
            const rest = t["error: '".len..];
            const close = find(rest, "' failed") orelse return false;
            const index = self.add(.zig, rest[0..close], number);
            const after = trim(std.mem.trimStart(u8, rest[close + "' failed".len ..], ":"));
            if (after.len != 0) {
                self.setReason(index, after);
            } else if (index) |i| {
                self.pending = .{ .reason = i };
            }
            return true;
        }
        // `Build Summary: 1/3 steps succeeded (1 failed); 1/3 tests passed (1 skipped, 1 failed)`
        if (startsWith(t, "Build Summary: ")) {
            self.frameworks.insert(.zig);
            const at = find(t, " tests passed") orelse return true;
            var start = at;
            while (start > 0 and t[start - 1] != ' ' and t[start - 1] != ';') start -= 1;
            const slash = std.mem.indexOfScalar(u8, t[start..at], '/') orelse return true;
            var counts = parseCounts(t[at..]);
            counts.passed = parseNumber(t[start .. start + slash]);
            if (counts.failed == null) counts.failed = 0;
            self.addCounts(.zig, counts);
            return true;
        }
        return false;
    }

    // Python's unittest
    fn unittest(self: *Recognizer, number: u64, line: []const u8) bool {
        const header_len: usize = if (startsWith(line, "FAIL: ")) 6 else if (startsWith(line, "ERROR: ")) 7 else 0;
        if (header_len != 0 and endsWith(line, ")") and find(line, " (") != null) {
            self.unittest_failure = self.add(.unittest, line[header_len..], number);
            return true;
        }
        const verdict_len: usize = if (endsWith(line, " ... FAIL")) 9 else if (endsWith(line, " ... ERROR")) 10 else 0;
        if (verdict_len != 0) {
            _ = self.add(.unittest, line[0 .. line.len - verdict_len], number);
            return true;
        }
        if (endsWith(line, " ... ok") or endsWith(line, " ... expected failure") or
            (startsWith(line, "test") and find(line, " ... skipped") != null))
        {
            self.frameworks.insert(.unittest);
            return true;
        }
        if (startsWith(line, "Ran ") and find(line, " test") != null) {
            const end = std.mem.indexOfScalarPos(u8, line, 4, ' ') orelse return false;
            self.unittest_ran = parseNumber(line[4..end]) orelse return false;
            self.frameworks.insert(.unittest);
            return true;
        }
        if (self.unittest_ran) |ran| {
            if (startsWith(line, "FAILED (") or std.mem.eql(u8, line, "OK") or startsWith(line, "OK (")) {
                const failed = keyedCount(line, "failures=") + keyedCount(line, "errors=") + keyedCount(line, "unexpected successes=");
                const skipped = keyedCount(line, "skipped=");
                const expected = keyedCount(line, "expected failures=");
                self.addCounts(.unittest, .{
                    .passed = ran -| (failed + skipped + expected),
                    .failed = failed,
                    .skipped = skipped,
                });
                self.unittest_ran = null;
                return true;
            }
        }
        return false;
    }

    /// Inside a unittest failure: the innermost `File` frame is the
    /// location, the exception line that ends the traceback the reason.
    noinline fn unittestTrace(self: *Recognizer, line: []const u8, t: []const u8) bool {
        if (startsWith(line, "===") or startsWith(line, "Ran ")) {
            self.unittest_failure = null;
            return false;
        }
        if (startsWith(t, "File \"")) {
            if (parsePythonFrame(t)) |frame| self.setLocation(self.unittest_failure, self.concat(&.{ frame.path, ":", frame.line }));
            return true;
        }
        if (line[0] != ' ' and !startsWith(line, "Traceback") and !startsWith(line, "---")) {
            self.setReason(self.unittest_failure, line);
            self.unittest_failure = null;
        }
        return true;
    }

    /// A Python traceback outside unittest becomes a generic failure at its
    /// innermost frame.
    noinline fn pythonTrace(self: *Recognizer, number: u64, line: []const u8, t: []const u8) bool {
        if (startsWith(t, "File \"")) {
            if (parsePythonFrame(t)) |frame| self.traceback_location = self.concat(&.{ frame.path, ":", frame.line });
            return true;
        }
        if (line[0] == ' ' or startsWith(line, "Traceback")) return true;
        self.traceback = false;
        const location = self.traceback_location orelse return false;
        const index = self.add(.generic, location, number);
        self.setLocation(index, location);
        self.setReason(index, line);
        return true;
    }

    // Maven Surefire and Gradle (JUnit)
    fn junit(self: *Recognizer, number: u64, line: []const u8, body: []const u8, bracketed: bool) bool {
        if (startsWith(body, "Tests run: ")) {
            self.frameworks.insert(.junit);
            // Per-class lines carry a time; the totals line does not.
            if (find(body, "Time elapsed") == null) {
                const failed = keyedCount(body, "Failures: ") + keyedCount(body, "Errors: ");
                const skipped = keyedCount(body, "Skipped: ");
                self.addCounts(.junit, .{
                    .passed = keyedCount(body, "Tests run: ") -| (failed + skipped),
                    .failed = failed,
                    .skipped = skipped,
                });
            }
            return true;
        }
        // `... <<< FAILURE!` and `... <<< ERROR!` end their lines.
        if (if (endsWith(body, "!")) find(body, "<<< FAILURE!") orelse find(body, "<<< ERROR!") else null) |marker| {
            var name = body[0..marker];
            if (find(name, "Time elapsed")) |at| name = name[0..at];
            name = std.mem.trimEnd(u8, name, " -");
            const index = self.add(.junit, name, number);
            if (index) |i| self.pending = .{ .reason = i };
            return true;
        }
        if (!bracketed and line[0] != ' ' and line[0] != '\t' and !startsWith(line, "> ") and
            endsWith(line, "ED") and find(line, " > ") != null)
        {
            if (endsWith(line, " FAILED")) {
                const index = self.add(.junit, line[0 .. line.len - " FAILED".len], number);
                if (index) |i| self.pending = .{ .reason = i };
                return true;
            }
            if (endsWith(line, " PASSED") or endsWith(line, " SKIPPED")) {
                self.frameworks.insert(.junit);
                return true;
            }
        }
        // Gradle: `3 tests completed, 1 failed, 1 skipped`
        if (std.ascii.isDigit(body[0]) and find(body, " tests completed") != null) {
            self.addCounts(.junit, parseCounts(body));
            return true;
        }
        return false;
    }

    fn mochaOrRspec(self: *Recognizer, number: u64, line: []const u8, t: []const u8) bool {
        switch (t[0]) {
            '0'...'9', 'F', 'r' => {},
            else => return false,
        }
        if (std.ascii.isDigit(t[0])) {
            const n = leadingNumber(t) orelse return false;
            var digits: usize = 0;
            while (digits < t.len and std.ascii.isDigit(t[digits])) digits += 1;
            const word = t[digits..];
            if (startsWith(word, " passing (")) {
                self.addCounts(.mocha, .{ .passed = n });
                return true;
            }
            if (startsWith(word, " failing") and self.frameworks.contains(.mocha)) {
                self.addCounts(.mocha, .{ .failed = n });
                self.numbered = .mocha;
                return true;
            }
            if (startsWith(word, " pending") and self.frameworks.contains(.mocha)) {
                self.addCounts(.mocha, .{ .skipped = n });
                return true;
            }
            if (startsWith(word, " example")) {
                self.addCounts(.rspec, parseCounts(t));
                return true;
            }
            return false;
        }
        if (std.mem.eql(u8, line, "Failures:")) {
            self.frameworks.insert(.rspec);
            self.numbered = .rspec;
            return true;
        }
        if (startsWith(line, "rspec ")) {
            const hash = find(line, " # ") orelse return false;
            const index = self.addNested(.rspec, line[hash + 3 ..], number);
            self.setLocation(index, line["rspec ".len..hash]);
            return true;
        }
        if (startsWith(line, "Finished in ") and self.numbered == .rspec) {
            self.numbered = .none;
            return true;
        }
        return false;
    }

    /// Mocha's `  1) Suite` / `       nested` / `         title:` and RSpec's
    /// `  1) Description`, each followed by the message.
    noinline fn numberedLine(self: *Recognizer, number: u64, line: []const u8, t: []const u8) bool {
        if (line[0] == ' ') {
            if (numberedEntry(t)) |title| {
                self.numbered_name.clearRetainingCapacity();
                self.numbered_name.appendSlice(self.arena, title) catch return self.noMemory(true);
                self.numbered_line = number;
                self.numbered_open = true;
                if (self.numbered == .rspec) return self.closeNumbered();
                if (endsWith(title, ":")) return self.closeNumbered();
                return true;
            }
            if (self.numbered_open and self.numbered == .mocha) {
                self.numbered_name.append(self.arena, ' ') catch return self.noMemory(true);
                self.numbered_name.appendSlice(self.arena, trim(t)) catch return self.noMemory(true);
                if (endsWith(t, ":")) return self.closeNumbered();
                return true;
            }
        }
        if (line[0] != ' ' and self.numbered == .rspec and !startsWith(line, "rspec ")) {
            if (startsWith(line, "Finished in ") or std.mem.eql(u8, line, "Failed examples:")) self.numbered = .none;
        }
        return false;
    }

    noinline fn closeNumbered(self: *Recognizer) bool {
        self.numbered_open = false;
        const framework: Framework = if (self.numbered == .mocha) .mocha else .rspec;
        const name = std.mem.trimEnd(u8, self.numbered_name.items, ":");
        const index = self.addNested(framework, name, self.numbered_line);
        if (index) |i| self.pending = .{ .reason = i };
        return true;
    }

    /// Compiler-style errors with a location: `src/a.c:10:5: error: ...`,
    /// `src/a.ts(3,5): error TS2322: ...`, rustc's `error[E0308]: ...`
    /// followed by `--> src/main.rs:4:5`, and Python tracebacks.
    noinline fn generic(self: *Recognizer, number: u64, line: []const u8, t: []const u8) bool {
        if (startsWith(line, "Traceback (most recent call last)")) {
            self.traceback = true;
            self.traceback_location = null;
            return true;
        }
        if (startsWith(t, "error[") or startsWith(t, "error: ")) {
            self.pending = .{ .rust_location = .{ .message = self.dupe(t), .line = number } };
            return true;
        }
        for ([_][]const u8{ ": error", ": fatal error" }) |marker| {
            if (find(t, marker)) |at| {
                var location = t[0..at];
                // TypeScript: `path(3,5)`.
                if (endsWith(location, ")")) {
                    if (std.mem.lastIndexOfScalar(u8, location, '(')) |open| {
                        const inside = location[open + 1 .. location.len - 1];
                        if (std.mem.indexOfScalar(u8, inside, ',')) |comma| {
                            location = self.concat(&.{ location[0..open], ":", inside[0..comma], ":", inside[comma + 1 ..] });
                        }
                    }
                }
                if (!looksLikeLocation(location)) return false;
                const index = self.add(.generic, location, number);
                self.setLocation(index, location);
                self.setReason(index, t[at + 2 ..]);
                return true;
            }
        }
        return false;
    }
};

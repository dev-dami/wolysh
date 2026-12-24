//! Reports the failed tests in a text, and counts its kinds of line.

const std = @import("std");
const lines_mod = @import("lines.zig");
const text_mod = @import("text.zig");
const classify_mod = @import("classify.zig");
const failure = @import("failure.zig");
const recognizer = @import("recognizer.zig");

const Allocator = std.mem.Allocator;
const testing = std.testing;

const LineIterator = lines_mod.LineIterator;
const Cleaner = text_mod.Cleaner;
const classify = classify_mod.classify;
const FrameworkSet = failure.FrameworkSet;
const Failure = failure.Failure;
const Counts = failure.Counts;
const Report = failure.Report;
const Recognizer = recognizer.Recognizer;

// --- failures ----------------------------------------------------------------------

/// Failed tests and checks, recognised per framework: cargo test, pytest,
/// go test, Jest, Vitest, Zig's test runner and build system, unittest,
/// Maven/Gradle (JUnit), Mocha and RSpec, plus compiler-style errors that
/// name a `file:line` for anything else. One pass; each line costs a few
/// prefix and suffix comparisons, and only failures allocate.
pub fn failures(arena: Allocator, text: []const u8) Allocator.Error!Report {
    var r = Recognizer{ .arena = arena };
    var cleaner = Cleaner.init(arena);
    var it = LineIterator.init(text);
    while (it.next()) |line| {
        const cleaned = try cleaner.cleanLine(text, line);
        r.feed(line.number, cleaned, classify(cleaned));
    }
    if (r.out_of_memory) return error.OutOfMemory;
    return r.report();
}

pub const Stats = struct {
    lines: u64 = 0,
    bytes: u64 = 0,
    error_lines: u64 = 0,
    failure_lines: u64 = 0,
    warning_lines: u64 = 0,
    first_error: ?u64 = null,
    first_failure: ?u64 = null,
    first_warning: ?u64 = null,
    longest_line: u64 = 0,
    frameworks: FrameworkSet = .initEmpty(),
};

/// Line and byte counts, how many lines `classify` calls errors, failures
/// and warnings (and where each first appears), and the test frameworks
/// whose output appears.
pub fn stats(arena: Allocator, text: []const u8) Allocator.Error!Stats {
    var s = Stats{ .bytes = text.len };
    var r = Recognizer{ .arena = arena };
    var cleaner = Cleaner.init(arena);
    var it = LineIterator.init(text);
    while (it.next()) |line| {
        const cleaned = try cleaner.cleanLine(text, line);
        const kind = classify(cleaned);
        s.longest_line = @max(s.longest_line, line.end - line.start);
        switch (kind) {
            .@"error" => {
                s.error_lines += 1;
                if (s.first_error == null) s.first_error = line.number;
            },
            .failure => {
                s.failure_lines += 1;
                if (s.first_failure == null) s.first_failure = line.number;
            },
            .warning => {
                s.warning_lines += 1;
                if (s.first_warning == null) s.first_warning = line.number;
            },
            else => {},
        }
        r.feed(line.number, cleaned, kind);
    }
    if (r.out_of_memory) return error.OutOfMemory;
    s.lines = it.number;
    s.frameworks = r.frameworks;
    return s;
}

/// Checks the failures and counts found in `text`; returns the status.
fn expectFailures(text: []const u8, want: []const Failure, counts: Counts) !u8 {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const report = try failures(arena_state.allocator(), text);
    errdefer for (report.failures) |f| std.debug.print("got {s} {s} line {d} at {?s}: {?s}\n", .{ @tagName(f.framework), f.name, f.line, f.location, f.reason });
    try testing.expectEqual(want.len, report.failures.len);
    for (want, report.failures) |w, got| {
        try testing.expectEqual(w.framework, got.framework);
        try testing.expectEqualStrings(w.name, got.name);
        try testing.expectEqual(w.line, got.line);
        if (w.location) |location| try testing.expectEqualStrings(location, got.location orelse "");
        if (w.reason) |reason| try testing.expectEqualStrings(reason, got.reason orelse "");
    }
    try testing.expectEqual(counts, report.counts);
    return report.status();
}

test "cargo test failures, panics and the failures list" {
    const text =
        \\   Compiling rcrate v0.1.0 (/work/rcrate)
        \\    Finished `test` profile [unoptimized + debuginfo] target(s) in 0.89s
        \\     Running unittests src/lib.rs (target/debug/deps/rcrate-597d8a4ee52794e1)
        \\
        \\running 4 tests
        \\test tests::slow ... ignored
        \\test tests::it_works ... ok
        \\test tests::it_fails ... FAILED
        \\test tests::it_panics ... FAILED
        \\
        \\failures:
        \\
        \\---- tests::it_fails stdout ----
        \\
        \\thread 'tests::it_fails' (21935) panicked at src/lib.rs:6:29:
        \\assertion `left == right` failed
        \\  left: 4
        \\ right: 5
        \\note: run with `RUST_BACKTRACE=1` environment variable to display a backtrace
        \\
        \\---- tests::it_panics stdout ----
        \\thread 'tests::it_panics' panicked at 'connection refused by server', src/lib.rs:7:30
        \\
        \\
        \\failures:
        \\    tests::it_fails
        \\    tests::it_panics
        \\    tests::only_listed
        \\
        \\test result: FAILED. 1 passed; 3 failed; 1 ignored; 0 measured; 0 filtered out; finished in 0.19s
        \\
        \\error: test failed, to rerun pass `--lib`
    ;
    const status = try expectFailures(text, &.{
        .{ .framework = .cargo, .name = "tests::it_fails", .line = 8, .location = "src/lib.rs:6:29", .reason = "assertion `left == right` failed" },
        .{ .framework = .cargo, .name = "tests::it_panics", .line = 9, .location = "src/lib.rs:7:30", .reason = "connection refused by server" },
        .{ .framework = .cargo, .name = "tests::only_listed", .line = 28 },
    }, .{ .passed = 1, .failed = 3, .skipped = 1 });
    try testing.expectEqual(@as(u8, 1), status);
}

test "pytest summary, verbose and error lines" {
    const text =
        \\============================= test session starts ==============================
        \\collecting ... collected 4 items
        \\
        \\test_mod.py::TestMath::test_add FAILED                                   [ 25%]
        \\test_mod.py::TestMath::test_ok PASSED                                    [ 50%]
        \\test_mod.py::TestMath::test_skip SKIPPED (later)                         [ 75%]
        \\test_db.py::test_connect ERROR                                           [100%]
        \\
        \\=================================== FAILURES ===================================
        \\______________________________ TestMath.test_add _______________________________
        \\E       AssertionError: 2 != 3
        \\test_mod.py:5: AssertionError
        \\=========================== short test summary info ============================
        \\FAILED test_mod.py::TestMath::test_add - AssertionError: 2 != 3
        \\ERROR test_db.py::test_connect - ConnectionRefusedError: [Errno 111] Connection refused
        \\=============== 1 failed, 1 passed, 1 skipped, 1 error in 0.02s ===============
    ;
    _ = try expectFailures(text, &.{
        .{ .framework = .pytest, .name = "test_mod.py::TestMath::test_add", .line = 4, .reason = "AssertionError: 2 != 3" },
        .{ .framework = .pytest, .name = "test_db.py::test_connect", .line = 7, .reason = "ConnectionRefusedError: [Errno 111] Connection refused" },
    }, .{ .passed = 1, .failed = 2, .skipped = 1 });
}

test "go test failures with logs, subtests and build failures" {
    const verbose =
        \\=== RUN   TestAdd
        \\    add_test.go:5: expected 4, got 3
        \\--- FAIL: TestAdd (0.00s)
        \\=== RUN   TestSub
        \\--- PASS: TestSub (0.00s)
        \\=== RUN   TestTable
        \\=== RUN   TestTable/case_1
        \\    add_test.go:9: boom in case 1
        \\=== RUN   TestTable/case_2
        \\--- FAIL: TestTable (0.00s)
        \\    --- FAIL: TestTable/case_1 (0.00s)
        \\    --- PASS: TestTable/case_2 (0.00s)
        \\    --- SKIP: TestTable/case_3 (0.00s)
        \\FAIL
        \\
    ++ "FAIL\texample.com/m\t0.002s\nFAIL\texample.com/broken [build failed]\n";
    _ = try expectFailures(verbose, &.{
        .{ .framework = .go, .name = "TestAdd", .line = 3, .location = "add_test.go:5", .reason = "expected 4, got 3" },
        .{ .framework = .go, .name = "TestTable", .line = 10 },
        .{ .framework = .go, .name = "TestTable/case_1", .line = 11, .location = "add_test.go:9", .reason = "boom in case 1" },
        .{ .framework = .go, .name = "example.com/broken", .line = 16, .reason = "build failed" },
    }, .{ .passed = 2, .failed = 3, .skipped = 1 });

    const quiet =
        \\--- FAIL: TestAdd (0.00s)
        \\    add_test.go:5: expected 4, got 3
        \\FAIL
        \\
    ++ "FAIL\texample.com/m\t0.003s\n";
    _ = try expectFailures(quiet, &.{
        .{ .framework = .go, .name = "TestAdd", .line = 1, .location = "add_test.go:5", .reason = "expected 4, got 3" },
    }, .{ .failed = 1 });
}

test "jest and vitest failures" {
    const jest =
        \\FAIL jt/sum.test.js
        \\  sum
        \\    ✕ adds 1 + 2 to equal 3 (3 ms)
        \\    ✓ works (1 ms)
        \\
        \\  ● sum › adds 1 + 2 to equal 3
        \\
        \\    expect(received).toBe(expected) // Object.is equality
        \\
        \\    Expected: 4
        \\    Received: 3
        \\
        \\PASS jt/ok.test.js
        \\Test Suites: 1 failed, 1 passed, 2 total
        \\Tests:       1 failed, 1 skipped, 2 passed, 4 total
        \\Snapshots:   0 total
    ;
    _ = try expectFailures(jest, &.{
        .{ .framework = .jest, .name = "jt/sum.test.js", .line = 1 },
        .{ .framework = .jest, .name = "sum › adds 1 + 2 to equal 3", .line = 3, .reason = "expect(received).toBe(expected) // Object.is equality" },
    }, .{ .passed = 2, .failed = 1, .skipped = 1 });

    const vitest = "\n \x1b[1m\x1b[46m RUN \x1b[49m\x1b[22m v3.2.7\n\n" ++
        " \x1b[31m❯\x1b[39m sum.test.mjs (3 tests | 1 failed | 1 skipped) 19ms\n" ++
        "\x1b[31m   \x1b[31m×\x1b[31m sum\x1b[2m > \x1b[22madds\x1b[39m\x1b[32m 15\x1b[2mms\x1b[22m\x1b[39m\n" ++
        "\x1b[31m     → expected 3 to be 4 // Object.is equality\x1b[39m\n" ++
        "\x1b[41m\x1b[1m FAIL \x1b[22m\x1b[49m sum.test.mjs\x1b[2m > \x1b[22msum\x1b[2m > \x1b[22madds\n" ++
        "\x1b[31m\x1b[1mAssertionError\x1b[22m: expected 3 to be 4 // Object.is equality\x1b[39m\n" ++
        "\x1b[2m Test Files \x1b[22m \x1b[1m\x1b[31m1 failed\x1b[39m\x1b[22m\x1b[90m (1)\x1b[39m\n" ++
        "\x1b[2m      Tests \x1b[22m \x1b[1m\x1b[31m1 failed\x1b[39m\x1b[22m\x1b[2m | \x1b[22m\x1b[1m\x1b[32m1 passed\x1b[39m\x1b[22m\x1b[2m | \x1b[22m\x1b[33m1 skipped\x1b[39m\x1b[90m (3)\x1b[39m\n";
    _ = try expectFailures(vitest, &.{
        .{ .framework = .vitest, .name = "sum.test.mjs > sum > adds", .line = 5, .reason = "expected 3 to be 4 // Object.is equality" },
    }, .{ .passed = 1, .failed = 1, .skipped = 1 });
}

test "zig test runner and build system failures" {
    const runner =
        \\1/3 main.test.adds...OK
        \\2/3 main.test.fails...expected 5, found 4
        \\FAIL (TestExpectedEqual)
        \\/opt/zig/lib/std/testing.zig:118:17: 0x1233334 in expectEqualInner__anon_43233 (std.zig)
        \\                return error.TestExpectedEqual;
        \\3/3 main.test.skipped...SKIP
        \\4/4 main.test.other...FAIL (TestUnexpectedResult)
        \\1 passed; 1 skipped; 2 failed.
    ;
    _ = try expectFailures(runner, &.{
        .{ .framework = .zig, .name = "main.test.fails", .line = 2, .reason = "expected 5, found 4" },
        .{ .framework = .zig, .name = "main.test.other", .line = 7, .reason = "TestUnexpectedResult" },
    }, .{ .passed = 1, .failed = 2, .skipped = 1 });

    const build =
        \\test
        \\+- run test 1 pass, 1 skip, 1 fail (3 total)
        \\error: 'main.test.fails' failed:
        \\       expected 5, found 4
        \\       /opt/zig/lib/std/testing.zig:118:17: 0x1233334 in expectEqualInner__anon_43225 (std.zig)
        \\failed command: ./.zig-cache/o/1fb98fe5c873579f714d47260228c689/test --seed=0x31374107 --listen=-
        \\
        \\Build Summary: 1/3 steps succeeded (1 failed); 1/3 tests passed (1 skipped, 1 failed)
        \\error: the following build command failed with exit code 1:
    ;
    _ = try expectFailures(build, &.{
        .{ .framework = .zig, .name = "main.test.fails", .line = 3, .reason = "expected 5, found 4" },
    }, .{ .passed = 1, .failed = 1, .skipped = 1 });
}

test "unittest failures take their reason and location from the traceback" {
    const text =
        \\test_add (test_mod.TestMath.test_add) ... FAIL
        \\test_ok (test_mod.TestMath.test_ok) ... ok
        \\test_skip (test_mod.TestMath.test_skip) ... skipped 'later'
        \\
        \\======================================================================
        \\ERROR: test_error (test_mod.TestMath.test_error)
        \\----------------------------------------------------------------------
        \\Traceback (most recent call last):
        \\  File "/work/py/test_mod.py", line 9, in test_error
        \\    raise ConnectionError("connection refused")
        \\ConnectionError: connection refused
        \\
        \\======================================================================
        \\FAIL: test_add (test_mod.TestMath.test_add)
        \\----------------------------------------------------------------------
        \\Traceback (most recent call last):
        \\  File "/work/py/test_mod.py", line 5, in test_add
        \\    self.assertEqual(1 + 1, 3)
        \\    ~~~~~~~~~~~~~~~~^^^^^^^^^^
        \\AssertionError: 2 != 3
        \\
        \\----------------------------------------------------------------------
        \\Ran 4 tests in 0.001s
        \\
        \\FAILED (failures=1, errors=1, skipped=1)
    ;
    _ = try expectFailures(text, &.{
        .{ .framework = .unittest, .name = "test_add (test_mod.TestMath.test_add)", .line = 1, .location = "/work/py/test_mod.py:5", .reason = "AssertionError: 2 != 3" },
        .{ .framework = .unittest, .name = "test_error (test_mod.TestMath.test_error)", .line = 6, .location = "/work/py/test_mod.py:9", .reason = "ConnectionError: connection refused" },
    }, .{ .passed = 1, .failed = 2, .skipped = 1 });
}

test "maven surefire and gradle failures" {
    const maven =
        \\[INFO] -------------------------------------------------------
        \\[INFO]  T E S T S
        \\[INFO] -------------------------------------------------------
        \\[INFO] Running com.example.AppTest
        \\[ERROR] Tests run: 3, Failures: 1, Errors: 1, Skipped: 1, Time elapsed: 0.034 s <<< FAILURE! -- in com.example.AppTest
        \\[ERROR] com.example.AppTest.testAdd -- Time elapsed: 0.005 s <<< FAILURE!
        \\org.opentest4j.AssertionFailedError: expected: <3> but was: <4>
    ++ "\n\tat org.junit.jupiter.api.AssertionFailureBuilder.build(AssertionFailureBuilder.java:151)\n" ++
        \\
        \\[ERROR] testDb(com.example.AppTest)  Time elapsed: 0.001 s  <<< ERROR!
        \\java.net.ConnectException: Connection refused
        \\
        \\[INFO] Results:
        \\[ERROR] Failures:
        \\[ERROR]   AppTest.testAdd:12 expected: <3> but was: <4>
        \\[ERROR] Tests run: 3, Failures: 1, Errors: 1, Skipped: 1
        \\[INFO] BUILD FAILURE
    ;
    _ = try expectFailures(maven, &.{
        .{ .framework = .junit, .name = "com.example.AppTest.testAdd", .line = 6, .reason = "org.opentest4j.AssertionFailedError: expected: <3> but was: <4>" },
        .{ .framework = .junit, .name = "testDb(com.example.AppTest)", .line = 10, .reason = "java.net.ConnectException: Connection refused" },
    }, .{ .passed = 0, .failed = 2, .skipped = 1 });

    const gradle =
        \\> Task :test FAILED
        \\
        \\AppTest > testAdd() FAILED
        \\    org.opentest4j.AssertionFailedError at AppTest.java:12
        \\
        \\AppTest > testOk() PASSED
        \\
        \\3 tests completed, 1 failed, 1 skipped
        \\
        \\FAILURE: Build failed with an exception.
    ;
    _ = try expectFailures(gradle, &.{
        .{ .framework = .junit, .name = "AppTest > testAdd()", .line = 3, .reason = "org.opentest4j.AssertionFailedError at AppTest.java:12" },
    }, .{ .passed = 1, .failed = 1, .skipped = 1 });
}

test "mocha and rspec failures" {
    const mocha =
        \\  Array
        \\    #indexOf()
        \\      ✔ should return -1 when the value is not present
        \\      1) should fail
        \\      - pending one
        \\
        \\
        \\  1 passing (5ms)
        \\  1 pending
        \\  1 failing
        \\
        \\  1) Array
        \\       #indexOf()
        \\         should fail:
        \\
        \\      AssertionError [ERR_ASSERTION]: 1 == 2
        \\      + expected - actual
        \\
        \\      at Context.<anonymous> (mt/array.test.js:5:44)
    ;
    _ = try expectFailures(mocha, &.{
        .{ .framework = .mocha, .name = "Array #indexOf() should fail", .line = 12, .reason = "AssertionError [ERR_ASSERTION]: 1 == 2" },
    }, .{ .passed = 1, .failed = 1, .skipped = 1 });

    const rspec =
        \\F.*
        \\
        \\Failures:
        \\
        \\  1) Calculator adds numbers
        \\     Failure/Error: expect(1 + 1).to eq(3)
        \\
        \\       expected: 3
        \\            got: 2
        \\     # ./spec/calc_spec.rb:4:in `block (2 levels) in <top (required)>'
        \\
        \\Finished in 0.01 seconds (files took 0.1 seconds to load)
        \\3 examples, 1 failure, 1 pending
        \\
        \\Failed examples:
        \\
        \\rspec ./spec/calc_spec.rb:3 # Calculator adds numbers
    ;
    _ = try expectFailures(rspec, &.{
        .{ .framework = .rspec, .name = "Calculator adds numbers", .line = 5, .location = "./spec/calc_spec.rb:3", .reason = "Failure/Error: expect(1 + 1).to eq(3)" },
    }, .{ .passed = 1, .failed = 1, .skipped = 1 });
}

test "compiler errors and tracebacks without a test framework" {
    const text =
        \\   Compiling demo v0.1.0
        \\error[E0308]: mismatched types
        \\ --> src/main.rs:4:5
        \\  |
        \\src/util.c:10:5: error: expected ';' before '}' token
        \\src/app.ts(3,7): error TS2322: Type 'string' is not assignable to type 'number'.
        \\src/main.zig:3:16: error: use of undeclared identifier 'x'
        \\error: could not compile `demo` (bin "demo") due to 1 previous error
        \\Traceback (most recent call last):
        \\  File "/work/tool.py", line 12, in <module>
        \\    main()
        \\  File "/work/tool.py", line 8, in main
        \\    raise RuntimeError("boom")
        \\RuntimeError: boom
    ;
    const status = try expectFailures(text, &.{
        .{ .framework = .generic, .name = "src/main.rs:4:5", .line = 2, .reason = "error[E0308]: mismatched types" },
        .{ .framework = .generic, .name = "src/util.c:10:5", .line = 5, .reason = "error: expected ';' before '}' token" },
        .{ .framework = .generic, .name = "src/app.ts:3:7", .line = 6, .reason = "error TS2322: Type 'string' is not assignable to type 'number'." },
        .{ .framework = .generic, .name = "src/main.zig:3:16", .line = 7, .reason = "error: use of undeclared identifier 'x'" },
        .{ .framework = .generic, .name = "/work/tool.py:8", .line = 14, .reason = "RuntimeError: boom" },
    }, .{});
    try testing.expectEqual(@as(u8, 1), status);
}

test "failure status: none failed, and nothing recognised" {
    const passing = try expectFailures(
        \\running 2 tests
        \\test a ... ok
        \\test b ... ok
        \\
        \\test result: ok. 2 passed; 0 failed; 0 ignored; 0 measured; 0 filtered out
    , &.{}, .{ .passed = 2, .failed = 0, .skipped = 0 });
    try testing.expectEqual(@as(u8, 0), passing);

    const unknown = try expectFailures("hello\nworld\n", &.{}, .{});
    try testing.expectEqual(@as(u8, 2), unknown);
}

test "stats count lines, kinds and frameworks" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const s = try stats(arena_state.allocator(),
        \\running 2 tests
        \\warning: unused import
        \\test a ... ok
        \\test b ... FAILED
        \\error: test failed
        \\
    );
    try testing.expectEqual(@as(u64, 5), s.lines);
    try testing.expectEqual(@as(u64, 1), s.warning_lines);
    try testing.expectEqual(@as(u64, 1), s.failure_lines);
    try testing.expectEqual(@as(u64, 1), s.error_lines);
    try testing.expectEqual(@as(?u64, 4), s.first_failure);
    try testing.expectEqual(@as(?u64, 5), s.first_error);
    try testing.expect(s.frameworks.contains(.cargo));
    try testing.expectEqual(@as(u64, 22), s.longest_line);
}

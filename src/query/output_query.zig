//! Small questions about large command output: "which tests failed", "show
//! me the errors", "find the line about `connection refused`", answered
//! within a byte budget so an agent does not have to read the whole log.
//!
//! Everything here is a pure function of a byte slice: no shell state, no
//! I/O. Each query is one forward pass that splits lines 64 bytes at a time
//! with vector compares and allocates only for what it keeps, so a file of
//! hundreds of megabytes costs about as much as reading it. The recognisers
//! are prefix and suffix checks, not regexes; `grep` with `.regex` uses the
//! linear-time matcher in `regex.zig` (whose back-reference fallback gives up
//! after a fixed amount of work).
//!
//! Lines end at `\n`; a `\r` before it is dropped. Matching always looks at a
//! line as a terminal would show it: ANSI escape sequences removed and, for a
//! line redrawn with bare carriage returns (progress bars), only its last
//! segment. Output shows the same cleaned text unless a caller asks for raw
//! lines.

const lines_mod = @import("output_query/lines.zig");
const text_mod = @import("output_query/text.zig");
const classify_mod = @import("output_query/classify.zig");
const format = @import("output_query/format.zig");
const budget_mod = @import("output_query/budget.zig");
const search = @import("output_query/search.zig");
const failure = @import("output_query/failure.zig");
const failures_mod = @import("output_query/failures.zig");

pub const Error = lines_mod.Error;
pub const Line = lines_mod.Line;
pub const LineIterator = lines_mod.LineIterator;
pub const countLines = lines_mod.countLines;
pub const lineAt = lines_mod.lineAt;
pub const context = lines_mod.context;
pub const Cleaner = text_mod.Cleaner;
pub const cleanAlloc = text_mod.cleanAlloc;
pub const Kind = classify_mod.Kind;
pub const classify = classify_mod.classify;
pub const writeJsonString = format.writeJsonString;
pub const jsonStringLen = format.jsonStringLen;
pub const put = format.put;
pub const putByte = format.putByte;
pub const formatNumber = format.formatNumber;
pub const writeNumber = format.writeNumber;
pub const writeSigned = format.writeSigned;
pub const writeGrouped = format.writeGrouped;
pub const parseNumber = format.parseNumber;
pub const Format = budget_mod.Format;
pub const BudgetOptions = budget_mod.BudgetOptions;
pub const budget = budget_mod.budget;
pub const FindMatch = search.FindMatch;
pub const FindResult = search.FindResult;
pub const fuzzyFind = search.fuzzyFind;
pub const GrepOptions = search.GrepOptions;
pub const Span = search.Span;
pub const GrepMatch = search.GrepMatch;
pub const GrepResult = search.GrepResult;
pub const grep = search.grep;
pub const Framework = failure.Framework;
pub const FrameworkSet = failure.FrameworkSet;
pub const Failure = failure.Failure;
pub const Counts = failure.Counts;
pub const Report = failure.Report;
pub const max_failures = failure.max_failures;
pub const failures = failures_mod.failures;
pub const Stats = failures_mod.Stats;
pub const stats = failures_mod.stats;

test {
    _ = @import("output_query/lines.zig");
    _ = @import("output_query/text.zig");
    _ = @import("output_query/classify.zig");
    _ = @import("output_query/format.zig");
    _ = @import("output_query/budget.zig");
    _ = @import("output_query/search.zig");
    _ = @import("output_query/failure.zig");
    _ = @import("output_query/recognizer.zig");
    _ = @import("output_query/recognizer_text.zig");
    _ = @import("output_query/failures.zig");
}

//! The text a job line shows for a pipeline. Bash prints it from its own
//! syntax tree, not from the source: single spaces, `; ` between the commands
//! of a list, `( list )` for a subshell, `{ list; }` for a group, and compound
//! commands spread over lines with four spaces of indent per level. This
//! module renders the tree the same way, so `jobs` matches Bash for the
//! forms a job can name. It runs once, when a job is created.
//!
//! Known gap against Bash: native wsh statements (`let`, expression
//! conditions) have no Bash form and are left out, and a native `fn` keeps its
//! source text.

const std = @import("std");
const ast = @import("ast.zig");

const List = std.ArrayList(u8);
const Error = std.mem.Allocator.Error;

/// What precedes a pipeline's commands: `time` and `!`.
pub const Header = struct {
    negate: bool = false,
    time: ast.TimeMode = .none,
};

/// The text of one backgrounded pipeline. Bash keeps `time` and prints `!`
/// only for a lone subshell, group or compound command; a simple command or
/// a multi-command pipeline loses it.
pub fn pipelineText(arena: std.mem.Allocator, commands: []const ast.Command, header: Header) Error![]const u8 {
    var out: List = .empty;
    try timeText(arena, &out, header.time);
    if (header.negate and commands.len == 1) {
        const cmd = commands[0];
        if (cmd.subshell != null or cmd.group != null or cmd.compound != null) try out.appendSlice(arena, "! ");
    }
    try commandsText(arena, &out, commands, 0);
    return out.toOwnedSlice(arena);
}

/// The text of a whole `a && b || c` list that runs as one background job.
pub fn chainText(arena: std.mem.Allocator, chain: ast.Pipeline) Error![]const u8 {
    var out: List = .empty;
    try pipelineNodeText(arena, &out, chain, 0);
    return out.toOwnedSlice(arena);
}

fn timeText(arena: std.mem.Allocator, out: *List, mode: ast.TimeMode) Error!void {
    switch (mode) {
        .none => {},
        .default => try out.appendSlice(arena, "time "),
        .posix => try out.appendSlice(arena, "time -p "),
    }
}

fn indent(arena: std.mem.Allocator, out: *List, level: usize) Error!void {
    try out.appendNTimes(arena, ' ', level);
}

fn commandsText(arena: std.mem.Allocator, out: *List, commands: []const ast.Command, level: usize) Error!void {
    for (commands, 0..) |cmd, i| {
        if (i != 0) try out.appendSlice(arena, " | ");
        try commandText(arena, out, cmd, level);
    }
}

fn pipelineNodeText(arena: std.mem.Allocator, out: *List, pipeline: ast.Pipeline, level: usize) Error!void {
    try timeText(arena, out, pipeline.time);
    if (pipeline.negate) try out.appendSlice(arena, "! ");
    try commandsText(arena, out, pipeline.commands, level);
    for (pipeline.links) |link| {
        try out.appendSlice(arena, if (link.op == .and_) " && " else " || ");
        try pipelineNodeText(arena, out, link.pipeline, level);
    }
}

fn commandText(arena: std.mem.Allocator, out: *List, cmd: ast.Command, level: usize) Error!void {
    var first = true;
    for (cmd.assigns) |assignment| {
        if (!first) try out.append(arena, ' ');
        first = false;
        try out.appendSlice(arena, assignment.name);
        if (assignment.index) |subscript| {
            try out.append(arena, '[');
            try out.appendSlice(arena, subscript);
            try out.append(arena, ']');
        }
        try out.appendSlice(arena, if (assignment.append) "+=" else "=");
        try out.appendSlice(arena, assignment.value);
    }
    for (cmd.words) |word| {
        if (!first) try out.append(arena, ' ');
        first = false;
        try out.appendSlice(arena, word);
    }
    if (cmd.subshell) |stmts| {
        try out.appendSlice(arena, "( ");
        try listText(arena, out, stmts, level);
        try out.appendSlice(arena, " )");
    } else if (cmd.group) |stmts| {
        try out.appendSlice(arena, "{ ");
        try listText(arena, out, stmts, level);
        // A list ending in `&` or in a here-document already has its terminator.
        if (out.items.len == 0 or (out.items[out.items.len - 1] != '&' and out.items[out.items.len - 1] != '\n')) try out.append(arena, ';');
        try out.appendSlice(arena, " }");
    } else if (cmd.compound) |compound| {
        try compoundText(arena, out, compound, level);
    }
    try redirectsText(arena, out, cmd.redirects);
}

/// The redirections in order, then the bodies of any here-documents: Bash
/// prints those after the whole command, so `cmd <<E > f` shows `> f` before
/// the body.
fn redirectsText(arena: std.mem.Allocator, out: *List, redirects: []const ast.Redirect) Error!void {
    var heredocs = false;
    for (redirects) |item| {
        if (item.implied) continue;
        try out.append(arena, ' ');
        try redirectText(arena, out, item);
        if (item.kind == .here_doc) heredocs = true;
    }
    if (!heredocs) return;
    try out.append(arena, '\n');
    for (redirects) |item| {
        if (item.kind != .here_doc) continue;
        try out.appendSlice(arena, item.body);
        if (item.body.len != 0 and item.body[item.body.len - 1] != '\n') try out.append(arena, '\n');
        try out.appendSlice(arena, item.target);
        try out.append(arena, '\n');
    }
}

/// `a; b & c`: no terminator after the last item unless it is `&`.
fn listText(arena: std.mem.Allocator, out: *List, stmts: []const ast.Stmt, level: usize) Error!void {
    var wrote = false;
    for (stmts) |stmt| {
        if (!hasText(stmt)) continue;
        if (wrote) {
            const last = out.items[out.items.len - 1];
            if (last != '&' and last != '\n') try out.append(arena, ';');
            try out.append(arena, ' ');
        }
        try stmtText(arena, out, stmt, level);
        wrote = true;
    }
}

/// The lines of a loop or `if` body: each item ends in `;` and the whole body
/// sits one level deeper than its keyword.
fn bodyText(arena: std.mem.Allocator, out: *List, stmts: []const ast.Stmt, level: usize) Error!void {
    try out.append(arena, '\n');
    try indent(arena, out, level + 4);
    var wrote = false;
    for (stmts) |stmt| {
        if (!hasText(stmt)) continue;
        if (wrote) try out.append(arena, ' ');
        try stmtText(arena, out, stmt, level + 4);
        const last = out.items[out.items.len - 1];
        if (last != '&' and last != '\n') try out.append(arena, ';');
        wrote = true;
    }
    try out.append(arena, '\n');
    try indent(arena, out, level);
}

fn hasText(stmt: ast.Stmt) bool {
    return switch (stmt) {
        .pipeline, .fn_decl, .break_, .continue_ => true,
        // Only a status Bash can spell: none, a number or a `$` word.
        .return_ => |value| returnWord(value) != null,
        else => false,
    };
}

fn stmtText(arena: std.mem.Allocator, out: *List, stmt: ast.Stmt, level: usize) Error!void {
    switch (stmt) {
        .pipeline => |pipeline| {
            try pipelineNodeText(arena, out, pipeline, level);
            if (pipeline.background) try out.appendSlice(arena, " &");
        },
        .fn_decl => |decl| try functionText(arena, out, decl, level),
        .break_ => |n| try keywordCount(arena, out, "break", n),
        .continue_ => |n| try keywordCount(arena, out, "continue", n),
        .return_ => |value| {
            try out.appendSlice(arena, "return");
            if (value) |expr| switch (expr.*) {
                .int => |n| try out.print(arena, " {d}", .{n}),
                .string => |word| try out.print(arena, " {s}", .{word}),
                .ident => |name| try out.print(arena, " {s}", .{name}),
                else => {},
            };
        },
        else => {},
    }
}

/// `return`, `return N` and `return $x` have Bash's spelling; null for any
/// other native expression.
fn returnWord(value: ?*ast.Expr) ?void {
    const expr = value orelse return {};
    return switch (expr.*) {
        .int, .string, .ident => {},
        else => null,
    };
}

/// `function f () \n{ \n    body\n}`: Bash reprints every definition this way,
/// with the body's commands one to a line.
fn functionText(arena: std.mem.Allocator, out: *List, decl: ast.FnDecl, level: usize) Error!void {
    const stmts = decl.body.stmts;
    const cmd: ast.Command = blk: {
        if (stmts.len == 1 and stmts[0] == .pipeline) {
            const pipeline = stmts[0].pipeline;
            if (pipeline.commands.len == 1 and !pipeline.background and pipeline.links.len == 0) {
                const only = pipeline.commands[0];
                if (only.group != null or only.subshell != null or only.compound != null) break :blk only;
            }
        }
        // A native `fn` has no Bash form.
        return out.appendSlice(arena, decl.source);
    };
    try out.print(arena, "function {s} () \n", .{decl.name});
    try indent(arena, out, level);
    try out.appendSlice(arena, "{ \n");
    if (cmd.group) |body| {
        try functionBody(arena, out, body, level + 4);
    } else {
        // `f() ( list )`: the command, with its redirections, sits inside the braces.
        try indent(arena, out, level + 4);
        try commandText(arena, out, cmd, level + 4);
        try out.append(arena, '\n');
        try indent(arena, out, level);
        try out.append(arena, '}');
        return;
    }
    try out.append(arena, '\n');
    try indent(arena, out, level);
    try out.append(arena, '}');
    try redirectsText(arena, out, cmd.redirects);
}

fn functionBody(arena: std.mem.Allocator, out: *List, stmts: []const ast.Stmt, level: usize) Error!void {
    var wrote = false;
    for (stmts) |stmt| {
        if (!hasText(stmt)) continue;
        if (wrote) {
            const last = out.items[out.items.len - 1];
            if (last == '&') {
                try out.append(arena, ' ');
            } else {
                try out.appendSlice(arena, ";\n");
                try indent(arena, out, level);
            }
        } else {
            try indent(arena, out, level);
        }
        try stmtText(arena, out, stmt, level);
        wrote = true;
    }
}

fn keywordCount(arena: std.mem.Allocator, out: *List, word: []const u8, n: u32) Error!void {
    try out.appendSlice(arena, word);
    if (n > 1) try out.print(arena, " {d}", .{n});
}

/// What follows a loop's head: `sep` (a newline puts `do` on its own line),
/// then `do`, the body and `done`.
fn loopBody(arena: std.mem.Allocator, out: *List, stmts: []const ast.Stmt, level: usize, sep: []const u8) Error!void {
    try out.appendSlice(arena, sep);
    if (sep[sep.len - 1] == '\n') try indent(arena, out, level);
    try out.appendSlice(arena, "do");
    try bodyText(arena, out, stmts, level);
    try out.appendSlice(arena, "done");
}

fn conditionText(arena: std.mem.Allocator, out: *List, cond: ast.Condition, level: usize) Error!void {
    if (cond.list) |stmts| try listText(arena, out, stmts, level);
}

const max_elif_indent: usize = 32;

fn compoundText(arena: std.mem.Allocator, out: *List, compound: *const ast.Compound, level: usize) Error!void {
    switch (compound.kind) {
        .if_ => |first| {
            if (first.cond.list == null) return out.appendSlice(arena, compound.text);
            // An `elif` chain is printed as Bash does, each one nested in the
            // `else` of the one before, but in a loop so a long chain costs no stack.
            // The indent stops growing at `max_elif_indent` levels, as a chain of
            // thousands would otherwise print megabytes of spaces.
            var node = first;
            var depth: usize = 0;
            while (true) {
                const at = level + 4 * @as(usize, @min(depth, max_elif_indent));
                try out.appendSlice(arena, "if ");
                try conditionText(arena, out, node.cond, at);
                try out.appendSlice(arena, "; then");
                try bodyText(arena, out, node.then.stmts, at);
                const else_block = node.else_ orelse break;
                try out.appendSlice(arena, "else");
                if (node.else_is_elif) {
                    const nested = else_block.stmts[0].pipeline.commands[0].compound.?.kind.if_;
                    if (nested.cond.list != null) {
                        try out.append(arena, '\n');
                        try indent(arena, out, at + 4);
                        node = nested;
                        depth += 1;
                        continue;
                    }
                }
                try bodyText(arena, out, else_block.stmts, at);
                break;
            }
            while (true) {
                try out.appendSlice(arena, "fi");
                if (depth == 0) break;
                depth -= 1;
                try out.appendSlice(arena, ";\n");
                try indent(arena, out, level + 4 * @as(usize, @min(depth, max_elif_indent)));
            }
        },
        .while_ => |node| {
            if (node.cond.list == null) return out.appendSlice(arena, compound.text);
            try out.appendSlice(arena, if (node.until) "until " else "while ");
            try conditionText(arena, out, node.cond, level);
            try loopBody(arena, out, node.body.stmts, level, "; ");
        },
        .for_, .select_ => |node| {
            try out.print(arena, "{s} {s} in", .{ if (compound.kind == .for_) "for" else "select", node.name });
            for (node.items) |word| try out.print(arena, " {s}", .{word});
            try loopBody(arena, out, node.body.stmts, level, ";\n");
        },
        .arith_for => |node| {
            const t = " \t";
            try out.print(arena, "for (({s}; {s}; {s}))", .{ std.mem.trim(u8, node.init, t), std.mem.trim(u8, node.cond, t), std.mem.trim(u8, node.step, t) });
            try loopBody(arena, out, node.body.stmts, level, "\n");
        },
        .case_ => |node| {
            try out.print(arena, "case {s} in \n", .{node.word});
            for (node.items) |item| {
                try indent(arena, out, level + 4);
                for (item.patterns, 0..) |pattern, i| {
                    if (i != 0) try out.appendSlice(arena, " | ");
                    try out.appendSlice(arena, pattern);
                }
                try out.appendSlice(arena, ")\n");
                try indent(arena, out, level + 8);
                try listText(arena, out, item.body, level + 8);
                try out.append(arena, '\n');
                try indent(arena, out, level + 4);
                try out.appendSlice(arena, switch (item.next) {
                    .stop => ";;\n",
                    .fallthrough => ";&\n",
                    .test_next => ";;&\n",
                });
            }
            try indent(arena, out, level);
            try out.appendSlice(arena, "esac");
        },
        .statement => |stmt| try stmtText(arena, out, stmt, level),
        .cond => try testText(arena, out, compound.text),
        .arith => try out.appendSlice(arena, compound.text),
    }
}

/// `[[ ... ]]` as Bash reprints it: one space between words, whatever the
/// source had. Quoted text and the pattern after `=~` keep their spacing, as
/// Bash keeps them.
fn testText(arena: std.mem.Allocator, out: *List, text: []const u8) Error!void {
    var i: usize = 0;
    var pending_space = false;
    var after_regex_op = false;
    while (i < text.len) {
        const c = text[i];
        if (c == ' ' or c == '\t' or c == '\n') {
            pending_space = true;
            i += 1;
            continue;
        }
        if (pending_space and out.items.len != 0) try out.append(arena, ' ');
        pending_space = false;
        // One word: up to unquoted white space.
        const start = i;
        var depth: usize = 0;
        const regex = after_regex_op;
        while (i < text.len) {
            const w = text[i];
            if (w == '\\' and i + 1 < text.len) {
                i += 2;
                continue;
            }
            if (w == '\'' or w == '"') {
                i += 1;
                while (i < text.len and text[i] != w) : (i += 1) {
                    if (w == '"' and text[i] == '\\' and i + 1 < text.len) i += 1;
                }
                i += 1;
                continue;
            }
            if (regex) {
                if (w == '(') depth += 1;
                if (w == ')' and depth > 0) depth -= 1;
            }
            if ((w == ' ' or w == '\t' or w == '\n') and depth == 0) break;
            i += 1;
        }
        const end = @min(i, text.len);
        const word = text[start..end];
        after_regex_op = std.mem.eql(u8, word, "=~");
        try out.appendSlice(arena, word);
    }
}

/// `> file`, `2>> file`, `1>&2`, `0<&3`, `<<EOF`. Bash leaves out the
/// descriptor of `>`, `>>`, `>|`, `<`, `<<` and `<<<` when it is the default
/// one and always writes it for the duplicating operators and `<>`.
fn redirectText(arena: std.mem.Allocator, out: *List, item: ast.Redirect) Error!void {
    const always = item.kind.duplicates() or item.kind == .read_write;
    if (item.both) {
        try out.appendSlice(arena, if (item.kind == .out_append) "&>> " else "&> ");
        try out.appendSlice(arena, item.target);
        return;
    }
    // `>&file` (not a descriptor number) names no descriptor in Bash's text,
    // and `<&-` closes standard input as `0>&-`.
    if (item.kind == .out_dup and item.fd_var.len == 0 and item.targetFd() == 1 and !isDescriptorWord(item.target)) {
        try out.appendSlice(arena, ">&");
        try out.appendSlice(arena, item.target);
        return;
    }
    if (item.kind == .in_dup and item.fd_var.len == 0 and item.targetFd() == 0 and std.mem.eql(u8, item.target, "-")) {
        try out.appendSlice(arena, "0>&-");
        return;
    }
    if (item.fd_var.len != 0) {
        try out.append(arena, '{');
        try out.appendSlice(arena, item.fd_var);
        try out.append(arena, '}');
    } else {
        const fd = item.targetFd();
        const default_fd: i32 = if (item.kind.isInput()) 0 else 1;
        if (always or fd != default_fd) try out.print(arena, "{d}", .{fd});
    }
    const operator: []const u8 = switch (item.kind) {
        .out, .err_out => ">",
        .out_append, .err_append => ">>",
        .in => "<",
        .here_doc => if (item.strip_tabs) "<<-" else "<<",
        .here_string => "<<<",
        .out_dup, .err_dup => ">&",
        .in_dup => "<&",
        .clobber => ">|",
        .read_write => "<>",
    };
    try out.appendSlice(arena, operator);
    switch (item.kind) {
        .out_dup, .err_dup, .in_dup => try out.appendSlice(arena, item.target),
        // The body follows the whole command (see `redirectsText`); a quoted
        // delimiter is printed quoted.
        .here_doc => {
            if (!item.expand_body) try out.append(arena, '\'');
            try out.appendSlice(arena, item.target);
            if (!item.expand_body) try out.append(arena, '\'');
        },
        else => {
            try out.append(arena, ' ');
            try out.appendSlice(arena, item.target);
        },
    }
}

/// `2`, `-`, `3-`: what follows `>&` when it duplicates a descriptor.
fn isDescriptorWord(word: []const u8) bool {
    var digits = word;
    if (digits.len != 0 and digits[digits.len - 1] == '-') digits = digits[0 .. digits.len - 1];
    if (digits.len == 0) return word.len != 0;
    for (digits) |c| if (c < '0' or c > '9') return false;
    return true;
}

const parser_mod = @import("parser.zig");

fn firstText(arena: std.mem.Allocator, src: []const u8) ![]const u8 {
    var parser = parser_mod.Parser.init(arena, src);
    const program = try parser.parseProgram();
    const chain = program.stmts[0].pipeline;
    return pipelineText(arena, chain.commands, .{ .negate = chain.negate, .time = chain.time });
}

fn expectText(src: []const u8, want: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try firstText(arena_state.allocator(), src);
    try std.testing.expectEqualStrings(want, got);
}

test "subshells and groups print the way Bash does" {
    try expectText("( exit 3 )", "( exit 3 )");
    try expectText("(sleep 1;)", "( sleep 1 )");
    try expectText("( sleep 1;echo   x )", "( sleep 1; echo x )");
    try expectText("{ sleep 1; }", "{ sleep 1; }");
    try expectText("{ sleep 1 | cat; }", "{ sleep 1 | cat; }");
    try expectText("( ( sleep 1 ) )", "( ( sleep 1 ) )");
    try expectText("{ { sleep 1; }; }", "{ { sleep 1; }; }");
    try expectText("( sleep 1 && echo a || echo b )", "( sleep 1 && echo a || echo b )");
    try expectText("( sleep 1 & sleep 2 )", "( sleep 1 & sleep 2 )");
    try expectText("( sleep 1; sleep 2 &)", "( sleep 1; sleep 2 & )");
    try expectText("! ( sleep 1 ) | cat", "( sleep 1 ) | cat");
}

test "redirections follow the command" {
    try expectText("( exit 3 ) > /dev/null", "( exit 3 ) > /dev/null");
    try expectText("{ sleep 1; } 2>&1", "{ sleep 1; } 2>&1");
    try expectText("( sleep 1 ) 3>&1 >&2", "( sleep 1 ) 3>&1 1>&2");
    try expectText("( sleep 1 ) 1>> f 2>>g", "( sleep 1 ) >> f 2>> g");
    try expectText("( sleep 1 ) <<< hi", "( sleep 1 ) <<< hi");
    try expectText("sleep 1 <&0", "sleep 1 0<&0");
}

test "compound commands spread over lines" {
    try expectText("while true; do sleep 1; done", "while true; do\n    sleep 1;\ndone");
    try expectText("for i in 1 2; do sleep 1; done", "for i in 1 2;\ndo\n    sleep 1;\ndone");
    try expectText("for ((i=0;i<1;i++)); do sleep 1; done", "for ((i=0; i<1; i++))\ndo\n    sleep 1;\ndone");
    try expectText("if true; then sleep 1; else sleep 2; fi", "if true; then\n    sleep 1;\nelse\n    sleep 2;\nfi");
    try expectText("( if true; then sleep 1; fi )", "( if true; then\n    sleep 1;\nfi )");
    try expectText("while true; do if true; then sleep 1; fi; done", "while true; do\n    if true; then\n        sleep 1;\n    fi;\ndone");
    try expectText("case x in x|y) sleep 1;; z) :;; esac", "case x in \n    x | y)\n        sleep 1\n    ;;\n    z)\n        :\n    ;;\nesac");
    try expectText("{ for i in a; do sleep 1; done; }", "{ for i in a;\ndo\n    sleep 1;\ndone; }");
}

test "an elif chain prints like the else-if it stands for, and a long one costs no stack" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try expectText(
        "if a; then b; elif c; then d; elif e; then g; else h; fi",
        "if a; then\n    b;\nelse\n    if c; then\n        d;\n    else\n        if e; then\n            g;\n        else\n            h;\n        fi;\n    fi;\nfi",
    );
    try expectText(
        "if a; then b; else if c; then d; else if e; then g; else h; fi; fi; fi",
        "if a; then\n    b;\nelse\n    if c; then\n        d;\n    else\n        if e; then\n            g;\n        else\n            h;\n        fi;\n    fi;\nfi",
    );
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(a, "if a; then b; ");
    for (0..20000) |_| try src.appendSlice(a, "elif a; then b; ");
    try src.appendSlice(a, "fi");
    const text = try firstText(a, src.items);
    try std.testing.expect(text.len > 20000);
}

fn expectChainText(src: []const u8, want: []const u8) !void {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var parser = parser_mod.Parser.init(arena, src);
    const program = try parser.parseProgram();
    try std.testing.expectEqualStrings(want, try chainText(arena, program.stmts[0].pipeline));
}

test "! and time lead the text as Bash prints them" {
    try expectText("! ( sleep 1 )", "! ( sleep 1 )");
    try expectText("time ( sleep 1 )", "time ( sleep 1 )");
    try expectText("time -p { sleep 1; }", "time -p { sleep 1; }");
    try expectText("time ! ( sleep 1 )", "time ! ( sleep 1 )");
    // A simple command or a multi-command pipeline loses the `!`.
    try expectText("! sleep 1", "sleep 1");
    try expectText("! sleep 1 | cat", "sleep 1 | cat");
    try expectText("time sleep 1 | cat", "time sleep 1 | cat");
    try expectText("{ ! sleep 1; }", "{ ! sleep 1; }");
}

test "a background and-or list prints whole" {
    try expectChainText("( sleep 1 ) && ( sleep 2 ) &", "( sleep 1 ) && ( sleep 2 )");
    try expectChainText("[[ -n x ]] && sleep 1 &", "[[ -n x ]] && sleep 1");
    try expectChainText("sleep 1 && sleep 2 || sleep 3 | cat &", "sleep 1 && sleep 2 || sleep 3 | cat");
    try expectChainText("! sleep 1 && ! sleep 2 &", "! sleep 1 && ! sleep 2");
    try expectChainText("time sleep 1 || sleep 2 &", "time sleep 1 || sleep 2");
}

test "&> and the other redirect spellings print as Bash prints them" {
    try expectText("sleep 1 &>/dev/null", "sleep 1 &> /dev/null");
    try expectText("sleep 1 &>>/dev/null", "sleep 1 &>> /dev/null");
    try expectText("sleep 1 &> f 2>&1", "sleep 1 &> f 2>&1");
    try expectText("sleep 1 >&/dev/null", "sleep 1 >&/dev/null");
    try expectText("sleep 1 >&2", "sleep 1 1>&2");
    try expectText("sleep 1 >&-", "sleep 1 1>&-");
    try expectText("sleep 1 <&-", "sleep 1 0>&-");
}

test "here-document bodies follow the whole command" {
    try expectText("sleep 1 <<E\nx\nE\n", "sleep 1 <<E\nx\nE\n");
    try expectText("sleep 1 <<E >/dev/null\nx\nE\n", "sleep 1 <<E > /dev/null\nx\nE\n");
    try expectText("sleep 1 <<'E'\n$x\nE\n", "sleep 1 <<'E'\n$x\nE\n");
    try expectText("sleep 1 <<A <<B\na\nA\nb\nB\n", "sleep 1 <<A <<B\na\nA\nb\nB\n");
    // Bash 5.2 prints the pipe after the body (checked against 5.2.21).
    try expectText("cat <<E | cat\nx\nE\n", "cat <<E\nx\nE\n | cat");
    try expectText("{ sleep 1 <<E\nx\nE\n}", "{ sleep 1 <<E\nx\nE\n }");
    try expectText("{ sleep 1 <<E\nx\nE\nsleep 2; }", "{ sleep 1 <<E\nx\nE\n sleep 2; }");
}

test "function definitions print the way Bash does" {
    try expectText("{ f() { sleep 1; }; sleep 2; }", "{ function f () \n{ \n    sleep 1\n}; sleep 2; }");
    try expectText("( function g { sleep 1; sleep 2 & sleep 3 | cat; } )", "( function g () \n{ \n    sleep 1;\n    sleep 2 & sleep 3 | cat\n} )");
    try expectText("{ f() ( sleep 1 ); :; }", "{ function f () \n{ \n    ( sleep 1 )\n}; :; }");
    try expectText("{ f() { sleep 1; } >/dev/null; :; }", "{ function f () \n{ \n    sleep 1\n} > /dev/null; :; }");
    try expectText("{ f() { g() { sleep 1; }; sleep 2; }; :; }", "{ function f () \n{ \n    function g () \n    { \n        sleep 1\n    };\n    sleep 2\n}; :; }");
}

test "return keeps its status in a job's text" {
    try expectText("{ f() { return 3; }; sleep 1; }", "{ function f () \n{ \n    return 3\n}; sleep 1; }");
    try expectText("{ f() { sleep 2; return; }; sleep 1; }", "{ function f () \n{ \n    sleep 2;\n    return\n}; sleep 1; }");
    try expectText("{ f() { return $?; }; sleep 1; }", "{ function f () \n{ \n    return $?\n}; sleep 1; }");
}

test "select prints like for, with $@ when it has no list" {
    try expectText("{ select x in a   b; do :; done; }", "{ select x in a b;\ndo\n    :;\ndone; }");
    try expectText("{ select x; do :; done; }", "{ select x in \"$@\";\ndo\n    :;\ndone; }");
}

test "[[ ]] prints with single spaces" {
    try expectText("{ [[  -n x  ]]; :; }", "{ [[ -n x ]]; :; }");
    try expectText("{ [[ -n x &&   -z \"a   b\" ]]; :; }", "{ [[ -n x && -z \"a   b\" ]]; :; }");
    try expectText("{ [[ x =~ (a|  b) ]]; :; }", "{ [[ x =~ (a|  b) ]]; :; }");
    try expectText("{ ((i=1+2)); :; }", "{ ((i=1+2)); :; }");
}

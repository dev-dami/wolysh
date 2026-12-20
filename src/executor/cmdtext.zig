//! The text a job line shows for a pipeline. Bash prints it from its own
//! syntax tree, not from the source: single spaces, `; ` between the commands
//! of a list, `( list )` for a subshell, `{ list; }` for a group, and compound
//! commands spread over lines with four spaces of indent per level. This
//! module renders the tree the same way, so `jobs` matches Bash for the
//! forms a job can name. It runs once, when a job is created.
//!
//! Known gaps against Bash: function definitions inside a group or subshell
//! and `[[ ]]` / `(( ))` tests keep their source text, and native wsh
//! statements (`let`, expression conditions) have no Bash form and are left
//! out.

const std = @import("std");
const ast = @import("../ast.zig");

const List = std.ArrayList(u8);
const Error = std.mem.Allocator.Error;

pub fn pipelineText(arena: std.mem.Allocator, commands: []const ast.Command) Error![]const u8 {
    var out: List = .empty;
    try commandsText(arena, &out, commands, 0);
    return out.toOwnedSlice(arena);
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
    switch (pipeline.time) {
        .none => {},
        .default => try out.appendSlice(arena, "time "),
        .posix => try out.appendSlice(arena, "time -p "),
    }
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
        // A list ending in `&` already has its terminator.
        if (out.items.len == 0 or out.items[out.items.len - 1] != '&') try out.append(arena, ';');
        try out.appendSlice(arena, " }");
    } else if (cmd.compound) |compound| {
        try compoundText(arena, out, compound, level);
    }
    for (cmd.redirects) |item| {
        try out.append(arena, ' ');
        try redirectText(arena, out, item);
    }
}

/// `a; b & c`: no terminator after the last item unless it is `&`.
fn listText(arena: std.mem.Allocator, out: *List, stmts: []const ast.Stmt, level: usize) Error!void {
    var wrote = false;
    for (stmts) |stmt| {
        if (!hasText(stmt)) continue;
        if (wrote) {
            const last = out.items[out.items.len - 1];
            if (last != '&') try out.append(arena, ';');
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
        if (out.items[out.items.len - 1] != '&') try out.append(arena, ';');
        wrote = true;
    }
    try out.append(arena, '\n');
    try indent(arena, out, level);
}

fn hasText(stmt: ast.Stmt) bool {
    return switch (stmt) {
        .pipeline, .fn_decl, .break_, .continue_ => true,
        else => false,
    };
}

fn stmtText(arena: std.mem.Allocator, out: *List, stmt: ast.Stmt, level: usize) Error!void {
    switch (stmt) {
        .pipeline => |pipeline| {
            try pipelineNodeText(arena, out, pipeline, level);
            if (pipeline.background) try out.appendSlice(arena, " &");
        },
        .fn_decl => |decl| try out.appendSlice(arena, decl.source),
        .break_ => |n| try keywordCount(arena, out, "break", n),
        .continue_ => |n| try keywordCount(arena, out, "continue", n),
        else => {},
    }
}

fn keywordCount(arena: std.mem.Allocator, out: *List, word: []const u8, n: u32) Error!void {
    try out.appendSlice(arena, word);
    if (n > 1) try out.print(arena, " {d}", .{n});
}

fn conditionText(arena: std.mem.Allocator, out: *List, cond: ast.Condition, level: usize) Error!void {
    if (cond.list) |stmts| try listText(arena, out, stmts, level);
}

fn compoundText(arena: std.mem.Allocator, out: *List, compound: *const ast.Compound, level: usize) Error!void {
    switch (compound.kind) {
        .if_ => |node| {
            if (node.cond.list == null) return out.appendSlice(arena, compound.text);
            try out.appendSlice(arena, "if ");
            try conditionText(arena, out, node.cond, level);
            try out.appendSlice(arena, "; then");
            try bodyText(arena, out, node.then.stmts, level);
            if (node.else_) |else_block| {
                try out.appendSlice(arena, "else");
                try bodyText(arena, out, else_block.stmts, level);
            }
            try out.appendSlice(arena, "fi");
        },
        .while_ => |node| {
            if (node.cond.list == null) return out.appendSlice(arena, compound.text);
            try out.appendSlice(arena, if (node.until) "until " else "while ");
            try conditionText(arena, out, node.cond, level);
            try out.appendSlice(arena, "; do");
            try bodyText(arena, out, node.body.stmts, level);
            try out.appendSlice(arena, "done");
        },
        .for_, .select_ => |node| {
            try out.appendSlice(arena, if (compound.kind == .for_) "for " else "select ");
            try out.appendSlice(arena, node.name);
            try out.appendSlice(arena, " in");
            for (node.items) |word| {
                try out.append(arena, ' ');
                try out.appendSlice(arena, word);
            }
            try out.appendSlice(arena, ";\n");
            try indent(arena, out, level);
            try out.appendSlice(arena, "do");
            try bodyText(arena, out, node.body.stmts, level);
            try out.appendSlice(arena, "done");
        },
        .arith_for => |node| {
            try out.appendSlice(arena, "for ((");
            try out.appendSlice(arena, std.mem.trim(u8, node.init, " \t"));
            try out.appendSlice(arena, "; ");
            try out.appendSlice(arena, std.mem.trim(u8, node.cond, " \t"));
            try out.appendSlice(arena, "; ");
            try out.appendSlice(arena, std.mem.trim(u8, node.step, " \t"));
            try out.appendSlice(arena, "))\n");
            try indent(arena, out, level);
            try out.appendSlice(arena, "do");
            try bodyText(arena, out, node.body.stmts, level);
            try out.appendSlice(arena, "done");
        },
        .case_ => |node| {
            try out.appendSlice(arena, "case ");
            try out.appendSlice(arena, node.word);
            try out.appendSlice(arena, " in \n");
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
        .cond, .arith => try out.appendSlice(arena, compound.text),
    }
}

/// `> file`, `2>> file`, `1>&2`, `0<&3`, `<<EOF`. Bash leaves out the
/// descriptor of `>`, `>>`, `>|`, `<`, `<<` and `<<<` when it is the default
/// one and always writes it for the duplicating operators and `<>`.
fn redirectText(arena: std.mem.Allocator, out: *List, item: ast.Redirect) Error!void {
    const always = item.kind.duplicates() or item.kind == .read_write;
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
        .here_doc => {
            try out.appendSlice(arena, item.target);
            try out.append(arena, '\n');
            try out.appendSlice(arena, item.body);
            if (item.body.len != 0 and item.body[item.body.len - 1] != '\n') try out.append(arena, '\n');
            try out.appendSlice(arena, item.target);
            try out.append(arena, '\n');
        },
        else => {
            try out.append(arena, ' ');
            try out.appendSlice(arena, item.target);
        },
    }
}

const parser_mod = @import("../parser.zig");

fn firstText(arena: std.mem.Allocator, src: []const u8) ![]const u8 {
    var parser = parser_mod.Parser.init(arena, src);
    const program = try parser.parseProgram();
    return pipelineText(arena, program.stmts[0].pipeline.commands);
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

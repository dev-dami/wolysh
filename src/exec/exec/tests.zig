//! Statements, substitutions and compound commands, run through a shell.

const std = @import("std");
const linux = @import("../../base/os.zig").linux;
const sys = @import("../../base/sys.zig");
const shellmod = @import("../../shell/shell.zig");
const fs = @import("../../base/fs.zig");
const completeness = @import("../../lang/completeness.zig");
const testShell = @import("../../testing.zig").shell;
const exec = @import("../exec.zig");

const Shell = shellmod.Shell;
const isComplete = completeness.isComplete;
const testing = std.testing;

const runSource = exec.runSource;
const install = exec.install;

/// Runs `src` with stdout captured through a pipe.
fn collectOutput(sh: *Shell, src: []const u8) ![]u8 {
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;

    const saved = sh.default_out;
    sh.default_out = fds[1];
    const status = runSource(sh, src);
    sh.default_out = saved;
    _ = linux.close(fds[1]);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = sys.readSome(fds[0], &buf) orelse break;
        if (n == 0) break;
        try out.appendSlice(testing.allocator, buf[0..n]);
    }
    _ = linux.close(fds[0]);
    sh.last_status = status;
    return out.toOwnedSlice(testing.allocator);
}

test "let and if" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "let name = \"dami\"\nif name == \"dami\" {\n    echo hello\n}\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("hello\n", out);

    try testing.expectEqual(@as(u8, 0), runSource(&sh, "if 1 == 2 {\n    echo nope\n}\n"));
}

test "for loop over words" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "for f in a b c {\n    echo item\n}\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("item\nitem\nitem\n", out);
}

test "for loop globs and pauses on break" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\for f in src/*.zig {
        \\    break
        \\}
        \\echo done
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("done\n", out);
}

test "while loop accumulates" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\let n = 0
        \\while n < 3 {
        \\    let n = n + 1
        \\}
        \\echo done
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("done\n", out);
    try testing.expectEqual(@as(i64, 3), sh.getVar("n").?.int);
}

test "accumulating a sum over a word list adds numerically" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\let total = 0
        \\for n in 1 2 3 4 5 {
        \\    let total = total + n
        \\}
        \\echo $total
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("15\n", out);
    try testing.expectEqual(@as(i64, 15), sh.getVar("total").?.int);
}

test "arithmetic and string concatenation" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    _ = runSource(&sh, "let x = 4 * (10 + 2)\n");
    try testing.expectEqual(@as(i64, 48), sh.getVar("x").?.int);

    _ = runSource(&sh, "let dir = \"/tmp\"\nlet p = dir + \"/main.rs\"\n");
    try testing.expectEqualStrings("/tmp/main.rs", sh.getVar("p").?.string);
}

test "functions with parameters and defaults" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\fn greet(who = "world") {
        \\    echo hi $who
        \\}
        \\greet
        \\greet dami
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("hi world\nhi dami\n", out);
}

test "function return value becomes the status" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\fn check(n) {
        \\    if n > 10 {
        \\        return 0
        \\    }
        \\    return 1
        \\}
        \\check 20
    ;
    try testing.expectEqual(@as(u8, 0), runSource(&sh, source));
    try testing.expectEqual(@as(u8, 1), runSource(&sh, "check 5\n"));
}

test "command substitution" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "let who = $(echo ada)\necho hello $who\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("hello ada\n", out);
}

test "expression builtin functions" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    _ = runSource(&sh, "let n = len(\"hello\")\n");
    try testing.expectEqual(@as(i64, 5), sh.getVar("n").?.int);

    _ = runSource(&sh, "let u = upper(\"abc\")\n");
    try testing.expectEqualStrings("ABC", sh.getVar("u").?.string);

    _ = runSource(&sh, "let parts = split(\"a,b,c\", \",\")\n");
    try testing.expectEqual(@as(usize, 3), sh.getVar("parts").?.list.len);

    _ = runSource(&sh, "let has = contains(\"hello\", \"ell\")\n");
    try testing.expect(sh.getVar("has").?.boolean);
}

test "env assignment and append" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    _ = runSource(&sh, "env FOO = \"bar\"\n");
    try testing.expectEqualStrings("bar", sh.getEnv("FOO").?);

    _ = runSource(&sh, "env FOO += \"baz\"\n");
    try testing.expectEqualStrings("barbaz", sh.getEnv("FOO").?);
}

test "aliases expand only the command name" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    _ = runSource(&sh, "alias ll = echo listed\n");
    const out = try collectOutput(&sh, "ll here\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("listed here\n", out);
}

test "a failing command sets a non-zero status" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    try testing.expectEqual(@as(u8, 1), runSource(&sh, "false\n"));
    try testing.expectEqual(@as(u8, 0), runSource(&sh, "true\n"));
}

test "&& and || short circuit" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "true && echo yes\nfalse || echo fallback\nfalse && echo nope\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("yes\nfallback\n", out);
}

test "redirects write to files" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const path = "zig-cache-redirect-test.txt";
    var buf: [128]u8 = undefined;
    const source = try std.fmt.bufPrint(&buf, "echo written > {s}\n", .{path});
    try testing.expectEqual(@as(u8, 0), runSource(&sh, source));

    const z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(z);
    const data = (try fs.readFileAlloc(testing.allocator, z, 1024)).?;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("written\n", data);
    _ = fs.removeFile(z);
}

test "2>&1 merges stderr into pipeline stdout" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "/bin/sh -c 'printf out; printf err >&2' 2>&1 | /bin/cat\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("outerr", out);
}

test "2>&1 preserves redirection order" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const path = "zig-cache-redirect-order-test.txt";
    var source: [256]u8 = undefined;
    const command_text = try std.fmt.bufPrint(&source, "/bin/sh -c 'printf out; printf err >&2' 2>&1 > {s}\n", .{path});
    const out = try collectOutput(&sh, command_text);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("err", out);

    const z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(z);
    const data = (try fs.readFileAlloc(testing.allocator, z, 1024)).?;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("out", data);
    _ = fs.removeFile(z);
}

test "here-documents expand variables and preserve quoted bodies" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const src =
        \\let value = "expanded"
        \\cat <<EOF
        \\$value
        \\EOF
        \\cat <<'LITERAL'
        \\$value
        \\LITERAL
    ;
    const out = try collectOutput(&sh, src);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("expanded\n$value\n", out);
}

test "multiple here-documents on a semicolon-separated line use the final input" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const src =
        \\cat <<FIRST <<SECOND; echo done
        \\first body
        \\FIRST
        \\second body
        \\SECOND
    ;
    const out = try collectOutput(&sh, src);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("second body\ndone\n", out);
}

test "subshells isolate state and work in pipelines" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const src =
        \\let value = "parent"
        \\(let value = "child"; echo $value)
        \\echo $value
        \\(echo piped) | /bin/cat
    ;
    const out = try collectOutput(&sh, src);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("child\nparent\npiped\n", out);
    try testing.expectEqualStrings("parent", sh.getVar("value").?.string);
}

test "misusing an expression function as a command is an error" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    try testing.expectEqual(@as(u8, 2), runSource(&sh, "print len(\"abc\")\n"));
    // A word that merely contains parentheses is left alone.
    try testing.expectEqual(@as(u8, 0), runSource(&sh, "print not_a_fn(x)\n"));
}

test "isComplete distinguishes open constructs from real errors" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    // Open constructs keep the prompt reading.
    try testing.expect(!isComplete("echo \"unterminated"));
    try testing.expect(!isComplete("cat <<EOF\nbody"));
    try testing.expect(isComplete("cat <<\"\\EOF\"\nbody\n\\EOF\n"));
    try testing.expect(isComplete("cat <<''\nbody\n\n"));
    try testing.expect(isComplete("cat <<EOF # |\n' unmatched body quote\nEOF\n"));
    try testing.expect(isComplete("cat <<EOF\n}\"\nEOF\n"));
    try testing.expect(isComplete("# a comment <<NOT_A_HEREDOC\n"));
    try testing.expect(isComplete("cat <<EOF |\ncat\nbody\nEOF\n"));
    // Nothing is special in single quotes, so `$(` there opens nothing.
    try testing.expect(isComplete("echo '$(' '${'"));
    try testing.expect(isComplete("let x = 'a$(b'"));
    try testing.expect(!isComplete("(echo hi"));
    try testing.expect(isComplete("(echo hi)"));
    try testing.expect(!isComplete("echo hi |"));
    try testing.expect(!isComplete("let x ="));
    try testing.expect(isComplete("alias ll"));

    try testing.expect(!isComplete("if true {"));
    try testing.expect(!isComplete("for f in a b {"));
    try testing.expect(!isComplete("fn f() {"));
    try testing.expect(!isComplete("while true {"));

    // Real errors are reported straight away. (`if { }` is now an unfinished
    // POSIX `if` whose condition is an empty group.)
    try testing.expect(isComplete("fi"));
    try testing.expect(isComplete("echo hi"));

    // And a closed block is complete.
    try testing.expect(isComplete("if true {\n echo hi\n}"));

    // `[[` waits for its `]]`, and `for ((...))` for its body.
    try testing.expect(!isComplete("[[ -n $x &&"));
    try testing.expect(!isComplete("[[ a == b"));
    try testing.expect(isComplete("[[ a < b ]] && echo yes"));
    try testing.expect(isComplete("echo [["));
    try testing.expect(!isComplete("for ((i = 0; i < 3; i++))"));
    try testing.expect(isComplete("(( i > 2 ))"));
}

test "isComplete knows about groups, here-strings and tab-stripping here-documents" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    try testing.expect(!isComplete("{ echo hi"));
    try testing.expect(isComplete("{ echo hi; }"));
    try testing.expect(isComplete("{ echo hi; } && echo done"));
    try testing.expect(!isComplete("{ cd /tmp;"));
    try testing.expect(isComplete("/bin/echo {} ${HOME}"));

    try testing.expect(!isComplete("cmd &>"));
    try testing.expect(isComplete("cmd &> out.txt"));
    try testing.expect(isComplete("cmd &>> out.txt"));

    try testing.expect(!isComplete("cat <<<"));
    try testing.expect(isComplete("cat <<<word"));
    try testing.expect(!isComplete("cat <<-EOF\n\tbody"));
    try testing.expect(isComplete("cat <<-EOF\n\tbody\n\tEOF\n"));
    try testing.expect(isComplete("cat <<-EOF # |\n\tbody\n\tEOF\n"));
}

test "a shell function can be called from an expression" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\fn is_big(n) {
        \\    if n > 100 {
        \\        return 0
        \\    }
        \\    return 1
        \\}
        \\if is_big(500) {
        \\    echo big
        \\} else {
        \\    echo small
        \\}
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("big\n", out);
}

test "quotes nested inside a substitution stay inside the string" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "echo \"a$(echo \"b c\")d\"\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("ab cd\n", out);
}

test "text adjacent to quotes forms a single word" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "let x = \"B\"\necho \"a\"$x\"c\"\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("aBc\n", out);
}

test "pipelines connect stdout to stdin" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "/bin/echo hello | /bin/cat\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("hello\n", out);
}

test "break N leaves N enclosing loops" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\for i in a b {
        \\    for j in 1 2 {
        \\        echo inner
        \\        break 2
        \\    }
        \\    echo outer-body
        \\}
        \\echo done
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("inner\ndone\n", out);
}

test "continue N resumes the Nth enclosing loop" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\for i in a b {
        \\    for j in 1 2 {
        \\        echo inner
        \\        continue 2
        \\    }
        \\    echo outer-body
        \\}
        \\echo done
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("inner\ninner\ndone\n", out);
}

test "break N deeper than the loop nest stops every loop" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\for i in a b {
        \\    echo once
        \\    break 5
        \\}
        \\echo done
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("once\ndone\n", out);
}

test "brace groups run in the current shell" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\let value = "parent"
        \\{ let value = "child"; echo $value }
        \\echo $value
        \\{ echo grouped; } | /bin/cat
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("child\nchild\ngrouped\n", out);
    try testing.expectEqualStrings("child", sh.getVar("value").?.string);
}

test "brace groups change directory in the current shell" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const original = (try fs.getCwd(testing.allocator)) orelse return;
    defer testing.allocator.free(original);
    defer {
        var buf: [4096]u8 = undefined;
        if (std.fmt.bufPrint(&buf, "cd {s}\n", .{original})) |restore| {
            _ = runSource(&sh, restore);
        } else |_| {}
    }

    const out = try collectOutput(&sh, "{ cd /; pwd }\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("/\n", out);
    try testing.expectEqualStrings("/", sh.cwd);
}

test "a brace group honours redirections" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const path = "zig-cache-group-redirect-test.txt";
    var buf: [256]u8 = undefined;
    const source = try std.fmt.bufPrint(&buf, "{{ echo grouped; }} > {s}\n", .{path});
    try testing.expectEqual(@as(u8, 0), runSource(&sh, source));

    const z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(z);
    const data = (try fs.readFileAlloc(testing.allocator, z, 1024)).?;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("grouped\n", data);
    _ = fs.removeFile(z);
}

test "! inverts a pipeline status" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    try testing.expectEqual(@as(u8, 1), runSource(&sh, "! true\n"));
    try testing.expectEqual(@as(u8, 0), runSource(&sh, "! false\n"));
    // `! !` cancels out, so the pipeline's own status stands.
    try testing.expectEqual(@as(u8, 0), runSource(&sh, "! ! true\n"));
    try testing.expectEqual(@as(u8, 1), runSource(&sh, "! ! false\n"));
    try testing.expectEqual(@as(u8, 0), runSource(&sh, "! true || echo fallback\n"));

    // A pipeline killed by a signal counts as a failure, so `!` succeeds. The
    // shell's own "Killed" notice is sent to /dev/null to keep the log clean.
    const null_fd = sys.openWrite("/dev/null", false).?;
    const saved_err = sh.default_err;
    sh.default_err = null_fd;
    const status = runSource(&sh, "! /bin/sh -c 'kill -9 $$'\n");
    sh.default_err = saved_err;
    _ = linux.close(null_fd);
    try testing.expectEqual(@as(u8, 0), status);
}

test "command-prefix assignments are temporary" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "FOO=bar /bin/sh -c 'echo $FOO'\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("bar\n", out);
    try testing.expect(sh.getEnv("FOO") == null);
    try testing.expect(sh.getVar("FOO") == null);

    // A builtin run in-process sees it too, and the value is expanded.
    const expanded = try collectOutput(&sh, "let who = \"ada\"\nWHO=$who eval 'echo $WHO'\n");
    defer testing.allocator.free(expanded);
    try testing.expectEqualStrings("ada\n", expanded);
    try testing.expect(sh.getEnv("WHO") == null);

    // `KEEP` is already exported, so a bare assignment updates it.
    _ = runSource(&sh, "export KEEP=\"/tmp\"\n");
    _ = runSource(&sh, "KEEP=kept\n");
    try testing.expectEqualStrings("kept", sh.getEnv("KEEP").?);

    // An assignment is only a prefix when it comes before the command word.
    const out2 = try collectOutput(&sh, "/bin/echo FOO=bar\n");
    defer testing.allocator.free(out2);
    try testing.expectEqualStrings("FOO=bar\n", out2);
}

test "a bare assignment persists in the shell" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "FOO=persisted\necho $FOO\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("persisted\n", out);
    try testing.expectEqualStrings("persisted", sh.getVar("FOO").?.string);
}

test "redirects beyond the standard descriptors" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const path = "zig-cache-fd3-test.txt";
    var buf: [320]u8 = undefined;
    const source = try std.fmt.bufPrint(&buf, "/bin/sh -c 'echo to3 >&3' 3> {s}\n", .{path});
    try testing.expectEqual(@as(u8, 0), runSource(&sh, source));

    const z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(z);
    const data = (try fs.readFileAlloc(testing.allocator, z, 1024)).?;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("to3\n", data);
    _ = fs.removeFile(z);
}

test "descriptor duplication from a numbered descriptor" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const path = "zig-cache-dup3-test.txt";
    var buf: [320]u8 = undefined;
    const source = try std.fmt.bufPrint(&buf, "/bin/sh -c 'echo err >&2' 3>{s} 2>&3\n", .{path});
    try testing.expectEqual(@as(u8, 0), runSource(&sh, source));

    const z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(z);
    const data = (try fs.readFileAlloc(testing.allocator, z, 1024)).?;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("err\n", data);
    _ = fs.removeFile(z);
}

test "a closed numbered descriptor is gone in the child" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const path = "zig-cache-close-test.txt";
    var buf: [480]u8 = undefined;
    const source = try std.fmt.bufPrint(&buf, "/bin/sh -c 'if [ -e /dev/fd/3 ]; then echo open; else echo closed; fi' 3>{s} 3>&-\n", .{path});
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("closed\n", out);

    const z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(z);
    _ = fs.removeFile(z);
}

test "&> redirects stdout and stderr to the same file" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const path = "zig-cache-amp-test.txt";
    var buf: [320]u8 = undefined;
    const source = try std.fmt.bufPrint(&buf, "/bin/sh -c 'echo out; echo err >&2' &> {s}\n", .{path});
    try testing.expectEqual(@as(u8, 0), runSource(&sh, source));

    const z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(z);
    const data = (try fs.readFileAlloc(testing.allocator, z, 1024)).?;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("out\nerr\n", data);
    _ = fs.removeFile(z);
}

test "$0 keeps naming the shell inside a function" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);
    sh.script_name = "myscript";

    const source =
        \\fn show(who) {
        \\    echo $0 $1
        \\}
        \\show ada
        \\echo $0
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("myscript ada\nmyscript\n", out);
}

test "a function's parsed body outlives its own redefinition and is then freed" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\f() { f() { echo second $1; }; echo first $1; }
        \\f a
        \\f b
        \\g() { if [ $1 -gt 0 ]; then unset -f g; echo g $1; fi; }
        \\g 1
        \\r() { if [ $1 -gt 0 ]; then r $(($1 - 1)); echo r $1; fi; }
        \\r 2
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("first a\nsecond b\ng 1\nr 1\nr 2\n", out);
    try testing.expect(sh.funcs.get("g") == null);
    try testing.expectEqual(1, sh.funcs.get("r").?.refs);
    try testing.expect(sh.funcs.get("r").?.parsed != null);
}

test "a function that does not parse reports it on every call" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);
    try sh.defineFunc("bad", "bad() { if; }");
    const quiet = sys.openWrite("/dev/null", false) orelse return error.OpenFailed;
    defer sys.closeFd(quiet);
    sh.default_err = quiet;
    for (0..2) |_| try testing.expectEqual(2, exec.callFunction(&sh, "bad", &.{}));
    try testing.expect(sh.funcs.get("bad").?.parsed == null);
}

test "source passes positional parameters" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const path = "zig-cache-source-test.sh";
    var buf: [320]u8 = undefined;
    const setup = try std.fmt.bufPrint(&buf, "echo 'echo $1 $2' > {s}\n", .{path});
    try testing.expectEqual(@as(u8, 0), runSource(&sh, setup));

    var run: [320]u8 = undefined;
    const call = try std.fmt.bufPrint(&run, "source {s} a b\n", .{path});
    const sourced = try collectOutput(&sh, call);
    defer testing.allocator.free(sourced);
    try testing.expectEqualStrings("a b\n", sourced);
    try testing.expectEqual(@as(usize, 0), sh.positional.len);

    const z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(z);
    _ = fs.removeFile(z);
}

test "tab-stripping here-documents feed the body" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "cat <<-EOF\n\tone\n\t\ttwo\n\tEOF\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("one\ntwo\n", out);
}

test "here-strings feed the expanded word" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "cat <<<hello\nlet v = \"a b\"\ncat <<<\"$v\"\ncat <<<$v\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("hello\na b\na b\n", out);
}

test "braces that belong to a word are left alone" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const out = try collectOutput(&sh, "let x = \"v\"\necho ${x}-suffix\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("v-suffix\n", out);
}

test "POSIX if, loops and case" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\if false; then echo no; elif true; then echo elif; else echo else; fi
        \\i=0
        \\while [ $i -lt 2 ]; do i=$((i+1)); echo w$i; done
        \\until [ $i -eq 0 ]; do i=$((i-1)); done; echo u$i
        \\for x in a b; do for y in 1 2; do [ $y = 2 ] && continue 2; echo $x$y; done; done
        \\case abc in a*) echo one;& z*) echo two;; *) echo three;; esac
        \\case abc in a*) echo first;;& *c) echo second;;& z*) echo third;; esac
        \\case "a*" in "a*") echo quoted;; esac
        \\case /usr/bin in */bin) echo slash;; esac
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("elif\nw1\nw2\nu0\na1\nb1\none\ntwo\nfirst\nsecond\nquoted\nslash\n", out);

    // No branch taken and no match both succeed.
    try testing.expectEqual(@as(u8, 0), runSource(&sh, "false; if false; then :; fi\n"));
    try testing.expectEqual(@as(u8, 0), runSource(&sh, "false; case x in y) ;; esac\n"));
    try testing.expectEqual(@as(u8, 1), runSource(&sh, "case x in x) false;; esac\n"));
}

test "case honours nocasematch" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    try testing.expectEqual(@as(u8, 1), runSource(&sh, "case ABC in abc) true;; *) false;; esac\n"));
    sh.options.nocasematch = true;
    try testing.expectEqual(@as(u8, 0), runSource(&sh, "case ABC in abc) true;; *) false;; esac\n"));
}

test "POSIX functions take arguments, locals, return and redirections" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const path = "zig-cache-function-redirect-test.txt";
    var buf: [512]u8 = undefined;
    const source = try std.fmt.bufPrint(&buf,
        \\count() {{ local n=$#; echo "$FUNCNAME:$n:$1"; return $n; }}
        \\count a b; echo "status $? [$FUNCNAME]"
        \\logged() {{ echo "$1"; }} > {s}
        \\logged hidden
        \\function twice {{ echo "$@" "$@"; }}
        \\twice x
    , .{path});
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("count:2:a\nstatus 2 []\nx x\n", out);

    const z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(z);
    const data = (try fs.readFileAlloc(testing.allocator, z, 1024)).?;
    defer testing.allocator.free(data);
    try testing.expectEqualStrings("hidden\n", data);
    _ = fs.removeFile(z);
}

test "native conditions run commands when they are not expressions" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const source =
        \\if /bin/sh -c 'exit 0' { echo ran }
        \\if ! /bin/sh -c 'exit 3' { echo negated }
        \\false
        \\if $? == 1 { echo status }
        \\let ready = true
        \\if ready { echo variable }
        \\if ! ready { echo wrong } else { echo not-negated }
        \\let n = 0
        \\until n == 2 { let n = n + 1 }
        \\echo $n
    ;
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("ran\nnegated\nstatus\nvariable\nnot-negated\n2\n", out);
}

test "compound commands are redirected and piped" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    const path = "zig-cache-compound-redirect-test.txt";
    var buf: [512]u8 = undefined;
    const source = try std.fmt.bufPrint(&buf,
        \\for i in a b {{ echo $i }} > {s}
        \\while read -r line; do echo "got $line"; done < {s}
        \\for i in 1 2; do echo $i; done | /bin/cat
    , .{ path, path });
    const out = try collectOutput(&sh, source);
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("got a\ngot b\n1\n2\n", out);

    const z = try testing.allocator.dupeZ(u8, path);
    defer testing.allocator.free(z);
    _ = fs.removeFile(z);
}

test "an interrupt stops loops and statement lists" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    sh.interrupted = true;
    const out = try collectOutput(&sh, "for i in a b; do echo $i; done\nwhile true { echo spin }\necho after\n");
    defer testing.allocator.free(out);
    try testing.expectEqualStrings("", out);
}

var recorded_line: u32 = 0;

/// Stands in for command substitution so a test can see `current_line` at
/// the moment a word is expanded.
fn recordLine(sh: *Shell, _: []const u8, _: std.mem.Allocator) anyerror![]const u8 {
    recorded_line = sh.current_line;
    return "";
}

test "statements set the current line, and function bodies keep theirs" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);
    sh.subst_runner = recordLine;

    _ = runSource(&sh, "true\n\nif true; then\n  : $(x)\nfi\n");
    try testing.expectEqual(@as(u32, 4), recorded_line);

    _ = runSource(&sh, "true\nwhile true {\n  : $(x)\n  break\n}\n");
    try testing.expectEqual(@as(u32, 3), recorded_line);

    _ = runSource(&sh, "\n\nshow() {\n  : $(x)\n}\n\nshow\n");
    try testing.expectEqual(@as(u32, 4), recorded_line);
    try testing.expectEqual(@as(u32, 7), sh.current_line);
}

test "isComplete waits for POSIX blocks and function bodies" {
    try testing.expect(!isComplete("if true; then"));
    try testing.expect(!isComplete("if true; then\n echo hi"));
    try testing.expect(isComplete("if true; then\n echo hi\nfi"));
    try testing.expect(!isComplete("if true; then echo; elif false; then echo; else"));
    try testing.expect(isComplete("if true; then echo; elif false; then echo; else echo; fi"));
    try testing.expect(!isComplete("if true"));
    try testing.expect(!isComplete("for i in 1 2; do"));
    try testing.expect(isComplete("for i in 1 2; do echo $i; done"));
    try testing.expect(!isComplete("while read -r l; do\n  case $l in"));
    try testing.expect(!isComplete("case $1 in\n  a) echo a;;"));
    try testing.expect(isComplete("case $1 in\n  a) if true; then echo; fi;;\nesac"));
    try testing.expect(!isComplete("f() {"));
    try testing.expect(!isComplete("f()"));
    try testing.expect(isComplete("f() { echo; }"));
    try testing.expect(!isComplete("function f"));
    try testing.expect(isComplete("echo if then do case"));
    try testing.expect(!isComplete("while true; do cat <<EOF\nbody"));
    try testing.expect(isComplete("while read l; do echo $l; done <<EOF\na\nEOF\n"));
    // Native blocks still close with a brace.
    try testing.expect(!isComplete("while x == 1 {"));
    try testing.expect(isComplete("if grep -q x f { echo }"));
    try testing.expect(isComplete("for f in a b { echo $f }"));
}

test "time reports on standard error" {
    var sh = try testShell();
    defer sh.deinit();
    install(&sh);

    var fds: [2]i32 = undefined;
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
    const saved = sh.default_err;
    sh.default_err = fds[1];
    const status = runSource(&sh, "time -p true\nTIMEFORMAT='took %0R'\ntime { false; }\n");
    sh.default_err = saved;
    _ = linux.close(fds[1]);
    var buf: [256]u8 = undefined;
    const n = sys.readAll(fds[0], &buf);
    _ = linux.close(fds[0]);
    try testing.expectEqual(@as(u8, 1), status);
    try testing.expectEqualStrings("real 0.00\nuser 0.00\nsys 0.00\ntook 0\n", buf[0..n]);
}

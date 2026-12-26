#!/usr/bin/env python3
"""End-to-end checks for core bash-parity semantics: words, assignments,
expansion limits, source, cd, aliases, kill, command errors and arithmetic."""
import os
import pathlib
import pty
import re
import select
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = pathlib.Path(__file__).resolve().parent.parent
SHELL = ROOT / "zig-out" / "bin" / "wsh"


def run_shell(command, cwd=ROOT, env=None, timeout=10):
    return subprocess.run(
        [str(SHELL), "--no-config", "-c", command],
        cwd=cwd,
        env=env,
        capture_output=True,
        timeout=timeout,
        check=False,
    )


class CoreCompatTests(unittest.TestCase):
    def assert_success(self, result):
        self.assertEqual(
            result.returncode,
            0,
            f"wsh exited {result.returncode}; stdout={result.stdout!r}, stderr={result.stderr!r}",
        )

    def assert_output(self, command, stdout, **kwargs):
        result = run_shell(command, **kwargs)
        self.assert_success(result)
        self.assertEqual(result.stdout.decode(), stdout)
        return result

    # --- 1. bare words ------------------------------------------------------

    def test_bare_words_stay_literal_for_commands(self):
        self.assert_output("status=dirty; echo git status", "git status\n")
        self.assert_output("for f in a b { }; echo rm f; /bin/echo f", "rm f\nf\n")

    def test_print_still_reads_bare_names(self):
        self.assert_output("for file in one two { print file }", "one\ntwo\n")
        self.assert_output('let name = "x"; print name "name"', "x name\n")

    # --- 2. assignments and the environment --------------------------------

    def test_bare_assignment_is_not_exported(self):
        self.assert_output("secret=x; /bin/sh -c 'echo \"[$secret]\"'; echo $secret", "[]\nx\n")

    def test_assignment_updates_exported_names(self):
        self.assert_output(
            "export WSH_CORE_EXPORTED=old; WSH_CORE_EXPORTED=new; /bin/sh -c 'echo $WSH_CORE_EXPORTED'",
            "new\n",
        )
        env = dict(os.environ, WSH_CORE_INHERITED="parent")
        self.assert_output(
            "WSH_CORE_INHERITED=changed; /bin/sh -c 'echo $WSH_CORE_INHERITED'", "changed\n", env=env
        )

    def test_declare_g_sets_the_global_under_a_local_or_a_prefix_assignment(self):
        # Bash 5.2 output.
        for command, expected in [
            ('x=0; x=1 eval "declare -g x=3"; echo "[$x]"', '[3]\n'),
            ('x=1 eval "declare -g x=3"; echo "[$x]"', '[3]\n'),
            ('f(){ local x=1; declare -g x=3; }; f; echo "[$x]"', '[3]\n'),
            ('f(){ local x=1; declare -g x=3; echo $x; }; x=0; f; echo "[$x]"', '1\n[3]\n'),
            ('f(){ g; echo f $x; }; g(){ local x=1; declare -g x=3; }; x=0; f; echo "[$x]"', 'f 3\n[3]\n'),
            ('f(){ g; }; g(){ declare -g x=3; }; x=1 y=2 f; echo "[$x][$y]"', '[3][]\n'),
            ('f(){ declare -ga x=(a b); }; x=1 f; echo "[${x[*]}]"', '[a b]\n'),
            ('f(){ declare -gi x=3+4; }; x=1 f; echo "[$x]"', '[7]\n'),
            ('f(){ local x=1; g; echo $x; }; g(){ local x=2; declare -g x=3; echo $x; }; x=0; f; echo "[$x]"', '2\n1\n[3]\n'),
            ('f(){ local x=1; x=2 g; echo $x; }; g(){ declare -g x=3; echo $x; }; x=0; x=9 f; echo "[$x]"', '2\n1\n[3]\n'),
            ('f(){ local -i x=1; declare -g x=3+4; x=2+2; echo $x; }; f; echo "[$x]"; x=1+1; echo $x', '4\n[3+4]\n1+1\n'),
            ('f(){ local x=1; declare -gi x=3+4; x=2+2; echo $x; }; f; echo "[$x]"; x=1+1; echo $x', '2+2\n[7]\n2\n'),
            ('f(){ local x=1; declare -gA x=([a]=1 [b]=2); echo $x; }; f; echo "${x[a]}${x[b]}"', '1\n12\n'),
            ('f(){ local x=1; declare -g x; echo $x; }; x=7; f; echo "[$x]"', '1\n[7]\n'),
            ('f(){ local x=1; declare -g x+=b; }; x=a; f; echo "[$x]"', '[ab]\n'),
            ('f(){ local IFS=:; declare -g IFS=,; }; f; a="1,2"; echo $a', '1 2\n'),
            ('f(){ declare -g y=5; }; f; echo $y', '5\n'),
            ('f(){ local a=(1 2); declare -g a=(3 4 5); echo ${a[@]}; }; f; echo ${a[@]}', '1 2\n3 4 5\n'),
        ]:
            with self.subTest(command=command):
                self.assert_output(command, expected)

    def test_command_and_builtin_run_the_words_that_run_shell_code(self):
        # Bash 5.2 output.
        for command, expected in [
            ('x=1 command eval \'echo $x\'; echo "[$x]"', '1\n[]\n'),
            ('command eval "echo hi"', 'hi\n'),
            ('command . /dev/null; echo $?', '0\n'),
            ('f(){ command return 3; echo no; }; f; echo $?', '3\n'),
            ('f(){ builtin return 3; echo no; }; f; echo $?', '3\n'),
            ('for i in 1 2; do command break; done; echo $i', '1\n'),
            ('for i in 1 2 3; do for j in 1 2; do builtin break 2; done; done; echo $i$j', '11\n'),
            ('for i in 1 2; do builtin continue; echo no; done; echo $i', '2\n'),
            ('r=return; f(){ $r 4; echo no; }; f; echo $?', '4\n'),
            ('eval(){ echo mine; }; builtin eval "echo hi"; command eval "echo hey"; eval x', 'hi\nhey\nmine\n'),
            ('b=builtin; $b eval "echo hi"', 'hi\n'),
            ('builtin command eval "echo hi"', 'hi\n'),
            ('command builtin source /dev/null; echo $?', '0\n'),
            ('builtin -- echo hi', 'hi\n'),
            ('builtin; echo $?', '0\n'),
            ('command; echo $?', '0\n'),
            ('command -p eval "echo p"', 'p\n'),
            ('command -- eval "echo p"', 'p\n'),
            ("builtin eval 'x=5'; echo $x", '5\n'),
            ('echo a | command eval \'read v; echo "got $v"\'', 'got a\n'),
            ("command eval 'echo out' >/dev/null; echo done", 'done\n'),
            ('set -e; command eval false; echo no', ''),
            ('set -e; command eval false || echo caught', 'caught\n'),
            ('command(){ echo f "$@"; }; command eval 1', 'f eval 1\n'),
            ('command -p command -p echo hi', 'hi\n'),
            ('command exit 5', ''),
            ("v=$(command eval 'echo sub'); echo $v", 'sub\n'),
        ]:
            with self.subTest(command=command):
                done = subprocess.run([str(SHELL), "--no-config", "-c", command], capture_output=True, text=True,
                                      stdin=subprocess.DEVNULL, timeout=10)
                self.assertEqual(done.stdout, expected, done.stderr)

    def test_a_variable_set_in_a_call_with_a_prefix_assignment_goes_with_it(self):
        # Bash 5.2 output. A prefix assignment makes a variable of the call's
        # own: what the call assigns to it is gone once the call returns.
        for command, expected in [
            ('f() { x=2; echo $x; }; x=1 f; echo "[$x]"', "2\n[]\n"),
            ('f() { x=2; }; x=0; x=1 f; echo "[$x]"', "[0]\n"),
            ('f() { x=2; }; export x=0; x=1 f; echo "[$x]"; env | grep ^x=', "[0]\nx=0\n"),
            ('f() { x=2; }; x=1 f; echo "[$x]"; env | grep ^x=; echo ${x-unset}', "[]\nunset\n"),
            ('f() { x=2; env | grep ^x=; }; x=1 f; env | grep ^x=; echo "[$x]"', "x=2\n[]\n"),
            ('f() { x=2; }; declare -i y; x=1 f; echo "[$x]"', "[]\n"),
            ('f() { x=2; g; echo "f $x"; }; g() { x=3; echo "g $x"; }; x=1 f; echo "[$x]"', "g 3\nf 3\n[]\n"),
            ('f() { x=2 g; echo "f $x"; }; g() { x=3; echo "g $x"; }; x=1 f; echo "[$x]"', "g 3\nf 1\n[]\n"),
            ('f() { x=2 g; echo "f $x"; }; g() { x=3; echo "g $x"; }; x=0; x=1 f; echo "[$x]"', "g 3\nf 1\n[0]\n"),
            ('x=1 eval "x=2"; echo "[$x]"', "[]\n"),
            ('x=0; x=1 eval "x=2"; echo "[$x]"', "[0]\n"),
            ('f() { x=2; }; x=1 f; x=3 f; echo "[$x]"', "[]\n"),
            ('f() { x+=2; echo $x; }; x=1 f; echo "[$x]"', "12\n[]\n"),
            ('f() { read x <<< 7; }; x=1 f; echo "[$x]"', "[]\n"),
            ('f() { for x in a b; do :; done; }; x=1 f; echo "[$x]"', "[]\n"),
            ('f() { x=2; return 3; }; x=1 f; echo "[$x] $?"', "[] 3\n"),
            ('f() { y=2; x=3; }; x=1 y=1 f; echo "[$x][$y]"', "[][]\n"),
            ('f() { echo "in [$x]"; x=2; }; x=1 f; f; echo "[$x]"', "in [1]\nin []\n[2]\n"),
            ('f() { x=2; }; x=1 f; declare -p x 2>&1 | grep -c "not found"', "1\n"),
            ('f() { x=1 g; echo "in [$x]"; }; g() { x=2; }; f; echo "[$x]"', "in []\n[]\n"),
            ('f() { x=1 g; echo "in [$x]"; }; g() { x=2; }; x=0; f; echo "[$x]"', "in [0]\n[0]\n"),
            ('f() { local x=9; x=1 g; echo "in [$x]"; }; g() { x=2; }; f; echo "[$x]"', "in [9]\n[]\n"),
            ('f() { x[1]=2; echo ${x[@]}; }; x=1 f; echo "[${x[@]}]"', "1 2\n[]\n"),
            ('f() { x=2; }; x= f; echo "[$x]-${x-u}"', "[]-u\n"),
            ('f() { local x; x=5; echo "in $x"; }; x=1 f; echo "[$x]"', "in 5\n[]\n"),
            ('f() { unset x; echo "in [$x]"; }; x=1 f; echo "[$x]"', "in []\n[]\n"),
            ('f() { x=2; }; x=1 f | cat; echo "[$x]"', "[]\n"),
        ]:
            with self.subTest(command=command):
                self.assert_output(command, expected)

    def test_unset_removes_variable_and_environment_entry(self):
        self.assert_output('x=1; unset x; echo "[$x]"', "[]\n")
        self.assert_output(
            "export WSH_CORE_GONE=1; unset WSH_CORE_GONE; /bin/sh -c 'echo \"[$WSH_CORE_GONE]\"'; echo \"[$WSH_CORE_GONE]\"",
            "[]\n[]\n",
        )

    def test_unset_functions_and_options(self):
        result = run_shell("fn greet() { echo hi }; unset -f greet; greet")
        self.assertEqual(result.returncode, 127)
        self.assertIn(b"greet: command not found", result.stderr)
        # Without an option a name with no variable falls back to the function.
        result = run_shell("fn greet() { echo hi }; unset greet; greet")
        self.assertEqual(result.returncode, 127)
        self.assert_output("fn greet() { echo hi }; unset -v greet; greet", "hi\n")
        result = run_shell("unset -v 1bad")
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"not a valid identifier", result.stderr)
        result = run_shell("unset -z x")
        self.assertEqual(result.returncode, 2)

    def test_deep_nesting_is_a_syntax_error_not_a_crash(self):
        # Bash has no such limit, but a shell that overflows its stack on
        # hostile input is worse; real scripts nest a few dozen levels at most.
        for opening, closing in (("(", ""), ("{ ", ""), ("if a; then ", ""), ("while a; do ", ""), ("case a in a) ", ""), ("f() { ", "")):
            result = run_shell(opening * 10000 + closing)
            self.assertEqual(result.returncode, 2, opening)
            self.assertIn(b"nested too deeply", result.stderr)
        for expression in ("(" * 20000, "-" * 20000 + "1", "not " * 20000 + "1"):
            result = run_shell("let x = " + expression)
            self.assertEqual(result.returncode, 2, expression[:4])
        result = run_shell("echo " + "${a:-" * 15000 + "x" + "}" * 15000)
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"nested too deeply", result.stderr)
        self.assert_output("echo " + "${a:-" * 50 + "x" + "}" * 50, "x\n")
        # A long elif chain is a list, not nesting.
        chain = "if false; then :; " + "".join(f"elif [ $x = {i} ]; then echo {i}; " for i in range(300)) + "fi"
        self.assert_output("x=299; " + chain, "299\n")

    def test_long_elif_chain_runs_like_bash(self):
        # The chain is walked in a loop, so thousands of branches cost no stack.
        # Bash's own parser stops near 2,500 branches, so only 2,000 are compared
        # with it; wsh must also take the last of 20,000.
        def chain(n):
            return "x=%d\nif [ $x = a ]; then echo no\n%s else echo none\nfi\necho done\n" % (
                n - 1,
                "".join(f"elif [ $x = {i} ]; then echo took {i}\n" for i in range(n)),
            )

        with tempfile.TemporaryDirectory() as tmp:
            path = pathlib.Path(tmp) / "chain.sh"
            for n, compare in ((2000, True), (20000, False)):
                path.write_text(chain(n))
                got = subprocess.run([str(SHELL), "--no-config", str(path)], capture_output=True, timeout=60, check=False)
                want = f"took {n - 1}\ndone\n".encode()
                if compare:
                    bash = subprocess.run(["bash", str(path)], capture_output=True, timeout=60, check=False)
                    self.assertEqual(bash.stdout, want)
                self.assertEqual((got.returncode, got.stdout), (0, want), got.stderr[:200])

    def test_elif_keeps_line_traps_and_errexit_like_bash(self):
        scripts = (
            # $LINENO and $BASH_COMMAND inside elif conditions and bodies.
            "if false; then :\nelif echo \"c $LINENO\"; false\nthen :\nelif echo \"d $LINENO\"\nthen echo \"b $LINENO $BASH_COMMAND\"\nfi",
            # DEBUG fires for the condition commands, not for the `if` itself.
            "trap 'echo debug $LINENO $BASH_COMMAND' DEBUG\nif false\nthen :\nelif true\nthen :\nelif false\nthen :\nfi",
            # ERR does not fire for a failing condition, but does for a failing body.
            "trap 'echo err $LINENO' ERR\nif false; then :\nelif false; then :\nelif true; then false\nfi\necho after",
            # errexit ignores a failing condition and stops at a failing body.
            "set -e\nif false; then :\nelif false; then :\nelif true; then echo in; false; echo no\nfi\necho no",
            # A hand-written `else if` keeps its own statement.
            "trap 'echo debug $LINENO' DEBUG\nif false; then :\nelse\n if true; then :; fi\nfi",
            "if false; then :; elif false; then :; else echo else $LINENO; fi",
            "if false; then :; elif ! true; then :; fi; echo $?",
        )
        for script in scripts:
            want = subprocess.run(["bash", "-c", script], capture_output=True, timeout=10, check=False)
            got = run_shell(script)
            self.assertEqual((got.returncode, got.stdout), (want.returncode, want.stdout), script)

    def test_function_can_unset_itself_while_running(self):
        self.assert_output("fn once() { unset -f once; echo still running }; once; once || echo gone", "still running\ngone\n")

    def test_repeated_function_calls_match_bash(self):
        for script in (
            # Redefinition from inside the body, seen by the next call only.
            "f() { f() { echo new $1; }; echo old $1; }; f 1; f 2; f 3",
            "f() { unset -f f; f() { echo b; }; f; echo a; }; f; f",
            "f() {\n echo $LINENO\n echo $LINENO\n}\nf; f",
            "f() {\n echo $LINENO\n}\nf\n\n\nf() {\n echo $LINENO\n}\nf",
            "f() { [ $1 = 0 ] || { f $(($1 - 1)); echo $1; }; }; f 3; f 2",
            # The RETURN trap runs after the body has unset the function.
            "set -T; f() { trap 'echo ret $1' RETURN; unset -f f; echo body; }; f x",
            "f() { echo hi; }; f; export -f f; bash -c f; unset -f f; bash -c 'f 2>/dev/null; echo $?'",
            "f() { cat <<E\n$1\nE\n}; f a; f b",
            "f() { for i in 1 2; do [ $i = 2 ] && return 3; done; }; f; echo $?; f; echo $?",
        ):
            with self.subTest(script=script):
                bash = subprocess.run(["bash", "-c", script], capture_output=True, timeout=10, check=False)
                self.assert_output(script, bash.stdout.decode())

    def test_declare_f_prints_the_source_after_a_call(self):
        self.assert_output("f() { echo hi; }; declare -f f; f; declare -f f", "f() { echo hi; }\nhi\nf() { echo hi; }\n")

    def test_large_variable_does_not_break_external_commands(self):
        result = run_shell("big=$(head -c 300000 /dev/zero | tr '\\0' a); /bin/echo ok; echo ${#big}")
        self.assert_success(result)
        self.assertEqual(result.stdout, b"ok\n300000\n")
        result = run_shell("export big=$(head -c 2000000 /dev/zero | tr '\\0' a); /usr/bin/true")
        self.assertEqual(result.returncode, 126)
        self.assertIn(b"wsh: /usr/bin/true: Argument list too long", result.stderr)

    # --- 3. assignment status -----------------------------------------------

    def test_assignment_status_comes_from_command_substitution(self):
        self.assert_output("out=$(false) || echo fallback", "fallback\n")
        self.assert_output("x=$(exit 3); echo $?", "3\n")
        self.assert_output("false; y=$?; echo $? $y", "0 1\n")
        self.assert_output("a=$(exit 2) b=$(true); echo $?", "0\n")
        self.assert_output("$(exit 4); echo $?", "4\n")

    # --- 4. list values -----------------------------------------------------

    def test_long_lists_expand_in_full(self):
        items = ",".join(f"item{i}" for i in range(1000))
        result = self.assert_output(
            f'let parts = split("{items}", ","); let n = 0; for p in $parts {{ let n = n + 1 }}; echo $n $p',
            "1000 item999\n",
        )
        self.assertEqual(result.stderr, b"")

    # --- 5. brace expansion -------------------------------------------------

    def test_large_brace_ranges_expand(self):
        self.assert_output("let n = 0; for i in {1..10001} { let n = n + 1 }; echo $n $i", "10001 10001\n")
        self.assert_output("for i in {1..1000000} { }; echo $i", "1000000\n", timeout=60)

    def test_brace_padding_and_steps_match_bash(self):
        for word in ("{01..10}", "{-05..5}", "{1..10..2}", "{10..1..3}", "{a..z..2}", "{1..010}", "{05..-3..2}", "x{1..3}y{a,b}"):
            with self.subTest(word=word):
                expected = subprocess.run(["bash", "-c", f"echo {word}"], capture_output=True, check=True).stdout
                result = run_shell(f"echo {word}")
                self.assert_success(result)
                self.assertEqual(result.stdout, expected)

    def test_single_quotes_make_substitution_openers_literal_like_bash(self):
        for script in (
            "echo '$(' '${' 'x`'",
            "echo 'a$(b' done",
            "echo \"$(echo '$(')\"",
            "let x = 'q$(r'; echo $x",
        ):
            with self.subTest(script=script):
                bash_script = script.replace("let x = ", "x=")
                expected = subprocess.run(["bash", "-c", bash_script], capture_output=True)
                result = run_shell(script)
                self.assertEqual((result.returncode, result.stdout, result.stderr), (expected.returncode, expected.stdout, expected.stderr))

    def test_oversized_brace_range_fails_loudly(self):
        result = run_shell("echo {1..99999999}; echo after")
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, b"after\n")
        self.assertIn(b"brace expansion: too many words", result.stderr)

    # --- 6. source ----------------------------------------------------------

    def test_return_ends_only_the_sourced_file(self):
        with tempfile.TemporaryDirectory(prefix="wsh-core-") as temp_dir:
            script = pathlib.Path(temp_dir) / "s.sh"
            script.write_text("echo in\nreturn 3\necho skipped\n")
            self.assert_output(f". {shlex.quote(str(script))}; echo after $?", "in\nafter 3\n")
            self.assert_output(
                f"fn f() {{ source {shlex.quote(str(script))}; echo inside $?; return 5 }}; f; echo $?",
                "in\ninside 3\n5\n",
            )

    def test_sourced_file_sees_caller_positional_parameters(self):
        with tempfile.TemporaryDirectory(prefix="wsh-core-") as temp_dir:
            script = pathlib.Path(temp_dir) / "args.sh"
            script.write_text('echo "$# $1 $2"\n')
            quoted = shlex.quote(str(script))
            main = pathlib.Path(temp_dir) / "main.sh"
            main.write_text(f". {quoted}; . {quoted} x; echo $1\n")
            result = subprocess.run(
                [str(SHELL), "--no-config", str(main), "a", "b"],
                capture_output=True,
                timeout=10,
                check=False,
            )
            self.assert_success(result)
            self.assertEqual(result.stdout, b"2 a b\n1 x \na\n")

    def test_source_searches_path_then_current_directory(self):
        with tempfile.TemporaryDirectory(prefix="wsh-core-") as temp_dir:
            base = pathlib.Path(temp_dir)
            (base / "bin").mkdir()
            (base / "bin" / "lib.sh").write_text("echo from-path\n")
            (base / "lib.sh").write_text("echo from-cwd\n")
            (base / "local.sh").write_text("echo local-only\n")
            env = dict(os.environ, PATH=f"{base / 'bin'}:{os.environ['PATH']}")
            self.assert_output(". lib.sh; source local.sh", "from-path\nlocal-only\n", cwd=base, env=env)
            result = run_shell(". missing-file.sh", cwd=base)
            self.assertEqual(result.returncode, 1)
            self.assertIn(b"missing-file.sh: No such file or directory", result.stderr)

    def test_eval_takes_double_dash_and_rejects_options_like_bash(self):
        # Starship's bash init is `eval -- "$(starship init bash ...)"`.
        self.assert_output('eval -- "echo a b"; eval --; echo rc=$?', "a b\nrc=0\n")
        result = run_shell("eval -- -- echo hi; echo rc=$?")
        self.assertEqual(result.stdout, b"rc=127\n")
        for option in ("-x", "-1"):
            result = run_shell(f"eval {option} echo hi; echo rc=$?")
            self.assertEqual(result.stdout, b"rc=2\n")
            self.assertIn(f"eval: {option}: invalid option\neval: usage: eval [arg ...]\n".encode(), result.stderr)
        # A lone `-` is an ordinary word, as in Bash.
        result = run_shell("eval - 2>/dev/null; echo rc=$?")
        self.assertEqual(result.stdout, b"rc=127\n")

    # --- 7. cd and pwd ------------------------------------------------------

    def make_tree(self, base):
        (base / "real" / "sub").mkdir(parents=True)
        (base / "sub" / "deep").mkdir(parents=True)
        (base / "file").write_text("")
        (base / "link").symlink_to(base / "real" / "sub")

    def test_cd_dash_returns_to_the_absolute_previous_directory(self):
        with tempfile.TemporaryDirectory(prefix="wsh-core-") as temp_dir:
            base = pathlib.Path(temp_dir).resolve()
            self.make_tree(base)
            self.assert_output(
                "cd sub; cd deep; cd -; echo $PWD $OLDPWD",
                f"{base}/sub\n{base}/sub {base}/sub/deep\n",
                cwd=base,
            )

    def test_cd_is_logical_by_default(self):
        with tempfile.TemporaryDirectory(prefix="wsh-core-") as temp_dir:
            base = pathlib.Path(temp_dir).resolve()
            self.make_tree(base)
            self.assert_output(
                "cd link; pwd; pwd -P; /bin/sh -c 'echo $PWD'; cd ..; pwd",
                f"{base}/link\n{base}/real/sub\n{base}/link\n{base}\n",
                cwd=base,
            )
            self.assert_output("cd -P link; pwd; cd ..; pwd", f"{base}/real/sub\n{base}/real\n", cwd=base)
            self.assert_output("cd -L link/..; pwd", f"{base}\n", cwd=base)

    def test_inherited_pwd_keeps_the_symlinked_path(self):
        with tempfile.TemporaryDirectory(prefix="wsh-core-") as temp_dir:
            base = pathlib.Path(temp_dir).resolve()
            self.make_tree(base)
            env = dict(os.environ, PWD=str(base / "link"))
            self.assert_output("pwd; cd ..; pwd", f"{base}/link\n{base}\n", cwd=base / "link", env=env)
            # A stale PWD is ignored.
            env = dict(os.environ, PWD=str(base))
            self.assert_output("pwd", f"{base}/real/sub\n", cwd=base / "link", env=env)

    def test_cd_uses_cdpath_and_announces_the_directory(self):
        with tempfile.TemporaryDirectory(prefix="wsh-core-") as temp_dir:
            base = pathlib.Path(temp_dir).resolve()
            self.make_tree(base)
            self.assert_output(f"CDPATH=:{base}/sub; cd deep; pwd", f"{base}/sub/deep\n{base}/sub/deep\n", cwd=base)
            # An empty entry is the current directory and is not announced.
            self.assert_output(f"CDPATH=:{base}/real; cd sub; pwd", f"{base}/sub\n", cwd=base)
            # `./name` bypasses CDPATH.
            result = run_shell(f"CDPATH={base}/sub; cd ./deep", cwd=base)
            self.assertEqual(result.returncode, 1)

    def test_cd_errors_match_bash(self):
        with tempfile.TemporaryDirectory(prefix="wsh-core-") as temp_dir:
            base = pathlib.Path(temp_dir).resolve()
            self.make_tree(base)
            cases = {
                "cd missing": b"wsh: cd: missing: No such file or directory\n",
                "cd file": b"wsh: cd: file: Not a directory\n",
                "cd missing/..": b"wsh: cd: missing/..: No such file or directory\n",
                'cd ""': b"wsh: cd: null directory\n",
            }
            for command, message in cases.items():
                with self.subTest(command=command):
                    result = run_shell(command, cwd=base)
                    self.assertEqual(result.returncode, 1)
                    self.assertEqual(result.stderr, message)
            result = run_shell("cd a b", cwd=base)
            self.assertEqual(result.returncode, 2)
            self.assertEqual(result.stderr, b"wsh: cd: too many arguments\n")
            result = run_shell("unset OLDPWD; cd -", cwd=base)
            self.assertEqual(result.returncode, 1)
            self.assertEqual(result.stderr, b"wsh: cd: OLDPWD not set\n")
            if os.geteuid() != 0:
                locked = base / "locked"
                locked.mkdir(mode=0)
                try:
                    result = run_shell("cd locked", cwd=base)
                    self.assertEqual(result.returncode, 1)
                    self.assertEqual(result.stderr, b"wsh: cd: locked: Permission denied\n")
                finally:
                    locked.chmod(0o755)

    def test_pushd_and_popd_keep_logical_paths(self):
        with tempfile.TemporaryDirectory(prefix="wsh-core-") as temp_dir:
            base = pathlib.Path(temp_dir).resolve()
            self.make_tree(base)
            self.assert_output(
                "cd link; pushd .. > /dev/null; pwd; popd > /dev/null; pwd",
                f"{base}\n{base}/link\n",
                cwd=base,
            )

    # --- 8. aliases with operators -----------------------------------------
    # Scripts expand aliases only after `shopt -s expand_aliases`, as in Bash.

    def test_alias_with_a_pipeline_runs_whole(self):
        self.assert_output("shopt -s expand_aliases\nalias up = echo abc | tr a-z A-Z\nup", "ABC\n")
        self.assert_output("shopt -s expand_aliases\nalias psg='printf \"%s\\n\" alpha beta gamma | grep'\npsg -v beta", "alpha\ngamma\n")

    def test_operator_alias_redirection_and_pipeline_cover_the_whole_body(self):
        with tempfile.TemporaryDirectory(prefix="wsh-core-") as temp_dir:
            out = pathlib.Path(temp_dir) / "out"
            self.assert_output(f"shopt -s expand_aliases\nalias two = echo one; echo two\ntwo > {out}; /bin/cat {out}", "one\ntwo\n")
            self.assert_output("shopt -s expand_aliases\nalias two = echo one; echo two\ntwo | /usr/bin/wc -l | tr -d ' '", "2\n")
            self.assert_output("shopt -s expand_aliases\nalias two = echo one; echo two\nWSH_CORE_X=1 two && echo ok", "one\ntwo\nok\n")

    def test_alias_arguments_are_passed_literally(self):
        self.assert_output("shopt -s expand_aliases\nalias show = echo start | cat; echo\nshow 'a  b' '$HOME' \"it's\"", "start\na  b $HOME it's\n")
        # As in bash, arguments after a trailing `;` form a command of their own.
        self.assert_output("shopt -s expand_aliases\nalias first = echo start;\nfirst /bin/echo next", "start\nnext\n")

    def test_self_referencing_aliases_do_not_recurse(self):
        result = run_shell("shopt -s expand_aliases\nalias greet = echo hi; greet\ngreet", timeout=5)
        self.assertEqual(result.stdout, b"hi\n")
        self.assertIn(b"greet: command not found", result.stderr)
        result = run_shell("shopt -s expand_aliases\nalias loop = echo x | loop\nloop | cat", timeout=5)
        self.assertIn(b"loop: command not found", result.stderr)
        self.assert_output("shopt -s expand_aliases\nalias echo = echo prefixed\necho hi", "prefixed hi\n")

    # --- 9. kill ------------------------------------------------------------

    def test_kill_reports_failures(self):
        result = run_shell("kill 2147483646; echo $?")
        self.assertEqual(result.stdout, b"1\n")
        self.assertEqual(result.stderr, b"wsh: kill: (2147483646) - No such process\n")
        if os.geteuid() != 0:
            result = run_shell("kill -0 1; echo $?")
            self.assertEqual(result.stdout, b"1\n")
            self.assertEqual(result.stderr, b"wsh: kill: (1) - Operation not permitted\n")
        result = run_shell("/bin/sleep 5 & kill -9 $!; wait $!; echo $?")
        self.assertEqual(result.stdout, b"137\n")

    def test_kill_lists_signals_like_bash(self):
        bash = shutil.which("bash")
        if bash is None:
            self.skipTest("bash is not installed")
        for args in ("-l", "-L", "-l 9 137 KILL sigterm 0"):
            with self.subTest(args=args):
                expected = subprocess.run([bash, "-c", f"kill {args}"], capture_output=True, check=True).stdout
                self.assert_output(f"kill {args}", expected.decode())
        result = run_shell("kill -l 200")
        self.assertEqual(result.returncode, 1)
        self.assertIn(b"200: invalid signal specification", result.stderr)

    # --- 10. command execution errors ---------------------------------------

    def test_command_execution_errors_match_bash(self):
        with tempfile.TemporaryDirectory(prefix="wsh-core-") as temp_dir:
            base = pathlib.Path(temp_dir)
            (base / "noexec").write_text("echo hi\n")
            (base / "adir").mkdir()
            bad = base / "badinterp"
            bad.write_text("#!/nonexistent/interp -x\necho hi\n")
            bad.chmod(0o755)
            (base / "pathdir").mkdir()
            (base / "pathdir" / "plainfile").write_text("echo hi\n")
            cases = [
                ("./noexec", 126, "wsh: ./noexec: Permission denied\n"),
                ("./adir", 126, "wsh: ./adir: Is a directory\n"),
                ("./missing", 127, "wsh: ./missing: No such file or directory\n"),
                ("./badinterp", 126, "wsh: ./badinterp: /nonexistent/interp: bad interpreter: No such file or directory\n"),
                ("./noexec/x", 126, "wsh: ./noexec/x: Not a directory\n"),
                ("./noexec | cat", 0, "wsh: ./noexec: Permission denied\n"),
            ]
            if os.geteuid() == 0:
                cases = [case for case in cases if "noexec" not in case[0]]
            for command, status, message in cases:
                with self.subTest(command=command):
                    result = run_shell(command, cwd=base)
                    self.assertEqual(result.returncode, status)
                    self.assertEqual(result.stderr.decode(), message)
            env = dict(os.environ, PATH=f"{base / 'pathdir'}:{os.environ['PATH']}")
            result = run_shell("plainfile", cwd=base, env=env)
            if os.geteuid() != 0:
                self.assertEqual(result.returncode, 126)
                self.assertEqual(result.stderr.decode(), f"wsh: {base}/pathdir/plainfile: Permission denied\n")
            result = run_shell("exec ./adir", cwd=base)
            self.assertEqual(result.returncode, 126)
            self.assertEqual(result.stderr, b"wsh: ./adir: Is a directory\n")
            result = run_shell("exec wsh-core-missing-command; echo unreachable", cwd=base)
            self.assertEqual(result.returncode, 127)
            self.assertEqual(result.stdout, b"")
            self.assertEqual(result.stderr, b"wsh: exec: wsh-core-missing-command: not found\n")
            result = run_shell("command ./adir", cwd=base)
            self.assertEqual(result.returncode, 126)
            self.assertEqual(result.stderr, b"wsh: ./adir: Is a directory\n")

    # --- 11. expression arithmetic -----------------------------------------

    def test_division_by_zero_is_an_error(self):
        for expr in ("10 / 0", "5 % 0", "1.5 / 0"):
            with self.subTest(expr=expr):
                result = run_shell(f'let x = {expr}; echo "[$x] $?"')
                self.assertEqual(result.stdout, b"[] 1\n")
                self.assertEqual(result.stderr, b"wsh: division by zero\n")

    def test_minimum_integer_wraps_like_bash(self):
        self.assert_output(
            "let m = -9223372036854775807 - 1; let a = m / -1; let b = m % -1; let c = -m; let d = abs(m); echo $a $b $c $d",
            "-9223372036854775808 0 -9223372036854775808 -9223372036854775808\n",
        )

    def test_only_canonical_numerals_are_numbers(self):
        cases = [
            ('"1.10" == "1.1"', "false"),
            ('"007" == "7"', "false"),
            ('"inf" == "infinity"', "false"),
            ('"nan" == "nan"', "true"),
            ('"-0" == "0"', "true"),
            ('1 == "1.0"', "true"),
            ('"9" < "10"', "true"),
            ('"09" < "1"', "true"),
            ('"1" + ".0"', "1.0"),
            ('"007" + "1"', "0071"),
            ('"2" + "3"', "5"),
            ('"1.5" * 2', "3"),
        ]
        for expr, expected in cases:
            with self.subTest(expr=expr):
                self.assert_output(f"let r = {expr}; echo $r", expected + "\n")

    def test_arithmetic_on_non_numbers_is_an_error(self):
        for expr, operand in (('"abc" - 1', "abc"), ('2 * "007"', "007"), ('-"x"', "x"), ("missing / 2", "")):
            with self.subTest(expr=expr):
                result = run_shell(f"let r = {expr}; echo $?")
                self.assertEqual(result.stdout, b"1\n")
                self.assertEqual(result.stderr.decode(), f"wsh: not a number: '{operand}'\n")
        self.assert_output("let total = 0; for n in 1 2 3 { let total = total + n }; echo $total", "6\n")

    # --- command substitution without a process --------------------------------

    def test_substitutions_of_printing_builtins_match_bash(self):
        # Those that only print run in the shell itself; the rest must not.
        setup = "v='a  b'; star='*'; n=1; set -- one 'two  three'; "
        for command in (
            'x=$(echo hi); echo "[$x]$?"',
            'x=$(false); echo "$?"; x=$(false || echo "$?"); echo "$x"',
            'x=$(true && echo a; false && echo b || printf c); echo "$x$?"',
            'x=$(printf "a\\n\\n\\n"); echo "[$x]"',
            'echo $(echo "$v" $v ${v}) "$(echo "$2" $2 $# "$star")"',
            "x=$(printf '%s|%03d' \"$v\" $n); echo \"$x\"",
            'cd /; echo "$(pwd)" $(pwd -P)',
            'x=$(echo $star); [ "$x" != "*" ] && echo listed',
            'x=$(printf -v n 5; echo "$n"); echo "$x $n"',
            'x=$(echo ${new=1}); echo "$x[$new]"',
            'x=$(n=9; echo "$n"; exit 4); echo "$x $? $n"',
            'x=$(cd /; pwd); [ "$PWD" = / ] || echo "$x"',
            'echo() { printf "f:%s" "$1"; }; x=$(echo hi); echo "$x"',
            'set -u; x=$(echo "$nope" 2>/dev/null); echo "after[$x]"',
            'set -e; x=$(false; echo on); echo "$x"',
            'set -e; x=$(echo a; false); echo unreached',
            'set -e; shopt -s inherit_errexit; x=$(false; echo on); echo unreached',
            'set -E; trap "printf E" ERR; x=$(false; echo a); echo "$x"',
            'trap "printf D" DEBUG; x=$(echo a; echo b); trap - DEBUG; echo "$x"',
            'false | true; x=$(echo a); echo "${PIPESTATUS[@]}"',
            'declare -A m; declare -n r="arr[n=7]"; arr=(x); x=$(echo $r); echo "$n"',
            'RANDOM=5; a=$RANDOM; RANDOM=5; x=$(echo $RANDOM); [ $a = $RANDOM ] && echo same',
            'x=$(printf "%d" zz 2>/dev/null); echo "$x $?"',
            'x=$(echo "$(echo "$(echo deep)")"); echo $x',
            'exec 1>&-; x=$(echo quiet); echo "$x" >&2',
        ):
            with self.subTest(command=command):
                expected = subprocess.run(
                    ["bash", "-c", setup + command], cwd=ROOT, capture_output=True, timeout=10
                )
                result = run_shell(setup + command)
                self.assertEqual(
                    (result.stdout, result.returncode), (expected.stdout, expected.returncode)
                )
                if "exec" in command:
                    self.assertEqual(result.stderr, expected.stderr)


class SmallStackTests(unittest.TestCase):
    """The shell starts and runs ordinary commands under `ulimit -s 64`, as
    Bash does: no large buffer may live on the stack."""

    CHAIN = "f() { [ $1 -gt 0 ] && f $(($1-1)) || echo end; }; f %d"
    REFUSED = "wsh: maximum function call depth reached\n"

    def run_small(self, command, kib=64, shell=(str(SHELL), "--no-config")):
        import resource

        def limit():
            resource.setrlimit(resource.RLIMIT_STACK, (kib * 1024, kib * 1024))

        return subprocess.run(
            [*shell, "-c", command], preexec_fn=limit,
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10,
            # The environment is on the stack too, so its size must not vary.
            env={"PATH": os.environ["PATH"][:1024]},
        )

    def test_ordinary_commands_run(self):
        for command, expected in [
            (":", ""),
            ("for i in 1 2 3; do :; done; echo loop", "loop\n"),
            ("f() { echo called; }; f", "called\n"),
            ("echo $(echo sub)", "sub\n"),
            ("f() { echo $1; }; f arg", "arg\n"),
            ("f() { if [ $1 = x ]; then echo yes; fi; }; f x", "yes\n"),
            ("echo $(/bin/echo forked)", "forked\n"),
            ("echo a | cat", "a\n"),
            ("/bin/echo external", "external\n"),
        ]:
            with self.subTest(command=command):
                result = self.run_small(command)
                self.assertEqual((result.returncode, result.stdout), (0, expected), result.stderr)

    def test_a_hundred_calls_fit_in_a_megabyte(self):
        result = self.run_small(self.CHAIN % 100, 1024)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "end\n", ""))

    def test_the_call_limit_is_reached_under_the_usual_stack(self):
        result = self.run_small(self.CHAIN % 255, 8192)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "end\n", ""))
        result = self.run_small("f() { f; }; f; echo $?", 8192)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "1\n", self.REFUSED))

    def test_nesting_past_a_small_stack_is_refused(self):
        for kib in (64, 256, 1024):
            for command in [
                "f() { f; }; f; echo $?",
                # Refused in the test of the `if`, the innermost call is 0.
                "f() { if :; then for i in 1; do { f; }; done; fi; }; f; echo 1",
                "f() { eval f; }; f; echo $?",
                "x='eval \"$x\"'; eval \"$x\"; echo $?",
            ]:
                with self.subTest(kib=kib, command=command):
                    result = self.run_small(command, kib)
                    self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "1\n", self.REFUSED))

    def test_a_command_substitution_runs_under_a_small_stack(self):
        for command in [
            "f() { echo hi; }; x=$(f); echo $x",
            "f() { echo hi; }; echo $(f)",
            "f() { echo hi; }; x=$(f | cat); echo $x",
        ]:
            with self.subTest(command=command):
                result = self.run_small(command)
                self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "hi\n", ""))

    def test_a_very_small_stack_runs_or_refuses_cleanly(self):
        for command in ["f() { echo $1; }; f 2", "for i in 1 2; do echo $i; done"]:
            with self.subTest(command=command):
                result = self.run_small(command, 32)
                self.assertIn(result.returncode, (0, 1), result.stderr)
                # The loop goes on after a refusal, so each round may report one.
                self.assertEqual(result.stderr.replace(self.REFUSED, ""), "")
                self.assertGreater(result.returncode + len(result.stdout), 0)

    def test_a_lowered_limit_is_noticed(self):
        # macOS may refuse to shrink the stack of a running process.
        if self.run_small("ulimit -s 256", 8192, [shutil.which("bash"), "--norc"]).returncode != 0:
            self.skipTest("Bash cannot lower the stack limit here either")
        result = self.run_small("f() { f; }; :; ulimit -s 256; f; echo $?", 8192)
        self.assertEqual((result.returncode, result.stdout, result.stderr), (0, "1\n", self.REFUSED))


class Session:
    """A pty-driven interactive shell, as in tests/pty_test.py."""

    def __init__(self, cwd):
        self.data_home = tempfile.TemporaryDirectory(prefix="wsh-pty-")
        env = dict(os.environ)
        env["TERM"] = "xterm-256color"
        env["XDG_CONFIG_HOME"] = os.path.join(self.data_home.name, "config")
        env["XDG_DATA_HOME"] = os.path.join(self.data_home.name, "data")
        env.pop("PWD", None)
        os.makedirs(os.path.join(env["XDG_DATA_HOME"], "wsh"), exist_ok=True)
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(cwd)
            os.execve(str(SHELL), ["wsh"], env)
            os._exit(127)
        self.buf = b""

    def read_until(self, needle, timeout=8.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            if needle in self.buf:
                return True
            ready, _, _ = select.select([self.fd], [], [], 0.2)
            if ready:
                try:
                    chunk = os.read(self.fd, 65536)
                except OSError:
                    return False
                if not chunk:
                    return False
                self.buf += chunk
        return needle in self.buf

    def send(self, data):
        os.write(self.fd, data.encode())

    def close(self):
        try:
            os.kill(self.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        try:
            os.close(self.fd)
            os.waitpid(self.pid, 0)
        except ChildProcessError:
            pass
        self.data_home.cleanup()


def strip_ansi(data):
    return re.sub(rb"\x1b\[[0-9;?]*[A-Za-z]", b"", data)


class InteractiveCdTests(unittest.TestCase):
    def test_prompt_follows_the_logical_directory(self):
        with tempfile.TemporaryDirectory(prefix="wsh-core-") as temp_dir:
            base = pathlib.Path(temp_dir).resolve()
            (base / "real" / "sub").mkdir(parents=True)
            (base / "shortcut").symlink_to(base / "real" / "sub")
            session = Session(base)
            try:
                self.assertTrue(session.read_until("❯".encode()), session.buf[-200:])
                session.buf = b""
                session.send("cd shortcut\r")
                self.assertTrue(session.read_until(b"shortcut"), strip_ansi(session.buf))
                session.buf = b""
                session.send("echo [$PWD]\r")
                self.assertTrue(session.read_until(f"[{base}/shortcut]".encode()), strip_ansi(session.buf))
                session.buf = b""
                session.send("cd ..; echo [$PWD]\r")
                self.assertTrue(session.read_until(f"[{base}]".encode()), strip_ansi(session.buf))
            finally:
                session.close()


if __name__ == "__main__":
    if not SHELL.is_file():
        print(
            f"error: {SHELL} does not exist; run `zig build -Doptimize=ReleaseFast` first",
            file=sys.stderr,
        )
        sys.exit(2)
    unittest.main(verbosity=2)

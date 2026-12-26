#!/usr/bin/env python3
"""End-to-end checks that deeply nested and very long input never crashes wsh.

Every construct that nests is built at three depths and fed to wsh as a script
file, both with `--check` and run:

  100    shallow: output and status equal Bash's where Bash has the shape.
  399    the deepest nest that still works (the limit is 400 levels).
  20000  a clean error or plain success, never a signal, and quickly.

Long flat chains (`a && b && c ...`, `1+1+...`, `a[0][0]...`, `;`, `elif`) are
not nesting and must work at any length.
"""
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile
import time
import unittest


ROOT = pathlib.Path(__file__).resolve().parent.parent
SHELL = ROOT / "zig-out" / "bin" / "wsh"
BASH = shutil.which("bash")

LIMIT = 399
HUGE = 20000
TIME_LIMIT = 10


def nest(open_, inner, close, n):
    return open_ * n + inner + close * n + "\n"


def wrapped(pre, open_, inner, close, post, n):
    return pre + open_ * n + inner + close * n + post + "\n"


# (name, source builder taking a depth, runs in Bash too). These shapes all
# open one syntax level per repetition, so past the limit they are a syntax
# error (status 2) that says "nested too deeply".
SYNTAX = [
    ("subshell", lambda n: nest("( ", "echo hi", " )", n), True),
    ("group", lambda n: nest("{ ", "echo hi;", " }", n), True),
    ("if body", lambda n: nest("if :; then ", "echo hi", "; fi", n), True),
    ("if else", lambda n: nest("if false; then :; else ", "echo hi", "; fi", n), True),
    ("if condition", lambda n: nest("if ", "echo hi", "; then :; fi", n), True),
    ("elif condition", lambda n: nest("if false; then :; elif ", "echo hi", "; then :; fi", n), True),
    ("while body", lambda n: nest("while :; do ", "echo hi", "; break; done", n), True),
    ("while condition", lambda n: nest("while ", "false", "; do break; done", n), True),
    ("until body", lambda n: nest("until false; do ", "echo hi", "; break; done", n), True),
    ("until condition", lambda n: nest("until ", "true", "; do :; done", n), True),
    ("for", lambda n: nest("for i in 1; do ", "echo hi", "; done", n), True),
    ("select", lambda n: nest("select i in 1; do ", "echo hi", "; break; done", n), True),
    ("case", lambda n: nest("case a in a) ", "echo hi", " ;; esac", n), True),
    ("function body", lambda n: nest("f() { ", "echo hi", "; }", n) + "f\n", True),
    ("function keyword", lambda n: nest("function f { ", "echo hi", "; }", n) + "f\n", True),
    ("negation", lambda n: nest("! ( ", "false", " )", n), True),
    ("double bracket", lambda n: "[[ " + "( " * n + "a == a" + " )" * n + " ]] && echo hi\n", True),
    ("wsh if", lambda n: "let x = 1\n" + nest("if x { ", "echo hi", " }", n), False),
    ("wsh else if", lambda n: "let x = 0\n" + "if x { :; }" + " else if x { :; }" * n + " else { echo hi }\n", False),
    ("wsh while", lambda n: "let x = 1\n" + nest("while x { ", "echo hi", "; break }", n), False),
    ("wsh fn", lambda n: nest("fn f() { ", "echo hi", " }", n) + "f\n", False),
]

# Shapes that nest inside one word or one expression. Past the limit they fail
# with an error (parse or expansion) or succeed; they must not crash.
EXPAND = [
    ("command substitution", lambda n: "echo " + "$(" * n + "echo hi" + ")" * n + "\n", True),
    ("arithmetic expansion", lambda n: "echo " + "$((" * n + "1" + "))" * n + "\n", True),
    ("arithmetic parens", lambda n: "echo $((" + "(" * n + "1" + ")" * n + "))\n", True),
    ("arithmetic command", lambda n: "(( " + "(" * n + "1" + ")" * n + " ))\necho $?\n", True),
    ("arithmetic unary", lambda n: "echo $((" + "-" * n + "1))\n", True),
    ("parameter default", lambda n: "echo " + "${a:-" * n + "hi" + "}" * n + "\n", True),
    ("let unary", lambda n: "let x = " + "-" * n + "1\necho $x\n", False),
    ("let not", lambda n: "let x = " + "!" * n + "1\necho $x\n", False),
    ("let parens", lambda n: "let x = " + "(" * n + "1" + ")" * n + "\necho $x\n", False),
    ("let list", lambda n: "let x = " + "[" * n + "1" + "]" * n + "\necho ok\n", False),
    ("let index", lambda n: "let a = [[[1]]]\nlet x = a" + "[0]" * n + "\necho ok\n", False),
    ("let plus", lambda n: "let x = 1" + "+1" * n + "\necho $x\n", False),
]

# Flat chains: one level however long. (name, source builder, runs in Bash.)
FLAT = [
    ("and list", lambda n: ":" + " && :" * n + "\necho hi\n", True),
    ("or list", lambda n: "false" + " || false" * n + " || echo hi\n", True),
    ("semicolons", lambda n: ":; " * n + "echo hi\n", True),
    ("elif chain", lambda n: "if false; then :;\n" + "elif false; then :;\n" * n + "else echo hi; fi\n", True),
    ("double bracket and", lambda n: "[[ a == a" + " && b == b" * n + " ]] && echo hi\n", True),
    ("arithmetic sum", lambda n: "echo $((1" + "+1" * n + "))\n", True),
    ("let sum", lambda n: "let x = 1" + "+1" * n + "\necho $x\n", False),
    ("let and", lambda n: "let x = 1" + " && 1" * n + "\necho $x\n", False),
    ("let index", lambda n: "let a = [1]\nlet x = a" + "[0]" * n + "\necho ok\n", False),
]


# Shapes whose output is not "hi": a select reads end of input, and a
# function or condition body is only defined or never reached.
NO_HI = {"select", "negation", "function body", "function keyword", "while condition", "until condition", "wsh fn"}
# Bash prints a newline when select reaches end of input; wsh does not.
STATUS_ONLY = {"select"}
# The arithmetic evaluator stops at 1024 internal levels, about 340 parentheses.
WORKING_DEPTH = {"arithmetic parens": 300, "arithmetic command": 300}
# The statement itself is a level, so a `[[ (` nest and an else-if chain, which
# are also read one level per link, reach 398 where the others reach 399.
SYNTAX_DEPTH = {"double bracket": 398, "wsh else if": 398}


def run_file(argv, source, cwd):
    """Runs the shell on SOURCE as a script file; returns (status, out, err, seconds)."""
    path = os.path.join(cwd, "script.sh")
    with open(path, "w") as handle:
        handle.write(source)
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "HOME": cwd, "LANG": "C.UTF-8"}
    start = time.monotonic()
    try:
        proc = subprocess.run(
            argv + [path],
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            cwd=cwd,
            env=env,
            timeout=TIME_LIMIT * 3,
        )
    except subprocess.TimeoutExpired:
        return None, b"", b"", time.monotonic() - start
    elapsed = time.monotonic() - start
    return proc.returncode, proc.stdout, proc.stderr[:2000], elapsed


class NestingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.tmp = tempfile.TemporaryDirectory()

    @classmethod
    def tearDownClass(cls):
        cls.tmp.cleanup()

    def wsh(self, source, check=False):
        argv = [str(SHELL), "--no-config"] + (["--check"] if check else [])
        return run_file(argv, source, self.tmp.name)

    def assertSurvives(self, label, result):
        status, _, err, elapsed = result
        self.assertIsNotNone(status, f"{label}: timed out")
        self.assertGreaterEqual(status, 0, f"{label}: killed by signal {-status}")
        self.assertLess(elapsed, TIME_LIMIT, f"{label}: took {elapsed:.1f}s")
        self.assertNotIn(b"panic", err, f"{label}: {err[:200]!r}")

    def test_shallow_nesting_matches_bash(self):
        for name, build, in_bash in SYNTAX + EXPAND + FLAT:
            if not in_bash:
                continue
            with self.subTest(name):
                source = build(100)
                got = self.wsh(source)
                want = run_file([BASH], source, self.tmp.name)
                self.assertEqual(got[0], want[0], name)
                if name not in STATUS_ONLY:
                    self.assertEqual(got[1], want[1], name)
                status, _, _, _ = self.wsh(source, check=True)
                self.assertEqual(status, 0, f"{name}: --check")

    def test_shallow_wsh_forms(self):
        for name, build, in_bash in SYNTAX + EXPAND + FLAT:
            if in_bash:
                continue
            with self.subTest(name):
                status, out, err, _ = self.wsh(build(100))
                self.assertEqual(status, 0, f"{name}: {err[:200]!r}")
                self.assertEqual(self.wsh(build(100), check=True)[0], 0, f"{name}: --check")
                if name not in NO_HI and name.startswith("wsh"):
                    self.assertEqual(out, b"hi\n", name)

    def test_syntax_nesting_to_the_limit_works(self):
        for name, build, _ in SYNTAX:
            with self.subTest(name):
                depth = SYNTAX_DEPTH.get(name, LIMIT)
                status, out, err, elapsed = self.wsh(build(depth))
                # A select reads end of input and fails, as in Bash.
                self.assertEqual(status, 1 if name == "select" else 0, f"{name}: {err[:200]!r}")
                self.assertEqual(out, b"" if name in NO_HI else b"hi\n", name)
                self.assertLess(elapsed, TIME_LIMIT, name)
                self.assertEqual(self.wsh(build(depth), check=True)[0], 0, f"{name}: --check")

    def test_syntax_nesting_past_the_limit_is_a_syntax_error(self):
        for name, build, _ in SYNTAX:
            with self.subTest(name):
                source = build(HUGE)
                for check in (True, False):
                    result = self.wsh(source, check=check)
                    self.assertSurvives(name, result)
                    self.assertEqual(result[0], 2, f"{name} check={check}")
                    self.assertIn(b"nested too deeply", result[2], name)
                    self.assertEqual(result[1], b"", name)

    def test_expansion_nesting_to_the_limit_works(self):
        for name, build, _ in EXPAND:
            with self.subTest(name):
                depth = WORKING_DEPTH.get(name, LIMIT - 1)
                status, out, err, elapsed = self.wsh(build(depth))
                self.assertEqual(status, 0, f"{name}: {err[:200]!r}")
                self.assertLess(elapsed, TIME_LIMIT, name)
                self.assertEqual(self.wsh(build(depth), check=True)[0], 0, f"{name}: --check")

    def test_expansion_nesting_past_the_limit_never_crashes(self):
        for name, build, _ in EXPAND:
            with self.subTest(name):
                source = build(HUGE)
                for check in (True, False):
                    result = self.wsh(source, check=check)
                    self.assertSurvives(name, result)
                    self.assertIn(result[0], (0, 1, 2), f"{name} check={check}")

    def test_flat_chains_have_no_limit(self):
        for name, build, in_bash in FLAT:
            for n in (100, HUGE):
                with self.subTest(f"{name} {n}"):
                    source = build(n)
                    status, out, err, elapsed = self.wsh(source)
                    self.assertEqual(status, 0, f"{name}: {err[:200]!r}")
                    self.assertLess(elapsed, TIME_LIMIT, name)
                    if in_bash and n == 100:
                        want = run_file([BASH], source, self.tmp.name)
                        self.assertEqual(out, want[1], name)
                    self.assertEqual(self.wsh(source, check=True)[0], 0, f"{name}: --check")

    def test_flat_chains_of_100000_parse_and_run(self):
        for name, build, _ in FLAT:
            with self.subTest(name):
                source = build(100_000)
                self.assertEqual(self.wsh(source, check=True)[0], 0, f"{name}: --check")
                self.assertSurvives(name, self.wsh(source))

    def test_pipeline_stages(self):
        # One process per stage: the user asked for them, so 200 run and a
        # huge pipeline is only parsed.
        status, out, err, _ = self.wsh(":" + " | cat" * 200 + "\necho hi\n")
        self.assertEqual((status, out), (0, b"hi\n"), err[:200])
        source = ":" + " | :" * HUGE + "\n"
        result = self.wsh(source, check=True)
        self.assertSurvives("pipeline", result)
        self.assertEqual(result[0], 0)

    def test_expression_chains_keep_short_circuit_and_order(self):
        script = (
            "fn t(n) { echo \"t$n\" >&2; return 1 }\n"
            "let a = false && t(1) && t(2)\n"
            "let b = true || t(3) || t(4)\n"
            "let c = true && t(5) && t(6)\n"
            "let d = 1 + 2 + 3 + 4\n"
            "let l = [[1, 2], [3, 4]]\n"
            "let e = l[1][0]\n"
            "echo $a $b $d $e\n"
        )
        status, out, err, _ = self.wsh(script)
        self.assertEqual(status, 0, err[:300])
        self.assertEqual(out, b"false true 10 3\n")
        self.assertEqual(err, b"t5\n")

    def test_expansion_depth_is_restored(self):
        # Many sequential substitutions, each failing or not, never use up the
        # allowance: only nesting counts.
        script = (
            "for i in $(seq 1 1000); do x=$(echo $((i + 1))); done\n"
            "for i in $(seq 1 1000); do x=$(false); y=$((1 + 1)); done\n"
            "x=$(exit 3); echo $?\n"
            "f() { echo $(return 4; echo no); }\nf\n"
            "x=$( ( exit 5 ) ); echo $?\n"
            "trap 'x=$(echo $((1))); echo trap $x' EXIT\n"
            "echo $(( $(echo $(echo 1)) + 1 ))\n"
        )
        status, out, err, _ = self.wsh(script)
        self.assertEqual(status, 0, err[:300])
        self.assertEqual(out, b"3\n\n5\n2\ntrap 1\n")
        want = run_file([BASH], script, self.tmp.name)
        self.assertEqual(out, want[1])


if __name__ == "__main__":
    if not SHELL.exists():
        sys.exit(f"missing {SHELL}: run `zig build -Doptimize=ReleaseFast` first")
    unittest.main()

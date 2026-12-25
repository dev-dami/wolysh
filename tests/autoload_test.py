#!/usr/bin/env python3
"""End-to-end checks for autoloaded functions and `funcsave`."""
import os
import pathlib
import re
import subprocess
import tempfile
import time
import unittest

from compat_editor_test import Session

ROOT = pathlib.Path(__file__).resolve().parent.parent
SHELL = ROOT / "zig-out" / "bin" / "wsh"


class AutoloadTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="wsh-autoload-")
        self.addCleanup(tmp.cleanup)
        self.home = pathlib.Path(tmp.name).resolve()
        self.config = self.home / "config"
        self.funcs = self.config / "wsh" / "functions"
        self.funcs.mkdir(parents=True)

    def wsh(self, script, env=None, args=(), autoload=True):
        full = dict(os.environ)
        full.pop("wsh_function_path", None)
        full.pop("wsh_autoload", None)
        if autoload:
            full["wsh_autoload"] = "1"
        full["XDG_CONFIG_HOME"] = str(self.config)
        full["HOME"] = str(self.home)
        full.update(env or {})
        return subprocess.run(
            [str(SHELL), "--no-config", *args, "-c", script],
            cwd=self.home, capture_output=True, text=True, timeout=10, env=full,
        )

    def test_scripts_and_dash_c_do_not_autoload_by_default(self):
        marker = self.home / "marker"
        (self.funcs / "greet.wsh").write_text(f"echo sourced >> {marker}\ngreet() {{ echo hi; }}\n")
        r = self.wsh("greet; echo rc=$?", autoload=False)
        self.assertEqual(r.stdout, "rc=127\n")
        self.assertIn("command not found", r.stderr)
        self.assertFalse(marker.exists())
        r = self.wsh("type greet", autoload=False)
        self.assertNotIn("autoloaded", r.stdout)
        # An interactive shell autoloads without any opt-in.
        r = self.wsh("greet", autoload=False, args=("-i",))
        self.assertEqual(r.stdout, "hi\n", r.stderr)

    def test_pipeline_stage_sources_in_its_own_process(self):
        (self.funcs / "stage.wsh").write_text("cd /\nPARENT_LEAK=1\nstage() { cat; }\n")
        r = self.wsh("echo x | stage; pwd; echo leak=${PARENT_LEAK:-none}")
        self.assertEqual(r.stdout, f"x\n{self.home}\nleak=none\n", r.stderr)

    def test_exit_in_a_call_stops_the_rest_of_the_expression(self):
        (self.funcs / "lazy.wsh").write_text("exit 7\n")
        r = self.wsh('let x = echo(lazy(), "$(echo after > marker)"); echo no')
        self.assertEqual((r.returncode, r.stdout), (7, ""), r.stderr)
        self.assertFalse((self.home / "marker").exists())
        # The call around it is not loaded either, so its status stays 7.
        (self.funcs / "outer.wsh").write_text("exit 9\n")
        for expr in ("outer(lazy(), 1 / 0)", "outer(lazy())", "1 + lazy()", "[lazy(), outer()]"):
            r = self.wsh(f"let x = {expr}; echo no")
            self.assertEqual((r.returncode, r.stdout, r.stderr), (7, "", ""), expr)

    def test_pipeline_stage_file_that_exits_never_runs_path_program(self):
        # `tr` exists on PATH; a file that runs `exit 7` ends the stage there.
        (self.funcs / "tr.wsh").write_text("exit 7\n")
        r = self.wsh("echo abc | tr a-z A-Z; echo rc=$?")
        self.assertEqual(r.stdout, "rc=7\n", r.stderr)

    def test_expression_call_whose_file_exits_never_runs_path_program(self):
        (self.funcs / "touch.wsh").write_text("exit 7\n")
        r = self.wsh('let ok = touch("marker"); echo after')
        self.assertEqual((r.returncode, r.stdout), (7, ""), r.stderr)
        self.assertFalse((self.home / "marker").exists())

    def test_background_command_sources_in_the_child(self):
        (self.funcs / "bgjob.wsh").write_text("cd /\nPARENT_LEAK=1\nbgjob() { echo ran; }\n")
        r = self.wsh("bgjob & wait; pwd; echo leak=${PARENT_LEAK:-none}; declare -F bgjob; echo f=$?")
        self.assertEqual(r.stdout, f"ran\n{self.home}\nleak=none\nf=1\n", r.stderr)
        (self.funcs / "tr.wsh").write_text("cd /\nPARENT_LEAK=1\n")
        r = self.wsh("echo abc | { tr a-z A-Z & wait; }; tr x y </dev/null & wait; pwd; echo leak=${PARENT_LEAK:-none}")
        self.assertEqual(r.stdout, f"ABC\n{self.home}\nleak=none\n", r.stderr)

    def test_pipeline_stage_falls_through_to_path(self):
        (self.funcs / "tr.wsh").write_text("other() { :; }\n")
        r = self.wsh("echo abc | tr a-z A-Z")
        self.assertEqual(r.stdout, "ABC\n", r.stderr)

    def test_default_dir_autoloads_and_passes_arguments(self):
        (self.funcs / "greet.wsh").write_text('greet() { echo "hello $1 $#"; }\n')
        r = self.wsh("greet world x; greet again")
        self.assertEqual(r.stdout, "hello world 2\nhello again 1\n", r.stderr)

    def test_wsh_syntax_file(self):
        (self.funcs / "shout.wsh").write_text('fn shout(word) {\n    print "${word}!"\n}\n')
        r = self.wsh("shout hey")
        self.assertEqual(r.stdout, "hey!\n", r.stderr)

    def test_home_fallback_without_xdg(self):
        target = self.home / ".config" / "wsh" / "functions"
        target.mkdir(parents=True)
        (target / "hi.wsh").write_text("hi() { echo from-home; }\n")
        r = self.wsh("hi", env={"XDG_CONFIG_HOME": ""})
        self.assertEqual(r.stdout, "from-home\n", r.stderr)

    def test_function_path_variable_overrides_default(self):
        other = self.home / "other"
        other.mkdir()
        (other / "where.wsh").write_text("where() { echo other; }\n")
        (self.funcs / "where.wsh").write_text("where() { echo default; }\n")
        r = self.wsh("where", env={"wsh_function_path": str(other)})
        self.assertEqual(r.stdout, "other\n", r.stderr)
        r = self.wsh(f"wsh_function_path={other}:{self.funcs}; where")
        self.assertEqual(r.stdout, "other\n", r.stderr)

    def test_file_that_does_not_define_name_falls_through_to_path(self):
        (self.funcs / "echo2.wsh").write_text("other_name() { echo no; }\n")
        r = self.wsh("echo2 hi; echo status=$?")
        self.assertIn("command not found", r.stderr)
        self.assertEqual(r.stdout, "status=127\n")
        (self.funcs / "true.wsh").write_text("other_name() { echo no; }\n")
        r = self.wsh("true; echo status=$?")
        self.assertEqual(r.stdout, "status=0\n", r.stderr)

    def test_miss_is_cached_for_the_session(self):
        marker = self.home / "marker"
        (self.funcs / "noop.wsh").write_text(f"echo sourced >> {marker}\n")
        r = self.wsh("noop; noop; noop")
        self.assertEqual(marker.read_text(), "sourced\n", r.stderr)

    def test_builtin_and_function_take_priority(self):
        (self.funcs / "echo.wsh").write_text("echo() { command echo shadowed; }\n")
        (self.funcs / "mine.wsh").write_text("mine() { echo autoloaded; }\n")
        r = self.wsh("echo plain; mine() { echo defined; }; mine")
        self.assertEqual(r.stdout, "plain\ndefined\n", r.stderr)

    def test_autoload_in_pipeline_and_substitution(self):
        (self.funcs / "up.wsh").write_text("up() { tr a-z A-Z; }\n")
        (self.funcs / "val.wsh").write_text("val() { echo 42; }\n")
        r = self.wsh("echo abc | up; x=$(val); echo $x")
        self.assertEqual(r.stdout, "ABC\n42\n", r.stderr)

    def test_autoloaded_function_runs_in_every_kind_of_call(self):
        # The name is looked up again once its file has been sourced, so the
        # function the file defines runs: as a command, as a pipeline stage,
        # as a background job and inside an expression.
        for name in ("one", "two", "three", "four"):
            (self.funcs / f"{name}.wsh").write_text(f"{name}() {{ echo {name}-ran; }}\n")
        r = self.wsh("one; echo x | two; three & wait; if four { echo yes }")
        self.assertEqual(r.stdout, "one-ran\ntwo-ran\nthree-ran\nfour-ran\nyes\n", r.stderr)

    def test_disabled_builtin_is_not_found_and_autoloads(self):
        # `enable -n` turns a builtin off at run time, so a file of that name
        # is autoloaded in its place until `enable` turns it back on.
        (self.funcs / "echo.wsh").write_text("echo() { command echo autoloaded; }\n")
        r = self.wsh("echo a; enable -n echo; echo b; enable echo; echo c")
        self.assertEqual(r.stdout, "a\nautoloaded\nautoloaded\n", r.stderr)

    def test_no_directory_changes_nothing(self):
        r = self.wsh("nosuchcmd", env={"XDG_CONFIG_HOME": str(self.home / "none")})
        self.assertEqual(r.returncode, 127)
        self.assertIn("command not found", r.stderr)

    def test_new_file_is_found_after_the_directory_changes(self):
        # The cache keys on the directory mtime, which the kernel stamps from a
        # coarse clock: a file written in the same tick as the first listing
        # leaves it unchanged. Push the mtime forward so the test does not race.
        later = time.time() + 5
        r = self.wsh(
            f"late; echo first=$?; printf 'late() {{ echo now; }}\\n' > {self.funcs}/late.wsh;"
            f" touch -d @{int(later)} {self.funcs}; late"
        )
        self.assertIn("first=127", r.stdout)
        self.assertTrue(r.stdout.endswith("now\n"), r.stdout + r.stderr)

    def test_funcsave_round_trips(self):
        r = self.wsh("f() { echo saved \"$@\"; }; funcsave f; echo rc=$?")
        self.assertEqual(r.stdout, "rc=0\n", r.stderr)
        saved = self.funcs / "f.wsh"
        self.assertTrue(saved.exists())
        r = self.wsh("declare -f f")
        self.assertIn("f() { echo saved", saved.read_text())
        r = self.wsh("f one two")
        self.assertEqual(r.stdout, "saved one two\n", r.stderr)

    def test_funcsave_creates_dir_and_takes_d(self):
        target = self.home / "a" / "b"
        r = self.wsh(f"g() {{ echo g; }}; h() {{ echo h; }}; funcsave -d {target} g h")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertTrue((target / "g.wsh").exists() and (target / "h.wsh").exists())
        r = self.wsh("g", env={"wsh_function_path": str(target)})
        self.assertEqual(r.stdout, "g\n", r.stderr)

    def test_funcsave_keeps_a_symlinked_target(self):
        victim = self.home / "victim"
        victim.write_text("precious\n")
        self.funcs.mkdir(parents=True, exist_ok=True)
        (self.funcs / "f.wsh").symlink_to(victim)
        r = self.wsh("f() { echo saved; }; funcsave f; echo rc=$?")
        self.assertEqual(r.stdout, "rc=0\n", r.stderr)
        self.assertEqual(victim.read_text(), "precious\n")
        saved = self.funcs / "f.wsh"
        self.assertFalse(saved.is_symlink())
        self.assertIn("f() { echo saved", saved.read_text())

    def test_funcsave_keeps_the_mode_of_an_existing_file(self):
        self.funcs.mkdir(parents=True, exist_ok=True)
        existing = self.funcs / "p.wsh"
        existing.write_text("old\n")
        existing.chmod(0o600)
        r = self.wsh("p() { echo new; }; funcsave p")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("echo new", existing.read_text())
        self.assertEqual(existing.stat().st_mode & 0o777, 0o600)

    def test_relative_function_path_follows_cd_with_equal_mtimes(self):
        for n in ("p1", "p2"):
            (self.home / n / "functions").mkdir(parents=True)
        (self.home / "p1" / "functions" / "a1.wsh").write_text("a1() { echo one; }\n")
        (self.home / "p2" / "functions" / "a2.wsh").write_text("a2() { echo two; }\n")
        for n in ("p1", "p2"):
            os.utime(self.home / n / "functions", (1_700_000_000, 1_700_000_000))
        r = self.wsh("cd p1; a1; cd ../p2; a2", env={"wsh_function_path": "functions"})
        self.assertEqual(r.stdout, "one\ntwo\n", r.stderr)

    def test_autoload_output_follows_the_commands_redirect(self):
        (self.funcs / "f.wsh").write_text("echo loading\nf() { echo body; }\n")
        out = self.home / "out"
        r = self.wsh(f"f >{out}")
        self.assertEqual(r.stdout, "", r.stderr)
        self.assertEqual(out.read_text(), "loading\nbody\n")

    def test_funcsave_honours_a_restrictive_umask_for_a_new_file(self):
        r = self.wsh("umask 077; q() { echo q; }; funcsave q")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual((self.funcs / "q.wsh").stat().st_mode & 0o777, 0o600)

    def test_funcsave_of_a_non_function_fails(self):
        r = self.wsh("funcsave nope; echo rc=$?")
        self.assertEqual(r.stdout, "rc=1\n")
        self.assertIn("nope: not a function", r.stderr)
        self.assertFalse((self.funcs / "nope.wsh").exists())

    def test_type_and_which_report_the_autoload_path(self):
        (self.funcs / "lazy.wsh").write_text("lazy() { echo hi; }\n")
        path = self.funcs / "lazy.wsh"
        r = self.wsh("type lazy; type -t lazy")
        self.assertEqual(
            r.stdout, f"lazy is a function autoloaded from {path}\nfunction\n", r.stderr
        )
        # Scripts get the `which` program; the builtin is for interactive use.
        r = self.wsh("which lazy", args=("-i",))
        self.assertEqual(r.stdout, f"lazy: shell function autoloaded from {path}\n", r.stderr)
        r = self.wsh("lazy >/dev/null; type lazy")
        self.assertTrue(r.stdout.startswith("lazy is a function\n"), r.stdout)

    def test_script_without_directory_matches_bash(self):
        r = self.wsh("echo hi; ls /nonexistent-dir-xyz 2>/dev/null; echo $?",
                     env={"XDG_CONFIG_HOME": str(self.home / "none")})
        self.assertRegex(r.stdout, "^hi\n[12]\n$")


class AutoloadEditorTests(unittest.TestCase):
    def test_highlight_and_completion_know_autoloadable_names(self):
        tmp = tempfile.TemporaryDirectory(prefix="wsh-autoload-pty-")
        self.addCleanup(tmp.cleanup)
        funcs = pathlib.Path(tmp.name)
        (funcs / "zzlazy.wsh").write_text("zzlazy() { echo hi; }\n")
        s = Session(env={"wsh_function_path": str(funcs)})
        self.addCleanup(s.close)
        s.buf = b""
        s.send("zzlazy")
        s.drain(0.5)
        # The editor writes only what changed, so look for the colour that
        # the finished word ends in rather than the whole word at once.
        self.assertIn(b"\x1b[36mzzlazy", s.buf)
        s.send(b"\x15")
        s.buf = b""
        s.send("zznope")
        s.drain(0.5)
        self.assertIn(b"\x1b[31m", s.buf)
        self.assertNotIn(b"\x1b[36m", s.buf)
        s.send(b"\x15")
        s.buf = b""
        s.send("zzla\t")
        s.drain(0.6)
        self.assertIn(b"zzlazy", s.buf)


if __name__ == "__main__":
    unittest.main()

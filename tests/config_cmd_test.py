#!/usr/bin/env python3
"""End-to-end checks for `wsh config`: list, get, set, unset, path and edit,
with XDG_CONFIG_HOME pointed at a temporary directory."""
import os
import pathlib
import subprocess
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parent.parent
SHELL = ROOT / "zig-out" / "bin" / "wsh"

SETTINGS = [
    "prompt", "git_prompt", "autosuggest", "suggest", "highlight",
    "completion", "autocomplete", "autocomplete_rows", "node_bin", "node_switch", "recovery_hints", "python_venv", "workspace_exec", "history_limit",
]


class ConfigCommandTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.home = pathlib.Path(self.tmp.name)
        self.config = self.home / "cfg" / "wsh" / "config"

    def wsh(self, *args, **env):
        e = dict(os.environ)
        e.update(HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "cfg"))
        e.update(env)
        return subprocess.run(
            [str(SHELL), "config", *args],
            capture_output=True, text=True, env=e, timeout=20,
        )

    def test_list_shows_every_setting_with_defaults(self):
        for args in ((), ("list",)):
            r = self.wsh(*args)
            self.assertEqual(r.returncode, 0, r.stderr)
            names = [l.split()[0] for l in r.stdout.splitlines()[1:len(SETTINGS) + 1]]
            self.assertEqual(names, SETTINGS)
            self.assertIn("default", r.stdout.splitlines()[2])
            self.assertIn(str(self.config), r.stdout)

    def test_set_get_unset_round_trip(self):
        r = self.wsh("set", "git_prompt", "false")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.wsh("get", "git_prompt").stdout, "false\n")
        text = self.config.read_text()
        self.assertIn("# set by wsh config\nlet git_prompt = false\n", text)
        self.assertIn("false", [l.split()[1] for l in self.wsh().stdout.splitlines() if l.startswith("git_prompt")])

        self.wsh("set", "suggest", "recent")
        self.assertIn("let suggest = 'recent'", self.config.read_text())
        self.assertEqual(self.wsh("get", "suggest").stdout, "recent\n")

        r = self.wsh("unset", "git_prompt")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.wsh("get", "git_prompt").stdout, "true\n")
        self.assertNotIn("git_prompt", self.config.read_text())

    def test_set_replaces_an_existing_line_in_place(self):
        self.config.parent.mkdir(parents=True)
        self.config.write_text("alias ll = ls -l\nlet highlight = true # keep\nalias gs = git status\n")
        self.assertEqual(self.wsh("set", "highlight", "false").returncode, 0)
        self.assertEqual(
            self.config.read_text(),
            "alias ll = ls -l\nlet highlight = false\nalias gs = git status\n",
        )

    def test_invalid_values_are_rejected(self):
        for name, value in (("git_prompt", "maybe"), ("suggest", "newest"), ("history_limit", "0"), ("history_limit", "x")):
            r = self.wsh("set", name, value)
            self.assertEqual(r.returncode, 2, (name, value, r.stderr))
            self.assertIn(name, r.stderr)
        self.assertFalse(self.config.exists())

    def test_unknown_name_suggests_the_closest(self):
        r = self.wsh("get", "git_promt")
        self.assertEqual(r.returncode, 2)
        self.assertIn("did you mean 'git_prompt'", r.stderr)
        r = self.wsh("set", "zzzzzzzz", "true")
        self.assertEqual(r.returncode, 2)
        self.assertIn("unknown setting", r.stderr)

    def test_computed_values_are_flagged(self):
        self.config.parent.mkdir(parents=True)
        self.config.write_text("let history_limit = $LIMIT\n")
        self.assertIn("*", self.wsh().stdout)
        self.assertIn("may be computed", self.wsh("get", "history_limit").stderr)

    def test_path_and_edit(self):
        self.assertEqual(self.wsh("path").stdout, f"{self.config}\n")
        r = self.wsh("edit", EDITOR="echo editing", VISUAL="")
        self.assertEqual(r.stdout, f"editing {self.config}\n")
        self.assertTrue(self.config.parent.is_dir())

    def test_a_fresh_interactive_shell_honours_a_set_value(self):
        self.assertEqual(self.wsh("set", "history_limit", "123").returncode, 0)
        e = dict(os.environ, HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "cfg"))
        r = subprocess.run(
            [str(SHELL), "-i", "-c", "echo $history_limit"],
            capture_output=True, text=True, env=e, timeout=20,
        )
        self.assertEqual(r.stdout.strip(), "123", r.stderr)

    def test_values_are_written_as_literal_text_that_never_runs(self):
        mark = self.home / "ran"
        for name, value in (
            ("color_command", f"$(touch {mark})"),
            ("color_error", f"`touch {mark}`"),
            ("prompt", f"it's $(touch {mark}) \\ \"q\" $USER"),
        ):
            r = self.wsh("set", name, value)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(self.wsh("get", name).stdout, value + "\n", name)
            self.assertNotIn("*", [l.split()[1] for l in self.wsh().stdout.splitlines() if l.startswith(name)][0])
        e = dict(os.environ, HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "cfg"))
        r = subprocess.run(
            [str(SHELL), "-i", "-c", "echo \"$color_command|$color_error|$prompt\""],
            capture_output=True, text=True, env=e, timeout=20,
        )
        self.assertFalse(mark.exists(), "a config value was executed")
        self.assertIn(f"$(touch {mark})|`touch {mark}`|it's $(touch {mark})", r.stdout, r.stderr)

    def test_an_unmatched_substitution_opener_loads_as_literal_text(self):
        for value in ("a$(b", "x${y", "p`q"):
            with self.subTest(value=value):
                self.assertEqual(self.wsh("set", "color_command", value).returncode, 0)
                self.assertEqual(self.wsh("get", "color_command").stdout, value + "\n")
                e = dict(os.environ, HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "cfg"))
                r = subprocess.run(
                    [str(SHELL), "-i", "-c", "echo \"$color_command\""],
                    capture_output=True, text=True, env=e, timeout=20,
                )
                self.assertEqual(r.stdout, value + "\n", r.stderr)
                self.assertEqual(r.stderr, "")

    def test_set_refuses_to_replace_an_unreadable_config(self):
        self.config.parent.mkdir(parents=True)
        self.config.mkdir()  # a directory where the file should be: open or read fails
        r = self.wsh("set", "git_prompt", "false")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("cannot read", r.stderr)
        self.assertTrue(self.config.is_dir())
        self.assertEqual(self.wsh("unset", "git_prompt").returncode, 1)

    def test_set_refuses_to_truncate_an_oversized_config(self):
        self.config.parent.mkdir(parents=True)
        big = "# pad\n" * (3 << 20) + "alias keep = ls\n"  # about 21 MiB
        self.config.write_text(big)
        r = self.wsh("set", "git_prompt", "false")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("too large", r.stderr)
        self.assertEqual(self.config.read_text(), big)

    # B2: only the exact assignment line is ever edited.

    def write_config(self, text):
        self.config.parent.mkdir(parents=True, exist_ok=True)
        self.config.write_text(text)

    def test_set_never_touches_a_shared_line(self):
        text = "let highlight = true; let history_limit = 100\nalias x = y\n"
        self.write_config(text)
        self.assertEqual(self.wsh("set", "highlight", "false").returncode, 0)
        self.assertEqual(self.config.read_text(), text + "\n# set by wsh config\nlet highlight = false\n")
        self.assertEqual(self.wsh("get", "highlight").stdout, "false\n")

    def test_unset_refuses_a_shared_line_and_names_it(self):
        text = "alias x = y\nlet highlight = true; let history_limit = 100\n"
        self.write_config(text)
        r = self.wsh("unset", "highlight")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("line 2", r.stderr)
        self.assertEqual(self.config.read_text(), text)

    def test_set_and_unset_leave_a_multiline_string_alone(self):
        text = "let note = 'first\nlet highlight = true\nlast'\nalias x = y\n"
        self.write_config(text)
        self.assertEqual(self.wsh("set", "highlight", "false").returncode, 0)
        out = self.config.read_text()
        self.assertTrue(out.startswith(text), out)
        self.assertTrue(out.endswith("# set by wsh config\nlet highlight = false\n"), out)
        self.write_config(text)
        r = self.wsh("unset", "highlight")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.config.read_text(), text)

    def test_set_and_unset_leave_a_heredoc_alone(self):
        text = "cat <<EOF\nlet highlight = true\nEOF\nalias x = y\n"
        self.write_config(text)
        self.assertEqual(self.wsh("set", "highlight", "false").returncode, 0)
        out = self.config.read_text()
        self.assertTrue(out.startswith(text), out)
        self.assertTrue(out.endswith("let highlight = false\n"), out)
        self.write_config(text)
        self.assertEqual(self.wsh("unset", "highlight").returncode, 0)
        self.assertEqual(self.config.read_text(), text)

    def test_set_and_unset_leave_an_unindented_function_body_alone(self):
        text = "fn f() {\nlet highlight = true\n}\nalias x = y\n"
        self.write_config(text)
        self.assertEqual(self.wsh("set", "highlight", "false").returncode, 0)
        out = self.config.read_text()
        self.assertTrue(out.startswith(text), out)
        self.assertTrue(out.endswith("let highlight = false\n"), out)
        self.write_config(text)
        r = self.wsh("unset", "highlight")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("line 2", r.stderr)
        self.assertEqual(self.config.read_text(), text)

    def test_set_and_unset_edit_a_plain_line_and_keep_the_rest(self):
        text = "alias x = y\nlet highlight = true  # on\nlet history_limit = 100\n"
        self.write_config(text)
        self.assertEqual(self.wsh("set", "highlight", "false").returncode, 0)
        self.assertEqual(self.config.read_text(), "alias x = y\nlet highlight = false\nlet history_limit = 100\n")
        self.assertEqual(self.wsh("unset", "highlight").returncode, 0)
        self.assertEqual(self.config.read_text(), "alias x = y\nlet history_limit = 100\n")

    # S6: never write what the next read would refuse.

    def test_set_refuses_an_update_that_would_pass_the_read_limit(self):
        head = "alias keep = ls\n"
        pad = "#" * ((16 << 20) - len(head) - 5 - 1) + "\n"
        text = head + pad
        self.assertEqual(len(text), (16 << 20) - 5)
        self.write_config(text)
        r = self.wsh("set", "git_prompt", "false")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("too large", r.stderr)
        self.assertEqual(self.config.read_text(), text)

    def test_help_lists_the_subcommand(self):
        r = subprocess.run([str(SHELL), "--help"], capture_output=True, text=True, timeout=20)
        self.assertIn("wsh config", r.stdout)
        self.assertEqual(self.wsh("--help").returncode, 0)


if __name__ == "__main__":
    unittest.main()

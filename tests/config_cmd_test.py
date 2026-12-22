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

    def wsh(self, *args, cwd=None, **env):
        e = dict(os.environ)
        e.update(HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "cfg"))
        e.update(env)
        return subprocess.run(
            [str(SHELL), "config", *args],
            capture_output=True, text=True, env=e, cwd=cwd, timeout=20,
        )

    def listed_names(self, stdout):
        return [l.split()[0] for l in stdout.splitlines()[1:len(SETTINGS) + 1]]

    def test_list_shows_every_setting_with_defaults(self):
        for args in ((), ("list",)):
            r = self.wsh(*args)
            self.assertEqual(r.returncode, 0, r.stderr)
            names = self.listed_names(r.stdout)
            self.assertEqual(names, SETTINGS)
            self.assertIn("default", r.stdout.splitlines()[2])
            self.assertIn(str(self.config), r.stdout)

    def script_dir(self):
        """A directory holding a script named `config`, as a project might."""
        where = self.home / "project"
        where.mkdir()
        (where / "config").write_text("echo script:$1\n")
        return where

    def test_a_script_named_config_runs_as_a_script(self):
        script_dir = self.script_dir()
        r = self.wsh("hi", cwd=script_dir)
        self.assertEqual((r.returncode, r.stdout), (0, "script:hi\n"), r.stderr)
        # With no such file the word is still an unknown subcommand.
        r = self.wsh("hi", cwd=self.home)
        self.assertEqual(r.returncode, 2)
        self.assertIn("unknown subcommand 'hi'", r.stderr)

    def test_a_config_verb_still_reaches_the_subcommand_beside_that_script(self):
        script_dir = self.script_dir()
        r = self.wsh("list", cwd=script_dir)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.listed_names(r.stdout), SETTINGS)
        self.assertEqual(self.wsh("--help", cwd=script_dir).stdout.splitlines()[0],
                         "usage: wsh config [list]")

    def test_without_a_config_script_the_bare_command_still_lists(self):
        empty = self.home / "empty"
        empty.mkdir()
        r = self.wsh(cwd=empty)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.listed_names(r.stdout), SETTINGS)

    def test_a_bare_config_lists_even_beside_a_regular_file_named_config(self):
        script_dir = self.script_dir()
        r = self.wsh(cwd=script_dir)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.listed_names(r.stdout), SETTINGS)
        self.assertNotIn("script:", r.stdout)

    def test_a_symlinked_config_script_runs_with_a_non_verb_argument(self):
        where = self.home / "linked"
        where.mkdir()
        (where / "real").write_text("echo script:$1\n")
        (where / "config").symlink_to("real")
        r = self.wsh("hi", cwd=where)
        self.assertEqual((r.returncode, r.stdout), (0, "script:hi\n"), r.stderr)

    def test_a_directory_named_config_is_not_a_script(self):
        where = self.home / "dirproj"
        (where / "config").mkdir(parents=True)
        r = self.wsh("hi", cwd=where)
        self.assertEqual(r.returncode, 2)
        self.assertIn("unknown subcommand 'hi'", r.stderr)

    def test_dot_slash_config_always_runs_the_script(self):
        script_dir = self.script_dir()
        e = dict(os.environ, HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "cfg"))
        r = subprocess.run([str(SHELL), "./config", "list"], capture_output=True,
                           text=True, env=e, cwd=script_dir, timeout=20)
        self.assertEqual((r.returncode, r.stdout), (0, "script:list\n"), r.stderr)

    @property
    def settings(self):
        return self.home / "cfg" / "wsh" / "settings.wsh"

    def write_config(self, text):
        self.config.parent.mkdir(parents=True, exist_ok=True)
        self.config.write_text(text)

    def interactive(self, command):
        e = dict(os.environ, HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "cfg"))
        return subprocess.run(
            [str(SHELL), "-i", "-c", command],
            capture_output=True, text=True, env=e, timeout=20,
        )

    def test_set_get_unset_round_trip(self):
        r = self.wsh("set", "git_prompt", "false")
        self.assertEqual(r.returncode, 0, r.stderr)
        r = self.wsh("get", "git_prompt")
        self.assertEqual((r.stdout, r.stderr), ("false\n", "(set by wsh config)\n"))
        self.wsh("set", "suggest", "recent")
        self.assertEqual(
            self.settings.read_text(),
            "# generated by wsh config; edit with wsh config\n"
            "let git_prompt = 'false'\nlet suggest = 'recent'\n",
        )
        self.assertFalse(self.config.exists(), "set must not create the user config")
        row = [l.split() for l in self.wsh().stdout.splitlines() if l.startswith("git_prompt")][0]
        self.assertEqual(row[1:4], ["false", "wsh", "config"])

        r = self.wsh("unset", "git_prompt")
        self.assertEqual(r.returncode, 0, r.stderr)
        r = self.wsh("get", "git_prompt")
        self.assertEqual((r.stdout, r.stderr), ("true\n", "(default)\n"))
        self.assertNotIn("git_prompt", self.settings.read_text())
        self.assertIn("not set by wsh config", self.wsh("unset", "git_prompt").stdout)

    def test_get_reports_a_setting_stored_as_a_universal_variable(self):
        store = self.home / "cfg" / "wsh" / "universal"
        store.parent.mkdir(parents=True, exist_ok=True)
        store.write_text("-\tworkspace_exec\ttrue\n")
        r = self.wsh("get", "workspace_exec")
        self.assertEqual((r.stdout, r.stderr), ("true\n", "(universal variable)\n"))
        row = [l.split() for l in self.wsh().stdout.splitlines() if l.startswith("workspace_exec")][0]
        self.assertEqual(row[1:3], ["true", "universal"])
        self.assertEqual(self.interactive('echo "$workspace_exec"').stdout, "true\n")
        # settings.wsh and the config are loaded after the store and win.
        self.wsh("set", "workspace_exec", "false")
        r = self.wsh("get", "workspace_exec")
        self.assertEqual((r.stdout, r.stderr), ("false\n", "(set by wsh config)\n"))

    def test_a_universal_value_the_reader_ignores_falls_through(self):
        """The store holds any text; `get` and `list` report what a shell uses.

        A universal entry reaches the reader as a string, and its arm in
        `Shell.applySetting` decides whether the value applies at all.
        """
        store = self.home / "cfg" / "wsh" / "universal"
        store.parent.mkdir(parents=True, exist_ok=True)

        def get_after(name, value):
            store.write_text(f"-\t{name}\t{value}\n")
            r = self.wsh("get", name)
            self.assertEqual(r.returncode, 0, (name, value, r.stderr))
            return r.stdout, r.stderr

        # The reader keeps 5000 for anything that is not a positive integer.
        self.assertEqual(get_after("history_limit", "0"), ("5000\n", "(default)\n"))
        self.assertEqual(get_after("history_limit", "x"), ("5000\n", "(default)\n"))
        self.assertEqual(get_after("history_limit", "77"), ("77\n", "(universal variable)\n"))
        # A boolean in Bash's spelling applies, shown as the shell's own.
        self.assertEqual(get_after("git_prompt", "off"), ("false\n", "(universal variable)\n"))
        self.assertEqual(get_after("workspace_exec", "banana"), ("false\n", "(default)\n"))
        # Only `recent` and `context` rank; anything else reads as `context`.
        self.assertEqual(get_after("suggest", "newest"), ("context\n", "(default)\n"))
        self.assertEqual(get_after("autocomplete", "maybe"), ("auto\n", "(default)\n"))
        self.assertEqual(get_after("autocomplete", "tab"), ("tab\n", "(universal variable)\n"))
        # The live list is capped at 100 rows, and 0 or text is ignored.
        self.assertEqual(get_after("autocomplete_rows", "500"), ("100\n", "(universal variable)\n"))
        self.assertEqual(get_after("autocomplete_rows", "0"), ("4\n", "(default)\n"))
        # A prompt keeps its newline: the reader takes any string.
        self.assertEqual(get_after("prompt", "a\\nb"), ("a\nb\n", "(universal variable)\n"))
        # An unusable colour spec leaves the built-in colour.
        self.assertEqual(get_after("color_command", "#zzzzzz"), ("\n", "(default)\n"))
        self.assertEqual(get_after("color_command", "bold #ff0000"),
                         ("bold #ff0000\n", "(universal variable)\n"))

        store.write_text("-\thistory_limit\t0\n-\tcolor_command\t#zzzzzz\n")
        rows = {f[0]: f[1:3] for f in (l.split() for l in self.wsh().stdout.splitlines()[1:]) if f}
        self.assertEqual(rows["history_limit"], ["5000", "default"])
        self.assertEqual(rows["color_command"], ["(none)", "default"])

    def test_the_user_config_is_never_written(self):
        examples = (ROOT / "examples" / "config").read_text()
        configs = {
            # C1: a heredoc whose delimiter is quoted with a backslash.
            "c1": "cat <<\\EOF\n\\EOF\nlet highlight = true\nEOF\n",
            # C2: an old marker followed by a multi-line string.
            "c2": "# set by wsh config\nlet prompt = 'first\nlast'\n",
            # C3: Bash's base#number, not a comment.
            "c3": "let history_limit=10#100; echo preserved\n",
            "examples": examples,
        }
        for label, text in configs.items():
            with self.subTest(config=label):
                self.write_config(text)
                if self.settings.exists():
                    self.settings.unlink()
                before = self.config.read_bytes()
                for args in (("set", "highlight", "false"), ("set", "prompt", "x"),
                             ("set", "history_limit", "77"), ("unset", "highlight"),
                             ("unset", "prompt"), ("unset", "history_limit"), ("unset", "git_prompt")):
                    r = self.wsh(*args)
                    self.assertEqual(r.returncode, 0, (args, r.stderr))
                    self.assertEqual(self.config.read_bytes(), before, args)

    def test_get_reports_where_a_value_comes_from(self):
        self.write_config(
            "cat <<\\EOF\n\\EOF\nlet highlight = false\nEOF\n"
            "let history_limit=10#100; echo preserved\n"
            "let prompt = cwd\n"
            "if exists(\"/x\") {\n    env A = 1\n}\n"
            "let git_prompt = false  # off\n"
        )
        cases = {
            "highlight": ("true\n", "(default)\n"),
            "history_limit": ("", "(computed in config line 5)\n"),
            "prompt": ("", "(computed in config line 6)\n"),
            "git_prompt": ("false\n", "(config line 10)\n"),
        }
        for name, want in cases.items():
            r = self.wsh("get", name)
            self.assertEqual((r.stdout, r.stderr), want, name)
            self.assertEqual(r.returncode, 0)
        self.wsh("set", "git_prompt", "true")
        r = self.wsh("get", "git_prompt")
        self.assertEqual((r.stdout, r.stderr), ("true\n", "(set by wsh config)\n"))

    def test_examples_config_values_are_seen_after_a_brace_block(self):
        self.write_config((ROOT / "examples" / "config").read_text())
        r = self.wsh("get", "git_prompt")
        self.assertEqual(r.stdout, "true\n")
        self.assertRegex(r.stderr, r"^\(config line \d+\)\n$")

    def test_unset_notes_a_value_the_user_config_also_sets(self):
        self.write_config("alias x = y\nlet highlight = true\n")
        self.wsh("set", "highlight", "false")
        r = self.wsh("unset", "highlight")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn(f"highlight is also set in {self.config} line 2; edit that file to remove it", r.stdout)
        self.assertEqual(self.wsh("get", "highlight").stdout, "true\n")

    def test_settings_override_the_config_in_a_fresh_shell(self):
        self.write_config("let history_limit = 50\nlet suggest = 'context'\n")
        self.assertEqual(self.interactive("echo $history_limit").stdout.strip(), "50")
        self.wsh("set", "history_limit", "123")
        r = self.interactive("echo $history_limit")
        self.assertEqual(r.stdout.strip(), "123", r.stderr)
        e = dict(os.environ, HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "cfg"))
        r = subprocess.run([str(SHELL), "-i", "--no-config", "-c", "echo [$history_limit]"],
                           capture_output=True, text=True, env=e, timeout=20)
        self.assertEqual(r.stdout, "[]\n")

    def test_a_foreign_line_in_the_settings_file_refuses_the_write(self):
        self.settings.parent.mkdir(parents=True)
        text = "# generated by wsh config; edit with wsh config\nlet highlight = 'false'\necho hi\n"
        self.settings.write_text(text)
        r = self.wsh("set", "git_prompt", "false")
        self.assertEqual(r.returncode, 1)
        self.assertIn("line 3", r.stderr)
        self.assertEqual(self.settings.read_text(), text)
        r = self.interactive("echo [$highlight]")
        self.assertEqual(r.stdout, "[]\n")
        self.assertIn("settings.wsh line 3", r.stderr)

    def test_an_unknown_name_is_skipped_on_load_and_kept_on_write(self):
        self.settings.parent.mkdir(parents=True)
        head = "# generated by wsh config; edit with wsh config\n"
        self.settings.write_text(head + "let future_knob = 'on'\nlet history_limit = '77'\n")
        r = self.interactive("echo [$history_limit][$future_knob]")
        self.assertEqual(r.stdout.strip(), "[77][]", r.stderr)
        self.assertIn("future_knob", r.stderr)
        self.assertEqual(r.stderr.count("\n"), 1, r.stderr)
        r = self.wsh("set", "highlight", "false")
        self.assertEqual(r.returncode, 0, r.stderr)
        text = self.settings.read_text()
        self.assertIn("let future_knob = 'on'\n", text)
        self.assertIn("let highlight = 'false'\n", text)
        self.assertIn("let history_limit = '77'\n", text)
        r = self.wsh("unset", "highlight")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("let future_knob = 'on'\n", self.settings.read_text())

    def test_a_malformed_line_still_skips_the_whole_file_on_load(self):
        self.settings.parent.mkdir(parents=True)
        self.settings.write_text("let history_limit = '77'\nlet future_knob = on\n")
        r = self.interactive("echo [$history_limit]")
        self.assertEqual(r.stdout.strip(), "[]", r.stderr)
        self.assertIn("settings.wsh line 2", r.stderr)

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

    def test_path_and_edit(self):
        self.assertEqual(self.wsh("path").stdout, f"{self.config}\n")
        r = self.wsh("edit", EDITOR="echo editing", VISUAL="")
        self.assertEqual(r.stdout, f"editing {self.config}\n")
        self.assertTrue(self.config.parent.is_dir())

    def test_values_are_written_as_literal_text_that_never_runs(self):
        mark = self.home / "ran"
        for name, value in (
            ("color_command", f"$(touch {mark})"),
            ("color_error", f"`touch {mark}`"),
            ("prompt", f"it's $(touch {mark}) \\ \"q\" $USER"),
            ("color_path", f"a # b + c' + 'd'; touch {mark}"),
        ):
            r = self.wsh("set", name, value)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(self.wsh("get", name).stdout, value + "\n", name)
            self.assertEqual(self.wsh("get", name).stderr, "(set by wsh config)\n")
        e = dict(os.environ, HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "cfg"))
        r = subprocess.run(
            [str(SHELL), "-i", "-c", "echo \"$color_command|$color_error|$prompt|$color_path\""],
            capture_output=True, text=True, env=e, timeout=20,
        )
        self.assertFalse(mark.exists(), "a config value was executed")
        self.assertIn(f"$(touch {mark})|`touch {mark}`|it's $(touch {mark}) \\ \"q\" $USER|a # b + c' + 'd'; touch {mark}\n", r.stdout, r.stderr)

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

    def test_an_unreadable_user_config_still_leaves_the_settings_usable(self):
        self.config.mkdir(parents=True)  # a directory where the file should be
        self.assertEqual(self.wsh("set", "highlight", "false").returncode, 0)
        r = self.wsh("get", "highlight")
        self.assertEqual(r.stdout, "false\n")
        r = self.wsh("get", "git_prompt")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertIn("not a regular file", r.stderr)
        self.assertTrue(self.config.is_dir())

    # T1: E1 lock, E4 non-regular files, E6 path resolution, E11 size limits.

    def test_concurrent_sets_all_survive(self):
        import threading
        failures = []

        def run(name, tag):
            for i in range(30):
                r = self.wsh("set", name, f"{tag}{i}")
                if r.returncode != 0:
                    failures.append(r.stderr)

        names = [("color_command", "a"), ("color_error", "b"), ("color_param", "c")]
        threads = [threading.Thread(target=run, args=n) for n in names]
        for t in threads:
            t.start()
        for t in threads:
            t.join()
        self.assertEqual(failures, [])
        for name, tag in names:
            self.assertEqual(self.wsh("get", name).stdout, f"{tag}29\n", name)

    def test_set_fails_without_writing_when_the_lock_cannot_be_taken(self):
        import fcntl
        self.settings.parent.mkdir(parents=True)
        lock = self.settings.parent / "settings.wsh.lock"
        with open(lock, "w") as held:
            fcntl.flock(held, fcntl.LOCK_EX)
            r = self.wsh("set", "highlight", "false")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertFalse(self.settings.exists())

    def fifo(self, path):
        path.parent.mkdir(parents=True, exist_ok=True)
        os.mkfifo(path)

    def test_a_fifo_as_settings_does_not_stall_startup_or_config(self):
        self.fifo(self.settings)
        r = self.interactive("echo up")
        self.assertEqual(r.stdout, "up\n", r.stderr)
        self.assertIn("settings.wsh", r.stderr)
        for args in (("list",), ("get", "highlight"), ("set", "highlight", "false")):
            r = self.wsh(*args)
            self.assertEqual(r.returncode, 1, (args, r.stdout))
            self.assertIn("not a regular file", r.stderr)

    def test_a_fifo_as_the_user_config_does_not_stall_startup_or_config(self):
        self.fifo(self.config)
        r = self.interactive("echo up")
        self.assertEqual(r.stdout, "up\n", r.stderr)
        self.assertIn("not a regular file", r.stderr)
        self.assertEqual(self.wsh("list").returncode, 0)
        r = self.wsh("get", "highlight")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout, "true\n")

    def test_get_does_not_open_the_config_when_settings_has_the_name(self):
        self.assertEqual(self.wsh("set", "highlight", "false").returncode, 0)
        self.fifo(self.config)
        r = self.wsh("get", "highlight")
        self.assertEqual(r.stdout, "false\n")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("regular", r.stderr)

    def test_a_config_that_moves_xdg_config_home_does_not_redirect_settings(self):
        self.assertEqual(self.wsh("set", "color_command", "red").returncode, 0)
        other = self.home / "other"
        (other / "wsh").mkdir(parents=True)
        (other / "wsh" / "settings.wsh").write_text("let color_command = 'blue'\n")
        self.write_config(f"export XDG_CONFIG_HOME={other}\n")
        r = self.interactive('echo "$color_command"')
        self.assertEqual(r.stdout, "red\n", r.stderr)

    def test_an_exported_universal_xdg_config_home_does_not_redirect_settings(self):
        self.assertEqual(self.wsh("set", "color_command", "red").returncode, 0)
        other = self.home / "other"
        (other / "wsh").mkdir(parents=True)
        (other / "wsh" / "settings.wsh").write_text("let color_command = 'blue'\n")
        store = self.home / "cfg" / "wsh" / "universal"
        store.write_text(f"x\tXDG_CONFIG_HOME\t{other}\n")
        r = self.interactive('echo "$XDG_CONFIG_HOME|$color_command"')
        self.assertEqual(r.stdout, f"{other}|red\n", r.stderr)

    # E11: the size limit, on load and on write.

    def test_an_oversized_settings_file_is_skipped_on_load_with_a_warning(self):
        self.settings.parent.mkdir(parents=True)
        self.settings.write_text("let color_command = 'red'\n" + "#" * (16 << 20))
        r = self.interactive('echo "[$color_command]"')
        self.assertEqual(r.stdout, "[]\n", r.stderr)
        self.assertIn("too large", r.stderr)

    def test_set_refuses_a_settings_file_that_would_pass_the_limit(self):
        self.settings.parent.mkdir(parents=True)
        head = "let zz_other = '"
        text = head + "A" * ((16 << 20) - len(head) - 2 - 3) + "'\n"
        self.assertEqual(len(text), (16 << 20) - 3)
        self.settings.write_text(text)
        r = self.wsh("set", "git_prompt", "false")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertIn("too large", r.stderr)
        self.assertEqual(self.settings.read_text(), text)

    def test_help_lists_the_subcommand(self):
        r = subprocess.run([str(SHELL), "--help"], capture_output=True, text=True, timeout=20)
        self.assertIn("wsh config", r.stdout)
        self.assertEqual(self.wsh("--help").returncode, 0)

    def test_settings_file_names_must_be_identifiers(self):
        self.settings.parent.mkdir(parents=True, exist_ok=True)
        self.settings.write_text("let 123 = 'x'\n")
        r = self.interactive("echo ok")
        self.assertIn("not a line wsh config writes", r.stderr)
        self.assertEqual(r.stdout, "ok\n")

    def test_invalid_known_value_in_settings_file_is_skipped_with_a_warning(self):
        self.settings.parent.mkdir(parents=True, exist_ok=True)
        self.settings.write_text("let color_command = 'red'\nlet history_limit = '0'\n")
        r = self.interactive("echo \"$color_command|$history_limit\"")
        self.assertIn("invalid value for 'history_limit'", r.stderr)
        self.assertTrue(r.stdout.startswith("red|"), r.stdout)
        self.assertNotEqual(r.stdout, "red|0\n")

    def test_an_invalid_known_entry_survives_a_rewrite_unless_that_name_is_changed(self):
        self.settings.parent.mkdir(parents=True, exist_ok=True)
        self.settings.write_text("let history_limit = '0'\n")
        self.assertEqual(self.wsh("set", "highlight", "false").returncode, 0)
        self.assertIn("let history_limit = '0'\n", self.settings.read_text())
        self.assertIn("let highlight = 'false'\n", self.settings.read_text())
        self.assertEqual(self.wsh("unset", "highlight").returncode, 0)
        self.assertIn("let history_limit = '0'\n", self.settings.read_text())
        self.assertEqual(self.wsh("set", "history_limit", "50").returncode, 0)
        self.assertEqual(self.settings.read_text().count("history_limit"), 1)
        self.assertIn("let history_limit = '50'\n", self.settings.read_text())
        self.settings.write_text("let history_limit = '0'\nlet highlight = 'false'\n")
        r = self.wsh("unset", "history_limit")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("history_limit", self.settings.read_text())
        self.assertIn("let highlight = 'false'\n", self.settings.read_text())

    def test_a_symlinked_lock_file_makes_set_fail_without_writing(self):
        self.settings.parent.mkdir(parents=True, exist_ok=True)
        target = self.home / "elsewhere"
        target.write_text("keep")
        os.symlink(target, self.settings.parent / "settings.wsh.lock")
        r = self.wsh("set", "highlight", "false")
        self.assertEqual(r.returncode, 1, r.stdout)
        self.assertFalse(self.settings.exists())
        self.assertEqual(target.read_text(), "keep")

    def test_long_unknown_name_is_truncated_in_the_warning(self):
        self.settings.parent.mkdir(parents=True, exist_ok=True)
        self.settings.write_text("let " + "n" * 500 + " = 'x'\nlet color_command = 'red'\n")
        r = self.interactive("echo \"$color_command\"")
        self.assertIn("unknown setting", r.stderr)
        self.assertIn("...'", r.stderr)
        self.assertEqual(r.stdout, "red\n")

    def test_unknown_entries_sort_with_known_ones_on_rewrite(self):
        self.settings.parent.mkdir(parents=True, exist_ok=True)
        self.settings.write_text("let zzz = 'x'\nlet aaa = 'y'\n")
        self.assertEqual(self.wsh("set", "highlight", "false").returncode, 0)
        lines = [l for l in self.settings.read_text().splitlines() if l.startswith("let ")]
        self.assertEqual([l.split()[1] for l in lines], ["aaa", "highlight", "zzz"])


if __name__ == "__main__":
    unittest.main()

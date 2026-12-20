#!/usr/bin/env python3
"""End-to-end checks for `workspace`, the project block, in throwaway
directories: what it finds, how it finds it from a subdirectory, and that a
script's environment stays as Bash would leave it."""
import os
import pathlib
import subprocess
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parent.parent
SHELL = ROOT / "zig-out" / "bin" / "wsh"


def run_shell(args, cwd, env=None, timeout=30):
    run_env = dict(os.environ)
    for name in ("VIRTUAL_ENV", "WSH_NO_PROFILE"):
        run_env.pop(name, None)
    if env:
        run_env.update(env)
    return subprocess.run(
        [str(SHELL), *args],
        env=run_env,
        cwd=str(cwd),
        capture_output=True,
        text=True,
        timeout=timeout,
        check=False,
    )


class WorkspaceTests(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory(prefix="wsh-workspace-")
        self.root = pathlib.Path(self._tmp.name)

    def tearDown(self):
        self._tmp.cleanup()

    def write(self, relative, text="", mode=None):
        path = self.root / relative
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(text)
        if mode is not None:
            path.chmod(mode)
        return path

    def workspace(self, cwd=None):
        return run_shell(["--no-config", "-c", "workspace"], cwd or self.root)

    def test_lists_a_node_project_and_its_branch(self):
        self.write("package.json", '{"name":"shop","scripts":{"test":"vitest","dev":"vite"}}')
        self.write(".git/HEAD", "ref: refs/heads/feature-x\n")
        result = self.workspace()
        self.assertEqual(0, result.returncode, result.stderr)
        lines = result.stdout.splitlines()
        self.assertEqual(f"root: {self.root}", lines[0])
        self.assertIn("  git: feature-x", lines)
        self.assertIn("  node: shop", lines)
        # Scripts are listed, and in a stable order.
        self.assertIn("  scripts: dev test", lines)

    def test_a_subdirectory_reports_the_same_root(self):
        self.write("package.json", '{"name":"shop"}')
        (self.root / "src" / "deep").mkdir(parents=True)
        result = self.workspace(self.root / "src" / "deep")
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertEqual(f"root: {self.root}", result.stdout.splitlines()[0])

    def test_compose_services_make_targets_and_python(self):
        self.write("compose.yaml", "services:\n  web:\n    image: nginx\n  db:\n    image: postgres\nvolumes:\n  data:\n")
        self.write("Makefile", "all: build\nclean:\n")
        self.write("requirements.txt", "flask\n")
        self.write(".venv/bin/activate", "# a virtualenv\n")
        result = self.workspace()
        self.assertEqual(0, result.returncode, result.stderr)
        lines = result.stdout.splitlines()
        self.assertIn("  make: all clean", lines)
        self.assertIn("  compose: web db", lines)
        self.assertIn("  python: requirements.txt", lines)
        self.assertIn(f"  venv: {self.root}/.venv", lines)

    def test_a_cargo_workspace_names_its_members_and_bins(self):
        self.write(
            "Cargo.toml",
            '[workspace]\nmembers = ["crates/core", "crates/cli"]\n\n'
            '[package]\nname = "shop"\n\n[[bin]]\nname = "shop"\n',
        )
        result = self.workspace()
        self.assertEqual(0, result.returncode, result.stderr)
        lines = result.stdout.splitlines()
        self.assertIn("  cargo: shop", lines)
        self.assertIn("  members: crates/core crates/cli", lines)
        self.assertIn("  bins: shop", lines)

    def test_a_detached_head_shows_the_commit(self):
        self.write(".git/HEAD", "0123456789abcdef0123456789abcdef01234567\n")
        result = self.workspace()
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn("  git: 0123456", result.stdout.splitlines())

    def test_a_worktree_git_file_names_its_git_directory(self):
        # A worktree keeps `.git` as a file pointing at the real directory,
        # which is where HEAD lives.
        self.write(".git", f"gitdir: {self.root}/real/.git/worktrees/wt\n")
        self.write("real/.git/worktrees/wt/HEAD", "ref: refs/heads/wt-branch\n")
        result = self.workspace()
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn("  git: wt-branch", result.stdout.splitlines())

    def test_no_project_markers_is_an_error(self):
        (self.root / "plain").mkdir()
        result = self.workspace(self.root / "plain")
        self.assertEqual(1, result.returncode)
        self.assertIn("no project", result.stderr)
        self.assertEqual("", result.stdout)

    def test_arguments(self):
        self.write("package.json", '{"name":"shop"}')
        helped = run_shell(["--no-config", "-c", "workspace --help"], self.root)
        self.assertEqual(0, helped.returncode)
        self.assertIn("usage: workspace", helped.stdout)
        rejected = run_shell(["--no-config", "-c", "workspace nope"], self.root)
        self.assertEqual(2, rejected.returncode)
        self.assertIn("unexpected argument", rejected.stderr)

    def test_a_script_does_not_enter_a_virtualenv(self):
        # `python_venv` is an interactive convenience; a script resolves
        # commands as Bash does, so `cd` leaves PATH alone.
        self.write("proj/.venv/bin/activate", "# a virtualenv\n")
        self.write("proj/.venv/bin/venvpython", "#!/bin/sh\n", mode=0o755)
        script = 'let python_venv = true\ncd proj\necho "[$VIRTUAL_ENV]"\ncommand -v venvpython\n'
        result = run_shell(["--no-config", "-c", script], self.root)
        self.assertEqual("[]\n", result.stdout)
        # `command -v` finds nothing, so the script ends with its status.
        self.assertEqual(1, result.returncode)


if __name__ == "__main__":
    unittest.main()

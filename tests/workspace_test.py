#!/usr/bin/env python3
"""End-to-end checks for `workspace`, the project block, in throwaway
directories: what it finds, how it finds it from a subdirectory, and that a
script's environment stays as Bash would leave it."""
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest


ROOT = pathlib.Path(__file__).resolve().parent.parent
SHELL = ROOT / "zig-out" / "bin" / "wsh"


FAKE_ZIG_SOURCE = r"""
const std = @import("std");
const linux = std.os.linux;

fn append(path: [*:0]const u8, text: []const u8) void {
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, 0o644);
    if (linux.errno(rc) != .SUCCESS) return;
    const fd: i32 = @intCast(rc);
    _ = linux.write(fd, text.ptr, text.len);
    _ = linux.close(fd);
}

pub fn main(init: std.process.Init.Minimal) void {
    var it = std.process.Args.Iterator.init(init.args);
    _ = it.next();
    var line: [1024]u8 = undefined;
    var n: usize = 0;
    while (it.next()) |arg| {
        if (n + arg.len + 1 >= line.len) break;
        @memcpy(line[n..][0..arg.len], arg);
        n += arg.len;
        line[n] = ' ';
        n += 1;
    }
    if (n > 0) line[n - 1] = '\n' else {
        line[0] = '\n';
        n = 1;
    }
    append("@LOG@", line[0..n]);
    if (std.mem.startsWith(u8, line[0..n], "build")) {
        append("@MARKER@", "x");
        return;
    }
    const help = "Usage: zig [command] [options]\n\nCommands:\n\n  build            Build project from build.zig\n  fetch            Copy a package into global cache and print its hash\n  run              Create executable and run immediately\n\nGeneral Options:\n\n  -h, --help       Print command-specific usage\n";
    _ = linux.write(1, help.ptr, help.len);
}
"""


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

    def test_a_fifo_named_like_a_marker_does_not_stall(self):
        os.mkfifo(self.root / "package.json")
        self.write(".git/HEAD", "ref: refs/heads/main\n")
        result = run_shell(["--no-config", "-c", "workspace"], self.root, timeout=8)
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertNotIn("node:", result.stdout)
        result = run_shell(["--no-config", "-c", f"cd {self.root}; workspace"], "/", timeout=8)
        self.assertEqual(0, result.returncode, result.stderr)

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
        # `cargo -p` takes package names, so the members are listed by the
        # name in each member's own manifest, not by path.
        self.write("crates/core/Cargo.toml", '[package]\nname = "shop-core"\n')
        self.write("crates/cli/Cargo.toml", '[package]\nname = "shop-cli"\n')
        result = self.workspace()
        self.assertEqual(0, result.returncode, result.stderr)
        lines = result.stdout.splitlines()
        self.assertIn("  cargo: shop", lines)
        self.assertIn("  members: shop-core shop-cli", lines)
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

    def zig_marker_project(self):
        marker = self.root / "evaluated"
        self.write(
            "build.zig",
            'const std = @import("std");\n'
            "pub fn build(b: *std.Build) void {\n"
            f'    _ = std.os.linux.open("{marker}", .{{ .ACCMODE = .WRONLY, .CREAT = true }}, 0o644);\n'
            '    _ = b.step("sparkle", "Make it shine");\n'
            "}\n",
        )
        return marker

    def test_zig_steps_are_read_without_running_build_zig(self):
        marker = self.zig_marker_project()
        result = self.workspace()
        self.assertEqual(0, result.returncode, result.stderr)
        self.assertIn("sparkle", result.stdout)
        self.assertFalse(marker.exists(), "build.zig was evaluated")

    def tab_after_zig_build(self, config_text, wait=4, typed=b"zig build \t", fake_zig=None, fake_elf=None):
        """Types `zig build ` and Tab in an interactive shell started in the
        project and returns what the terminal showed."""
        import pty
        import select
        import time

        home = self._home = pathlib.Path(tempfile.mkdtemp(prefix="wsh-home-"))
        self.addCleanup(lambda: __import__("shutil").rmtree(home, ignore_errors=True))
        cfg = home / "cfg" / "wsh"
        cfg.mkdir(parents=True)
        (cfg / "config").write_text(config_text)
        real_cache = os.environ.get("ZIG_GLOBAL_CACHE_DIR") or os.path.expanduser("~/.cache/zig")
        env = dict(os.environ, HOME=str(home), XDG_CONFIG_HOME=str(home / "cfg"), TERM="xterm")
        # A throwaway HOME would otherwise give zig a cold cache.
        env["ZIG_GLOBAL_CACHE_DIR"] = real_cache
        env.pop("WSH_NO_PROFILE", None)
        if fake_zig is not None:
            # A `zig` that only logs how it was called: whether Tab asked it
            # to build must not depend on how fast the real one compiles.
            fakebin = home / "fakebin"
            fakebin.mkdir()
            script = fakebin / "zig"
            # `zig build -l` also answers with a step list, as the real one does.
            script.write_text(
                f'#!/bin/sh\necho "$@" >> "{fake_zig}"\n'
                'if [ "$1 $2" = "build -l" ]; then\n'
                "  printf '  install (default)  Copy build artifacts to prefix path\\n'\n"
                "  printf '  sparkle            Make it shine\\n'\n"
                "fi\n"
            )
            script.chmod(0o755)
            env["PATH"] = f"{fakebin}:{env['PATH']}"
        if fake_elf is not None:
            fakebin = home / "fakebin"
            fakebin.mkdir(exist_ok=True)
            shutil.copy(fake_elf, fakebin / "zig")
            env["PATH"] = f"{fakebin}:{env['PATH']}"
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(self.root)
            os.execve(str(SHELL), [str(SHELL)], env)
        out = b""

        def pump(seconds):
            nonlocal out
            end = time.time() + seconds
            while time.time() < end:
                ready, _, _ = select.select([fd], [], [], 0.1)
                if ready:
                    try:
                        chunk = os.read(fd, 65536)
                    except OSError:
                        return
                    if not chunk:
                        return
                    out += chunk

        try:
            pump(1.5)
            os.write(fd, typed)
            pump(wait)
            os.write(fd, b"\x03\x04")
            pump(0.5)
        finally:
            try:
                os.kill(pid, 9)
            except OSError:
                pass
            os.waitpid(pid, 0)
            os.close(fd)
        return out.decode("utf-8", "replace")

    def test_tab_after_zig_build_does_not_evaluate_build_zig(self):
        marker = self.zig_marker_project()
        shown = self.tab_after_zig_build("")
        self.assertIn("sparkle", shown)
        self.assertFalse(marker.exists(), "Tab evaluated build.zig")

    def test_tab_after_zig_build_dash_does_not_evaluate_build_zig(self):
        marker = self.zig_marker_project()
        calls = self.root / "zig-calls"
        self.tab_after_zig_build("", typed=b"zig build -\t", wait=3, fake_zig=calls)
        self.assertFalse(marker.exists(), "-<Tab> evaluated build.zig")
        logged = calls.read_text() if calls.exists() else ""
        self.assertNotIn("build", logged, "-<Tab> ran `zig build`")

    def test_tab_after_zig_build_double_dash_does_not_evaluate_build_zig(self):
        marker = self.zig_marker_project()
        calls = self.root / "zig-calls"
        self.tab_after_zig_build("", typed=b"zig build --\t", wait=3, fake_zig=calls)
        self.assertFalse(marker.exists(), "--<Tab> evaluated build.zig")
        logged = calls.read_text() if calls.exists() else ""
        self.assertNotIn("build", logged, "--<Tab> ran `zig build`")

    def realistic_zig(self):
        """A real executable named zig that prints `zig --help` with a
        Commands: section listing `build`, logs every call, and drops a
        marker if it is ever asked to `build`."""
        real = shutil.which("zig") or str(pathlib.Path("/root/.local/zig/zig-x86_64-linux-0.16.0/zig"))
        if not pathlib.Path(real).exists():
            self.skipTest("no zig to compile the fake with")
        log = self.root / "fake-zig-log"
        marker = self.root / "fake-zig-build-ran"
        src = self.root / "fake_zig.zig"
        src.write_text(FAKE_ZIG_SOURCE.replace("@LOG@", str(log)).replace("@MARKER@", str(marker)))
        out = self.root / "fake-zig-bin"
        built = subprocess.run(
            [real, "build-exe", str(src), "-OReleaseSmall", f"-femit-bin={out}"],
            cwd=str(self.root),
            capture_output=True,
            text=True,
            timeout=120,
            env=dict(os.environ, ZIG_LOCAL_CACHE_DIR=str(self.root / "zc")),
        )
        self.assertEqual(0, built.returncode, built.stderr)
        return out, log, marker

    def check_no_zig_build(self, typed):
        """Tab with workspace_exec off never runs `zig build ...`, even when
        discovery finds no steps and `zig --help` lists `build`."""
        project_marker = self.root / "evaluated"
        self.write(
            "build.zig",
            'const std = @import("std");\n'
            "pub fn build(b: *std.Build) void {\n"
            f'    _ = std.os.linux.open("{project_marker}", .{{ .ACCMODE = .WRONLY, .CREAT = true }}, 0o644);\n'
            "    _ = b;\n"
            "}\n",
        )
        elf, log, marker = self.realistic_zig()
        self.tab_after_zig_build("", typed=typed, wait=3, fake_elf=elf)
        logged = log.read_text() if log.exists() else ""
        self.assertFalse(marker.exists(), f"{typed!r} ran `zig build`: {logged}")
        self.assertFalse(project_marker.exists(), "build.zig was evaluated")
        for call in logged.splitlines():
            self.assertFalse(call.startswith("build"), f"{typed!r} ran `zig {call}`")

    def test_tab_after_zig_build_without_steps_never_runs_build(self):
        self.check_no_zig_build(b"zig build \t")

    def test_tab_after_zig_build_dash_never_runs_build_via_help_discovery(self):
        self.check_no_zig_build(b"zig build -\t")

    def test_tab_after_zig_build_double_dash_never_runs_build_via_help_discovery(self):
        self.check_no_zig_build(b"zig build --\t")

    def test_tab_after_zig_build_word_never_runs_build(self):
        self.check_no_zig_build(b"zig build x\t")

    def test_workspace_exec_lets_tab_run_zig_build(self):
        # A fake `zig` answers at once. The real one compiles build.zig cold:
        # about 5 s idle but 11 to 45 s on a loaded machine, past the helper's
        # 10 s deadline, so the test measured the machine and not the feature.
        calls = self.root / "zig-calls"
        self.zig_marker_project()
        shown = self.tab_after_zig_build("let workspace_exec = true\n", wait=6, fake_zig=calls)
        self.assertIn("sparkle", shown)
        self.assertIn("build -l", calls.read_text() if calls.exists() else "", "workspace_exec should run zig build -l")


if __name__ == "__main__":
    unittest.main()

#!/usr/bin/env python3
"""End-to-end checks for `workspace`, the project block, in throwaway
directories: what it finds, how it finds it from a subdirectory, and that a
script's environment stays as Bash would leave it."""
import os
import pathlib
import shutil
import subprocess
import tempfile
import time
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
            # pty.fork made the shell a session leader, so its group also holds a
            # `zig build -l` it started: kill that too, or it outlives the test.
            try:
                os.killpg(pid, 9)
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


    # --- `zig build -l` and `--help` in the background ---------------------

    def slow_zig_session(self, body, extra_env=None):
        """Starts an interactive shell with workspace_exec on in a Zig project
        whose build.zig names `sparkle` and `shine`, with a fake `zig` on PATH
        that logs `PID ARGS`, runs `body` (shell), and then lists one more
        step, `glowstep` (`--glowflag` for `--help`)."""
        self.write(
            "build.zig",
            'const std = @import("std");\n'
            "pub fn build(b: *std.Build) void {\n"
            '    _ = b.step("sparkle", "Make it shine");\n'
            '    _ = b.step("shine", "Polish");\n'
            "}\n",
        )
        home = pathlib.Path(tempfile.mkdtemp(prefix="wsh-home-"))
        self.addCleanup(lambda: shutil.rmtree(home, ignore_errors=True))
        cfg = home / "cfg" / "wsh"
        cfg.mkdir(parents=True)
        (cfg / "config").write_text("let workspace_exec = true\n")
        log = home / "zig-calls"
        fakebin = home / "fakebin"
        fakebin.mkdir()
        script = fakebin / "zig"
        # Only `zig build ...` is slow, as with the real one: `zig --help`,
        # which Tab reads to find the `build` subcommand, answers at once.
        script.write_text(
            f'#!/bin/sh\necho "$$ $*" >> "{log}"\n'
            'if [ "$1" = "--help" ]; then\n'
            "  printf 'Usage: zig [command] [options]\\n\\nCommands:\\n\\n  build   Build project from build.zig\\n'\n"
            "  exit 0\n"
            "fi\n"
            # A `build` call's process group is its supervisor's: tests wait
            # for it to empty.
            f'if [ "$1" = "build" ]; then\nawk \'{{print $5}}\' /proc/$$/stat >> "{log}.pgid"\n{body}\nfi\n'
            'if [ "$1 $2" = "build -l" ]; then\n'
            "  printf '  sparkle   Make it shine\\n  shine   Polish\\n  glowstep   Glow\\n'\n"
            "fi\n"
            'if [ "$1 $2" = "build --help" ]; then\n'
            "  printf 'Options:\\n  --glowflag    Glow brighter\\n'\n"
            "fi\n"
            # The last thing a `build` call does: tests wait for this line
            # instead of a delay.
            f'if [ "$1" = "build" ]; then echo "$$" >> "{log}.done"; fi\n'
        )
        script.chmod(0o755)
        env = dict(os.environ, HOME=str(home), XDG_CONFIG_HOME=str(home / "cfg"), TERM="xterm")
        env.pop("WSH_NO_PROFILE", None)
        env["PATH"] = f"{fakebin}:{env['PATH']}"
        env.update(extra_env or {})
        session = PtySession(env, self.root)
        self.addCleanup(session.close)
        session.read_for(1.5)
        return session, log

    def awaited_pids(self, log, args, timeout=10.0):
        """The pids that ran `args`, once at least one has been logged. The
        shell starts the fake zig some time after Tab, and on a busy machine
        a fixed read window can end before the first call is written."""
        end = time.time() + timeout
        while time.time() < end:
            pids = self.logged_pids(log, args)
            if pids:
                return pids
            time.sleep(0.05)
        return self.logged_pids(log, args)

    def awaited_finish(self, log, count=1, timeout=10.0):
        """Waits until `count` fake `zig build` calls have printed their steps
        and are about to exit (a line in `<log>.done`)."""
        done = pathlib.Path(f"{log}.done")
        end = time.time() + timeout
        while time.time() < end:
            if done.exists() and len(done.read_text().split()) >= count:
                return True
            time.sleep(0.05)
        return False

    def awaited_exit(self, session, log, args, timeout=10.0):
        """Waits until the background run of `args` is over: its process
        group, which its supervisor leads, has no live member left. The
        supervisor is a double-forked orphan, not the shell's child, so the
        shell's children say nothing about it. The marker in `<log>.done`
        comes before the supervisor writes its exit trailer, and a Tab asked
        too early collects nothing and does not retry."""
        self.awaited_pids(log, args, timeout)
        pgids = {int(word) for word in self.awaited_lines(pathlib.Path(f"{log}.pgid"), timeout)}
        end = time.time() + timeout
        while time.time() < end:
            if not any(group_alive(pgid) for pgid in pgids) and all(
                state in ("Z", "X") for _, state in session.children()
            ):
                return True
            time.sleep(0.05)
        return False

    def awaited_lines(self, path, timeout=10.0):
        """The whitespace-separated words of `path`, once it has any."""
        end = time.time() + timeout
        while time.time() < end:
            words = path.read_text().split() if path.exists() else []
            if words:
                return words
            time.sleep(0.05)
        return []

    def logged_pids(self, log, args):
        lines = log.read_text().splitlines() if log.exists() else []
        return [int(line.split()[0]) for line in lines if line.split(" ", 1)[1:] == [args]]

    def assert_tab_returned_before_listing(self, session, log, latency, what):
        """Tab never waits for the slow `zig build` listing. The fake sleeps
        2 s on it, so a Tab that returns inside 1.5 s, while the fake has not
        yet written its `.done` marker, did not wait for it. The bound is not
        tighter because Tab also makes one synchronous `zig --help` lookup
        (the general 1 s helper timeout), which a loaded machine can slow."""
        self.assertLess(latency, 1.5, f"Tab waited for {what}")
        self.assertFalse(
            pathlib.Path(f"{log}.done").exists(),
            f"{what} had already finished when Tab returned",
        )

    def test_a_slow_zig_build_list_never_holds_tab(self):
        session, log = self.slow_zig_session("sleep 2")
        # The probe `Q` echoes only once Tab is handled.
        latency = session.tab_latency(b"zig build \t")
        self.assert_tab_returned_before_listing(session, log, latency, "zig build -l")
        first = session.read_for(0.3)
        self.assertNotIn("glowstep", first)
        self.assertEqual(1, len(self.awaited_pids(log, "build -l")))
        # The listing finishes meanwhile; a later Tab shows its steps.
        session.write(b"\x03")
        self.assertTrue(self.awaited_finish(log), "the listing never finished")
        self.assertTrue(self.awaited_exit(session, log, "build -l"), "the listing's supervisor never exited")
        session.write(b"\n")
        session.read_for(0.5)
        session.write(b"zig build \t")
        self.assertIn("glowstep", session.read_for(10.0, until=b"glowstep"))
        # Run once, and nothing of it is left: no child, no zombie.
        self.assertEqual(1, len(self.awaited_pids(log, "build -l")))
        self.assertEqual([], session.children())

    def test_tab_after_zig_build_dash_never_holds_tab(self):
        session, log = self.slow_zig_session("sleep 2")
        latency = session.tab_latency(b"zig build --gl\t")
        self.assert_tab_returned_before_listing(session, log, latency, "zig build --help")
        self.assertEqual(1, len(self.awaited_pids(log, "build --help")))
        session.write(b"\x03")
        self.assertTrue(self.awaited_finish(log), "the listing never finished")
        self.assertTrue(self.awaited_exit(session, log, "build --help"), "the listing's supervisor never exited")
        session.write(b"zig build --gl\t")
        self.assertIn("glowflag", session.read_for(10.0, until=b"glowflag"))
        self.assertEqual(1, len(self.awaited_pids(log, "build --help")))
        self.assertEqual([], session.children())

    def test_a_zig_build_list_that_never_ends_is_killed_at_the_limit(self):
        session, log = self.slow_zig_session("exec sleep 30", {"WSH_STEPS_LIMIT_MS": "500"})
        session.write(b"zig build \t")
        session.read_for(1.0)
        (pid,) = self.awaited_pids(log, "build -l")
        # The next prompt collects it past its limit.
        session.write(b"\x03\n")
        session.read_for(0.5)
        self.assertTrue(wait_gone(pid, 3.0), "the listing outlived its limit")
        self.assertEqual([], session.children())

    def test_wait_and_jobs_never_see_the_listing_and_exit_kills_it(self):
        session, log = self.slow_zig_session("exec sleep 30")
        session.write(b"zig build \t")
        session.read_for(0.5)
        session.write(b"\x03")
        session.read_for(0.3)
        (pid,) = self.awaited_pids(log, "build -l")
        self.assertEqual([], session.children())
        started = time.time()
        session.write(b"wait; wait -n; echo waited-$?; jobs; echo jobs-$!-done\n")
        # The typed line echoes `jobs-$!-done`; only the output says `jobs--done`.
        shown = session.read_until("jobs--done", 3.0)
        self.assertLess(time.time() - started, 1.5, "wait blocked on the listing")
        self.assertIn("waited-127", shown)
        self.assertIn("jobs--done", shown)
        self.assertNotIn("sleep", shown)
        self.assertTrue(pid_alive(pid))
        session.write(b"exit\n")
        self.assertTrue(wait_gone(pid, 3.0), "the listing outlived the shell")

    def test_a_hung_listing_ends_at_once_after_the_shell_is_killed(self):
        session, log = self.slow_zig_session("exec sleep 30", {"WSH_STEPS_LIMIT_MS": "60000"})
        session.write(b"zig build \t")
        session.read_for(0.5)
        (pid,) = self.awaited_pids(log, "build -l")
        self.assertTrue(pid_alive(pid))
        # SIGKILL: no exit handler runs, but the supervisor sees the shell's
        # end of its pipe close and kills the group, long before the limit.
        session.close()
        self.assertTrue(wait_gone(pid, 3.0), "the listing outlived a killed shell")

    def test_a_listing_and_its_children_end_by_the_limit_after_the_shell_is_killed(self):
        children = self.root / "zig-children"
        session, log = self.slow_zig_session(
            f'sleep 300 &\necho $! >> "{children}"\nwait', {"WSH_STEPS_LIMIT_MS": "800"}
        )
        session.write(b"zig build \t")
        session.read_for(0.5)
        (pid,) = self.awaited_pids(log, "build -l")
        (child,) = [int(word) for word in self.awaited_lines(children)]
        self.assertTrue(pid_alive(pid))
        self.assertTrue(pid_alive(child))
        session.close()
        # Past the limit, neither the listing nor what it started is left.
        time.sleep(1.0)
        self.assertTrue(wait_gone(pid, 3.0), "the listing outlived a killed shell")
        self.assertTrue(wait_gone(child, 3.0), "the listing's child outlived a killed shell")

    def test_a_listing_that_exits_non_zero_is_not_cached(self):
        # It prints its steps, then fails: the steps may be partial.
        session, log = self.slow_zig_session(
            'if [ "$2" = "-l" ]; then\n'
            "  printf '  sparkle   Make it shine\\n  failstep   Half\\n'\n"
            "  exit 1\n"
            "fi",
            {"WSH_STEPS_LIMIT_MS": "5000"},
        )
        session.write(b"zig build \t")
        session.read_for(1.0)
        session.write(b"\x03\n")
        session.read_for(0.5)
        session.write(b"zig build \t")
        shown = session.read_for(1.5)
        self.assertNotIn("failstep", shown)
        # The text scan still answers: `sparkle` and `shine` share an `s`.
        self.assertIn("build s", shown)
        self.assertEqual(1, len(self.awaited_pids(log, "build -l")), "the failed listing was retried at once")
        self.assertEqual([], session.children())

    def test_exec_stops_the_listing_first(self):
        session, log = self.slow_zig_session("exec sleep 30")
        session.write(b"zig build \t")
        session.read_for(0.5)
        (pid,) = self.awaited_pids(log, "build -l")
        session.write(b"\x03")
        session.read_for(0.3)
        session.write(b"exec sleep 5\n")
        self.assertTrue(wait_gone(pid, 3.0), "exec left the listing running")


def pid_alive(pid):
    """Running, not a zombie: init reaps the listing, never the shell."""
    try:
        state = pathlib.Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0]
    except OSError:
        return False
    return state != "Z"


def group_alive(pgid):
    """Whether any live (not zombie) process is in process group `pgid`."""
    for entry in pathlib.Path("/proc").iterdir():
        if not entry.name.isdigit():
            continue
        try:
            fields = (entry / "stat").read_text().rsplit(")", 1)[1].split()
        except OSError:
            continue
        if fields[0] != "Z" and int(fields[2]) == pgid:
            return True
    return False


def wait_gone(pid, seconds):
    end = time.time() + seconds
    while time.time() < end:
        if not pid_alive(pid):
            return True
        time.sleep(0.05)
    return False


class PtySession:
    """An interactive wsh on a pseudo-terminal."""

    def __init__(self, env, cwd):
        import pty

        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(cwd)
            os.execve(str(SHELL), [str(SHELL)], env)
        self.closed = False

    def write(self, data):
        os.write(self.fd, data)

    def read_for(self, seconds, until=None):
        import select

        out = b""
        end = time.time() + seconds
        while time.time() < end:
            ready, _, _ = select.select([self.fd], [], [], 0.02)
            if not ready:
                continue
            try:
                chunk = os.read(self.fd, 65536)
            except OSError:
                break
            if not chunk:
                break
            out += chunk
            if until is not None and until in out:
                break
        return out.decode("utf-8", "replace")

    def read_until(self, text, seconds):
        return self.read_for(seconds, text.encode())

    def tab_latency(self, typed):
        """Types `typed` (ending in Tab) and a probe `Q` right after it, and
        returns the seconds until the probe echoes: the editor reads it only
        once Tab is handled."""
        self.read_for(0.2)
        started = time.time()
        self.write(typed + b"Q")
        self.read_until("Q", 5.0)
        return time.time() - started

    def children(self):
        """The shell's children, zombies included."""
        found = []
        for entry in pathlib.Path("/proc").iterdir():
            if not entry.name.isdigit():
                continue
            try:
                fields = (entry / "stat").read_text().rsplit(")", 1)[1].split()
            except OSError:
                continue
            if int(fields[1]) == self.pid:
                found.append((int(entry.name), fields[0]))
        return found

    def close(self):
        if self.closed:
            return
        self.closed = True
        try:
            os.kill(self.pid, 9)
        except OSError:
            pass
        os.waitpid(self.pid, 0)
        os.close(self.fd)


if __name__ == "__main__":
    unittest.main()

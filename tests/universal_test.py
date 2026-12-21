#!/usr/bin/env python3
"""Universal variables (`universal`) and the `path` builtin: persistence in
the store, loading by a fresh interactive shell, erase, export, PATH edits and
the cross-session refresh before each prompt."""
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SHELL = pathlib.Path(os.environ.get("WSH", ROOT / "zig-out/bin/wsh")).resolve()
sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
from compat_session_test import Session  # noqa: E402

BASE_PATH = "/usr/bin:/bin"


class UniversalCase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.home = pathlib.Path(self._tmp.name).resolve()
        (self.home / "config").mkdir()
        self.store = self.home / "config/wsh/universal"

    def tearDown(self):
        self._tmp.cleanup()

    def env(self, **extra):
        env = {k: v for k, v in os.environ.items() if not k.startswith(("XDG_", "WSH"))}
        env.update(HOME=str(self.home), XDG_CONFIG_HOME=str(self.home / "config"), PATH=BASE_PATH)
        env.update(extra)
        return env

    def wsh(self, script, interactive=False, **extra):
        """Runs `script` in a fresh shell. `-i` makes it read the store as an
        interactive shell does; plain `-c` leaves the store alone."""
        args = [str(SHELL)] + (["-i"] if interactive else ["--no-config"]) + ["-c", script]
        return subprocess.run(args, env=self.env(**extra), capture_output=True, text=True, timeout=20)

    def fresh(self, script, **extra):
        return self.wsh(script, interactive=True, **extra)


class UniversalVariables(UniversalCase):
    def test_set_is_seen_by_a_fresh_shell(self):
        r = self.wsh("universal GREETING=hello; echo in-shell=$GREETING")
        self.assertEqual((r.returncode, r.stdout), (0, "in-shell=hello\n"))
        self.assertEqual(self.fresh('echo "$GREETING"').stdout, "hello\n")

    def test_name_value_form_and_awkward_values(self):
        self.wsh("universal A 'two words'; universal B=\"it's\"; universal C=$'l1\\nl2\\\\'")
        r = self.fresh('echo "$A|$B"; printf "%s" "$C"')
        self.assertEqual(r.stdout, "two words|it's\nl1\nl2\\")

    def test_store_is_private_and_documented_format(self):
        self.wsh("universal -x EXPORTED=1; universal PLAIN=2")
        self.assertEqual(oct(self.store.stat().st_mode & 0o777), "0o600")
        lines = self.store.read_text().splitlines()
        self.assertTrue(lines[0].startswith("#"))
        self.assertEqual(lines[1:], ["x\tEXPORTED\t1", "-\tPLAIN\t2"])
        leftovers = [p.name for p in self.store.parent.iterdir() if p.name not in ("universal", "universal.lock")]
        self.assertEqual(leftovers, [])

    def test_export_reaches_children_and_plain_does_not(self):
        self.wsh("universal -x EXP=yes; universal PLAIN=no")
        r = self.fresh("env | grep -E '^(EXP|PLAIN)='; echo PLAIN=$PLAIN")
        self.assertEqual(r.stdout, "EXP=yes\nPLAIN=no\n")

    def test_set_keeps_export_state_unless_changed(self):
        self.wsh("universal -x V=1; universal V=2")
        self.assertIn("x\tV\t2", self.store.read_text())

    def test_erase_removes_from_shell_and_store(self):
        self.wsh("universal -x GONE=1; universal KEEP=2")
        r = self.wsh("universal -e GONE; echo [$GONE]; env | grep -c ^GONE=")
        self.assertEqual(r.stdout, "[]\n0\n")
        self.assertEqual(self.fresh('echo "[$GONE][$KEEP]"').stdout, "[][2]\n")
        self.assertNotIn("GONE", self.store.read_text())

    def test_list_prints_rerunnable_lines(self):
        self.wsh("universal -x B=\"it's\"; universal A='x y'")
        r = self.wsh("universal")
        self.assertEqual(r.stdout, "universal A='x y'\nuniversal -x B='it'\\''s'\n")
        replay = self.wsh(r.stdout + "universal")
        self.assertEqual(replay.stdout, r.stdout)

    def test_config_overrides_universal(self):
        self.wsh("universal WHO=store")
        (self.home / "config/wsh/config").write_text('let unused = 1\nWHO=config\n')
        self.assertEqual(self.fresh('echo $WHO').stdout, "config\n")

    def test_no_config_shell_does_not_load_the_store(self):
        self.wsh("universal SKIPPED=1")
        self.assertEqual(self.wsh('echo "[$SKIPPED]"').stdout, "[]\n")

    def test_set_in_a_non_interactive_shell_does_not_import_the_store(self):
        d = self.home / "extra"
        d.mkdir()
        self.wsh(f"path add {d}; universal OTHER=1")
        r = self.wsh('universal TEST=1; echo "[$OTHER] $TEST $PATH"')
        self.assertEqual(r.stdout, f"[] 1 {BASE_PATH}\n", r.stderr)
        r = self.wsh('universal -e TEST; echo "[$OTHER] $PATH"')
        self.assertEqual(r.stdout, f"[] {BASE_PATH}\n", r.stderr)

    def test_invalid_usage(self):
        self.assertEqual(self.wsh("universal 1bad=x").returncode, 1)
        self.assertEqual(self.wsh("universal -e").returncode, 2)
        self.assertEqual(self.wsh("universal a b c").returncode, 2)
        self.assertEqual(self.wsh("readonly R=1; universal R=2").returncode, 1)
        self.assertFalse(self.store.exists())

    def test_default_store_under_home(self):
        env = self.env()
        del env["XDG_CONFIG_HOME"]
        subprocess.run([str(SHELL), "--no-config", "-c", "universal D=1"], env=env, timeout=20)
        self.assertTrue((self.home / ".config/wsh/universal").exists())

    def test_bash_set_is_unchanged(self):
        r = self.wsh("set -U 2>&1; echo status=$?")
        bash = subprocess.run(["bash", "-c", "set -U 2>&1; echo status=$?"], capture_output=True, text=True)
        self.assertEqual(r.stdout.split("status=")[1], bash.stdout.split("status=")[1])
        self.assertFalse(self.store.exists())


class PathBuiltin(UniversalCase):
    def setUp(self):
        super().setUp()
        self.a = self.home / "a"
        self.b = self.home / "b"
        self.a.mkdir()
        self.b.mkdir()

    def path_of(self, script):
        return self.wsh(script + "; echo \"$PATH\"").stdout.strip().splitlines()[-1]

    def test_prepend_dedupe_and_order(self):
        got = self.path_of(f"path add --session {self.a} {self.b} /usr/bin")
        self.assertEqual(got, f"{self.a}:{self.b}:{BASE_PATH}")
        got = self.path_of(f"path add --session {self.a}; path add --session {self.a}")
        self.assertEqual(got, f"{self.a}:{BASE_PATH}")

    def test_append(self):
        self.assertEqual(self.path_of(f"path add --session -a {self.a} {self.b}"), f"{BASE_PATH}:{self.a}:{self.b}")
        self.assertEqual(self.path_of(f"path add --session --append {self.a}"), f"{BASE_PATH}:{self.a}")

    def test_session_does_not_persist(self):
        self.wsh(f"path add --session {self.a}")
        self.assertFalse(self.store.exists())

    def test_persists_as_wsh_user_paths_for_fresh_shells(self):
        self.wsh(f"path add {self.a} {self.b}")
        self.assertIn(f"-\twsh_user_paths\t{self.a}:{self.b}", self.store.read_text())
        self.assertEqual(self.fresh('echo "$PATH"').stdout.strip(), f"{self.a}:{self.b}:{BASE_PATH}")
        # A second add goes in front of what is stored.
        c = self.home / "c"
        c.mkdir()
        self.wsh(f"path add {c}")
        self.assertEqual(self.fresh('echo "$PATH"').stdout.strip(), f"{c}:{self.a}:{self.b}:{BASE_PATH}")

    def test_warns_about_a_missing_dir_but_adds_it(self):
        r = self.wsh(f"path add --session {self.home}/nope; echo \"$PATH\"")
        self.assertIn("warning", r.stderr)
        self.assertTrue(r.stdout.startswith(f"{self.home}/nope:"))
        self.assertEqual(r.returncode, 0)

    def test_relative_dirs_are_made_absolute(self):
        got = self.path_of(f"cd {self.home}; path add --session a")
        self.assertTrue(got.startswith(f"{self.a}:"))

    def test_remove_from_path_and_store(self):
        self.wsh(f"path add {self.a} {self.b}")
        r = self.fresh(f"path remove {self.a}; echo \"$PATH\"")
        self.assertEqual(r.stdout.strip(), f"{self.b}:{BASE_PATH}")
        self.assertIn(f"wsh_user_paths\t{self.b}\n", self.store.read_text())
        self.assertEqual(self.fresh('echo "$PATH"').stdout.strip(), f"{self.b}:{BASE_PATH}")
        self.wsh(f"path remove {self.b}")
        self.assertNotIn("wsh_user_paths", self.store.read_text())
        self.assertEqual(self.fresh('echo "$PATH"').stdout.strip(), BASE_PATH)

    def test_remove_unknown_dir_fails(self):
        r = self.wsh("path remove /not/there")
        self.assertEqual(r.returncode, 1)
        self.assertIn("not in PATH", r.stderr)

    def test_list_numbers_and_marks_problems(self):
        r = self.wsh(f"export PATH={self.a}:{self.home}/gone:{self.a}; path list")
        self.assertEqual(r.stdout.splitlines(), [
            f"  1  {self.a}",
            f"  2  {self.home}/gone  (missing)",
            f"  3  {self.a}  (duplicate)",
        ])

    def test_empty_path_components_survive_edits(self):
        # An empty component is the working directory, as in Bash.
        got = self.wsh(f"path add --session {self.a}; echo \"$PATH\"", PATH=":/usr/bin:").stdout.strip()
        self.assertEqual(got, f"{self.a}::/usr/bin:")
        got = self.wsh(f"path add --session {self.a}; path remove {self.a}; echo \"$PATH\"",
                       PATH=":/usr/bin:").stdout.strip()
        self.assertEqual(got, ":/usr/bin:")

    def test_remove_drops_every_stored_spelling(self):
        # `a` and its absolute form are two stored entries for one directory.
        self.store.parent.mkdir(parents=True)
        self.store.write_text(f"-\twsh_user_paths\t{self.a}:a\n")
        r = self.fresh(f"cd {self.home}; path remove a; echo \"$PATH\"")
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertNotIn("wsh_user_paths", self.store.read_text())
        self.assertEqual(r.stdout.strip(), BASE_PATH)

    def test_usage_errors(self):
        for script in ("path", "path add", "path remove", "path bogus", "path add --nope x"):
            self.assertEqual(self.wsh(script).returncode, 2, script)


class CrossSession(UniversalCase):
    def start(self):
        return Session(self.home, extra_env={"PATH": BASE_PATH})

    def test_a_value_set_in_one_terminal_appears_in_another(self):
        one, two = self.start(), self.start()
        try:
            self.assertIsNotNone(one.wait_prompt())
            self.assertIsNotNone(two.wait_prompt())
            self.assertEqual(two.run("universal SHARED=from-two"), (0, b""))
            # The refresh happens before a prompt is drawn.
            one.run("true")
            self.assertEqual(one.run("echo [$SHARED]"), (0, b"[from-two]\n"))
            self.assertEqual(two.run("universal -e SHARED"), (0, b""))
            one.run("true")
            self.assertEqual(one.run("echo [$SHARED]"), (0, b"[]\n"))
        finally:
            one.close()
            two.close()

    def test_path_add_keeps_a_change_made_elsewhere_since_the_last_prompt(self):
        b, c = self.home / "bin-b", self.home / "bin-c"
        b.mkdir()
        c.mkdir()
        one, two = self.start(), self.start()
        try:
            self.assertIsNotNone(one.wait_prompt())
            self.assertIsNotNone(two.wait_prompt())
            two.run(f"path add {b}")
            one.run(f"path add {c}")  # no prompt has been drawn in `one` since
            one.run("true")
            status, out = one.run("echo $PATH")
            self.assertEqual(out.decode().strip(), f"{c}:{b}:{BASE_PATH}")
            two.run(f"path remove {c}")
            one.run("true")
            two.run("true")
            self.assertEqual(two.run("echo $PATH")[1].decode().strip(), f"{b}:{BASE_PATH}")
        finally:
            one.close()
            two.close()

    def test_path_add_in_one_terminal_reaches_another(self):
        d = self.home / "bin-shared"
        d.mkdir()
        one, two = self.start(), self.start()
        try:
            self.assertIsNotNone(one.wait_prompt())
            self.assertIsNotNone(two.wait_prompt())
            two.run(f"path add {d}")
            one.run("true")
            status, out = one.run("echo $PATH")
            self.assertTrue(out.decode().startswith(f"{d}:"), out)
            two.run(f"path remove {d}")
            one.run("true")
            status, out = one.run("echo $PATH")
            self.assertNotIn(str(d), out.decode())
        finally:
            one.close()
            two.close()


class ConcurrentWrites(UniversalCase):
    def spawn(self, script):
        return subprocess.Popen([str(SHELL), "--no-config", "-c", script], env=self.env(),
                                stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def test_two_shells_setting_fifty_variables_each_lose_none(self):
        procs = [self.spawn(f"for i in $(seq 1 50); do universal {tag}_$i=v$i || exit 1; done") for tag in ("A", "B")]
        for p in procs:
            out, err = p.communicate(timeout=60)
            self.assertEqual(p.returncode, 0, err)
        text = self.store.read_text()
        for tag in ("A", "B"):
            for i in range(1, 51):
                self.assertIn(f"\t{tag}_{i}\t", text)

    def test_two_shells_adding_paths_lose_none(self):
        dirs = {tag: [self.home / f"{tag}{i}" for i in range(15)] for tag in ("a", "b")}
        procs = []
        for tag, ds in dirs.items():
            procs.append(self.spawn("; ".join(f"path add {d} 2>/dev/null || exit 1" for d in ds)))
        for p in procs:
            out, err = p.communicate(timeout=60)
            self.assertEqual(p.returncode, 0, err)
        text = self.store.read_text()
        for ds in dirs.values():
            for d in ds:
                self.assertIn(str(d), text)

    def test_a_held_lock_fails_the_write_without_hanging(self):
        import fcntl
        import time
        self.store.parent.mkdir(parents=True)
        with open(str(self.store) + ".lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            start = time.monotonic()
            r = self.wsh("universal X=1; echo rc=$?")
            elapsed = time.monotonic() - start
        # The shell gives up after 8 s; the bound only has to tell that from
        # a hang, so it leaves room for a machine too busy to start it on time.
        self.assertLess(elapsed, 60)
        self.assertEqual(r.stdout, "rc=1\n", r.stderr)
        self.assertIn("locked", r.stderr)
        self.assertFalse(self.store.exists())

    def test_path_add_diagnostics_do_not_hold_the_store_lock(self):
        import time
        # Enough warnings to fill the stderr pipe, which nobody reads.
        long = "x" * 200
        dirs = " ".join(f"{self.home}/missing-{long}-{i}" for i in range(300))
        slow = subprocess.Popen([str(SHELL), "--no-config", "-c", f"path add {dirs}"],
                                env=self.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        try:
            time.sleep(2)
            self.assertIsNone(slow.poll(), "the diagnostics should still be blocked on the full pipe")
            start = time.monotonic()
            (self.home / "ok").mkdir()
            r = self.wsh(f"path add {self.home}/ok; echo rc=$?")
            self.assertEqual(r.stdout, "rc=0\n", r.stderr)
            self.assertLess(time.monotonic() - start, 6)
        finally:
            slow.kill()
            slow.communicate()

    def test_an_interrupted_erase_leaves_the_remaining_names_alone(self):
        import fcntl
        import signal
        import time
        self.wsh("universal A=1; universal B=2")
        with open(str(self.store) + ".lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            p = subprocess.Popen([str(SHELL), "--no-config", "-c", "trap : INT; universal -e A B; echo rc=$?"],
                                 env=self.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            time.sleep(1)
            p.send_signal(signal.SIGINT)
            # Free the lock right after: a loop that went on to B would take it.
            time.sleep(0.3)
            fcntl.flock(lock, fcntl.LOCK_UN)
        out, err = p.communicate(timeout=30)
        self.assertEqual(out, "rc=130\n", err)
        text = self.store.read_text()
        self.assertIn("\tA\t", text)
        self.assertIn("\tB\t", text)

    def test_a_lock_held_for_a_few_seconds_is_waited_out(self):
        # Another shell's burst of fsynced writes can hold the lock for
        # seconds on a loaded machine, so a short wait must not give up.
        import fcntl
        import time
        self.store.parent.mkdir(parents=True)
        with open(str(self.store) + ".lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            p = subprocess.Popen([str(SHELL), "--no-config", "-c", "universal X=1; echo rc=$?"],
                                 env=self.env(), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
            time.sleep(3)
            fcntl.flock(lock, fcntl.LOCK_UN)
        out, err = p.communicate(timeout=20)
        self.assertEqual(out, "rc=0\n", err)
        self.assertIn("\tX\t", self.store.read_text())

    def test_concurrent_burst_writers_all_get_their_variables_in(self):
        # Six shells each set 50 variables at once. A shell that releases and
        # re-takes the lock in a burst must not starve the others: the
        # waiters sleep in the kernel and are woken on unlock.
        import time
        shells, per = 6, 50
        start = time.monotonic()
        procs = []
        for n in range(shells):
            script = f'for i in $(seq 1 {per}); do universal S{n}_$i=v$i || echo FAIL $i; done'
            procs.append(subprocess.Popen([str(SHELL), "--no-config", "-c", script], env=self.env(),
                                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True))
        results = [p.communicate(timeout=120) + (p.returncode,) for p in procs]
        elapsed = time.monotonic() - start
        for out, err, rc in results:
            self.assertEqual((out, err, rc), ("", "", 0))
        lines = [l.split("\t")[1] for l in self.store.read_text().splitlines() if l.count("\t") >= 2]
        names = {l for l in lines if l.startswith("S")}
        want = {f"S{n}_{i}" for n in range(shells) for i in range(1, per + 1)}
        self.assertEqual(want - names, set())
        self.assertLess(elapsed, 60)

    def test_a_failed_path_add_leaves_path_alone_and_a_retry_adds_it(self):
        import fcntl
        self.store.parent.mkdir(parents=True)
        d = self.home / "retrydir"
        d.mkdir()
        script = (f'path add {d}; echo "rc=$?"; echo "P1=$PATH"; read _; '
                  f'path add {d}; echo "rc=$?"; echo "P2=$PATH"')
        with open(str(self.store) + ".lock", "w") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            p = subprocess.Popen([str(SHELL), "--no-config", "-c", script], env=self.env(),
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                                 stderr=subprocess.PIPE, text=True)
            lines = [p.stdout.readline() for _ in range(2)]
            self.assertEqual(lines, ["rc=1\n", f"P1={BASE_PATH}\n"])
        out, err = p.communicate("go\n", timeout=20)
        self.assertEqual(out, f"rc=0\nP2={d}:{BASE_PATH}\n", err)
        self.assertIn(str(d), self.store.read_text())


class LockWaitSignals(UniversalCase):
    """The wait for another shell's store lock leaves the user's signals
    alone: a timer inherited across exec, a SIGALRM sent meanwhile and Ctrl-C
    all behave as they would with the lock free."""

    def hold_lock(self):
        import fcntl
        self.store.parent.mkdir(parents=True, exist_ok=True)
        lock = open(str(self.store) + ".lock", "w")
        fcntl.flock(lock, fcntl.LOCK_EX)
        return lock

    def run_with_timer(self, script, timer_s, release_after):
        """Runs `script` in a shell that inherits a pending ITIMER_REAL from
        the process that exec'd it, with the lock held for `release_after`
        seconds (None: for the whole run)."""
        import fcntl
        import signal
        import time
        lock = self.hold_lock()
        try:
            p = subprocess.Popen([str(SHELL), "--no-config", "-c", script], env=self.env(),
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                 preexec_fn=lambda: signal.setitimer(signal.ITIMER_REAL, timer_s))
            if release_after is not None:
                time.sleep(release_after)
                fcntl.flock(lock, fcntl.LOCK_UN)
            out, err = p.communicate(timeout=20)
        finally:
            lock.close()
        return p.returncode, out, err

    def test_an_inherited_timer_reaches_the_users_trap_every_time(self):
        misses = []
        for n in range(20):
            rc, out, err = self.run_with_timer('trap "echo ALRM" ALRM; universal X=5; echo rc=$?', 0.4, 0.8)
            if (rc, out) != (0, "ALRM\nrc=0\n"):
                misses.append((n, rc, out, err))
        self.assertEqual(misses, [])

    def test_an_inherited_timer_still_kills_a_shell_without_a_trap(self):
        import signal
        for _ in range(5):
            rc, out, _ = self.run_with_timer("universal X=5; echo rc=$?", 0.4, None)
            self.assertEqual((rc, out), (-signal.SIGALRM, ""))

    def test_a_sigalrm_sent_during_the_wait_runs_the_trap(self):
        rc, out, err = self.run_with_timer(
            'trap "echo GOT_ALRM" ALRM; (sleep 0.3; kill -ALRM $$) & universal X=7; echo rc=$?; wait', 0, 1.0)
        self.assertEqual((rc, out), (0, "GOT_ALRM\nrc=0\n"), err)
        self.assertIn("\tX\t", self.store.read_text())

    def test_ctrl_c_ends_the_wait_at_once(self):
        import time
        session = Session(self.home, extra_env={"PATH": BASE_PATH})
        lock = self.hold_lock()
        try:
            self.assertIsNotNone(session.wait_prompt())
            start = len(session.buf)
            session.send("universal X=9; echo after=$?\r")
            running = session.read_until(b"\x1b]133;C", start)
            self.assertIsNotNone(running)
            time.sleep(0.5)
            sent = time.monotonic()
            session.send("\x03")
            self.assertIsNotNone(session.wait_prompt(running, timeout=12))
            self.assertLess(time.monotonic() - sent, 2)
            # Ctrl-C stops the whole command line, as it does for any
            # interrupted builtin: the `echo` never runs, and no error.
            output = session.buf[running:]
            self.assertNotIn(b"after=", output)
            self.assertNotIn(b"locked", output)
            self.assertNotIn("\tX\t", self.store.read_text() if self.store.exists() else "")
            lock.close()
            self.assertEqual(session.run("universal X=10; echo $X"), (0, b"10\n"))
        finally:
            lock.close()
            session.close()


class StoreRobustness(UniversalCase):
    """Round-4 review: session-only path changes never touch storage, lock
    failures name their cause, and a store is never written past its limit."""

    def test_path_add_session_touches_no_storage(self):
        missing = self.home / "nowhere" / "cfg"
        r = self.wsh(f'path add --session {self.home}; echo "$PATH"', XDG_CONFIG_HOME=str(missing))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), f"{self.home}:{BASE_PATH}")
        self.assertFalse((self.home / "nowhere").exists())

    def test_path_add_session_works_when_the_config_dir_cannot_be_made(self):
        blocker = self.home / "blocker"
        blocker.write_text("a file, not a directory")
        r = self.wsh(f'path add --session {self.home}; echo "$PATH"', XDG_CONFIG_HOME=str(blocker))
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(r.stdout.strip(), f"{self.home}:{BASE_PATH}")
        self.assertEqual(blocker.read_text(), "a file, not a directory")

    def test_a_lock_that_cannot_be_created_names_its_cause(self):
        blocker = self.home / "blocker"
        blocker.write_text("x")
        r = self.wsh("universal X=1", XDG_CONFIG_HOME=str(blocker))
        self.assertEqual(r.returncode, 1)
        self.assertNotIn("another shell", r.stderr)
        self.assertIn("lock file", r.stderr)
        self.assertIn("NOTDIR", r.stderr)

    def test_a_lock_path_that_is_a_directory_fails_at_once(self):
        import time
        self.store.parent.mkdir(parents=True)
        (self.home / "config/wsh/universal.lock").mkdir()
        start = time.monotonic()
        r = self.wsh("universal X=1; echo rc=$?")
        self.assertLess(time.monotonic() - start, 1.0)
        self.assertEqual(r.stdout, "rc=1\n")
        self.assertNotIn("another shell", r.stderr)
        self.assertIn("ISDIR", r.stderr)
        r = self.wsh(f"path add {self.home}; echo rc=$?")
        self.assertNotIn("another shell", r.stderr)
        self.assertIn("ISDIR", r.stderr)

    def test_a_write_past_the_read_limit_is_refused(self):
        self.store.parent.mkdir(parents=True)
        head = "# wsh universal variables: FLAG<TAB>NAME<TAB>VALUE. Edit with `universal`.\n"
        target = (8 << 20) - 3
        lines = []
        size = len(head)
        n = 0
        while size < target:
            fixed = len(f"-\tV{n:06d}\t") + 1
            vlen = min(1000, target - size - fixed)
            line = f"-\tV{n:06d}\t" + "x" * vlen + "\n"
            lines.append(line)
            size += len(line)
            n += 1
        text = head + "".join(lines)
        self.assertEqual(len(text.encode()), target)
        self.store.write_text(text)
        r = self.wsh("universal A=1; echo rc=$?")
        self.assertEqual(r.stdout, "rc=1\n", r.stderr)
        self.assertIn("too large", r.stderr)
        self.assertEqual(self.store.read_text(), text)


class UniversalUnreadableStore(UniversalCase):
    def test_a_fifo_store_does_not_stall_startup(self):
        self.store.parent.mkdir(parents=True)
        os.mkfifo(self.store)
        r = self.fresh("echo ok")
        self.assertEqual(r.stdout, "ok\n", r.stderr)

    def test_an_inherited_variable_the_store_marks_plain_is_not_exported(self):
        self.store.parent.mkdir(parents=True)
        self.store.write_text("-\tPLAIN\tnew\n")
        r = self.fresh("/usr/bin/printenv PLAIN; echo rc=$?; echo [$PLAIN]", PLAIN="old")
        self.assertEqual(r.stdout, "rc=1\n[new]\n", r.stderr)

    def test_moving_xdg_config_home_keeps_the_stored_variables(self):
        r = self.fresh(f"universal KEPT=1; universal -x XDG_CONFIG_HOME={self.home}/elsewhere; echo [$XDG_CONFIG_HOME][$KEPT]")
        self.assertEqual(r.stdout, f"[{self.home}/elsewhere][1]\n", r.stderr)

    def test_a_store_that_cannot_be_read_is_not_replaced(self):
        self.store.parent.mkdir(parents=True)
        self.store.mkdir()  # a directory where the file should be
        r = self.wsh("universal A=1")
        self.assertNotEqual(r.returncode, 0)
        self.assertTrue(self.store.is_dir())
        r = self.wsh("universal -e A")
        self.assertNotEqual(r.returncode, 0)
        self.assertTrue(self.store.is_dir())

    def test_an_oversized_store_is_not_truncated(self):
        self.store.parent.mkdir(parents=True)
        pad = "KEEP\tx\n" * 1300000  # about 8.7 MiB, over the read limit
        self.store.write_text(pad)
        before = self.store.stat().st_size
        r = self.wsh("universal A=1")
        self.assertNotEqual(r.returncode, 0)
        self.assertEqual(self.store.stat().st_size, before)


if __name__ == "__main__":
    if not SHELL.exists():
        print(f"error: {SHELL} does not exist - run `zig build -Doptimize=ReleaseFast` first")
        sys.exit(2)
    unittest.main(verbosity=2)

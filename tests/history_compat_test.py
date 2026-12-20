#!/usr/bin/env python3
"""A history file written by this wsh stays readable and appendable by the
older v3 wsh, which skips the branch side lines (`=@TAG<TAB>BRANCH`).

Needs an older binary: set WSH_OLD to its path (build commit e0efe75 or any
wsh that writes format v3). The test is skipped when it is unset."""
import os
import pathlib
import sys
import tempfile
import unittest

sys.path.insert(0, str(pathlib.Path(__file__).resolve().parent))
import compat_session_test as base  # noqa: E402

NEW = base.SHELL
OLD = os.environ.get("WSH_OLD")


@unittest.skipUnless(OLD, "WSH_OLD (path to an older wsh binary) is not set")
class HistoryCompatTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="wsh-histcompat-")
        self.home = pathlib.Path(self.temp.name)
        self.history_file = self.home / "data" / "wsh" / "history"
        repo = self.home / "repo"
        (repo / ".git").mkdir(parents=True)
        (repo / ".git" / "HEAD").write_text("ref: refs/heads/feat-a\n")
        self.repo = repo

    def tearDown(self):
        self.temp.cleanup()

    def session(self, binary, *commands):
        base.SHELL = pathlib.Path(binary).resolve()
        try:
            s = base.Session(self.home, cwd=self.repo)
            try:
                self.assertIsNotNone(s.wait_prompt(), s.buf[-300:])
                for command in commands:
                    s.run(command)
                s.send("exit\r")
                self.assertEqual(s.wait_exit(), 0)
            finally:
                s.close()
        finally:
            base.SHELL = NEW

    def test_older_wsh_appends_without_mangling_and_branches_survive(self):
        self.session(NEW, "echo new-one", "echo new-two")
        before = self.history_file.read_text()
        self.assertTrue(before.startswith("#wsh-history v3\n"), before)
        n_before = before.count("\n=@")
        self.assertGreaterEqual(n_before, 2, before)
        self.assertIn("\tfeat-a\n", before)

        self.session(OLD, "echo old-one")
        after = self.history_file.read_text()
        self.assertTrue(after.startswith("#wsh-history v3\n"), after)
        # Everything the new wsh wrote is still there, line for line.
        for line in before.splitlines():
            self.assertIn(line, after.splitlines(), after)
        # The older wsh's entry is a real entry, and nothing became a command.
        entries = [l for l in after.splitlines() if l.startswith("+")]
        self.assertTrue(any(l.endswith("\techo old-one") for l in entries), after)
        for line in after.splitlines():
            self.assertTrue(line[:1] in "+=#", f"mangled line {line!r} in {after!r}")

        self.session(NEW, "echo new-three")
        final = self.history_file.read_text()
        self.assertEqual(final.count("echo new-one"), 1, final)
        self.assertEqual(final.count("echo old-one"), 1, final)
        # Two more entries (echo, exit) from the new wsh; the older wsh wrote
        # none, so its entries have no branch line.
        self.assertEqual(final.count("\n=@"), n_before + 2, final)


if __name__ == "__main__":
    if not NEW.exists():
        print(f"error: {NEW} does not exist - run `zig build -Doptimize=ReleaseFast` first")
        sys.exit(2)
    unittest.main(verbosity=2)

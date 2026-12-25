#!/usr/bin/env python3
"""install.sh against a stand-in for curl, so the test needs no network."""
import hashlib
import io
import os
import shutil
import subprocess
import tarfile
import tempfile
import unittest

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "install.sh")
MACHINES = {
    "Linux x86_64": "linux-x86_64",
    "Darwin arm64": "macos-arm64",
    "Darwin x86_64": "macos-x86_64",
}
# Called as `curl -fsSLo FILE [-w FORMAT] URL`.
CURL = """#!/bin/sh
for url; do :; done
case $url in
  */releases/latest) printf '%s' "$LATEST" ;;
  *) cp "$SERVED/${url##*/}" "$2" 2>/dev/null ;;
esac
"""


class InstallTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="wsh-install-")
        self.addCleanup(shutil.rmtree, self.tmp)
        self.home = self.folder("a home")
        self.served = self.folder("served")
        self.scratch = self.folder("scratch")
        self.bin = self.folder("bin")
        self.program("curl", CURL)

    def folder(self, name):
        path = os.path.join(self.tmp, name)
        os.mkdir(path)
        return path

    def program(self, name, text):
        path = os.path.join(self.bin, name)
        with open(path, "w", encoding="utf-8") as file:
            file.write(text)
        os.chmod(path, 0o755)

    def serve(self, machine, checksum=None, wsh=b"#!/bin/sh\necho wolysh 1.2.3\n"):
        name = f"wolysh-v1.2.3-{machine}"
        archive = os.path.join(self.served, f"{name}.tar.gz")
        with tarfile.open(archive, "w:gz") as tar:
            entry = tarfile.TarInfo(f"{name}/wsh")
            entry.size, entry.mode = len(wsh), 0o755
            tar.addfile(entry, io.BytesIO(wsh))
        with open(archive, "rb") as file:
            checksum = checksum or hashlib.sha256(file.read()).hexdigest()
        with open(f"{archive}.sha256", "w", encoding="utf-8") as file:
            file.write(f"{checksum}  {name}.tar.gz\n")

    def install(self, machine="Linux x86_64", latest="https://example.com/releases/tag/v1.2.3", **env):
        self.program("uname", f"#!/bin/sh\necho {machine}\n")
        with open(SCRIPT, encoding="utf-8") as script:
            done = subprocess.run(
                ["sh"],
                stdin=script,
                capture_output=True,
                text=True,
                timeout=30,
                cwd=self.home,
                env={
                    "PATH": f"{self.bin}:{os.environ['PATH']}",
                    "HOME": self.home,
                    "TMPDIR": self.scratch,
                    "SERVED": self.served,
                    "LATEST": latest,
                    **env,
                },
            )
        self.assertEqual(os.listdir(self.scratch), [], "the download is cleaned up")
        return done

    def installed(self):
        return os.path.join(self.home, ".local/bin/wsh")

    def test_each_machine_gets_its_build(self):
        for machine, build in MACHINES.items():
            with self.subTest(machine):
                self.serve(build)
                done = self.install(machine)
                self.assertEqual((done.returncode, done.stderr), (0, ""))
                self.assertIn(f"for {build}\n", done.stdout)
                self.assertIn("Installed wolysh 1.2.3 in ", done.stdout)
                self.assertTrue(os.access(self.installed(), os.X_OK))
                os.remove(self.installed())

    def test_the_folder_can_be_chosen(self):
        self.serve("linux-x86_64")
        done = self.install(WSH_INSTALL_DIR=self.bin)
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue(done.stdout.endswith("Start it with: wsh\n"), done.stdout)
        self.assertFalse(os.path.exists(self.installed()))

    def test_a_relative_folder_is_kept(self):
        self.serve("linux-x86_64")
        done = self.install(WSH_INSTALL_DIR="tools/bin")
        self.assertEqual(done.returncode, 0, done.stderr)
        self.assertTrue(os.access(os.path.join(self.home, "tools/bin/wsh"), os.X_OK))

    def test_a_binary_that_does_not_run_is_reported(self):
        self.serve("linux-x86_64", wsh=b"#!/bin/sh\nexit 1\n")
        done = self.install()
        self.assertEqual(done.returncode, 1)
        self.assertIn("doesn't run", done.stderr)
        self.assertNotIn("Installed", done.stdout)

    def test_nothing_is_installed_when_something_is_wrong(self):
        self.serve("linux-x86_64", checksum="0" * 64)
        for message, options in (
            ("checksum doesn't match", {}),
            ("no build for Linux riscv64", {"machine": "Linux riscv64"}),
            ("can't download wolysh-v1.2.3-macos-arm64.tar.gz", {"machine": "Darwin arm64"}),
            ("can't tell which release", {"latest": "https://example.com/releases"}),
        ):
            with self.subTest(message):
                done = self.install(**options)
                self.assertEqual(done.returncode, 1)
                self.assertIn(message, done.stderr)
                self.assertFalse(os.path.exists(self.installed()))


if __name__ == "__main__":
    unittest.main()

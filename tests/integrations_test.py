"""End-to-end tests for `wsh update` and the native Node project support.

`wsh update` is pointed at a fake release whose listing and assets are
local files (curl reads file:// URLs), and replaces a copy of the binary.
The Node tests use a fake project and a fake nvm directory. Only the Python
standard library is used.
"""

import hashlib
import io
import json
import os
import platform
import shutil
import subprocess
import sys
import tarfile
import tempfile
import unittest

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from editor_menu_test import Wsh  # noqa: E402  (a pty with a screen)

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
WSH = os.path.join(ROOT, "zig-out", "bin", "wsh")
PLATFORM = f"macos-{platform.machine()}" if sys.platform == "darwin" else "linux-x86_64"
HAS_CURL = shutil.which("curl") is not None


def version():
    return subprocess.run([WSH, "--version"], capture_output=True, text=True).stdout.split()[1]


def write_exec(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    os.chmod(path, 0o755)


@unittest.skipUnless(HAS_CURL, "curl is needed to fetch file:// URLs")
class UpdateTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="wsh-update-")
        self.dir = self.tmp.name
        self.bin = os.path.join(self.dir, "bin", "wsh")
        os.makedirs(os.path.dirname(self.bin))
        shutil.copy2(WSH, self.bin)

    def tearDown(self):
        self.tmp.cleanup()

    def release(self, tag, binary_text=None, bad_sum=False):
        """Writes a fake release for `tag` and returns its listing URL."""
        name = f"wolysh-{tag}-{PLATFORM}"
        data = (binary_text or f"#!/bin/sh\necho 'wolysh {tag[1:]}'\n").encode()
        archive = io.BytesIO()
        with tarfile.open(fileobj=archive, mode="w:gz") as tar:
            info = tarfile.TarInfo(f"{name}/wsh")
            info.size = len(data)
            info.mode = 0o755
            tar.addfile(info, io.BytesIO(data))
        archive_path = os.path.join(self.dir, f"{name}.tar.gz")
        with open(archive_path, "wb") as f:
            f.write(archive.getvalue())
        digest = hashlib.sha256(b"other" if bad_sum else archive.getvalue()).hexdigest()
        with open(archive_path + ".sha256", "w") as f:
            f.write(f"{digest}  {name}.tar.gz\n")
        listing = {
            "tag_name": tag,
            "assets": [
                {"name": f"{name}.tar.gz", "browser_download_url": "file://" + archive_path},
                {"name": f"{name}.tar.gz.sha256", "browser_download_url": "file://" + archive_path + ".sha256"},
            ],
        }
        listing_path = os.path.join(self.dir, "latest.json")
        with open(listing_path, "w") as f:
            json.dump(listing, f)
        return "file://" + listing_path

    def update(self, url, *args):
        env = dict(os.environ, WSH_UPDATE_URL=url)
        return subprocess.run([self.bin, "update", *args], capture_output=True, text=True, env=env, timeout=60)

    def test_check_reports_without_changing_anything(self):
        result = self.update(self.release("v99.0.0"), "--check")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("latest:    99.0.0", result.stdout)
        self.assertIn("an update is available", result.stdout)
        self.assertEqual(subprocess.run([self.bin, "--version"], capture_output=True, text=True).stdout.strip(),
                         f"wolysh {version()}")

    def test_update_replaces_the_binary(self):
        result = self.update(self.release("v99.0.0"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("updated", result.stdout)
        out = subprocess.run([self.bin, "--version"], capture_output=True, text=True).stdout.strip()
        self.assertEqual(out, "wolysh 99.0.0")
        self.assertEqual(sorted(os.listdir(os.path.dirname(self.bin))), ["wsh"], "the staging files are gone")

    def test_a_bad_checksum_changes_nothing(self):
        result = self.update(self.release("v99.0.0", bad_sum=True))
        self.assertEqual(result.returncode, 1)
        self.assertIn("checksum mismatch", result.stderr)
        self.assertEqual(subprocess.run([self.bin, "--version"], capture_output=True, text=True).stdout.strip(),
                         f"wolysh {version()}")
        self.assertEqual(sorted(os.listdir(os.path.dirname(self.bin))), ["wsh"])

    def test_a_binary_of_another_version_is_refused(self):
        result = self.update(self.release("v99.0.0", binary_text="#!/bin/sh\necho 'wolysh 1.0.0'\n"))
        self.assertEqual(result.returncode, 1)
        self.assertIn("does not report the release version", result.stderr)

    def test_an_older_release_is_not_installed(self):
        result = self.update(self.release("v0.0.1"))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("up to date", result.stdout)
        self.assertEqual(subprocess.run([self.bin, "--version"], capture_output=True, text=True).stdout.strip(),
                         f"wolysh {version()}")


class NodeProjectTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="wsh-node-")
        self.project = os.path.join(self.tmp.name, "project")
        write_exec(os.path.join(self.project, "node_modules", ".bin", "hello"), "#!/bin/sh\necho local-hello\n")
        write_exec(os.path.join(self.project, "node_modules", ".bin", "ls"), "#!/bin/sh\necho hijacked\n")
        os.makedirs(os.path.join(self.project, "src"))

    def tearDown(self):
        self.tmp.cleanup()

    def run_wsh(self, args, cwd):
        return subprocess.run([WSH, "--no-config", *args], capture_output=True, text=True, cwd=cwd, timeout=30)

    def test_interactive_shells_run_project_commands(self):
        result = self.run_wsh(["-i", "-c", "hello"], os.path.join(self.project, "src"))
        self.assertEqual(result.stdout.strip(), "local-hello", result.stderr)

    def test_path_wins_over_the_project(self):
        result = self.run_wsh(["-i", "-c", "ls -d ."], self.project)
        self.assertEqual(result.stdout.strip(), ".")

    def test_scripts_resolve_as_bash_does(self):
        result = self.run_wsh(["-c", "hello"], self.project)
        self.assertEqual(result.returncode, 127)
        self.assertIn("command not found", result.stderr)

    def test_nvmrc_switches_node_on_cd_and_back(self):
        nvm = os.path.join(self.tmp.name, "nvm")
        for v in ("18.19.0", "20.9.0", "20.11.1"):
            write_exec(os.path.join(nvm, "versions", "node", f"v{v}", "bin", "node"), f"#!/bin/sh\necho node-{v}\n")
        with open(os.path.join(self.project, ".nvmrc"), "w") as f:
            f.write("20\n")
        config = f"NVM_DIR={nvm}\nexport NVM_DIR\n"
        sh = Wsh(self.tmp.name, cols=80, rows=20, config=config)
        self.addCleanup(sh.close)
        sh.type(f"cd {self.project}/src\r")
        screen = "\n".join(sh.lines())
        self.assertIn("wsh: node v20.11.1 (.nvmrc)", screen, sh.screen.dump())
        sh.type("node\r")
        self.assertIn("node-20.11.1", "\n".join(sh.lines()), sh.screen.dump())
        sh.type("cd /\r")
        sh.type("echo $PATH\r")
        self.assertNotIn("v20.11.1", sh.lines()[sh.screen.y - 1], "leaving the project takes it off PATH")

    def test_a_missing_version_is_named_once(self):
        with open(os.path.join(self.project, ".node-version"), "w") as f:
            f.write("v16.20.0\n")
        sh = Wsh(self.tmp.name, cols=100, rows=20, config=f"NVM_DIR={self.tmp.name}/none\n")
        self.addCleanup(sh.close)
        sh.type(f"cd {self.project}\r")
        sh.type("cd src\r")
        screen = "\n".join(sh.lines())
        self.assertEqual(screen.count("node v16.20.0 (.node-version) is not installed"), 1, sh.screen.dump())


if __name__ == "__main__":
    unittest.main()

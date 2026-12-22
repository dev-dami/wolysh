#!/usr/bin/env python3
"""Measure the interactive latency a user feels: keystrokes, suggestions and
Tab completion, each driven through a real pty against a private home."""

import argparse
import fcntl
import hashlib
import json
import math
import os
import pathlib
import platform
import pty
import re
import select
import shutil
import signal
import statistics
import struct
import subprocess
import tempfile
import termios
import time


ROOT = pathlib.Path(__file__).resolve().parent.parent

# Milliseconds a metric must stay under to pass; `None` is measured and
# reported but not judged, because there is no agreed bar for it.
TARGETS = {
    "startup": None,
    "keystroke": 8.0,
    "suggestion": 15.0,
    "completion_cold": 50.0,
    "completion_warm": 50.0,
    "render_bytes": None,
    "full_clears": None,
}
METRICS = list(TARGETS)
UNITS = {
    "startup": "ms",
    "keystroke": "ms",
    "suggestion": "ms",
    "completion_cold": "ms",
    "completion_warm": "ms",
    "render_bytes": "B",
    "full_clears": "n",
}

# The prompt marker wsh draws. Other shells have no agreed marker, so their
# startup sample ends when their first output has settled instead.
PROMPT = "\u276f".encode()

# Erasing a line or the rest of the screen is what makes a redraw flicker.
FULL_CLEAR = re.compile(rb"\x1b\[(?:0?J|1J|2J|0?K|1K|2K)")

TYPED = "git status"  # one keystroke sample types these, in order
SUGGEST_PREFIX = "uxbench-probe --profile"
SUGGEST_NEEDLE = b"--target x86_64-unknown-linux-gnu"
COMPLETE_PREFIX = "cat fl-1"  # matches 1,000 of the seeded files
COMPLETE_NEEDLE = b".dat"  # only the completion menu can draw this
WAIT = 5.0  # seconds any single interaction may take
CTRL_U = b"\x15"

SHELL_ARGS = {
    "wsh": ["--no-config"],
    "fish": [],
    "zsh": ["-f"],
    "bash": ["--norc", "--noprofile"],
}

TEMPLATES = (
    "git status --short",
    "git log --oneline -20",
    "cargo build --release",
    "cargo test -p wolysh --lib",
    "zig build -Doptimize=ReleaseFast",
    "python3 -m pytest -q",
    "make -j8 check",
    "docker compose up -d",
    "kubectl get pods -A",
    "ssh deploy@example.invalid uptime",
)


class Fixture:
    """A private home, XDG directories, a seeded history and a directory of
    files, so every shell and every run starts from the same state."""

    def __init__(self, history, files):
        self.root = tempfile.mkdtemp(prefix="wsh-ux-bench-")
        self.home = os.path.join(self.root, "home")
        self.config = os.path.join(self.root, "config")
        self.data = os.path.join(self.root, "data")
        self.cache = os.path.join(self.root, "cache")
        self.runtime = os.path.join(self.root, "runtime")
        self.work = os.path.join(self.root, "work")
        self.history = history
        self.files = files
        try:
            for path in (self.home, self.config, self.data, self.cache, self.work):
                os.makedirs(path, exist_ok=True)
            os.makedirs(self.runtime, mode=0o700, exist_ok=True)
            self.write_files()
            self.write_history()
        except BaseException:
            self.close()
            raise

    def write_files(self):
        width = max(4, len(str(self.files - 1)))
        for index in range(self.files):
            path = os.path.join(self.work, f"fl-{index:0{width}d}.dat")
            with open(path, "w") as handle:
                handle.write("x\n")

    def write_history(self):
        """History in wsh's v3 format, ending with the command the suggestion
        sample replays. Commands are never run; only loaded and suggested."""
        directory = os.path.join(self.data, "wsh")
        os.makedirs(directory, exist_ok=True)
        now = int(time.time())
        oldest = max(self.history - 1, 0)
        lines = ["#wsh-history v3\n"]
        for index in range(oldest):
            command = f"{TEMPLATES[index % len(TEMPLATES)]} #{index}"
            lines.append(f"+{now - (oldest - index)}\t\t0\t{self.work}\t{command}\n")
        lines.append(f"+{now}\t\t0\t{self.work}\t{SUGGEST_PREFIX} --target x86_64-unknown-linux-gnu\n")
        with open(os.path.join(directory, "history"), "w") as handle:
            handle.writelines(lines)

    def env(self, shell):
        # A short, identical environment: the shell's own config directories,
        # no inherited prompt or start-up files, and a locale that keeps the
        # prompt width stable.
        env = {key: os.environ[key] for key in ("PATH", "USER", "LOGNAME") if key in os.environ}
        env.update(
            {
                "HOME": self.home,
                "XDG_CONFIG_HOME": self.config,
                "XDG_DATA_HOME": self.data,
                "XDG_CACHE_HOME": self.cache,
                "XDG_RUNTIME_DIR": self.runtime,
                "TERM": "xterm-256color",
                "COLUMNS": "80",
                "LINES": "24",
                "LANG": "C.UTF-8",
                "LC_ALL": "C.UTF-8",
                "SHELL": shell,
                "TMPDIR": self.root,
            }
        )
        return env

    def close(self):
        shutil.rmtree(self.root, ignore_errors=True)


class Session:
    """One interactive shell on its own pty, 24x80 like a small terminal."""

    def __init__(self, shell, binary, fixture, rows=24, cols=80):
        self.shell = shell
        self.eof = False
        master, slave = pty.openpty()
        try:
            # Size the terminal before the shell starts, so its first frame
            # already has the width the run is measured at.
            fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
            # The child runs the moment the fork returns, so the clock starts
            # here: a prompt written before the parent resumes is startup time,
            # not time spent reading a prompt that was already buffered.
            spawned = time.perf_counter()
            pid = os.fork()
        except BaseException:
            os.close(master)
            os.close(slave)
            raise
        if pid == 0:
            try:
                os.close(master)
                os.setsid()
                fcntl.ioctl(slave, termios.TIOCSCTTY, 0)
                for fd in (0, 1, 2):
                    os.dup2(slave, fd)
                if slave > 2:
                    os.close(slave)
                os.chdir(fixture.work)
                os.execve(str(binary), [shell, *SHELL_ARGS.get(shell, [])], fixture.env(shell))
            finally:
                os._exit(127)
        os.close(slave)
        self.pid = pid
        self.fd = master
        self.spawned = spawned

    def read(self, timeout):
        ready, _, _ = select.select([self.fd], [], [], timeout)
        if not ready:
            return b""
        try:
            chunk = os.read(self.fd, 65536)
        except OSError:
            self.eof = True
            return b""
        if not chunk:
            self.eof = True
        return chunk

    def settle(self, quiet=0.03, limit=2.0):
        """Reads until the shell has written nothing for `quiet` seconds.
        Returns everything read and the time its last byte arrived, which is
        None when nothing arrived: the quiet wait only confirms the shell has
        stopped, so a sample taken from this method ends at that last byte."""
        chunks = []
        last = None
        deadline = time.perf_counter() + limit
        while time.perf_counter() < deadline:
            chunk = self.read(quiet)
            if not chunk:
                break
            chunks.append(chunk)
            last = time.perf_counter()
        return b"".join(chunks), last

    def drain(self, quiet=0.03, limit=2.0):
        """Reads until the shell has written nothing for `quiet` seconds and
        throws what it read away."""
        self.settle(quiet, limit)

    def time(self, data, needle=None, timeout=WAIT, start=None):
        """Milliseconds from writing `data` until `needle` is drawn, or until
        any output arrives when `needle` is None. Returns the output read.
        `start` dates the sample from before the shell was forked."""
        if start is None:
            start = time.perf_counter()
        try:
            os.write(self.fd, data)
        except OSError:
            return None, b""
        deadline = start + timeout
        seen = b""
        while True:
            remaining = deadline - time.perf_counter()
            if remaining <= 0:
                return None, seen
            chunk = self.read(remaining)
            if chunk:
                seen += chunk
                if needle is None or needle in seen:
                    return (time.perf_counter() - start) * 1000, seen
            elif self.eof:
                return None, seen

    def close(self):
        for step in (lambda: os.kill(self.pid, signal.SIGKILL), lambda: os.waitpid(self.pid, 0), lambda: os.close(self.fd)):
            try:
                step()
            except OSError:
                pass


def measure_startup(session):
    """Milliseconds from fork and exec to the first prompt."""
    start = session.spawned
    if session.shell == "wsh":
        elapsed, _ = session.time(b"", PROMPT, start=start)
        return elapsed
    elapsed, _ = session.time(b"", None, start=start)
    if elapsed is None or session.eof:
        return None
    # No prompt marker to stop at: the sample ends where the output ends. The
    # quiet interval that confirms the shell has stopped is harness latency
    # and is not part of what the user waits for, so use the last byte read.
    _, last = session.settle(quiet=0.02)
    return elapsed if last is None else (last - start) * 1000


def measure_keystrokes(session):
    """Per keystroke: milliseconds until it is drawn, the bytes drawn for it,
    and how many full-line clears were part of that render."""
    session.time(CTRL_U, None)
    session.drain()
    latencies, drawn, clears = [], [], []
    for char in TYPED:
        session.drain(quiet=0.005)
        encoded = char.encode()
        elapsed, output = session.time(encoded, encoded)
        if elapsed is None:
            return None
        latencies.append(elapsed)
        # The editor can finish the frame in a later read than the one that
        # carried the character, so take the rest of the response before
        # counting: otherwise both counts follow the pty read boundaries.
        rest, _ = session.settle(quiet=0.005)
        output += rest
        drawn.append(len(output))
        clears.append(len(FULL_CLEAR.findall(output)))
    return {
        "keystroke": statistics.median(latencies),
        "render_bytes": statistics.median(drawn),
        "full_clears": statistics.median(clears),
    }


def measure_suggestion(session):
    """Milliseconds for the inline suggestion to be drawn after the last
    keystroke of a prefix that matches the seeded history."""
    session.time(CTRL_U, None)
    session.drain()
    head, last = SUGGEST_PREFIX[:-1], SUGGEST_PREFIX[-1]
    session.time(head.encode(), head.encode()[-1:])
    session.drain()
    elapsed, _ = session.time(last.encode(), SUGGEST_NEEDLE)
    return elapsed


def measure_completion(session):
    """Tab completion in a directory of many files: the first Tab of a fresh
    shell (no listing yet) and the second, which redraws the open menu."""
    session.time(CTRL_U, None)
    session.drain()
    session.time(COMPLETE_PREFIX.encode(), COMPLETE_PREFIX.encode()[-1:])
    session.drain()
    cold, _ = session.time(b"\t", COMPLETE_NEEDLE)
    session.drain()
    warm, _ = session.time(b"\t", None)
    return {"completion_cold": cold, "completion_warm": warm}


def measure_run(shell, binary, fixture):
    """Every metric from one fresh shell, in the order a user meets it."""
    session = Session(shell, binary, fixture)
    try:
        samples = {metric: None for metric in METRICS}
        samples["startup"] = measure_startup(session)
        if samples["startup"] is None or session.eof:
            return None
        session.drain()
        samples.update(measure_keystrokes(session) or {})
        # History is wsh's own format, so only wsh replays a seeded suggestion.
        if shell == "wsh":
            samples["suggestion"] = measure_suggestion(session)
        samples.update(measure_completion(session))
        return samples
    finally:
        session.close()


def percentile(ordered, fraction):
    """Interpolated percentile, so p95 shows the tail rather than repeating
    the maximum of a handful of samples."""
    position = (len(ordered) - 1) * fraction
    low = math.floor(position)
    high = min(low + 1, len(ordered) - 1)
    return ordered[low] + (ordered[high] - ordered[low]) * (position - low)


def summarise(values):
    if not values:
        return None
    ordered = sorted(values)
    median = statistics.median(ordered)
    return {
        "median": round(median, 3),
        "p95": round(percentile(ordered, 0.95), 3),
        "max": round(ordered[-1], 3),
        "samples": [round(value, 3) for value in values],
    }


def bench_shell(shell, binary, fixture, runs, warmup):
    """Warms up, then samples every metric `runs` times on fresh shells."""
    if not starts_ok(shell, binary):
        return None
    for _ in range(warmup):
        measure_run(shell, binary, fixture)
    collected = {metric: [] for metric in METRICS}
    for _ in range(runs):
        samples = measure_run(shell, binary, fixture)
        if samples is None:
            continue
        for metric, value in samples.items():
            if value is not None:
                collected[metric].append(value)
    # Every run missed its first prompt, so there is nothing to report: an
    # all-None result would reach main() as a measured shell and pass its
    # "no shell could be measured" check.
    if not any(collected.values()):
        return None
    results = {}
    for metric in METRICS:
        summary = summarise(collected[metric])
        if summary is not None:
            target = TARGETS[metric]
            summary["target"] = target
            summary["pass"] = None if target is None else summary["median"] <= target
        results[metric] = summary
    return {"path": str(binary), "metrics": results}


def starts_ok(shell, binary):
    """Whether this shell starts the way the harness drives it."""
    try:
        subprocess.run([str(binary), *SHELL_ARGS.get(shell, []), "-c", ":"], capture_output=True, timeout=20, check=True)
    except (OSError, subprocess.SubprocessError):
        return None
    return True


def version_of(binary):
    try:
        output = subprocess.check_output([str(binary), "--version"], text=True, stderr=subprocess.STDOUT, timeout=20)
    except (OSError, subprocess.SubprocessError):
        return "unknown"
    return output.splitlines()[0] if output else "unknown"


def compare_shells(spec):
    """`--compare fish,zsh,bash`, keeping only the shells that are installed."""
    found = {}
    for name in [part.strip() for part in spec.split(",") if part.strip()]:
        path = shutil.which(name)
        if path is None:
            print(f"note: {name} is not installed, skipping it")
            continue
        found[name] = pathlib.Path(path).resolve()
    return found


def print_table(output, args):
    print(f"{output['platform']}; python {output['python']}; {args.runs} runs after {args.warmup} warmup")
    print(f"{output['history']} seeded history entries; {output['files']} files in the completion directory")
    print("latencies in ms; render_bytes in bytes and full_clears in counts per keystroke;")
    print("verdict compares the median with the target; '-' means no target or no measurement")
    print(f"{'shell':<6} {'metric':<16} {'median':>9} {'p95':>9} {'max':>9} {'target':>7}  verdict")
    for shell, result in output["results"].items():
        for metric in METRICS:
            summary = result["metrics"][metric]
            if summary is None:
                print(f"{shell:<6} {metric:<16} {'-':>9} {'-':>9} {'-':>9} {'-':>7}  -")
                continue
            target = "-" if summary["target"] is None else f"{summary['target']:.1f}"
            passed = summary["pass"]
            verdict = "-" if passed is None else ("PASS" if passed else "FAIL")
            print(
                f"{shell:<6} {metric:<16} {summary['median']:>9.3f} {summary['p95']:>9.3f} "
                f"{summary['max']:>9.3f} {target:>7}  {verdict}"
            )
        print()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--wsh", type=pathlib.Path, default=ROOT / "zig-out/bin/wsh")
    parser.add_argument("--compare", help="comma-separated shells to measure alongside wsh, e.g. fish,zsh,bash")
    parser.add_argument("--runs", type=int, default=15)
    parser.add_argument("--warmup", type=int, default=1)
    parser.add_argument("--history", type=int, default=5000, help="history entries to seed")
    parser.add_argument("--files", type=int, default=2000, help="files in the completion directory")
    parser.add_argument("--json", type=pathlib.Path, help="write the samples and summary to this file")
    args = parser.parse_args()
    if min(args.runs, args.history, args.files) < 1 or args.warmup < 0:
        parser.error("runs, history and files must be positive; warmup cannot be negative")
    wsh = args.wsh.resolve()
    if not wsh.exists():
        parser.error(f"{wsh} does not exist - run `zig build -Doptimize=ReleaseFast` first")
    shells = {"wsh": wsh}
    shells.update(compare_shells(args.compare) if args.compare else {})
    fixture = Fixture(args.history, args.files)
    output = {
        "platform": platform.platform(),
        "python": platform.python_version(),
        "cpu_count": os.cpu_count(),
        "runs": args.runs,
        "warmup": args.warmup,
        "history": args.history,
        "files": args.files,
        "targets": TARGETS,
        "units": UNITS,
        "metrics": METRICS,
        "shells": {},
        "results": {},
    }
    try:
        for shell, binary in shells.items():
            if not starts_ok(shell, binary):
                print(f"note: {shell} at {binary} does not start, skipping it")
                continue
            output["shells"][shell] = {
                "path": str(binary),
                "version": version_of(binary),
                "sha256": hashlib.sha256(binary.read_bytes()).hexdigest(),
            }
            result = bench_shell(shell, binary, fixture, args.runs, args.warmup)
            if result is None:
                continue
            output["results"][shell] = result
    finally:
        fixture.close()
    if not output["results"]:
        print("error: no shell could be measured")
        return 2
    if args.json:
        args.json.write_text(json.dumps(output, indent=2) + "\n")
    print_table(output, args)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

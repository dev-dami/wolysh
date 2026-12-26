#!/usr/bin/env python3
"""Time the same jobs in wolysh, fish, Bash and zsh.

    python3 benchmarks/compare.py --runs 41 --json > benchmarks/results-shells-linux-x86_64.json

Every job is one that all four shells can do, written in each shell's own
syntax, with configuration files off. Shells take turns in shuffled order and
the result is the median, start-up included.
"""

import argparse
import json
import os
import platform
import pty
import random
import select
import shutil
import statistics
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
# In a checkout, and in a release archive.
BUILT, PACKED = ROOT / "zig-out/bin/wsh", ROOT / "wsh"
SHELLS = ("wsh", "fish", "bash", "zsh")
QUIET = {
    "wsh": ["--no-config"],
    "fish": ["--no-config"],
    "bash": ["--noprofile", "--norc"],
    "zsh": ["-f"],
}
ITEMS = 20000
CALLS = 10000
FILES = 5000


def jobs():
    """Job name to source; a dict where the syntaxes differ."""
    def loop(items, body):
        return {
            "fish": f"for i in ({items}); {body}; end",
            "other": f"for i in $({items}); do {body}; done",
        }

    return {
        "startup": ":",
        "loop": loop(f"seq {ITEMS}", '[ "$i" = x ]'),
        "functions": {
            "fish": f"function f; :; end; for i in (seq {CALLS}); f; end",
            "other": f"f() {{ :; }}; for i in $(seq {CALLS}); do f; done",
        },
        "glob": ": *.txt; " * 10,
        "substitution": {"fish": "set x $(echo hi); " * 200, "other": "x=$(echo hi); " * 200},
        "pipelines": "/bin/echo x | /bin/cat; " * 40,
        "commands": "/usr/bin/true; " * 100,
    }


# Run once per shell, untimed, after the job itself: what it must print if the
# job did its work.
PROOFS = {
    "startup": ("echo up", "up"),
    "loop": ("echo $i", str(ITEMS)),
    "functions": ("f; echo $i", str(CALLS)),
    "glob": ({"fish": "count *.txt", "other": "set -- *.txt; echo $#"}, str(FILES)),
    "substitution": ("echo $x", "hi"),
    "pipelines": ("", "\n".join(["x"] * 40)),
    "commands": ("/bin/echo ran", "ran"),
}


def source_for(job, shell):
    if isinstance(job, str):
        return job
    return job.get(shell, job["other"])


def run_job(name, binary, shell, source, env, cwd):
    start = time.perf_counter_ns()
    done = subprocess.run([binary, *QUIET[shell], "-c", source], env=env, cwd=cwd, capture_output=True, timeout=60)
    elapsed = (time.perf_counter_ns() - start) / 1e6
    # The loop ends on a test that fails, which is its status.
    if done.returncode != (1 if name == "loop" else 0) or done.stderr:
        raise RuntimeError(f"{shell} {name}: status {done.returncode} {done.stderr.decode(errors='replace')[:400]}")
    return elapsed


def check_job(name, job, binary, shell, env, cwd):
    tail, expected = PROOFS[name]
    source = source_for(job, shell).rstrip("; ") + "\n" + source_for(tail, shell)
    done = subprocess.run([binary, *QUIET[shell], "-c", source], env=env, cwd=cwd, capture_output=True, text=True, timeout=60)
    if done.returncode or done.stdout.strip() != expected or done.stderr:
        raise RuntimeError(f"{shell} did not do the {name} job: {done.stdout[:200]!r} {done.stderr[:200]!r}")


# What a real terminal answers when a shell asks. fish waits for the first.
ANSWERS = ((b"\x1b[c", b"\x1b[?62;22c"), (b"\x1b[0c", b"\x1b[?62;22c"), (b"\x1b[6n", b"\x1b[1;1R"))


def first_command(binary, shell, env, cwd):
    """Opens the shell on a terminal with a command already typed, and times
    how long its output takes to appear. A new home each time, so no shell
    reads the history of the run before."""
    home = tempfile.mkdtemp(dir=cwd)
    env = {**env, "HOME": home}
    start = time.perf_counter_ns()
    pid, fd = pty.fork()
    if pid == 0:
        try:
            os.chdir(cwd)
            os.execve(binary, [binary, *QUIET[shell], "-i"], env)
        finally:
            os._exit(127)
    seen = b""
    answered = {ask: 0 for ask, _ in ANSWERS}
    try:
        # The echo shows the quotes, so only the command's output matches.
        os.write(fd, b"echo rea''dy\r")
        while b"ready" not in seen:
            left = start / 1e9 + 10 - time.perf_counter()
            try:
                read = os.read(fd, 65536) if left > 0 and select.select([fd], [], [], left)[0] else b""
            except OSError:  # Linux, once the shell is gone; macOS reads nothing.
                read = b""
            if not read:
                raise RuntimeError(f"{shell} never ran the command: {seen!r}")
            seen += read
            for ask, answer in ANSWERS:
                while seen.count(ask) > answered[ask]:
                    answered[ask] += 1
                    os.write(fd, answer)
        return (time.perf_counter_ns() - start) / 1e6
    finally:
        os.kill(pid, 9)
        # Closed first: macOS keeps the process until its output has a reader
        # or nowhere to go.
        os.close(fd)
        os.waitpid(pid, 0)
        shutil.rmtree(home, ignore_errors=True)


def show(output):
    print("Median milliseconds, start-up included. " + "; ".join(output["versions"].values()))
    print(f"{'job':<16}" + "".join(f"{shell:>10}" for shell in SHELLS))
    for name, row in output["results"].items():
        print(f"{name:<16}" + "".join(f"{row['median_ms'][shell]:>10.1f}" for shell in SHELLS))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--wsh", type=Path, default=BUILT if BUILT.is_file() or not PACKED.is_file() else PACKED)
    parser.add_argument("--runs", type=int, default=21)
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--show", type=Path, metavar="RESULTS", help="print a recorded result and exit")
    args = parser.parse_args()
    if args.runs < 1:
        parser.error("--runs must be at least 1")
    if args.show:
        show(json.loads(args.show.read_text()))
        return

    if not args.wsh.is_file():
        parser.error(f"no wsh at {args.wsh}: run `zig build -Doptimize=ReleaseFast`, or pass --wsh PATH")
    binaries = {"wsh": str(args.wsh.resolve())}
    for shell in SHELLS[1:]:
        found = shutil.which(shell)
        if not found:
            parser.error(f"{shell} is not installed")
        binaries[shell] = found
    versions = {
        shell: subprocess.check_output([binary, "--version"], text=True).splitlines()[0]
        for shell, binary in binaries.items()
    }

    with tempfile.TemporaryDirectory(prefix="wsh-compare-") as home:
        files = Path(home) / "files"
        files.mkdir()
        for index in range(FILES):
            (files / f"file-{index}.txt").touch()
        env = {"HOME": home, "PATH": os.environ["PATH"], "TERM": "xterm-256color", "LANG": "C.UTF-8"}
        for name, job in jobs().items():
            for shell in SHELLS:
                check_job(name, job, binaries[shell], shell, env, files)
        work = {
            name: (lambda shell, name=name, job=job: run_job(name, binaries[shell], shell, source_for(job, shell), env, files))
            for name, job in jobs().items()
        }
        work["first_command"] = lambda shell: first_command(binaries[shell], shell, env, home)
        rng = random.Random(0)
        results = {}
        for name, measure in work.items():
            samples = {shell: [] for shell in SHELLS}
            for shell in SHELLS:
                measure(shell)
            for _ in range(args.runs):
                for shell in rng.sample(SHELLS, len(SHELLS)):
                    samples[shell].append(round(measure(shell), 3))
            results[name] = {
                "median_ms": {shell: round(statistics.median(times), 3) for shell, times in samples.items()},
                "samples_ms": samples,
            }

    output = {
        "platform": platform.platform(),
        "machine": "GitHub Actions runner" if os.environ.get("GITHUB_ACTIONS") else "machine",
        "cpu_count": os.cpu_count(),
        # A release is known by its version alone.
        "commit": "" if os.environ.get("GITHUB_REF_TYPE") == "tag" else os.environ.get("GITHUB_SHA", "")[:7],
        "versions": versions,
        "runs": args.runs,
        "items": ITEMS,
        "calls": CALLS,
        "files": FILES,
        "results": results,
    }
    if args.json:
        print(json.dumps(output, indent=1))
    else:
        show(output)


if __name__ == "__main__":
    main()

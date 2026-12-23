#!/usr/bin/env python3
"""Checks the interactive benchmark runs and reports every metric."""
import importlib.util
import json
import os
import pathlib
import pty
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
SHELL = pathlib.Path(os.environ.get("WSH", ROOT / "zig-out/bin/wsh"))
BENCH = ROOT / "benchmarks" / "ux_bench.py"


def pty_available():
    if not hasattr(os, "fork"):
        return False
    try:
        master, slave = pty.openpty()
    except OSError:
        return False
    os.close(master)
    os.close(slave)
    return True


class UxBenchSmokeTest(unittest.TestCase):
    def setUp(self):
        if not pty_available():
            self.skipTest("no pty on this system")
        if not SHELL.exists():
            self.skipTest(f"{SHELL} is not built; run `zig build -Doptimize=ReleaseFast` first")

    def test_every_metric_is_measured(self):
        with tempfile.TemporaryDirectory(prefix="wsh-ux-smoke-") as tmp:
            report = pathlib.Path(tmp) / "ux.json"
            result = subprocess.run(
                [sys.executable, str(BENCH), "--wsh", str(SHELL), "--runs", "2", "--history", "200", "--json", str(report)],
                capture_output=True,
                check=False,
                text=True,
                timeout=600,
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(report.exists(), result.stdout + result.stderr)
            output = json.loads(report.read_text())
        self.assertIn("wsh", output["results"])
        metrics = output["results"]["wsh"]["metrics"]
        # Every metric the script documents is in the report, with samples.
        for name in output["metrics"]:
            self.assertIn(name, metrics)
            summary = metrics[name]
            self.assertIsNotNone(summary, f"{name} was not measured")
            for key in ("median", "p95", "max", "samples"):
                self.assertIn(key, summary)
            self.assertTrue(summary["samples"], f"{name} has no samples")
            self.assertEqual(summary["target"], output["targets"][name])
        # The same numbers are printed as a table, with a verdict per target.
        self.assertIn("keystroke", result.stdout)
        self.assertIn("completion_cold", result.stdout)
        self.assertIn("verdict", result.stdout)
        self.assertTrue("PASS" in result.stdout or "FAIL" in result.stdout, result.stdout)


class UxBenchResultTest(unittest.TestCase):
    """The harness must not report a shell whose runs produced no numbers."""

    def setUp(self):
        spec = importlib.util.spec_from_file_location("ux_bench", BENCH)
        self.module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(self.module)
        self.measure_run = self.module.measure_run

    def tearDown(self):
        self.module.measure_run = self.measure_run

    def result(self, samples):
        self.module.measure_run = lambda *args: samples
        # starts_ok only runs the binary with `-c :`, which /usr/bin/true ignores.
        return self.module.bench_shell("wsh", pathlib.Path("/usr/bin/true"), None, runs=2, warmup=0)

    def test_a_shell_whose_every_run_misses_is_not_reported(self):
        self.assertIsNone(self.result(None))

    def test_a_partial_run_keeps_the_metrics_it_has(self):
        samples = {metric: (1.0 if metric == "startup" else None) for metric in self.module.METRICS}
        result = self.result(samples)
        self.assertIsNotNone(result)
        self.assertEqual(result["metrics"]["startup"]["median"], 1.0)
        self.assertIsNone(result["metrics"]["keystroke"])


if __name__ == "__main__":
    unittest.main(verbosity=2)

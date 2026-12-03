#!/usr/bin/env python3
"""Integration tests for both POSIX sh/awk and Python3 collectors."""

import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "validator"))
import validate_metrics  # type: ignore


class TestCollectors(unittest.TestCase):
    def test_posix_collector_under_dash_atomic_and_monotonic(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_dir = Path(tmp) / "state"
            out_file = Path(tmp) / "latest.json"

            # First run (cold start with delay=0 for fast CI, then warm second run)
            res1 = subprocess.run(
                [
                    "dash",
                    str(ROOT / "collectors" / "collect_posix.sh"),
                    "-o",
                    str(out_file),
                    "-s",
                    str(state_dir),
                    "-d",
                    "0",
                ],
                capture_output=True,
                check=False,
            )
            self.assertEqual(res1.returncode, 0, res1.stderr.decode("utf-8", "replace"))
            self.assertEqual(res1.stderr, b"")
            self.assertEqual(res1.stdout, b"")
            self.assertTrue(out_file.is_file())

            raw1 = out_file.read_bytes()
            ok, errs, _ = validate_metrics.validate_bytes(raw1)
            self.assertTrue(ok, f"POSIX run 1 invalid: {errs}\nPayload: {raw1[:500]!r}")
            ts1 = json.loads(raw1.decode("utf-8"))["timestamp"]

            # Ensure no leftover .tmp files in output dir
            leftovers = [p.name for p in Path(tmp).iterdir() if ".tmp." in p.name]
            self.assertEqual(leftovers, [])

            # Second run must produce strictly increasing timestamp
            res2 = subprocess.run(
                [
                    "dash",
                    str(ROOT / "collectors" / "collect_posix.sh"),
                    "-o",
                    str(out_file),
                    "-s",
                    str(state_dir),
                    "-d",
                    "0",
                ],
                capture_output=True,
                check=False,
            )
            self.assertEqual(res2.returncode, 0, res2.stderr.decode("utf-8", "replace"))
            raw2 = out_file.read_bytes()
            ok, errs, warns = validate_metrics.validate_bytes(raw2, prev_timestamp=ts1)
            self.assertTrue(ok, errs)
            self.assertFalse(any("moved backwards" in w for w in warns), warns)
            ts2 = json.loads(raw2.decode("utf-8"))["timestamp"]
            self.assertGreater(ts2, ts1)

    def test_python_collector_atomic_and_validated(self):
        with tempfile.TemporaryDirectory() as tmp:
            state_dir = Path(tmp) / "state"
            out_file = Path(tmp) / "latest.json"

            res1 = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "collectors" / "collect_python.py"),
                    "-o",
                    str(out_file),
                    "-s",
                    str(state_dir),
                    "-d",
                    "0.1",
                    "--validate",
                ],
                capture_output=True,
                check=False,
            )
            self.assertEqual(res1.returncode, 0, res1.stderr.decode("utf-8", "replace"))
            self.assertEqual(res1.stderr, b"")
            self.assertEqual(res1.stdout, b"")

            raw1 = out_file.read_bytes()
            ok, errs, _ = validate_metrics.validate_bytes(raw1)
            self.assertTrue(ok, errs)
            parsed1 = json.loads(raw1.decode("utf-8"))
            self.assertEqual(parsed1["version"], 1)
            self.assertGreaterEqual(parsed1["cpu"]["coreCount"], 1)

            # Second run stdout mode
            res2 = subprocess.run(
                [
                    sys.executable,
                    str(ROOT / "collectors" / "collect_python.py"),
                    "-o",
                    "-",
                    "-s",
                    str(state_dir),
                    "--validate",
                ],
                capture_output=True,
                check=False,
            )
            self.assertEqual(res2.returncode, 0, res2.stderr.decode("utf-8", "replace"))
            self.assertEqual(res2.stderr, b"")
            ok, errs, warns = validate_metrics.validate_bytes(
                res2.stdout, prev_timestamp=parsed1["timestamp"]
            )
            self.assertTrue(ok, errs)
            self.assertFalse(any("moved backwards" in w for w in warns))


if __name__ == "__main__":
    unittest.main()

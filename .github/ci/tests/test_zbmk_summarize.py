"""Coverage and path bounds for bench/zbmk/summarize.py."""
from __future__ import annotations

import importlib.util
import json
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[3]
SPEC = importlib.util.spec_from_file_location(
    "zbmk_summarize", ROOT / "bench" / "zbmk" / "summarize.py"
)
assert SPEC and SPEC.loader
summarize = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(summarize)


class BoundedPathTests(unittest.TestCase):
    def test_relative_path_inside_repo(self):
        path = summarize.bounded_path("bench/zbmk/summarize.py")
        self.assertEqual(path, ROOT / "bench" / "zbmk" / "summarize.py")

    def test_rejects_absolute_parent_empty_and_nul(self):
        for raw in ("/tmp/report.json", "../secret", "bench/../etc/passwd", "", "a\x00b"):
            with self.subTest(raw=raw), self.assertRaises(ValueError):
                summarize.bounded_path(raw)


class ParseAndFormatTests(unittest.TestCase):
    def test_parse_internal_bench_variant_line(self):
        nums = " ".join(["10", "50"] + [str(i) for i in range(18)])
        out = summarize.parse_internal(f"name {nums}\n", "")
        self.assertEqual(out["ops"], 10.0)
        self.assertEqual(out["ns_per_op"], 5.0)
        self.assertEqual(out["allocs"], 0.0)
        self.assertEqual(out["alloc_bytes"], 1.0)

    def test_parse_internal_rt_and_mem_and_noise(self):
        rt = summarize.parse_internal("", "switch 12.5 0.0 0.0\n")
        self.assertEqual(rt["ns_per_op"], 12.5)
        mem = summarize.parse_internal("never_10000 24 1277\n", "")
        self.assertEqual(mem["rss_bytes"], 24.0)
        self.assertEqual(summarize.parse_internal("nope\nnot-a-number x y\n", ""), {})

    def test_fmt_ns_and_fmt_bytes_buckets(self):
        self.assertEqual(summarize.fmt_ns(1.5e9), "1.500 s")
        self.assertEqual(summarize.fmt_ns(2.5e6), "2.500 ms")
        self.assertEqual(summarize.fmt_ns(3.5e3), "3.500 µs")
        self.assertEqual(summarize.fmt_ns(4.2), "4.2 ns")
        self.assertEqual(summarize.fmt_bytes(1 << 30), "1.000 GiB")
        self.assertEqual(summarize.fmt_bytes(1 << 20), "1.000 MiB")
        self.assertEqual(summarize.fmt_bytes(2048), "2.0 KiB")
        self.assertEqual(summarize.fmt_bytes(7), "7 B")


class CaptureAndMainTests(unittest.TestCase):
    def test_capture_internal_success_timeout_missing_and_exit(self):
        proc = subprocess.CompletedProcess(["ok"], 1, stdout="n 1 2.5 0.0\n", stderr="")
        with patch.object(subprocess, "run", return_value=proc):
            out = summarize.capture_internal(["ok"])
        self.assertEqual(out["exit"], 1)
        self.assertEqual(out["ns_per_op"], 1.0)
        ok = subprocess.CompletedProcess(["ok"], 0, stdout="n 1 2.5 0.0\n", stderr="")
        with patch.object(subprocess, "run", return_value=ok):
            self.assertNotIn("exit", summarize.capture_internal(["ok"]))
        with patch.object(subprocess, "run", side_effect=subprocess.TimeoutExpired("x", 1)):
            self.assertIn("error", summarize.capture_internal(["x"]))
        with patch.object(subprocess, "run", side_effect=FileNotFoundError("gone")):
            self.assertIn("error", summarize.capture_internal(["gone"]))

    def test_main_usage_and_bad_path(self):
        with patch.object(sys, "argv", ["summarize.py"]):
            self.assertEqual(summarize.main(), 2)
        with patch.object(sys, "argv", ["summarize.py", "/tmp/a.json", "out.md"]):
            self.assertEqual(summarize.main(), 2)

    def test_main_writes_summary_and_sidecar(self):
        report = {
            "host": {
                "os": "linux",
                "arch": "x86_64",
                "cpu": "test",
                "logical_cpus": 4,
                "ram_bytes": 1 << 30,
            },
            "suite": {"name": "spindle", "path": "bench/zbmk/suite.toml"},
            "zbmk": {"version": "0.1.0"},
            "started_unix_ms": 1,
            "finished_unix_ms": 2,
            "cases": [
                {
                    "benchmark": "sm-switch",
                    "status": "ok",
                    "command": ["true"],
                    "metrics": {
                        "ops_per_run": 10,
                        "throughput_per_s": 1.5e6,
                        "wall_ns": {"mean": 1, "p50": 2_000_000},
                        "peak_rss_bytes": {"p50": 1 << 20, "max": 1 << 20},
                        "cpu_percent": {"mean": 10},
                    },
                },
                {
                    "benchmark": "mem",
                    "status": "ok",
                    "command": [],
                    "metrics": {
                        "ops_per_run": 1,
                        "throughput_per_s": None,
                        "wall_ns": {"p50": 1000},
                        "peak_rss_bytes": {},
                        "cpu_percent": {},
                    },
                },
            ],
        }
        internals = [
            {
                "ns_per_op": 2.0,
                "allocs": 0.0,
                "alloc_bytes": 0.0,
            },
            {"rss_bytes": 24},
        ]
        with tempfile.TemporaryDirectory(prefix="zbmk-sum-", dir=ROOT) as tmp:
            d = Path(tmp)
            report_path = d / "report.json"
            out_path = d / "summary.md"
            report_path.write_text(json.dumps(report) + "\n")
            argv = [
                "summarize.py",
                str(report_path.relative_to(ROOT)),
                str(out_path.relative_to(ROOT)),
            ]
            with patch.object(sys, "argv", argv), patch.object(
                summarize, "capture_internal", side_effect=internals
            ):
                self.assertEqual(summarize.main(), 0)
            text = out_path.read_text()
            self.assertIn("sm-switch", text)
            self.assertIn("mem", text)
            sidecar = json.loads(out_path.with_suffix(".internal.json").read_text())
            self.assertEqual(len(sidecar), 2)
            self.assertEqual(sidecar[0]["name"], "sm-switch")

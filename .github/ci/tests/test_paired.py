"""Security boundaries and exact historical parser compatibility."""
import importlib.util
import io
import json
import os
from pathlib import Path
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

ROOT = Path(__file__).resolve().parents[3]
SPEC = importlib.util.spec_from_file_location("paired", ROOT / "bench/zbmk/paired.py")
assert SPEC and SPEC.loader
paired = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(paired)


class PairTests(unittest.TestCase):
    def test_archived_rows_and_exact_case_order(self):
        rows = json.loads((ROOT / "bench/results/bulk-range-20261226/paired.json").read_text())
        self.assertEqual(len(rows), 162)
        cases = {case[0]: case[1] for case in paired.CASES}
        self.assertEqual(list(dict.fromkeys(r["case"] for r in rows)), list(cases))
        metrics = ("ns_op", "bytes_op", "allocs_op", "internal_rss_kib", "check")
        for row in rows:
            if row["rc"] == 0:
                self.assertEqual(paired.parse_metrics(cases[row["case"]], row["out"]),
                                 {k: row[k] for k in metrics if k in row})

    def test_command_fixed_and_injection_rejected(self):
        case = paired.CASES[0]
        self.assertEqual(paired.command("base", case),
                         ["/usr/bin/timeout", "--kill-after=2", "45", "/usr/bin/taskset", "-c",
                          "2-6", "base/zig-out/bin/bench", "variant", "sm-switch"])
        self.assertIn("candidate/zig-out/bin/bench-rt", paired.command("repo", paired.CASES[9]))
        for variant, item in (("../evil", case), ("base", ("sm-switch", "../evil", ())),
                              ("base", ("sm-switch", "bench", ("--evil",)))):
            with self.assertRaises(ValueError):
                paired.command(variant, item)

    def test_parse_malformed_rows(self):
        self.assertEqual(paired.parse_metrics("bench", "\nname 1 2\nname " + "0 "*20), {})
        self.assertEqual(paired.parse_metrics("bench-rt", "foo 1 2 3\nbar_rt_bad 1 2\n"
                                                          "bar_rt_bad 1.2.3 2 3\nbar_rt_bad 1. 2 3"), {})
        self.assertEqual(paired.parse_metrics("bench-mem", "x 1 2 3\nx ９ 2\nx " + "9"*400 + " 2"), {})
        self.assertEqual(paired.parse_metrics("bench", "n " + "9"*5000 + " " + "1 "*19), {})
        self.assertEqual(paired.parse_metrics("unknown", "n 1 2"), {})
        self.assertEqual(paired.parse_metrics("bench-mem", "noise\nx 1.2 3.4"),
                         {"bytes_op": 1.2, "ns_op": 3.4})

    def test_run_case_success_and_failure(self):
        for code in (0, 1):
            def open_process(cmd, *, stdout, stderr, shell):
                self.assertFalse(shell)
                self.assertIs(stdout, stderr)
                stdout.write(b"x 1 2\n")
                return SimpleNamespace(pid=42, returncode=None)
            with patch.object(paired.subprocess, "Popen", side_effect=open_process), \
                 patch.object(paired.os, "wait4", return_value=(42, code << 8, SimpleNamespace(ru_maxrss=123))):
                result = paired.run_case(paired.CASES[-2], "base", 0)
            self.assertEqual(result["rc"], code)
            self.assertEqual(result["rss_kib"], 123)
            if code:
                self.assertNotIn("ns_op", result)
            else:
                self.assertEqual(result["ns_op"], 2.0)

    def test_summary_skips_failed_missing_and_zero_values(self):
        rows = [
            dict(round=0, variant="base", rc=0, wall_ns=100, rss_kib=1, bytes_op=0),
            dict(round=0, variant="repo", rc=0, wall_ns=200, rss_kib=1, bytes_op=0),
            dict(round=1, variant="base", rc=1, wall_ns=100),
            dict(round=1, variant="repo", rc=0, wall_ns=200),
            dict(round=2, variant="base", rc=0, wall_ns=100),
        ]
        self.assertEqual(paired.summarize(rows), {"wall_ns": 2.0, "rss_kib": 1.0})

    def test_layout_output_and_main(self):
        previous = Path.cwd()
        with tempfile.TemporaryDirectory() as tmp:
            try:
                os.chdir(tmp)
                with patch("sys.stderr", new=io.StringIO()), patch("sys.stdout", new=io.StringIO()):
                    self.assertEqual(paired.main(["--out", "../evil"]), 2)
                    self.assertEqual(paired.main([]), 2)
                    for root in paired.ROOTS.values():
                        folder = Path(root, "zig-out", "bin")
                        folder.mkdir(parents=True)
                        for binary in paired.BINARIES:
                            target = folder / binary
                            target.touch()
                            target.chmod(0o700)
                    paired.verify_layout()
                    target = Path("base/zig-out/bin/bench")
                    target.unlink()
                    target.symlink_to(Path("candidate/zig-out/bin/bench").resolve())
                    self.assertRaises(ValueError, paired.verify_layout)
                    target.unlink()
                    target.touch()
                    target.chmod(0o700)
                    Path("secret").write_text("unchanged")
                    Path("paired.json").symlink_to("secret")
                    self.assertEqual(paired.main([]), 2)
                    self.assertEqual(Path("secret").read_text(), "unchanged")
                    Path("paired.json").unlink()

                    def fake(case, variant, ri):
                        return dict(case=case[0], variant=variant, round=ri, rc=0, wall_ns=1)
                    with patch.object(paired, "run_case", side_effect=fake):
                        self.assertEqual(paired.main([]), 0)
                    rows = json.loads(Path("paired.json").read_text())
                    self.assertEqual(len(rows), 162)
                    archived = json.loads((ROOT / "bench/results/bulk-range-20261226/paired.json").read_text())
                    keys = ("case", "round", "variant")
                    self.assertEqual([tuple(row[k] for k in keys) for row in rows],
                                     [tuple(row[k] for k in keys) for row in archived])
                    self.assertEqual(paired.main([]), 2)
            finally:
                os.chdir(previous)

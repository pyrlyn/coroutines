"""Reproduce the historical bulk-range paired experiment on Linux.

Run from a trusted scratch directory containing two real worktrees named
base and candidate. Only the fixed benchmark suite below is executed.
The new paired.json is created exclusively in that directory.
"""
from __future__ import annotations

import json
import math
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time

# Snapshot the documented historical cases rather than execute commands
# supplied by an external report, manifest, or command-line argument.
CASES = (
    ('sm-switch', 'bench', ('sm-switch',)),
    ('sm-parallel-small', 'bench', ('sm-parallel', 't=10000')),
    ('sm-parallel-large', 'bench', ('sm-parallel', 't=100000')),
    ('sm-1thread-small', 'bench', ('sm-1thread', 't=10000')),
    ('sm-1thread-large', 'bench', ('sm-1thread', 't=100000')),
    ('io-group-small', 'bench', ('io-group', 't=10000')),
    ('io-group-large', 'bench', ('io-group', 't=100000')),
    ('ev-switch', 'bench', ('ev-switch',)),
    ('ev-group-small', 'bench', ('ev-group', 't=1000')),
    ('rt-switch-ct-small', 'bench-rt', ('ct', 'switch', '0', '2000000')),
    ('rt-switch-ct-large', 'bench-rt', ('ct', 'switch', '0', '20000000')),
    ('rt-joinone-ct-small', 'bench-rt', ('ct', 'joinone', '0', '20000')),
    ('rt-joinone-ct-large', 'bench-rt', ('ct', 'joinone', '0', '200000')),
    ('rt-spawn-ct-small', 'bench-rt', ('ct', 'spawn', '0', '50000')),
    ('rt-spawn-ct-large', 'bench-rt', ('ct', 'spawn', '0', '1000000')),
    ('rt-spawn-mt-small', 'bench-rt', ('mt', 'spawn', '0', '50000')),
    ('rt-spawn-mt-large', 'bench-rt', ('mt', 'spawn', '0', '1000000')),
    ('rt-pingpong-ct-small', 'bench-rt', ('ct', 'pingpong', '0', '10000')),
    ('rt-pingpong-ct-large', 'bench-rt', ('ct', 'pingpong', '0', '100000')),
    ('rt-fanin-ct-small', 'bench-rt', ('ct', 'fanin', '0', '20000')),
    ('rt-fanin-ct-large', 'bench-rt', ('ct', 'fanin', '0', '200000')),
    ('mem-idle-ct', 'bench-mem', ('idle', '0')),
    ('mem-idle-mt4', 'bench-mem', ('idle', '4')),
    ('mem-parked-never-small', 'bench-mem', ('never', '1000')),
    ('mem-parked-never-large', 'bench-mem', ('never', '10000')),
    ('mem-parked-sem-large', 'bench-mem', ('sem', '10000')),
    ('sm-repeat', 'bench', ('sm-repeat', 't=1000')),
)
# Freeze the exact original pair ordering (first variant per round) so
# reproductions do not depend on the Python PRNG implementation.
# B = base first; R = candidate first.
FIRST_VARIANTS = (
    "RRB", "BBR", "RRB", "RBB", "BRB", "RRR", "RBR", "RRR", "RRB",
    "RRR", "RRR", "BRR", "BBR", "RBR", "RBB", "BBB", "RRB", "RBR",
    "BBR", "BRR", "BRB", "RRB", "RBB", "BRB", "RRR", "RBR", "RBR",
)
PAIR_ORDER = {"B": ("base", "repo"), "R": ("repo", "base")}
ROOTS = {"base": "base", "repo": "candidate"}
BINARIES = ("bench", "bench-rt", "bench-mem")
FIELDS = ("wall_ns", "rss_kib", "ns_op", "bytes_op")


def verify_layout() -> None:
    """Reject symlink escapes and require built local executable artifacts."""
    for root in ROOTS.values():
        for binary in BINARIES:
            path = Path(root, "zig-out", "bin", binary)
            if any(part.is_symlink() for part in (path, *path.parents)):
                raise ValueError(f"symlink in benchmark path: {path}")
            if not path.is_file() or not os.access(path, os.X_OK):
                raise ValueError(f"missing benchmark executable: {path}")


def command(variant: str, case: tuple) -> list[str]:
    if variant not in ROOTS or case not in CASES:
        raise ValueError("unknown benchmark variant or case")
    _, binary, args = case
    # These values originate solely in the allowlisted constants above.
    return ["/usr/bin/timeout", "--kill-after=2", "45", "/usr/bin/taskset", "-c", "2-6",
            f"{ROOTS[variant]}/zig-out/bin/{binary}",
            *(("variant",) if binary == "bench" else ()), *args]


def decimal(token: str) -> bool:
    # No regex; accept exactly the unsigned decimal forms emitted by benchmarks.
    parts = token.split(".")
    return len(parts) <= 2 and all(part.isascii() and part.isdigit() for part in parts)


def parse_metrics(binary: str, output: str) -> dict:
    for line in output.splitlines():
        tokens = line.split()
        if not tokens:
            continue
        name, *values = tokens
        try:
            if binary == "bench":
                if len(values) != 20 or not all(v.isascii() and v.isdigit() for v in values):
                    continue
                x = list(map(int, values))
                if not x[0]:
                    continue
                return dict(ns_op=x[1]/x[0], allocs_op=x[2]/x[0], bytes_op=x[3]/x[0],
                            internal_rss_kib=x[8], check=x[7])
            if binary == "bench-rt":
                if "_rt_" not in name or len(values) != 3:
                    continue
            elif binary == "bench-mem":
                if len(values) != 2:
                    continue
            else:
                raise ValueError("unknown benchmark binary")
            if not all(decimal(v) for v in values):
                continue
            nums = list(map(float, values))
            if not all(math.isfinite(v) for v in nums):
                continue
            if binary == "bench-rt":
                return dict(ns_op=nums[0], allocs_op=nums[1], bytes_op=nums[2])
            return dict(bytes_op=nums[0], ns_op=nums[1])
        except (ValueError, OverflowError):
            continue
    return {}


def run_case(case: tuple, variant: str, round_index: int) -> dict:
    name, binary, _ = case
    cmd = command(variant, case)
    with tempfile.TemporaryFile() as f:
        start = time.perf_counter_ns()
        proc = subprocess.Popen(cmd, stdout=f, stderr=f, shell=False)
        _, status, usage = os.wait4(proc.pid, 0)
        elapsed = time.perf_counter_ns() - start
        rc = os.waitstatus_to_exitcode(status)
        proc.returncode = rc
        f.seek(0)
        output = f.read().decode(errors="replace")
    row = dict(case=name, round=round_index, variant=variant, wall_ns=elapsed,
               rss_kib=usage.ru_maxrss, rc=rc, out=output)
    if rc == 0:
        row.update(parse_metrics(binary, output))
    return row


def summarize(rows: list[dict]) -> dict:
    result = {}
    for field in FIELDS:
        ratios = []
        for ri in range(3):
            pair = {r["variant"]: r for r in rows if r["round"] == ri}
            if (len(pair) == 2 and all(v["rc"] == 0 and field in v for v in pair.values())
                    and pair["base"][field] != 0):
                ratios.append(pair["repo"][field]/pair["base"][field])
        if ratios:
            result[field] = round(statistics.median(ratios), 4)
    return result


def main(argv: list[str] | None = None) -> int:
    if argv is None:
        argv = sys.argv[1:]
    if argv:
        print("usage: python3 /path/to/bench/zbmk/paired.py (from experiment directory)", file=sys.stderr)
        return 2
    try:
        verify_layout()
        # No path supplied by the caller, and exclusive creation also rejects
        # existing files and symlinks. Keep the opened descriptor for all writes.
        with open("paired.json", "x", encoding="utf-8") as output:
            rows = []
            for case, first_variants in zip(CASES, FIRST_VARIANTS, strict=True):
                case_rows = []
                for ri, first in enumerate(first_variants):
                    for variant in PAIR_ORDER[first]:
                        row = run_case(case, variant, ri)
                        case_rows.append(row)
                        rows.append(row)
                        output.seek(0)
                        json.dump(rows, output, indent=2)
                        output.truncate()
                        output.flush()
                print(case[0], summarize(case_rows), "RCs", [r["rc"] for r in case_rows], flush=True)
    except (OSError, ValueError) as exc:
        print(exc, file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

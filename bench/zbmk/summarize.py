#!/usr/bin/env python3
"""Turn a zbmk JSON report into a markdown table, and capture allocation counts.

zbmk records wall time, CPU and peak RSS. The spindle binaries also print
internal ns/op and allocator counts (stdout for `bench variant`, stderr for
`bench-rt` / `bench-mem`). One extra run per case collects those.
"""
from __future__ import annotations

import json
import subprocess
import sys
import tomllib
from pathlib import Path

# Repository root (bench/zbmk/summarize.py → spindle/). CLI paths must stay here.
_REPO = Path(__file__).resolve().parents[2]


def parse_internal(stdout: str, stderr: str) -> dict[str, float | int]:
    text = (stdout or "") + "\n" + (stderr or "")
    out: dict[str, float | int] = {}
    for line in text.splitlines():
        parts = line.strip().split()
        if len(parts) < 2:
            continue
        # bench-mem: name bytes ns
        # bench-rt:  name ns_per_op allocs_per_op bytes_per_op
        # bench variant: name ops ns allocs alloc_bytes ...
        try:
            nums = [float(x) for x in parts[1:]]
        except ValueError:
            continue
        if len(nums) >= 19:
            ops, ns, allocs, alloc_bytes = nums[0], nums[1], nums[2], nums[3]
            out["internal_ns"] = ns
            out["ops"] = ops
            out["allocs"] = allocs
            out["alloc_bytes"] = alloc_bytes
            out["ns_per_op"] = ns / ops if ops else 0.0
        elif len(nums) >= 3 and "." in parts[2]:
            out["ns_per_op"] = nums[0]
            out["allocs_per_op"] = nums[1]
            out["bytes_per_op"] = nums[2]
        elif len(nums) >= 2:
            out["rss_bytes"] = nums[0]
            out["internal_ns"] = nums[1]
    return out


def capture_internal(command: list[str]) -> dict[str, float | int]:
    try:
        proc = subprocess.run(
            command,
            check=False,
            capture_output=True,
            text=True,
            timeout=180,
        )
    except (subprocess.TimeoutExpired, FileNotFoundError) as exc:
        return {"error": str(exc)}
    parsed = parse_internal(proc.stdout, proc.stderr)
    if proc.returncode != 0:
        parsed["exit"] = proc.returncode
    return parsed


def fmt_ns(ns: float) -> str:
    if ns >= 1e9:
        return f"{ns / 1e9:.3f} s"
    if ns >= 1e6:
        return f"{ns / 1e6:.3f} ms"
    if ns >= 1e3:
        return f"{ns / 1e3:.3f} µs"
    return f"{ns:.1f} ns"


def fmt_bytes(n: float) -> str:
    if n >= 1 << 30:
        return f"{n / (1 << 30):.3f} GiB"
    if n >= 1 << 20:
        return f"{n / (1 << 20):.3f} MiB"
    if n >= 1 << 10:
        return f"{n / (1 << 10):.1f} KiB"
    return f"{int(n)} B"


def bounded_path(raw: str) -> Path:
    """Resolve a relative path inside the repository; reject absolute/`..` input."""
    if not raw or "\x00" in raw:
        raise ValueError(f"invalid path {raw!r}")
    given = Path(raw)
    if given.is_absolute() or any(part == ".." for part in given.parts):
        raise ValueError(f"path must be relative and stay in the repository: {raw!r}")
    resolved = (_REPO / given).resolve()
    if not resolved.is_relative_to(_REPO):
        raise ValueError(f"path escapes the repository: {raw!r}")
    return resolved


def known_commands() -> dict[tuple[str, str], list[str]]:
    """Derive executable and bounded args from the repository-owned suite.

    JSON reports are data, never an authority to run an arbitrary command.
    """
    with (_REPO / "bench/zbmk/suite.toml").open("rb") as suite_file:
        suite = tomllib.load(suite_file)
    commands: dict[tuple[str, str], list[str]] = {}
    bin_root = (_REPO / "zig-out/bin").resolve()
    for case in suite["benchmarks"]:
        for runtime in case["runtimes"]:
            if runtime not in {"bench", "bench-rt", "bench-mem"}:
                continue
            executable = (bin_root / runtime).resolve()
            if not bin_root.is_relative_to(_REPO) or not executable.is_relative_to(bin_root):
                continue
            prefix = ["variant"] if runtime == "bench" else []
            commands[(case["name"], runtime)] = [str(executable), *prefix, *case["args"]]
    return commands


def capture_case(case: dict, commands: dict[tuple[str, str], list[str]]) -> dict:
    name, runtime = case.get("benchmark"), case.get("runtime")
    if not isinstance(name, str) or not isinstance(runtime, str):
        return {"error": "invalid benchmark/runtime name"}
    command = commands.get((name, runtime))
    reported = case.get("command")
    if case.get("status") != "ok" or command is None or not isinstance(reported, list):
        return {"error": "case is not a successful known suite workload"}
    if (
        not reported
        or not isinstance(reported[0], str)
        or Path(reported[0]).name != Path(command[0]).name
        or reported[1:] != command[1:]
    ):
        return {"error": "report command does not match the repository suite"}
    return capture_internal(command)


def main() -> int:
    if len(sys.argv) < 3:
        print("usage: summarize.py REPORT.json OUT.md", file=sys.stderr)
        return 2
    try:
        report_path = bounded_path(sys.argv[1])
        out_path = bounded_path(sys.argv[2])
    except ValueError as exc:
        print(exc, file=sys.stderr)
        return 2
    report = json.loads(report_path.read_text())
    host = report.get("host", {})
    suite = report.get("suite", {})
    rows: list[dict] = []
    commands = known_commands()
    for case in report.get("cases", []):
        metrics = case.get("metrics") or {}
        wall = (metrics.get("wall_ns") or {})
        rss = (metrics.get("peak_rss_bytes") or {})
        internal = capture_case(case, commands)
        rows.append(
            {
                "name": case.get("benchmark"),
                "status": case.get("status"),
                "ops": metrics.get("ops_per_run"),
                "wall_mean_ns": wall.get("mean"),
                "wall_p50_ns": wall.get("p50"),
                "throughput_per_s": metrics.get("throughput_per_s"),
                "rss_p50": rss.get("p50"),
                "rss_max": rss.get("max"),
                "cpu_pct": (metrics.get("cpu_percent") or {}).get("mean"),
                "internal": internal,
            }
        )

    lines = [
        f"# zbmk {suite.get('name', 'spindle')} ({report_path.parent.name})",
        "",
        f"- Suite: `{suite.get('path', '')}`",
        f"- Host: {host.get('os', '')} {host.get('arch', '')}, {host.get('cpu_brand', host.get('cpu', ''))}, "
        f"{host.get('logical_cores', host.get('logical_cpus', '?'))} logical CPUs, {host.get('total_memory_bytes', host.get('ram_bytes', 0)) / (1 << 20):.0f} MiB RAM",
        f"- zbmk: {report.get('zbmk', {}).get('version', '')}",
        f"- Date: unix ms {report.get('started_unix_ms', '')}–{report.get('finished_unix_ms', '')}",
        "",
        "Wall time, throughput and peak RSS are zbmk process measurements (median of measured runs).",
        "ns/op and allocs are from one extra run of the same command (the binary's timed region and counting allocator).",
        "",
        "| benchmark | status | ops | wall p50 | throughput | peak RSS p50 | peak RSS max | ns/op (internal) | allocs | alloc bytes |",
        "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|",
    ]
    for row in rows:
        inn = row["internal"]
        ns_op = inn.get("ns_per_op")
        allocs = inn.get("allocs", inn.get("allocs_per_op"))
        abytes = inn.get("alloc_bytes", inn.get("bytes_per_op"))
        rss_int = inn.get("rss_bytes")
        if allocs is None and rss_int is not None:
            allocs = "—"
            abytes = rss_int
        lines.append(
            "| {name} | {status} | {ops} | {wall} | {thr} | {rss50} | {rssmax} | {nsop} | {allocs} | {abytes} |".format(
                name=row["name"],
                status=row["status"],
                ops=row["ops"] or "—",
                wall=fmt_ns(row["wall_p50_ns"] or 0),
                thr=f"{row['throughput_per_s']:.3g}/s" if row["throughput_per_s"] else "—",
                rss50=fmt_bytes(row["rss_p50"] or 0),
                rssmax=fmt_bytes(row["rss_max"] or 0),
                nsop=f"{ns_op:.3f}" if isinstance(ns_op, (int, float)) else "—",
                allocs=allocs if allocs is not None else "—",
                abytes=fmt_bytes(abytes) if isinstance(abytes, (int, float)) else "—",
            )
        )
    lines.append("")
    sidecar = out_path.with_suffix(".internal.json")
    sidecar.write_text(json.dumps(rows, indent=2) + "\n")
    out_path.write_text("\n".join(lines) + "\n")
    print(f"wrote {out_path} and {sidecar}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())

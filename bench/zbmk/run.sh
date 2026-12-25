#!/usr/bin/env bash
# Build spindle bench binaries and run them through zbmk.
# Usage: bench/zbmk/run.sh [label] [zbmk-binary]
#   label: baseline | optimized | anything (default: a timestamp)
# zbmk must be on PATH, or pass its path as the second argument.
set -euo pipefail
cd "$(dirname "$0")/../.."
label=${1:-$(date -u +%Y%m%dT%H%MZ)}
zbmk=${2:-${ZBMK:-zbmk}}
export PATH="${HOME}/.local/zig:${PATH}"
zig build
mkdir -p "bench/results/zbmk-${label}"
out="bench/results/zbmk-${label}"
"$zbmk" run bench/zbmk/suite.toml -o "$out" --format json,html --quiet
json=$(ls -1t "$out"/spindle-*.json | head -1)
html=$(ls -1t "$out"/spindle-*.html | head -1)
mv "$json" "$out/report.json"
mv "$html" "$out/report.html"
python3 bench/zbmk/summarize.py "$out/report.json" "$out/summary.md"
echo "wrote $out/report.json $out/report.html $out/summary.md"

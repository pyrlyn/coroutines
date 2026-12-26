# Spindle checked bulk range experiment

- Baseline: `de138698c7643a2929a0b2c3f18b629d56794dac`.
- Candidate runtime commit: `559cbdb5078070f543469938198b9026fe3020af`; final docs commit `750fce8ff9431b381f48183533ed4f6c922aee27`.
- Linux cloud, Zig 0.17.1 ReleaseFast, direct build-exe matched root/module optimization and libc flags from build.zig. CPU affinity 2–6, three randomized paired invocations per case, fresh process, no warmup in this diagnostic runner. 27 cases (26 zbmk suite entries, plus sm-repeat t=1000), 162 invocations, 150 success. Timeout wrapper 45s; no timeouts. Evented fails with PermissionDenied on both variants.
- Ratios candidate/base, median of within-pair ratios; lower is better. Internal timings are measured by existing benchmarks. Wait4 peak RSS may contain runner pre-exec high-water mark; internal memory figures retained separately. 3 pairs not enough for a strict 5% performance gate under observed shared-cloud noise.

| case | ns/op ratio [min,max] | wall ratio | wait4 RSS ratio | reported B/op ratio | checks |
|---|---:|---:|---:|---:|---|
| sm-switch | 1.029 [0.524,1.038] | 0.602 | 1.000 | — | match |
| sm-parallel-small | 0.518 [0.488,0.898] | 0.780 | 1.000 | 1.000 | match |
| sm-parallel-large | 0.835 [0.571,1.482] | 0.816 | 1.000 | 1.000 | match |
| sm-1thread-small | 1.062 [0.880,1.302] | 1.356 | 1.000 | 1.000 | match |
| sm-1thread-large | 1.098 [1.032,1.168] | 1.067 | 1.000 | 1.000 | match |
| io-group-small | 0.927 [0.558,1.149] | 0.986 | 1.000 | 1.000 | match |
| io-group-large | 0.803 [0.780,0.947] | 0.805 | 1.000 | 1.000 | match |
| ev-switch | — | — | — | — | PermissionDenied (both) |
| ev-group-small | — | — | — | — | PermissionDenied (both) |
| rt-switch-ct-small | 1.762 [1.750,1.932] | 1.775 | 1.000 | 1.000 | success (no emitted checksum) |
| rt-switch-ct-large | 1.308 [0.925,1.322] | 1.273 | 1.000 | — | success (no emitted checksum) |
| rt-joinone-ct-small | 1.017 [0.760,1.313] | 0.962 | 1.000 | 1.000 | success (no emitted checksum) |
| rt-joinone-ct-large | 0.939 [0.782,1.196] | 0.971 | 1.000 | 1.000 | success (no emitted checksum) |
| rt-spawn-ct-small | 0.867 [0.728,1.306] | 0.925 | 1.000 | 1.000 | success (no emitted checksum) |
| rt-spawn-ct-large | 0.980 [0.710,1.012] | 0.987 | 1.000 | 1.000 | success (no emitted checksum) |
| rt-spawn-mt-small | 0.779 [0.411,2.138] | 0.992 | 1.000 | 1.143 | success (no emitted checksum) |
| rt-spawn-mt-large | 1.133 [0.883,2.035] | 1.211 | 0.991 | 1.000 | success (no emitted checksum) |
| rt-pingpong-ct-small | 0.873 [0.754,1.606] | 1.127 | 1.000 | 1.000 | success (no emitted checksum) |
| rt-pingpong-ct-large | 1.518 [1.034,1.846] | 1.332 | 1.000 | 1.000 | success (no emitted checksum) |
| rt-fanin-ct-small | 1.047 [0.852,1.594] | 0.968 | 1.000 | 1.000 | success (no emitted checksum) |
| rt-fanin-ct-large | 0.894 [0.801,1.255] | 0.859 | 1.000 | 1.000 | success (no emitted checksum) |
| mem-idle-ct | 0.856 [0.811,1.735] | 1.020 | 1.000 | 1.000 | success (no emitted checksum) |
| mem-idle-mt4 | 1.043 [0.875,14.168] | 1.129 | 1.000 | 1.000 | success (no emitted checksum) |
| mem-parked-never-small | 0.879 [0.609,0.997] | 0.995 | 1.000 | 1.000 | success (no emitted checksum) |
| mem-parked-never-large | 1.095 [1.053,1.335] | 0.924 | 1.000 | 1.000 | success (no emitted checksum) |
| mem-parked-sem-large | 0.715 [0.440,0.869] | 1.014 | 1.000 | 1.000 | success (no emitted checksum) |
| sm-repeat | 0.806 [0.536,1.396] | 0.806 | 1.000 | 1.000 | match |

All emitted checksum values match for successful bench cases. Existing Pool path sm-repeat median .8061 ns/op; pair ratios 1.396/.536/.806: noisy, no verified performance change. Legacy runtime and memory benchmark ELF .text hashes match exactly between builds (rt 9943252663e0ddb64732d3af06250e0ade9ef7ca1ee59e8a983455cd3c043213; mem 2f963e6486f5f8c037147fc27cebe7e3bf385b11bc54b5ab2c9b1e2a0e2a1877, readelf -x .text output SHA256). Major timing differences in unchanged code confirm noise, not a proven regression or speedup.

## New bulk API microprobe
4 rounds rotated ordering; 4 workers; small 8 items, grain 1, 20k dispatches/variant; large 2048 items, grain 256, 5k dispatches/variant. Every item incremented exactly once per batch; all checksums passed.

| items | legacy ns/batch median | forced parallel bulk | adaptive bulk |
|---|---:|---:|---:|
|8|1626.5|1434.5|111.5|
|2048|1314|2342.5|654|

For 2048, forced/adaptive execute the same parallel path, yet medians differ substantially. Do not claim parallel improvement. The small inline path avoids publication/wakes; 14.6x median in synthetic tiny workload, not a general runtime speedup. Raw output probe.log.

## Functional
Targeted state-machine tests 16/16 success. Full build test initial invocation timeout (180s, no summary); direct candidate evented 8 pass/13 fail PermissionDenied. Baseline direct comparison and direct-root results pending; append when complete.

Final direct root: exact baseline 80 passed/13 failed of 93; candidate 83 passed/13 failed of 96. Explicit filtered evented baseline and candidate 8 passed/13 failed each. All 13 failing test names and errors matched exactly across both revisions and both direct/filtered suites (PermissionDenied in io_uring). No added failures; all non-evented tests pass, but full hosted/native evented acceptance remains outstanding.

## Reproduce

Raw paired records: [paired.json](bulk-range-20261226/paired.json);
[microprobe output](bulk-range-20261226/probe.log). The portable
[paired runner](../zbmk/paired.py) uses a fixed snapshot of the 27 historical
cases and the exact original recorded pair order (originally shuffled with
seed 20261226, now frozen explicitly so reproduction is independent of Python
PRNG behavior). Build the three ReleaseFast binaries from the exact revisions above
in separate worktrees named `base` and `candidate` under one trusted scratch
directory. Run the paired experiment from that directory on Linux with CPUs
2–6 available. It creates a new `paired.json` exclusively (existing files and
symlinks are rejected):

    cd "$EXPERIMENT_DIR"
    python3 candidate/bench/zbmk/paired.py
    cd candidate
    zig build-exe -O ReleaseFast -lc --dep state_machine -Mroot=bench/results/bulk-range-20261226/probe.zig -Mstate_machine=src/state_machine.zig -femit-bin=/tmp/spindle-bulk-probe
    taskset -c 2-6 /tmp/spindle-bulk-probe

Run without another benchmark on the host. Evented support must be verified
on native runners with the required kernel support; no 5% gate is certified
by this exploratory cloud sample.

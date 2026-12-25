# Spindle #38: safe default, paired Linux measurements

Baseline `296ea72b7a8c`; initial PR `be349cf181ad`; corrected runtime diff SHA-256 `ab767ff15bd52516e81e2a6da69e5202a3126309f45691d5fae3cb7b5867baff`.

## Acceptance criteria

Correctness, thread ownership, memory safety, and avoiding library-created deadlocks are mandatory. Prioritize multi-thread spawn, fan-in and parked memory; latency metrics matter, but do not require 2× for every workload. A small secondary trade-off can be considered only after repeated measurements and a meaningful higher-priority benefit. No workload or denominator substitution.

Host: AMD EPYC 9V45 96-Core Processor, Linux x86_64, Zig 0.17.1; affinity CT CPU 2 and MT CPUs 2–5 with 4 explicitly configured workers. Fifteen randomized triplets per workload, same invocation for internal ns/op and process wall. This is a controlled diagnostic using the zbmk suite's original large workload sizes, not an imported zbmk report. Shared VM scheduling remains a source of variation.

| workload | main ns/op | initial PR ns/op | corrected ns/op | paired main/corrected ns/op (95% bootstrap interval) | paired main/corrected wall |
|---|---:|---:|---:|---:|---:|
| spawn_mt | 246.41 | 93.88 | 155.57 | 1.35× (1.17–1.94) | 1.38× (0.91–2.51) |
| pingpong_ct | 85.75 | 55.54 | 88.46 | 1.10× (1.00–1.24) | 1.08× (0.88–1.15) |
| fanin_ct | 310.43 | 102.57 | 130.87 | 2.66× (1.84–3.11) | 1.99× (1.61–2.48) |
| spawn_ct | 155.91 | 66.80 | 173.34 | 0.96× (0.79–1.16) | 1.02× (0.89–1.25) |
| switch_ct | 41.15 | 24.42 | 21.48 | 1.88× (1.60–2.08) | 1.86× (1.60–2.03) |
| joinone_ct | 97.54 | 47.30 | 88.96 | 1.02× (0.99–1.19) | 1.11× (0.97–1.18) |

Ratios above are medians of within-round ratios, not ratios of independently sampled medians. Intervals crossing 1.0 are inconclusive, not evidence of a guaranteed zero regression. Fan-in wall includes the original post-measurement drain; internal ns/op excludes it.

## Priority assessment and explicit trade-offs

- High priority: multi-thread spawn improves internal time 1.35× and peak RSS about 2.04×; fan-in improves internal time 2.66× and wall 1.99×. A prior paired v5 diagnostic independently measured 1.31× and 2.41× internal respectively. These are the wins to preserve.
- Latency: switch improves 1.88× and ping-pong 1.10×; join-one is approximately flat to modestly improved. A prior v5 diagnostic measured 2.04×, 1.03×, and 1.05× internal respectively. Wall-time intervals for ping-pong and join-one include no change.
- Secondary compromise: current-thread spawn has a 0.96× internal speed ratio (about 3.8% more time/op by the paired median), wall 1.02× and peak RSS about 1.78× lower. The earlier v5 diagnostic showed 1.10× internal improvement. The final interval crosses both improvement and regression: no reliable slowdown established. This is the one small potential compromise for substantial memory and correctness benefit, not evidence of a blanket no-regression claim.
- Compared with the initial PR, removing implicit eager polling and unsafe lock elision gives up some speed; do not restore those behaviors just to hit 2×. Explicit local channels check thread and runtime generation, while ordinary MPMC restores synchronization. Correct joins wait for worker-reference completion, no scheduler-task `blockOn` or `tryDeinit`, no self-join, no inline child reentry. Default evented stack capacity is preserved; compact is explicit. Arbitrary dependency cycles in user tasks remain possible; deadline APIs bound relevant waits, and explicit unsafe raw-pointer manipulation is outside the supported API.
- No alteration of state-machine workload or process launch overhead to manufacture a speedup. There is no evidence that every workload achieves 2×.

## Memory and explicit APIs

| workload | main | initial PR | corrected |
|---|---:|---:|---:|
| parked never, median RSS bytes/task | 64 | 38 | 30 |
| parked sem, median RSS bytes/task | 64 | 47 | 54 |
| spawn_mt, peak RSS MiB median | 70.64 | 32.02 | 34.60 |
| spawn_ct, peak RSS MiB median | 69.76 | 31.64 | 39.25 |

Checked opt-in CompactSemaphore: 38 RSS B/task (same 10,000-task workload), compared separately with the unrestricted semaphore. Compact waiter remains 8 B; default waiter is 16 B to support large frames safely. Tiny frame class is 24 B; actual RSS includes queue and allocator overhead. Small-workload wait4 peak RSS is floor-limited; use the parked incremental and large spawn metrics instead.

| opt-in case | corrected MPMC ns/op | LocalChannel ns/op | paired MPMC/local ns/op |
|---|---:|---:|---:|
| pingpong | 108.25 | 86.00 | 1.29× (1.02–1.40) |
| fanin | 119.91 | 101.18 | 1.10× (0.97–1.53) |

The local APIs are explicit variants and do not replace the original MPMC benchmark. The small evented stack is opt-in; default capacity remains 60 MiB. Real evented backend execution is left to native CI (this Linux sandbox denies io_uring), so the former compact-stack alloc ratio is historical, not a new default measurement.

Method: build the common initial-PR `bench/rt.zig` harness against each checkout with Zig 0.17.1; run `taskset -c 2-5 bench-rt mt spawn 4 1000000`, and use CPU 2 for the original current-thread large `pingpong`, `fanin`, `spawn`, `switch`, `joinone` workloads. For opt-in modes use the corrected `bench-rt ct pinglocal 0 100000`, `faninlocal 0 200000` and `bench-mem compact-sem 10000`. Preserve the original `zbmk-baseline` and `zbmk-optimized` historical reports. Raw paired results and previous diagnostic series: [`zbmk-corrected-paired.json`](zbmk-corrected-paired.json).

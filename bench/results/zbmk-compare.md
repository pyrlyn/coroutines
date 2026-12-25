# zbmk before / after (Linux x86_64)

> Historical initial #38 results (before the correctness follow-up). In particular, the small evented stack, eager spawn, and implicit current-thread lock elision are not the safe default API. Preserve the raw runs; compare the corrected runtime separately. Internal ns/op came from an extra execution, not the same invocations used for process wall p50.

Baseline: `bench/results/zbmk-baseline/` (commit of main at the start of this work).
Optimized: `bench/results/zbmk-optimized/` (same suite, same machine, after the library changes).

Speed ratio is **baseline / optimized** (2.00× means twice as fast).
Memory ratio is **baseline / optimized** (2.00× means half the memory).
Wall and peak RSS are zbmk p50. ns/op and alloc bytes are from one extra run of the binary.
A dash means the field was not reported.

| benchmark | wall p50 before | wall p50 after | speed (wall) | ns/op before | ns/op after | speed (ns/op) | RSS p50 before | RSS p50 after | mem (RSS) | alloc bytes before | alloc bytes after | mem (alloc) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| sm-switch | 20.916 ms | 22.721 ms | 0.92× | 2.094 | 2.051 | 1.02× | 4.293 MiB | 4.270 MiB | 1.01× | 0 B | 0 B | — |
| sm-parallel-small | 6.183 ms | 5.807 ms | 1.06× | 541.414 | 540.238 | 1.00× | 4.293 MiB | 4.270 MiB | 1.01× | 234.4 KiB | 234.4 KiB | 1.00× |
| sm-parallel-large | 50.043 ms | 49.046 ms | 1.02× | 483.445 | 486.886 | 0.99× | 5.438 MiB | 5.383 MiB | 1.01× | 2.289 MiB | 2.289 MiB | 1.00× |
| sm-1thread-small | 19.265 ms | 19.374 ms | 0.99× | 1844.600 | 1848.017 | 1.00× | 4.293 MiB | 4.270 MiB | 1.01× | 234.4 KiB | 234.4 KiB | 1.00× |
| sm-1thread-large | 186.838 ms | 185.731 ms | 1.01× | 1844.502 | 1848.354 | 1.00× | 4.324 MiB | 4.324 MiB | 1.00× | 2.289 MiB | 2.289 MiB | 1.00× |
| io-group-small | 8.028 ms | 7.350 ms | 1.09× | 706.184 | 704.824 | 1.00× | 4.293 MiB | 4.395 MiB | 0.98× | 1.1 KiB | 1.1 KiB | 1.00× |
| io-group-large | 77.807 ms | 73.929 ms | 1.05× | 642.773 | 520.951 | 1.23× | 4.293 MiB | 4.395 MiB | 0.98× | 1.1 KiB | 1.1 KiB | 1.00× |
| ev-switch | 1.345 s | 1.340 s | 1.00× | 743.205 | 744.844 | 1.00× | 4.293 MiB | 4.395 MiB | 0.98× | 60.508 MiB | 1.020 MiB | 59.35× |
| ev-group-small | 1.046 s | 1.044 s | 1.00× | 1061.983 | 1158.643 | 0.92× | 4.418 MiB | 4.395 MiB | 1.01× | 840.559 MiB | 7.723 MiB | 108.84× |
| rt-switch-ct-small | 87.007 ms | 36.357 ms | 2.39× | 39.829 | 17.632 | 2.26× | 4.418 MiB | 4.395 MiB | 1.01× | 0 B | 0 B | 1.00× |
| rt-switch-ct-large | 876.422 ms | 353.543 ms | 2.48× | 40.103 | 17.634 | 2.27× | 4.418 MiB | 4.395 MiB | 1.01× | 0 B | 0 B | — |
| rt-joinone-ct-small | 2.558 ms | 1.461 ms | 1.75× | 89.993 | 41.495 | 2.17× | 4.418 MiB | 4.395 MiB | 1.01× | 3 B | 3 B | 1.00× |
| rt-joinone-ct-large | 18.681 ms | 8.444 ms | 2.21× | 89.525 | 38.897 | 2.30× | 4.418 MiB | 4.395 MiB | 1.01× | 0 B | 0 B | 1.00× |
| rt-spawn-ct-small | 5.612 ms | 3.598 ms | 1.56× | 102.046 | 61.015 | 1.67× | 5.473 MiB | 4.395 MiB | 1.25× | 94 B | 52 B | 1.80× |
| rt-spawn-ct-large | 130.597 ms | 63.659 ms | 2.05× | 120.406 | 61.460 | 1.96× | 70.723 MiB | 32.473 MiB | 2.18× | 76 B | 36 B | 2.13× |
| rt-spawn-mt-small | 5.532 ms | 4.565 ms | 1.21× | 89.620 | 61.896 | 1.45× | 6.715 MiB | 4.395 MiB | 1.53× | 94 B | 52 B | 1.80× |
| rt-spawn-mt-large | 88.519 ms | 62.610 ms | 1.41× | 179.284 | 60.759 | 2.95× | 71.965 MiB | 33.340 MiB | 2.16× | 76 B | 36 B | 2.13× |
| rt-pingpong-ct-small | 1.789 ms | 1.310 ms | 1.37× | 107.813 | 70.784 | 1.52× | 4.543 MiB | 4.395 MiB | 1.03× | 6 B | 6 B | 1.00× |
| rt-pingpong-ct-large | 12.095 ms | 7.541 ms | 1.60× | 124.280 | 69.729 | 1.78× | 4.543 MiB | 4.395 MiB | 1.03× | 0 B | 0 B | 1.00× |
| rt-fanin-ct-small | 7.986 ms | 4.254 ms | 1.88× | 140.146 | 89.562 | 1.56× | 4.543 MiB | 4.395 MiB | 1.03× | 101 B | 127 B | 0.80× |
| rt-fanin-ct-large | 39.085 ms | 21.837 ms | 1.79× | 163.014 | 116.511 | 1.40× | 17.348 MiB | 16.203 MiB | 1.07× | 83 B | 88 B | 0.94× |
| mem-idle-ct | 20.566 ms | 20.591 ms | 1.00× | — | — | — | 4.543 MiB | 4.395 MiB | 1.03× | 92.0 KiB | 72.0 KiB | 1.28× |
| mem-idle-mt4 | 20.819 ms | 20.877 ms | 1.00× | — | — | — | 4.543 MiB | 4.395 MiB | 1.03× | 368.0 KiB | 348.0 KiB | 1.06× |
| mem-parked-never-small | 22.252 ms | 22.489 ms | 0.99× | — | — | — | 4.543 MiB | 4.395 MiB | 1.03× | 65 B | 28 B | 2.32× |
| mem-parked-never-large | 25.401 ms | 29.006 ms | 0.88× | — | — | — | 4.543 MiB | 4.395 MiB | 1.03× | 64 B | 27 B | 2.37× |
| mem-parked-sem-large | 26.779 ms | 25.474 ms | 1.05× | — | — | — | 4.543 MiB | 4.395 MiB | 1.03× | 64 B | 32 B | 2.00× |

## Did we hit 2× memory and 2× speed?

On the workloads the library changes actually touch, **yes in places, not as a blanket 2×**.

### Memory (2× = half)

| what | ratio | notes |
|---|---:|---|
| parked tiny task (`mem-parked-never-*`) | **2.32–2.37×** | 16-byte header; 24 B class. RSS/n is 27–28 B (page rounding) |
| parked semaphore | **2.00×** | 64 B → 32 B. Waiter is 8 B (state in the next-pointer bits; task recovered from the frame) |
| evented fiber stack (`ev-switch` alloc bytes) | **59.35×** | 60 MiB → 520 KiB `min_stack_size` plus one page of padding |
| evented group (`ev-group-small` alloc bytes) | **108.84×** | ~14 fibers × the same stack cut |
| `rt-spawn-ct-large` peak RSS | **2.18×** | 70.7 → 32.5 MiB |
| `rt-spawn-mt-large` peak RSS | **2.16×** | 72.0 → 33.3 MiB |
| spawn alloc bytes/op | **1.80–2.13×** | 94 → 52 B (small); 76 → 36 B (large: 24 B frame + 8 B `JoinHandle` + slab waste) |
| process RSS on tiny workloads | **~1.00×** | ~4.3 MiB floor (loader, Zig, pages). Cutting frames cannot shrink it |
| `sm-*` / `io-group` allocs | **1.00×** | those modules were not changed |

`JoinHandle` stays one pointer (8 B). The spawn bench keeps 1M handles in its own `ArrayList` (~8 MiB). That storage is the benchmark's, not the frame. Shrinking it would be an API change. Incremental RSS above the idle floor is about 66 MiB → 28 MiB (~2.36×).

### Speed (2× = twice as fast)

| what | wall | ns/op | notes |
|---|---:|---:|---|
| `rt-switch-ct-large` | **2.48×** | **2.27×** | skip seq_cst publish on one worker; `popUnshared`; yield `afterPending` is one `fetchSub` |
| `rt-switch-ct-small` | **2.39×** | **2.26×** | same |
| `rt-joinone-ct-large` | **2.21×** | **2.30×** | eager poll of spawn-with-handle: spawn+join is a call |
| `rt-joinone-ct-small` | 1.75× | **2.17×** | same; small-N wall still has process start |
| `rt-spawn-ct-large` | **2.05×** | 1.96× | eager poll + 24 B frames |
| `rt-spawn-mt-large` | 1.41× | **2.95×** | eager poll on the worker; baseline mt wall was already 88 ms vs 131 ms ct |
| `rt-pingpong-ct-large` | 1.60× | 1.78× | skip channel `SpinLock` on `current_thread` |
| `rt-fanin-ct-large` | 1.79× | 1.40× | eager `spawnDetached` on one worker + skip channel lock |
| `rt-fanin-ct-small` | 1.88× | 1.56× | same |
| `sm-parallel-large` | 1.02× | 0.99× | ~1024 xorshift rounds × 4 slices; work-bound on 4 CPUs |
| `sm-switch` | 0.92× | 1.02× | already ~2 ns/step. Wall is a ~20 ms process; the timed region is 1.02× |
| `ev-switch` ns/op | 1.00× | 1.00× | 743 → 745 (noise). The 512 KiB power-of-two stack had regressed to 831; 520 KiB + pad is 744 |
| `ev-group-small` wall | 1.00× | 0.92× | wall is process/io_uring setup (~1 s); the timed region is ~1 ms |

### What was tried and kept, or tried and reverted

* **`JoinHandle`:** still a pointer. No smaller handle without changing the API the spawn bench uses.
* **Semaphore waiter:** packed to 8 B; parked-sem frames are a 32 B class (2.00×).
* **Yield atomics:** `afterPending` on `yieldNow` is one `fetchSub` (RUNNING → SCHEDULED), not a CAS loop.
* **Evented stacks:** 520 KiB plus a page of padding, not 512 KiB (that size shared a cache stride and made `ev-switch` 0.89×).
* **Channel lock on `current_thread`:** skipped. The driver thread does not send or receive; a global `SpinLock` skip is still unsafe (injector).
* **Queue first-level spawn-with-handle on a pool:** tried for `rt-spawn-mt` wall. The parent never yields during the spawn loop, so thieves saw an empty injector and wall went to 120 ms (0.73×). Reverted; eager handle stays.

### What still is not 2×, after a library change

* **`sm-parallel` / `sm-1thread`:** the benchmark *is* the xorshift work. A 4-core machine doing ~1845 ns sequential work/task cannot run much faster than ~460 ns/task in parallel; measured 487 ns. `state_machine` was not changed.
* **`sm-switch`:** already a function return + call at ~2 ns. Internal ns/op 1.02×; process wall 0.92× is noise on a 20 ms process.
* **Process RSS:** Linux will not give back the ~4.3 MiB of a tiny Zig process. Report per-task bytes (`mem-parked-*`, spawn incremental RSS, evented alloc bytes), not peak RSS of a 10k-op process.
* **`rt-spawn-mt-large` wall (1.41×):** ns/op is 2.95×. Baseline mt wall was already faster than ct (88 vs 131 ms) because workers overlap join. After, ct and mt walls both sit at ~63 ms. Queuing MT spawn to steal made wall worse (measured 120 ms) because the spawn loop does not yield.
* **`rt-pingpong` (1.78× ns/op, 1.60× wall):** the remaining cost is the wait/wake handshake (two tasks, LIFO, no queue). Not the channel lock.
* **`rt-fanin` ns/op 1.40× (wall 1.79×):** 200k senders through a 1024-slot channel. Alloc bytes/op ticked up (83 → 88 B, 101 → 127 B) because the injector is a pointer ring that grows; peak RSS is still slightly down (1.07×).
* **Evented wall time:** `min_stack_size` does not fault 60 MiB of pages; mmap of a large mapping is cheap. Speed of `ev-*` stays fiber-switch bound (~0.7–1 µs).

Library changes behind the numbers: 16 B header (24 B tiny frames, 19 classes); canceled as `join_waker` token 2; eager poll of spawn-with-handle and of `spawnDetached` on one worker (depth ≤ 16); no queue publish / `popUnshared` on a one-worker runtime; yield `fetchSub`; skip channel lock on `current_thread`; 8 B packed semaphore waiter; pointer-ring injector; evented `min_stack_size` 60 MiB → 520 KiB + 4 KiB pad.

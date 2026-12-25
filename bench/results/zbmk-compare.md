# zbmk before / after (Linux x86_64)

Baseline: `bench/results/zbmk-baseline/` (commit of main at the start of this work).
Optimized: `bench/results/zbmk-optimized/` (same suite, same machine, after the library changes).

Speed ratio is **baseline / optimized** (2.00× means twice as fast).
Memory ratio is **baseline / optimized** (2.00× means half the memory).
Wall and peak RSS are zbmk p50. ns/op and alloc bytes are from one extra run of the binary.
A dash means the field was not reported.

| benchmark | wall p50 before | wall p50 after | speed (wall) | ns/op before | ns/op after | speed (ns/op) | RSS p50 before | RSS p50 after | mem (RSS) | alloc bytes before | alloc bytes after | mem (alloc) |
|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|
| sm-switch | 20.916 ms | 22.300 ms | 0.94× | 2.094 | 2.165 | 0.97× | 4.293 MiB | 4.250 MiB | 1.01× | 0 B | 0 B | — |
| sm-parallel-small | 6.183 ms | 6.190 ms | 1.00× | 541.414 | 526.965 | 1.03× | 4.293 MiB | 4.250 MiB | 1.01× | 234.4 KiB | 234.4 KiB | 1.00× |
| sm-parallel-large | 50.043 ms | 50.790 ms | 0.99× | 483.445 | 486.417 | 0.99× | 5.438 MiB | 5.383 MiB | 1.01× | 2.289 MiB | 2.289 MiB | 1.00× |
| sm-1thread-small | 19.265 ms | 19.217 ms | 1.00× | 1844.600 | 1844.858 | 1.00× | 4.293 MiB | 4.250 MiB | 1.01× | 234.4 KiB | 234.4 KiB | 1.00× |
| sm-1thread-large | 186.838 ms | 186.111 ms | 1.00× | 1844.502 | 1846.344 | 1.00× | 4.324 MiB | 4.324 MiB | 1.00× | 2.289 MiB | 2.289 MiB | 1.00× |
| io-group-small | 8.028 ms | 8.008 ms | 1.00× | 706.184 | 675.490 | 1.05× | 4.293 MiB | 4.250 MiB | 1.01× | 1.1 KiB | 1.1 KiB | 1.00× |
| io-group-large | 77.807 ms | 65.162 ms | 1.19× | 642.773 | 614.128 | 1.05× | 4.293 MiB | 4.250 MiB | 1.01× | 1.1 KiB | 1.1 KiB | 1.00× |
| ev-switch | 1.345 s | 1.349 s | 1.00× | 743.205 | 830.989 | 0.89× | 4.293 MiB | 4.250 MiB | 1.01× | 60.508 MiB | 1.008 MiB | 60.04× |
| ev-group-small | 1.046 s | 1.043 s | 1.00× | 1061.983 | 1074.650 | 0.99× | 4.418 MiB | 4.250 MiB | 1.04× | 840.559 MiB | 7.559 MiB | 111.21× |
| rt-switch-ct-small | 87.007 ms | 54.034 ms | 1.61× | 39.829 | 27.164 | 1.47× | 4.418 MiB | 4.250 MiB | 1.04× | 0 B | 0 B | 1.00× |
| rt-switch-ct-large | 876.422 ms | 533.533 ms | 1.64× | 40.103 | 26.454 | 1.52× | 4.418 MiB | 4.250 MiB | 1.04× | 0 B | 0 B | — |
| rt-joinone-ct-small | 2.558 ms | 1.322 ms | 1.94× | 89.993 | 39.917 | 2.25× | 4.418 MiB | 4.250 MiB | 1.04× | 3 B | 3 B | 1.00× |
| rt-joinone-ct-large | 18.681 ms | 8.504 ms | 2.20× | 89.525 | 41.149 | 2.18× | 4.418 MiB | 4.375 MiB | 1.01× | 0 B | 0 B | 1.00× |
| rt-spawn-ct-small | 5.612 ms | 3.581 ms | 1.57× | 102.046 | 64.962 | 1.57× | 5.473 MiB | 4.375 MiB | 1.25× | 94 B | 52 B | 1.80× |
| rt-spawn-ct-large | 130.597 ms | 67.383 ms | 1.94× | 120.406 | 70.018 | 1.72× | 70.723 MiB | 40.102 MiB | 1.76× | 76 B | 44 B | 1.73× |
| rt-spawn-mt-small | 5.532 ms | 4.225 ms | 1.31× | 89.620 | 62.437 | 1.44× | 6.715 MiB | 4.719 MiB | 1.42× | 94 B | 52 B | 1.80× |
| rt-spawn-mt-large | 88.519 ms | 68.438 ms | 1.29× | 179.284 | 65.120 | 2.75× | 71.965 MiB | 40.969 MiB | 1.76× | 76 B | 44 B | 1.73× |
| rt-pingpong-ct-small | 1.789 ms | 1.712 ms | 1.04× | 107.813 | 102.352 | 1.05× | 4.543 MiB | 4.375 MiB | 1.04× | 6 B | 6 B | 1.00× |
| rt-pingpong-ct-large | 12.095 ms | 11.456 ms | 1.06× | 124.280 | 102.028 | 1.22× | 4.543 MiB | 4.375 MiB | 1.04× | 0 B | 0 B | 1.00× |
| rt-fanin-ct-small | 7.986 ms | 6.095 ms | 1.31× | 140.146 | 134.808 | 1.04× | 4.543 MiB | 4.375 MiB | 1.04× | 101 B | 101 B | 1.00× |
| rt-fanin-ct-large | 39.085 ms | 37.098 ms | 1.05× | 163.014 | 164.237 | 0.99× | 17.348 MiB | 17.352 MiB | 1.00× | 83 B | 83 B | 1.00× |
| mem-idle-ct | 20.566 ms | 20.665 ms | 1.00× | — | — | — | 4.543 MiB | 4.500 MiB | 1.01× | 92.0 KiB | 92.0 KiB | 1.00× |
| mem-idle-mt4 | 20.819 ms | 20.828 ms | 1.00× | — | — | — | 4.543 MiB | 4.500 MiB | 1.01× | 368.0 KiB | 368.0 KiB | 1.00× |
| mem-parked-never-small | 22.252 ms | 22.183 ms | 1.00× | — | — | — | 4.543 MiB | 4.500 MiB | 1.01× | 65 B | 32 B | 2.03× |
| mem-parked-never-large | 25.401 ms | 25.155 ms | 1.01× | — | — | — | 4.543 MiB | 4.500 MiB | 1.01× | 64 B | 32 B | 2.00× |
| mem-parked-sem-large | 26.779 ms | 25.347 ms | 1.06× | — | — | — | 4.543 MiB | 4.500 MiB | 1.01× | 64 B | 64 B | 1.00× |

## Did we hit 2× memory and 2× speed?

On the workloads the library changes actually touch, **yes in places, not as a blanket 2×**.

### Memory (2× = half)

| what | ratio | notes |
|---|---:|---|
| parked tiny task (`mem-parked-never-*`) | **2.00–2.03×** | frame class 64 B → 32 B |
| evented fiber stack (`ev-switch` alloc bytes) | **60.04×** | 60 MiB → 512 KiB `min_stack_size` |
| evented group (`ev-group-small` alloc bytes) | **111.21×** | ~14 fibers × the same stack cut |
| `rt-spawn-*-large` peak RSS | **1.76×** | 70.7/72.0 MiB → 40.1/41.0 MiB |
| spawn alloc bytes/op (frame + handle accounting) | **1.73–1.80×** | 76 B → 44 B; 94 B → 52 B |
| parked semaphore | **1.00×** | the waiter lives in the task; still a 64 B class |
| process RSS on tiny workloads | **~1.00×** | ~4.3 MiB floor (loader, Zig, pages). Cutting frames cannot shrink it. |
| `sm-*` / `io-group` allocs | **1.00×** | those modules were not changed |

Spawn peak RSS is **1.76×**, not 2.00×, because 1M live `JoinHandle`s (8 B each ≈ 8 MiB) and the ~4.3 MiB process sit next to the frames. The frames themselves halved (64 B → 32 B). Incremental RSS above the idle floor is about 66 MiB → 36 MiB (~1.86×).

### Speed (2× = twice as fast)

| what | wall | ns/op | notes |
|---|---:|---:|---|
| `rt-joinone-ct-large` | **2.20×** | **2.18×** | eager poll of spawn-with-handle: spawn+join is a call |
| `rt-joinone-ct-small` | 1.94× | **2.25×** | same; small-N wall still has process start |
| `rt-spawn-mt-large` | 1.29× | **2.75×** | eager poll on the worker; wall includes thread start |
| `rt-spawn-ct-large` | 1.94× | 1.72× | eager poll + 32 B frames; ArrayList of 1M handles remains |
| `rt-switch-ct-large` | 1.64× | 1.52× | skip seq_cst publish on one worker; yield is still two atomics + a queue push |
| `rt-pingpong-ct-large` | 1.06× | 1.22× | already LIFO; no queue |
| `rt-fanin-ct-*` | 1.05–1.31× | ~1.00× | `spawnDetached` stays queued (stealable); not the eager path |
| `sm-parallel-large` | 0.99× | 0.99× | ~1024 xorshift rounds × 4 slices; work-bound on 4 CPUs |
| `sm-switch` | 0.94× | 0.97× | already ~2 ns/step; noise |
| `ev-group-small` wall | 1.00× | 0.99× | wall is process/io_uring setup (~1 s); the timed region is ~1 ms. Smaller stacks cut **address space**, not that 1 s. |

### What limits a further 2×

* **`sm-parallel` / `sm-1thread`:** the benchmark *is* the xorshift work. A 4-core machine doing ~1845 ns sequential work/task cannot run much faster than ~460 ns/task in parallel; measured 483–486 ns. No scheduler change helps.
* **`sm-switch`:** already a function return + call at ~2 ns.
* **Process RSS:** Linux will not give back the ~4.3 MiB of a tiny Zig process. Report per-task bytes (`mem-parked-*`, spawn incremental RSS, evented alloc bytes), not peak RSS of a 10k-op process.
* **`rt-switch`:** after skipping publish, the remaining cost is `RUNNING`/`SCHEDULED` atomics and `LocalQueue.push`. A second 2× would need a different yield representation, not another skip.
* **`rt-spawn` peak RSS:** shrinking `JoinHandle` below a pointer, or not retaining 1M handles, is a benchmark/API change, not a frame-size change.
* **Evented wall time:** `min_stack_size` does not fault 60 MiB of pages; mmap of a large mapping is cheap. Speed of `ev-*` stays fiber-switch bound (~0.7–1 µs).
* **Canceled as a `join_waker` token** (so the result is `Output`, not `error{Canceled}!Output`) is required for 32 B tiny frames. Canceled cannot live only in the `CANCEL` bit: abort after `complete` would then lie.

Library changes behind the numbers: 32 B frames (store `Output`, canceled as `join_waker` token 2); eager poll of spawn-with-handle (depth ≤ 16); no queue publish on a 1-worker runtime; evented `min_stack_size` 60 MiB → 512 KiB. `spawnDetached` is still queued so a long poll can publish work for steal.

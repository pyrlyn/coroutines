# Suspended runtime waiters

This opt-in benchmark uses the existing `coroutines.rt` worker and a single
zero-permit intrusive semaphore. It measures 10k, 100k or 1M suspended logical
tasks, not runnable task throughput, idle sockets, or a million OS threads.
The first slice uses one runtime worker and no timers, sockets, or per-task
waiter heap allocation. It does not change the scheduler.

## Run

With Zig 0.17.1, on macOS or Linux:

```sh
zig build bench-waiters -Dwaiter-count=10000 -Dwaiter-mode=wake -Dwaiter-instrumentation=timed
zig build build-bench-waiters
./zig-out/bin/bench-waiters 10000 abort timed
./zig-out/bin/bench-waiters 100000 wake count
./zig-out/bin/bench-waiters 1000000 wake timed
```

Use the standalone executable to run each `N / mode / instrumentation` in a
separate process. Start at 10k, then 100k, then 1M if resources permit. The
default executable is ReleaseFast; all correctness checks remain active there.
Registration and completion each have a 20-second monotonic deadline. For
unattended runs also impose a process-level wall timeout (e.g. GNU
`timeout 50s ./zig-out/bin/bench-waiters ...`) to catch a runtime/OS deadlock
inside a blocking call.

## What counts as parked

A task counts only after its first `poll` receives `.pending` from
`Semaphore.acquire` and confirms that its embedded waiter belongs to that
task. No permit is supplied, and no abort/waker is fired before that cut.
Once all tasks registered, the controller joins a sentinel task on the
**same worker**. That sentinel cannot run until the final pending poll has
returned to the scheduler. Before signalling, the controller verifies all
IDs are waiting, all handles are still incomplete, and the semaphore has
exactly N linked waiters with no available permits. It does not rely on
`Runtime.liveTasks()` (debug-only) or equate spawning with being suspended.

`wake` releases N permits in a batch loop; each task must return its own
ID. `abort` requests `JoinHandle.abort()` for all N tasks while still
waiting; each handle must join with `error.Canceled` without a resumed
poll. Both modes verify exactly one cleanup for every ID and no leftover
waiter or permit.

## Measurements and limits

- `park_ns` includes spawning, registering and joining the sentinel. The
  full linked-list/per-ID proof runs **before** signalling and outside the
  release interval.
- `signal_ns` covers the whole controller release/abort loop.
  `release_to_join_ns` includes checking and consuming all results.
  Neither is a per-task latency.
- `timed` records every task's first resumed poll entry for wake, or the
  completed withdrawal inside cleanup for abort. Percentiles are measured
  from the **common batch start** with the monotonic clock, sorted after
  joining, nearest rank. Abort has no next poll. These measurements include
  queueing and signalling, not isolated per-permit scheduling overhead.
- `count` uses the same correctness checks but no per-task clock reads or
  timestamp array. `timed` adds 8 bytes per task plus the clock/recording
  cost. `observer_bytes` is the exact size of benchmark-owned ID states,
  retained handles, and (if enabled) timestamps, not total process memory.
  Compare fresh count/timed processes under similar load; one pair is
  descriptive, not a calibrated overhead estimate.
- `baseline` RSS is after runtime initialization and before the observer
  arrays; `observer_only` is after those arrays are initialized but before
  spawning. `parked` is after the quiescent cut and proof, `joined` is after
  all handles are checked, and `process_peak` is OS high-water RSS. macOS
  current RSS comes from Mach task info; Linux uses `/proc/self/status`.
  Linux updates those counters separately, so the coarse `getrusage` peak can
  appear slightly below a `VmRSS` snapshot. Unsupported measurements print
  `null`. Allocator slabs may stay resident
  until runtime teardown, which is not a leaked waiting task.

## Initial Apple Silicon sample

One sequential ReleaseFast run per cell on macOS arm64 with Zig 0.17.1 and
one runtime worker (see [raw rows](../bench/results/waiters-macos-arm64.txt)).
Every row joined every task and observed exactly one cleanup per task and
an empty waiter queue. These are samples, not latency guarantees.

| Tasks | Wake p50 / p99 (ms) | Abort cleanup p50 / p99 (ms) | Timed parked RSS (MiB) |
| ---: | ---: | ---: | ---: |
| 10,000 | 0.367 / 0.551 | 0.206 / 0.390 | 3.88 |
| 100,000 | 6.862 / 9.266 | 3.529 / 6.473 | 19.09 |
| 1,000,000 | 51.906 / 80.167 | 23.862 / 54.303 | 171.05 |

For 1M tasks, count-only parked RSS was about 163.4 MiB versus about
171.1 MiB with timing enabled. At 1M, the two modes allocated exactly
9,000,000 / 17,000,000 observer bytes; the extra 8,000,000 bytes are
the timestamps. Count-only and timed timings vary with workload and
load; this single run per cell cannot isolate a stable time overhead.

## Initial Linux x86_64 sample

The same one-worker protocol passed every wake and abort case on Linux
x86_64, using a static musl build (see [raw rows](../bench/results/waiters-linux-x86_64.txt)).
At 1M tasks, timed parked RSS was 153,841,664 B in both operations versus
145,833,984 B without per-ID timestamps. In the timed runs the runtime
baseline was 696,320 B and observer-only RSS was 17,707,008 B. The timed
wake batch p50/p99 was 55.607/105.596 ms; abort to cleanup was 44.138/98.404 ms.
These are one run per case on a different machine, not paired comparisons
with macOS or multi-worker measurements.

Linux current RSS is streamed from procfs: the file is readable even
though its reported size is zero. Run `zig build test-waiter-metrics` to
check parsing valid, absent and malformed RSS rows without running the
benchmark. Multi-worker scale remains unverified.

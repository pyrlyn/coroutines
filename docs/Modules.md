---
title: Modules
tags:
  - spindle
  - module
---

# Modules

All library code is in [`src/`](../src). The package exposes one module, `spindle`,
rooted at [`src/root.zig`](../src/root.zig).

## `state_machine`

File: [`src/state_machine.zig`](../src/state_machine.zig). Depends on `std.Thread` and, for
`Pool`, on an `std.Io` used only for futex sleep and wake.

- `Step`, `Error`: what `step` returns, and `error.Canceled`.
- `runAll(T, tasks, cancel)`: round-robin on the calling thread; returns the number of
  `step` calls.
- `runParallel(T, tasks, opts)` with `ParallelOptions` (`threads`, `chunk`, `cancel`,
  `stack_size`, `caller_works`); `currentWorker()` gives a step its worker index.
- `Cursor` and `Range`: the chunked index queue. `claim` hands out fixed chunks;
  `claimTapered(workers)` shrinks the chunk as the queue drains, and is what the workers
  use.
- `Pool` with `PoolOptions` and `RunOptions`: `init(io, opts)`, `run(T, tasks, opts)`,
  `workers()`, `deinit()`. Threads are spawned once and sleep on a futex between runs. A
  pool must not move after `init`; only its initializing thread can invoke work or
  deinitialize it. Legacy `run` and `deinit` fail fast for foreign or reentrant calls.
- `Pool.runRange(Context, ctx, total, work, RangeOptions)`: synchronous one-shot fixed
  ranges, without a state-machine task array; callback signature `fn(Context, Range, usize) void`.
  The `grain` controls claims; below `min_parallel_items` (or on one range/worker) the
  caller executes inline. Returns `PoolError` for cancellation, wrong owner or reentry.
  No callback is active when it returns; cancellation can leave partial results.
- `max_threads` (64) and `worker_stack_size` (1 MiB).

Reference: the `state_machine` section of [[API]]. See the source for full `Pool` and `claimTapered` contracts.

## `io`

File: [`src/io.zig`](../src/io.zig). Depends on the `std.Io` interface only.

- `spawnEach(io, group, n, function, ctx)`: runs `function(ctx, i)` for `i` in `0..n` inside
  an `Io.Group`. Indices are split into `4 * CPU count` contiguous blocks, one group task
  per block.
- `Dispatcher(Msg, Ctx, handler)`: worker coroutines over a bounded `Io.Queue(Msg)`.
  Methods: `init`, `start`, `submit`, `submitMany`, `shutdown`, `cancel`.
- `evented_available`: whether the standard library has an evented `Io` for the target.

Reference: the `io` section of [[API]].

## `evented`

File: [`src/evented.zig`](../src/evented.zig). Depends on `std.Io` and on the vendored
backends in [`src/vendor/zig-0.17.1`](../src/vendor/zig-0.17.1).

- `Backend`, `backend` (`none`, `io_uring`, `dispatch`), `allow_optimized`, `available`:
  comptime facts about the target and build mode.
- `Runtime`: owns one evented `Io`. `init(gpa, options)`, `deinit`, `io`, `spawn`.
  `Runtime.Options.thread_limit` applies on Linux.
- `Scope`: structured concurrency; `join` returns the first error after canceling and
  joining the other tasks.
- `Channel(T)`: bounded channel over caller storage; `send`, `sendAll`, `trySend`, `recv`,
  `recvMany`, `tryRecv`, `close`.
- `Limiter`: FIFO concurrency limiter; `acquire`, `tryAcquire`, `release`, `permits`, `run`.

`Scope`, `Channel` and `Limiter` need only an `Io`, so they also work on
`std.Io.Threaded`. Reference: the `evented` sections of [[API]] and [[design]].

## `rt`

Files: [`src/rt.zig`](../src/rt.zig) and [`src/rt/`](../src/rt). Depends on `std.Thread`,
on `std.Io` for futex parking, and on `kqueue` or `epoll` for `IoSource`.

| File | Contents |
|---|---|
| [`src/rt.zig`](../src/rt.zig) | `Poll`, `Context`, `Waker`, `JoinHandle`, `Options`, `Runtime` (`init`, `deinit`, `blockOn`, `spawn`, `spawnDetached`, `now`, `liveTasks`, `monitorRescues`), the injector and the workers |
| [`src/rt/queue.zig`](../src/rt/queue.zig) | `LocalQueue`: 256-slot ring, FIFO for the owner, half-queue steals, private tail published in batches |
| [`src/rt/sync.zig`](../src/rt/sync.zig) | `Channel(T)` with `SendWaiter` and `RecvWaiter`, `Semaphore` with `Waiter`, `SpinLock` |
| [`src/rt/driver.zig`](../src/rt/driver.zig) | `Driver`, `Timer`, `IoSource`, `Blocking`, `FileRead`, `reactor_available` |
| [`src/rt/seq.zig`](../src/rt/seq.zig) | `Flow`, `Seq`, `Race`, `All`, `Sleep`, `into` |
| [`src/rt/tests.zig`](../src/rt/tests.zig) | tests for both scheduler modes, including the example from [[rt]] |

Reference: [[rt#API]].

## Vendored backends

Folder: [`src/vendor/zig-0.17.1`](../src/vendor/zig-0.17.1). `Uring.zig` and `Dispatch.zig`
are the Zig 0.17.1 standard library files with the changes recorded in the `*.patch` files
next to them. They are MIT licensed (the `LICENSE` in that folder). The
[README there](../src/vendor/zig-0.17.1/README.md) lists the upstream compile errors and
runtime bugs.

## Benchmarks

Folder: [`bench/`](../bench). Not part of the package (`build.zig.zon` ships only
`build.zig`, `build.zig.zon`, `src` and `README.md`).

- [`bench/main.zig`](../bench/main.zig): the `bench` binary. Suites `switch`, `spawn`,
  `evented`, `procs`, `bytasks` and `sweep`; it re-executes itself to measure each variant
  in a fresh process.
- [`bench/rt.zig`](../bench/rt.zig): the `bench-rt` binary for the `rt` runtime.
- [`bench/run.sh`](../bench/run.sh): runs suites and writes `bench/results/<suite>-<label>.md`.
- [`bench/compare/`](../bench/compare): Tokio and Go programs with the same workloads as
  `bench-rt`, the same workloads on `std.Io` with `Io.Threaded` (`before/`), a run script and
  an aggregation script.
- [`bench/results/`](../bench/results): recorded results.

[[benchmarks]] summarises the results.

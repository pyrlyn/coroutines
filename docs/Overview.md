---
title: Overview
tags:
  - coroutines
  - overview
---

# Overview

`coroutines` is a Zig package (name `coroutines`, version `0.1.0` in
[`build.zig.zon`](../build.zig.zon)) that offers several ways to run many small concurrent
tasks. It uses only the Zig standard library. [`src/vendor/`](../src/vendor/zig-0.17.1)
holds patched copies of two standard library files that the `evented` module needs.

It is for Zig programs that want cheap tasks without bringing in a third-party runtime.
The toolchain is Zig 0.17.1, pinned in [`mise.toml`](../mise.toml).

## The four modules

| Module | A task is | Waiting |
|---|---|---|
| `coroutines.state_machine` | a struct with `pub fn step(*T) Step` | a task cannot wait; it yields and is stepped again |
| `coroutines.io` | a function run through `std.Io` (`Io.Group`, `Io.Queue`) | whatever the `Io` does; a thread on `std.Io.Threaded` |
| `coroutines.evented` | a function run as a fiber on an evented `std.Io` | suspends the fiber, not the thread |
| `coroutines.rt` | a struct with `Output` and `pub fn poll(*T, *rt.Context) rt.Poll(Output)` | returns `.pending`; no thread is held |

[[Architecture]] explains how they fit together, and [[Modules]] lists the source files.

## Current state

What works today, as covered by the tests in `src/`:

- `state_machine`: `runAll`, `runParallel`, `Cursor` and the long-lived `Pool`, on Linux,
  macOS and Windows (CI runs `zig build test` on all three).
- `io`: `spawnEach` and `Dispatcher` on any `std.Io`; the tests use `std.Io.Threaded`.
- `rt`: multi-thread and single-thread schedulers, join handles, channels, semaphores,
  timers, deadlines, `Seq`, `Race`, `All` and the blocking pool.
- `evented`: `Runtime`, `Scope`, `Channel` and `Limiter` on Linux (io_uring) and macOS
  (libdispatch).

Known limits:

> [!warning] `evented` runs in Debug builds only
> Fiber switching in Zig 0.17.1 misbehaves in optimized builds, so `evented.available` is
> false outside Debug unless the root file declares
> `pub const coroutines_evented_allow_optimized = true`. It is also false on targets other
> than Linux and macOS and on Zig versions other than 0.17.1. See the `evented` section of [[design]] and
> the [vendored backends README](../src/vendor/zig-0.17.1/README.md).

- `rt` has no socket reactor on Windows: `IoSource.register` returns `error.Unsupported`
  there, while timers and the blocking pool work. See [[rt#Trade-offs]].
- `rt` file reads go through a pool of blocking threads; they are not asynchronous I/O.
- Neither `state_machine` nor `rt` preempts a task. A `step` or `poll` that does not return
  keeps its worker.
- The "processes" variant in the benchmarks is benchmark code in
  [`bench/main.zig`](../bench/main.zig), not a library API. [[API#Processes]] describes a
  possible API and states that it is not implemented.

## Related projects

The package has no dependencies on other pyrlyn repositories. Its Renovate configuration
extends the shared preset in `pyrlyn/.github`.

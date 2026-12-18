---
title: Architecture
tags:
  - coroutines
  - architecture
---

# Architecture

The package is one Zig module, `coroutines`, whose root file
[`src/root.zig`](../src/root.zig) re-exports four independent modules. They do not build on
each other, with one exception: the `evented` runtime hands out an `Io`, so the helpers of
`io` run on it too (the `evented` tests do this).

```mermaid
flowchart TD
    root["src/root.zig<br/>module coroutines"]
    sm["state_machine<br/>step-based tasks"]
    io["io<br/>helpers on std.Io"]
    ev["evented<br/>fibers on an evented Io"]
    rt["rt<br/>work-stealing runtime"]
    vendor["src/vendor/zig-0.17.1<br/>Uring.zig, Dispatch.zig"]
    stdio["std.Io"]
    threads["std.Thread"]

    root --> sm
    root --> io
    root --> ev
    root --> rt
    sm --> threads
    sm -- "Pool: futex sleep" --> stdio
    io --> stdio
    ev --> vendor
    ev -- "provides an Io" --> stdio
    rt --> threads
    rt -- "futex parking" --> stdio
    rt --> queue["rt/queue.zig"]
    rt --> sync["rt/sync.zig"]
    rt --> driver["rt/driver.zig"]
    rt --> seq["rt/seq.zig"]
```

## Two task models

**Stackless.** `state_machine` and `rt` run plain structs. A task keeps its progress in its
own fields, and a switch is a function return followed by a call. Nothing allocates a stack.

- In `state_machine` a task only yields or finishes. `runAll` steps a slice round-robin on
  the calling thread. `runParallel` shares one `Cursor` between worker threads; each worker
  claims a chunk of the slice and runs it to completion. Storage belongs to the caller and
  `runParallel` allocates nothing. `Pool` keeps the worker threads alive between runs.
- In `rt` a task can also wait. `poll` returns `.pending` after registering with a
  `JoinHandle`, `Channel`, `Semaphore`, `Timer`, `IoSource` or a `Waker`, and is polled again
  only when woken. Frames come from per-worker free lists.

**Function-based.** `io` and `evented` run ordinary functions through the `std.Io`
interface. On `std.Io.Threaded` a blocked task blocks a pool thread. On the `evented`
runtime it suspends a fiber.

## The `rt` runtime

`rt` has the most internal structure. [`src/rt.zig`](../src/rt.zig) holds the task header,
`JoinHandle`, the injector, the workers and `Runtime`. Its parts:

- [`src/rt/queue.zig`](../src/rt/queue.zig): the per-worker run queue, a 256-slot ring with
  one owner and many thieves.
- [`src/rt/sync.zig`](../src/rt/sync.zig): `Channel` and `Semaphore` with intrusive waiters.
- [`src/rt/driver.zig`](../src/rt/driver.zig): the driver thread, which owns timers, the
  `kqueue` or `epoll` poller, the blocking pool and the stuck-worker monitor. It starts on
  the first timer or `IoSource`.
- [`src/rt/seq.zig`](../src/rt/seq.zig): `Seq`, `Race`, `All` and `Sleep`, which build tasks
  from smaller pieces.

[[rt#Scheduler]] describes the scheduling rules, and [[rt#Trade-offs]] lists what the design
gives up.

## Design decisions stated in the code and docs

- **Standard library only.** The one exception is the vendored pair of `std.Io` backends,
  because `std.Io.Evented` does not compile in Zig 0.17.1. `evented` selects them only when
  the compiler is exactly 0.17.1.
- **`rt` uses `std.Io` only to park threads on a futex**, so it behaves the same on every OS
  and does not depend on `Io.Evented`.
- **`rt` offers no stackful mode.** A stack per task would cost kilobytes instead of a small
  frame; `evented` already provides that model. See the section on `Seq`, `Race` and `All` in [[rt]].
- **Readiness-based reactor in `rt`** (`kqueue`, `epoll`) and no io_uring, so both Unix
  systems share one path.
- **Caller-owned storage in `state_machine`.** Thread handles live on the caller's stack,
  which is why `max_threads` is a fixed 64.

[[design]] lists the invariants of `state_machine`, `io` and `evented`.

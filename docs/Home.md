---
title: spindle documentation
tags:
  - spindle
  - moc
---

# spindle

Coroutine libraries for Zig 0.17.1 in one package: stackless state machines, helpers on
`std.Io`, an evented (fiber) runtime and a work-stealing runtime for stackless tasks.

## Start here

- [[Overview]]: what the package is, what works today and what is limited.
- [[Usage]]: adding the package to a project and a first example for each module.
- [[Build]]: toolchain, build steps, tests, benchmarks and CI.

## How it works

- [[Architecture]]: the four modules and how they relate.
- [[Modules]]: one section per source file, with entry points.
- [[design|Design notes]]: invariants of `state_machine`, `io` and `evented`.
- [[rt|rt runtime]]: tasks, API, scheduler and trade-offs of the work-stealing runtime.

## Reference

- [[API|API reference]]: the public surface of `state_machine`, `io` and `evented`.
- [[benchmarks|Benchmarks]]: zbmk process-level reports, process sweep, analysis and backends by task count.

## Files outside the vault

- [README](../README.md): short introduction and install steps.
- [Raw benchmark results](../bench/results): one file per suite and machine.
- [Notes on the evented benchmark](../bench/results/evented-notes.md).
- [Vendored `std.Io` backends](../src/vendor/zig-0.17.1/README.md): why two standard library
  files are patched, and the upstream bugs that affect `evented`.
- [Logo files](../brand/README.md).

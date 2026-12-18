---
title: Build and test
tags:
  - coroutines
  - guide
---

# Build and test

## Toolchain

- Zig 0.17.1, pinned in [`mise.toml`](../mise.toml) (`mise install` provides it; the file
  requires mise 2026.11.14 or newer).
- No other dependencies. [`build.zig.zon`](../build.zig.zon) declares none.

> [!note]
> `build.zig.zon` sets `minimum_zig_version = "0.17.0"`, but the `evented` module selects
> its backend only when the compiler is exactly 0.17.1. On any other version
> `evented.available` is false.

## Build steps

Defined in [`build.zig`](../build.zig):

| Command | What it does |
|---|---|
| `zig build` | builds and installs the `bench` and `bench-rt` binaries into `zig-out/bin/` |
| `zig build test` | runs the unit tests of the `coroutines` module |
| `zig build bench` | runs `bench` (ReleaseFast by default) |
| `zig build bench -Dbench-optimize=Debug` | the same with a Debug `bench` binary |
| `zig build bench-rt` | runs `bench-rt` (always ReleaseFast) |

`-Dtarget` and `-Doptimize` are the standard Zig options and apply to the library module
and its tests.

## Tests

Tests live next to the code in `src/*.zig` and in
[`src/rt/tests.zig`](../src/rt/tests.zig). Two of them keep documentation examples
compiling: `README example` in [`src/root.zig`](../src/root.zig) and `docs/rt.md example`
in `src/rt/tests.zig`.

The `evented` tests need a Debug build, because the runtime is disabled in optimized
builds. CI runs them on their own:

```sh
zig test src/root.zig --test-filter evented
```

Some `evented` tests are skipped on macOS; the
[vendored backends README](../src/vendor/zig-0.17.1/README.md) lists the upstream bugs
behind that.

## Benchmarks

`bench/run.sh [path-to-bench-binary] [label]` builds with `zig build` when it uses the
default binary, then runs each suite and writes `bench/results/<suite>-<label>.md`. The
default suites are `switch spawn procs sweep bytasks`; set `SUITES` to choose others, for
example `SUITES=evented bench/run.sh`. The header of each file takes `MACHINE`,
`ZIG_VERSION` and `BENCH_MODE` from the environment when they are set.

`zig-out/bin/bench [suite]` runs one suite directly, and `zig-out/bin/bench-rt [workers]`
runs the `rt` workloads.

See [[benchmarks]] for the recorded results.

## CI

[`.github/workflows/ci.yml`](../.github/workflows/ci.yml) runs on pushes to `main`, on pull
requests and on manual dispatch:

1. `test (ubuntu-latest)`: `zig build test --summary all`.
2. `test (windows-latest)` and `test (macos-latest)`, after the Linux job passes: the same
   command.
3. `evented (ubuntu-latest)` and `evented (macos-latest)`: the filtered `zig test` command
   above, followed by a check that fails the job if the evented tests were skipped.

There is no lint or formatting step in the repository.

<h1><picture><source media="(prefers-color-scheme: dark)" srcset="brand/logo-dark.svg"><img src="brand/logo.svg" width="32" height="32" alt="" align="absmiddle"></picture> spindle</h1>

Two coroutine flavours for Zig 0.17.1, plus an evented runtime. Standard library only, no third-party dependencies; `src/vendor/` holds patched copies of two std files.

| module | what a coroutine is | switch | memory per task | parallelism |
|---|---|---|---|---|
| `spindle.state_machine` | a struct with a state field and `pub fn step(*T) Step` (`.yield` / `.done`) | a function return + call | `@sizeOf(T)`, caller-provided storage, 0 allocations | `runParallel`: N OS threads, lock-free chunked work queue |
| `spindle.io` | a function run through `std.Io` (`Io.Group`, `Io.Queue`) | whatever the `Io` does (thread handoff for `std.Io.Threaded`) | one allocation per task in `std.Io.Threaded` (64 B measured) | the `Io` thread pool |
| `spindle.rt` | a struct with `Output` and `pub fn poll(*T, *rt.Context) rt.Poll(Output)`; waits (join, channel, semaphore) without a thread | a function return + call; wake-ups go to the worker's LIFO slot | one pooled 24 B+ frame, 0 allocations in steady state | own work-stealing pool (see [docs/rt.md](docs/rt.md)) |

## Using in your project

Requires Zig 0.17.1. No dependencies besides the standard library.

1. Add the package:

   ```sh
   zig fetch --save git+https://github.com/pyrlyn/spindle
   ```

   Pin a commit with `git+https://github.com/pyrlyn/spindle#<commit>` if you want a fixed revision.

2. Import the module in `build.zig`:

   ```zig
   const spindle = b.dependency("spindle", .{ .target = target, .optimize = optimize });
   exe.root_module.addImport("spindle", spindle.module("spindle"));
   ```

3. Use it:

   ```zig
   const std = @import("std");
   const coro = @import("spindle");

   const Countdown = struct {
       left: u32,
       pub fn step(c: *Countdown) coro.state_machine.Step {
           c.left -= 1;
           return if (c.left == 0) .done else .yield;
       }
   };

   fn work(sum: *std.atomic.Value(u64), i: usize) std.Io.Cancelable!void {
       _ = sum.fetchAdd(i, .monotonic);
   }

   pub fn main(init: std.process.Init) !void {
       // State machine: 1000 tasks on all cores, no allocation.
       var tasks: [1000]Countdown = @splat(.{ .left = 10 });
       try coro.state_machine.runParallel(Countdown, &tasks, .{});

       // std.Io: 10,000 tasks in a group.
       var sum: std.atomic.Value(u64) = .init(0);
       var group: std.Io.Group = .init;
       coro.io.spawnEach(init.io, &group, 10_000, work, &sum);
       try group.await(init.io);
   }
   ```

Full reference: [docs/API.md](docs/API.md).

### One-shot bulk ranges

For work that does not need a yielding coroutine, use the persistent pool's
checked `runRange`:

```zig
const sm = coro.state_machine;
const Fill = struct {
    fn work(items: []usize, range: sm.Range, _: usize) void {
        for (range.start..range.end) |i| items[i] = i;
    }
};
try pool.runRange([]usize, items, items.len, Fill.work, .{
    .grain = 256,
    .min_parallel_items = 1024,
});
```

The threshold is a workload-specific item-count policy rather than a promise
of speedup. Below it, or when a single range covers the input, callbacks run
inline on worker 0 without waking helper threads. Otherwise fixed-grain
ranges are claimed exactly once and all workers finish before return.
Callbacks may access disjoint items; synchronization of shared state is the
caller’s responsibility. Cancellation is checked between ranges and can
leave a partial result. A pool must remain at its initialized address and
be used by its initializing thread; the checked bulk entry point rejects
foreign-thread and reentrant calls. Legacy `run` and `deinit` fail fast
on those invalid calls.

## Tests

`zig build test` — 9 unit tests:

* state machine: 10k tasks round-robin with exact step count and results; 10k tasks on
  4 threads with ≥ 2 distinct threads observed; cancellation joins all workers.
* io: 10k tasks in an `Io.Group` with ≥ 2 distinct threads; a `Dispatcher` with 4 workers
  processing 10k messages and shutting down cleanly; `Group.cancel` stopping endless
  sleeping tasks; `Dispatcher.cancel` with blocked workers.

## Documentation

- [Documentation map](docs/Home.md): every note; the repository is an Obsidian vault.
- [Design](docs/design.md): `state_machine`, `io` and `evented`, plus invariants.
- [`rt` runtime](docs/rt.md): the work-stealing scheduler.
- [API](docs/API.md): public surface.
- [Benchmarks](docs/benchmarks.md): zbmk reports, process sweep, analysis and backends by task count.
- [Suspended waiters benchmark](docs/waiters-benchmark.md): parked-task proof, wake/abort timing and RSS.

## License

Licensed under Apache-2.0. See [LICENSE](LICENSE) and [NOTICE](NOTICE).
Vendored Zig standard-library backends retain their [MIT license](src/vendor/zig-0.17.1/LICENSE).

---
title: Usage
tags:
  - coroutines
  - guide
---

# Usage

## Add the package

Zig 0.17.1 is required.

```sh
zig fetch --save git+https://github.com/pyrlyn/coroutines
```

Then import the module in `build.zig`:

```zig
const coroutines = b.dependency("coroutines", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("coroutines", coroutines.module("coroutines"));
```

In code: `const coro = @import("coroutines");`.

## Choosing a module

| You have | Use |
|---|---|
| many CPU-bound tasks that never wait | `coro.state_machine` |
| many batches of such tasks, one after another | `coro.state_machine.Pool` |
| code written against `std.Io` | `coro.io` |
| tasks that wait on each other, channels, timers or sockets, without a thread per task | `coro.rt` |
| blocking-style code that should suspend a fiber (Linux and macOS, Debug builds) | `coro.evented` |

[[benchmarks]] has measurements for the first three.

## `state_machine`

A task is a struct with `step`. This example is the one compiled by the `README example`
test:

```zig
const Countdown = struct {
    left: u32,
    pub fn step(c: *Countdown) coro.state_machine.Step {
        c.left -= 1;
        return if (c.left == 0) .done else .yield;
    }
};

var tasks: [1000]Countdown = @splat(.{ .left = 10 });
try coro.state_machine.runParallel(Countdown, &tasks, .{ .threads = 4 });
```

For repeated runs, keep the threads alive with a `Pool` (from the doc comment in
[`src/state_machine.zig`](../src/state_machine.zig)):

```zig
var pool: coro.state_machine.Pool = undefined;
pool.init(io, .{});
defer pool.deinit();
for (batches) |batch| try pool.run(Task, batch, .{});
```

Options and return values: the `state_machine` section of [[API]].

## `io`

```zig
fn work(sum: *std.atomic.Value(u64), i: usize) std.Io.Cancelable!void {
    _ = sum.fetchAdd(i, .monotonic);
}

var sum: std.atomic.Value(u64) = .init(0);
var group: std.Io.Group = .init;
coro.io.spawnEach(io, &group, 10_000, work, &sum);
try group.await(io);
```

`Dispatcher` is a worker pool over a bounded queue; see the `io` section of [[API]] for its lifecycle.

## `rt`

A task is a struct with `Output` and `poll`. Create a runtime, then drive a root task with
`blockOn`:

```zig
const rt = coro.rt;

const Double = struct {
    pub const Output = u64;
    v: u64,
    pub fn poll(self: *Double, cx: *rt.Context) rt.Poll(u64) {
        _ = cx;
        return .{ .ready = self.v * 2 };
    }
};

var r: rt.Runtime = undefined;
try r.init(gpa, io, .{}); // .{ .current_thread = true } for a single-thread runtime
defer r.deinit();
const v = try r.blockOn(Double, .{ .v = 21 }); // 42
```

`gpa` must be thread-safe and the runtime must not move after `init`. [[rt]] covers
spawning, joins, channels, semaphores, timers, `IoSource`, the blocking pool and `Seq`.

## `evented`

```zig
const ev = coro.evented;
var rt: ev.Runtime = undefined;
try rt.init(gpa, .{}); // gpa must be thread-safe
defer rt.deinit();
const io = rt.io();

var f = try rt.spawn(work, .{ io, 1 }); // Io.Future
_ = f.await(io);
```

`Runtime.init` is a compile error when `ev.available` is false, so check that constant
first when the code must build for other targets or in optimized modes.
The `evented` section of [[design]] lists the caveats, and [[API]] the full surface.

## Configuration

There are no configuration files or environment variables for the library. Behaviour is
set through option structs: `ParallelOptions`, `PoolOptions` and `RunOptions` in
`state_machine`, `rt.Options`, and `evented.Runtime.Options`. One comptime switch exists:
`pub const coroutines_evented_allow_optimized = true` in the root source file enables
`evented` in optimized builds despite the upstream fiber bug.

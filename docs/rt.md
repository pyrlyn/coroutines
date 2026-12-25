---
title: "rt: work-stealing runtime for stackless tasks"
tags:
  - spindle
  - architecture
---

# `spindle.rt` — work-stealing runtime for stackless tasks

`rt` is the library's own scheduler. Tasks are stackless state machines that
can **wait without holding a thread**: a task that waits for a join, a channel
or a semaphore returns `.pending` and costs nothing until it is woken. The
runtime uses `std.Io` only to park idle threads (futex), so it behaves the same
on every OS and does not depend on `Io.Evented`.

## Tasks

A task is any struct with an `Output` type and a `poll` function:

```zig
const rt = @import("spindle").rt;

const Double = struct {
    pub const Output = u64;
    v: u64,
    pub fn poll(self: *Double, cx: *rt.Context) rt.Poll(u64) {
        _ = cx;
        return .{ .ready = self.v * 2 };
    }
};

/// Spawns a child and waits for it (the parent's state lives in its fields).
const Parent = struct {
    pub const Output = u64;
    h: ?rt.JoinHandle(Double) = null,
    pub fn poll(self: *Parent, cx: *rt.Context) rt.Poll(u64) {
        if (self.h == null) self.h = cx.runtime().spawn(Double, .{ .v = 21 }) catch @panic("oom");
        return switch (self.h.?.poll(cx)) {
            .pending => .pending,
            .ready => |r| .{ .ready = r catch 0 },
        };
    }
};

var r: rt.Runtime = undefined;
try r.init(gpa, io, .{}); // .{ .current_thread = true } for a single-thread runtime
defer r.deinit();
const v = try r.blockOn(Parent, .{}); // 42
```

* `poll` returns `.{ .ready = value }` or `.pending`. Return `.pending` only
  after registering interest in something that will wake the task (a
  `JoinHandle`, `Channel`, `Semaphore`, or a `Waker` you handed out), or after
  `cx.yieldNow()`.
* Optional `pub fn deinit(self: *T) void` runs once, after the last poll or when
  the task is aborted. A task that can be aborted while waiting must withdraw
  its waiters there (`Channel.cancelRecv` / `cancelSend`, `Semaphore.cancel`).
* Zig has no `async` functions in 0.17, so a task keeps its progress in its own
  fields; the runtime never allocates a stack. `rt.Seq` (below) writes the
  state machine for you from a list of steps.

## API

| item | what it does |
|---|---|
| `Runtime.init(*Runtime, gpa, io, Options)` / `deinit` | start / stop the runtime; workers start lazily; `gpa` must be thread-safe; runtime must not move. `tryDeinit` rejects scheduler workers and active `blockOn`, and `deinit` fails fast on those invalid calls |
| `Options` | `workers` (0 = CPUs), `current_thread` (no threads; `blockOn` drives the scheduler), `stack_size`, `spin_rounds`, `monitor_interval_ns` (stuck-worker check once the driver is running, default 1 ms, 0 = off) |
| `Runtime.blockOn(T, task) !T.Output` | run a root task from a plain thread; `error.BlockOnFromTask` on a scheduler worker, `error.BlockOnActive` when another caller is driving this runtime |
| `Runtime.spawn(T, task) !JoinHandle(T)` / `spawnDetached` | enqueue from anywhere; no inline child poll on the parent worker stack. From outside the runtime: injector |
| `JoinHandle(T).poll(cx)` | wait for the result (`error.Canceled` after `abort`, `error.SelfJoin` for a task awaiting its own handle), one task at a time: the last one that polled is woken; `tryResult`, `isFinished`, `abort`, `deinit` (detach) |
| `Context.waker()` → `Waker` | wake a task from anywhere (`wake`, `wakeByRef`, `clone`, `deinit`) |
| `Context.yieldNow()` | requeue behind other ready tasks |
| `Channel(T)` | bounded MPMC over caller storage (`buf.len == 0` = rendezvous): `send`, `recv`, `trySend`, `tryRecv`, `close`, `cancelSend`, `cancelRecv` |
| `LocalChannel(T)` | explicit current-thread channel, constructed with `init(cx, buf)` in its owner task; each operation checks owner runtime generation and OS thread and returns `WrongRuntime` / `WrongThread` rather than accessing foreign or stale storage; deadline variants available |
| `Semaphore` | FIFO counting semaphore (concurrency limits, backpressure): `acquire`, `tryAcquire`, `release`, `cancel` |
| `CompactSemaphore` | opt-in 8-byte waiter; same FIFO semantics, with `InvalidWaiter` if storage is outside the task’s first slab; use `Semaphore` for unrestricted valid task frames |
| `Runtime.liveTasks()` | live task frames (debug builds; for leak checks) |
| `Runtime.now()` | ns on the monotonic clock that timers use |
| `Timer` | one-shot timer embedded in a task: `sleepUntil(cx, deadline)`, `sleep(cx, ns)`, `cancel`, `isArmed` |
| `Sleep` | a task that is ready after `ns` (`Sleep.init(ns)`) |
| `Channel.recvDeadline` / `sendDeadline`, `Semaphore.acquireDeadline`, `JoinHandle.pollDeadline` | the same waits with a deadline; `error.Timeout` when it passes (a join that times out leaves the task running and the handle valid) |
| `IoSource` | readiness I/O on a non-blocking fd (sockets, pipes, ttys): `register`, `read`, `write`, `readable`, `writable`, `cancelWaits`, `deregister` |
| `Blocking(Ctx, Out, func)` / `FileRead` | run a blocking call on the blocking pool; `FileRead` is `pread` of a regular file; `cancel` in the `deinit` of a task that may be aborted |
| `Seq(Ctx)` | a task from a list of steps (`Ctx.steps`), each returning a `Flow`: `.pending`, `.next`, `.{ .jump = i }`, `.done`; `rt.into` stores a ready value |
| `Race(A, B)` / `All(A, B)` | run two tasks inside one task: first to finish (the loser's `deinit` runs) / both |
| `Runtime.monitorRescues()` | how often the monitor made a stuck worker's tasks stealable |

`Channel.send` / `recv` and `Semaphore.acquire` take a waiter that lives in the
task (`Channel(T).SendWaiter`, `RecvWaiter`, `Semaphore.Waiter`); pass the same
one on every poll until the call is ready. Waiting allocates nothing. A task
whose wait has ended may free the channel or semaphore if it owns it: the task
that woke it does not touch it any more. A value that was already handed to a
receiver when it is withdrawn (`cancelRecv`) goes to the next receiver or back
to the front of the buffer. It is lost if the buffer has filled up by then,
and always on a rendezvous channel with no other receiver.

### Timers, I/O and blocking work

```zig
const WithTimeout = struct {
    pub const Output = error{Timeout}!?u32;
    ch: *rt.Channel(u32),
    w: rt.Channel(u32).RecvWaiter = .{},
    t: rt.Timer = .{},
    deadline: u64 = 0,
    pub fn poll(self: *WithTimeout, cx: *rt.Context) rt.Poll(Output) {
        if (self.deadline == 0) self.deadline = cx.runtime().now() + 50 * std.time.ns_per_ms;
        return self.ch.recvDeadline(cx, &self.w, &self.t, self.deadline);
    }
    pub fn deinit(self: *WithTimeout) void { // when aborted
        _ = self.t.cancel();
        self.ch.cancelRecv(&self.w);
    }
};
```

* **Driver thread.** Each runtime has at most one driver thread. It starts
  lazily, on the first timer or `IoSource` (the same on `current_thread` and
  on a worker pool). Until then there is no extra thread, and the worker hot
  path does not touch the monitor. The driver owns the timers and the OS
  poller. It wakes tasks through the normal wake path: injector, then a
  parked worker.
* **Timers** are intrusive nodes of a pairing heap. Arming one allocates
  nothing, and the earliest deadline is exact. The driver sleeps in the poller
  until that deadline. Nothing busy-waits. A new earlier deadline pokes it.
  Precision is that of the OS sleep: about 1 ms on Linux with `epoll`, finer
  with `kqueue`.
* **Reactor.** `kqueue` on macOS and the BSDs (with `EVFILT_USER` to poke).
  `epoll`, edge-triggered, on Linux (with an `eventfd`). `IoSource.read` and
  `write` try the syscall first and wait for readiness only on `WouldBlock`.
  **Windows has no reactor yet** (no IOCP): `IoSource.register` returns
  `error.Unsupported`, while timers and the blocking pool work.
  **io_uring is not used.** It would add a completion-based path next to the
  readiness one, so readiness is shared by both Unix OSes.
* **Files.** Regular files are always "ready" to `kqueue` and `epoll`, so
  readiness cannot make them asynchronous. `FileRead` (and any
  `Blocking(Ctx, Out, func)`) runs the call on a lazily started blocking pool
  of up to 16 threads and wakes the task when it returns. This is a thread
  doing a blocking `pread`, not asynchronous file I/O. `Runtime.deinit` waits
  for running operations. A task that can be aborted while an operation is in
  flight calls `cancel` in its `deinit`. That drops a queued operation. A
  running one cannot be interrupted and writes into the task, so `cancel`
  waits for it.
* **Monitor.** Once the driver is running, while some worker is awake it
  checks every `monitor_interval_ns`. A worker can stay inside the same poll
  while it holds unpublished queue tasks (up to 7). The driver then publishes
  that tail and wakes a parked worker to steal them — the same idea as Go's
  sysmon, minus preemption. The LIFO slot stays local, as in tokio, so
  ping-pong and spawn+join do not pay an atomic on the wake path. `poll_seq`
  (a stuck-poll counter) is only stored after the driver has started.

### `Seq`, `Race`, `All`

```zig
const PingPong = rt.Seq(struct {
    pub const Output = u64;
    pub const steps = .{ send, recv };
    to: *rt.Channel(u64), from: *rt.Channel(u64), n: u64, i: u64 = 0, got: ?u64 = null,
    sw: rt.Channel(u64).SendWaiter = .{}, rw: rt.Channel(u64).RecvWaiter = .{},
    const C = @This();
    pub fn output(c: *C) u64 { return c.i; }
    fn send(c: *C, cx: *rt.Context) rt.Flow {
        if (c.i == c.n) return .done;
        return if (c.to.send(cx, &c.sw, c.i) == .pending) .pending else .next;
    }
    fn recv(c: *C, cx: *rt.Context) rt.Flow {
        if (rt.into(?u64, c.from.recv(cx, &c.rw), &c.got) == .pending) return .pending;
        c.i += 1;
        return .{ .jump = 0 };
    }
});
// r.blockOn(PingPong, .init(.{ .to = &a, .from = &b, .n = 1000 }))
```

`Seq` dispatches with an `inline` switch over the step index. Each step is a
direct call that the compiler can inline, so the code is the same as a
hand-written `switch (state)`. There is no function pointer and no allocation,
and the frame grows by one byte. The benchmarks run spawn + join and ping-pong
both ways: `spawnjoin1seq_*` and `pingpongseq_*`. The trade-off is the one
every stackless design has. A value that must survive a wait lives in the
context struct, not in a local variable.

A stackful mode (one stack per task, `await` anywhere) would need a stack per
task (KiBs instead of a 24 B frame) and a context switch per wait, so it is
not offered. `spindle.evented` already gives that model on `Io.Evented`.

`Race(A, B)` polls both tasks in the same task. They share one waker, so
nothing extra is spawned. The loser's `deinit` runs as soon as the winner is
ready. `Race(T, rt.Sleep)` is a timeout for any task. `All(A, B)` waits for
both.

## Scheduler

The design is the one tokio and Go use, written for stackless Zig tasks:

* **Persistent workers, started on demand.** `init` starts one thread. The
  others start when a parked worker would be woken and all that have a thread
  are awake, and then live until `deinit`. If a thread cannot be started, the
  runtime goes on with those it has. An idle worker spins for `spin_rounds`,
  then parks on a futex. At most half of the workers search
  for work at a time; a searcher that finds work wakes the next one.
* **Per-worker run queue** (256 slots, FIFO for the owner, so `yieldNow`
  really yields). Thieves take **half** of a random victim's queue with one
  CAS. A full queue moves half of itself to the shared **injector**, which also
  takes tasks spawned from outside the runtime; workers check it every 61 ticks.
* **Private tail.** The owner publishes its queue tail in batches of 8 (and
  after each poll on a multi-worker runtime) and checks room against a cached
  thief index, so a spawn loop touches no cache line other workers write. A
  single-worker runtime never publishes: there is nobody to steal.
* **Deferred spawn.** Child tasks enqueue instead of running arbitrary child
  code on the parent's stack. This preserves non-reentrancy on a single worker
  and avoids an unexpected dependency on a resource still held by the parent.
* **LIFO slot.** A task woken by the running task runs next on the same worker
  (at most 3 in a row before it goes to the queue). Channel ping-pong
  therefore never leaves the core and never wakes another thread.
* **Lazy notification.** A lone spawned task does not wake a parked worker: in
  spawn + join it is run by the same worker as soon as the parent waits. Two or
  more queued tasks, or a displaced LIFO task, wake one.
* **Task frames** (header + task, then the `Output` in the same bytes) come from
  per-worker free lists in 19 size classes (24 B … 16 KiB) backed by 64 KiB
  slabs. Canceled is a `join_waker` token, not an error union in the frame, so
  a `u64` task is 24 B. A slab is carved frame by frame, so memory nobody
  needed is never touched. A spawn allocates nothing in steady state; larger
  tasks use `gpa` directly.
* **16-byte header.** State bits and reference count share one word, so ending
  a task or waking it and dropping the reference is one atomic operation. The
  `poll` table is a 32-bit distance from a fixed symbol, and the runtime is
  recorded once per 64 KiB-aligned slab instead of in every task. The injector
  is a pointer ring; a free frame reuses `join_waker` as its list link.
* **Channels and semaphores** hand values and permits straight to the oldest
  waiter. The waker unlinks the waiter under the lock, releases the lock, and
  then wakes the task and publishes the result in the waiter; the woken task
  reads it without taking the lock again. `Channel` always takes the lock,
  even from a `current_thread` runtime, because external threads and other
  runtimes can share it. `LocalChannel` skips the data-path lock only after
  validating its explicit runtime and OS-thread owner. The semaphore waiter
  packs state in its next pointer and stores an explicit owner task pointer:
  large frames can span more than one slab, so masking a waiter's address
  cannot recover its task safely. `CompactSemaphore` explicitly checks the
  waiter lies inside its registered task and first slab before using the
  smaller representation; misplaced waiters are rejected, never dereferenced.

### Avoiding deadlocks

`blockOn` and `tryDeinit` fail immediately for scheduler workers and concurrent root/drain callers;
`JoinHandle.poll` consumes and rejects a self-join. `spawn` never synchronously
polls arbitrary child code on its parent's stack. Use a `LocalChannel` when
all participants run on a single owner OS thread, or `Channel` for cross-thread
communication. The local channel rejects foreign access even in ReleaseFast;
for waiting operations prefer the deadline variants when another task may
never send or release. These rules remove specific library-created deadlocks,
not arbitrary circular waits or user callbacks that block an OS thread. Zig
cannot statically prohibit passing a raw pointer to another thread; keep the
runtime, channel, waiter and context lifetimes valid, and use the checked API.
LocalChannel intentionally does not expose a typed inner Channel field; its
raw storage and other internal fields are not part of the supported API.


### Trade-offs

* Tasks are state machines, written by hand or with `Seq`. There is no
  `async`/`await` sugar in Zig 0.17.
* The LIFO slot is not stealable. Up to 7 unpublished tasks stay invisible to
  thieves until the poll returns, or — once the driver is running — until the
  monitor publishes them (1–2 `monitor_interval_ns` into a long poll). A task
  that spawns work and then computes for a long time is still better off
  calling `yieldNow` first.
* The reactor is readiness-based (`kqueue`/`epoll`). Windows has timers and
  the blocking pool but no socket reactor. File I/O goes through the blocking
  pool.
* There is at most one driver thread per runtime, started on the first timer
  or `IoSource`. A timer fired or a readiness event costs a cross-thread wake:
  injector, then futex, on the order of microseconds. tokio's workers poll the
  driver themselves. This design keeps the worker hot path free of driver
  checks until that first timer or I/O wait.
* `deinit` drops tasks that are still pending without running their `deinit`
  (their frames are freed). It stops the workers first, then the driver and
  the blocking pool.

## Memory

The documented task-facing methods, including `Context.runtime()`, are unchanged.
Low-level `rt.Header` fields and layout have changed: use `header.runtime()`
instead of `header.rt` on a runtime-owned header. Reference counts are packed
into `state`, and the vtable pointer is represented by a relative offset. Do not
construct headers or depend on their binary layout. In threaded mode, the
runtime starts one worker at initialization and other workers on demand,
continuing with the available workers if a later thread cannot be started.

On Linux, `zig build` also installs `bench-mem`, made from
[`bench/mem.zig`](../bench/mem.zig), which measures resident memory. The idle rows measure fresh idle after
`init` with no workload or warm-up; worker counts are configured maxima, not
the number of threads actually started. They do not measure a fully warmed
worker pool. x86_64 Linux, 4 CPUs:

| | RSS |
| --- | --- |
| idle runtime, `current_thread` | 72 KB |
| fresh idle runtime, 4 workers configured | 0.34 MB |
| fresh idle runtime, 16 workers configured | 0.38 MB |
| parked task: nothing | 24 B frame class; 30 B median incremental RSS in corrected paired measurement |
| parked task: semaphore, checked explicit owner | 54 B (corrected paired Linux measurement) |
| parked task: explicit `CompactSemaphore` | 38 B (corrected paired Linux measurement) |
| parked task: `Timer` | 48–80 B |

On Linux without libc, each thread that has started touches 264 KB, because
`std` gives every thread a 256 KB signal stack. The application (not a library)
can turn that off in its root file, and a thread then takes 8 KB:

```zig
pub const std_options: std.Options = .{ .signal_stack_size = null };
```

The price is that a stack overflow then ends in a plain segmentation fault
without a stack trace. A fresh idle runtime with 4 workers configured drops to 0.16 MB.

## Benchmarks

`zig build bench-rt` (ReleaseFast) runs the workloads of
[`bench/rt.zig`](../bench/rt.zig): yield switch, spawn + join one task at a
time, spawn 1M then join all, channel ping-pong (capacity 1), fan-out / fan-in
of 200k senders through a 1024-slot channel, and a skewed CPU load (1 % of
10k tasks are 100× heavier). Equivalent tokio and Go programs and the results
are in [`bench/results/rt-vs-tokio-go-darwin-arm64.md`](../bench/results/rt-vs-tokio-go-darwin-arm64.md).

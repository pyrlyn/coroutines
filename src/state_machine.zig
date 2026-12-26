//! Stackless coroutines as explicit state machines.
//!
//! A coroutine is any struct `T` with `pub fn step(self: *T) Step`. It keeps
//! its own progress in a state field and returns `.yield` to give control
//! back to the scheduler or `.done` when finished. Switching is a plain
//! function return + call: no allocation, no stack switching. Tasks live in
//! caller-provided storage (a slice of `T`).
const std = @import("std");

/// What a coroutine's `step` returns.
/// * `.yield` — not finished; the scheduler will call `step` again later.
/// * `.done`  — finished; `step` is never called on this task again.
pub const Step = enum { yield, done };

/// Returned by `runAll` / `runParallel` when the cancel flag was observed.
pub const Error = error{Canceled};

fn checkTask(comptime T: type) void {
    if (!@hasDecl(T, "step")) @compileError(@typeName(T) ++ " must declare `pub fn step(self: *" ++ @typeName(T) ++ ") Step`");
}

/// Runs every task round-robin until all are done, on the calling thread.
///
/// Params:
/// * `T` — coroutine type with `pub fn step(self: *T) Step`.
/// * `tasks` — caller-owned storage; nothing is allocated.
/// * `cancel` — optional flag; `null` = run to completion.
///
/// Returns the total number of `step` calls, or `error.Canceled`.
///
/// Note: the slice is **permuted in place** (finished tasks are swapped to the
/// end), so identify tasks by a field, not by their index.
///
/// ```zig
/// const Countdown = struct {
///     left: u32,
///     pub fn step(c: *Countdown) Step {
///         c.left -= 1;
///         return if (c.left == 0) .done else .yield;
///     }
/// };
/// var tasks: [3]Countdown = .{ .{ .left = 1 }, .{ .left = 2 }, .{ .left = 3 } };
/// const steps = try runAll(Countdown, &tasks, null); // steps == 6
/// ```
/// Finished tasks are moved to the end of `tasks` (the slice is permuted in
/// place, so tasks must not rely on their index). Returns the number of
/// `step` calls made. If `cancel` is set and becomes true, stops after the
/// current round and returns `error.Canceled`; unfinished tasks are then at
/// the front of `tasks`.
pub fn runAll(comptime T: type, tasks: []T, cancel: ?*const std.atomic.Value(bool)) Error!u64 {
    checkTask(T);
    var live = tasks.len;
    var steps: u64 = 0;
    while (live > 0) {
        if (cancel) |c| if (c.load(.acquire)) return error.Canceled;
        var i: usize = 0;
        while (i < live) {
            steps += 1;
            if (tasks[i].step() == .done) {
                live -= 1;
                std.mem.swap(T, &tasks[i], &tasks[live]);
            } else i += 1;
        }
    }
    return steps;
}

/// Options for `runParallel`. All fields have defaults: `.{}` is valid.
pub const ParallelOptions = struct {
    /// Total worker count including the calling thread. 0 = CPU count.
    threads: usize = 0,
    /// Tasks claimed from the shared queue at a time.
    chunk: usize = 64,
    /// Cooperative cancellation flag, checked between rounds.
    cancel: ?*const std.atomic.Value(bool) = null,
    /// Stack size for spawned workers. The calling thread keeps its own stack.
    stack_size: usize = worker_stack_size,
    /// Whether the calling thread works too. With `false` it only waits and
    /// all `threads` workers are spawned, so steps that need `stack_size` get
    /// it even when the caller's stack is smaller. Should no thread spawn at
    /// all, the caller works anyway: the tasks still have to run.
    caller_works: bool = true,
};

/// Default stack size for worker threads (steps run on it). 256 KiB fails
/// with glibc on aarch64 Linux, so stay at 1 MiB.
pub const worker_stack_size = 1024 * 1024;

/// Hard cap on worker threads; their handles live on the caller's stack.
pub const max_threads = 64;

threadlocal var current_worker: ?usize = null;

/// This thread's index in the innermost `runParallel` it is working in, in
/// `0..opts.threads`, or `null` outside one. A step has no other way to reach
/// per-worker state, such as an arena. A calling thread that works is index 0.
pub fn currentWorker() ?usize {
    return current_worker;
}

/// A half-open range of indices claimed from a `Cursor`.
pub const Range = struct { start: usize, end: usize };

/// Hands out `[0, total)` in chunks, each index exactly once, to any number of
/// threads. Lock-free: one `fetchAdd` per claim. This is `runParallel`'s work
/// queue, for loops over indices that are not coroutines. A claim synchronises
/// nothing, so what the items need must be visible before the threads start.
/// The fields are internal: make one with `init`.
///
/// ```zig
/// var cursor: Cursor = .init(items.len, 64);
/// // on every thread:
/// while (cursor.claim()) |r| for (items[r.start..r.end]) |*item| process(item);
/// ```
pub const Cursor = struct {
    next: std.atomic.Value(usize) = .init(0),
    total: usize,
    chunk: usize,

    /// `chunk` is clamped to `1..total`: a claim has to move the cursor, and a
    /// chunk near the top of `usize` would wrap it back to indices already
    /// handed out.
    pub fn init(total: usize, chunk: usize) Cursor {
        return .{ .total = total, .chunk = std.math.clamp(chunk, 1, @max(1, total)) };
    }

    /// The next chunk, or `null` when every index has been handed out.
    pub fn claim(c: *Cursor) ?Range {
        const start = c.next.fetchAdd(c.chunk, .monotonic);
        if (start >= c.total) return null;
        return .{ .start = start, .end = @min(start + c.chunk, c.total) };
    }

    /// Like `claim`, but the chunk shrinks towards 1 as the queue drains:
    /// `clamp(remaining / (2 * workers), 1, chunk)`. Early claims stay large
    /// (few atomics); the last ones are small, so no worker is left holding a
    /// big chunk while the others are idle. One `cmpxchg` loop per claim.
    pub fn claimTapered(c: *Cursor, workers: usize) ?Range {
        var start = c.next.load(.monotonic);
        while (start < c.total) {
            const size = std.math.clamp((c.total - start) / (2 * @max(1, workers)), 1, c.chunk);
            start = c.next.cmpxchgWeak(start, start + size, .monotonic, .monotonic) orelse
                return .{ .start = start, .end = start + size };
        }
        return null;
    }
};

/// Runs tasks on up to `opts.threads` OS threads (including the caller's),
/// never more than there are chunks of `opts.chunk` tasks.
///
/// Params: `T` and `tasks` as in `runAll`; `opts` see `ParallelOptions`.
/// Returns when every task is done (or `error.Canceled`); all threads have
/// been joined by then. Each task is stepped by exactly one thread, so a
/// task's own fields need no synchronisation; shared state does.
///
/// ```zig
/// try runParallel(Countdown, tasks, .{ .threads = 4, .chunk = 64 });
/// ```
/// Work distribution is a
/// lock-free queue: one `Cursor` over `tasks`; each worker claims a chunk
/// (`Cursor.claimTapered`: at most `opts.chunk`, smaller near the end)
/// and runs it round-robin to completion, then claims the next. Unlike
/// `runAll`, tasks larger than two words in chunks of up to 1024 are not
/// moved, so the slice keeps its order. The
/// calling thread works too unless `opts.caller_works` is
/// false. All spawned threads are joined before returning (deterministic
/// shutdown), also on cancellation. If a thread cannot be spawned, the run
/// continues with fewer workers.
pub fn runParallel(comptime T: type, tasks: []T, opts: ParallelOptions) Error!void {
    checkTask(T);
    const want = if (opts.threads == 0) (std.Thread.getCpuCount() catch 1) else opts.threads;
    var shared: Shared(T) = .{ .tasks = tasks, .cursor = .init(tasks.len, opts.chunk), .cancel = opts.cancel, .workers = 1 };
    // More workers than chunks would only spawn threads that find the queue empty.
    const chunks = (tasks.len + shared.cursor.chunk - 1) / shared.cursor.chunk;
    const n = @max(1, @min(want, max_threads, chunks));
    shared.workers = n;
    var handles: [max_threads]std.Thread = undefined;
    const first: usize = @intFromBool(opts.caller_works);
    var spawned: usize = 0;
    while (spawned + first < n) : (spawned += 1) {
        handles[spawned] = std.Thread.spawn(.{ .stack_size = opts.stack_size }, Shared(T).worker, .{ &shared, spawned + first }) catch break;
    }
    if (opts.caller_works or spawned == 0) shared.worker(0);
    for (handles[0..spawned]) |h| h.join();
    if (shared.canceled.load(.acquire)) return error.Canceled;
}

/// Largest chunk `runParallel` steps through an index array (2 KiB of stack).
const max_indexed = 1024;

/// Options for `Pool.init`. All fields have defaults: `.{}` is valid.
pub const PoolOptions = struct {
    /// Total worker count including the thread that calls `run`. 0 = CPU count.
    threads: usize = 0,
    /// Stack size for the pool's threads (steps run on it).
    stack_size: usize = worker_stack_size,
};

/// Options for `Pool.run`. All fields have defaults: `.{}` is valid.
pub const RunOptions = struct {
    /// Tasks claimed from the shared queue at a time.
    chunk: usize = 64,
    /// Cooperative cancellation flag, checked between rounds.
    cancel: ?*const std.atomic.Value(bool) = null,
};

/// Errors for the checked bulk entry point; invalid calls never publish work.
pub const PoolError = Error || error{ WrongThread, Reentrant };

/// Options for one-shot ranges (not state-machine tasks). Grain is clamped
/// to at least one; the final range can be shorter. The threshold is an
/// item-count policy, not a measured cost: choose it for the workload.
pub const RangeOptions = struct {
    grain: usize = 256,
    min_parallel_items: usize = 1024,
    cancel: ?*const std.atomic.Value(bool) = null,
};

fn rangeCanceled(cancel: ?*const std.atomic.Value(bool)) bool {
    return if (cancel) |c| c.load(.acquire) else false;
}

/// Long-lived worker threads for repeated `runParallel`-style runs.
///
/// `runParallel` spawns and joins its threads on every call; for many small
/// runs that is most of the cost. A `Pool` spawns them once; between runs
/// they spin briefly, then sleep on a futex (no CPU). `run` works like `runParallel` with
/// `caller_works = true`: the caller is worker 0.
///
/// Rules: a `Pool` must not move after `init` (threads hold a pointer to it);
/// only the initializing thread may run work or deinitialize the pool.
/// Reentry from a callback on the same pool is invalid. Legacy `run` /
/// `deinit` fail fast on violations; `runRange` returns a checked error.
/// Use an independent pool or `runParallel` for nested parallelism.
///
/// ```zig
/// var pool: Pool = undefined;
/// pool.init(io, .{});
/// defer pool.deinit();
/// for (batches) |batch| try pool.run(Task, batch, .{});
/// ```
pub const Pool = struct {
    io: std.Io,
    owner: std.Thread.Id,
    running: bool = false,
    handles: [max_threads]std.Thread = undefined,
    spawned: usize = 0,
    /// Bumped once per `run` (and by `deinit`); workers sleep on it.
    gen: std.atomic.Value(u32) = .init(0),
    /// Spawned workers still inside the current run; the caller sleeps on it.
    pending: std.atomic.Value(u32) = .init(0),
    stop: bool = false,
    job_ctx: *anyopaque = undefined,
    job_fn: *const fn (*anyopaque, usize) void = undefined,

    /// Polls of a flag before sleeping on its futex (a few microseconds).
    const spin_limit = 4096;

    /// Spawns `threads - 1` workers. Fewer if a spawn fails; the pool still works.
    /// `io` is used only to sleep and wake on futexes.
    pub fn init(p: *Pool, io: std.Io, opts: PoolOptions) void {
        p.* = .{ .io = io, .owner = std.Thread.getCurrentId() };
        const want = if (opts.threads == 0) (std.Thread.getCpuCount() catch 1) else opts.threads;
        const n = @max(1, @min(want, max_threads));
        while (p.spawned + 1 < n) : (p.spawned += 1) {
            p.handles[p.spawned] = std.Thread.spawn(.{ .stack_size = opts.stack_size }, loop, .{ p, p.spawned + 1 }) catch break;
        }
    }

    /// Wakes and joins every worker.
    pub fn deinit(p: *Pool) void {
        p.beginRun() catch @panic("Pool.deinit: wrong owner or nested run");
        p.stop = true;
        _ = p.gen.fetchAdd(1, .release);
        p.io.futexWake(u32, &p.gen.raw, std.math.maxInt(u32));
        for (p.handles[0..p.spawned]) |h| h.join();
        p.* = undefined;
    }

    /// Worker count including the caller of `run`.
    pub fn workers(p: *const Pool) usize {
        return p.spawned + 1;
    }

    /// Runs every task to completion on the pool, like `runParallel`.
    /// Returns when all workers are back asleep, or `error.Canceled`.
    pub fn run(p: *Pool, comptime T: type, tasks: []T, opts: RunOptions) Error!void {
        p.beginRun() catch @panic("Pool.run: wrong owner or nested run");
        defer p.running = false;
        checkTask(T);
        var shared: Shared(T) = .{ .tasks = tasks, .cursor = .init(tasks.len, opts.chunk), .cancel = opts.cancel, .workers = p.spawned + 1 };
        const Thunk = struct {
            fn work(ctx: *anyopaque, index: usize) void {
                const s: *Shared(T) = @ptrCast(@alignCast(ctx));
                s.worker(index);
            }
        };
        p.dispatch(&shared, Thunk.work);
        if (shared.canceled.load(.acquire)) return error.Canceled;
    }

    fn beginRun(p: *Pool) PoolError!void {
        // Only the owner may access the non-atomic running flag.
        if (std.Thread.getCurrentId() != p.owner) return error.WrongThread;
        if (p.running) return error.Reentrant;
        p.running = true;
    }

    /// Run each index of [0,total) exactly once as a fixed-grain range on
    /// the caller (worker 0) or the persistent workers. The callback may
    /// mutate disjoint items; shared state requires caller synchronization.
    /// Context and all callback borrows must remain valid until return.
    /// No callback survives return. Cancellation is cooperative between
    /// ranges; already claimed ranges may finish, and canceled work may
    /// be partial. The serial fast path keeps identical range boundaries.
    pub fn runRange(
        p: *Pool,
        comptime Context: type,
        ctx: Context,
        total: usize,
        comptime work: fn (Context, Range, usize) void,
        opts: RangeOptions,
    ) PoolError!void {
        try p.beginRun();
        defer p.running = false;
        if (rangeCanceled(opts.cancel)) return error.Canceled;
        const grain = @max(1, opts.grain);
        if (total == 0) return;
        if (p.spawned == 0 or total <= grain or total < opts.min_parallel_items) {
            const outer = current_worker;
            current_worker = 0;
            defer current_worker = outer;
            var start: usize = 0;
            while (start < total) {
                if (rangeCanceled(opts.cancel)) return error.Canceled;
                const end = start + @min(grain, total - start);
                work(ctx, .{ .start = start, .end = end }, 0);
                start = end;
            }
            if (rangeCanceled(opts.cancel)) return error.Canceled;
            return;
        }
        const Bulk = BulkShared(Context, work);
        var shared: Bulk = .{ .ctx = ctx, .total = total, .grain = grain, .cancel = opts.cancel };
        p.dispatch(&shared, Bulk.worker);
        if (rangeCanceled(opts.cancel) or shared.canceled.load(.acquire)) return error.Canceled;
    }

    fn dispatch(p: *Pool, ctx: *anyopaque, work: *const fn (*anyopaque, usize) void) void {
        p.job_ctx = ctx;
        p.job_fn = work;
        p.pending.store(@intCast(p.spawned), .monotonic);
        _ = p.gen.fetchAdd(1, .release);
        if (p.spawned > 0) p.io.futexWake(u32, &p.gen.raw, std.math.maxInt(u32));
        work(ctx, 0);
        var spins: usize = 0;
        while (true) {
            const left = p.pending.load(.acquire);
            if (left == 0) break;
            if (spins < spin_limit) {
                spins += 1;
                std.atomic.spinLoopHint();
                continue;
            }
            p.io.futexWaitUncancelable(u32, &p.pending.raw, left);
        }
    }

    fn loop(p: *Pool, index: usize) void {
        var seen: u32 = 0;
        while (true) {
            var g = p.gen.load(.acquire);
            // Back-to-back runs: a short spin catches the next run without a
            // futex sleep and wake-up; after that, sleep.
            var spins: usize = 0;
            while (g == seen and spins < spin_limit) : (spins += 1) {
                std.atomic.spinLoopHint();
                g = p.gen.load(.acquire);
            }
            while (g == seen) {
                p.io.futexWaitUncancelable(u32, &p.gen.raw, seen);
                g = p.gen.load(.acquire);
            }
            seen = g;
            if (p.stop) return;
            p.job_fn(p.job_ctx, index);
            if (p.pending.fetchSub(1, .acq_rel) == 1) p.io.futexWake(u32, &p.pending.raw, 1);
        }
    }
};

fn BulkShared(comptime Context: type, comptime work: fn (Context, Range, usize) void) type {
    return struct {
        ctx: Context,
        total: usize,
        grain: usize,
        cancel: ?*const std.atomic.Value(bool),
        next: std.atomic.Value(usize) = .init(0),
        canceled: std.atomic.Value(bool) = .init(false),

        // CAS saturation at total prevents wrap even for maxInt(usize).
        // Job publication and completion still use Pool's release/acquire
        // protocol; the cursor only allocates disjoint ranges.
        fn claim(s: *@This()) ?Range {
            var start = s.next.load(.monotonic);
            while (start < s.total) {
                const end = start + @min(s.grain, s.total - start);
                start = s.next.cmpxchgWeak(start, end, .monotonic, .monotonic) orelse
                    return .{ .start = start, .end = end };
            }
            return null;
        }

        fn worker(raw: *anyopaque, index: usize) void {
            const s: *@This() = @ptrCast(@alignCast(raw));
            const outer = current_worker;
            current_worker = index;
            defer current_worker = outer;
            while (true) {
                if (rangeCanceled(s.cancel)) {
                    s.canceled.store(true, .release);
                    return;
                }
                const range = s.claim() orelse return;
                work(s.ctx, range, index);
            }
        }
    };
}

fn Shared(comptime T: type) type {
    return struct {
        tasks: []T,
        cursor: Cursor,
        cancel: ?*const std.atomic.Value(bool),
        workers: usize,
        canceled: std.atomic.Value(bool) = .init(false),

        // Tasks bigger than two words are not moved: a finished task leaves the
        // round by overwriting its u16 index instead of swapping the whole `T`.
        const use_indexed = @sizeOf(T) > 2 * @sizeOf(usize);

        /// `runAll` over at most `max_indexed` tasks without permuting them.
        fn runIndexed(tasks: []T, cancel: ?*const std.atomic.Value(bool)) Error!u64 {
            var idx: [max_indexed]u16 = undefined;
            for (idx[0..tasks.len], 0..) |*x, i| x.* = @intCast(i);
            var live = tasks.len;
            var steps: u64 = 0;
            while (live > 0) {
                if (cancel) |c| if (c.load(.acquire)) return error.Canceled;
                var i: usize = 0;
                while (i < live) {
                    steps += 1;
                    if (tasks[idx[i]].step() == .done) {
                        live -= 1;
                        idx[i] = idx[live];
                    } else i += 1;
                }
            }
            return steps;
        }

        fn worker(s: *@This(), index: usize) void {
            // A step may run `runParallel` itself; its worker must get this index back.
            const outer = current_worker;
            current_worker = index;
            defer current_worker = outer;
            while (s.cursor.claimTapered(s.workers)) |r| {
                const chunk = s.tasks[r.start..r.end];
                const res = if (use_indexed and chunk.len <= max_indexed) runIndexed(chunk, s.cancel) else runAll(T, chunk, s.cancel);
                _ = res catch {
                    s.canceled.store(true, .release);
                    return;
                };
            }
        }
    };
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

const Counter = struct {
    id: u32,
    left: u32,
    acc: u64 = 0,
    thread: std.Thread.Id = 0,
    state: enum { start, run, finished } = .start,

    pub fn step(self: *Counter) Step {
        switch (self.state) {
            .start => {
                self.thread = std.Thread.getCurrentId();
                self.acc = self.id;
                self.state = .run;
                return .yield;
            },
            .run => {
                var i: u32 = 0;
                while (i < 64) : (i += 1) self.acc = self.acc *% 6364136223846793005 +% 1442695040888963407;
                self.left -= 1;
                if (self.left == 0) {
                    self.state = .finished;
                    return .done;
                }
                return .yield;
            },
            .finished => unreachable,
        }
    }
};

fn expected(id: u32, rounds: u32) u64 {
    var acc: u64 = id;
    for (0..rounds * 64) |_| acc = acc *% 6364136223846793005 +% 1442695040888963407;
    return acc;
}

test "runAll completes 10k tasks with interleaving" {
    const tasks = try testing.allocator.alloc(Counter, 10_000);
    defer testing.allocator.free(tasks);
    for (tasks, 0..) |*t, i| t.* = .{ .id = @intCast(i), .left = 1 + @as(u32, @intCast(i % 5)) };
    const steps = try runAll(Counter, tasks, null);
    var want: u64 = 0;
    for (0..tasks.len) |i| want += 2 + i % 5;
    try testing.expectEqual(want, steps);
    for (tasks) |t| {
        try testing.expect(t.state == .finished);
        try testing.expectEqual(expected(t.id, 1 + t.id % 5), t.acc);
    }
}

test "runParallel uses several threads and completes all tasks" {
    const tasks = try testing.allocator.alloc(Counter, 10_000);
    defer testing.allocator.free(tasks);
    for (tasks, 0..) |*t, i| t.* = .{ .id = @intCast(i), .left = 200 };
    try runParallel(Counter, tasks, .{ .threads = 4, .chunk = 16 });
    var ids: [4]std.Thread.Id = undefined;
    var distinct: usize = 0;
    for (tasks) |t| {
        try testing.expect(t.state == .finished);
        try testing.expectEqual(expected(t.id, 200), t.acc);
        if (std.mem.indexOfScalar(std.Thread.Id, ids[0..distinct], t.thread) == null) {
            try testing.expect(distinct < ids.len);
            ids[distinct] = t.thread;
            distinct += 1;
        }
    }
    if ((std.Thread.getCpuCount() catch 1) > 1) try testing.expect(distinct >= 2);
}

test "Cursor hands out every index once" {
    var c: Cursor = .init(10, 3);
    var seen: [10]u8 = @splat(0);
    while (c.claim()) |r| for (r.start..r.end) |i| {
        seen[i] += 1;
    };
    for (seen) |s| try testing.expectEqual(@as(u8, 1), s);
}

test "Cursor stays exhausted at any chunk size" {
    var empty: Cursor = .init(0, 0);
    try testing.expectEqual(@as(?Range, null), empty.claim());

    var zero: Cursor = .init(2, 0);
    try testing.expectEqual(@as(?Range, .{ .start = 0, .end = 1 }), zero.claim());
    try testing.expectEqual(@as(?Range, .{ .start = 1, .end = 2 }), zero.claim());
    try testing.expectEqual(@as(?Range, null), zero.claim());

    var huge: Cursor = .init(3, std.math.maxInt(usize) / 2 + 1);
    try testing.expectEqual(@as(?Range, .{ .start = 0, .end = 3 }), huge.claim());
    for (0..4) |_| try testing.expectEqual(@as(?Range, null), huge.claim());
}

const Claimer = struct {
    fn run(cursor: *Cursor, seen: []std.atomic.Value(u32)) void {
        while (cursor.claim()) |r| for (seen[r.start..r.end]) |*s| {
            _ = s.fetchAdd(1, .monotonic);
        };
    }
};

test "Cursor gives each index to one thread only" {
    const seen = try testing.allocator.alloc(std.atomic.Value(u32), 100_000);
    defer testing.allocator.free(seen);
    @memset(seen, .init(0));
    var cursor: Cursor = .init(seen.len, 7);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, Claimer.run, .{ &cursor, seen });
    for (threads) |t| t.join();
    for (seen) |*s| try testing.expectEqual(@as(u32, 1), s.load(.monotonic));
}

const Worked = struct {
    worker: ?usize = null,
    thread: std.Thread.Id = 0,

    pub fn step(self: *Worked) Step {
        self.worker = currentWorker();
        self.thread = std.Thread.getCurrentId();
        return .done;
    }
};

test "currentWorker numbers the workers and is null outside a run" {
    try testing.expectEqual(@as(?usize, null), currentWorker());
    var tasks: [256]Worked = @splat(.{});
    try runParallel(Worked, &tasks, .{ .threads = 4, .chunk = 1 });
    for (tasks) |t| {
        try testing.expect(t.worker.? < 4);
        if (t.thread == std.Thread.getCurrentId()) try testing.expectEqual(@as(?usize, 0), t.worker);
    }
    try testing.expectEqual(@as(?usize, null), currentWorker());
}

test "without caller_works every step stays off the calling thread" {
    var tasks: [256]Worked = @splat(.{});
    try runParallel(Worked, &tasks, .{ .threads = 3, .chunk = 1, .caller_works = false });
    for (tasks) |t| {
        try testing.expect(t.worker.? < 3);
        try testing.expect(t.thread != std.Thread.getCurrentId());
    }
}

const Deep = struct {
    reached: bool = false,

    pub fn step(self: *Deep) Step {
        var frame: [4 * worker_stack_size]u8 = undefined;
        @memset(&frame, 1);
        std.mem.doNotOptimizeAway(&frame);
        self.reached = true;
        return .done;
    }
};

test "stack_size reaches the workers" {
    var tasks: [8]Deep = @splat(.{});
    try runParallel(Deep, &tasks, .{ .threads = 2, .chunk = 1, .stack_size = 8 * worker_stack_size, .caller_works = false });
    for (tasks) |t| try testing.expect(t.reached);
}

const Nesting = struct {
    before: ?usize = null,
    after: ?usize = null,

    pub fn step(self: *Nesting) Step {
        self.before = currentWorker();
        var inner: [8]Worked = @splat(.{});
        runParallel(Worked, &inner, .{ .threads = 2, .chunk = 1 }) catch unreachable;
        self.after = currentWorker();
        return .done;
    }
};

test "a nested run gives the outer worker its index back" {
    var tasks: [8]Nesting = @splat(.{});
    try runParallel(Nesting, &tasks, .{ .threads = 2, .chunk = 1 });
    for (tasks) |t| {
        try testing.expect(t.before != null);
        try testing.expectEqual(t.before, t.after);
    }
}

const Forever = struct {
    n: u64 = 0,
    pub fn step(self: *Forever) Step {
        self.n += 1;
        return .yield;
    }
};

test "cancellation stops all workers and joins them" {
    var tasks: [256]Forever = @splat(.{});
    var cancel: std.atomic.Value(bool) = .init(false);
    const Stopper = struct {
        fn run(c: *std.atomic.Value(bool), t: []Forever) void {
            // wait until workers made progress, then cancel
            while (@atomicLoad(u64, &t[0].n, .monotonic) < 1000) std.atomic.spinLoopHint();
            c.store(true, .release);
        }
    };
    const th = try std.Thread.spawn(.{}, Stopper.run, .{ &cancel, &tasks });
    try testing.expectError(error.Canceled, runParallel(Forever, &tasks, .{ .threads = 3, .chunk = 256, .cancel = &cancel }));
    th.join();
    try testing.expectError(error.Canceled, runAll(Forever, &tasks, &cancel));
}

test "Pool runs many batches and shuts down" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var pool: Pool = undefined;
    pool.init(threaded.io(), .{ .threads = 4 });
    defer pool.deinit();
    var tasks: [256]Counter = undefined;
    for (0..200) |round| {
        for (&tasks, 0..) |*t, i| t.* = .{ .id = @intCast(i + round), .left = 3 };
        try pool.run(Counter, &tasks, .{ .chunk = 8 });
        for (tasks) |t| {
            try testing.expect(t.state == .finished);
            try testing.expectEqual(expected(t.id, 3), t.acc);
        }
    }
}

test "Pool.run observes cancel" {
    var threaded: std.Io.Threaded = .init(testing.allocator, .{});
    defer threaded.deinit();
    var pool: Pool = undefined;
    pool.init(threaded.io(), .{ .threads = 3 });
    defer pool.deinit();
    var cancel: std.atomic.Value(bool) = .init(true);
    var tasks: [64]Counter = undefined;
    for (&tasks, 0..) |*t, i| t.* = .{ .id = @intCast(i), .left = 5 };
    try testing.expectError(error.Canceled, pool.run(Counter, &tasks, .{ .cancel = &cancel }));
    cancel.store(false, .release);
    for (&tasks, 0..) |*t, i| t.* = .{ .id = @intCast(i), .left = 5 };
    try pool.run(Counter, &tasks, .{});
}

test "Cursor.claimTapered hands out every index once, shrinking to 1" {
    var c: Cursor = .init(1000, 64);
    var seen: [1000]bool = @splat(false);
    var last: usize = 64;
    while (c.claimTapered(4)) |r| {
        try testing.expect(r.end > r.start and r.end - r.start <= 64);
        last = r.end - r.start;
        for (seen[r.start..r.end]) |*b| {
            try testing.expect(!b.*);
            b.* = true;
        }
    }
    try testing.expectEqual(@as(usize, 1), last);
    for (seen) |b| try testing.expect(b);
}

const BulkTest = struct {
    hits: []std.atomic.Value(u32),
    grain: usize,
    valid: std.atomic.Value(bool) = .init(true),
    fn work(t: *BulkTest, range: Range, worker: usize) void {
        if (range.start >= range.end or range.end > t.hits.len or
            range.start % t.grain != 0 or range.end - range.start > t.grain or
            currentWorker() != worker) t.valid.store(false, .monotonic);
        for (t.hits[range.start..range.end]) |*hit| _ = hit.fetchAdd(1, .monotonic);
    }
};
test "Pool.runRange exactly once with serial and parallel paths" {
    var pool: Pool = undefined;
    pool.init(testing.io, .{ .threads = 4 });
    defer pool.deinit();
    var hits: [1031]std.atomic.Value(u32) = @splat(.init(0));
    var data: BulkTest = .{ .hits = &hits, .grain = 31 };
    const before = pool.gen.load(.monotonic);
    try pool.runRange(*BulkTest, &data, hits.len, BulkTest.work, .{ .grain = 31, .min_parallel_items = hits.len + 1 });
    try testing.expectEqual(before, pool.gen.load(.monotonic));
    for (&hits) |*hit| try testing.expectEqual(@as(u32, 1), hit.swap(0, .monotonic));
    try pool.runRange(*BulkTest, &data, hits.len, BulkTest.work, .{ .grain = 31, .min_parallel_items = 0 });
    try testing.expectEqual(before + @as(u32, @intFromBool(pool.workers() > 1)), pool.gen.load(.monotonic));
    for (&hits) |*hit| try testing.expectEqual(@as(u32, 1), hit.load(.monotonic));
    try testing.expect(data.valid.load(.monotonic));
    try testing.expectEqual(@as(?usize, null), currentWorker());
}

test "Pool.runRange boundary and cancellation" {
    const Ctx = struct {
        count: std.atomic.Value(usize) = .init(0),
        cancel: std.atomic.Value(bool) = .init(false),
        fn countRange(c: *@This(), _: Range, _: usize) void {
            _ = c.count.fetchAdd(1, .monotonic);
        }
        fn cancelRange(c: *@This(), range: Range, worker: usize) void {
            countRange(c, range, worker);
            c.cancel.store(true, .release);
        }
    };
    var pool: Pool = undefined;
    pool.init(testing.io, .{ .threads = 4 });
    defer pool.deinit();
    var c: Ctx = .{};
    try pool.runRange(*Ctx, &c, 0, Ctx.countRange, .{});
    try testing.expectEqual(@as(usize, 0), c.count.load(.monotonic));
    try pool.runRange(*Ctx, &c, 3, Ctx.countRange, .{ .grain = 0 });
    try testing.expectEqual(@as(usize, 3), c.count.swap(0, .monotonic));
    try pool.runRange(*Ctx, &c, std.math.maxInt(usize), Ctx.countRange, .{ .grain = std.math.maxInt(usize) - 1, .min_parallel_items = 0 });
    try testing.expectEqual(@as(usize, 2), c.count.swap(0, .monotonic));
    try testing.expectError(error.Canceled, pool.runRange(*Ctx, &c, 100, Ctx.cancelRange, .{ .grain = 10, .cancel = &c.cancel }));
    try testing.expectEqual(@as(usize, 1), c.count.swap(0, .monotonic));
    try testing.expectError(error.Canceled, pool.runRange(*Ctx, &c, 100, Ctx.countRange, .{ .cancel = &c.cancel }));
    try testing.expectEqual(@as(usize, 0), c.count.load(.monotonic));
    c.cancel.store(false, .release);
    try pool.runRange(*Ctx, &c, 1, Ctx.countRange, .{});
    try testing.expectEqual(@as(usize, 1), c.count.load(.monotonic));
}
test "Pool.runRange rejects foreign and nested calls without publication" {
    const Check = struct {
        pool: *Pool,
        result: ?PoolError = null,
        fn noop(_: void, _: Range, _: usize) void {}
        fn attempt(c: *@This()) void {
            c.pool.runRange(void, {}, 1, noop, .{}) catch |e| {
                c.result = e;
                return;
            };
        }
        fn nested(c: *@This(), _: Range, _: usize) void {
            c.attempt();
        }
    };
    var pool: Pool = undefined;
    pool.init(testing.io, .{ .threads = 2 });
    defer pool.deinit();
    var check: Check = .{ .pool = &pool };
    const before = pool.gen.load(.monotonic);
    const thread = try std.Thread.spawn(.{}, Check.attempt, .{&check});
    thread.join();
    try testing.expectEqual(@as(?PoolError, error.WrongThread), check.result);
    check.result = null;
    try pool.runRange(*Check, &check, 1, Check.nested, .{});
    try testing.expectEqual(@as(?PoolError, error.Reentrant), check.result);
    try testing.expectEqual(before, pool.gen.load(.monotonic));
}

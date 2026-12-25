//! `rt` — a work-stealing runtime for stackless tasks that can wait.
//!
//! A task is any struct `T` with
//!
//! ```zig
//! pub const Output = u64; // any type
//! pub fn poll(self: *T, cx: *rt.Context) rt.Poll(Output)
//! ```
//!
//! `poll` returns `.{ .ready = value }` when finished, or `.pending` after it
//! registered interest in something (a `JoinHandle`, a `Channel`, a
//! `Semaphore`, or a `Waker` it handed out). A pending task costs nothing
//! until it is woken: no thread waits for it, nothing polls it again.
//! An optional `pub fn deinit(self: *T) void` runs once, after the last poll
//! or when the task is aborted (unregister waiters there).
//!
//! Scheduler (the tokio / Go design, in Zig):
//! * a persistent pool of workers, started on demand; an idle worker spins
//!   briefly, then parks on a futex; at most half of the workers search for
//!   work at a time;
//! * each worker owns a 256-slot FIFO run queue; idle workers steal half of a
//!   random victim's queue; a shared injector takes tasks from outside the
//!   runtime and overflow;
//! * a task woken by the task that is running goes into the worker's LIFO
//!   slot and runs next, on the same core, with no wake-up of another
//!   thread: channel ping-pong never leaves the worker;
//! * task frames (header + task, then Output in the same bytes; canceled is a
//!   join_waker token) come from per-worker free lists backed by slabs:
//!   spawning allocates nothing in steady state.
//!
//! The runtime uses `std.Io` only to park threads (futex) and nothing else, so
//! it runs the same on `Io.Threaded` everywhere.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const queue_mod = @import("rt/queue.zig");
pub const sync = @import("rt/sync.zig");
pub const Channel = sync.Channel;
pub const LocalChannel = sync.LocalChannel;
pub const Semaphore = sync.Semaphore;
pub const CompactSemaphore = sync.CompactSemaphore;
pub const driver_mod = @import("rt/driver.zig");
pub const Timer = driver_mod.Timer;
pub const IoSource = driver_mod.IoSource;
pub const Blocking = driver_mod.Blocking;
pub const FileRead = driver_mod.FileRead;
pub const reactor_available = driver_mod.reactor_available;
const seq_mod = @import("rt/seq.zig");
pub const Flow = seq_mod.Flow;
pub const Seq = seq_mod.Seq;
pub const Race = seq_mod.Race;
pub const All = seq_mod.All;
pub const into = seq_mod.into;
pub const Sleep = seq_mod.Sleep;

/// Result of one `poll`.
pub fn Poll(comptime T: type) type {
    return union(enum) { pending, ready: T };
}

const cache_line = std.atomic.cache_line;

// Task state bits.
const SCHEDULED: u32 = 1; // in a run queue (or about to be)
const RUNNING: u32 = 2; // being polled
const NOTIFIED: u32 = 4; // woken while running: requeue after this poll
const COMPLETE: u32 = 8; // finished; never polled again
const CANCEL: u32 = 16; // abort requested
const ROOT: u32 = 32; // spawned by blockOn (fixed at spawn)
/// The rest of the word counts references, so that finishing a task or waking
/// one and dropping the reference is one atomic operation.
const REF: u32 = 64;

const join_none: usize = 0;
const join_done: usize = 1;
/// Finished by abort / CANCEL; `join_waker` pointers are ≥ 8, so 2 is free.
const join_canceled: usize = 2;

inline fn joinFinished(jw: usize) bool {
    return jw == join_done or jw == join_canceled;
}

/// Type-erased task header at the start of every frame. 16 bytes: the run
/// queue is a ring of pointers, the injector is a pointer ring, and a free
/// frame reuses `join_waker` as its list link.
pub const Header = extern struct {
    /// State bits and reference count.
    state: std.atomic.Value(u32),
    /// The task type's `VTable`, as a distance from `anchor`: 4 bytes instead
    /// of 8, and no relocation.
    vt: u32,
    /// 0 = nobody waits, 1 = complete, 2 = canceled; else the joiner's
    /// `*Header` (holding a ref). On the free list, the next free frame.
    join_waker: std.atomic.Value(usize),

    inline fn vtable(h: *const Header) *const VTable {
        const d: isize = @as(i32, @bitCast(h.vt));
        return @ptrFromInt(@intFromPtr(&anchor) +% @as(usize, @bitCast(d)));
    }
    /// The runtime is recorded once per block, not in every task.
    pub inline fn runtime(h: *const Header) *Runtime {
        const block: *const Block = @ptrFromInt(@intFromPtr(h) & ~@as(usize, slab_bytes - 1));
        return block.rt;
    }
};

const VTable = struct {
    run: *const fn (*Header) void,
    class: u8,

    inline fn distance(vt: *const VTable) u32 {
        const d: isize = @bitCast(@intFromPtr(vt) -% @intFromPtr(&anchor));
        return @bitCast(std.math.cast(i32, d) orelse @panic("rt: program image over 2 GiB"));
    }
};
const anchor: VTable = .{ .run = undefined, .class = 0 };

/// Handed to `poll`. Identifies the running task.
pub const Context = struct {
    header: *Header,
    requeue: bool = false,

    /// A waker for this task (takes a reference; call `wake` or `deinit`).
    pub fn waker(cx: *Context) Waker {
        _ = cx.header.state.fetchAdd(REF, .monotonic);
        return .{ .header = cx.header };
    }

    /// Asks to be polled again after other ready tasks. Return `.pending` after this.
    pub fn yieldNow(cx: *Context) void {
        cx.requeue = true;
    }

    pub fn runtime(cx: *Context) *Runtime {
        return cx.header.runtime();
    }
};

/// Wakes a pending task. Holds a reference to it, so it stays valid after the
/// task has finished.
pub const Waker = struct {
    header: *Header,

    /// Wakes and releases.
    pub fn wake(w: Waker) void {
        wakeWith(w.header, REF);
    }
    pub fn wakeByRef(w: *const Waker) void {
        wakeHeader(w.header);
    }
    pub fn clone(w: *const Waker) Waker {
        _ = w.header.state.fetchAdd(REF, .monotonic);
        return w.*;
    }
    pub fn deinit(w: Waker) void {
        unref(w.header);
    }
};

/// Internal: wake without a reference. Callers guarantee `h` is alive (it is
/// registered in a structure it must leave before it can finish).
pub fn wakeHeader(h: *Header) void {
    wakeWith(h, 0);
}

/// Wakes, and drops `refs` (0 or `REF`) in the same step.
inline fn wakeWith(h: *Header, refs: u32) void {
    var s = h.state.load(.acquire);
    std.debug.assert(s != FREE);
    while (true) {
        if (s & COMPLETE != 0) {
            if (refs != 0) unref(h);
            return;
        }
        const running = s & RUNNING != 0;
        const next = s | if (running) NOTIFIED else SCHEDULED;
        // Also when the bit is set already: a plain load could be ordered
        // before the caller's writes, and the poll that is about to start
        // would miss them. The read-modify-write either comes before the
        // worker's (which then sees the writes) or fails and looks again.
        // The task's own reference keeps the count above zero.
        s = h.state.cmpxchgWeak(s, next - refs, .acq_rel, .acquire) orelse {
            if (next != s and !running) h.runtime().schedule(h, .wake);
            return;
        };
    }
}

fn unref(h: *Header) void {
    const s = h.state.load(.acquire);
    std.debug.assert(s != FREE);
    // The only reference left is ours: nobody can take another one.
    if (s < 2 * REF or h.state.fetchSub(REF, .acq_rel) < 2 * REF) h.runtime().destroy(h);
}

fn complete(h: *Header, canceled: bool) void {
    const s = h.state.load(.acquire);
    // Detached and no waker left: nobody else can reach the task.
    if (s < 2 * REF) return h.runtime().destroy(h);
    const r = if (s & ROOT != 0) h.runtime() else null;
    const jw = h.join_waker.swap(if (canceled) join_canceled else join_done, .acq_rel);
    // Publish COMPLETE and release the worker's own ref before waking the
    // joiner. The joiner's separately retained reference is independent of
    // this frame; after the RMW the frame may be freed, so never touch it.
    if (h.state.fetchAdd(COMPLETE -% REF, .acq_rel) < 2 * REF) h.runtime().destroy(h);
    if (jw > join_canceled) wakeWith(@ptrFromInt(jw), REF);
    if (r) |rt| {
        // The blockOn handle still held a reference, so the frame is there;
        // once root_done is set the caller may free it.
        rt.root_done.store(1, .release);
        rt.io.futexWake(u32, &rt.root_done.raw, 1);
    }
}

/// After a `.pending` poll: back to idle, or requeue if woken meanwhile.
fn afterPending(h: *Header, requeue: bool) void {
    if (requeue) {
        // RUNNING(2) → SCHEDULED(1) in one RMW, matching `run`. A concurrent
        // NOTIFIED bit may stay; the next poll then requeues once more.
        _ = h.state.fetchSub(RUNNING - SCHEDULED, .acq_rel);
        h.runtime().schedule(h, .requeue);
        return;
    }
    var s = h.state.load(.acquire);
    while (true) {
        if (s & NOTIFIED != 0) {
            const ns = (s & ~(RUNNING | NOTIFIED)) | SCHEDULED;
            s = h.state.cmpxchgWeak(s, ns, .acq_rel, .acquire) orelse {
                h.runtime().schedule(h, .requeue);
                return;
            };
        } else {
            s = h.state.cmpxchgWeak(s, s & ~RUNNING, .acq_rel, .acquire) orelse return;
        }
    }
}

/// Outcome of a task: its output, cancellation, or a rejected self-join.
pub fn Result(comptime T: type) type {
    return error{ Canceled, SelfJoin }!T.Output;
}

fn Frame(comptime T: type) type {
    if (!@hasDecl(T, "poll") or !@hasDecl(T, "Output"))
        @compileError(@typeName(T) ++ " must declare `pub const Output` and `pub fn poll(*T, *rt.Context) rt.Poll(Output)`");
    return extern struct {
        const Self = @This();
        header: Header,
        /// The task until it completes, then its `Output`. Canceled is stored
        /// in `join_waker` (`join_canceled`), not as an error union, so a tiny
        /// task fits in a 24-byte frame.
        body: extern union { task: Raw(T), output: Raw(T.Output) },

        const size = @sizeOf(Self);
        const class: u8 = classFor(size, @alignOf(Self));
        const vtable: VTable = .{ .run = run, .class = class };

        fn task(f: *Self) *T {
            return @ptrCast(&f.body.task);
        }
        fn output(f: *Self) *T.Output {
            return @ptrCast(&f.body.output);
        }
        fn finish(f: *Self, canceled: bool, value: T.Output) void {
            if (@hasDecl(T, "deinit")) f.task().deinit();
            if (!canceled) f.output().* = value;
            complete(&f.header, canceled);
        }

        fn run(h: *Header) void {
            const f: *Self = @alignCast(@fieldParentPtr("header", h));
            // SCHEDULED -> RUNNING in one RMW (bit 0 set, bit 1 clear).
            const s = h.state.fetchAdd(RUNNING - SCHEDULED, .acquire);
            std.debug.assert(s & SCHEDULED != 0 and s & (RUNNING | COMPLETE) == 0);
            if (s & CANCEL != 0) return f.finish(true, undefined);
            var cx: Context = .{ .header = h };
            switch (f.task().poll(&cx)) {
                .ready => |v| f.finish(false, v),
                .pending => afterPending(h, cx.requeue),
            }
        }
    };
}

/// Storage for a `T` usable in an extern union.
fn Raw(comptime T: type) type {
    return extern struct { bytes: [@sizeOf(T)]u8 align(@alignOf(T)) };
}

/// Owner's handle to a spawned task: await its result, or abort it.
/// Drop it with `deinit` (detach) if the result is not needed.
pub fn JoinHandle(comptime T: type) type {
    return struct {
        const Self = @This();
        header: ?*Header,

        /// Poll for the result from inside a task. On `.ready` the handle is
        /// consumed.
        pub fn poll(self: *Self, cx: *Context) Poll(Result(T)) {
            const h = self.header.?;
            if (h == cx.header) {
                self.deinit();
                return .{ .ready = error.SelfJoin };
            }
            const me = @intFromPtr(cx.header);
            var jw = h.join_waker.load(.acquire);
            while (!joinFinished(jw)) {
                if (jw == me) return .pending;
                // Nobody waits yet, or the task that waited gave the handle
                // away: this task takes over.
                _ = cx.header.state.fetchAdd(REF, .monotonic);
                jw = h.join_waker.cmpxchgStrong(jw, me, .acq_rel, .acquire) orelse {
                    if (jw > join_canceled) unref(@ptrFromInt(jw));
                    return .pending;
                };
                _ = cx.header.state.fetchSub(REF, .monotonic); // we are running: not the last ref
            }
            // The result token is published before the completing worker
            // releases its own frame reference. Yield until COMPLETE so a
            // successful join cannot return while that worker still owns it.
            if (h.state.load(.acquire) & COMPLETE == 0) {
                cx.yieldNow();
                return .pending;
            }
            return .{ .ready = self.take() };
        }

        /// `poll` that gives up at `deadline` (see `Runtime.now`) with
        /// `error.Timeout`; the handle stays valid and the task keeps running.
        pub fn pollDeadline(self: *Self, cx: *Context, t: *Timer, deadline: u64) Poll(error{Timeout}!Result(T)) {
            switch (self.poll(cx)) {
                .ready => |r| {
                    _ = t.cancel();
                    return .{ .ready = r };
                },
                .pending => {},
            }
            if (t.sleepUntil(cx, deadline) == .pending) return .pending;
            const h = self.header.?;
            if (h.join_waker.cmpxchgStrong(@intFromPtr(cx.header), join_none, .acq_rel, .acquire)) |actual| {
                std.debug.assert(joinFinished(actual));
                if (h.state.load(.acquire) & COMPLETE == 0) {
                    cx.yieldNow();
                    return .pending;
                }
                return .{ .ready = self.take() };
            }
            _ = cx.header.state.fetchSub(REF, .monotonic); // running: not the last ref
            return .{ .ready = error.Timeout };
        }

        /// Non-blocking check; null while running.
        pub fn tryResult(self: *Self) ?Result(T) {
            const h = self.header.?;
            if (h.state.load(.acquire) & COMPLETE == 0) return null;
            std.debug.assert(joinFinished(h.join_waker.load(.acquire)));
            return self.take();
        }

        pub fn isFinished(self: *const Self) bool {
            return self.header.?.state.load(.acquire) & COMPLETE != 0;
        }

        fn take(self: *Self) Result(T) {
            const h = self.header.?;
            std.debug.assert(h.state.load(.acquire) & COMPLETE != 0);
            const f: *Frame(T) = @alignCast(@fieldParentPtr("header", h));
            const r: Result(T) = if (h.join_waker.load(.acquire) == join_canceled)
                error.Canceled
            else
                f.output().*;
            self.header = null;
            unref(h);
            return r;
        }

        /// Requests cancellation: the task is not polled again; its `deinit`
        /// runs and the result becomes `error.Canceled`. No effect once it
        /// has finished.
        pub fn abort(self: *Self) void {
            const h = self.header.?;
            _ = h.state.fetchOr(CANCEL, .acq_rel);
            wakeHeader(h);
        }

        /// Detach: the task keeps running; its frame is freed when it ends.
        pub fn deinit(self: *Self) void {
            if (self.header) |h| {
                // A registered joiner reference is released by `complete`.
                self.header = null;
                unref(h);
            }
        }
    };
}

// ---------------------------------------------------------------- frames ---

/// Close enough together to waste little. 24 B is a 16-byte header plus a u64.
const classes = [_]usize{ 24, 32, 48, 64, 80, 96, 128, 192, 256, 384, 512, 768, 1024, 1536, 2048, 3072, 4096, 8128, 16256 };
comptime {
    std.debug.assert(@sizeOf(Header) == 16);
}
const n_classes = classes.len;
const big_class: u8 = 0xff;
const slab_bytes = 64 * 1024;
const local_free_max = 256;

/// Alignment of the frames of a class (they are packed).
fn classAlign(size: usize) usize {
    return @min(cache_line, @as(usize, 1) << @intCast(@ctz(size)));
}
fn classFor(comptime size: usize, comptime alignment: usize) u8 {
    for (classes, 0..) |c, i| if (size <= c and alignment <= classAlign(c)) return @intCast(i);
    return big_class;
}

/// State value of a frame on a free list (debug check).
const FREE: u32 = 0xF7EE0000;

const FreeList = struct {
    head: ?*Header = null,
    count: usize = 0,
    /// Frames of the newest slab that were never used. They are handed out
    /// one by one, so memory nobody needed is never touched.
    fresh: usize = 0,
    fresh_end: usize = 0,

    fn push(l: *FreeList, h: *Header) void {
        if (std.debug.runtime_safety) h.state.raw = FREE;
        h.join_waker.raw = if (l.head) |n| @intFromPtr(n) else 0;
        l.head = h;
        l.count += 1;
    }
    fn pop(l: *FreeList) ?*Header {
        const h = l.head orelse return null;
        if (std.debug.runtime_safety and h.state.raw != FREE) std.debug.panic("frame {*} on a free list was overwritten", .{h});
        l.head = if (h.join_waker.raw == 0) null else @ptrFromInt(h.join_waker.raw);
        l.count -= 1;
        return h;
    }
    fn popFresh(l: *FreeList, size: usize) ?*Header {
        if (l.fresh == l.fresh_end) return null;
        const h: *Header = @ptrFromInt(l.fresh);
        l.fresh += size;
        return h;
    }
};

/// Start of every `slab_bytes`-aligned block of frames (a slab, or one
/// `big_class` frame): what the frames have in common.
const Block = struct {
    rt: *Runtime,
    prev: ?*Block = null,
    next: ?*Block,
    /// The allocation to free; empty for a slab inside a larger one.
    bytes: []align(slab_bytes) u8,
    /// Frame class of this slab (`big_class` for a single large frame).
    class: u8 = big_class,

    const big_offset = std.mem.alignForward(usize, @sizeOf(Block), cache_line);
};

/// Internal layout helpers; not a supported application API.
pub const internal = struct {
    /// Validate before storing a compact waiter. In particular, no arbitrary
    /// address is masked and dereferenced: the only metadata read here is from
    /// the task's known allocation, and the waiter must fit the same first slab.
    pub fn compactWaiterFits(h: *Header, p: *const anyopaque, size: usize) bool {
        const base = @intFromPtr(h);
        const addr = @intFromPtr(p);
        if (addr < base or addr - base < @sizeOf(Header)) return false;
        const slab = base & ~@as(usize, slab_bytes - 1);
        if (addr & ~@as(usize, slab_bytes - 1) != slab) return false;
        if (size > slab_bytes - (addr - slab)) return false;
        const block: *const Block = @ptrFromInt(slab);
        const size_limit = if (block.class == big_class) block.bytes.len - Block.big_offset else classes[block.class];
        const offset = addr - base;
        return offset <= size_limit and size <= size_limit - offset;
    }

    /// Only for a compact waiter which was validated at registration and remains
    /// embedded in the same live task until withdrawn. Never expose this as an
    /// unchecked operation on public pointers.
    pub fn compactWaiterOwner(p: *const anyopaque) *Header {
        const addr = @intFromPtr(p);
        const block_addr = addr & ~@as(usize, slab_bytes - 1);
        const block: *const Block = @ptrFromInt(block_addr);
        if (block.class == big_class) return @ptrFromInt(block_addr + Block.big_offset);
        const size = classes[block.class];
        const base = block_addr + std.mem.alignForward(usize, @sizeOf(Block), classAlign(size));
        return @ptrFromInt(base + (addr - base) / size * size);
    }
};

// ------------------------------------------------------------- injector ---

const Injector = struct {
    lock: sync.SpinLock = .{},
    buf: []?*Header = &.{},
    head: usize = 0,
    len: std.atomic.Value(usize) = .init(0),

    fn pushOne(inj: *Injector, r: *Runtime, h: *Header) void {
        inj.pushBatch(r, &.{h});
    }

    fn pushBatch(inj: *Injector, r: *Runtime, tasks: []const *Header) void {
        inj.lock.lock();
        defer inj.lock.unlock();
        const needed = inj.len.raw + tasks.len;
        if (needed > inj.buf.len) inj.grow(r, needed);
        const mask = inj.buf.len - 1; // capacity is always a power of two
        var i = (inj.head + inj.len.raw) & mask;
        for (tasks) |h| {
            inj.buf[i] = h;
            i = (i + 1) & mask;
        }
        _ = inj.len.fetchAdd(tasks.len, .seq_cst);
    }

    fn grow(inj: *Injector, r: *Runtime, needed: usize) void {
        const old = inj.buf;
        var n = if (old.len == 0) @as(usize, 256) else old.len * 2;
        while (n < needed) n *= 2;
        const neu = r.gpa.alloc(?*Header, n) catch @panic("rt: injector");
        var i: usize = 0;
        while (i < inj.len.raw) : (i += 1) neu[i] = old[(inj.head + i) & (old.len - 1)];
        if (old.len != 0) r.gpa.free(old);
        inj.buf = neu;
        inj.head = 0;
    }

    // Copy while locked, then return borrowed entries to the caller. Never
    // call a queue overflow callback while holding the injector lock.
    fn popBatch(inj: *Injector, out: []*Header) usize {
        if (inj.len.load(.seq_cst) == 0 or !inj.lock.tryLock()) return 0;
        defer inj.lock.unlock();
        const count = @min(inj.len.raw, out.len);
        if (count == 0) return 0;
        const mask = inj.buf.len - 1;
        for (out[0..count], 0..) |*item, i| item.* = inj.buf[(inj.head + i) & mask].?;
        inj.head = (inj.head + count) & mask;
        _ = inj.len.fetchSub(count, .seq_cst);
        return count;
    }

    // Only after quiescence, never between transient empty batches in a
    // producer/consumer burst: return the large, now unused pointer array.
    // Do not wait on producer activity or hold the idle-set lock here.
    fn trimIfEmpty(inj: *Injector, r: *Runtime) void {
        if (inj.len.load(.seq_cst) != 0 or !inj.lock.tryLock()) return;
        defer inj.lock.unlock();
        if (inj.len.raw == 0 and inj.buf.len * @sizeOf(?*Header) >= slab_bytes) {
            r.gpa.free(inj.buf);
            inj.buf = &.{};
            inj.head = 0;
        }
    }
};

// ----------------------------------------------------------------- idle ---

const Idle = struct {
    mutex: Io.Mutex = .init,
    searching: std.atomic.Value(u32) align(cache_line) = .init(0),
    num_idle: std.atomic.Value(u32) = .init(0),
    /// Stack of parked worker indices (guarded by `mutex`).
    stack: []u32 = &.{},
    is_idle: []bool = &.{},
    /// Workers whose thread could not be started; they are out of the game.
    failed: std.atomic.Value(u32) = .init(0),
};

// --------------------------------------------------------------- worker ---

const LocalQueue = queue_mod.LocalQueue(Header);

const Worker = struct {
    queue: LocalQueue = .{},
    rt: *Runtime align(cache_line),
    index: u32,
    /// Its thread; null until work first needs it (guarded by `Idle.mutex`).
    /// Workers without one sit at the bottom of the idle stack.
    thread: ?std.Thread = null,
    /// Runs next. Owner-only, like tokio's LIFO slot: the monitor does not
    /// take it, so a plain pointer stays off the atomic path.
    lifo: ?*Header = null,
    lifo_streak: u8 = 0,
    searching: bool = false,
    polling: bool = false,
    /// Odd while a task is being polled. The monitor samples this only after
    /// the driver thread has been started; the hot path does not touch it
    /// until then. Isolated so sampling does not bounce the LIFO / queue lines.
    poll_seq: std.atomic.Value(u32) align(cache_line) = .init(0),
    tick: u32 = 0,
    rng: u64,
    free: [n_classes]FreeList = @splat(.{}),
    park_word: std.atomic.Value(u32) align(cache_line) = .init(0),

    fn nextRandom(w: *Worker, n: u32) u32 {
        w.rng ^= w.rng << 13;
        w.rng ^= w.rng >> 7;
        w.rng ^= w.rng << 17;
        return @intCast(w.rng % n);
    }
};

threadlocal var tl_worker: ?*Worker = null;

/// Options for `Runtime.init`.
pub const Options = struct {
    /// Worker threads; 0 = CPU count. Ignored with `current_thread`.
    workers: usize = 0,
    /// No threads at all: `blockOn` runs the scheduler on the calling thread
    /// (tokio's `current_thread`).
    current_thread: bool = false,
    /// Stack size of each worker thread.
    stack_size: usize = 1024 * 1024,
    /// Spin rounds an idle worker makes before parking.
    spin_rounds: u32 = 64,
    /// How often the driver, once started, checks for a worker stuck in one
    /// long poll while holding unpublished tasks (0 = never). Multi-thread
    /// only. The driver itself starts on the first timer or `IoSource`, not
    /// in `init`.
    monitor_interval_ns: u64 = std.time.ns_per_ms,
};

pub const max_lifo_streak = 3;
/// Tasks a poll may push before they are made stealable.
const publish_batch = 8;
const injector_check_interval = 61;

var next_runtime_cookie: std.atomic.Value(usize) = .init(1);

pub const Runtime = struct {
    /// Unique identity across Runtime instances, including reuse of an address.
    generation: usize,
    gpa: Allocator,
    io: Io,
    opts: Options,
    workers: []Worker,
    injector: Injector = .{},
    idle: Idle = .{},
    shutdown_flag: std.atomic.Value(bool) = .init(false),
    root_done: std.atomic.Value(u32) = .init(0),
    block_on_active: std.atomic.Value(bool) = .init(false),
    pool_mutex: Io.Mutex = .init,
    pool: [n_classes]FreeList = @splat(.{}),
    slabs: ?*Block = null,
    /// Slabs of the newest allocation that are not in use yet.
    fresh_slabs: []align(slab_bytes) u8 = &.{},
    n_slabs: usize = 0,
    /// Frames of live `big_class` tasks (guarded by `pool_mutex`).
    big: ?*Block = null,
    /// Live task frames (debug builds only; for leak checks).
    live: std.atomic.Value(usize) = .init(0),
    drv: driver_mod.Driver = undefined,

    const track_live = std.debug.runtime_safety;

    /// Starts one worker; the others start when there is work for them. `r`
    /// must not move afterwards. `gpa` must be thread-safe.
    pub fn init(r: *Runtime, gpa: Allocator, io: Io, opts: Options) !void {
        const n: usize = if (opts.current_thread) 1 else if (opts.workers == 0) (std.Thread.getCpuCount() catch 1) else opts.workers;
        const generation = next_runtime_cookie.fetchAdd(1, .monotonic);
        if (generation == 0) @panic("rt: exhausted runtime identities");
        r.* = .{ .generation = generation, .gpa = gpa, .io = io, .opts = opts, .workers = &.{} };
        r.drv.init(r);
        r.workers = try gpa.alignedAlloc(Worker, .fromByteUnits(cache_line), n);
        errdefer gpa.free(r.workers);
        for (r.workers, 0..) |*w, i| w.* = .{ .rt = r, .index = @intCast(i), .rng = (0x9E3779B97F4A7C15 ^ (i *% 0xBF58476D1CE4E5B9)) | 1 };
        r.idle.stack = try gpa.alloc(u32, n);
        errdefer gpa.free(r.idle.stack);
        r.idle.is_idle = try gpa.alloc(bool, n);
        errdefer gpa.free(r.idle.is_idle);
        @memset(r.idle.is_idle, false);
        if (opts.current_thread) return;
        // The lowest index on top: it starts first.
        for (1..n) |k| {
            r.idle.stack[k - 1] = @intCast(n - k);
            r.idle.is_idle[k] = true;
        }
        r.idle.num_idle.raw = @intCast(n - 1);
        try r.startWorker(&r.workers[0]);
    }

    fn startWorker(r: *Runtime, w: *Worker) std.Thread.SpawnError!void {
        w.thread = try std.Thread.spawn(.{ .stack_size = r.opts.stack_size }, workerMain, .{w});
    }

    pub const DeinitError = error{ DeinitFromTask, BlockOnActive };

    /// Stops and joins the workers and frees all memory. Tasks still pending
    /// are dropped without running `deinit`. Fails fast on an invalid caller;
    /// use `tryDeinit` to handle that error. The caller owns the runtime's
    /// lifetime and must stop external spawners before destroying it.
    pub fn deinit(r: *Runtime) void {
        r.tryDeinit() catch |err| @panic(@errorName(err));
    }

    pub fn tryDeinit(r: *Runtime) DeinitError!void {
        // Joining workers from a scheduler task may wait for itself or a
        // different runtime with an outstanding dependency on this task.
        if (tl_worker != null) return error.DeinitFromTask;
        if (r.block_on_active.swap(true, .acq_rel)) return error.BlockOnActive;
        // Keep the gate closed after destruction (init resets it).
        // Workers first: a task in its last poll may still arm a timer or
        // submit blocking work, which starts the driver's threads.
        r.shutdown();
        for (r.workers) |*w| if (w.thread) |t| t.join();
        r.drv.deinit();
        while (r.big) |b| {
            r.big = b.next;
            r.gpa.free(b.bytes);
        }
        var s = r.slabs;
        while (s) |slab| {
            s = slab.next;
            r.gpa.free(slab.bytes);
        }
        r.gpa.free(r.idle.stack);
        r.gpa.free(r.idle.is_idle);
        r.gpa.free(r.workers);
        if (r.injector.buf.len != 0) r.gpa.free(r.injector.buf);
    }

    fn shutdown(r: *Runtime) void {
        {
            // Under the lock: no worker starts after this.
            r.idle.mutex.lockUncancelable(r.io);
            defer r.idle.mutex.unlock(r.io);
            r.shutdown_flag.store(true, .seq_cst);
        }
        for (r.workers) |*w| {
            w.park_word.store(1, .release);
            r.io.futexWake(u32, &w.park_word.raw, 1);
        }
    }

    /// True only while the calling OS thread is driving this current-thread runtime.
    pub fn isLocalWorker(r: *const Runtime) bool {
        const w = tl_worker orelse return false;
        return w.rt == r and r.opts.current_thread;
    }

    /// The driver (timers, reactor, blocking pool, monitor).
    pub fn driver(r: *Runtime) *driver_mod.Driver {
        return &r.drv;
    }

    /// Nanoseconds on the monotonic clock used by timers.
    pub fn now(r: *Runtime) u64 {
        return driver_mod.nowNs(r.io);
    }

    /// Whether some worker is not parked.
    pub fn anyWorkerAwake(r: *Runtime) bool {
        return r.idle.num_idle.load(.seq_cst) + r.idle.failed.load(.monotonic) < r.workers.len;
    }

    /// Times the monitor made a stuck worker's private tasks stealable.
    pub fn monitorRescues(r: *Runtime) usize {
        return r.drv.rescued.load(.monotonic);
    }

    /// Number of task frames alive (debug builds; 0 in release).
    pub fn liveTasks(r: *const Runtime) usize {
        return r.live.load(.acquire);
    }

    /// Spawns `task` and returns its handle. From a task of this runtime it
    /// goes to the current worker's queue; from elsewhere, to the injector.
    pub fn spawn(r: *Runtime, comptime T: type, task: T) Allocator.Error!JoinHandle(T) {
        const h = try r.spawnInner(T, task, true, false);
        return .{ .header = h };
    }

    /// Spawns without a handle.
    pub fn spawnDetached(r: *Runtime, comptime T: type, task: T) Allocator.Error!void {
        _ = try r.spawnInner(T, task, false, false);
    }

    fn spawnInner(r: *Runtime, comptime T: type, task: T, handle: bool, root: bool) Allocator.Error!*Header {
        const F = Frame(T);
        comptime std.debug.assert(@alignOf(F) <= cache_line);
        const mem = try r.allocFrame(F.class, F.size);
        const f: *F = @ptrCast(@alignCast(mem));
        f.header = .{
            .state = .init((if (root) SCHEDULED | ROOT else SCHEDULED) + if (handle) 2 * REF else REF),
            .vt = F.vtable.distance(),
            .join_waker = .init(join_none),
        };
        f.task().* = task;
        if (track_live) _ = r.live.fetchAdd(1, .monotonic);
        // Never call arbitrary child code on the parent's stack. The parent
        // may temporarily hold a resource the child needs; inline polling
        // would introduce reentrancy even on a current-thread runtime.
        r.schedule(&f.header, .spawn);
        return &f.header;
    }

    pub const BlockOnError = Allocator.Error || error{ Canceled, SelfJoin, BlockOnFromTask, BlockOnActive };

    /// Runs `task` to completion and returns its result. With
    /// `current_thread` the calling thread runs the scheduler meanwhile;
    /// otherwise it parks until a worker finishes the task. Calls from a
    /// scheduler worker and concurrent calls return errors, never wait.
    pub fn blockOn(r: *Runtime, comptime T: type, task: T) BlockOnError!T.Output {
        // Blocking any scheduler worker can deadlock even when the target is
        // another runtime (it may be waiting on the original worker).
        if (tl_worker != null) return error.BlockOnFromTask;
        if (r.block_on_active.swap(true, .acq_rel)) return error.BlockOnActive;
        defer r.block_on_active.store(false, .release);
        r.root_done.store(0, .release);
        if (r.opts.current_thread) {
            const prev = tl_worker;
            defer tl_worker = prev;
            tl_worker = &r.workers[0];
            var h: JoinHandle(T) = .{ .header = try r.spawnInner(T, task, true, true) };
            if (r.root_done.load(.acquire) == 0) r.workerLoop(&r.workers[0], &r.root_done);
            r.injector.trimIfEmpty(r);
            return h.tryResult().?;
        }
        var h: JoinHandle(T) = .{ .header = try r.spawnInner(T, task, true, true) };
        while (r.root_done.load(.acquire) == 0) r.io.futexWaitUncancelable(u32, &r.root_done.raw, 0);
        return h.tryResult().?;
    }

    const ScheduleKind = enum { spawn, wake, requeue };

    fn schedule(r: *Runtime, h: *Header, kind: ScheduleKind) void {
        if (tl_worker) |w| if (w.rt == r) {
            if (kind == .wake and w.polling) {
                // Run next on this core. A displaced task becomes stealable.
                if (w.lifo) |prev| {
                    w.lifo = h;
                    w.queue.push(prev, r, overflowToInjector);
                    if (r.workers.len > 1) {
                        w.queue.publish();
                        r.notifyParked();
                    }
                } else w.lifo = h;
                return;
            }
            w.queue.push(h, r, overflowToInjector);
            // Publish in batches; `runTask` publishes the rest after the poll.
            // A lone task is most likely run by this worker as soon as the
            // current one waits for it (spawn + join): waking another thread
            // for it would cost a futex syscall per spawn. One worker: nobody
            // steals, so the seq_cst store is wasted.
            if (r.workers.len > 1 and w.queue.unpublished() >= publish_batch) {
                w.queue.publish();
                r.notifyParked();
            }
            return;
        };
        r.injector.pushOne(r, h);
        r.notifyParked();
    }

    fn overflowToInjector(r: *Runtime, tasks: []const *Header) void {
        r.injector.pushBatch(r, tasks);
    }

    // ---- frames

    fn allocFrame(r: *Runtime, class: u8, size: usize) Allocator.Error!*anyopaque {
        if (class == big_class) {
            const m = try r.gpa.alignedAlloc(u8, .fromByteUnits(slab_bytes), Block.big_offset + size);
            const b: *Block = @ptrCast(m.ptr);
            r.pool_mutex.lockUncancelable(r.io);
            defer r.pool_mutex.unlock(r.io);
            b.* = .{ .rt = r, .next = r.big, .bytes = m, .class = big_class };
            if (r.big) |n| n.prev = b;
            r.big = b;
            return m.ptr + Block.big_offset;
        }
        if (tl_worker) |w| if (w.rt == r) {
            const l = &w.free[class];
            if (l.pop() orelse l.popFresh(classes[class])) |h| return h;
            return r.refill(&w.free[class], class);
        };
        r.pool_mutex.lockUncancelable(r.io);
        defer r.pool_mutex.unlock(r.io);
        const l = &r.pool[class];
        if (l.pop() orelse l.popFresh(classes[class])) |h| return h;
        return r.newSlabLocked(l, class);
    }

    fn refill(r: *Runtime, local: *FreeList, class: u8) Allocator.Error!*anyopaque {
        r.pool_mutex.lockUncancelable(r.io);
        defer r.pool_mutex.unlock(r.io);
        const g = &r.pool[class];
        var moved: usize = 0;
        while (moved < 64) : (moved += 1) local.push(g.pop() orelse break);
        if (local.pop()) |h| return h;
        return r.newSlabLocked(local, class);
    }

    fn newSlabLocked(r: *Runtime, list: *FreeList, class: u8) Allocator.Error!*anyopaque {
        if (r.fresh_slabs.len == 0) {
            // Ask for more at a time as the program grows.
            const n = std.math.clamp(r.n_slabs, 1, 16);
            const bytes = try r.gpa.alignedAlloc(u8, .fromByteUnits(slab_bytes), n * slab_bytes);
            r.n_slabs += n;
            const first: *Block = @ptrCast(bytes.ptr);
            first.* = .{ .rt = r, .next = r.slabs, .bytes = bytes, .class = class };
            r.slabs = first;
            r.fresh_slabs = bytes;
        }
        const base = r.fresh_slabs.ptr;
        r.fresh_slabs = @alignCast(r.fresh_slabs[slab_bytes..]);
        const block: *Block = @ptrCast(base);
        if (block != r.slabs) block.* = .{ .rt = r, .next = null, .bytes = &.{}, .class = class };
        block.class = class;
        const size = classes[class];
        const offset = std.mem.alignForward(usize, @sizeOf(Block), classAlign(size));
        list.fresh = @intFromPtr(base) + offset;
        list.fresh_end = list.fresh + (slab_bytes - offset) / size * size;
        return list.popFresh(size).?;
    }

    fn destroy(r: *Runtime, h: *Header) void {
        if (track_live) _ = r.live.fetchSub(1, .monotonic);
        const class = h.vtable().class;
        if (class == big_class) {
            const b: *Block = @ptrFromInt(@intFromPtr(h) - Block.big_offset);
            {
                r.pool_mutex.lockUncancelable(r.io);
                defer r.pool_mutex.unlock(r.io);
                if (b.prev) |q| q.next = b.next else r.big = b.next;
                if (b.next) |n| n.prev = b.prev;
            }
            r.gpa.free(b.bytes);
            return;
        }
        if (tl_worker) |w| if (w.rt == r) {
            const l = &w.free[class];
            l.push(h);
            if (l.count > local_free_max) {
                r.pool_mutex.lockUncancelable(r.io);
                defer r.pool_mutex.unlock(r.io);
                while (l.count > local_free_max / 2) r.pool[class].push(l.pop().?);
            }
            return;
        };
        r.pool_mutex.lockUncancelable(r.io);
        defer r.pool_mutex.unlock(r.io);
        r.pool[class].push(h);
    }

    // ---- workers

    fn workerMain(w: *Worker) void {
        w.rt.drv.workerBusy();
        w.rt.workerLoop(w, null);
    }

    fn workerLoop(r: *Runtime, w: *Worker, until: ?*std.atomic.Value(u32)) void {
        tl_worker = w;
        while (true) {
            if (r.shutdown_flag.load(.acquire)) return;
            if (until) |u| if (u.load(.acquire) != 0) return;
            if (r.nextLocal(w) orelse r.findWork(w)) |t| {
                r.runTask(w, t);
                continue;
            }
            var found: ?*Header = null;
            var i: u32 = 0;
            while (i < r.opts.spin_rounds) : (i += 1) {
                for (0..8) |_| std.atomic.spinLoopHint();
                found = r.findWork(w);
                if (found != null or r.shutdown_flag.load(.acquire)) break;
            }
            if (found) |t| {
                r.runTask(w, t);
                continue;
            }
            if (until) |u| if (u.load(.acquire) != 0) return;
            r.park(w);
        }
    }

    fn runTask(r: *Runtime, w: *Worker, t: *Header) void {
        if (w.searching) {
            w.searching = false;
            // The last searcher found work: get another one going.
            if (r.idle.searching.fetchSub(1, .seq_cst) == 1) r.notifyParked();
        }
        w.polling = true;
        // poll_seq is only for the stuck-worker monitor, which runs after the
        // driver starts (first timer or IoSource). Skip the stores until then
        // so spawn / ping-pong / yield do not pay two atomics per poll.
        const track = r.drv.isStarted();
        if (track) w.poll_seq.store(w.poll_seq.raw +% 1, .monotonic);
        t.vtable().run(t);
        if (track) w.poll_seq.store(w.poll_seq.raw +% 1, .monotonic);
        w.polling = false;
        if (w.queue.unpublished() != 0 and r.workers.len > 1) {
            w.queue.publish();
            if (w.queue.ownerLen() > 1 or w.lifo != null) r.notifyParked();
        }
    }

    fn nextLocal(r: *Runtime, w: *Worker) ?*Header {
        w.tick +%= 1;
        if ((r.workers.len > 1 or r.injector.len.load(.monotonic) != 0) and
            w.tick % injector_check_interval == 0)
        {
            if (r.takeInjector(w)) |t| return t;
        }
        if (w.lifo) |t| {
            w.lifo = null;
            if (w.lifo_streak < max_lifo_streak) {
                w.lifo_streak += 1;
                return t;
            }
            w.queue.push(t, r, overflowToInjector);
        }
        w.lifo_streak = 0;
        if (if (r.workers.len == 1) w.queue.popUnshared() else w.queue.pop()) |t| {
            if (r.workers.len > 1 and w.queue.ownerLen() != 0) {
                w.queue.publish();
                r.notifyParked();
            }
            return t;
        }
        return r.takeInjector(w);
    }

    fn takeInjector(r: *Runtime, w: *Worker) ?*Header {
        var batch: [queue_mod.capacity / 2]*Header = undefined;
        const available_room = w.queue.ownerRoom();
        const want = @min(batch.len, available_room + 1, r.injector.len.load(.monotonic) / r.workers.len + 1);
        const got = r.injector.popBatch(batch[0..want]);
        if (got == 0) return null;
        // Reserve by ownerRoom before taking the injector lock. No other
        // thread pushes this local queue; theft can only free more slots.
        // Append fitting entries with one tail store and no overflow callback.
        if (got > 1) w.queue.pushFittingBatch(batch[1..got]);
        if (r.workers.len > 1 and got > 1) {
            w.queue.publish();
            r.notifyParked();
        }
        return batch[0];
    }

    fn findWork(r: *Runtime, w: *Worker) ?*Header {
        const n: u32 = @intCast(r.workers.len);
        if (n > 1) {
            if (!w.searching) {
                // At most half of the workers search at once.
                const s = r.idle.searching.load(.seq_cst);
                if (2 * s >= n) return r.takeInjector(w);
                _ = r.idle.searching.fetchAdd(1, .seq_cst);
                w.searching = true;
            }
            const start = w.nextRandom(n);
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                const v = (start + i) % n;
                if (v == w.index) continue;
                if (r.workers[v].queue.stealInto(&w.queue)) |t| return t;
            }
        }
        return r.takeInjector(w);
    }

    fn anyWork(r: *Runtime) bool {
        if (r.injector.len.load(.seq_cst) != 0) return true;
        for (r.workers) |*v| if (!v.queue.isEmpty()) return true;
        return false;
    }

    fn park(r: *Runtime, w: *Worker) void {
        if (w.searching) {
            w.searching = false;
            if (r.idle.searching.fetchSub(1, .seq_cst) == 1 and r.anyWork()) return;
        }
        r.idle.mutex.lockUncancelable(r.io);
        r.idle.stack[r.idle.num_idle.load(.monotonic)] = w.index;
        r.idle.is_idle[w.index] = true;
        _ = r.idle.num_idle.fetchAdd(1, .seq_cst);
        r.idle.mutex.unlock(r.io);

        if (r.idle.num_idle.load(.seq_cst) + r.idle.failed.load(.monotonic) == r.workers.len) {
            r.injector.trimIfEmpty(r);
        }
        if (r.anyWork() or r.shutdown_flag.load(.seq_cst)) {
            if (r.unidle(w)) {
                r.drv.workerBusy();
                return;
            }
            // A notifier already took us: its token is on the way.
        }
        while (w.park_word.swap(0, .acquire) == 0) {
            r.io.futexWaitUncancelable(u32, &w.park_word.raw, 0);
        }
        // The notifier counted us as searching.
        if (!r.shutdown_flag.load(.acquire)) w.searching = true;
        r.drv.workerBusy();
    }

    /// Removes `w` from the idle set if it is still there.
    fn unidle(r: *Runtime, w: *Worker) bool {
        r.idle.mutex.lockUncancelable(r.io);
        defer r.idle.mutex.unlock(r.io);
        if (!r.idle.is_idle[w.index]) return false;
        const n = r.idle.num_idle.load(.monotonic);
        for (r.idle.stack[0..n], 0..) |v, i| if (v == w.index) {
            r.idle.stack[i] = r.idle.stack[n - 1];
            break;
        };
        r.idle.is_idle[w.index] = false;
        _ = r.idle.num_idle.fetchSub(1, .seq_cst);
        return true;
    }

    /// Gets one more worker going as a searcher, unless one already searches:
    /// wakes a parked one, or starts the thread of one that never ran.
    pub fn notifyParked(r: *Runtime) void {
        if (r.idle.searching.load(.seq_cst) != 0) return;
        if (r.idle.num_idle.load(.seq_cst) == 0) return;
        const v = r.claimIdle() orelse return;
        v.park_word.store(1, .release);
        r.io.futexWake(u32, &v.park_word.raw, 1);
    }

    /// Takes a worker off the idle stack and counts it as searching. Returns
    /// it if it has to be woken.
    fn claimIdle(r: *Runtime) ?*Worker {
        r.idle.mutex.lockUncancelable(r.io);
        defer r.idle.mutex.unlock(r.io);
        const n = r.idle.num_idle.load(.monotonic);
        if (n == 0 or r.idle.searching.load(.seq_cst) != 0) return null;
        const v = &r.workers[r.idle.stack[n - 1]];
        // With `current_thread` the worker is whoever called `blockOn`.
        const start = v.thread == null and !r.opts.current_thread;
        if (start and r.shutdown_flag.load(.monotonic)) return null;
        r.idle.is_idle[v.index] = false;
        _ = r.idle.num_idle.fetchSub(1, .seq_cst);
        _ = r.idle.searching.fetchAdd(1, .seq_cst);
        if (!start) return v;
        v.searching = true;
        r.startWorker(v) catch {
            // Every worker that has a thread is awake (the parked ones are
            // above this one on the stack) and looks for work before it
            // parks, so nothing is lost but parallelism.
            v.searching = false;
            _ = r.idle.searching.fetchSub(1, .seq_cst);
            _ = r.idle.failed.fetchAdd(1, .monotonic);
        };
        return null;
    }
};

test {
    _ = queue_mod;
    _ = sync;
    _ = driver_mod;
    _ = seq_mod;
    _ = @import("rt/tests.zig");
}

test "join completion token alone does not expose a still-owned frame" {
    const T = struct {
        pub const Output = void;
        pub fn poll(_: *@This(), _: *Context) Poll(void) {
            return .{ .ready = {} };
        }
    };
    // Model the precise intermediate publication state using headers only.
    // No result is taken or frame destroyed; the worker still holds its ref.
    var child: Header = .{ .state = .init(RUNNING + 2 * REF), .vt = 0, .join_waker = .init(join_done) };
    var parent: Header = .{ .state = .init(RUNNING + REF), .vt = 0, .join_waker = .init(join_none) };
    var h: JoinHandle(T) = .{ .header = &child };
    var cx: Context = .{ .header = &parent };
    try std.testing.expect(!h.isFinished());
    try std.testing.expect(h.tryResult() == null);
    try std.testing.expect(h.poll(&cx) == .pending);
    try std.testing.expect(cx.requeue);
    child.state.store(COMPLETE + REF, .release);
    try std.testing.expect(h.isFinished());
}

test "injector drains FIFO bursts and releases large empty rings" {
    const n = 9000;
    var r: Runtime = undefined;
    try r.init(std.testing.allocator, std.testing.io, .{ .current_thread = true });
    defer r.deinit();
    const headers = try std.testing.allocator.alloc(Header, n);
    defer std.testing.allocator.free(headers);
    const pointers = try std.testing.allocator.alloc(*Header, n);
    defer std.testing.allocator.free(pointers);
    for (headers, pointers) |*h, *p| p.* = h;
    r.injector.pushBatch(&r, pointers);
    try std.testing.expectEqual(@as(usize, n), r.injector.len.load(.acquire));
    var out: [128]*Header = undefined;
    var offset: usize = 0;
    while (offset < n) {
        const got = r.injector.popBatch(&out);
        try std.testing.expect(got > 0);
        for (out[0..got], pointers[offset..][0..got]) |actual, expected| try std.testing.expectEqual(expected, actual);
        offset += got;
    }
    try std.testing.expectEqual(@as(usize, 0), r.injector.len.load(.acquire));
    try std.testing.expect(r.injector.buf.len >= n); // warm until idle, not on every empty batch
    r.injector.trimIfEmpty(&r);
    try std.testing.expectEqual(@as(usize, 0), r.injector.buf.len);
    // Empty-to-nonempty after trimming must still work.
    r.injector.pushOne(&r, pointers[0]);
    try std.testing.expectEqual(@as(usize, 1), r.injector.popBatch(&out));
    try std.testing.expectEqual(pointers[0], out[0]);
}

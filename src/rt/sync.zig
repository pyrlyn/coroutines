//! Waiting primitives for `rt` tasks: `Channel` (bounded MPMC with direct
//! handoff) and `Semaphore` (FIFO, permits handed straight to waiters).
//!
//! Waiters are intrusive: the task keeps a `Waiter` in its own struct and
//! passes it on every poll, so waiting allocates nothing. A task that may be
//! aborted while waiting must call `cancel*` for its waiter in `deinit`.
//!
//! A waker takes the waiter off its list under the primitive's lock, lets go
//! of the lock, and only then wakes the task and publishes the result in the
//! waiter. A wait that ended therefore touches nothing but the waiter: the
//! task may free the primitive if it owns it, and does not care if the waker
//! has freed it.
const std = @import("std");
const rt = @import("../rt.zig");
const Context = rt.Context;
const Header = rt.Header;
const Poll = rt.Poll;
const Timer = @import("driver.zig").Timer;

/// Short critical sections only: spin, then yield the thread.
pub const SpinLock = struct {
    state: std.atomic.Value(u32) = .init(0),

    pub fn lock(l: *SpinLock) void {
        if (l.state.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) return;
        l.lockSlow();
    }
    fn lockSlow(l: *SpinLock) void {
        @branchHint(.cold);
        var backoff: u32 = 1;
        var rounds: u32 = 0;
        while (true) {
            while (l.state.load(.monotonic) != 0) {
                if (rounds < 64) {
                    for (0..backoff) |_| std.atomic.spinLoopHint();
                    if (backoff < 64) backoff *= 2;
                    rounds += 1;
                } else std.Thread.yield() catch {};
            }
            if (l.state.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) return;
        }
    }
    pub fn tryLock(l: *SpinLock) bool {
        return l.state.load(.monotonic) == 0 and l.state.cmpxchgStrong(0, 1, .acquire, .monotonic) == null;
    }
    pub fn unlock(l: *SpinLock) void {
        l.state.store(0, .release);
    }
};

/// Intrusive singly linked FIFO. Cancel scans from the head (waiters are
/// few relative to the cost of an extra pointer in every parked task).
fn List(comptime Node: type) type {
    return struct {
        const Self = @This();
        head: ?*Node = null,
        tail: ?*Node = null,

        fn pushBack(l: *Self, n: *Node) void {
            n.next = null;
            if (l.tail) |t| t.next = n else l.head = n;
            l.tail = n;
        }
        fn popFront(l: *Self) ?*Node {
            const n = l.head orelse return null;
            l.head = n.next;
            if (l.tail == n) l.tail = null;
            n.next = null;
            return n;
        }
        fn remove(l: *Self, n: *Node) void {
            if (l.head == n) {
                _ = l.popFront();
                return;
            }
            var it = l.head;
            while (it) |p| {
                if (p.next == n) {
                    p.next = n.next;
                    if (l.tail == n) l.tail = p;
                    n.next = null;
                    return;
                }
                it = p.next;
            }
        }
    };
}

/// `waking`: off the list, and the waker is about to publish `done` or
/// `closed`. Seen for a few instructions, by a task that polls or cancels for
/// another reason at that very moment.
pub const WaitState = enum(u8) { idle, waiting, waking, done, closed };

/// Marks a waiter that was just taken off its list (under the lock).
inline fn claim(w: anytype) void {
    @atomicStore(WaitState, &w.state, .waking, .monotonic);
}

/// Completes a claimed waiter, after the lock was released: wake the task
/// first, then publish the state. Once the state is published the task may
/// finish, so nothing may be touched afterwards. Until then it waits in
/// `outcome`, which is what keeps it alive for the waker.
inline fn finish(w: anytype, state: WaitState) void {
    rt.wakeHeader(w.task.?);
    @atomicStore(WaitState, &w.state, state, .release);
}

/// The state of the calling task's own waiter; never `waking`. Needs no lock:
/// a task that still reads `waiting` is notified by the wake that follows.
inline fn outcome(w: anytype) WaitState {
    const s = @atomicLoad(WaitState, &w.state, .acquire);
    return if (s == .waking) outcomeSlow(&w.state) else s;
}
fn outcomeSlow(state: *const WaitState) WaitState {
    @branchHint(.cold);
    var rounds: u32 = 0;
    while (true) : (rounds +|= 1) {
        const s = @atomicLoad(WaitState, state, .acquire);
        if (s != .waking) return s;
        if (rounds < 256) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
    }
}

/// Ends the calling task's wait, whatever became of it, and resets the
/// waiter. Returns `waiting` if it was still on `list` (and took it off).
fn withdraw(lock: *SpinLock, list: anytype, w: anytype) WaitState {
    if (outcome(w) == .waiting) {
        lock.lock();
        defer lock.unlock();
        if (@atomicLoad(WaitState, &w.state, .monotonic) == .waiting) {
            list.remove(w);
            w.state = .idle;
            return .waiting;
        }
    }
    const s = outcome(w);
    w.state = .idle;
    return s;
}

/// Bounded multi-producer multi-consumer channel. `buf` is caller storage;
/// `buf.len == 0` makes a rendezvous channel. A send to a waiting receiver
/// hands the value over directly and wakes it into the sender's worker LIFO
/// slot. A full channel parks senders (backpressure) without a thread.
pub fn Channel(comptime T: type) type {
    return struct {
        const Self = @This();

        lock: SpinLock = .{},
        buf: []T,
        head: usize = 0,
        len: usize = 0,
        closed: bool = false,
        receivers: List(RecvWaiter) = .{},
        senders: List(SendWaiter) = .{},

        pub const RecvWaiter = struct {
            next: ?*RecvWaiter = null,
            task: ?*Header = null,
            state: WaitState = .idle,
            value: T = undefined,
        };
        pub const SendWaiter = struct {
            next: ?*SendWaiter = null,
            task: ?*Header = null,
            state: WaitState = .idle,
            value: T = undefined,
        };

        pub fn init(buf: []T) Self {
            return .{ .buf = buf };
        }

        /// Sends `v`. While `.pending`, poll again with the same waiter (the
        /// value is already stored in it; `v` is ignored).
        pub fn send(c: *Self, cx: *Context, w: *SendWaiter, v: T) Poll(error{Closed}!void) {
            return c.sendImpl(cx, w, v, false);
        }

        fn sendImpl(c: *Self, cx: *Context, w: *SendWaiter, v: T, comptime local: bool) Poll(error{Closed}!void) {
            switch (outcome(w)) {
                .done => {
                    w.state = .idle;
                    return .{ .ready = {} };
                },
                .closed => {
                    w.state = .idle;
                    return .{ .ready = error.Closed };
                },
                .waiting => return .pending,
                .idle, .waking => {},
            }
            const held = c.enter(local);
            if (c.closed) {
                c.leave(held);
                return .{ .ready = error.Closed };
            }
            if (c.pushAndUnlock(v, held)) return .{ .ready = {} };
            defer c.leave(held);
            w.value = v;
            w.task = cx.header;
            w.state = .waiting;
            c.senders.pushBack(w);
            return .pending;
        }

        /// Receives a value; `null` once the channel is closed and drained.
        pub fn recv(c: *Self, cx: *Context, w: *RecvWaiter) Poll(?T) {
            return c.recvImpl(cx, w, false);
        }

        fn recvImpl(c: *Self, cx: *Context, w: *RecvWaiter, comptime local: bool) Poll(?T) {
            switch (outcome(w)) {
                .done => {
                    w.state = .idle;
                    return .{ .ready = w.value };
                },
                .closed => {
                    w.state = .idle;
                    return .{ .ready = null };
                },
                .waiting => return .pending,
                .idle, .waking => {},
            }
            const held = c.enter(local);
            if (c.popAndUnlock(held)) |v| return .{ .ready = v };
            defer c.leave(held);
            if (c.closed) return .{ .ready = null };
            w.task = cx.header;
            w.state = .waiting;
            c.receivers.pushBack(w);
            return .pending;
        }

        /// `recv` that gives up at `deadline` (see `Runtime.now`) with
        /// `error.Timeout`. `t` is the task's timer, used for this wait only.
        pub fn recvDeadline(c: *Self, cx: *Context, w: *RecvWaiter, t: *Timer, deadline: u64) Poll(error{Timeout}!?T) {
            return c.recvDeadlineImpl(cx, w, t, deadline, false);
        }
        fn recvDeadlineImpl(c: *Self, cx: *Context, w: *RecvWaiter, t: *Timer, deadline: u64, comptime local: bool) Poll(error{Timeout}!?T) {
            switch (c.recvImpl(cx, w, local)) {
                .ready => |v| {
                    _ = t.cancel();
                    return .{ .ready = v };
                },
                .pending => {},
            }
            if (t.sleepUntil(cx, deadline) == .pending) return .pending;
            return .{
                .ready = switch (withdraw(&c.lock, &c.receivers, w)) {
                    .done => w.value, // delivered just in time
                    .closed => null,
                    .waiting, .waking, .idle => error.Timeout,
                },
            };
        }

        /// `send` that gives up at `deadline` with `error.Timeout` (the
        /// value is then not sent).
        pub fn sendDeadline(c: *Self, cx: *Context, w: *SendWaiter, v: T, t: *Timer, deadline: u64) Poll(error{ Closed, Timeout }!void) {
            return c.sendDeadlineImpl(cx, w, v, t, deadline, false);
        }
        fn sendDeadlineImpl(c: *Self, cx: *Context, w: *SendWaiter, v: T, t: *Timer, deadline: u64, comptime local: bool) Poll(error{ Closed, Timeout }!void) {
            switch (c.sendImpl(cx, w, v, local)) {
                .ready => |r| {
                    _ = t.cancel();
                    return .{ .ready = r };
                },
                .pending => {},
            }
            if (t.sleepUntil(cx, deadline) == .pending) return .pending;
            return .{ .ready = switch (withdraw(&c.lock, &c.senders, w)) {
                .done => {},
                .closed => error.Closed,
                .waiting, .waking, .idle => error.Timeout,
            } };
        }

        /// Never waits. `error.Full` when there is neither room nor a receiver.
        pub fn trySend(c: *Self, v: T) error{ Closed, Full }!void {
            return c.trySendImpl(v, false);
        }
        fn trySendImpl(c: *Self, v: T, comptime local: bool) error{ Closed, Full }!void {
            const held = c.enter(local);
            if (!c.closed and c.pushAndUnlock(v, held)) return;
            defer c.leave(held);
            return if (c.closed) error.Closed else error.Full;
        }

        /// Never waits. `error.Empty` or `error.Closed` (closed and drained).
        pub fn tryRecv(c: *Self) error{ Closed, Empty }!T {
            return c.tryRecvImpl(false);
        }
        fn tryRecvImpl(c: *Self, comptime local: bool) error{ Closed, Empty }!T {
            const held = c.enter(local);
            if (c.popAndUnlock(held)) |v| return v;
            defer c.leave(held);
            return if (c.closed) error.Closed else error.Empty;
        }

        /// Index of the `n`th buffered value, `n <= buf.len`. No division:
        /// this runs with the lock held.
        inline fn slot(c: *const Self, n: usize) usize {
            const i = c.head + n;
            return if (i >= c.buf.len) i - c.buf.len else i;
        }

        fn enter(c: *Self, comptime local: bool) bool {
            if (local) return false;
            c.lock.lock();
            return true;
        }
        fn leave(c: *Self, held: bool) void {
            if (held) c.lock.unlock();
        }

        /// Hands `v` to a waiting receiver.
        fn handOver(c: *Self, r: *RecvWaiter, v: T, held: bool) void {
            r.value = v;
            claim(r);
            c.leave(held);
            finish(r, .done);
        }

        /// Called with the lock held when `held`. True: `v` was taken and the
        /// lock is released. False: no room, and the lock is still held.
        fn pushAndUnlock(c: *Self, v: T, held: bool) bool {
            if (c.receivers.popFront()) |r| {
                c.handOver(r, v, held);
                return true;
            }
            if (c.len < c.buf.len) {
                c.buf[c.slot(c.len)] = v;
                c.len += 1;
                c.leave(held);
                return true;
            }
            return false;
        }

        /// Called with the lock held when `held`. A value: the lock is
        /// released. `null`: nothing to take, and the lock is still held.
        fn popAndUnlock(c: *Self, held: bool) ?T {
            const s = c.senders.popFront();
            var v: T = undefined;
            if (c.len > 0) {
                v = c.buf[c.head];
                c.head = c.slot(1);
                if (s) |w| {
                    c.buf[c.slot(c.len - 1)] = w.value;
                } else c.len -= 1;
            } else {
                v = (s orelse return null).value; // rendezvous
            }
            if (s) |w| claim(w);
            c.leave(held);
            if (s) |w| finish(w, .done);
            return v;
        }

        /// Wakes every waiter: receivers get `null` after the buffer drains,
        /// senders get `error.Closed`.
        pub fn close(c: *Self) void {
            c.lock.lock();
            c.closed = true;
            const receivers = c.receivers.head;
            const senders = c.senders.head;
            c.receivers = .{};
            c.senders = .{};
            claimAll(receivers);
            claimAll(senders);
            c.lock.unlock();
            closeAll(receivers);
            closeAll(senders);
        }
        fn claimAll(first: anytype) void {
            var it = first;
            while (it) |w| : (it = w.next) claim(w);
        }
        fn closeAll(first: anytype) void {
            var it = first;
            while (it) |w| {
                it = w.next; // `w` may be gone once it is finished
                finish(w, .closed);
            }
        }

        /// Withdraws a waiting receiver (call from the task's `deinit`). A
        /// value already handed to it goes to the next receiver or back to
        /// the front of the buffer. If the buffer is full by then (always so
        /// for a rendezvous channel) the value is dropped.
        pub fn cancelRecv(c: *Self, w: *RecvWaiter) void {
            if (withdraw(&c.lock, &c.receivers, w) != .done) return;
            c.lock.lock();
            if (c.receivers.popFront()) |r| return c.handOver(r, w.value, true);
            defer c.lock.unlock();
            if (c.len < c.buf.len) {
                c.head = (c.head + c.buf.len - 1) % c.buf.len;
                c.buf[c.head] = w.value;
                c.len += 1;
            }
        }

        /// Withdraws a waiting sender; its value is not sent.
        pub fn cancelSend(c: *Self, w: *SendWaiter) void {
            _ = withdraw(&c.lock, &c.senders, w);
        }
    };
}

// Thread IDs can be recycled after exit. Assign each thread a monotonic
// process-local identity once, and use TLS on the fast path.
var next_thread_cookie: std.atomic.Value(usize) = .init(1);
threadlocal var local_thread_cookie: usize = 0;
inline fn threadCookie() usize {
    if (local_thread_cookie == 0) {
        const cookie = next_thread_cookie.fetchAdd(1, .monotonic);
        if (cookie == 0) @panic("rt: exhausted local thread identities");
        local_thread_cookie = cookie;
    }
    return local_thread_cookie;
}

/// Explicitly thread-affine channel. Construct inside an active current-thread
/// runtime; unlike Channel(T), it cannot be used from a foreign thread or
/// runtime. Checked before accessing mutable storage, even in ReleaseFast.
/// Keep the channel and its buffer alive until all waits are withdrawn.
pub fn LocalChannel(comptime T: type) type {
    const Inner = Channel(T);
    return struct {
        const Self = @This();
        pub const AccessError = error{ NotLocalRuntime, WrongThread, WrongRuntime };
        pub const SendWaiter = Inner.SendWaiter;
        pub const RecvWaiter = Inner.RecvWaiter;
        const State = struct {
            owner: *rt.Runtime,
            generation: usize,
            thread: usize,
            inner: Inner,
        };
        // Zig struct fields are visible. Do not expose a typed Channel field
        // that would let ordinary callers bypass the owner checks. Accessing
        // this raw storage directly is outside the supported API.
        storage: [@sizeOf(State)]u8 align(@alignOf(State)),

        fn state(c: *Self) *State {
            return @ptrCast(&c.storage);
        }
        fn readState(c: *const Self) *const State {
            return @ptrCast(&c.storage);
        }

        pub fn init(cx: *Context, buf: []T) AccessError!Self {
            const owner = cx.runtime();
            if (!owner.isLocalWorker()) return error.NotLocalRuntime;
            var c: Self = undefined;
            c.state().* = .{ .owner = owner, .generation = owner.generation, .thread = threadCookie(), .inner = Inner.init(buf) };
            return c;
        }

        fn check(c: *const Self) AccessError!void {
            const s = c.readState();
            if (threadCookie() != s.thread) return error.WrongThread;
            if (!s.owner.isLocalWorker() or s.owner.generation != s.generation) return error.WrongRuntime;
        }
        fn checkContext(c: *const Self, cx: *Context) AccessError!void {
            try c.check();
            if (cx.runtime() != c.readState().owner) return error.WrongRuntime;
        }

        pub fn send(c: *Self, cx: *Context, w: *SendWaiter, v: T) AccessError!Poll(error{Closed}!void) {
            try c.checkContext(cx);
            return c.state().inner.sendImpl(cx, w, v, true);
        }
        pub fn recv(c: *Self, cx: *Context, w: *RecvWaiter) AccessError!Poll(?T) {
            try c.checkContext(cx);
            return c.state().inner.recvImpl(cx, w, true);
        }
        pub fn sendDeadline(c: *Self, cx: *Context, w: *SendWaiter, v: T, t: *Timer, deadline: u64) AccessError!Poll(error{ Closed, Timeout }!void) {
            try c.checkContext(cx);
            return c.state().inner.sendDeadlineImpl(cx, w, v, t, deadline, true);
        }
        pub fn recvDeadline(c: *Self, cx: *Context, w: *RecvWaiter, t: *Timer, deadline: u64) AccessError!Poll(error{Timeout}!?T) {
            try c.checkContext(cx);
            return c.state().inner.recvDeadlineImpl(cx, w, t, deadline, true);
        }
        pub fn trySend(c: *Self, cx: *Context, v: T) (AccessError || error{ Closed, Full })!void {
            try c.checkContext(cx);
            return c.state().inner.trySendImpl(v, true);
        }
        pub fn tryRecv(c: *Self, cx: *Context) (AccessError || error{ Closed, Empty })!T {
            try c.checkContext(cx);
            return c.state().inner.tryRecvImpl(true);
        }
        pub fn close(c: *Self, cx: *Context) AccessError!void {
            try c.checkContext(cx);
            c.state().inner.close();
        }
        pub fn cancelSend(c: *Self, w: *SendWaiter) AccessError!void {
            try c.check();
            c.state().inner.cancelSend(w);
        }
        pub fn cancelRecv(c: *Self, w: *RecvWaiter) AccessError!void {
            try c.check();
            c.state().inner.cancelRecv(w);
        }
    };
}

/// Counting semaphore for tasks: concurrency limits and backpressure. FIFO:
/// `release` hands the permit straight to the oldest waiter, so a newcomer
/// can never overtake a waiting task.
pub const Semaphore = SemaphoreImpl(false);
/// Explicit 8-byte waiter profile for tasks with the waiter in their first
/// slab. A misplaced waiter is rejected before it enters the shared list.
/// Use Semaphore when that placement cannot be guaranteed.
pub const CompactSemaphore = SemaphoreImpl(true);

fn SemaphoreImpl(comptime compact: bool) type {
    return struct {
        const Self = @This();
        pub const AcquireResult = if (compact) error{InvalidWaiter}!void else void;
        pub const DeadlineResult = if (compact) error{ InvalidWaiter, Timeout }!void else error{Timeout}!void;
        lock: SpinLock = .{},
        permits: usize,
        waiters: WaitList = .{},

        /// Next pointer packed with the state, plus an explicit owner task. Keep
        /// the owner pointer: a large task may span several 64 KiB slabs.
        pub const Waiter = struct {
            word: std.atomic.Value(usize) = .init(0),
            owner: if (compact) void else ?*Header = if (compact) {} else null,

            const state_mask: usize = 7;

            pub fn next(w: *Waiter) ?*Waiter {
                const p = w.word.load(.monotonic) & ~state_mask;
                return if (p == 0) null else @ptrFromInt(p);
            }
            pub fn waitState(w: *const Waiter) WaitState {
                return @fromBackingInt(@intCast(@as(u3, @truncate(w.word.load(.acquire) & state_mask))));
            }
            fn setNext(w: *Waiter, n: ?*Waiter) void {
                const bits = if (n) |p| @intFromPtr(p) else 0;
                var cur = w.word.load(.monotonic);
                while (true) {
                    const neu = (cur & state_mask) | bits;
                    cur = w.word.cmpxchgWeak(cur, neu, .monotonic, .monotonic) orelse return;
                }
            }
            fn setState(w: *Waiter, s: WaitState) void {
                var cur = w.word.load(.monotonic);
                while (true) {
                    const neu = (cur & ~state_mask) | @backingInt(s);
                    cur = w.word.cmpxchgWeak(cur, neu, .acq_rel, .monotonic) orelse return;
                }
            }
            fn task(w: *Waiter) *Header {
                return if (compact) rt.internal.compactWaiterOwner(w) else w.owner.?;
            }
        };

        const WaitList = struct {
            head: ?*Waiter = null,
            tail: ?*Waiter = null,

            fn pushBack(l: *WaitList, n: *Waiter) void {
                n.setNext(null);
                if (l.tail) |t| t.setNext(n) else l.head = n;
                l.tail = n;
            }
            fn popFront(l: *WaitList) ?*Waiter {
                const n = l.head orelse return null;
                l.head = n.next();
                if (l.tail == n) l.tail = null;
                n.setNext(null);
                return n;
            }
            fn remove(l: *WaitList, n: *Waiter) void {
                if (l.head == n) {
                    _ = l.popFront();
                    return;
                }
                var it = l.head;
                while (it) |p| {
                    if (p.next() == n) {
                        p.setNext(n.next());
                        if (l.tail == n) l.tail = p;
                        n.setNext(null);
                        return;
                    }
                    it = p.next();
                }
            }
        };

        pub fn init(permits: usize) Self {
            return .{ .permits = permits };
        }

        fn outcomeOf(w: *Waiter) WaitState {
            const s = w.waitState();
            return if (s == .waking) outcomeOfSlow(w) else s;
        }
        fn outcomeOfSlow(w: *Waiter) WaitState {
            @branchHint(.cold);
            var rounds: u32 = 0;
            while (true) : (rounds +|= 1) {
                const s = w.waitState();
                if (s != .waking) return s;
                if (rounds < 256) std.atomic.spinLoopHint() else std.Thread.yield() catch {};
            }
        }

        fn withdrawWaiter(s: *Self, w: *Waiter) WaitState {
            if (outcomeOf(w) == .waiting) {
                s.lock.lock();
                defer s.lock.unlock();
                if (w.waitState() == .waiting) {
                    s.waiters.remove(w);
                    w.setState(.idle);
                    return .waiting;
                }
            }
            const st = outcomeOf(w);
            w.setState(.idle);
            return st;
        }

        pub fn acquire(s: *Self, cx: *Context, w: *Waiter) Poll(AcquireResult) {
            if (compact and !rt.internal.compactWaiterFits(cx.header, w, @sizeOf(Waiter))) return .{ .ready = error.InvalidWaiter };
            switch (outcomeOf(w)) {
                .done => {
                    w.setState(.idle);
                    return .{ .ready = {} };
                },
                .waiting => return .pending,
                .idle, .waking, .closed => {},
            }
            s.lock.lock();
            defer s.lock.unlock();
            if (s.waiters.head == null and s.permits > 0) {
                s.permits -= 1;
                return .{ .ready = {} };
            }
            if (!compact) w.owner = cx.header;
            w.setState(.waiting);
            s.waiters.pushBack(w);
            return .pending;
        }

        /// `acquire` that gives up at `deadline` with `error.Timeout`.
        pub fn acquireDeadline(s: *Self, cx: *Context, w: *Waiter, t: *Timer, deadline: u64) Poll(DeadlineResult) {
            switch (s.acquire(cx, w)) {
                .ready => |result| {
                    _ = t.cancel();
                    if (compact) return .{ .ready = result };
                    return .{ .ready = {} };
                },
                .pending => {},
            }
            if (t.sleepUntil(cx, deadline) == .pending) return .pending;
            return .{ .ready = if (withdrawWaiter(s, w) == .done) {} else error.Timeout };
        }

        pub fn tryAcquire(s: *Self) bool {
            s.lock.lock();
            defer s.lock.unlock();
            if (s.waiters.head == null and s.permits > 0) {
                s.permits -= 1;
                return true;
            }
            return false;
        }

        pub fn release(s: *Self) void {
            s.lock.lock();
            const w = s.waiters.popFront() orelse {
                s.permits += 1;
                s.lock.unlock();
                return;
            };
            w.setState(.waking);
            s.lock.unlock();
            rt.wakeHeader(w.task());
            w.setState(.done);
        }

        /// Withdraws a waiter (call from `deinit`); a permit already granted to
        /// it is passed on.
        pub fn cancel(s: *Self, w: *Waiter) void {
            if (withdrawWaiter(s, w) == .done) s.release();
        }

        pub fn available(s: *Self) usize {
            s.lock.lock();
            defer s.lock.unlock();
            return s.permits;
        }
    };
}

comptime {
    std.debug.assert(@sizeOf(Semaphore.Waiter) == 2 * @sizeOf(usize));
    std.debug.assert(@sizeOf(CompactSemaphore.Waiter) == @sizeOf(usize));
}

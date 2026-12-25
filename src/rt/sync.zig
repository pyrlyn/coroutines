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

/// Intrusive doubly linked FIFO.
fn List(comptime Node: type) type {
    return struct {
        const Self = @This();
        head: ?*Node = null,
        tail: ?*Node = null,

        fn pushBack(l: *Self, n: *Node) void {
            n.next = null;
            n.prev = l.tail;
            if (l.tail) |t| t.next = n else l.head = n;
            l.tail = n;
        }
        fn popFront(l: *Self) ?*Node {
            const n = l.head orelse return null;
            l.remove(n);
            return n;
        }
        fn remove(l: *Self, n: *Node) void {
            if (n.prev) |p| p.next = n.next else l.head = n.next;
            if (n.next) |x| x.prev = n.prev else l.tail = n.prev;
            n.next = null;
            n.prev = null;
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
            prev: ?*RecvWaiter = null,
            task: ?*Header = null,
            state: WaitState = .idle,
            value: T = undefined,
        };
        pub const SendWaiter = struct {
            next: ?*SendWaiter = null,
            prev: ?*SendWaiter = null,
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
            c.lock.lock();
            if (c.closed) {
                c.lock.unlock();
                return .{ .ready = error.Closed };
            }
            if (c.pushAndUnlock(v)) return .{ .ready = {} };
            defer c.lock.unlock();
            w.value = v;
            w.task = cx.header;
            w.state = .waiting;
            c.senders.pushBack(w);
            return .pending;
        }

        /// Receives a value; `null` once the channel is closed and drained.
        pub fn recv(c: *Self, cx: *Context, w: *RecvWaiter) Poll(?T) {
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
            c.lock.lock();
            if (c.popAndUnlock()) |v| return .{ .ready = v };
            defer c.lock.unlock();
            if (c.closed) return .{ .ready = null };
            w.task = cx.header;
            w.state = .waiting;
            c.receivers.pushBack(w);
            return .pending;
        }

        /// `recv` that gives up at `deadline` (see `Runtime.now`) with
        /// `error.Timeout`. `t` is the task's timer, used for this wait only.
        pub fn recvDeadline(c: *Self, cx: *Context, w: *RecvWaiter, t: *Timer, deadline: u64) Poll(error{Timeout}!?T) {
            switch (c.recv(cx, w)) {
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
            switch (c.send(cx, w, v)) {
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
            c.lock.lock();
            if (!c.closed and c.pushAndUnlock(v)) return;
            defer c.lock.unlock();
            return if (c.closed) error.Closed else error.Full;
        }

        /// Never waits. `error.Empty` or `error.Closed` (closed and drained).
        pub fn tryRecv(c: *Self) error{ Closed, Empty }!T {
            c.lock.lock();
            if (c.popAndUnlock()) |v| return v;
            defer c.lock.unlock();
            return if (c.closed) error.Closed else error.Empty;
        }

        /// Index of the `n`th buffered value, `n <= buf.len`. No division:
        /// this runs with the lock held.
        inline fn slot(c: *const Self, n: usize) usize {
            const i = c.head + n;
            return if (i >= c.buf.len) i - c.buf.len else i;
        }

        /// Hands `v` to a waiting receiver.
        fn handOver(c: *Self, r: *RecvWaiter, v: T) void {
            r.value = v;
            claim(r);
            c.lock.unlock();
            finish(r, .done);
        }

        /// Called with the lock held. True: `v` was taken and the lock is
        /// released. False: no room, and the lock is still held.
        fn pushAndUnlock(c: *Self, v: T) bool {
            if (c.receivers.popFront()) |r| {
                c.handOver(r, v);
                return true;
            }
            if (c.len < c.buf.len) {
                c.buf[c.slot(c.len)] = v;
                c.len += 1;
                c.lock.unlock();
                return true;
            }
            return false;
        }

        /// Called with the lock held. A value: the lock is released. `null`:
        /// nothing to take, and the lock is still held.
        fn popAndUnlock(c: *Self) ?T {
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
            c.lock.unlock();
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
            if (c.receivers.popFront()) |r| return c.handOver(r, w.value);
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

/// Counting semaphore for tasks: concurrency limits and backpressure. FIFO:
/// `release` hands the permit straight to the oldest waiter, so a newcomer
/// can never overtake a waiting task.
pub const Semaphore = struct {
    lock: SpinLock = .{},
    permits: usize,
    waiters: List(Waiter) = .{},

    pub const Waiter = struct {
        next: ?*Waiter = null,
        prev: ?*Waiter = null,
        task: ?*Header = null,
        state: WaitState = .idle,
    };

    pub fn init(permits: usize) Semaphore {
        return .{ .permits = permits };
    }

    pub fn acquire(s: *Semaphore, cx: *Context, w: *Waiter) Poll(void) {
        switch (outcome(w)) {
            .done => {
                w.state = .idle;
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
        w.task = cx.header;
        w.state = .waiting;
        s.waiters.pushBack(w);
        return .pending;
    }

    /// `acquire` that gives up at `deadline` with `error.Timeout`.
    pub fn acquireDeadline(s: *Semaphore, cx: *Context, w: *Waiter, t: *Timer, deadline: u64) Poll(error{Timeout}!void) {
        if (s.acquire(cx, w) == .ready) {
            _ = t.cancel();
            return .{ .ready = {} };
        }
        if (t.sleepUntil(cx, deadline) == .pending) return .pending;
        return .{ .ready = if (withdraw(&s.lock, &s.waiters, w) == .done) {} else error.Timeout };
    }

    pub fn tryAcquire(s: *Semaphore) bool {
        s.lock.lock();
        defer s.lock.unlock();
        if (s.waiters.head == null and s.permits > 0) {
            s.permits -= 1;
            return true;
        }
        return false;
    }

    pub fn release(s: *Semaphore) void {
        s.lock.lock();
        const w = s.waiters.popFront() orelse {
            s.permits += 1;
            s.lock.unlock();
            return;
        };
        claim(w);
        s.lock.unlock();
        finish(w, .done);
    }

    /// Withdraws a waiter (call from `deinit`); a permit already granted to
    /// it is passed on.
    pub fn cancel(s: *Semaphore, w: *Waiter) void {
        if (withdraw(&s.lock, &s.waiters, w) == .done) s.release();
    }

    pub fn available(s: *Semaphore) usize {
        s.lock.lock();
        defer s.lock.unlock();
        return s.permits;
    }
};

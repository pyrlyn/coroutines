//! Per-worker run queue: a fixed ring of 256 task pointers with one owner and
//! many thieves (the layout tokio uses). The owner pushes at the tail and pops
//! at the head (FIFO, so a yielding task really goes last); thieves claim half
//! of the queue from the head with one CAS, copy it, then release the claim.
//! When the ring is full, the owner moves half of it to the shared injector.
//!
//! `head` packs two u32 indices: `steal` (start of a claim in progress) and
//! `real` (next slot the owner pops). `steal == real` means no thief is active.
//! The owner never overwrites a slot in `[steal, tail)`.
//!
//! The owner keeps a private tail and publishes it (`publish`) in batches,
//! and checks room against a cached `steal`: a spawn loop then touches no
//! cache line that thieves write or read. Unpublished tasks are invisible to
//! thieves until the owner publishes (the runtime does so after every poll).
//! Overflow hands a batch of displaced nodes to the injector in one call.
const std = @import("std");

pub const capacity: u32 = 256;
const mask: u32 = capacity - 1;

pub fn LocalQueue(comptime Node: type) type {
    return struct {
        const Self = @This();

        head: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
        /// Published tail (what thieves see).
        tail: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
        /// Real tail. Written by the owner only, with release order:
        /// `publishRemote` runs on another thread and hands these tasks to
        /// thieves, which must see the slots and the task frames (a plain
        /// store on x86, `stlr` on ARM).
        ptail: std.atomic.Value(u32) align(std.atomic.cache_line) = .init(0),
        /// Owner-only: a lower bound of `steal`.
        cached_steal: u32 = 0,
        buf: [capacity]std.atomic.Value(?*Node) align(std.atomic.cache_line) = @splat(.init(null)),

        inline fn pack(steal: u32, real: u32) u64 {
            return (@as(u64, steal) << 32) | real;
        }
        inline fn stealOf(h: u64) u32 {
            return @truncate(h >> 32);
        }
        inline fn realOf(h: u64) u32 {
            return @truncate(h);
        }

        /// Published tasks in the ring, as other threads see it (approximate).
        pub fn len(q: *const Self) u32 {
            const h = q.head.load(.seq_cst);
            const t = q.tail.load(.seq_cst);
            // The owner pops unpublished tasks too, which moves `real` past
            // the published tail until the next `publish`: that is empty.
            const n: i32 = @bitCast(t -% realOf(h));
            return @intCast(@max(n, 0));
        }

        /// Other threads: whether there is anything to steal.
        pub fn isEmpty(q: *const Self) bool {
            return q.len() == 0;
        }

        /// Owner only: all tasks, published or not.
        pub fn ownerLen(q: *const Self) u32 {
            return q.ptail.raw -% realOf(q.head.load(.monotonic));
        }

        /// Owner only: writable slots, accounting for any active thief's
        /// claim. A thief can only free additional room until this owner pushes.
        pub fn ownerRoom(q: *Self) usize {
            const steal = stealOf(q.head.load(.acquire));
            q.cached_steal = steal;
            return capacity - (q.ptail.raw -% steal);
        }

        /// Appends a batch guaranteed to fit by ownerRoom. Publish the private
        /// tail once after all slots are written, including to a remote monitor.
        pub fn pushFittingBatch(q: *Self, nodes: []const *Node) void {
            std.debug.assert(nodes.len <= q.ownerRoom());
            const tail = q.ptail.raw;
            for (nodes, 0..) |node, i| q.buf[(tail +% @as(u32, @intCast(i))) & mask].store(node, .monotonic);
            q.ptail.store(tail +% @as(u32, @intCast(nodes.len)), .release);
        }

        /// Owner only: tasks pushed since the last `publish`.
        pub fn unpublished(q: *const Self) u32 {
            return q.ptail.raw -% q.tail.load(.monotonic);
        }

        /// Owner only: makes every pushed task visible to thieves.
        pub fn publish(q: *Self) void {
            // seq_cst: pairs with the seq_cst loads of an idle worker
            // re-checking queues before it parks (no lost wake-up).
            if (q.tail.load(.monotonic) != q.ptail.raw) q.tail.store(q.ptail.raw, .seq_cst);
        }

        /// Any thread: publishes the owner's tail while the owner is stuck in
        /// a long poll. Never moves `tail` backwards, so it may race with
        /// the owner's own `publish`. Returns true if it published anything.
        pub fn publishRemote(q: *Self) bool {
            const p = q.ptail.load(.acquire);
            var t = q.tail.load(.monotonic);
            while (@as(i32, @bitCast(p -% t)) > 0) {
                t = q.tail.cmpxchgWeak(t, p, .seq_cst, .monotonic) orelse return true;
            }
            return false;
        }

        /// Owner only. Pushes `n` at the tail (unpublished); on overflow,
        /// calls `overflow(ctx, nodes)` once with the displaced tasks in FIFO
        /// order (half the ring plus `n`). The slice is borrowed for the call.
        pub fn push(q: *Self, n: *Node, ctx: anytype, comptime overflow: fn (@TypeOf(ctx), []const *Node) void) void {
            const t = q.ptail.raw;
            if (t -% q.cached_steal < capacity) {
                @branchHint(.likely);
                q.buf[t & mask].store(n, .monotonic);
                q.ptail.store(t +% 1, .release);
                return;
            }
            while (true) {
                const h = q.head.load(.acquire);
                const steal = stealOf(h);
                const real = realOf(h);
                q.cached_steal = steal;
                if (t -% steal < capacity) {
                    q.buf[t & mask].store(n, .monotonic);
                    q.ptail.store(t +% 1, .release);
                    return;
                }
                q.publish();
                if (steal != real) {
                    // A thief is copying; it will free room soon. Do not wait.
                    overflow(ctx, &.{n});
                    return;
                }
                const half = capacity / 2;
                if (q.head.cmpxchgStrong(h, pack(real +% half, real +% half), .release, .monotonic) != null) continue;
                q.cached_steal = real +% half;
                var batch: [half + 1]*Node = undefined;
                for (batch[0..half], 0..) |*item, i| item.* = q.buf[(real +% @as(u32, @intCast(i))) & mask].load(.monotonic).?;
                batch[half] = n;
                overflow(ctx, &batch);
                return;
            }
        }

        /// Owner only, no concurrent thief (one-worker runtime). No CAS.
        pub fn popUnshared(q: *Self) ?*Node {
            const real = realOf(q.head.raw);
            if (real == q.ptail.raw) return null;
            const next_real = real +% 1;
            q.head.store(pack(next_real, next_real), .monotonic);
            return q.buf[real & mask].load(.monotonic);
        }

        /// Owner only. Pops from the head (published or not).
        pub fn pop(q: *Self) ?*Node {
            var h = q.head.load(.acquire);
            while (true) {
                const steal = stealOf(h);
                const real = realOf(h);
                if (real == q.ptail.raw) return null;
                const next_real = real +% 1;
                const nh = if (steal == real) pack(next_real, next_real) else pack(steal, next_real);
                if (q.head.cmpxchgWeak(h, nh, .acq_rel, .acquire)) |actual| {
                    h = actual;
                    continue;
                }
                return q.buf[real & mask].load(.monotonic);
            }
        }

        /// Called by the owner of `dst` on another worker's queue `src`.
        /// Moves half of `src` (rounded up) into `dst` and returns one of the
        /// stolen tasks to run right away, or null.
        pub fn stealInto(src: *Self, dst: *Self) ?*Node {
            const dst_tail = dst.ptail.raw;
            const dst_steal = stealOf(dst.head.load(.acquire));
            dst.cached_steal = dst_steal;
            if (dst_tail -% dst_steal > capacity / 2) return null;

            var prev = src.head.load(.acquire);
            var n: u32 = undefined;
            var next: u64 = undefined;
            while (true) {
                const steal = stealOf(prev);
                const real = realOf(prev);
                if (steal != real) return null; // another thief is active
                const t = src.tail.load(.acquire);
                n = t -% real;
                n -= n / 2;
                if (n == 0) return null;
                if (n > capacity / 2) return null; // inconsistent snapshot
                next = pack(steal, real +% n);
                if (src.head.cmpxchgWeak(prev, next, .acq_rel, .acquire)) |actual| {
                    prev = actual;
                    continue;
                }
                break;
            }
            const first = stealOf(prev);
            var i: u32 = 0;
            while (i < n) : (i += 1) {
                const v = src.buf[(first +% i) & mask].load(.monotonic);
                dst.buf[(dst_tail +% i) & mask].store(v, .monotonic);
            }
            // Release the claim: steal catches up with real.
            prev = next;
            while (true) {
                const real = realOf(prev);
                if (src.head.cmpxchgWeak(prev, pack(real, real), .acq_rel, .acquire)) |actual| {
                    prev = actual;
                    continue;
                }
                break;
            }
            n -= 1;
            const ret = dst.buf[(dst_tail +% n) & mask].load(.monotonic);
            if (n > 0) {
                dst.ptail.store(dst_tail +% n, .release);
                dst.publish();
            }
            return ret;
        }
    };
}

const testing = std.testing;
const TNode = struct { id: usize = 0 };
const Sink = struct {
    got: usize = 0,
    fn overflow(s: *Sink, nodes: []const *TNode) void {
        s.got += nodes.len;
    }
};

test "LocalQueue is FIFO for the owner and overflows half" {
    var q: LocalQueue(TNode) = .{};
    var nodes: [capacity + 1]TNode = undefined;
    for (&nodes, 0..) |*n, i| n.* = .{ .id = i };
    var sink: Sink = .{};
    for (nodes[0..capacity]) |*n| q.push(n, &sink, Sink.overflow);
    try testing.expectEqual(@as(usize, 0), sink.got);
    try testing.expectEqual(capacity, q.ownerLen());
    try testing.expectEqual(@as(u32, 0), q.len());
    q.publish();
    try testing.expectEqual(capacity, q.len());
    q.push(&nodes[capacity], &sink, Sink.overflow);
    try testing.expectEqual(@as(usize, capacity / 2 + 1), sink.got);
    var expect: usize = capacity / 2;
    while (q.pop()) |n| : (expect += 1) try testing.expectEqual(expect, n.id);
    try testing.expectEqual(@as(usize, capacity), expect);
}

test "LocalQueue steal moves half and every task is seen once" {
    var a: LocalQueue(TNode) = .{};
    var b: LocalQueue(TNode) = .{};
    var nodes: [100]TNode = undefined;
    for (&nodes, 0..) |*n, i| n.* = .{ .id = i };
    var sink: Sink = .{};
    for (&nodes) |*n| a.push(n, &sink, Sink.overflow);
    try testing.expectEqual(@as(?*TNode, null), a.stealInto(&b)); // unpublished
    a.publish();
    const first = a.stealInto(&b).?;
    try testing.expectEqual(@as(u32, 49), b.len());
    try testing.expectEqual(@as(u32, 50), a.len());
    var seen: [100]bool = @splat(false);
    seen[first.id] = true;
    while (a.pop()) |n| seen[n.id] = true;
    while (b.pop()) |n| seen[n.id] = true;
    for (seen) |s| try testing.expect(s);
}

test "LocalQueue concurrent push/pop/steal loses nothing" {
    const N = 200_000;
    const Shared = struct {
        q: LocalQueue(TNode) = .{},
        done: std.atomic.Value(bool) = .init(false),
        count: std.atomic.Value(usize) = .init(0),
        overflowed: std.atomic.Value(usize) = .init(0),
        fn overflow(s: *@This(), nodes: []const *TNode) void {
            _ = s.overflowed.fetchAdd(nodes.len, .monotonic);
        }
        fn thief(s: *@This()) void {
            var mine: LocalQueue(TNode) = .{};
            while (!s.done.load(.acquire)) {
                if (s.q.stealInto(&mine)) |_| {
                    var c: usize = 1;
                    while (mine.pop()) |_| c += 1;
                    _ = s.count.fetchAdd(c, .monotonic);
                } else std.atomic.spinLoopHint();
            }
        }
    };
    const nodes = try testing.allocator.alloc(TNode, N);
    defer testing.allocator.free(nodes);
    var s: Shared = .{};
    var th: [3]std.Thread = undefined;
    for (&th) |*t| t.* = try std.Thread.spawn(.{}, Shared.thief, .{&s});
    var own: usize = 0;
    for (nodes, 0..) |*n, i| {
        n.* = .{ .id = i };
        s.q.push(n, &s, Shared.overflow);
        if (i % 5 == 0) s.q.publish();
        if (i % 3 == 0) {
            if (s.q.pop()) |_| own += 1;
        }
    }
    while (s.q.pop()) |_| own += 1;
    s.done.store(true, .release);
    for (th) |t| t.join();
    try testing.expectEqual(@as(usize, N), own + s.count.load(.monotonic) + s.overflowed.load(.monotonic));
}

test "LocalQueue: popping an unpublished task leaves the queue empty for others" {
    var q: LocalQueue(TNode) = .{};
    var nodes: [2]TNode = .{ .{ .id = 0 }, .{ .id = 1 } };
    var sink: Sink = .{};
    for (&nodes) |*n| q.push(n, &sink, Sink.overflow);
    _ = q.pop().?;
    // The head is now past the published tail. Idle workers would take a
    // wrapped length for work to steal and never park.
    try testing.expect(q.isEmpty());
    try testing.expectEqual(@as(u32, 0), q.len());
    q.publish();
    try testing.expectEqual(@as(u32, 1), q.len());
}

test "bounded batch append has exact FIFO order and available room" {
    var q: LocalQueue(TNode) = .{};
    var nodes: [capacity]TNode = undefined;
    var batch: [capacity]*TNode = undefined;
    for (&nodes, &batch) |*n, *p| p.* = n;
    try testing.expectEqual(@as(usize, capacity), q.ownerRoom());
    q.pushFittingBatch(batch[0..128]);
    try testing.expectEqual(@as(usize, 128), q.ownerRoom());
    for (batch[0..64]) |expected| try testing.expectEqual(expected, q.pop().?);
    try testing.expectEqual(@as(usize, 192), q.ownerRoom());
    q.pushFittingBatch(batch[128..]);
    for (batch[64..]) |expected| try testing.expectEqual(expected, q.pop().?);
    try testing.expectEqual(@as(usize, capacity), q.ownerRoom());
}

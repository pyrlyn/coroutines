//! Memory of `spindle.rt`: fresh idle after init, or parked tasks of each kind.
//! Worker counts in idle mode are configured maxima; no workload warms the pool.
//! One measurement per process, because freed memory rarely returns to the OS.
//! Output: "<name> <bytes> <ns>", RSS growth and time (per runtime or task).
//! Usage: bench-mem idle|small <workers>  |  bench-mem never|sem|compact-sem|recv|timer <tasks>
//! Linux only (reads /proc/self/statm).
const std = @import("std");
const rt = @import("spindle").rt;
const Io = std.Io;

fn rss() u64 {
    const linux = std.os.linux;
    const fd = linux.open("/proc/self/statm", .{}, 0);
    var b: [128]u8 = undefined;
    const n = linux.read(@intCast(fd), &b, b.len);
    _ = linux.close(@intCast(fd));
    var it = std.mem.tokenizeScalar(u8, b[0..n], ' ');
    _ = it.next();
    return (std.fmt.parseInt(u64, it.next().?, 10) catch unreachable) * std.heap.pageSize();
}

var parked: std.atomic.Value(usize) = .init(0);
fn Once(comptime T: type) type {
    return struct {
        pub const Output = void;
        t: T,
        pub fn poll(self: *@This(), cx: *rt.Context) rt.Poll(void) {
            self.t.wait(cx);
            _ = parked.fetchAdd(1, .release);
            return .pending;
        }
    };
}
const Never = Once(struct {
    fn wait(_: *@This(), _: *rt.Context) void {}
});
const Sem = Once(struct {
    s: *rt.Semaphore,
    w: rt.Semaphore.Waiter = .{},
    fn wait(t: *@This(), cx: *rt.Context) void {
        _ = t.s.acquire(cx, &t.w);
    }
});
const CompactSem = Once(struct {
    s: *rt.CompactSemaphore,
    w: rt.CompactSemaphore.Waiter = .{},
    fn wait(t: *@This(), cx: *rt.Context) void {
        switch (t.s.acquire(cx, &t.w)) {
            .pending => {},
            .ready => |v| {
                v catch @panic("invalid compact waiter");
                @panic("semaphore unexpectedly ready");
            },
        }
    }
});
const Recv = Once(struct {
    c: *rt.Channel(u32),
    w: rt.Channel(u32).RecvWaiter = .{},
    fn wait(t: *@This(), cx: *rt.Context) void {
        _ = t.c.recv(cx, &t.w);
    }
});
const Tick = Once(struct {
    t: rt.Timer = .{},
    fn wait(t: *@This(), cx: *rt.Context) void {
        _ = t.t.sleep(cx, 3600 * std.time.ns_per_s);
    }
});
const One = struct {
    pub const Output = u32;
    pub fn poll(_: *One, _: *rt.Context) rt.Poll(u32) {
        return .{ .ready = 1 };
    }
};
const Hundred = struct {
    pub const Output = u32;
    n: u32 = 0,
    h: ?rt.JoinHandle(One) = null,
    pub fn poll(s: *Hundred, cx: *rt.Context) rt.Poll(u32) {
        while (s.n < 100) {
            if (s.h == null) s.h = cx.runtime().spawn(One, .{}) catch unreachable;
            switch (s.h.?.poll(cx)) {
                .pending => return .pending,
                .ready => |v| s.n += v catch unreachable,
            }
            s.h = null;
        }
        return .{ .ready = s.n };
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const mode = args[1];
    const n = try std.fmt.parseInt(usize, args[2], 10);
    const io = init.io;
    const gpa = std.heap.smp_allocator;
    const runtime_only = std.mem.eql(u8, mode, "idle") or std.mem.eql(u8, mode, "small");
    _ = rss();
    const before = rss();
    const t0 = Io.Timestamp.now(io, .awake).toNanoseconds();
    var r: rt.Runtime = undefined;
    try r.init(gpa, io, .{ .workers = if (runtime_only) n else 1, .current_thread = runtime_only and n == 0 });
    if (std.mem.eql(u8, mode, "small")) _ = try r.blockOn(Hundred, .{});
    var ns = Io.Timestamp.now(io, .awake).toNanoseconds() - t0;
    try io.sleep(.fromMilliseconds(20), .awake);
    var bytes = rss() - before;

    if (!runtime_only) {
        const base = rss();
        var sem: rt.Semaphore = .init(0);
        var compact_sem: rt.CompactSemaphore = .init(0);
        var ch: rt.Channel(u32) = .init(&.{});
        const t1 = Io.Timestamp.now(io, .awake).toNanoseconds();
        for (0..n) |_| {
            if (mode[0] == 'n') try r.spawnDetached(Never, .{ .t = .{} }) //
            else if (mode[0] == 's') try r.spawnDetached(Sem, .{ .t = .{ .s = &sem } }) //
            else if (std.mem.eql(u8, mode, "compact-sem")) try r.spawnDetached(CompactSem, .{ .t = .{ .s = &compact_sem } }) //
            else if (mode[0] == 'r') try r.spawnDetached(Recv, .{ .t = .{ .c = &ch } }) //
            else try r.spawnDetached(Tick, .{ .t = .{} });
        }
        while (parked.load(.acquire) != n) try io.sleep(.fromMilliseconds(1), .awake);
        ns = @divTrunc(Io.Timestamp.now(io, .awake).toNanoseconds() - t1, @as(i96, @intCast(n)));
        bytes = (rss() - base) / n;
    }
    std.debug.print("{s}_{d} {d} {d}\n", .{ mode, n, bytes, ns });
    std.process.exit(0); // the parked tasks never finish
}

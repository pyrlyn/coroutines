//! Benchmarks of `spindle.rt` with the same workloads as the tokio and Go
//! programs in the comparison (see bench/results/rt-vs-tokio-go-*.md).
//! Output: "<name> <ns_per_op> <allocs_per_op> <bytes_per_op>" per line.
//! Usage: bench-rt [ct|mt] [workload] [workers] [n]
//!   workload: all (default), switch, joinone, spawn, pingpong, seqjoin, seqping, fanin, skew; pinglocal/faninlocal (ct only, separate opt-in API)
//!   workers: for the multi-thread runs; 0 = CPUs
//!   n: workload size (0 / omitted = the `pub const` defaults)
//!   ct|mt: run only that scheduler; omit both to run current-thread then multi-thread.
const std = @import("std");
const coro = @import("spindle");
const rt = coro.rt;
const Io = std.Io;
const Context = rt.Context;
const Poll = rt.Poll;

const Counting = struct {
    child: std.mem.Allocator,
    allocs: std.atomic.Value(u64) = .init(0),
    bytes: std.atomic.Value(u64) = .init(0),
    fn allocator(c: *Counting) std.mem.Allocator {
        return .{ .ptr = c, .vtable = &.{ .alloc = alloc, .resize = resize, .remap = remap, .free = free } };
    }
    fn alloc(p: *anyopaque, len: usize, a: std.mem.Alignment, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(p));
        _ = c.allocs.fetchAdd(1, .monotonic);
        _ = c.bytes.fetchAdd(len, .monotonic);
        return c.child.rawAlloc(len, a, ra);
    }
    fn resize(p: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) bool {
        const c: *Counting = @ptrCast(@alignCast(p));
        return c.child.rawResize(m, a, n, ra);
    }
    fn remap(p: *anyopaque, m: []u8, a: std.mem.Alignment, n: usize, ra: usize) ?[*]u8 {
        const c: *Counting = @ptrCast(@alignCast(p));
        return c.child.rawRemap(m, a, n, ra);
    }
    fn free(p: *anyopaque, m: []u8, a: std.mem.Alignment, ra: usize) void {
        const c: *Counting = @ptrCast(@alignCast(p));
        c.child.rawFree(m, a, ra);
    }
    fn snap(c: *Counting) [2]u64 {
        return .{ c.allocs.load(.monotonic), c.bytes.load(.monotonic) };
    }
};

pub const SWITCHES = 20_000_000;
pub const SPAWN_N = 1_000_000;
pub const JOIN_ONE_N = 200_000;
pub const PINGPONG = 100_000;
pub const FANIN_N = 200_000;
pub const FANIN_CAP = 1024;
pub const SKEW_N = 10_000;
pub const SKEW_LIGHT = 1_000;
pub const SKEW_HEAVY = 100_000;

var g_io: Io = undefined;
var g_count: *Counting = undefined;
var g_phases = false;
/// 0 = use the `pub const` defaults. Set from the command line for zbmk size sweeps.
var g_ops: usize = 0;

fn workloadN(default: usize) usize {
    return if (g_ops != 0) g_ops else default;
}

fn now() i96 {
    return Io.Timestamp.now(g_io, .awake).toNanoseconds();
}

/// Measured interval, filled by the root task.
const Meter = struct {
    t0: i96 = 0,
    a0: [2]u64 = .{ 0, 0 },
    ns: i96 = 0,
    a: [2]u64 = .{ 0, 0 },
    fn start(m: *Meter) void {
        m.a0 = g_count.snap();
        m.t0 = now();
    }
    fn stop(m: *Meter) void {
        m.ns = now() - m.t0;
        const a1 = g_count.snap();
        m.a = .{ a1[0] - m.a0[0], a1[1] - m.a0[1] };
    }
    fn emit(m: *const Meter, name: []const u8, ops: u64) void {
        const o: f64 = @floatFromInt(ops);
        std.debug.print("{s} {d:.3} {d:.4} {d:.2}\n", .{
            name,
            @as(f64, @floatFromInt(m.ns)) / o,
            @as(f64, @floatFromInt(m.a[0])) / o,
            @as(f64, @floatFromInt(m.a[1])) / o,
        });
    }
};

const Tiny = struct {
    pub const Output = u64;
    i: u64,
    pub fn poll(t: *Tiny, cx: *Context) Poll(u64) {
        _ = cx;
        return .{ .ready = t.i *% 3 +% 1 };
    }
};

// ---- yield switch: two tasks yield to each other
const Yielder = struct {
    pub const Output = void;
    left: u64,
    pub fn poll(y: *Yielder, cx: *Context) Poll(void) {
        if (y.left == 0) return .{ .ready = {} };
        y.left -= 1;
        cx.yieldNow();
        return .pending;
    }
};
const SwitchRoot = struct {
    pub const Output = void;
    m: *Meter,
    h: [2]?rt.JoinHandle(Yielder) = .{ null, null },
    started: bool = false,
    pub fn poll(s: *SwitchRoot, cx: *Context) Poll(void) {
        if (!s.started) {
            s.started = true;
            s.m.start();
            const n = workloadN(SWITCHES);
            for (&s.h) |*h| h.* = cx.runtime().spawn(Yielder, .{ .left = n / 2 }) catch @panic("oom");
        }
        for (&s.h) |*slot| if (slot.*) |*h| switch (h.poll(cx)) {
            .pending => return .pending,
            .ready => slot.* = null,
        };
        s.m.stop();
        return .{ .ready = {} };
    }
};

// ---- spawn + join one task at a time
const JoinOne = struct {
    pub const Output = u64;
    m: *Meter,
    i: u64 = 0,
    sum: u64 = 0,
    h: ?rt.JoinHandle(Tiny) = null,
    pub fn poll(s: *JoinOne, cx: *Context) Poll(u64) {
        if (s.i == 0 and s.h == null) s.m.start();
        while (s.i < workloadN(JOIN_ONE_N)) {
            if (s.h == null) s.h = cx.runtime().spawn(Tiny, .{ .i = s.i }) catch @panic("oom");
            switch (s.h.?.poll(cx)) {
                .pending => return .pending,
                .ready => |r| {
                    s.sum +%= r catch unreachable;
                    s.h = null;
                    s.i += 1;
                },
            }
        }
        s.m.stop();
        return .{ .ready = s.sum };
    }
};

// ---- spawn N, then join all (handles in a Vec, as in the tokio program)
const SpawnMany = struct {
    pub const Output = u64;
    m: *Meter,
    hs: std.ArrayList(rt.JoinHandle(Tiny)) = .empty,
    joined: usize = 0,
    sum: u64 = 0,
    started: bool = false,
    t_spawned: i96 = 0,
    pub fn poll(s: *SpawnMany, cx: *Context) Poll(u64) {
        if (!s.started) {
            s.started = true;
            s.m.start();
            const n = workloadN(SPAWN_N);
            s.hs.ensureTotalCapacity(g_count.allocator(), n) catch @panic("oom");
            for (0..n) |i| s.hs.appendAssumeCapacity(cx.runtime().spawn(Tiny, .{ .i = i }) catch @panic("oom"));
            s.t_spawned = now();
        }
        while (s.joined < s.hs.items.len) {
            switch (s.hs.items[s.joined].poll(cx)) {
                .pending => return .pending,
                .ready => |r| {
                    s.sum +%= r catch unreachable;
                    s.joined += 1;
                },
            }
        }
        s.m.stop();
        if (g_phases) std.debug.print("  spawn phase {d} ns/op\n", .{@divTrunc(s.t_spawned - s.m.t0, workloadN(SPAWN_N))});
        s.hs.deinit(g_count.allocator());
        return .{ .ready = s.sum };
    }
};

// ---- channel ping-pong, capacity 1 both ways
const Chan = rt.Channel(u32);
const Pong = struct {
    pub const Output = void;
    a: *Chan,
    b: *Chan,
    left: u32,
    v: ?u32 = null,
    rw: Chan.RecvWaiter = .{},
    sw: Chan.SendWaiter = .{},
    pub fn poll(p: *Pong, cx: *Context) Poll(void) {
        while (true) {
            if (p.v == null) {
                if (p.left == 0) return .{ .ready = {} };
                switch (p.a.recv(cx, &p.rw)) {
                    .pending => return .pending,
                    .ready => |v| p.v = v.?,
                }
            }
            switch (p.b.send(cx, &p.sw, p.v.? + 1)) {
                .pending => return .pending,
                .ready => |r| r catch unreachable,
            }
            p.v = null;
            p.left -= 1;
        }
    }
};
const PingRoot = struct {
    pub const Output = u32;
    m: *Meter,
    a: Chan,
    b: Chan,
    i: u32 = 0,
    v: u32 = 0,
    sent: bool = false,
    rw: Chan.RecvWaiter = .{},
    sw: Chan.SendWaiter = .{},
    h: ?rt.JoinHandle(Pong) = null,
    pub fn poll(p: *PingRoot, cx: *Context) Poll(u32) {
        if (p.h == null) {
            p.m.start();
            p.h = cx.runtime().spawn(Pong, .{ .a = &p.a, .b = &p.b, .left = @intCast(workloadN(PINGPONG)) }) catch @panic("oom");
        }
        while (p.i < workloadN(PINGPONG)) {
            if (!p.sent) {
                switch (p.a.send(cx, &p.sw, p.v)) {
                    .pending => return .pending,
                    .ready => |r| r catch unreachable,
                }
                p.sent = true;
            }
            switch (p.b.recv(cx, &p.rw)) {
                .pending => return .pending,
                .ready => |v| p.v = v.?,
            }
            p.sent = false;
            p.i += 1;
        }
        switch (p.h.?.poll(cx)) {
            .pending => return .pending,
            .ready => |r| r catch unreachable,
        }
        p.m.stop();
        return .{ .ready = p.v };
    }
};

// Explicit local-owner API variant; the original MPMC benchmark is unchanged.
const LocalChan = rt.LocalChannel(u32);
const LocalPong = struct {
    pub const Output = void;
    a: *LocalChan,
    b: *LocalChan,
    left: u32,
    v: ?u32 = null,
    rw: LocalChan.RecvWaiter = .{},
    sw: LocalChan.SendWaiter = .{},
    pub fn poll(p: *LocalPong, cx: *Context) Poll(void) {
        while (true) {
            if (p.v == null) {
                if (p.left == 0) return .{ .ready = {} };
                switch (p.a.recv(cx, &p.rw) catch unreachable) {
                    .pending => return .pending,
                    .ready => |v| p.v = v.?,
                }
            }
            switch (p.b.send(cx, &p.sw, p.v.? + 1) catch unreachable) {
                .pending => return .pending,
                .ready => |r| r catch unreachable,
            }
            p.v = null;
            p.left -= 1;
        }
    }
};
const LocalPingRoot = struct {
    pub const Output = u32;
    m: *Meter,
    a: ?LocalChan = null,
    b: ?LocalChan = null,
    ba: []u32,
    bb: []u32,
    i: u32 = 0,
    v: u32 = 0,
    sent: bool = false,
    rw: LocalChan.RecvWaiter = .{},
    sw: LocalChan.SendWaiter = .{},
    h: ?rt.JoinHandle(LocalPong) = null,
    pub fn poll(p: *LocalPingRoot, cx: *Context) Poll(u32) {
        if (p.h == null) {
            p.a = LocalChan.init(cx, p.ba) catch unreachable;
            p.b = LocalChan.init(cx, p.bb) catch unreachable;
            p.m.start();
            p.h = cx.runtime().spawn(LocalPong, .{ .a = &p.a.?, .b = &p.b.?, .left = @intCast(workloadN(PINGPONG)) }) catch @panic("oom");
        }
        while (p.i < workloadN(PINGPONG)) {
            if (!p.sent) {
                switch (p.a.?.send(cx, &p.sw, p.v) catch unreachable) {
                    .pending => return .pending,
                    .ready => |r| r catch unreachable,
                }
                p.sent = true;
            }
            switch (p.b.?.recv(cx, &p.rw) catch unreachable) {
                .pending => return .pending,
                .ready => |v| p.v = v.?,
            }
            p.sent = false;
            p.i += 1;
        }
        switch (p.h.?.poll(cx)) {
            .pending => return .pending,
            .ready => |r| r catch unreachable,
        }
        p.m.stop();
        return .{ .ready = p.v };
    }
};

// ---- fan-out N detached senders into one bounded channel, fan-in in the root
const Sender = struct {
    pub const Output = void;
    c: *rt.Channel(u64),
    v: u64,
    w: rt.Channel(u64).SendWaiter = .{},
    pub fn poll(s: *Sender, cx: *Context) Poll(void) {
        return switch (s.c.send(cx, &s.w, s.v)) {
            .pending => .pending,
            .ready => .{ .ready = {} },
        };
    }
};
const FanRoot = struct {
    pub const Output = u64;
    m: *Meter,
    c: *rt.Channel(u64),
    spawned: bool = false,
    got: usize = 0,
    sum: u64 = 0,
    w: rt.Channel(u64).RecvWaiter = .{},
    pub fn poll(f: *FanRoot, cx: *Context) Poll(u64) {
        if (!f.spawned) {
            f.spawned = true;
            f.m.start();
            for (0..workloadN(FANIN_N)) |i| cx.runtime().spawnDetached(Sender, .{ .c = f.c, .v = i }) catch @panic("oom");
        }
        while (f.got < workloadN(FANIN_N)) {
            switch (f.c.recv(cx, &f.w)) {
                .pending => return .pending,
                .ready => |v| {
                    f.sum +%= v.?;
                    f.got += 1;
                },
            }
        }
        f.m.stop();
        return .{ .ready = f.sum };
    }
};

const LocalSender = struct {
    pub const Output = void;
    c: *rt.LocalChannel(u64),
    v: u64,
    w: rt.LocalChannel(u64).SendWaiter = .{},
    pub fn poll(s: *LocalSender, cx: *Context) Poll(void) {
        return switch (s.c.send(cx, &s.w, s.v) catch unreachable) {
            .pending => .pending,
            .ready => .{ .ready = {} },
        };
    }
};
const LocalFanRoot = struct {
    pub const Output = u64;
    m: *Meter,
    c: *?rt.LocalChannel(u64),
    buf: []u64,
    spawned: bool = false,
    got: usize = 0,
    sum: u64 = 0,
    w: rt.LocalChannel(u64).RecvWaiter = .{},
    pub fn poll(f: *LocalFanRoot, cx: *Context) Poll(u64) {
        if (!f.spawned) {
            f.spawned = true;
            f.c.* = rt.LocalChannel(u64).init(cx, f.buf) catch unreachable;
            f.m.start();
            for (0..workloadN(FANIN_N)) |i| cx.runtime().spawnDetached(LocalSender, .{ .c = &f.c.*.?, .v = i }) catch @panic("oom");
        }
        while (f.got < workloadN(FANIN_N)) {
            switch (f.c.*.?.recv(cx, &f.w) catch unreachable) {
                .pending => return .pending,
                .ready => |v| {
                    f.sum +%= v.?;
                    f.got += 1;
                },
            }
        }
        f.m.stop();
        return .{ .ready = f.sum };
    }
};

// ---- the same two workloads written with `rt.Seq` (no hand-written state
// machine); they must cost the same as JoinOne / PingRoot.
const SeqJoinOne = rt.Seq(struct {
    pub const Output = u64;
    pub const steps = .{ spawn, join };
    m: *Meter,
    i: u64 = 0,
    sum: u64 = 0,
    h: rt.JoinHandle(Tiny) = undefined,
    const C = @This();
    pub fn output(c: *C) u64 {
        c.m.stop();
        return c.sum;
    }
    fn spawn(c: *C, cx: *Context) rt.Flow {
        if (c.i == 0) c.m.start();
        if (c.i == workloadN(JOIN_ONE_N)) return .done;
        c.h = cx.runtime().spawn(Tiny, .{ .i = c.i }) catch @panic("oom");
        return .next;
    }
    fn join(c: *C, cx: *Context) rt.Flow {
        switch (c.h.poll(cx)) {
            .pending => return .pending,
            .ready => |r| c.sum +%= r catch unreachable,
        }
        c.i += 1;
        return .{ .jump = 0 };
    }
});

const SeqPong = rt.Seq(struct {
    pub const Output = void;
    pub const steps = .{ recv, send };
    a: *Chan,
    b: *Chan,
    left: u32,
    v: ?u32 = null,
    rw: Chan.RecvWaiter = .{},
    sw: Chan.SendWaiter = .{},
    const C = @This();
    pub fn output(_: *C) void {}
    fn recv(c: *C, cx: *Context) rt.Flow {
        if (c.left == 0) return .done;
        return rt.into(?u32, c.a.recv(cx, &c.rw), &c.v);
    }
    fn send(c: *C, cx: *Context) rt.Flow {
        switch (c.b.send(cx, &c.sw, c.v.? + 1)) {
            .pending => return .pending,
            .ready => |r| r catch unreachable,
        }
        c.left -= 1;
        return .{ .jump = 0 };
    }
});

const SeqPingRoot = rt.Seq(struct {
    pub const Output = u32;
    pub const steps = .{ start, send, recv, join };
    m: *Meter,
    a: Chan,
    b: Chan,
    i: u32 = 0,
    v: ?u32 = 0,
    rw: Chan.RecvWaiter = .{},
    sw: Chan.SendWaiter = .{},
    h: rt.JoinHandle(SeqPong) = undefined,
    const C = @This();
    pub fn output(c: *C) u32 {
        c.m.stop();
        return c.v.?;
    }
    fn start(c: *C, cx: *Context) rt.Flow {
        c.m.start();
        c.h = cx.runtime().spawn(SeqPong, .init(.{ .a = &c.a, .b = &c.b, .left = @intCast(workloadN(PINGPONG)) })) catch @panic("oom");
        return .next;
    }
    fn send(c: *C, cx: *Context) rt.Flow {
        if (c.i == workloadN(PINGPONG)) return .{ .jump = 3 };
        return switch (c.a.send(cx, &c.sw, c.v.?)) {
            .pending => .pending,
            .ready => .next,
        };
    }
    fn recv(c: *C, cx: *Context) rt.Flow {
        if (rt.into(?u32, c.b.recv(cx, &c.rw), &c.v) == .pending) return .pending;
        c.i += 1;
        return .{ .jump = 1 };
    }
    fn join(c: *C, cx: *Context) rt.Flow {
        return switch (c.h.poll(cx)) {
            .pending => .pending,
            .ready => .next,
        };
    }
});

// ---- skewed CPU work: 1% of tasks are 100x heavier
pub fn lcg(iters: u64, seed: u64) u64 {
    var x = seed;
    var i: u64 = 0;
    while (i < iters) : (i += 1) x = x *% 6364136223846793005 +% 1442695040888963407;
    return x;
}
const Work = struct {
    pub const Output = u64;
    i: u64,
    pub fn poll(w: *Work, cx: *Context) Poll(u64) {
        _ = cx;
        const iters: u64 = if (w.i % 100 == 0) SKEW_HEAVY else SKEW_LIGHT;
        return .{ .ready = lcg(iters, w.i) };
    }
};
const SkewRoot = struct {
    pub const Output = u64;
    m: *Meter,
    hs: []rt.JoinHandle(Work),
    started: bool = false,
    joined: usize = 0,
    sum: u64 = 0,
    pub fn poll(s: *SkewRoot, cx: *Context) Poll(u64) {
        if (!s.started) {
            s.started = true;
            s.m.start();
            for (s.hs, 0..) |*h, i| h.* = cx.runtime().spawn(Work, .{ .i = i }) catch @panic("oom");
        }
        while (s.joined < s.hs.len) {
            switch (s.hs[s.joined].poll(cx)) {
                .pending => return .pending,
                .ready => |r| {
                    s.sum +%= r catch unreachable;
                    s.joined += 1;
                },
            }
        }
        s.m.stop();
        return .{ .ready = s.sum };
    }
};

fn runAll(gpa: std.mem.Allocator, opts: rt.Options, suffix: []const u8, which: []const u8) !void {
    var r: rt.Runtime = undefined;
    try r.init(gpa, g_io, opts);
    defer r.deinit();
    var name_buf: [64]u8 = undefined;
    const all = std.mem.eql(u8, which, "all");
    if (all or std.mem.indexOf(u8, which, "switch") != null) {
        var m: Meter = .{};
        try r.blockOn(SwitchRoot, .{ .m = &m });
        m.emit(try std.fmt.bufPrint(&name_buf, "switch_rt_{s}_yield", .{suffix}), workloadN(SWITCHES));
    }
    if (all or std.mem.indexOf(u8, which, "joinone") != null) {
        var m: Meter = .{};
        std.mem.doNotOptimizeAway(try r.blockOn(JoinOne, .{ .m = &m }));
        m.emit(try std.fmt.bufPrint(&name_buf, "spawnjoin1_rt_{s}", .{suffix}), workloadN(JOIN_ONE_N));
    }
    if (all or std.mem.indexOf(u8, which, "spawn") != null) {
        var m: Meter = .{};
        std.mem.doNotOptimizeAway(try r.blockOn(SpawnMany, .{ .m = &m }));
        m.emit(try std.fmt.bufPrint(&name_buf, "spawn_rt_{s}", .{suffix}), workloadN(SPAWN_N));
    }
    if (all or std.mem.indexOf(u8, which, "pingpong") != null) {
        var m: Meter = .{};
        var ba: [1]u32 = undefined;
        var bb: [1]u32 = undefined;
        std.mem.doNotOptimizeAway(try r.blockOn(PingRoot, .{ .m = &m, .a = .init(&ba), .b = .init(&bb) }));
        m.emit(try std.fmt.bufPrint(&name_buf, "pingpong_rt_{s}", .{suffix}), workloadN(PINGPONG));
    }
    if (std.mem.eql(u8, which, "pinglocal")) {
        if (!opts.current_thread) return error.NotLocalRuntime;
        var m: Meter = .{};
        var ba: [1]u32 = undefined;
        var bb: [1]u32 = undefined;
        const result = try r.blockOn(LocalPingRoot, .{ .m = &m, .ba = &ba, .bb = &bb });
        if (result != workloadN(PINGPONG)) return error.InvalidBenchmarkResult;
        m.emit("pingpong_rt_local", workloadN(PINGPONG));
    }
    if (std.mem.eql(u8, which, "faninlocal")) {
        if (!opts.current_thread) return error.NotLocalRuntime;
        var m: Meter = .{};
        const buf = try gpa.alloc(u64, FANIN_CAP);
        defer gpa.free(buf);
        var c: ?rt.LocalChannel(u64) = null;
        const result = try r.blockOn(LocalFanRoot, .{ .m = &m, .c = &c, .buf = buf });
        const n = workloadN(FANIN_N);
        if (result != @as(u64, n) * (n - 1) / 2) return error.InvalidBenchmarkResult;
        m.emit("fanin_rt_local", n);
        try r.blockOn(Drain, .{});
    }
    if (all or std.mem.indexOf(u8, which, "seqjoin") != null) {
        var m: Meter = .{};
        std.mem.doNotOptimizeAway(try r.blockOn(SeqJoinOne, .init(.{ .m = &m })));
        m.emit(try std.fmt.bufPrint(&name_buf, "spawnjoin1seq_rt_{s}", .{suffix}), workloadN(JOIN_ONE_N));
    }
    if (all or std.mem.indexOf(u8, which, "seqping") != null) {
        var m: Meter = .{};
        var ba: [1]u32 = undefined;
        var bb: [1]u32 = undefined;
        std.mem.doNotOptimizeAway(try r.blockOn(SeqPingRoot, .init(.{ .m = &m, .a = .init(&ba), .b = .init(&bb) })));
        m.emit(try std.fmt.bufPrint(&name_buf, "pingpongseq_rt_{s}", .{suffix}), workloadN(PINGPONG));
    }
    if (all or (std.mem.indexOf(u8, which, "fanin") != null and !std.mem.eql(u8, which, "faninlocal"))) {
        var m: Meter = .{};
        const buf = try gpa.alloc(u64, FANIN_CAP);
        defer gpa.free(buf);
        var c: rt.Channel(u64) = .init(buf);
        std.mem.doNotOptimizeAway(try r.blockOn(FanRoot, .{ .m = &m, .c = &c }));
        m.emit(try std.fmt.bufPrint(&name_buf, "fanin_rt_{s}", .{suffix}), workloadN(FANIN_N));
        // Let woken senders finish before `c` goes away.
        try r.blockOn(Drain, .{});
    }
    if (all or std.mem.indexOf(u8, which, "skew") != null) {
        var m: Meter = .{};
        const hs = try gpa.alloc(rt.JoinHandle(Work), workloadN(SKEW_N));
        defer gpa.free(hs);
        std.mem.doNotOptimizeAway(try r.blockOn(SkewRoot, .{ .m = &m, .hs = hs }));
        m.emit(try std.fmt.bufPrint(&name_buf, "skew_rt_{s}", .{suffix}), workloadN(SKEW_N));
    }
}

/// Yields a few thousand times so queued tasks run.
const Drain = struct {
    pub const Output = void;
    left: u32 = 100_000,
    pub fn poll(d: *Drain, cx: *Context) Poll(void) {
        if (d.left == 0) return .{ .ready = {} };
        d.left -= 1;
        cx.yieldNow();
        return .pending;
    }
};

pub fn main(init: std.process.Init) !void {
    g_io = init.io;
    var counting: Counting = .{ .child = std.heap.smp_allocator };
    g_count = &counting;
    const gpa = counting.allocator();
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    // bench-rt [ct|mt] <which> [workers] [n]
    // Default (no ct/mt): both schedulers, as in the tokio/Go comparison.
    // n overrides the workload size (0 or omitted = the `pub const` defaults).
    var which: []const u8 = "all";
    var workers: usize = 0;
    var run_ct = true;
    var run_mt = true;
    var i: usize = 1;
    if (args.len > 1 and (std.mem.eql(u8, args[1], "ct") or std.mem.eql(u8, args[1], "mt"))) {
        run_ct = std.mem.eql(u8, args[1], "ct");
        run_mt = !run_ct;
        i = 2;
    }
    if (args.len > i) which = args[i];
    if (args.len > i + 1) workers = try std.fmt.parseInt(usize, args[i + 1], 10);
    if (args.len > i + 2) {
        if (std.fmt.parseInt(usize, args[i + 2], 10)) |n| {
            g_ops = n;
        } else |_| {
            g_phases = true;
        }
    }
    if (run_ct) try runAll(gpa, .{ .current_thread = true }, "ct", which);
    if (run_mt) try runAll(gpa, .{ .workers = workers }, "mt", which);
}

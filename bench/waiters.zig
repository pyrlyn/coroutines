//! Separate-process measurements for one semaphore and one runtime worker.
const std = @import("std");
const builtin = @import("builtin");
const rt = @import("coroutines").rt;
const Io = std.Io;

const Mode = enum { wake, abort };
const Step = enum { new, waiting, resumed, cleaned_wake, cleaned_abort };
const max_tasks = 1_000_000;
const phase_ns = 20 * std.time.ns_per_s;

const State = struct {
    sem: rt.Semaphore = .init(0),
    registered: std.atomic.Value(usize) = .init(0),
    cleaned: std.atomic.Value(usize) = .init(0),
    release_ns: std.atomic.Value(u64) = .init(0),
    io: Io,
    steps: []Step,
    stamps: []u64,

    // Only the sole worker touches an ID until its JoinHandle has completed.
    fn move(s: *State, id: usize, from: Step, to: Step) void {
        if (s.steps[id] != from) @panic("unexpected task state");
        s.steps[id] = to;
    }

    fn timestamp(s: *State, id: usize, at: u64) void {
        if (s.stamps.len == 0) return;
        const start = s.release_ns.load(.acquire);
        if (start == 0 or at < start or s.stamps[id] != std.math.maxInt(u64))
            @panic("invalid or duplicate latency sample");
        s.stamps[id] = at - start;
    }
};

const Task = struct {
    pub const Output = usize;
    shared: *State,
    id: usize,
    waiter: rt.Semaphore.Waiter = .{},

    pub fn poll(t: *Task, cx: *rt.Context) rt.Poll(Output) {
        const s = t.shared;
        const resumed = s.steps[t.id] == .waiting;
        const at = if (resumed and s.stamps.len != 0) cx.runtime().now() else 0;
        switch (s.sem.acquire(cx, &t.waiter)) {
            .pending => {
                s.move(t.id, .new, .waiting);
                if (t.waiter.task != cx.header or t.waiter.state != .waiting)
                    @panic("pending without owning a registered waiter");
                _ = s.registered.fetchAdd(1, .release);
                return .pending;
            },
            .ready => {
                s.move(t.id, .waiting, .resumed);
                s.timestamp(t.id, at);
                return .{ .ready = t.id };
            },
        }
    }

    pub fn deinit(t: *Task) void {
        const s = t.shared;
        switch (s.steps[t.id]) {
            .waiting => {
                s.sem.cancel(&t.waiter);
                if (t.waiter.state != .idle or t.waiter.next != null or t.waiter.prev != null)
                    @panic("abort did not withdraw the waiter");
                s.move(t.id, .waiting, .cleaned_abort);
                if (s.stamps.len != 0) s.timestamp(t.id, now(s.io));
            },
            .resumed => {
                if (t.waiter.state != .idle) @panic("wake did not consume the permit");
                s.move(t.id, .resumed, .cleaned_wake);
            },
            else => @panic("cleanup ran early or more than once"),
        }
        _ = s.cleaned.fetchAdd(1, .release);
    }
};

// A single worker cannot poll this marker while the final waiter is still
// running its first poll. The closed semaphore has no other source of wakes.
const Barrier = struct {
    pub const Output = void;
    pub fn poll(_: *Barrier, _: *rt.Context) rt.Poll(void) {
        return .{ .ready = {} };
    }
};

fn now(io: Io) u64 {
    return @intCast(Io.Timestamp.now(io, .awake).toNanoseconds());
}

fn pause(io: Io, deadline: u64) !void {
    if (now(io) >= deadline) return error.WaitersDeadline;
    try Io.sleep(io, .fromMilliseconds(1), .awake);
}

fn awaitResult(comptime T: type, io: Io, h: *rt.JoinHandle(T), deadline: u64) !struct { value: rt.Result(T) } {
    while (true) {
        if (h.tryResult()) |result| return .{ .value = result };
        try pause(io, deadline);
    }
}

fn waiterCount(s: *State) !usize {
    const sem = &s.sem;
    sem.lock.lock();
    defer sem.lock.unlock();
    if (sem.permits != 0) return error.UnexpectedPermits;
    var previous: ?*rt.Semaphore.Waiter = null;
    var cursor = sem.waiters.head;
    var n: usize = 0;
    while (cursor) |waiter| : (cursor = waiter.next) {
        if (n == s.steps.len or waiter.state != .waiting or waiter.task == null or waiter.prev != previous)
            return error.InvalidWaiterQueue;
        previous = waiter;
        n += 1;
    }
    if (sem.waiters.tail != previous) return error.InvalidWaiterQueue;
    return n;
}

fn rss(io: Io) ?u64 {
    if (builtin.os.tag == .macos) {
        var info: std.c.task_vm_info_data_t = undefined;
        var count = std.c.TASK.VM.INFO_COUNT;
        if (std.c.task_info(std.c.mach_task_self(), std.c.TASK.VM.INFO, @ptrCast(&info), &count) != 0)
            return null;
        return info.resident_size;
    }
    const file = Io.Dir.cwd().openFile(io, "/proc/self/status", .{}) catch return null;
    defer file.close(io);
    // procfs reports st_size=0 even when the stream contains a status record.
    var buffer: [4096]u8 = undefined;
    var stream = file.readerStreaming(io, &buffer);
    return procStatusRss(&stream.interface);
}

fn procStatusRss(stream: *Io.Reader) ?u64 {
    var remaining: usize = 64 * 1024;
    while (stream.takeDelimiter('\n') catch return null) |line| {
        if (line.len >= remaining) return null;
        remaining -= line.len + 1;
        if (!std.mem.startsWith(u8, line, "VmRSS:")) continue;
        var values = std.mem.tokenizeAny(u8, line["VmRSS:".len..], " \t");
        const kib = std.fmt.parseInt(u64, values.next() orelse return null, 10) catch return null;
        if (!std.mem.eql(u8, values.next() orelse return null, "kB") or values.next() != null) return null;
        return std.math.mul(u64, kib, 1024) catch return null;
    }
    return null;
}

test "proc status VmRSS is streamed, anchored and converted to bytes" {
    var reader: Io.Reader = .fixed("Name:\twaiters\nVmSize:   1234 kB\nVmRSS:\t   2048 kB\nVmData: 5678 kB\n");
    try std.testing.expectEqual(@as(?u64, 2 * 1024 * 1024), procStatusRss(&reader));
    reader = .fixed("RssAnon:   2048 kB\n");
    try std.testing.expectEqual(@as(?u64, null), procStatusRss(&reader));
}

test "proc status RSS rejects malformed or overflowing values" {
    for ([_][]const u8{ "VmRSS: 1 B", "VmRSS: 1 kB extra", "VmRSS: -1 kB", "VmRSS: 18446744073709551615 kB" }) |line| {
        var reader: Io.Reader = .fixed(line);
        try std.testing.expectEqual(@as(?u64, null), procStatusRss(&reader));
    }
}

fn peakRss() ?u64 {
    var r: std.c.rusage = undefined;
    if (std.c.getrusage(std.c.rusage.SELF, &r) != 0 or r.maxrss < 0) return null;
    const raw: u64 = @intCast(r.maxrss);
    return if (builtin.os.tag == .linux) raw * 1024 else raw;
}

// Nearest rank; measurements are sorted in-place only after the measured interval.
fn percentile(sorted: []const u64, percent: usize) u64 {
    return sorted[(sorted.len * percent + 99) / 100 - 1];
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len > 4) return error.InvalidArguments;
    const n = if (args.len > 1) try std.fmt.parseInt(usize, args[1], 10) else 10_000;
    if (n == 0 or n > max_tasks) return error.InvalidTaskCount;
    const mode = if (args.len > 2) std.meta.stringToEnum(Mode, args[2]) orelse return error.InvalidMode else .wake;
    const timed = if (args.len <= 3 or std.mem.eql(u8, args[3], "timed"))
        true
    else if (std.mem.eql(u8, args[3], "count"))
        false
    else
        return error.InvalidInstrumentation;

    const io = init.io;
    const gpa = std.heap.smp_allocator;
    var runtime: rt.Runtime = undefined;
    try runtime.init(gpa, io, .{ .workers = 1 });
    var runtime_live = true;
    defer if (runtime_live) runtime.deinit();
    const baseline = rss(io);

    const steps = try gpa.alloc(Step, n);
    defer gpa.free(steps);
    @memset(steps, .new);
    const stamps = try gpa.alloc(u64, if (timed) n else 0);
    defer gpa.free(stamps);
    @memset(stamps, std.math.maxInt(u64));
    const handles = try gpa.alloc(rt.JoinHandle(Task), n);
    defer gpa.free(handles);
    @memset(handles, .{ .header = null });
    var state: State = .{ .io = io, .steps = steps, .stamps = stamps };
    defer {
        for (handles) |*h| h.deinit();
        // On a deadline/error the worker may still be using State and its arrays.
        runtime.deinit();
        runtime_live = false;
    }
    const observer_only = rss(io);
    const registration_start = runtime.now();
    const registration_deadline = registration_start + phase_ns;
    for (handles, 0..) |*handle, id| {
        if (id % 256 == 0 and runtime.now() >= registration_deadline) return error.WaitersDeadline;
        handle.* = try runtime.spawn(Task, .{ .shared = &state, .id = id });
    }
    while (state.registered.load(.acquire) != n) try pause(io, registration_deadline);
    var barrier = try runtime.spawn(Barrier, .{});
    defer barrier.deinit();
    try (try awaitResult(Barrier, io, &barrier, registration_deadline)).value;
    const parked_at = runtime.now();
    if (parked_at >= registration_deadline) return error.WaitersDeadline;
    const parked_ns = parked_at - registration_start;
    if (state.cleaned.load(.acquire) != 0 or try waiterCount(&state) != n)
        return error.IncompleteParkedCut;
    for (handles, 0..) |*handle, id| {
        if (handle.isFinished() or steps[id] != .waiting) return error.IncompleteParkedCut;
    }
    const parked = rss(io);

    const release_start = runtime.now();
    state.release_ns.store(release_start, .release);
    const release_deadline = release_start + phase_ns;
    for (handles, 0..) |*handle, id| {
        if (id % 256 == 0 and runtime.now() >= release_deadline) return error.WaitersDeadline;
        switch (mode) {
            .wake => state.sem.release(),
            .abort => handle.abort(),
        }
    }
    const signal_finished = runtime.now();
    const expected_step: Step = if (mode == .wake) .cleaned_wake else .cleaned_abort;
    for (handles, 0..) |*handle, id| {
        const result = (try awaitResult(Task, io, handle, release_deadline)).value;
        if (result) |value| {
            if (mode != .wake or value != id) return error.UnexpectedTaskResult;
        } else |_| {
            if (mode != .abort) return error.UnexpectedTaskResult;
        }
        if (steps[id] != expected_step) return error.MissingCleanup;
    }
    const join_finished = runtime.now();
    if (join_finished >= release_deadline) return error.WaitersDeadline;
    if (state.cleaned.load(.acquire) != n or try waiterCount(&state) != 0)
        return error.LeftoverWaiters;
    const joined = rss(io);

    var p50: ?u64 = null;
    var p99: ?u64 = null;
    if (timed) {
        std.mem.sortUnstable(u64, stamps, {}, comptime std.sort.asc(u64));
        if (stamps[n - 1] == std.math.maxInt(u64)) return error.MissingLatencySample;
        p50 = percentile(stamps, 50);
        p99 = percentile(stamps, 99);
    }

    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writer(io, &buffer);
    const memory_observer_bytes = n * (@sizeOf(rt.JoinHandle(Task)) + @sizeOf(Step)) + stamps.len * @sizeOf(u64);
    try stdout.interface.print(
        "os={s} arch={s} mode={s} workers=1 tasks={d} registered={d} joined={d} cleanup={d} remaining_waiters=0 instrumentation={s} observer_bytes={d}\n" ++
            "park_ns={d} signal_ns={d} release_to_join_ns={d} latency={s} p50_ns={?d} p99_ns={?d}\n" ++
            "rss_bytes baseline={?d} observer_only={?d} parked={?d} joined={?d} process_peak={?d}\n",
        .{
            @tagName(builtin.os.tag), @tagName(builtin.cpu.arch),      @tagName(mode),                n,                                                            n,   n,   n,        if (timed) "timed" else "count", memory_observer_bytes,
            parked_ns,                signal_finished - release_start, join_finished - release_start, if (mode == .wake) "release_to_poll" else "abort_to_cleanup", p50, p99, baseline, observer_only,                   parked,
            joined,                   peakRss(),
        },
    );
    try stdout.interface.flush();
}

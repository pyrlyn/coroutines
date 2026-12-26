const std = @import("std");
const sm = @import("state_machine");
const Io = std.Io;
const Context = struct {
    items: []u64,
    pub fn work(c: Context, range: sm.Range, _: usize) void {
        for (c.items[range.start..range.end]) |*v| v.* +%= 1;
    }
};
const Task = struct {
    ctx: Context,
    range: sm.Range,
    pub fn step(t: *Task) sm.Step {
        Context.work(t.ctx, t.range, sm.currentWorker() orelse 0);
        return .done;
    }
};
fn now(io: Io) i96 { return Io.Timestamp.now(io, .awake).toNanoseconds(); }
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var out: [4096]u8 = undefined;
    var fw = Io.File.stdout().writerStreaming(io, &out);
    const w = &fw.interface;
    var threaded: Io.Threaded = .init(std.heap.c_allocator, .{});
    defer threaded.deinit();
    var pool: sm.Pool = undefined;
    pool.init(threaded.io(), .{ .threads = 4 });
    defer pool.deinit();
    var items: [2048]u64 = undefined;
    const sizes = [_]usize{ 8, 2048 };
    const grains = [_]usize{ 1, 256 };
    const names = [_][]const u8{ "legacy", "bulk-forced", "bulk-adaptive" };
    for (sizes, grains) |size, grain| {
        const reps: usize = if (size == 8) 20000 else 5000;
        const ctx: Context = .{ .items = items[0..size] };
        for (0..4) |round| {
            for (0..3) |index| {
                const mode = (round + index) % 3;
                @memset(items[0..size], 0);
                var tasks: [8]Task = undefined;
                for (&tasks, 0..) |*task, i| task.* = .{ .ctx = ctx, .range = .{ .start = i * grain, .end = (i + 1) * grain } };
                const start = now(io);
                for (0..reps) |_| {
                    if (mode == 0)
                        try pool.run(Task, &tasks, .{ .chunk = 1 })
                    else
                        try pool.runRange(Context, ctx, size, Context.work, .{ .grain = grain, .min_parallel_items = if (mode == 1) 0 else 1024 });
                }
                const elapsed = now(io) - start;
                for (items[0..size]) |value| if (value != reps) return error.BadChecksum;
                try w.print("size={d} grain={d} round={d} mode={s} workers={d} ns_per_batch={d} checksum={d}\n", .{size,grain,round,names[mode],pool.workers(),@divTrunc(elapsed,@as(i96,@intCast(reps))),reps*size});
            }
        }
    }
    try w.flush();
}

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("spindle", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tests = b.addTest(.{ .root_module = mod });
    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);

    // Benchmarks are ReleaseFast unless -Dbench-optimize says otherwise.
    const bench_optimize = b.option(std.builtin.OptimizeMode, "bench-optimize", "Optimization mode of the bench binary (default ReleaseFast)") orelse std.builtin.OptimizeMode.ReleaseFast;
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench/main.zig"),
        .target = target,
        .optimize = bench_optimize,
        .link_libc = target.result.os.tag != .windows,
    });
    bench_mod.addImport("spindle", b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = bench_optimize,
    }));
    const bench_exe = b.addExecutable(.{ .name = "bench", .root_module = bench_mod });
    b.installArtifact(bench_exe);
    const run_bench = b.addRunArtifact(bench_exe);
    b.step("bench", "Run benchmarks (ReleaseFast)").dependOn(&run_bench.step);

    // `rt` runtime benchmarks (same workloads as the tokio / Go programs).
    const bench_rt_mod = b.createModule(.{
        .root_source_file = b.path("bench/rt.zig"),
        .target = target,
        .optimize = .ReleaseFast,
        .link_libc = target.result.os.tag != .windows,
    });
    const rt_bench_import = b.createModule(.{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = .ReleaseFast,
    });
    bench_rt_mod.addImport("spindle", rt_bench_import);
    const bench_rt_exe = b.addExecutable(.{ .name = "bench-rt", .root_module = bench_rt_mod });
    b.installArtifact(bench_rt_exe);
    const run_bench_rt = b.addRunArtifact(bench_rt_exe);
    b.step("bench-rt", "Run rt benchmarks (ReleaseFast)").dependOn(&run_bench_rt.step);

    // Opt-in: the default build and test graph do not allocate benchmark tasks.
    if (target.result.os.tag == .macos or target.result.os.tag == .linux) {
        const waiters_mod = b.createModule(.{
            .root_source_file = b.path("bench/waiters.zig"),
            .target = target,
            .optimize = bench_optimize,
            .link_libc = true,
        });
        waiters_mod.addImport("spindle", if (bench_optimize == .fast) rt_bench_import else b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = bench_optimize,
        }));
        const waiters_exe = b.addExecutable(.{ .name = "bench-waiters", .root_module = waiters_mod });
        const waiter_metrics = b.addRunArtifact(b.addTest(.{ .root_module = waiters_mod }));
        b.step("test-waiter-metrics", "Run the waiters memory-metric parser tests").dependOn(&waiter_metrics.step);
        const waiters = b.addRunArtifact(waiters_exe);
        const waiter_count = b.option(usize, "waiter-count", "Number of live waiters (default 10000)") orelse 10_000;
        const waiter_mode = b.option([]const u8, "waiter-mode", "wake or abort (default wake)") orelse "wake";
        const waiter_instrumentation = b.option([]const u8, "waiter-instrumentation", "timed or count (default timed)") orelse "timed";
        waiters.addArgs(&.{ b.fmt("{d}", .{waiter_count}), waiter_mode, waiter_instrumentation });
        const install_waiters = b.addInstallArtifact(waiters_exe, .{});
        b.step("build-bench-waiters", "Install only the opt-in waiters benchmark").dependOn(&install_waiters.step);
        b.step("bench-waiters", "Measure suspended rt tasks (macOS/Linux)").dependOn(&waiters.step);
    }

    // Memory of an idle runtime and of parked tasks (Linux).
    if (target.result.os.tag == .linux) {
        const bench_mem_mod = b.createModule(.{
            .root_source_file = b.path("bench/mem.zig"),
            .target = target,
            .optimize = .ReleaseFast,
        });
        bench_mem_mod.addImport("spindle", rt_bench_import);
        b.installArtifact(b.addExecutable(.{ .name = "bench-mem", .root_module = bench_mem_mod }));
    }
}

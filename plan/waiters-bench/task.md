# Waiters benchmark

Add a standalone, opt-in benchmark for 10k, 100k and 1M simultaneously
suspended runtime tasks. First prove one worker and one intrusive semaphore
without changing the scheduler. Verify the suspended cut, every wake/abort
result, cleanup and removal of the waiters. Report monotonic timings and
per-process memory; separate full timing instrumentation from counting-only.
Run a bounded 10k smoke and the existing Zig tests before larger runs. Do not
claim untested operating systems, multi-worker scaling or socket throughput.

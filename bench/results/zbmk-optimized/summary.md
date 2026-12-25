# zbmk spindle (zbmk-optimized)

- Suite: `bench/zbmk/suite.toml`
- Host: Linux x86_64, , ? logical CPUs, 0 MiB RAM
- zbmk: 0.1.0
- Date: unix ms 1798208393033–1798208416986

Wall time, throughput and peak RSS are zbmk process measurements (median of measured runs).
ns/op and allocs are from one extra run of the same command (the binary's timed region and counting allocator).

| benchmark | status | ops | wall p50 | throughput | peak RSS p50 | peak RSS max | ns/op (internal) | allocs | alloc bytes |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| sm-switch | ok | 10000000 | 22.721 ms | 4.54e+08/s | 4.270 MiB | 4.270 MiB | 2.051 | 0.0 | 0 B |
| sm-parallel-small | ok | 10000 | 5.807 ms | 1.71e+06/s | 4.270 MiB | 4.270 MiB | 540.238 | 1.0 | 234.4 KiB |
| sm-parallel-large | ok | 100000 | 49.046 ms | 2.04e+06/s | 5.383 MiB | 5.438 MiB | 486.886 | 1.0 | 2.289 MiB |
| sm-1thread-small | ok | 10000 | 19.374 ms | 5.12e+05/s | 4.270 MiB | 4.270 MiB | 1848.017 | 1.0 | 234.4 KiB |
| sm-1thread-large | ok | 100000 | 185.731 ms | 5.37e+05/s | 4.324 MiB | 4.395 MiB | 1848.354 | 1.0 | 2.289 MiB |
| io-group-small | ok | 10000 | 7.350 ms | 1.4e+06/s | 4.395 MiB | 4.395 MiB | 704.824 | 16.0 | 1.1 KiB |
| io-group-large | ok | 100000 | 73.929 ms | 1.44e+06/s | 4.395 MiB | 4.395 MiB | 520.951 | 16.0 | 1.1 KiB |
| ev-switch | ok | 400000 | 1.340 s | 2.98e+05/s | 4.395 MiB | 4.395 MiB | 744.844 | 1.0 | 1.020 MiB |
| ev-group-small | ok | 1000 | 1.044 s | 958/s | 4.395 MiB | 4.395 MiB | 1158.643 | 15.0 | 7.723 MiB |
| rt-switch-ct-small | ok | 2000000 | 36.357 ms | 5.32e+07/s | 4.395 MiB | 4.395 MiB | 17.632 | 0.0 | 0 B |
| rt-switch-ct-large | ok | 20000000 | 353.543 ms | 5.62e+07/s | 4.395 MiB | 4.395 MiB | 17.634 | 0.0 | 0 B |
| rt-joinone-ct-small | ok | 20000 | 1.461 ms | 1.37e+07/s | 4.395 MiB | 4.395 MiB | 41.495 | 0.0001 | 3 B |
| rt-joinone-ct-large | ok | 200000 | 8.444 ms | 2.37e+07/s | 4.395 MiB | 4.395 MiB | 38.897 | 0.0 | 0 B |
| rt-spawn-ct-small | ok | 50000 | 3.598 ms | 1.37e+07/s | 4.395 MiB | 4.395 MiB | 61.015 | 0.0001 | 52 B |
| rt-spawn-ct-large | ok | 1000000 | 63.659 ms | 1.56e+07/s | 32.473 MiB | 32.473 MiB | 61.460 | 0.0 | 36 B |
| rt-spawn-mt-small | ok | 50000 | 4.565 ms | 1.1e+07/s | 4.395 MiB | 4.395 MiB | 61.896 | 0.0001 | 52 B |
| rt-spawn-mt-large | ok | 1000000 | 62.610 ms | 1.6e+07/s | 33.340 MiB | 33.340 MiB | 60.759 | 0.0 | 36 B |
| rt-pingpong-ct-small | ok | 10000 | 1.310 ms | 7.14e+06/s | 4.395 MiB | 4.395 MiB | 70.784 | 0.0001 | 6 B |
| rt-pingpong-ct-large | ok | 100000 | 7.541 ms | 1.32e+07/s | 4.395 MiB | 4.395 MiB | 69.729 | 0.0 | 0 B |
| rt-fanin-ct-small | ok | 20000 | 4.254 ms | 4.65e+06/s | 4.395 MiB | 4.395 MiB | 89.562 | 0.0007 | 127 B |
| rt-fanin-ct-large | ok | 200000 | 21.837 ms | 9.12e+06/s | 16.203 MiB | 16.207 MiB | 116.511 | 0.0001 | 88 B |
| mem-idle-ct | ok | 1 | 20.591 ms | 48.6/s | 4.395 MiB | 4.395 MiB | — | — | 72.0 KiB |
| mem-idle-mt4 | ok | 1 | 20.877 ms | 47.9/s | 4.395 MiB | 4.395 MiB | — | — | 348.0 KiB |
| mem-parked-never-small | ok | 1000 | 22.489 ms | 4.43e+04/s | 4.395 MiB | 4.395 MiB | — | — | 28 B |
| mem-parked-never-large | ok | 10000 | 29.006 ms | 3.35e+05/s | 4.395 MiB | 4.395 MiB | — | — | 27 B |
| mem-parked-sem-large | ok | 10000 | 25.474 ms | 3.62e+05/s | 4.395 MiB | 4.395 MiB | — | — | 32 B |


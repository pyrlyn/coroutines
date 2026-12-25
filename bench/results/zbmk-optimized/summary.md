# zbmk spindle (zbmk-optimized)

- Suite: `bench/zbmk/suite.toml`
- Host: Linux x86_64, , ? logical CPUs, 0 MiB RAM
- zbmk: 0.1.0
- Date: unix ms 1798207413434–1798207438962

Wall time, throughput and peak RSS are zbmk process measurements (median of measured runs).
ns/op and allocs are from one extra run of the same command (the binary's timed region and counting allocator).

| benchmark | status | ops | wall p50 | throughput | peak RSS p50 | peak RSS max | ns/op (internal) | allocs | alloc bytes |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| sm-switch | ok | 10000000 | 22.300 ms | 4.51e+08/s | 4.250 MiB | 4.250 MiB | 2.165 | 0.0 | 0 B |
| sm-parallel-small | ok | 10000 | 6.190 ms | 1.6e+06/s | 4.250 MiB | 4.250 MiB | 526.965 | 1.0 | 234.4 KiB |
| sm-parallel-large | ok | 100000 | 50.790 ms | 1.97e+06/s | 5.383 MiB | 5.441 MiB | 486.417 | 1.0 | 2.289 MiB |
| sm-1thread-small | ok | 10000 | 19.217 ms | 5.19e+05/s | 4.250 MiB | 4.250 MiB | 1844.858 | 1.0 | 234.4 KiB |
| sm-1thread-large | ok | 100000 | 186.111 ms | 5.37e+05/s | 4.324 MiB | 4.324 MiB | 1846.344 | 1.0 | 2.289 MiB |
| io-group-small | ok | 10000 | 8.008 ms | 1.29e+06/s | 4.250 MiB | 4.250 MiB | 675.490 | 16.0 | 1.1 KiB |
| io-group-large | ok | 100000 | 65.162 ms | 1.44e+06/s | 4.250 MiB | 4.250 MiB | 614.128 | 16.0 | 1.1 KiB |
| ev-switch | ok | 400000 | 1.349 s | 2.96e+05/s | 4.250 MiB | 4.250 MiB | 830.989 | 1.0 | 1.008 MiB |
| ev-group-small | ok | 1000 | 1.043 s | 958/s | 4.250 MiB | 4.250 MiB | 1074.650 | 15.0 | 7.559 MiB |
| rt-switch-ct-small | ok | 2000000 | 54.034 ms | 3.69e+07/s | 4.250 MiB | 4.250 MiB | 27.164 | 0.0 | 0 B |
| rt-switch-ct-large | ok | 20000000 | 533.533 ms | 3.67e+07/s | 4.250 MiB | 4.250 MiB | 26.454 | 0.0 | 0 B |
| rt-joinone-ct-small | ok | 20000 | 1.322 ms | 1.47e+07/s | 4.250 MiB | 4.375 MiB | 39.917 | 0.0001 | 3 B |
| rt-joinone-ct-large | ok | 200000 | 8.504 ms | 2.33e+07/s | 4.375 MiB | 4.375 MiB | 41.149 | 0.0 | 0 B |
| rt-spawn-ct-small | ok | 50000 | 3.581 ms | 1.39e+07/s | 4.375 MiB | 4.375 MiB | 64.962 | 0.0001 | 52 B |
| rt-spawn-ct-large | ok | 1000000 | 67.383 ms | 1.48e+07/s | 40.102 MiB | 40.102 MiB | 70.018 | 0.0 | 44 B |
| rt-spawn-mt-small | ok | 50000 | 4.225 ms | 1.18e+07/s | 4.719 MiB | 4.719 MiB | 62.437 | 0.0001 | 52 B |
| rt-spawn-mt-large | ok | 1000000 | 68.438 ms | 1.46e+07/s | 40.969 MiB | 40.969 MiB | 65.120 | 0.0 | 44 B |
| rt-pingpong-ct-small | ok | 10000 | 1.712 ms | 5.55e+06/s | 4.375 MiB | 4.375 MiB | 102.352 | 0.0001 | 6 B |
| rt-pingpong-ct-large | ok | 100000 | 11.456 ms | 8.14e+06/s | 4.375 MiB | 4.375 MiB | 102.028 | 0.0 | 0 B |
| rt-fanin-ct-small | ok | 20000 | 6.095 ms | 2.94e+06/s | 4.375 MiB | 4.375 MiB | 134.808 | 0.0003 | 101 B |
| rt-fanin-ct-large | ok | 200000 | 37.098 ms | 5.5e+06/s | 17.352 MiB | 17.352 MiB | 164.237 | 0.0001 | 83 B |
| mem-idle-ct | ok | 1 | 20.665 ms | 48.4/s | 4.500 MiB | 4.500 MiB | — | — | 92.0 KiB |
| mem-idle-mt4 | ok | 1 | 20.828 ms | 48/s | 4.500 MiB | 4.500 MiB | — | — | 368.0 KiB |
| mem-parked-never-small | ok | 1000 | 22.183 ms | 4.5e+04/s | 4.500 MiB | 4.500 MiB | — | — | 32 B |
| mem-parked-never-large | ok | 10000 | 25.155 ms | 3.98e+05/s | 4.500 MiB | 4.500 MiB | — | — | 32 B |
| mem-parked-sem-large | ok | 10000 | 25.347 ms | 3.93e+05/s | 4.500 MiB | 4.500 MiB | — | — | 64 B |


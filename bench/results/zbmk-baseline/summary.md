# zbmk spindle (zbmk-baseline)

- Suite: `bench/zbmk/suite.toml`
- Host: Linux x86_64, , ? logical CPUs, 0 MiB RAM
- zbmk: 0.1.0
- Date: unix ms 1798206683501–1798206712191

Wall time, throughput and peak RSS are zbmk process measurements (median of measured runs).
ns/op and allocs are from one extra run of the same command (the binary's timed region and counting allocator).

| benchmark | status | ops | wall p50 | throughput | peak RSS p50 | peak RSS max | ns/op (internal) | allocs | alloc bytes |
|---|---|---:|---:|---:|---:|---:|---:|---:|---:|
| sm-switch | ok | 10000000 | 20.916 ms | 4.7e+08/s | 4.293 MiB | 4.293 MiB | 2.094 | 0.0 | 0 B |
| sm-parallel-small | ok | 10000 | 6.183 ms | 1.61e+06/s | 4.293 MiB | 4.293 MiB | 541.414 | 1.0 | 234.4 KiB |
| sm-parallel-large | ok | 100000 | 50.043 ms | 1.98e+06/s | 5.438 MiB | 5.441 MiB | 483.445 | 1.0 | 2.289 MiB |
| sm-1thread-small | ok | 10000 | 19.265 ms | 5.19e+05/s | 4.293 MiB | 4.293 MiB | 1844.600 | 1.0 | 234.4 KiB |
| sm-1thread-large | ok | 100000 | 186.838 ms | 5.32e+05/s | 4.324 MiB | 4.324 MiB | 1844.502 | 1.0 | 2.289 MiB |
| io-group-small | ok | 10000 | 8.028 ms | 1.24e+06/s | 4.293 MiB | 4.293 MiB | 706.184 | 16.0 | 1.1 KiB |
| io-group-large | ok | 100000 | 77.807 ms | 1.26e+06/s | 4.293 MiB | 4.293 MiB | 642.773 | 16.0 | 1.1 KiB |
| ev-switch | ok | 400000 | 1.345 s | 2.96e+05/s | 4.293 MiB | 4.293 MiB | 743.205 | 1.0 | 60.508 MiB |
| ev-group-small | ok | 1000 | 1.046 s | 957/s | 4.418 MiB | 4.418 MiB | 1061.983 | 15.0 | 840.559 MiB |
| rt-switch-ct-small | ok | 2000000 | 87.007 ms | 2.29e+07/s | 4.418 MiB | 4.418 MiB | 39.829 | 0.0 | 0 B |
| rt-switch-ct-large | ok | 20000000 | 876.422 ms | 2.26e+07/s | 4.418 MiB | 4.418 MiB | 40.103 | 0.0 | 0 B |
| rt-joinone-ct-small | ok | 20000 | 2.558 ms | 7.73e+06/s | 4.418 MiB | 4.418 MiB | 89.993 | 0.0001 | 3 B |
| rt-joinone-ct-large | ok | 200000 | 18.681 ms | 1.05e+07/s | 4.418 MiB | 4.418 MiB | 89.525 | 0.0 | 0 B |
| rt-spawn-ct-small | ok | 50000 | 5.612 ms | 8.94e+06/s | 5.473 MiB | 5.473 MiB | 102.046 | 0.0002 | 94 B |
| rt-spawn-ct-large | ok | 1000000 | 130.597 ms | 7.7e+06/s | 70.723 MiB | 70.723 MiB | 120.406 | 0.0001 | 76 B |
| rt-spawn-mt-small | ok | 50000 | 5.532 ms | 8.92e+06/s | 6.715 MiB | 6.715 MiB | 89.620 | 0.0002 | 94 B |
| rt-spawn-mt-large | ok | 1000000 | 88.519 ms | 1.1e+07/s | 71.965 MiB | 71.965 MiB | 179.284 | 0.0001 | 76 B |
| rt-pingpong-ct-small | ok | 10000 | 1.789 ms | 5.47e+06/s | 4.543 MiB | 4.543 MiB | 107.813 | 0.0001 | 6 B |
| rt-pingpong-ct-large | ok | 100000 | 12.095 ms | 8.3e+06/s | 4.543 MiB | 4.543 MiB | 124.280 | 0.0 | 0 B |
| rt-fanin-ct-small | ok | 20000 | 7.986 ms | 2.44e+06/s | 4.543 MiB | 4.543 MiB | 140.146 | 0.0003 | 101 B |
| rt-fanin-ct-large | ok | 200000 | 39.085 ms | 4.97e+06/s | 17.348 MiB | 17.348 MiB | 163.014 | 0.0001 | 83 B |
| mem-idle-ct | ok | 1 | 20.566 ms | 48.6/s | 4.543 MiB | 4.543 MiB | — | — | 92.0 KiB |
| mem-idle-mt4 | ok | 1 | 20.819 ms | 48/s | 4.543 MiB | 4.543 MiB | — | — | 368.0 KiB |
| mem-parked-never-small | ok | 1000 | 22.252 ms | 4.48e+04/s | 4.543 MiB | 4.543 MiB | — | — | 65 B |
| mem-parked-never-large | ok | 10000 | 25.401 ms | 3.63e+05/s | 4.543 MiB | 4.543 MiB | — | — | 64 B |
| mem-parked-sem-large | ok | 10000 | 26.779 ms | 3.61e+05/s | 4.543 MiB | 4.543 MiB | — | — | 64 B |


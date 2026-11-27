# Benchmarks

Pure-Dart benchmarks for `datum`, `datum_sqlite` and `datum_hive`, under the
JIT VM and as AOT executables. Each case runs one warm-up, then N timed runs.

```sh
tool/bench.sh                    # working tree
RUNS=10 tool/bench.sh main       # compare against a git ref
```

## 2.0.0 against 1.1.0

Median of 10 runs, ms, Apple M1 Pro, Dart 3.13.4. Negative is faster.

| Case | 1.1.0 JIT | 2.0.0 JIT | | 1.1.0 AOT | 2.0.0 AOT | |
|---|---:|---:|---:|---:|---:|---:|
| push x500 | 60.74 | 10.73 | -82% | 31.34 | 4.32 | -86% |
| sync 500 queued creates, state watched | 11.17 | 8.25 | -26% | 10.65 | 4.67 | -56% |
| status written 10000 times, watched | 3.96 | 5.18 | +31% | 5.21 | 5.80 | +11% |
| watchAll, 500-write burst | 227.31 | 2.70 | -99% | 353.99 | 2.53 | -99% |
| sync after 1 write, 5000-item store | 30.96 | 0.22 | -99% | 36.03 | 0.04 | -100% |
| max isolate stall, same sync | 30.61 | 0.22 | -99% | 36.40 | 0.05 | -100% |
| pull 2000 remote items | 98.44 | 35.93 | -64% | 68.28 | 35.36 | -48% |
| Datum.synchronize, 3 types x 1000, 20 pending, 2ms RTT | 99.31 | 86.00 | -13% | 98.73 | 83.77 | -15% |
| createAll 3000 | 1043.70 | 23.87 | -98% | 1010.90 | 26.90 | -97% |
| readAll(u1) x50, 10% of 20000 rows | 467.54 | 447.21 | -4% | 485.41 | 474.82 | -2% |
| watchCount, 200-write burst | 62.47 | 68.68 | +10% | 63.79 | 72.56 | +14% |
| enqueue 1000 ops + dequeue all | 665.45 | 785.56 | +18% | 655.80 | 754.66 | +15% |

- Sync after one write no longer rehashes the store: the content hash is kept
  up to date by each write.
- Sync status lives in `signals_core` signals: writing it 10,000 times costs
  more, which buys the faster syncs above.
- SQLite pending-queue cost is dominated by JSON-encoding each operation; its
  spread between runs is up to 90 ms.
- `datum_hive` 1.1.0 needs Flutter, so it has no VM baseline.

## 50,000 rows

`datum_sqlite/benchmark/*_scale_benchmark.dart` and
`datum_hive/benchmark/*_scale_benchmark.dart` load 50,000 rows, read them and
run a full sync, reporting time and resident memory. A full sync of 50,000
unchanged rows takes about 1.2 s and peaks under 200 MB (AOT).

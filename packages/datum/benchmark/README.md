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

## 50,000 to 1,000,000 rows

`datum_sqlite/benchmark/sqlite_scale_benchmark.dart` and
`datum_hive/benchmark/hive_scale_benchmark.dart` load `--rows` rows (default
50,000), read them, sync them, pull them into an empty store and upload them
after writing them offline. They report time, resident memory and the longest
time the isolate went without running a timer (what a UI shows as a freeze).

```sh
cd packages/datum_sqlite
dart compile exe benchmark/sqlite_scale_benchmark.dart -o /tmp/scale
/tmp/scale --rows 1000000 --runs 1 --only 'first sync'   # one case per process
```

1,000,000 rows of one user, AOT, Apple M1 Pro, one run per case; every case
checks its result (rows stored, rows uploaded, queue empty).

| Case | SQLite time | SQLite freeze | Hive time | Hive freeze |
|---|---:|---:|---:|---:|
| Full sync, nothing to transfer | 32.4 s | 37 ms | 36.4 s | 101 ms |
| Full sync, 1% changed remotely | 36.4 s | 35 ms | 35.9 s | 104 ms |
| First sync pulls every row into an empty store | 41.7 s | 35 ms | 69.2 s | 101 ms |
| `saveMany` of every row, offline | 110.2 s | 94 ms | 106.2 s | 22 ms |
| Sync uploads every row written offline | 81.8 s | 86 ms | 47.3 s | 744 ms |
| `readAll` | 6.3 s | 39 ms | 5.2 s | 105 ms |
| `watchCount`, first emission | 32 ms | 32 ms | n/a | n/a |
| Adapter `createAll`, one call | 10.8 s | 10.8 s | 36.3 s | 65 ms |

- **Memory, SQLite.** An upload reads the queue 5,000 operations at a time:
  uploading a million rows raises resident memory by 20 MB (measured against
  a remote that stores nothing). A full sync or a first pull holds the
  remote's rows as one list: 130 to 190 MB more.
- **Memory, Hive.** Boxes live in memory: 1.7 to 3.8 GB at a million rows,
  and the upload sorts the whole queue in one step (the 744 ms). Use SQLite
  for stores this large.
- **The freezes that remain on SQLite are the disk.** Traced at 200,000
  rows: every stall over 12 ms is one SQLite call waiting for it (a commit, a
  write that spills the page cache, a queue delete), none is Dart code.
  `PRAGMA journal_mode=WAL` with `synchronous=NORMAL` takes the wait out of
  most commits; `IsolatedSqliteLocalAdapter` (`--isolated`) runs the database
  on a worker isolate.

  | Longest freeze, ms: first sync / `saveMany` / upload | default journal | WAL, `synchronous=NORMAL` | worker isolate |
  |---|---:|---:|---:|
  | 50,000 rows | 17 / 17 / 25 | | 8 / 11 / 9 |
  | 200,000 rows | 51 / 93 / 53 | 8 / 46 / 67 | 10 / 20 / 29 |
  | 1,000,000 rows, remote not held in memory (median of 3) | | 73 / 42 / 42 | 76 / 14 / 13 |
  | the same, remote read in pages (`PagedReadCapable`) | | 28 / 42 / 42 | 13 / 14 / 13 |

  The first two rows are from the suite above, whose in-memory remote keeps
  every row on the heap; with that at a million rows the garbage collector,
  which stops both isolates, dominates (104 to 229 ms on the worker). The last
  two rows use a remote that generates its rows, as a server would. A first
  pull from a remote that only has `readAll` keeps the pulled rows as one
  list (550 MB at a million); read in pages it holds 65 MB.
- **One transaction is one freeze.** The adapter's `createAll` with a million
  rows holds the isolate for its whole run; `saveMany` writes slices of 200.
- **Sync timeout.** `DatumConfig.syncTimeout` defaults to 2 minutes. These
  runs fit on a desktop; raise it for a store this size on a phone.
- At 50,000 rows a full sync takes about 1.6 s on SQLite.

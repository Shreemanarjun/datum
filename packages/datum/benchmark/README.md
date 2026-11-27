# Benchmarks

Pure-Dart benchmarks for `datum`, `datum_sqlite` and `datum_hive`. They run
under the JIT VM (`dart run`) and as AOT executables (`dart compile exe`), with
no Flutter.

```sh
tool/bench.sh                         # working tree, 3 and 10 runs per case
RUNS=3,5,10 tool/bench.sh main        # compare against a git ref
PKGS="datum datum_sqlite" tool/bench.sh main
```

- Every case does one untimed warm-up run, then N timed runs. The report gives
  the mean, median, min and sample stdev.
- Each run builds its own fixtures, and only the code under test is timed.
- `tool/bench.sh` checks each git ref out into a temporary worktree and copies
  today's benchmark sources into it, so old code is measured with the same
  harness.

| Suite | Source |
|---|---|
| sync engine | [`sync_benchmark.dart`](sync_benchmark.dart) |
| SQLite adapter (file database) | [`../../datum_sqlite/benchmark/sqlite_benchmark.dart`](../../datum_sqlite/benchmark/sqlite_benchmark.dart) |
| Hive adapter (file boxes) | [`../../datum_hive/benchmark/hive_benchmark.dart`](../../datum_hive/benchmark/hive_benchmark.dart) |
| SQLite adapter, 50,000 rows | [`../../datum_sqlite/benchmark/sqlite_scale_benchmark.dart`](../../datum_sqlite/benchmark/sqlite_scale_benchmark.dart) |
| Hive adapter, 50,000 rows | [`../../datum_hive/benchmark/hive_scale_benchmark.dart`](../../datum_hive/benchmark/hive_scale_benchmark.dart) |

## Results, 2026-11-26

Measured on an Apple Silicon Mac, Dart 3.13.4. Values are the mean of 10 runs,
in ms. The before column is `main`.

### Sync engine (in-memory local adapter, mock remote)

| Case | JIT before | JIT after | AOT before | AOT after |
|---|---:|---:|---:|---:|
| `push` ×500 | 50.6 | 8.1 | 29.0 | 9.0 |
| `watchAll` during a 500-write burst | 230.6 | 3.3 | 348.0 | 2.5 |
| Pull 2,000 remote items | 101.9 | 44.3 | 68.0 | 46.2 |
| Longest isolate stall in a sync after 1 write (5,000-item store) | 30.2 | 13.1 | 33.9 | 15.0 |
| Wall time of that same sync | 30.1 | 33.9 | 33.5 | 37.6 |
| `Datum.synchronize`, 3 types ×1,000 items, 20 pending, 2 ms remote round-trip | 106.6 | 100.2 | 105.3 | 101.1 |

### SQLite adapter

| Case | JIT before | JIT after | AOT before | AOT after |
|---|---:|---:|---:|---:|
| `createAll` 3,000 | 1010.4 | 23.0 | 1038.7 | 26.8 |
| `readAll(userId)` ×50 (user owns 10% of 20,000 rows) | 465.1 | 443.5 | 485.2 | 462.1 |
| `watchCount` during a 200-write burst | 79.5 | 75.4 | 66.7 | 66.5 |
| Enqueue 1,000 pending ops, then dequeue all | 762.2 | 770.9 | 691.8 | 730.6 |

### Hive adapter

`datum_hive` became pure Dart in this change, so `main` can't run under the
Dart VM. To compare like with like, the first two columns were both measured
with `flutter test` (mean of 5 runs).

| Case | Before (`flutter test`) | After (`flutter test`) | After (Dart VM, JIT) | After (AOT) |
|---|---:|---:|---:|---:|
| Enqueue 1,000 ops | 2093.4 | 171.2 | 23.7 | 24.1 |
| Dequeue 1,000 ops | 2034.8 | 131.2 | 24.5 | 24.8 |

### Reading the numbers

- **Stall versus wall time.** The content rehash for stores of 500 or more
  items now runs on a background isolate. That halves the longest freeze of the
  calling (UI) isolate. Copying the data to the isolate adds about 4 ms of wall
  time, which is the deliberate trade.
- **Global sync.** The saving is per-manager metadata round-trips: one cycle
  per manager instead of two. It grows with real network latency and with the
  number of registered types.
- **AOT can be slower than JIT** here. Cases dominated by JSON and SHA-256
  work benefit from the JIT's runtime-specialized code. Compare like with like.
- **SQLite pending-queue cost** is dominated by JSON-encoding each op's payload.
  Its slower AOT mean (691.8 → 730.6) is within the run-to-run spread for that
  case (up to 54 ms stdev).

## State in signals (`signals_core`), 2026-11-27

Before: commit `c84704d`, state in rxdart subjects. After: state in
`signals_core` signals. Apple M1 Pro, Dart 3.13.4, same `pubspec.lock`.

```sh
RUNS=3,5,10 PKGS=datum tool/bench.sh c84704d
```

### 10 runs: mean / median / min / stdev, ms

| Case | Mode | Before | After | Median |
|---|---|---|---|---:|
| `push` x500 | JIT | 4.81 / 4.77 / 4.50 / 0.27 | 4.85 / 4.62 / 4.31 / 0.64 | -3% |
| `push` x500 | AOT | 5.55 / 5.43 / 5.09 / 0.49 | 4.62 / 4.61 / 4.45 / 0.18 | -15% |
| sync 500 queued creates, status watched | JIT | 6.82 / 6.80 / 6.36 / 0.31 | 5.35 / 5.28 / 4.92 / 0.39 | -22% |
| sync 500 queued creates, status watched | AOT | 6.51 / 6.52 / 6.47 / 0.02 | 4.55 / 4.50 / 4.45 / 0.12 | -31% |
| status written 10,000 times, watched | JIT | 3.83 / 3.81 / 3.59 / 0.19 | 4.96 / 4.73 / 4.49 / 0.51 | +24% |
| status written 10,000 times, watched | AOT | 4.86 / 4.81 / 4.74 / 0.13 | 5.52 / 5.51 / 5.14 / 0.37 | +15% |
| `watchAll` during a 500-write burst | JIT | 2.67 / 2.56 / 2.32 / 0.34 | 2.52 / 2.53 / 2.08 / 0.31 | -1% |
| `watchAll` during a 500-write burst | AOT | 2.50 / 2.42 / 2.29 / 0.34 | 2.33 / 2.41 / 1.41 / 0.35 | -0% |
| sync after 1 write, 5,000-item store | JIT | 32.15 / 31.33 / 30.19 / 2.17 | 34.84 / 34.47 / 33.13 / 1.26 | +10% |
| sync after 1 write, 5,000-item store | AOT | 36.95 / 36.45 / 35.12 / 1.59 | 38.89 / 37.74 / 36.20 / 4.39 | +4% |
| longest isolate stall in that sync | JIT | 11.25 / 10.59 / 9.94 / 1.58 | 13.49 / 12.80 / 11.72 / 1.85 | +21% |
| longest isolate stall in that sync | AOT | 15.01 / 14.28 / 14.11 / 1.48 | 15.45 / 15.41 / 14.97 / 0.40 | +8% |
| pull 2,000 remote items | JIT | 41.60 / 41.05 / 39.85 / 1.62 | 46.97 / 45.68 / 45.08 / 2.72 | +11% |
| pull 2,000 remote items | AOT | 44.36 / 44.17 / 43.51 / 0.86 | 46.53 / 46.53 / 45.52 / 0.69 | +5% |
| `Datum.synchronize`, 3 types x 1,000, 20 pending, 2 ms round-trip | JIT | 89.39 / 88.84 / 87.91 / 1.53 | 90.05 / 90.08 / 85.78 / 2.04 | +1% |
| `Datum.synchronize`, 3 types x 1,000, 20 pending, 2 ms round-trip | AOT | 90.62 / 90.84 / 88.74 / 1.40 | 91.61 / 91.61 / 89.67 / 1.01 | +1% |

### Median by run count (3 / 5 / 10 runs), ms

| Case | Mode | Before | After |
|---|---|---|---|
| `push` x500 | JIT | 13.67 / 6.26 / 4.77 | 13.62 / 5.33 / 4.62 |
| `push` x500 | AOT | 6.93 / 5.44 / 5.43 | 5.96 / 4.74 / 4.61 |
| sync 500 queued creates, status watched | JIT | 10.08 / 7.78 / 6.80 | 10.64 / 6.20 / 5.28 |
| sync 500 queued creates, status watched | AOT | 6.79 / 6.50 / 6.52 | 4.95 / 4.87 / 4.50 |
| status written 10,000 times, watched | JIT | 4.39 / 3.83 / 3.81 | 5.65 / 4.59 / 4.73 |
| status written 10,000 times, watched | AOT | 5.72 / 4.77 / 4.81 | 5.78 / 5.28 / 5.51 |
| `watchAll` during a 500-write burst | JIT | 3.08 / 2.82 / 2.56 | 3.06 / 2.63 / 2.53 |
| `watchAll` during a 500-write burst | AOT | 2.62 / 2.51 / 2.42 | 2.63 / 2.52 / 2.41 |
| sync after 1 write, 5,000-item store | JIT | 34.99 / 34.85 / 31.33 | 35.76 / 34.81 / 34.47 |
| sync after 1 write, 5,000-item store | AOT | 36.41 / 36.56 / 36.45 | 38.63 / 37.31 / 37.74 |
| longest isolate stall in that sync | JIT | 14.22 / 10.68 / 10.59 | 15.06 / 12.37 / 12.80 |
| longest isolate stall in that sync | AOT | 14.38 / 14.42 / 14.28 | 15.13 / 15.32 / 15.41 |
| pull 2,000 remote items | JIT | 43.56 / 44.05 / 41.05 | 47.53 / 46.76 / 45.68 |
| pull 2,000 remote items | AOT | 45.12 / 44.83 / 44.17 | 45.19 / 46.95 / 46.53 |
| `Datum.synchronize`, 3 types x 1,000, 20 pending, 2 ms round-trip | JIT | 94.20 / 92.72 / 88.84 | 92.32 / 91.66 / 90.08 |
| `Datum.synchronize`, 3 types x 1,000, 20 pending, 2 ms round-trip | AOT | 91.15 / 91.92 / 90.84 | 92.10 / 91.53 / 91.61 |

### The two builds run alternately

Three rounds of 10 runs each, before and after taking turns; mean of the
three medians, ms.

| Case | JIT before | JIT after | | AOT before | AOT after | |
|---|---:|---:|---:|---:|---:|---:|
| `push` x500 | 9.55 | 9.06 | -5% | 5.63 | 4.86 | -14% |
| sync 500 queued creates, status watched | 8.66 | 7.25 | -16% | 6.72 | 4.47 | -33% |
| status written 10,000 times, watched | 3.93 | 4.80 | +22% | 5.11 | 5.39 | +5% |
| `watchAll` during a 500-write burst | 2.89 | 2.62 | -9% | 2.53 | 2.52 | -0% |
| sync after 1 write, 5,000-item store | 32.66 | 33.23 | +2% | 36.66 | 36.38 | -1% |
| longest isolate stall in that sync | 11.74 | 12.01 | +2% | 14.58 | 14.99 | +3% |
| pull 2,000 remote items | 43.32 | 44.00 | +2% | 45.01 | 46.54 | +3% |
| `Datum.synchronize`, 3 types x 1,000, 20 pending, 2 ms round-trip | 91.97 | 92.31 | +0% | 91.22 | 91.76 | +1% |

Reading the numbers (alternating runs):

- A sync costs the same: every sync case is within 3%. One cycle writes its
  state about five times.
- Busy queues are faster: `push` x500 -14% and a sync of 500 queued creates
  -33% (AOT). The in-memory store now queues and dequeues in constant time
  and a pull reads the queue once. That came with this work, not from
  signals.
- A status write costs 5% more in AOT and 22% more in JIT (0.03 and 0.09 µs
  per write) in the case that only writes the status 10,000 times.
- The engine removes the `signals_core` observer when it starts
  (`DatumConfig.signalsDevTools`); with it, a debug build logged every write
  and that case took four times as long.
- `tool/bench.sh` copies `pubspec.lock` into the baseline worktree, so both
  sides use the same dependency versions.

## 50,000 rows, 2026-11-27

One user's 50,000 rows in a SQLite file and in Hive file boxes: the bulk
load, the reads, and one full `DatumManager.synchronize` against an in-memory
remote that holds the same rows. These two suites report resident memory
(RSS) as well as time, and are not part of `tool/bench.sh`. Apple M1 Pro,
Dart 3.13.4.

```sh
cd packages/datum_sqlite && dart run benchmark/sqlite_scale_benchmark.dart --runs 3
cd packages/datum_hive && dart run benchmark/hive_scale_benchmark.dart --runs 3
```

### SQLite, 3 runs: mean / median / min / stdev, ms; RSS, MB

| Case | Mode | Time | RSS | Peak RSS |
|---|---|---|---:|---:|
| `createAll` 50,000 | JIT | 377.25 / 376.99 / 371.48 / 5.91 | 410 | 507 |
| `createAll` 50,000 | AOT | 421.50 / 421.89 / 417.81 / 3.51 | 75 | 85 |
| `readAll(userId)` | JIT | 226.27 / 227.15 / 224.30 / 1.71 | 420 | 507 |
| `readAll(userId)` | AOT | 228.72 / 228.84 / 227.76 / 0.91 | 90 | 100 |
| `watchAll(userId)`, first emission | JIT | 224.99 / 225.27 / 223.78 / 1.10 | 419 | 507 |
| `watchAll(userId)`, first emission | AOT | 230.40 / 230.63 / 229.81 / 0.52 | 90 | 102 |
| `watchCount(userId)`, first emission | JIT | 1.48 / 1.45 / 1.43 / 0.07 | 408 | 507 |
| `watchCount(userId)`, first emission | AOT | 1.25 / 1.24 / 1.24 / 0.01 | 78 | 102 |
| `synchronize`, nothing to transfer | JIT | 1194.14 / 1189.58 / 1153.29 / 43.30 | 486 | 517 |
| `synchronize`, nothing to transfer | AOT | 1253.54 / 1252.99 / 1251.27 / 2.59 | 162 | 176 |
| `synchronize`, 1% of rows changed remotely | JIT | 1401.19 / 1403.12 / 1396.58 / 4.01 | 487 | 518 |
| `synchronize`, 1% of rows changed remotely | AOT | 1559.79 / 1579.31 / 1517.38 / 36.77 | 163 | 177 |

### Hive, 3 runs: mean / median / min / stdev, ms; RSS, MB

| Case | Mode | Time | RSS | Peak RSS |
|---|---|---|---:|---:|
| `createAll` 50,000 | JIT | 1229.53 / 1163.35 / 1145.71 / 130.20 | 420 | 504 |
| `createAll` 50,000 | AOT | 1069.77 / 1067.70 / 1064.60 / 6.46 | 99 | 115 |
| `readAll(userId)` | JIT | 201.22 / 202.56 / 198.53 / 2.34 | 435 | 504 |
| `readAll(userId)` | AOT | 185.11 / 183.61 / 183.52 / 2.67 | 102 | 118 |
| `watchAll(userId)`, first emission | JIT | 204.52 / 204.11 / 204.04 / 0.77 | 436 | 504 |
| `watchAll(userId)`, first emission | AOT | 186.00 / 185.60 / 185.29 / 0.98 | 114 | 118 |
| `synchronize`, nothing to transfer | JIT | 1103.65 / 1096.48 / 1096.10 / 12.74 | 495 | 521 |
| `synchronize`, nothing to transfer | AOT | 1177.68 / 1171.65 / 1150.43 / 30.71 | 169 | 198 |
| `synchronize`, 1% of rows changed remotely | JIT | 1123.76 / 1124.01 / 1111.03 / 12.61 | 496 | 529 |
| `synchronize`, 1% of rows changed remotely | AOT | 1202.49 / 1195.93 / 1190.45 / 16.35 | 171 | 199 |

### Reading the numbers

- **RSS** is `ProcessInfo.currentRss` when the timed part of a case ended,
  the largest of the 3 runs. **Peak RSS** is `ProcessInfo.maxRss` at that
  moment: the high-water mark of the process, so it never falls from one
  case to the next.
- **Read the AOT rows for memory.** A JIT process holds the Dart compiler:
  400 to 450 MB are resident before the first case starts, against 15 MB in
  AOT.
- **A full sync of 50,000 unchanged rows takes about 1.2 s and peaks under
  200 MB.** It reads every remote row, reads the local rows 100 at a time
  to compare them, and hashes the store for the sync metadata. Changing 1%
  of the rows remotely adds 0.3 s on SQLite (every batch of 100 holds one
  changed row, so 500 one-row transactions) and almost nothing on Hive.
- **Counting.** SQLite counts in the database (`watchCount`, 1.3 ms against
  230 ms for `readAll`). Hive has no count query: a count is a `readAll`.
- **Bulk load.** Hive has no bulk write, so `createAll` is 50,000 `put`
  calls (1.1 s). SQLite writes them in one transaction (0.4 s).
- **Guard.** `datum_sqlite/test/sqlite_scale_memory_test.dart` and
  `datum_hive/test/hive_scale_memory_test.dart` load the 50,000 rows and run
  the sync with nothing to transfer under `dart test`. That raises the peak
  RSS by about 140 MB (SQLite) and 160 MB (Hive); the tests fail at 280 MB
  and 320 MB.

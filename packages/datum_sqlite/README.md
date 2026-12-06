# datum_sqlite

A SQLite-backed persistence layer for the [Datum](https://pub.dev/packages/datum) offline-first sync ecosystem, built on `package:sqlite3`.

Entities live in a real table with one column per field, which unlocks the SQL-native half of Datum's feature set:

- **Query pushdown** — `DatumQuery` compiles to SQL (`WHERE`/`ORDER BY`/`LIMIT` run inside SQLite), instead of loading everything and filtering in memory.
- **Real transactions** — `transaction()` maps to `BEGIN`/`COMMIT`/`ROLLBACK`; SQLite rolls DDL and DML back together.
- **Native schema migrations** — mixes in `RawQueryCapable`, so `SqlMigrationExecutor` runs your `SchemaMigration` chains as real `ALTER TABLE`/`UPDATE` statements.
- **Reactive watch streams** — `watchAll`/`watchById`/`watchQuery`/`watchCount`/`watchFirst`, change-notified.
- **Certified** — passes the official [`datum_test`](https://pub.dev/packages/datum_test) conformance suite.

## Usage

```dart
import 'package:datum_sqlite/datum_sqlite.dart';
import 'package:sqlite3/sqlite3.dart';

final db = sqlite3.open('app.db') // one db can back many adapters
  // Commits stop waiting for the disk; a power cut may undo the last ones.
  ..execute('PRAGMA journal_mode=WAL')
  ..execute('PRAGMA synchronous=NORMAL');

final adapter = SqliteLocalAdapter<Task>(
  database: db,
  table: 'tasks',
  fromMap: Task.fromMap,
  // Payload columns: toDatumMap key -> SQLite type. The sync core columns
  // (id, userId, modifiedAt, createdAt, version, isDeleted) are automatic.
  columns: {'title': 'TEXT', 'priority': 'INTEGER', 'done': 'BOOLEAN'},
);
await adapter.initialize();
```

Columns declared `BOOLEAN` are stored as `0/1` and decoded back to `bool`.

## Off the UI isolate

`package:sqlite3` is synchronous: on the isolate that calls it, a commit that waits for the disk is a dropped frame. `IsolatedSqlite` runs the database on a worker isolate; `IsolatedSqliteLocalAdapter` takes the arguments of `SqliteLocalAdapter` and passes the same conformance kit.

```dart
final db = await IsolatedSqlite.open('app.db'); // WAL, synchronous=NORMAL; one worker backs every table
final adapter = IsolatedSqliteLocalAdapter<Task>(
  database: db,
  table: 'tasks',
  fromMap: Task.fromMap, // sent to the worker: a static or top-level function
  columns: {'title': 'TEXT', 'priority': 'INTEGER', 'done': 'BOOLEAN'},
);
await adapter.initialize();
```

Longest time the calling isolate was held with a million rows (AOT, Apple M1 Pro, median of 3 runs; the remote generates its rows, as a server would, so only the engine's own data is in memory):

| A million rows | `SqliteLocalAdapter`, WAL | on a worker |
|---|---:|---:|
| `saveMany` | 42 ms (101 s) | 14 ms (139 s) |
| Sync uploads every row | 42 ms (66 s) | 13 ms (67 s) |
| First sync pulls every row, remote read in pages | 28 ms (35 s) | 13 ms (36 s) |
| First sync pulls every row, remote read at once | 73 ms (35 s) | 76 ms (37 s) |

- Writes and uploads stay under a frame on the worker. Each row crosses to the worker and back, so `saveMany` takes about 40% longer.
- A first pull depends on the remote adapter: with `PagedReadCapable` the engine holds a page at a time (65 MB at a million rows), without it the whole list (550 MB), and then the pauses are the garbage collector with either adapter.
- The Dart garbage collector stops both isolates: an app that itself keeps hundreds of megabytes of rows in memory pays that with or without a worker.

## Schema migrations

The same declarative `SchemaMigration` list that drives schemaless stores runs here as real DDL:

```dart
await SqlMigrationExecutor<Task>(
  localAdapter: adapter,
  table: 'tasks',
  migrations: [
    SchemaMigration(fromVersion: 0, toVersion: 1, operations: [
      ColumnOperation.add('status', defaultValue: 'active'),
      ColumnOperation.rename('title', to: 'name'),
    ]),
  ],
  targetVersion: 1,
  logger: logger,
).execute();
```

Every statement is generated and validated before anything touches the database, and a failure mid-chain rolls back DDL and data atomically.

## Flutter

Add [`sqlite3_flutter_libs`](https://pub.dev/packages/sqlite3_flutter_libs) to bundle the SQLite binary on Android/iOS/macOS/Windows/Linux.

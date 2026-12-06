// Pure-Dart SQLite adapter benchmarks at 50,000 rows (`--rows 1000000` for a million) (file database): time
// and resident memory. `--isolated` runs the database on a worker isolate.
//   dart run benchmark/sqlite_scale_benchmark.dart --runs 3
//   dart run benchmark/sqlite_scale_benchmark.dart --rows 1000000 --runs 1 [--only 'first sync'] [--isolated]
import 'dart:io';

import 'package:datum/datum.dart';
import 'package:datum_sqlite/datum_sqlite.dart';
import 'package:datum_test/datum_test.dart';

import 'sqlite_benchmark.dart' show withAdapter;

Future<Duration> _withIsolatedAdapter(Future<Duration> Function(LocalAdapter<ConformanceEntity> a) body) async {
  final dir = Directory.systemTemp.createTempSync('datum_sqlite_bench');
  final db = await IsolatedSqlite.open('${dir.path}/bench.db');
  final a = IsolatedSqliteLocalAdapter<ConformanceEntity>(database: db, table: 'items', fromMap: ConformanceEntity.fromMap, columns: const {'name': 'TEXT', 'value': 'INTEGER'});
  await a.initialize();
  try {
    return await body(a);
  } finally {
    await db.close();
    dir.deleteSync(recursive: true);
  }
}

Future<void> main(List<String> args) async {
  final isolated = args.contains('--isolated');
  await runScaleBenchSuite(isolated ? 'datum_sqlite, worker isolate' : 'datum_sqlite', args, isolated ? _withIsolatedAdapter : withAdapter, watchCount: true);
  exit(0);
}

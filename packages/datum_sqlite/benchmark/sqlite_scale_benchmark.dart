// Pure-Dart SQLite adapter benchmarks at 50,000 rows (file database): time
// and resident memory.
//   dart run benchmark/sqlite_scale_benchmark.dart --runs 3
import 'dart:io';

import 'package:datum_test/datum_test.dart';

import 'sqlite_benchmark.dart' show withAdapter;

Future<void> main(List<String> args) async {
  await runScaleBenchSuite('datum_sqlite, 50,000 rows', args, withAdapter, watchCount: true);
  exit(0);
}

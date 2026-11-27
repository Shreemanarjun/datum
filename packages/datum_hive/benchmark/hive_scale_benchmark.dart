// Pure-Dart Hive adapter benchmarks at 50,000 rows (file boxes): time and
// resident memory.
//   dart run benchmark/hive_scale_benchmark.dart --runs 3
import 'dart:io';

import 'package:datum_test/datum_test.dart';

import 'hive_benchmark.dart' show withAdapter;

Future<void> main(List<String> args) async {
  await runScaleBenchSuite('datum_hive, 50,000 rows', args, withAdapter);
  exit(0);
}

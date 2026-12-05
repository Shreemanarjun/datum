// Pure-Dart Hive adapter benchmarks at 50,000 rows (`--rows 1000000` for a million) (file boxes): time and
// resident memory.
//   dart run benchmark/hive_scale_benchmark.dart --runs 3
//   dart run benchmark/hive_scale_benchmark.dart --rows 1000000 --runs 1 [--only 'first sync']
import 'dart:io';

import 'package:datum_test/datum_test.dart';

import 'hive_benchmark.dart' show withAdapter;

Future<void> main(List<String> args) async {
  await runScaleBenchSuite('datum_hive', args, withAdapter);
  exit(0);
}

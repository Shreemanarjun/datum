import 'dart:io';

import 'package:datum_hive/datum_hive.dart';
import 'package:datum_test/datum_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:test/test.dart';

/// Memory guard at 50,000 rows on FILE boxes, in a file of its own so that
/// the growth it measures is its own: about 160 MB on an M1 Pro.
void main() {
  late Directory dir;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('datum_hive_scale');
    Hive.init(dir.path);
  });

  tearDownAll(() async {
    await Hive.deleteFromDisk();
    await dir.delete(recursive: true);
  });

  runScaleMemoryGuardTest(
    name: 'HiveLocalAdapter (file)',
    createLocal: () async {
      final adapter = HiveLocalAdapter<ConformanceEntity>(
        entityBoxName: 'scale',
        fromMap: ConformanceEntity.fromMap,
      );
      await adapter.initialize();
      return adapter;
    },
    maxRssGrowthMb: 320,
  );
}

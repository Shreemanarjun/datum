import 'dart:io';

import 'package:datum_sqlite/datum_sqlite.dart';
import 'package:datum_test/datum_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

/// Memory guard at 50,000 rows on a FILE database, in a file of its own so
/// that the growth it measures is its own: about 140 MB on an M1 Pro.
void main() {
  final tempDir = Directory.systemTemp.createTempSync('datum_sqlite_scale_');
  final db = sqlite3.open('${tempDir.path}/scale.db');

  tearDownAll(() {
    db.dispose();
    tempDir.deleteSync(recursive: true);
  });

  runScaleMemoryGuardTest(
    name: 'SqliteLocalAdapter (file)',
    createLocal: () async {
      final adapter = SqliteLocalAdapter<ConformanceEntity>(
        database: db,
        table: 'conformance',
        fromMap: ConformanceEntity.fromMap,
        columns: const {'name': 'TEXT', 'value': 'INTEGER'},
      );
      await adapter.initialize();
      return adapter;
    },
    maxRssGrowthMb: 280,
  );
}

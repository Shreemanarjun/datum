import 'package:datum_sqlite/datum_sqlite.dart';
import 'package:datum_test/src/conformance_entity.dart';
import 'package:datum_test/src/migration_conformance.dart';
import 'package:sqlite3/sqlite3.dart';

/// SqliteLocalAdapter certified by the datum_test migration conformance
/// suite on the SQL path: the chain runs as real ALTER TABLE/UPDATE
/// statements through SqlMigrationExecutor, with rollback provided by the
/// database transaction. Each test gets its own in-memory database, so no
/// reopenLocal (nothing persists across a relaunch anyway).
void main() {
  late Database db;

  Future<SqliteLocalAdapter<ConformanceEntity>> open(
    ConformanceEntity Function(Map<String, dynamic> map) fromMap,
    Map<String, String> columns,
  ) async {
    final adapter = SqliteLocalAdapter<ConformanceEntity>(
      database: db,
      table: 'conformance_migration',
      fromMap: fromMap,
      columns: columns,
    );
    await adapter.initialize();
    return adapter;
  }

  runMigrationConformanceTests(
    name: 'SqliteLocalAdapter',
    createLocal: () {
      db = sqlite3.openInMemory();
      return open(ConformanceEntity.fromMap, const {'name': 'TEXT', 'value': 'INTEGER'});
    },
    // The updated app declares the columns the suite's update leaves behind.
    upgradeLocal: (fromMap) => open(fromMap, const {'title': 'TEXT', 'value': 'INTEGER', 'priority': 'INTEGER'}),
    destroyLocal: (_) async => db.dispose(),
    sqlPath: true,
    table: 'conformance_migration',
  );
}

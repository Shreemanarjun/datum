import 'dart:io';

import 'package:datum/datum.dart';
import 'package:datum_sqlite/datum_sqlite.dart';
import 'package:datum_test/datum_test.dart';
import 'package:test/test.dart';

/// IsolatedSqliteLocalAdapter through the kit that certifies SqliteLocalAdapter.
void main() {
  final tempDir = Directory.systemTemp.createTempSync('datum_sqlite_isolated_');
  final workers = <Object, (IsolatedSqlite, String)>{};
  var counter = 0;

  tearDownAll(() async {
    for (final (db, _) in workers.values) {
      await db.close();
    }
    tempDir.deleteSync(recursive: true);
  });

  Future<IsolatedSqliteLocalAdapter<ConformanceEntity>> openAt(String path, [String table = 'conformance']) async {
    final db = await IsolatedSqlite.open(path);
    final adapter = IsolatedSqliteLocalAdapter<ConformanceEntity>(database: db, table: table, fromMap: ConformanceEntity.fromMap, columns: const {'name': 'TEXT', 'value': 'INTEGER'});
    workers[adapter] = (db, path);
    await adapter.initialize();
    return adapter;
  }

  Future<String> close(Object adapter) async {
    final (db, path) = workers.remove(adapter)!;
    await db.close();
    return path;
  }

  Future<void> destroy(Object adapter) async {
    if (workers.containsKey(adapter)) await close(adapter);
  }

  runLocalAdapterConformanceTests(
    name: 'IsolatedSqliteLocalAdapter',
    create: () => openAt(':memory:', 'conformance_${counter++}'),
    destroy: destroy,
    preservesUnknownColumns: false,
  );

  runWatchConformanceTests(name: 'IsolatedSqliteLocalAdapter', create: () => openAt(':memory:', 'watch_${counter++}'), destroy: destroy);

  runSyncConformanceMatrix(
    name: 'IsolatedSqliteLocalAdapter (file)',
    createLocal: () => openAt('${tempDir.path}/device_${counter++}.db'),
    reopenLocal: (crashed) async => openAt(await close(crashed)),
    destroyLocal: destroy,
  );

  // One worker at a time for the suites below; the next test replaces it.
  IsolatedSqlite? current;
  Future<IsolatedSqliteLocalAdapter<ConformanceEntity>> onCurrent(Map<String, String> columns, {ConformanceEntity Function(Map<String, dynamic>) fromMap = ConformanceEntity.fromMap, String? path}) async {
    final adapter = IsolatedSqliteLocalAdapter<ConformanceEntity>(database: current ??= await IsolatedSqlite.open(path ?? ':memory:'), table: 'entities', fromMap: fromMap, columns: columns);
    await adapter.initialize();
    return adapter;
  }

  Future<void> closeCurrent() async {
    await current?.close();
    current = null;
  }

  tearDownAll(closeCurrent);
  const columns = {'name': 'TEXT', 'value': 'INTEGER'};

  runAutoMigrationConformanceTests(
    name: 'IsolatedSqliteLocalAdapter',
    createLocal: () async {
      await closeCurrent();
      return onCurrent(const {'name': 'TEXT', 'legacy': 'INTEGER'});
    },
    reopenLocal: () => onCurrent(const {}),
  );

  runTypedQueryConformanceTests(
    name: 'IsolatedSqliteLocalAdapter',
    createLocal: () async {
      await closeCurrent();
      return onCurrent(columns);
    },
  );

  runMigrationConformanceTests(
    name: 'IsolatedSqliteLocalAdapter',
    createLocal: () async {
      await closeCurrent();
      return onCurrent(columns);
    },
    upgradeLocal: (fromMap) => onCurrent(const {'title': 'TEXT', 'value': 'INTEGER', 'priority': 'INTEGER'}, fromMap: fromMap),
    destroyLocal: (_) => closeCurrent(),
    sqlPath: true,
    table: 'entities',
  );

  final crashPath = '${tempDir.path}/crash_recovery.db';
  runCrashRecoveryConformanceTests(
    name: 'IsolatedSqliteLocalAdapter (file database)',
    openLocal: () async {
      await closeCurrent();
      return onCurrent(columns, path: crashPath);
    },
    wipeStorage: () async {
      await closeCurrent();
      for (final suffix in ['', '-journal', '-wal', '-shm']) {
        final file = File('$crashPath$suffix');
        if (file.existsSync()) file.deleteSync();
      }
    },
  );

  test('one worker backs several tables; a transaction covers them all and rolls back on an error thrown here', () async {
    final db = await IsolatedSqlite.open('${tempDir.path}/shared.db');
    addTearDown(db.close);
    IsolatedSqliteLocalAdapter<ConformanceEntity> table(String name) =>
        IsolatedSqliteLocalAdapter<ConformanceEntity>(database: db, table: name, fromMap: ConformanceEntity.fromMap, columns: const {'name': 'TEXT', 'value': 'INTEGER'});
    final a = table('a'), b = table('b');
    await a.initialize();
    await b.initialize();

    await a.transaction(() async {
      await a.create(ConformanceEntity.make('1', userId: 'u1', name: 'kept'));
      await b.create(ConformanceEntity.make('1', userId: 'u1', name: 'kept'));
    });
    await expectLater(
      a.transaction(() async {
        await a.create(ConformanceEntity.make('2', userId: 'u1'));
        await b.create(ConformanceEntity.make('2', userId: 'u1'));
        throw const FormatException('thrown on the caller');
      }),
      throwsFormatException,
    );
    expect((await a.readAll(userId: 'u1')).map((e) => e.id), ['1']);
    expect((await b.readAll(userId: 'u1')).map((e) => e.id), ['1']);
    expect((await a.read('1', userId: 'u1'))?.name, 'kept');

    // An error raised on the worker arrives as itself.
    await expectLater(a.rawQuery(const DatumRawQuery(sql: 'SELECT * FROM no_such_table')), throwsA(isA<Exception>().having((e) => '$e', 'text', contains('no_such_table'))));

    // After the worker is gone a call fails instead of waiting forever.
    await db.close();
    await expectLater(a.readAll(userId: 'u1'), throwsA(anything));
  });
}

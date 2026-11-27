@TestOn('vm')
library;

import 'dart:io';
import 'dart:isolate';

import 'package:datum/datum.dart';
import 'package:datum_sqlite/datum_sqlite.dart';
import 'package:datum_test/datum_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';

const _columns = {'name': 'TEXT', 'value': 'INTEGER'};

// Top-level state is not copied by `Isolate.run`: each isolate opens its own.
final _connections = <String, Database>{};

/// Fills the base class's handle; never called.
class _NoDatabase implements Database {
  const _NoDatabase();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// A [SqliteLocalAdapter] that can be sent to an isolate: it opens its own
/// connection wherever it runs, and has no change stream to be listened to.
class _PerIsolateSqliteAdapter extends SqliteLocalAdapter<ConformanceEntity> {
  _PerIsolateSqliteAdapter(this.path) : super(database: const _NoDatabase(), table: 'conformance', fromMap: ConformanceEntity.fromMap, columns: _columns);

  final String path;

  // Two connections write the file: each waits for the other's lock.
  @override
  Database get database => _connections[path] ??= sqlite3.open(path)..execute('PRAGMA busy_timeout = 5000');

  @override
  Stream<DatumChangeDetail<ConformanceEntity>>? changeStream() => null;
}

Future<void> _sendToIsolate(Object object) => Isolate.run(() => object.hashCode);

void main() {
  late Directory dir;
  late LocalSyncServer server;

  setUp(() async {
    dir = Directory.systemTemp.createTempSync('datum_sqlite_isolate_');
    server = LocalSyncServer();
    await server.start();
  });

  tearDown(() async {
    await server.stop();
    for (final connection in _connections.values) {
      connection.dispose();
    }
    _connections.clear();
    dir.deleteSync(recursive: true);
  });

  Future<DatumManager<ConformanceEntity>> device(String file, {required bool useIsolateSync}) async {
    final manager = await isolateSyncManager(_PerIsolateSqliteAdapter('${dir.path}/$file'), server, useIsolateSync: useIsolateSync);
    addTearDown(manager.dispose);
    return manager;
  }

  test('a SqliteLocalAdapter with an open database cannot be sent to the sync isolate: the sync throws, nothing is uploaded or lost', () async {
    final database = sqlite3.open('${dir.path}/stock.db');
    addTearDown(database.dispose);
    final local = SqliteLocalAdapter<ConformanceEntity>(database: database, table: 'conformance', fromMap: ConformanceEntity.fromMap, columns: _columns);
    final manager = await isolateSyncManager(local, server);
    addTearDown(manager.dispose);

    // The first thing the copy trips over is the stream the manager listens to.
    await expectIsolateSyncRefused(manager, server, culprit: 'SqliteLocalAdapter<ConformanceEntity>');
    // The handle alone cannot be sent either: it owns native memory.
    await expectLater(_sendToIsolate(database), throwsA(isA<ArgumentError>().having((e) => '${e.message}', 'message', contains('NativeFinalizer'))));
  });

  test('an adapter that opens its own connection per isolate syncs a database file on a background isolate while the main isolate keeps writing', () async {
    const newRows = 40;
    const pulledRows = 2000;
    const lateRows = 10;
    final lateIds = [for (var i = 0; i < lateRows; i++) 'late-$i'];

    final inline = await device('inline.db', useIsolateSync: false);
    final inlineRun = await syncWithWritesDuring(inline, server, newRows: newRows, pulledRows: pulledRows, lateRows: lateRows);
    expect(inlineRun.statuses, contains(DatumSyncStatus.syncing));
    server
      ..storage.clear()
      ..metadata.clear()
      ..requestLog.clear();

    final manager = await device('isolate.db', useIsolateSync: true);
    final run = await syncWithWritesDuring(manager, server, newRows: newRows, pulledRows: pulledRows, lateRows: lateRows);

    // Every operation is either uploaded or still queued, never both.
    final stillQueued = {for (final op in await manager.getPendingOperations(isolateSyncUser)) op.entityId};
    expect(run.result.failedCount, 0);
    expect(run.result.syncedCount + stillQueued.length, run.queuedBefore + lateRows);
    expect(stillQueued.difference(lateIds.toSet()), isEmpty, reason: 'only rows written during the cycle may still be queued');
    expect(stillQueued, containsAll(lateIds.skip(lateRows ~/ 2)), reason: 'rows written after the push read the queue wait for the next cycle');
    for (final id in lateIds) {
      expect(server.storage[isolateSyncUser]!.containsKey(id), !stillQueued.contains(id), reason: '$id is uploaded or queued, not both');
    }
    // The isolate's pull is in the file, so the main connection reads it.
    final local = {for (final row in await manager.readAll(userId: isolateSyncUser)) row.id};
    expect(local, containsAll([for (var i = 0; i < pulledRows; i++) 'pull-$i', ...lateIds, 'new-0', 'edit-0']));
    expect(local, isNot(contains('gone-0')));

    // Today the cycle's status stays in the isolate: `statusSignal` never
    // says `syncing` here.
    expect(run.statuses, everyElement(DatumSyncStatus.idle));

    // The next cycle uploads what was written during this one, once.
    final next = await manager.synchronize(isolateSyncUser);
    expect(next.failedCount, 0);
    expect(await manager.getPendingCount(isolateSyncUser), 0);
    expect(server.storage[isolateSyncUser]!.keys, containsAll(lateIds));
    expect(server.requestLog.where((request) => request == 'POST /entities'), hasLength(newRows + lateRows), reason: 'each new row is uploaded once');
    expect(server.replayedWrites, 0);
    expect({for (final row in await manager.readAll(userId: isolateSyncUser)) row.id}, server.storage[isolateSyncUser]!.keys.toSet());

    // Measured, not a benchmark: the test server answers on this isolate too.
    print('sqlite longest main-isolate stall: inline ${inlineRun.longestStall.inMicroseconds / 1000} ms, isolate ${run.longestStall.inMicroseconds / 1000} ms');
    expect(run.longestStall, lessThan(inlineRun.longestStall + const Duration(milliseconds: 250)));
  });
}

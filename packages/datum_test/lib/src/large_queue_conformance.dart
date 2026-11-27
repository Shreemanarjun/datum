import 'package:datum/datum.dart';
import 'package:test/test.dart';

import 'conformance_entity.dart';
import 'in_memory_remote_adapter.dart';
import 'sync_stack_conformance.dart' show TestConnectivityChecker;

const _u1 = 'u1';
const _rowCount = 5000;
const _batch = 100;

/// An [InMemoryRemoteAdapter] that records, per write method, the number of
/// rows each call carried. A bulk call counts once, not once per row.
class _CountingRemote extends InMemoryRemoteAdapter<ConformanceEntity> {
  _CountingRemote() : super(backend: InMemoryRemoteBackend(), fromMap: ConformanceEntity.fromMap);

  final calls = <String, List<int>>{};

  void _count(String method, int rows) => (calls[method] ??= []).add(rows);

  @override
  Future<void> create(ConformanceEntity entity) {
    _count('create', 1);
    return super.create(entity);
  }

  @override
  Future<void> update(ConformanceEntity entity) {
    _count('update', 1);
    return super.update(entity);
  }

  @override
  Future<ConformanceEntity> patch({required String id, required Map<String, dynamic> delta, String? userId}) {
    _count('patch', 1);
    return super.patch(id: id, delta: delta, userId: userId);
  }

  @override
  Future<bool> delete(String id, {String? userId}) {
    _count('delete', 1);
    return super.delete(id, userId: userId);
  }

  @override
  Future<void> createAll(List<ConformanceEntity> entities) async {
    _count('createAll', entities.length);
    for (final entity in entities) {
      await super.create(entity);
    }
  }

  @override
  Future<void> updateAll(List<ConformanceEntity> entities) async {
    _count('updateAll', entities.length);
    for (final entity in entities) {
      await super.update(entity);
    }
  }

  @override
  Future<void> deleteAll(List<String> ids, {String? userId}) async {
    _count('deleteAll', ids.length);
    for (final id in ids) {
      await super.delete(id, userId: userId);
    }
  }
}

/// What one row looks like to a user: name, version, deleted flag.
typedef _Row = (String name, int version, bool isDeleted);

Map<String, _Row> _byId(List<ConformanceEntity> rows) => {for (final e in rows) e.id: (e.name, e.version, e.isDeleted)};

/// Queues 20,000 operations on [m] over the 5,000 rows `r0`..`r4999`: 6,000
/// creates, 12,000 edits, 1,000 hard deletes and 1,000 soft deletes. Returns
/// the rows both sides must hold once everything is uploaded.
Future<Map<String, _Row>> _queueOfflineWork(DatumManager<ConformanceEntity> m) async {
  final rows = <ConformanceEntity>[];
  for (var i = 0; i < _rowCount; i++) {
    rows.add(await m.push(item: ConformanceEntity.make('r$i', userId: _u1, name: 'r$i-v1', value: i)));
  }
  for (var edit = 1; edit <= 3; edit++) {
    for (var i = 0; i < _rowCount; i++) {
      if (i % 5 != 0) rows[i] = await m.push(item: rows[i].copyWith(name: 'r$i-e$edit'));
    }
  }
  for (var i = 0; i < _rowCount; i += 5) {
    await m.delete(id: 'r$i', userId: _u1, behavior: DeleteBehavior.hardDelete);
  }
  for (var i = 1; i < _rowCount; i += 5) {
    await m.delete(id: 'r$i', userId: _u1, behavior: DeleteBehavior.softDelete);
  }
  for (var i = 0; i < _rowCount; i += 5) {
    await m.push(item: ConformanceEntity.make('r$i-again', userId: _u1, name: 'again', value: i));
  }
  return {
    for (var i = 0; i < _rowCount; i++)
      if (i % 5 == 0) 'r$i-again': ('again', 1, false) else 'r$i': ('r$i-e3', i % 5 == 1 ? 5 : 4, i % 5 == 1),
  };
}

/// Runs the Datum **large-queue conformance suite** for one local adapter:
/// an offline session queues 20,000 creates, edits and deletes over 5,000
/// rows, then one sync uploads all of it to an in-memory remote.
///
/// [createLocal] must return a fresh, initialized, empty adapter.
/// [syncBudget] is the longest that one sync may take.
// Scenarios: sync.scale (packages/datum/doc/SYNC_SCENARIOS.md)
void runLargeQueueConformanceTests({
  required String name,
  required Future<LocalAdapter<ConformanceEntity>> Function() createLocal,
  required Duration syncBudget,
  Future<void> Function(LocalAdapter<ConformanceEntity> adapter)? destroyLocal,
}) {
  group('$name large-queue conformance', () {
    test(
      '20,000 operations queued offline upload in one sync, each once and in '
      'order: nothing left pending, remote equal to local, creates and '
      'deletes 100 to a call',
      () async {
        final local = await createLocal();
        final remote = _CountingRemote();
        final net = TestConnectivityChecker()..setOnline(false);
        final manager = DatumManager<ConformanceEntity>(
          localAdapter: local,
          remoteAdapter: remote,
          connectivity: net,
          datumConfig: const DatumConfig<ConformanceEntity>(enableLogging: false),
        );
        await manager.initialize();
        addTearDown(() async {
          await manager.dispose();
          await destroyLocal?.call(local);
          await net.dispose();
        });

        final expected = await _queueOfflineWork(manager);
        expect(await manager.getPendingCount(_u1), 20000, reason: 'the queue keeps every operation');
        expect(remote.calls, isEmpty, reason: 'offline');

        net.setOnline(true);
        final watch = Stopwatch()..start();
        final result = await manager.synchronize(_u1);
        watch.stop();
        print('sync of 20,000 queued operations took ${watch.elapsedMilliseconds} ms');

        expect(result.failedCount, 0);
        expect(result.syncedCount, 20000);
        expect(await manager.getPendingCount(_u1), 0);

        final remoteRows = _byId(await remote.readAll(userId: _u1));
        expect(remoteRows, expected, reason: 'the last edit of every row wins on the remote');
        expect(_byId(await local.readAll(userId: _u1)), remoteRows, reason: 'local and remote hold the same rows');

        expect(remote.calls, {
          'createAll': List.filled(60, _batch),
          'patch': List.filled(12000, 1),
          'deleteAll': List.filled(10, _batch),
          'updateAll': List.filled(10, _batch),
        }, reason: 'every operation is sent once; only creates, deletes and tombstones share a call');

        expect(watch.elapsed, lessThan(syncBudget));
      },
      timeout: const Timeout(Duration(minutes: 5)),
    );
  });
}

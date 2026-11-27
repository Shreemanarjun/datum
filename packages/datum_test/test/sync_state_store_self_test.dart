import 'dart:convert';

import 'package:datum/datum.dart';
import 'package:datum_test/datum_test.dart';
import 'package:test/test.dart';

typedef _Decoder = ConformanceEntity Function(Map<String, dynamic> map);

/// Rows come from [InMemoryLocalAdapter]; the queue, sync metadata, last sync
/// result, schema version and migration history are only in [disk], as JSON.
class _KeyValueAdapter extends InMemoryLocalAdapter<ConformanceEntity> with SyncStateInKeyValueStore<ConformanceEntity> {
  _KeyValueAdapter(this.disk, _Decoder fromMap) : super(fromMap: fromMap);

  final Map<String, String> disk;

  @override
  Future<Map<String, dynamic>?> readSyncState(String key) async => switch (disk[key]) { final json? => jsonDecode(json) as Map<String, dynamic>, null => null };

  @override
  Future<void> writeSyncState(String key, Map<String, dynamic>? value) async => value == null ? disk.remove(key) : disk[key] = jsonEncode(value);

  @override
  Future<List<String>> syncStateKeys(String prefix) async => [
    for (final key in disk.keys)
      if (key.startsWith(prefix)) key,
  ];

  @override
  Future<void> clearUserData(String userId) async {
    await super.clearUserData(userId);
    await clearUserSyncState(userId);
  }

  @override
  Future<void> clear() async {
    await super.clear();
    await clearSyncState();
  }
}

/// A fresh adapter, or the relaunch after [closed]: a new adapter over the
/// same `disk`. The rows are in memory, so it takes them from [closed].
Future<_KeyValueAdapter> _open([_KeyValueAdapter? closed, _Decoder fromMap = ConformanceEntity.fromMap]) async {
  final adapter = _KeyValueAdapter(closed?.disk ?? {}, fromMap);
  await adapter.initialize();
  if (closed != null) await adapter.createAll(await closed.readAll());
  return adapter;
}

/// [SyncStateInKeyValueStore] certified by the suites the Hive and SQLite
/// adapters run: every bookkeeping member of the adapter is the mixin's.
void main() {
  const name = 'SyncStateInKeyValueStore';

  test('the queue, sync metadata, last sync result, schema version and migration history are in the key-value store and nowhere else', () async {
    final adapter = await _open();
    final disk = adapter.disk;
    DatumSyncOperation<ConformanceEntity> op(String id, String userId, {int retryCount = 0}) => DatumSyncOperation(
      id: id,
      userId: userId,
      entityId: 'row-$id',
      type: DatumOperationType.create,
      timestamp: DateTime.fromMillisecondsSinceEpoch(1000),
      data: ConformanceEntity.make('row-$id', userId: userId),
      retryCount: retryCount,
    );
    MigrationRecord step(int to, {String? error}) =>
        MigrationRecord(name: 'step $to', fromVersion: to - 1, toVersion: to, appliedAt: DateTime.utc(2026, 11, to), duration: const Duration(milliseconds: 3), rowCount: 2, error: error);
    final ops = [op('op1', 'u1'), op('op2', 'u2'), op('op3', 'u1')];

    expect(await adapter.getPendingOperations('u1'), isEmpty);
    expect(await adapter.getRawPendingOperations(), isEmpty);
    expect(await adapter.getSyncMetadata('u1'), isNull);
    expect(await adapter.getLastSyncResult('u1'), isNull);
    expect(await adapter.getStoredSchemaVersion(), 0);
    expect(await adapter.getMigrationHistory(), isEmpty);
    expect(disk, isEmpty);

    for (final operation in ops) {
      await adapter.addPendingOperation(operation.userId, operation);
    }
    for (final user in ['u1', 'u2']) {
      await adapter.updateSyncMetadata(DatumSyncMetadata(userId: user, dataHash: 'hash-$user'), user);
      await adapter.saveLastSyncResult(user, DatumSyncResult.cancelled(user, 2));
    }
    await adapter.setStoredSchemaVersion(3);
    await adapter.recordMigration(step(1));
    await adapter.recordMigration(step(2, error: 'failed'));
    const kept = {'schema_version', 'migrations/0', 'migrations/1'};
    expect(disk.keys.toSet(), {'queue/op1', 'queue/op2', 'queue/op3', 'metadata/u1', 'metadata/u2', 'last_result/u1', 'last_result/u2', ...kept});

    // A second adapter shares only the store with the first.
    final other = await _open(adapter);
    expect([for (final o in await other.getPendingOperations('u1')) (o.id, o.userId, o.data?.id)], [('op1', 'u1', 'row-op1'), ('op3', 'u1', 'row-op3')]);
    expect((await other.getPendingOperations('u2')).map((o) => o.id), ['op2']);
    expect(await other.getPendingOperations('nobody'), isEmpty);
    expect(await other.getRawPendingOperations(), [for (final operation in ops) operation.toMap()]);
    expect([for (final user in ['u1', 'u2', 'nobody']) (await other.getSyncMetadata(user))?.dataHash], ['hash-u1', 'hash-u2', null]);
    final last = await other.getLastSyncResult('u2');
    expect((last?.userId, last?.syncedCount, last?.wasCancelled), ('u2', 2, true));
    expect(await other.getLastSyncResult('nobody'), isNull);
    expect(await other.getStoredSchemaVersion(), 3);
    expect(await other.getMigrationHistory(), [step(1), step(2, error: 'failed')]);

    // A known operation id is replaced where it stands; removal is by id.
    await other.addPendingOperation('u1', op('op1', 'u1', retryCount: 4));
    expect([for (final o in await adapter.getPendingOperations('u1')) (o.id, o.retryCount)], [('op1', 4), ('op3', 0)]);
    await other.removePendingOperation('op3');
    await other.removePendingOperation('unknown');
    expect((await adapter.getRawPendingOperations()).map((o) => o['id']), ['op1', 'op2']);

    // An overwrite queues in list order, each operation under its own user.
    await other.overwriteRawPendingOperations([for (final operation in ops.reversed) operation.toMap()]);
    expect((await adapter.getRawPendingOperations()).map((o) => o['id']), ['op3', 'op2', 'op1']);
    expect([for (final o in await adapter.getPendingOperations('u1')) (o.id, o.retryCount)], [('op3', 0), ('op1', 0)]);

    await adapter.create(ConformanceEntity.make('row', userId: 'u1'));
    await adapter.clearUserData('u1');
    expect(await adapter.readAll(userId: 'u1'), isEmpty);
    expect(disk.keys.toSet(), {'queue/op2', 'metadata/u2', 'last_result/u2', ...kept});

    await adapter.clear();
    expect(disk.keys.toSet(), kept, reason: 'the schema version and the history describe the store, not a user');
    expect(await adapter.getStoredSchemaVersion(), 3);
    expect(await adapter.getMigrationHistory(), hasLength(2));
  });

  runLocalAdapterConformanceTests(
    name: name,
    create: _open,
    // The rows are typed entities, as in InMemoryLocalAdapter.
    preservesUnknownColumns: false,
  );

  // Its getPendingOperations reads and decodes 2,000 values in one stretch: 14 to 21 ms here.
  runSyncConformanceMatrix(name: name, createLocal: _open, reopenLocal: (crashed) => _open(crashed as _KeyValueAdapter), uploadStall: const Duration(milliseconds: 32));

  // The sync of the 20,000 queued operations takes about 0.8 s on an M1 Pro.
  runLargeQueueConformanceTests(name: name, createLocal: _open, syncBudget: const Duration(seconds: 20));

  _KeyValueAdapter? device;
  runCrashRecoveryConformanceTests(name: name, openLocal: () async => device = await _open(device), wipeStorage: () async => device = null);

  late _KeyValueAdapter store;
  runMigrationConformanceTests(
    name: name,
    createLocal: () async => store = await _open(),
    reopenLocal: () async => store = await _open(store),
    upgradeLocal: (fromMap) async => store = await _open(store, fromMap),
  );
}

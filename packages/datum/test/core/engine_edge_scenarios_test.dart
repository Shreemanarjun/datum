import 'dart:async';

import 'package:datum/datum.dart';
import 'package:datum_test/datum_test.dart';
import 'package:test/test.dart';

import '../mocks/mock_adapters.dart';
import '../mocks/test_entity.dart';

const _u = 'u1';

Future<DatumManager<TestEntity>> _manager(
  RemoteAdapter<TestEntity> remote, {
  LocalAdapter<TestEntity>? local,
  DatumConfig<TestEntity> config = const DatumConfig(enableLogging: false),
}) async {
  final manager = DatumManager<TestEntity>(
    localAdapter: local ?? InMemoryLocalAdapter<TestEntity>(fromMap: TestEntity.fromJson),
    remoteAdapter: remote,
    connectivity: TestConnectivityChecker(),
    datumConfig: config,
  );
  await manager.initialize();
  addTearDown(manager.dispose);
  return manager;
}

MockRemoteAdapter<TestEntity> _remote() => MockRemoteAdapter<TestEntity>(fromJson: TestEntity.fromJson);

class _UnknownCondition extends FilterCondition {
  const _UnknownCondition();
}

/// Fails the first bulk write of a pull.
class _FailsOneBulkWrite extends InMemoryLocalAdapter<TestEntity> {
  _FailsOneBulkWrite() : super(fromMap: TestEntity.fromJson);
  var failures = 1;

  @override
  Future<void> createAll(List<TestEntity> entities) async {
    if (failures-- > 0) throw const FormatException('disk full');
    return super.createAll(entities);
  }
}

/// A store whose rows can change without the manager hearing of it.
class _SilentStore extends InMemoryLocalAdapter<TestEntity> {
  _SilentStore() : super(fromMap: TestEntity.fromJson);

  @override
  Stream<DatumChangeDetail<TestEntity>>? changeStream() => null;
}

/// Fails its next whole-store read.
class _FailsOneRead extends InMemoryLocalAdapter<TestEntity> {
  _FailsOneRead() : super(fromMap: TestEntity.fromJson);
  var failNext = false;

  @override
  Future<List<TestEntity>> readAll({String? userId}) async {
    if (failNext) {
      failNext = false;
      throw const FormatException('unreadable row');
    }
    return super.readAll(userId: userId);
  }
}

/// A remote that answers "what changed since", and has no clock of its own.
class _DeltaRemote extends MockRemoteAdapter<TestEntity> with DeltaSyncCapable<TestEntity> {
  _DeltaRemote() : super(fromJson: TestEntity.fromJson);
  final askedSince = <DateTime>[];

  @override
  Future<List<TestEntity>> readSince(DateTime since, {String? userId, DatumSyncScope? scope}) async {
    askedSince.add(since);
    return [
      for (final row in await readAll(userId: userId))
        if (row.modifiedAt.isAfter(since)) row
    ];
  }
}

void main() {
  test('a live change the feed cannot place (same version, other content) starts a sync, which decides it', () async {
    final remote = _remote();
    final manager = await _manager(remote, config: const DatumConfig(enableLogging: false, remoteEventDebounceTime: Duration(milliseconds: 20)));
    await manager.push(item: TestEntity.create('r1', _u, 'first'), userId: _u);
    expect((await manager.synchronize(_u)).failedCount, 0);
    final synced = (await manager.read('r1', userId: _u))!;
    final started = <DatumSyncStartedEvent<TestEntity>>[];
    final live = <LiveChangesAppliedEvent<TestEntity>>[];
    final subscriptions = [manager.onSyncStarted.listen(started.add), manager.onLiveChangesApplied.listen(live.add)];
    addTearDown(() => Future.wait([for (final s in subscriptions) s.cancel()]));

    // Another writer saved other content under the same version.
    final rival = synced.copyWith(name: 'rival', modifiedAt: synced.modifiedAt.add(const Duration(seconds: 5)));
    expect(rival.version, synced.version);
    remote
      ..addRemoteItem(_u, rival)
      ..emitChange(DatumChangeDetail(type: DatumOperationType.update, entityId: 'r1', userId: _u, timestamp: rival.modifiedAt, data: rival));
    final completed = await manager.onSyncCompleted.first.timeout(const Duration(seconds: 5));

    expect(started.map((e) => e.reason), ['live'], reason: 'the feed asked for a pull');
    expect(completed.result.failedCount, 0);
    expect((await manager.read('r1', userId: _u))?.name, 'rival', reason: 'the later write wins');
    expect(await manager.getPendingCount(_u), 0);
    expect(live, isEmpty, reason: 'the feed itself applied nothing');

    // A live change the feed can place is applied without a sync, and says so.
    final next = rival.copyWith(name: 'moved on', version: rival.version + 1, modifiedAt: rival.modifiedAt.add(const Duration(seconds: 5)));
    remote
      ..addRemoteItem(_u, next)
      ..emitChange(DatumChangeDetail(type: DatumOperationType.update, entityId: 'r1', userId: _u, timestamp: next.modifiedAt, data: next));
    final applied = await manager.onLiveChangesApplied.first.timeout(const Duration(seconds: 5));
    expect('$applied', contains('LiveChangesAppliedEvent(count: 1'));
    expect((await manager.read('r1', userId: _u))?.name, 'moved on');
    expect(started, hasLength(1), reason: 'no second sync');
  });

  test('a pull whose bulk write fails leaves nothing half-known: the next sync brings every row', () async {
    final remote = _remote();
    for (var i = 0; i < 5; i++) {
      remote.addRemoteItem(_u, TestEntity.create('r$i', _u, 'row $i'));
    }
    final local = _FailsOneBulkWrite();
    final manager = await _manager(remote, local: local);

    await expectLater(manager.synchronize(_u), throwsA(anything));
    expect(await manager.readAll(userId: _u), isEmpty);

    final second = await manager.synchronize(_u);
    expect(second.failedCount, 0);
    expect((await manager.readAll(userId: _u)).map((e) => e.id), unorderedEquals(['r0', 'r1', 'r2', 'r3', 'r4']));
    final third = await manager.synchronize(_u);
    expect(third.failedCount, 0);
    expect(third.syncedCount, 0, reason: 'nothing left to move');
  });

  test('a row resolved twice before it uploads keeps one queued winner', () async {
    final remote = _remote();
    final manager = await _manager(remote);
    const pullOnly = DatumSyncOptions<TestEntity>(direction: SyncDirection.pullOnly);
    await manager.push(item: TestEntity.create('r1', _u, 'first'), userId: _u);
    expect((await manager.synchronize(_u)).failedCount, 0);
    final synced = (await manager.read('r1', userId: _u))!;

    // An edit here, newer than anything the other device will write.
    final mine = synced.copyWith(name: 'mine', version: synced.version + 1, modifiedAt: DateTime.now().add(const Duration(hours: 1)));
    await manager.push(item: mine, userId: _u);
    for (final round in [1, 2]) {
      // The other device edits the row too, earlier by the clock.
      remote.addRemoteItem(_u, synced.copyWith(name: 'theirs $round', version: synced.version + round, modifiedAt: synced.modifiedAt.add(Duration(seconds: round))));
      final pulled = await manager.synchronize(_u, options: pullOnly);
      expect(pulled.conflictsResolved, 1, reason: 'round $round');
      expect((await manager.read('r1', userId: _u))?.name, 'mine', reason: 'round $round: the later write wins');
      final queued = await manager.getPendingOperations(_u);
      expect(queued, hasLength(1), reason: 'round $round: one upload for the row');
      expect(queued.single.entityId, 'r1');
    }

    expect((await manager.synchronize(_u)).failedCount, 0);
    expect(await manager.getPendingCount(_u), 0);
    expect((await remote.read('r1', userId: _u))?.name, 'mine');
  });

  test('a test run notices a row written around the manager: the kept-up-to-date hash no longer matches the store', () async {
    final local = _SilentStore();
    final manager = await _manager(_remote(), local: local);
    await manager.push(item: TestEntity.create('r1', _u, 'through the manager'), userId: _u);
    expect((await manager.synchronize(_u)).failedCount, 0);

    await local.create(TestEntity.create('r2', _u, 'around the manager'));

    await expectLater(
      manager.synchronize(_u, options: const DatumSyncOptions(forceFullSync: true)),
      throwsA(predicate((Object e) => '$e'.contains('went stale') && '$e'.contains('invalidateMetadataHash'))),
    );
  });

  test('a delta remote without a clock of its own is asked for changes since this device\'s last pull', () async {
    final remote = _DeltaRemote();
    final manager = await _manager(remote, config: const DatumConfig(enableLogging: false, deltaSyncOverlap: Duration(seconds: 30)));
    remote.addRemoteItem(_u, TestEntity.create('old', _u, 'there from the start'));

    final before = DateTime.now();
    expect((await manager.synchronize(_u)).failedCount, 0);
    final after = DateTime.now();
    expect((await manager.readAll(userId: _u)).map((e) => e.id), ['old']);

    remote.addRemoteItem(_u, TestEntity.create('new', _u, 'written later').copyWith(modifiedAt: DateTime.now().add(const Duration(seconds: 1))));
    remote.askedSince.clear();
    expect((await manager.synchronize(_u)).failedCount, 0);

    expect(remote.askedSince, hasLength(1));
    final since = remote.askedSince.single;
    expect(since.isBefore(before.subtract(const Duration(seconds: 31))), isFalse, reason: 'the first pull began at $before by this device\'s clock; the overlap is 30 s');
    expect(since.isAfter(after), isFalse);
    expect((await manager.readAll(userId: _u)).map((e) => e.id), unorderedEquals(['old', 'new']));
  });

  test('a watch stream reports a failed read and keeps going', () async {
    final local = _FailsOneRead();
    await local.initialize();
    addTearDown(local.dispose);
    await local.create(TestEntity.create('r1', _u, 'one'));
    final seen = <Object>[];
    final subscription = local.watchAll(userId: _u)!.listen((rows) => seen.add(rows.map((e) => e.id).toList()), onError: (Object e) => seen.add(e));
    addTearDown(subscription.cancel);
    await pumpEventQueue();
    expect(seen, [
      ['r1']
    ]);

    local.failNext = true;
    await local.create(TestEntity.create('r2', _u, 'two'));
    await pumpEventQueue();
    expect(seen.last, isA<FormatException>());

    await local.create(TestEntity.create('r3', _u, 'three'));
    await pumpEventQueue();
    expect(seen.last, ['r1', 'r2', 'r3']);
  });

  test('a write burst larger than the echo cache stores and queues every row once', () async {
    final manager = await _manager(
      _remote(),
      // The cache of the manager's own recent writes holds 4.
      config: const DatumConfig(enableLogging: false, maxChangeCacheSize: 4, changeCacheDuration: Duration(milliseconds: 60)),
    );
    for (var i = 0; i < 40; i++) {
      await manager.push(item: TestEntity.create('r$i', _u, 'row $i'), userId: _u);
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    await pumpEventQueue();

    expect(await manager.readAll(userId: _u), hasLength(40));
    final queued = await manager.getPendingOperations(_u);
    expect(queued.map((op) => op.entityId).toSet(), hasLength(40));
    expect(queued, hasLength(40), reason: 'a write forgotten by the cache is not queued again when the store reports it');
    expect((await manager.synchronize(_u)).failedCount, 0);
    expect(await manager.getPendingCount(_u), 0);
  });

  test('a query with a condition the engine does not know matches nothing', () async {
    final manager = await _manager(_remote());
    await manager.push(item: TestEntity.create('r1', _u, 'one'), userId: _u);
    expect(await manager.query(const DatumQuery(filters: [_UnknownCondition()]), source: DataSource.local, userId: _u), isEmpty);
    expect(await manager.query(const DatumQuery(), source: DataSource.local, userId: _u), hasLength(1));
  });

  test('the manager lists the migrations its store went through', () async {
    final local = InMemoryLocalAdapter<TestEntity>(fromMap: TestEntity.fromJson);
    await local.initialize();
    await local.create(TestEntity.create('r1', _u, 'before the update'));
    final manager = await _manager(
      _remote(),
      local: local,
      config: DatumConfig(
        enableLogging: false,
        schemaVersion: 2,
        migrations: [
          SchemaMigration(fromVersion: 0, toVersion: 1, operations: [ColumnOperation.add('note', defaultValue: '')]),
          SchemaMigration(fromVersion: 1, toVersion: 2, operations: [ColumnOperation.remove('note')]),
        ],
      ),
    );

    final history = await manager.getMigrationHistory();
    expect([for (final step in history) (step.fromVersion, step.toVersion)], [(0, 1), (1, 2)]);
    expect(history.every((step) => step.error == null), isTrue);
    expect(await local.getStoredSchemaVersion(), 2);
    expect((await manager.read('r1', userId: _u))?.name, 'before the update');
  });
}

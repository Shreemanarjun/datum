import 'package:datum/datum.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../mocks/mock_adapters.dart';
import '../mocks/mock_connectivity_checker.dart';
import '../mocks/test_entity.dart';

/// A remote that notes the idempotency key it would send with each write,
/// and can lose the answer to the first of them.
class _KeyedRemote extends MockRemoteAdapter<TestEntity> {
  _KeyedRemote() : super(fromJson: TestEntity.fromJson);

  final calls = <(String call, String? key, List<String> operationIds)>[];
  var answersToLose = 0;

  Future<void> _note(String call, Future<void> Function() write) async {
    calls.add((call, DatumWriteContext.idempotencyKey, DatumWriteContext.operationIds));
    await write();
    if (answersToLose-- > 0) throw const NetworkException(message: 'the answer was lost', statusCode: 504);
  }

  @override
  Future<void> create(TestEntity entity) => _note('create', () => super.create(entity));

  @override
  Future<void> createAll(List<TestEntity> entities) => _note('createAll', () => super.createAll(entities));

  @override
  Future<TestEntity> patch({required String id, required Map<String, dynamic> delta, String? userId}) async {
    late TestEntity patched;
    await _note('patch', () async => patched = await super.patch(id: id, delta: delta, userId: userId));
    return patched;
  }

  @override
  Future<bool> delete(String id, {String? userId}) async {
    await _note('delete', () => super.delete(id, userId: userId));
    return true;
  }
}

/// A local store that counts how often its queue is read.
class _CountingLocal extends InMemoryLocalAdapter<TestEntity> {
  _CountingLocal() : super(fromMap: TestEntity.fromJson);

  var queueReads = 0;

  @override
  Future<List<DatumSyncOperation<TestEntity>>> getPendingOperations(String userId) {
    queueReads++;
    return super.getPendingOperations(userId);
  }
}

void main() {
  test('a pull reads the queue once however many batches of rows it brings, and again only after the queue changed', () async {
    final checker = MockConnectivityChecker();
    when(() => checker.isConnected).thenAnswer((_) async => true);
    when(() => checker.onStatusChange).thenAnswer((_) => const Stream.empty());
    Future<int> readsToPull(int rows) async {
      final local = _CountingLocal();
      final remote = MockRemoteAdapter<TestEntity>(fromJson: TestEntity.fromJson);
      for (var i = 0; i < rows; i++) {
        remote.addRemoteItem('u1', TestEntity.create('r$i', 'u1', 'row $i'));
      }
      final manager = DatumManager<TestEntity>(
        localAdapter: local,
        remoteAdapter: remote,
        connectivity: checker,
        datumConfig: const DatumConfig<TestEntity>(enableLogging: false, remoteSyncBatchSize: 10),
      );
      await manager.initialize();
      // Something queued, so every batch has to consult the queue.
      await manager.push(item: TestEntity.create('mine', 'u1', 'unsynced'), userId: 'u1');
      local.queueReads = 0;
      await manager.synchronize('u1', options: const DatumSyncOptions(direction: SyncDirection.pullOnly));
      expect((await manager.readAll(userId: 'u1')).length, rows + 1);
      await manager.dispose();
      return local.queueReads;
    }

    expect(await readsToPull(200), await readsToPull(10), reason: '20 batches read the queue as often as one');
  });

  test('every upload carries a key that names its queued operations, the same one when it is sent again', () async {
    final checker = MockConnectivityChecker();
    when(() => checker.isConnected).thenAnswer((_) async => true);
    when(() => checker.onStatusChange).thenAnswer((_) => const Stream.empty());
    final remote = _KeyedRemote();
    final manager = DatumManager<TestEntity>(
      localAdapter: InMemoryLocalAdapter<TestEntity>(fromMap: TestEntity.fromJson),
      remoteAdapter: remote,
      connectivity: checker,
      datumConfig: DatumConfig<TestEntity>(
        enableLogging: false,
        // A hard delete, so that a delete call reaches the remote too.
        deleteBehavior: DeleteBehavior.hardDelete,
        errorRecoveryStrategy: DatumErrorRecoveryStrategy(shouldRetry: (e) async => e is NetworkException, backoffStrategy: const FixedBackoff(delay: Duration(hours: 1))),
      ),
    );
    await manager.initialize();
    addTearDown(manager.dispose);
    const push = DatumSyncOptions<TestEntity>(direction: SyncDirection.pushOnly);
    expect(DatumWriteContext.idempotencyKey, isNull, reason: 'outside an upload');
    expect(DatumWriteContext.operationIds, isEmpty);

    // One create whose answer is lost: the retry sends the same key.
    await manager.push(item: TestEntity.create('e1', 'u1', 'one'), userId: 'u1');
    final queued = (await manager.getPendingOperations('u1')).single;
    remote.answersToLose = 1;
    await manager.synchronize('u1', options: push);
    expect(await manager.getPendingCount('u1'), 1, reason: 'kept: nobody confirmed it');
    await manager.synchronize('u1', options: push);
    expect(await manager.getPendingCount('u1'), 0);
    expect(remote.calls.map((c) => (c.$1, c.$2, c.$3.join(','))), [
      ('create', queued.id, queued.id),
      ('create', queued.id, queued.id),
    ]);

    // An edit and a delete: one key each, different from each other.
    remote.calls.clear();
    await manager.push(item: TestEntity.create('e1', 'u1', 'renamed').copyWith(version: 2), userId: 'u1');
    final edit = (await manager.getPendingOperations('u1')).single;
    await manager.synchronize('u1', options: push);
    await manager.delete(id: 'e1', userId: 'u1');
    final delete = (await manager.getPendingOperations('u1')).single;
    await manager.synchronize('u1', options: push);
    expect(remote.calls.map((c) => (c.$1, c.$2)), [('patch', edit.id), ('delete', delete.id)]);
    expect({queued.id, edit.id, delete.id}, hasLength(3));

    // A bulk call: every operation it uploads, and one key for the call that
    // is the same for the same operations and no id of any of them.
    remote.calls.clear();
    for (final id in ['b1', 'b2', 'b3']) {
      await manager.push(item: TestEntity.create(id, 'u1', id), userId: 'u1');
    }
    final bulk = [for (final op in await manager.getPendingOperations('u1')) op.id];
    remote.answersToLose = 1;
    await manager.synchronize('u1', options: push);
    await manager.synchronize('u1', options: push);
    final sent = remote.calls.where((c) => c.$1 == 'createAll').toList();
    expect(sent, isNotEmpty);
    expect(sent.first.$3, bulk);
    expect(sent.first.$2, allOf(hasLength(64), isNot(isIn(bulk))));
    expect(remote.calls.map((c) => c.$3).expand((ids) => ids).toSet(), bulk.toSet(), reason: 'retried one by one or in bulk, only these operations');
    expect(await manager.getPendingCount('u1'), 0);
    expect(DatumWriteContext.idempotencyKey, isNull, reason: 'gone again after the upload');
  });
}

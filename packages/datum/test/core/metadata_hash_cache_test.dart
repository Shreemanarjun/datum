import 'package:datum/datum.dart';
import 'package:datum/source/core/engine/metadata_hash_cache.dart';
import 'package:test/test.dart';

import '../coverage/manager_coverage_helpers.dart' show OnlineConnectivity;
import '../mocks/mock_adapters.dart';
import '../mocks/test_entity.dart';

/// Counts readAll calls so tests can prove when the engine skipped the O(n)
/// re-read + rehash while stamping sync metadata.
class _CountingLocalAdapter extends MockLocalAdapter<TestEntity> {
  _CountingLocalAdapter() : super(fromJson: TestEntity.fromJson);

  int readAllCalls = 0;

  @override
  Future<List<TestEntity>> readAll({String? userId}) {
    readAllCalls++;
    return super.readAll(userId: userId);
  }
}

/// A store with transactions whose disk is full for the row `full`.
class _FullDisk extends InMemoryLocalAdapter<TestEntity> {
  _FullDisk() : super(fromMap: TestEntity.fromJson);

  @override
  Future<void> create(TestEntity entity) => entity.id == 'full' ? throw StateError('disk full') : super.create(entity);
}

TestEntity _entity(String id, {int value = 0}) => TestEntity(
      id: id,
      userId: 'u1',
      name: 'name-$id',
      value: value,
      modifiedAt: DateTime(2026),
      createdAt: DateTime(2026),
      version: 1,
    );

void main() {
  group('MetadataHashCache', () {
    test('peek/store/apply/invalidate lifecycle', () {
      final cache = MetadataHashCache();
      final empty = DatumRollingHash().value;
      expect(cache.peek('u1'), isNull);
      cache.apply('u1', after: _entity('a'));
      expect((cache.peek('u1'), cache.tracks('u1')), (null, false), reason: 'without an entry a row change is not kept');

      cache.store('u1', hash: empty, count: 0);
      expect((cache.peek('u1'), cache.tracks('u1')), ((hash: empty, count: 0), true));
      final revision = cache.revision;
      cache.apply('u1', after: _entity('a'));
      cache.apply('u1', after: _entity('b'));
      cache.apply('u1', before: _entity('a'), after: _entity('a', value: 7));
      cache.apply('u1', before: _entity('b'));
      expect(cache.peek('u1'), (hash: const DatumHashGenerator().hashEntitiesUnordered([_entity('a', value: 7)]), count: 1));
      expect(cache.revision, revision + 4, reason: 'every reported write moves the revision');

      cache.invalidate('u1');
      expect(cache.peek('u1'), isNull);

      cache.store('u1', hash: empty, count: 1);
      cache.store('u2', hash: empty, count: 2);
      cache.invalidateAll();
      expect(cache.peek('u1'), isNull);
      expect(cache.peek('u2'), isNull);
    });
  });

  // Asserts are on: every sync below also recomputes the hash and compares.
  test('rows rolled back with a failed saveMany leave the content hash as the store is', () async {
    final local = _FullDisk();
    final manager = DatumManager<TestEntity>(
      localAdapter: local,
      remoteAdapter: MockRemoteAdapter<TestEntity>(fromJson: TestEntity.fromJson),
      connectivity: const OnlineConnectivity(),
      datumConfig: const DatumConfig<TestEntity>(enableLogging: false),
    );
    await manager.initialize();
    addTearDown(manager.dispose);
    await manager.push(item: _entity('a'), userId: 'u1');
    await manager.synchronize('u1');

    await expectLater(manager.saveMany(items: [_entity('b'), _entity('full')], userId: 'u1', atomic: true), throwsStateError);
    expect((await local.readAll(userId: 'u1')).map((e) => e.id), ['a'], reason: 'the row saved before the failure was rolled back');
    await manager.deleteMany(['a'], userId: 'u1');
    await manager.synchronize('u1');

    final metadata = (await local.getSyncMetadata('u1'))!;
    expect(metadata.dataHash, const DatumHashGenerator().hashEntitiesUnordered(await local.readAll(userId: 'u1')));
  });

  group('engine metadata hash caching', () {
    late _CountingLocalAdapter local;
    late MockRemoteAdapter<TestEntity> remote;
    late DatumManager<TestEntity> manager;

    Future<void> setUpManager({bool enableCache = true}) async {
      local = _CountingLocalAdapter();
      remote = MockRemoteAdapter<TestEntity>(fromJson: TestEntity.fromJson);
      manager = DatumManager<TestEntity>(
        localAdapter: local,
        remoteAdapter: remote,
        connectivity: const OnlineConnectivity(),
        datumConfig: DatumConfig<TestEntity>(
          enableLogging: false,
          enableMetadataHashCache: enableCache,
        ),
      );
      await manager.initialize();
    }

    // These count store reads on the cached path, which the check re-reads.
    setUp(() => DatumSyncEngine.verifiesContentHash = false);
    tearDown(() {
      DatumSyncEngine.verifiesContentHash = null;
      return manager.dispose();
    });

    /// Forces the next cycle to actually run (not skip via the stored-hash
    /// fast-path) while the local store is unchanged — the case the cache
    /// exists for.
    Future<void> forceNonSkippedCycle() => remote.updateSyncMetadata(
          const DatumSyncMetadata(userId: 'u1', dataHash: 'remote-beacon-differs'),
          'u1',
        );

    test('cycles with an unchanged local store reuse the cached hash', () async {
      await setUpManager();
      await manager.push(item: _entity('a'), userId: 'u1');
      await manager.synchronize('u1');

      final afterFirst = local.readAllCalls;
      await forceNonSkippedCycle();
      await manager.synchronize('u1');
      await forceNonSkippedCycle();
      await manager.synchronize('u1');

      expect(local.readAllCalls, afterFirst, reason: 'no local writes between cycles — metadata stamping must not re-read');
    });

    test('writes between cycles update the cached hash without re-reading the store, and the stamped hash stays truthful', () async {
      await setUpManager();
      await manager.push(item: _entity('a'), userId: 'u1');
      await manager.push(item: _entity('gone'), userId: 'u1');
      await manager.synchronize('u1');
      final hashAfterFirst = (await local.getSyncMetadata('u1'))!.dataHash;
      final readsAfterFirst = local.readAllCalls;

      // A create, an update, a soft delete and a hard delete.
      await manager.push(item: _entity('b', value: 9), userId: 'u1');
      await manager.push(item: _entity('a', value: 5), userId: 'u1');
      await manager.delete(id: 'b', userId: 'u1', behavior: DeleteBehavior.softDelete);
      await manager.delete(id: 'gone', userId: 'u1', behavior: DeleteBehavior.hardDelete);
      await manager.synchronize('u1');
      final metadata = (await local.getSyncMetadata('u1'))!;

      expect(local.readAllCalls, readsAfterFirst, reason: 'each write was applied to the cached hash');
      expect(metadata.dataHash, isNot(hashAfterFirst));
      final rows = await local.readAll(userId: 'u1');
      expect(rows.map((e) => e.id), unorderedEquals(['a', 'b']), reason: 'the tombstone is a row, the hard-deleted one is not');
      expect(metadata.dataHash, const DatumHashGenerator().hashEntitiesUnordered(rows), reason: 'stamped hash must describe the actual store content');
      expect(metadata.entityCounts?['TestEntity']?.count, 2);
    });

    test('enableMetadataHashCache: false recomputes every non-skipped cycle', () async {
      await setUpManager(enableCache: false);
      await manager.push(item: _entity('a'), userId: 'u1');
      await manager.synchronize('u1');

      final afterFirst = local.readAllCalls;
      await remote.updateSyncMetadata(
        const DatumSyncMetadata(userId: 'u1', dataHash: 'remote-beacon-differs'),
        'u1',
      );
      await manager.synchronize('u1');

      expect(local.readAllCalls, greaterThan(afterFirst), reason: 'cache disabled — stamping re-reads each cycle');
    });
  });
}

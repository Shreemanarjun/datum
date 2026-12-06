import 'package:datum/datum.dart';
import 'package:datum_test/datum_test.dart';
import 'package:test/test.dart';

/// Counts guarded writes, to show edits go out in bulk.
class _CountingRemote extends GuardedInMemoryRemoteAdapter<ConformanceEntity> {
  _CountingRemote(InMemoryRemoteBackend backend) : super(backend: backend, fromMap: ConformanceEntity.fromMap);
  int bulkCalls = 0, singleCalls = 0;

  @override
  Future<({Set<String> refused, Set<String> missing})> patchAllIfUnchanged(List<GuardedPatch> patches) {
    bulkCalls++;
    return super.patchAllIfUnchanged(patches);
  }

  @override
  Future<void> patchIfUnchanged({required String id, required Map<String, dynamic> delta, required int baseVersion, String? userId}) {
    singleCalls++;
    return super.patchIfUnchanged(id: id, delta: delta, baseVersion: baseVersion, userId: userId);
  }
}

const _u = 'u1';
const _rows = 1000, _contested = 20;
const _pushFirst = DatumSyncOptions<ConformanceEntity>(direction: SyncDirection.pushThenPull);

void main() {
  test('1,000 guarded edits upload in 10 calls; rows another device moved go to the resolver and every copy converges', () async {
    final backend = InMemoryRemoteBackend();
    Future<(DatumManager<ConformanceEntity>, _CountingRemote)> device() async {
      final remote = _CountingRemote(backend);
      final manager = DatumManager<ConformanceEntity>(
        localAdapter: InMemoryLocalAdapter<ConformanceEntity>(fromMap: ConformanceEntity.fromMap),
        remoteAdapter: remote,
        connectivity: TestConnectivityChecker(),
        datumConfig: const DatumConfig<ConformanceEntity>(enableLogging: false),
      );
      await manager.initialize();
      addTearDown(manager.dispose);
      return (manager, remote);
    }

    Future<void> editAll(DatumManager<ConformanceEntity> m, Iterable<int> ids, String prefix) async {
      for (final i in ids) {
        final row = (await m.read('r$i', userId: _u))!;
        await m.push(item: row.copyWith(name: '$prefix $i'), userId: _u);
      }
    }

    final (a, aRemote) = await device();
    final (b, _) = await device();
    await a.saveMany(items: [for (var i = 0; i < _rows; i++) ConformanceEntity.make('r$i', userId: _u, name: 'v1 $i')], userId: _u);
    expect((await a.synchronize(_u)).failedCount, 0);
    expect((await b.synchronize(_u)).failedCount, 0);
    expect(await b.readAll(userId: _u), hasLength(_rows));

    // B moves the first rows on; A, not knowing, edits every row.
    await editAll(b, [for (var i = 0; i < _contested; i++) i], 'b');
    expect((await b.synchronize(_u)).failedCount, 0);
    await editAll(a, [for (var i = 0; i < _rows; i++) i], 'a');
    expect(await a.getPendingCount(_u), _rows);

    final result = await a.synchronize(_u, options: _pushFirst);
    expect(result.failedCount, 0);
    expect(aRemote.bulkCalls, lessThanOrEqualTo(_rows ~/ 100 + 1), reason: 'a call per batch of 100, not one per row (plus one for the resolver\'s winners)');
    expect(aRemote.singleCalls, 0);
    for (var i = _contested; i < _rows; i++) {
      expect(backend.rows[_u]!['r$i']!['name'], 'a $i', reason: 'uncontested r$i');
    }
    expect(result.conflictsResolved, _contested, reason: 'each row B moved past A\'s base was refused and resolved, not overwritten');

    // The refused edits went to the resolver; another round settles them.
    expect((await a.synchronize(_u)).failedCount, 0);
    expect((await b.synchronize(_u)).failedCount, 0);
    expect(await a.getPendingCount(_u), 0);
    final remote = {for (final MapEntry(:key, :value) in backend.rows[_u]!.entries) key: value['name']};
    final onA = {for (final e in await a.readAll(userId: _u)) e.id: e.name};
    final onB = {for (final e in await b.readAll(userId: _u)) e.id: e.name};
    expect(onA, remote);
    expect(onB, remote);
    expect(remote, hasLength(_rows));
    for (var i = 0; i < _contested; i++) {
      expect(remote['r$i'], anyOf('a $i', 'b $i'), reason: 'r$i holds an edit somebody made');
    }
  });
}

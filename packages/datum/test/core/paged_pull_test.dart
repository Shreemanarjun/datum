import 'package:datum/datum.dart';
import 'package:datum_test/datum_test.dart';
import 'package:test/test.dart';

import '../mocks/mock_adapters.dart';
import '../mocks/test_entity.dart';

const _u = 'u1';
String _id(int i) => 'r${'$i'.padLeft(2, '0')}';

/// A remote that hands a full read out seven rows at a time, by id.
class _PagedRemote extends MockRemoteAdapter<TestEntity> with PagedReadCapable<TestEntity> {
  _PagedRemote() : super(fromJson: TestEntity.fromJson);
  final cursors = <String?>[];
  final written = <String>[];
  var wholeReads = 0;

  @override
  Future<List<TestEntity>> readAll({String? userId, DatumSyncScope? scope}) {
    wholeReads++;
    return rows(userId, scope);
  }

  /// What the remote holds, not counted as a whole read by the engine.
  Future<List<TestEntity>> rows(String? userId, DatumSyncScope? scope) => super.readAll(userId: userId, scope: scope);

  @override
  Future<({List<TestEntity> items, String? nextCursor})> readPage(String? cursor, {String? userId, DatumSyncScope? scope}) async {
    cursors.add(cursor);
    final after = [
      for (final row in await rows(userId, scope))
        if (cursor == null || row.id.compareTo(cursor) > 0) row
    ]..sort((a, b) => a.id.compareTo(b.id));
    final page = after.take(7).toList();
    return (items: page, nextCursor: after.length > 7 ? page.last.id : null);
  }

  @override
  Future<void> create(TestEntity entity) {
    written.add(entity.id);
    return super.create(entity);
  }

  @override
  Future<void> update(TestEntity entity) {
    written.add(entity.id);
    return super.update(entity);
  }

  @override
  Future<TestEntity> patch({required String id, required Map<String, dynamic> delta, String? userId}) {
    written.add(id);
    return super.patch(id: id, delta: delta, userId: userId);
  }
}

/// Paged for a full read, and able to say what changed since.
class _PagedDeltaRemote extends _PagedRemote with DeltaSyncCapable<TestEntity> {
  final askedSince = <DateTime>[];

  @override
  Future<List<TestEntity>> readSince(DateTime since, {String? userId, DatumSyncScope? scope}) async {
    askedSince.add(since);
    return [
      for (final row in await rows(userId, scope))
        if (row.modifiedAt.isAfter(since)) row
    ];
  }
}

Future<DatumManager<TestEntity>> _manager(_PagedRemote remote, {DatumConfig<TestEntity> config = const DatumConfig(enableLogging: false)}) async {
  final manager = DatumManager<TestEntity>(
    localAdapter: InMemoryLocalAdapter<TestEntity>(fromMap: TestEntity.fromJson),
    remoteAdapter: remote,
    connectivity: TestConnectivityChecker(),
    datumConfig: config,
  );
  await manager.initialize();
  addTearDown(manager.dispose);
  return manager;
}

void main() {
  test('a paged remote is pulled a page at a time: every row arrives once, and the whole set is never read at once', () async {
    final remote = _PagedRemote();
    for (var i = 0; i < 50; i++) {
      remote.addRemoteItem(_u, TestEntity.create(_id(i), _u, 'row $i'));
    }
    final manager = await _manager(remote);

    final first = await manager.synchronize(_u);
    expect(first.failedCount, 0);
    expect((await manager.readAll(userId: _u)).map((e) => e.id).toList()..sort(), [for (var i = 0; i < 50; i++) _id(i)]);
    expect(remote.cursors, [null, 'r06', 'r13', 'r20', 'r27', 'r34', 'r41', 'r48'], reason: 'seven pages of 7 and one of 1, each from where the last ended');
    expect(remote.wholeReads, 0);
    expect(remote.written, isEmpty, reason: 'nothing pulled is uploaded back');

    // A forced re-read pages again and brings the one row that changed.
    final changed = (await remote.read('r30', userId: _u))!;
    remote
      ..addRemoteItem(_u, changed.copyWith(name: 'changed', version: changed.version + 1, modifiedAt: changed.modifiedAt.add(const Duration(seconds: 5))))
      ..cursors.clear();
    final second = await manager.synchronize(_u, options: const DatumSyncOptions(forceFullSync: true));
    expect(second.failedCount, 0);
    expect(remote.cursors, hasLength(8));
    expect((await manager.read('r30', userId: _u))?.name, 'changed');
    expect(await manager.readAll(userId: _u), hasLength(50));
    expect(remote.wholeReads, 0);

    // A user with nothing on the remote: one empty page, a normal sync.
    remote.cursors.clear();
    final empty = await manager.synchronize('nobody');
    expect(empty.failedCount, 0);
    expect(remote.cursors, [null]);
    expect(await manager.readAll(userId: 'nobody'), isEmpty);
  });

  test('a set that ends on a page boundary asks for no empty page', () async {
    final remote = _PagedRemote();
    for (var i = 0; i < 14; i++) {
      remote.addRemoteItem(_u, TestEntity.create(_id(i), _u, 'row $i'));
    }
    final manager = await _manager(remote);

    expect((await manager.synchronize(_u)).failedCount, 0);
    expect(await manager.readAll(userId: _u), hasLength(14));
    expect(remote.cursors, [null, 'r06']);
  });

  test('deletion detection sees every page: only the row that is gone is treated as gone', () async {
    final remote = _PagedRemote();
    for (var i = 0; i < 30; i++) {
      remote.addRemoteItem(_u, TestEntity.create(_id(i), _u, 'row $i'));
    }
    final manager = await _manager(remote, config: const DatumConfig(enableLogging: false, detectRemoteDeletions: true));
    expect((await manager.synchronize(_u)).failedCount, 0);
    expect(await manager.readAll(userId: _u), hasLength(30));

    // Deleted on the remote; the default resolver keeps the local row and
    // uploads it again.
    await remote.delete('r25', userId: _u);
    remote.written.clear();
    final result = await manager.synchronize(_u, options: const DatumSyncOptions(forceFullSync: true));
    expect(result.failedCount, 0);
    expect(remote.written, ['r25'], reason: 'rows on the later pages were seen: none of them is uploaded as if it were gone');
    expect(await remote.read('r25', userId: _u), isNotNull);
    expect(await manager.readAll(userId: _u), hasLength(30));
    expect(await manager.getPendingCount(_u), 0);
    expect(remote.wholeReads, 0);
  });

  test('a paged remote that also answers "what changed since" is paged once, then asked for changes', () async {
    final remote = _PagedDeltaRemote();
    for (var i = 0; i < 20; i++) {
      remote.addRemoteItem(_u, TestEntity.create(_id(i), _u, 'row $i'));
    }
    final manager = await _manager(remote);

    expect((await manager.synchronize(_u)).failedCount, 0);
    expect(await manager.readAll(userId: _u), hasLength(20));
    expect(remote.cursors, [null, 'r06', 'r13']);
    expect(remote.askedSince, isEmpty, reason: 'a first pull has no position to read from');

    remote.addRemoteItem(_u, TestEntity.create('r99', _u, 'new').copyWith(modifiedAt: DateTime.now().add(const Duration(seconds: 1))));
    remote.cursors.clear();
    expect((await manager.synchronize(_u)).failedCount, 0);
    expect(remote.askedSince, hasLength(1));
    expect(remote.cursors, isEmpty, reason: 'no full read');
    expect(await manager.readAll(userId: _u), hasLength(21));
    expect(remote.wholeReads, 0);
  });
}

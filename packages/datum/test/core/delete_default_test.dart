import 'package:datum/datum.dart';
import 'package:datum_test/datum_test.dart';
import 'package:test/test.dart';

const _u = 'u1';

/// An entity whose map does not keep `isDeleted`: it cannot be a tombstone.
class _Plain extends DatumEntity {
  const _Plain(this.id, {this.version = 1, required this.modifiedAt});

  factory _Plain.fromMap(Map<String, dynamic> map) => _Plain(map['id'] as String, version: map['version'] as int, modifiedAt: DateTime.parse(map['modifiedAt'] as String));

  @override
  final String id;
  @override
  final int version;
  @override
  final DateTime modifiedAt;
  @override
  String get userId => _u;
  @override
  DateTime get createdAt => DateTime.utc(2026);
  @override
  bool get isDeleted => false;

  @override
  Map<String, dynamic> toDatumMap({MapTarget target = MapTarget.local}) => {'id': id, 'userId': userId, 'version': version, 'modifiedAt': modifiedAt.toIso8601String(), 'createdAt': createdAt.toIso8601String()};

  @override
  Map<String, dynamic>? diff(covariant DatumEntityInterface oldVersion) => toDatumMap(target: MapTarget.remote);
}

Future<DatumManager<T>> _device<T extends DatumEntityInterface>(InMemoryRemoteBackend backend, T Function(Map<String, dynamic>) fromMap) async {
  final manager = DatumManager<T>(
    localAdapter: InMemoryLocalAdapter<T>(fromMap: fromMap),
    remoteAdapter: InMemoryRemoteAdapter<T>(backend: backend, fromMap: fromMap),
    connectivity: TestConnectivityChecker(),
    // The defaults: this is what an app gets when it sets nothing.
    datumConfig: DatumConfig<T>(enableLogging: false),
  );
  await manager.initialize();
  addTearDown(manager.dispose);
  return manager;
}

void main() {
  test('with the default settings a delete on one device reaches the other, and comes back with restore', () async {
    final backend = InMemoryRemoteBackend();
    final a = await _device<ConformanceEntity>(backend, ConformanceEntity.fromMap);
    final b = await _device<ConformanceEntity>(backend, ConformanceEntity.fromMap);
    await a.saveMany(items: [ConformanceEntity.make('r1', userId: _u, name: 'one'), ConformanceEntity.make('r2', userId: _u, name: 'two')], userId: _u);
    expect((await a.synchronize(_u)).failedCount, 0);
    expect((await b.synchronize(_u)).failedCount, 0);
    expect((await b.readAll(userId: _u)).map((e) => e.id), unorderedEquals(['r1', 'r2']));

    expect(await b.delete(id: 'r1', userId: _u), isTrue);
    expect(await b.read('r1', userId: _u), isNull, reason: 'gone for the app at once');
    expect((await b.read('r1', userId: _u, includeDeleted: true))?.isDeleted, isTrue, reason: 'kept as a tombstone');
    final queued = await b.getPendingOperations(_u);
    expect(queued.map((op) => (op.entityId, op.type)), [('r1', DatumOperationType.update)], reason: 'the tombstone is what uploads');
    expect((await b.synchronize(_u)).failedCount, 0);
    expect(backend.rows[_u]!['r1']!['isDeleted'], isTrue, reason: 'the remote keeps the tombstone for the other devices');

    expect((await a.synchronize(_u)).failedCount, 0);
    expect(await a.read('r1', userId: _u), isNull, reason: 'the delete reached device A');
    expect((await a.readAll(userId: _u)).map((e) => e.id), ['r2']);
    expect(await a.getPendingCount(_u), 0);
    expect(await b.delete(id: 'r1', userId: _u), isFalse, reason: 'already deleted');

    // Brought back on A, it returns on B.
    expect((await a.restore(id: 'r1', userId: _u))?.isDeleted, isFalse);
    expect((await a.synchronize(_u)).failedCount, 0);
    expect((await b.synchronize(_u)).failedCount, 0);
    expect((await b.read('r1', userId: _u))?.name, 'one');

    // Deleted again and synced everywhere, the tombstone can be purged.
    await a.delete(id: 'r1', userId: _u);
    expect((await a.synchronize(_u)).failedCount, 0);
    expect((await b.synchronize(_u)).failedCount, 0);
    expect(await b.read('r1', userId: _u), isNull);
    expect(await b.purgeTombstones(_u, olderThan: Duration.zero), 1);
    expect(await b.read('r1', userId: _u, includeDeleted: true), isNull);
    expect((await b.readAll(userId: _u)).map((e) => e.id), ['r2']);

    // A hard delete removes a row for good, a tombstone included: here and on the remote.
    await a.delete(id: 'r2', userId: _u);
    expect(await a.delete(id: 'r2', userId: _u, behavior: DeleteBehavior.hardDelete), isTrue);
    expect(await a.read('r2', userId: _u, includeDeleted: true), isNull);
    expect((await a.synchronize(_u)).failedCount, 0);
    expect(backend.rows[_u]!.containsKey('r2'), isFalse);
  });

  test('an entity that cannot be a tombstone is removed, here and on the remote', () async {
    final backend = InMemoryRemoteBackend();
    final manager = await _device<_Plain>(backend, _Plain.fromMap);
    await manager.push(item: _Plain('p1', modifiedAt: DateTime.now()), userId: _u);
    expect((await manager.synchronize(_u)).failedCount, 0);
    expect(backend.rows[_u]!.keys, ['p1']);

    expect(await manager.delete(id: 'p1', userId: _u), isTrue);
    expect(await manager.read('p1', userId: _u, includeDeleted: true), isNull, reason: 'no zombie row is left behind');
    expect((await manager.getPendingOperations(_u)).map((op) => op.type), [DatumOperationType.delete]);
    expect((await manager.synchronize(_u)).failedCount, 0);
    expect(backend.rows[_u], isEmpty);
    expect(await manager.getPendingCount(_u), 0);
  });
}

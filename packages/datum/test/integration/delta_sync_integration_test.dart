// ===========================================================================
// Incremental pull (delta sync) over a REAL local HTTP server: the engine
// asks a DeltaSyncCapable remote only for rows modified since the last sync
// watermark, verified on the actual wire via the server's request log.
// ===========================================================================

import 'package:datum/datum.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../harness/http_remote_adapter.dart';
import '../harness/local_sync_server.dart';
import '../mocks/mock_connectivity_checker.dart';
import '../mocks/test_entity.dart';

MockConnectivityChecker _connected() {
  final c = MockConnectivityChecker();
  when(() => c.isConnected).thenAnswer((_) async => true);
  when(() => c.onStatusChange).thenAnswer((_) => const Stream<bool>.empty());
  return c;
}

TestEntity _entity(String id, {String name = 'n', DateTime? modifiedAt}) => TestEntity(
      id: id,
      userId: 'u1',
      name: name,
      value: 1,
      modifiedAt: modifiedAt ?? DateTime.now(),
      createdAt: DateTime.now().subtract(const Duration(days: 1)),
      version: 1,
    );

/// A remote that cannot tell its clock.
class _ClocklessRemote extends HttpRemoteAdapter<TestEntity> {
  _ClocklessRemote(Uri baseUri) : super(baseUri: baseUri, fromMap: TestEntity.fromJson);

  @override
  Future<DateTime?> remoteNow() async => null;
}

// Scenarios: sync.delta (packages/datum/doc/SYNC_SCENARIOS.md)
void main() {
  late LocalSyncServer server;
  late DatumManager<TestEntity> manager;
  late InMemoryLocalAdapter<TestEntity> local;
  final managers = <DatumManager<TestEntity>>[];

  /// Entity-list GET requests that carried a modifiedSince watermark.
  List<Uri> deltaPulls() => server.requestUris.where((u) => u.path == '/entities' && u.queryParameters.containsKey('modifiedSince')).toList();

  /// Entity-list GET requests without a watermark (full pulls).
  List<Uri> fullPulls() => server.requestUris.where((u) => u.path == '/entities' && !u.queryParameters.containsKey('modifiedSince')).toList();

  /// A device with its own local store, syncing with the server.
  Future<(DatumManager<TestEntity>, InMemoryLocalAdapter<TestEntity>)> device({DatumConfig<TestEntity>? config, HttpRemoteAdapter<TestEntity>? remote}) async {
    final store = InMemoryLocalAdapter<TestEntity>(fromMap: TestEntity.fromJson);
    final device = DatumManager<TestEntity>(
      localAdapter: store,
      remoteAdapter: remote ?? HttpRemoteAdapter<TestEntity>(baseUri: server.baseUri, fromMap: TestEntity.fromJson),
      connectivity: _connected(),
      datumConfig: config ?? const DatumConfig<TestEntity>(),
    );
    await device.initialize();
    managers.add(device);
    return (device, store);
  }

  Future<void> setUpManager({DatumConfig<TestEntity>? config}) async => (manager, local) = await device(config: config);

  /// How far the latest delta pull's watermark on the wire is behind [clock].
  Duration watermarkAge(DateTime clock) => clock.difference(DateTime.parse(deltaPulls().last.queryParameters['modifiedSince']!));

  /// The default 5 minute overlap and nothing more.
  final justTheOverlap = allOf(greaterThanOrEqualTo(const Duration(minutes: 5)), lessThan(const Duration(minutes: 6)));

  setUp(() async {
    server = LocalSyncServer();
    await server.start();
  });

  tearDown(() async {
    for (final device in managers) {
      await device.dispose();
    }
    managers.clear();
    await server.stop();
  });

  test('first sync pulls full, later syncs pull incrementally on the wire', () async {
    await setUpManager();
    server.seed('u1', _entity('a').toDatumMap(target: MapTarget.remote));

    await manager.synchronize('u1');
    expect(fullPulls(), isNotEmpty, reason: 'no watermark yet — the first pull must be full');
    expect(deltaPulls(), isEmpty);

    // Remote gains a fresh row; the beacon differs so the next cycle runs.
    server.seed('u1', _entity('b', name: 'new-row').toDatumMap(target: MapTarget.remote));
    server.pokeMetadata('u1');
    final fullBefore = fullPulls().length;

    await manager.synchronize('u1');

    expect(deltaPulls(), hasLength(1), reason: 'second pull must carry modifiedSince');
    expect(fullPulls(), hasLength(fullBefore), reason: 'no additional full pulls');
    expect((await local.read('b', userId: 'u1'))?.name, 'new-row', reason: 'delta row applied locally');
  });

  test('the watermark is widened by deltaSyncOverlap', () async {
    await setUpManager(
      config: const DatumConfig<TestEntity>(deltaSyncOverlap: Duration(hours: 2)),
    );
    await manager.synchronize('u1');
    final syncedAt = DateTime.now();

    server.pokeMetadata('u1');
    await manager.synchronize('u1');

    final since = DateTime.parse(deltaPulls().single.queryParameters['modifiedSince']!);
    expect(syncedAt.difference(since), greaterThan(const Duration(hours: 1, minutes: 55)), reason: 'overlap subtracted from watermark');
  });

  test('rows re-delivered inside the overlap window are idempotent', () async {
    await setUpManager();
    server.seed('u1', _entity('a', name: 'original').toDatumMap(target: MapTarget.remote));
    await manager.synchronize('u1');

    // The overlap makes the server resend 'a' unchanged; nothing corrupts.
    server.pokeMetadata('u1');
    await manager.synchronize('u1');

    expect((await local.read('a', userId: 'u1'))?.name, 'original');
    expect((await local.readAll(userId: 'u1')), hasLength(1));
  });

  test('soft deletes propagate through a delta pull', () async {
    await setUpManager();
    server.seed('u1', _entity('a').toDatumMap(target: MapTarget.remote));
    await manager.synchronize('u1');

    // Remote soft-deletes with a fresh modifiedAt and a bumped version — it
    // must ride the delta.
    final tombstone = TestEntity(
      id: 'a',
      userId: 'u1',
      name: 'n',
      value: 1,
      modifiedAt: DateTime.now().add(const Duration(seconds: 1)),
      createdAt: DateTime.now().subtract(const Duration(days: 1)),
      version: 2,
      isDeleted: true,
    );
    server.seed('u1', tombstone.toDatumMap(target: MapTarget.remote));
    server.pokeMetadata('u1');

    await manager.synchronize('u1');

    expect(deltaPulls(), isNotEmpty);
    expect((await local.read('a', userId: 'u1'))?.isDeleted, isTrue);
  });

  test('enableDeltaSync: false always pulls full even when the adapter is capable', () async {
    await setUpManager(config: const DatumConfig<TestEntity>(enableDeltaSync: false));
    await manager.synchronize('u1');
    server.pokeMetadata('u1');
    await manager.synchronize('u1');

    expect(deltaPulls(), isEmpty);
    expect(fullPulls().length, greaterThanOrEqualTo(2));
  });

  test('forceFullSync pulls everything even on a delta-capable adapter', () async {
    await setUpManager();
    await manager.synchronize('u1'); // first sync: full, sets the watermark
    final fullBefore = fullPulls().length;

    await manager.synchronize('u1', options: const DatumSyncOptions(forceFullSync: true));

    expect(fullPulls().length, fullBefore + 1, reason: 'a forced sync must re-read everything');
    expect(deltaPulls(), isEmpty);
  });

  test('a server that can no longer serve the watermark (410) gets a full pull instead of a failed sync', () async {
    await setUpManager();
    await manager.synchronize('u1'); // full; sets the watermark
    server.seed('u1', _entity('late', name: 'arrived').toDatumMap(target: MapTarget.remote));
    server.pokeMetadata('u1');
    final fullBefore = fullPulls().length;
    server.expireFeedsOnce = true;

    final result = await manager.synchronize('u1');

    expect(result.failedCount, 0);
    expect(deltaPulls(), hasLength(1), reason: 'the delta read was attempted and refused');
    expect(fullPulls().length, fullBefore + 1, reason: 'then everything was read again');
    expect((await local.read('late', userId: 'u1'))?.name, 'arrived');

    // The next cycle is incremental again.
    server.pokeMetadata('u1');
    await manager.synchronize('u1');
    expect(deltaPulls(), hasLength(2));
  });

  for (final (label, offset) in [('behind', const Duration(minutes: -20)), ('ahead of', const Duration(minutes: 20))]) {
    test('a server clock 20 minutes $label the device hides no row from a delta pull', () async {
      server.clockOffset = offset;
      final (a, _) = await device();
      final (b, bLocal) = await device();
      await b.synchronize('u1'); // full; stores the watermark
      expect(deltaPulls(), isEmpty);

      // Each row reaches the server after B's last pull.
      for (final id in ['first', 'second']) {
        await a.push(item: _entity(id), userId: 'u1');
        expect((await a.synchronize('u1')).failedCount, 0);

        await b.synchronize('u1');

        expect((await bLocal.read(id, userId: 'u1'))?.id, id, reason: 'a row received after the last pull must not be skipped');
        expect(watermarkAge(server.now), justTheOverlap, reason: 'the watermark is on the server clock');
      }
    });
  }

  test('a remote that does not report its clock keeps the device-clock watermark', () async {
    final (b, bLocal) = await device(remote: _ClocklessRemote(server.baseUri));
    await b.synchronize('u1');
    server.seed('u1', _entity('late').toDatumMap(target: MapTarget.remote));

    await b.synchronize('u1');

    expect(watermarkAge(DateTime.now()), justTheOverlap);
    expect(server.requestLog, isNot(contains('GET /time')));
    expect((await bLocal.read('late', userId: 'u1'))?.id, 'late');
  });

  test('detectRemoteDeletions forces full pulls (needs the complete remote id set)', () async {
    await setUpManager(
      config: const DatumConfig<TestEntity>(detectRemoteDeletions: true),
    );
    await manager.synchronize('u1');
    server.pokeMetadata('u1');
    await manager.synchronize('u1');

    expect(deltaPulls(), isEmpty);
  });
}

import 'dart:async';

import 'package:datum/datum.dart';
import 'package:test/test.dart';

import 'conformance_entity.dart';
import 'http_remote_adapter.dart';
import 'local_sync_server.dart';

/// The user the isolate-sync checks write as.
const isolateSyncUser = 'u1';

/// An always-online connectivity checker without state, so `Isolate.run`
/// can copy it (`DatumConfig.useIsolateSync` copies every collaborator).
class AlwaysOnline implements DatumConnectivityChecker {
  const AlwaysOnline();

  @override
  Future<bool> get isConnected async => true;

  @override
  Stream<bool> get onStatusChange => const Stream.empty();
}

/// An initialized manager for [local] over real HTTP against [server]; with
/// [useIsolateSync] its sync cycles run on a background isolate.
Future<DatumManager<ConformanceEntity>> isolateSyncManager(LocalAdapter<ConformanceEntity> local, LocalSyncServer server, {bool useIsolateSync = true}) async {
  final manager = DatumManager<ConformanceEntity>(
    localAdapter: local,
    remoteAdapter: HttpRemoteAdapter<ConformanceEntity>(baseUri: server.baseUri, fromMap: ConformanceEntity.fromMap),
    connectivity: const AlwaysOnline(),
    datumConfig: DatumConfig<ConformanceEntity>(enableLogging: false, useIsolateSync: useIsolateSync),
  );
  await manager.initialize();
  return manager;
}

ConformanceEntity _row(String id) => ConformanceEntity.make(id, userId: isolateSyncUser);

/// Checks what `useIsolateSync` does today with an adapter that cannot be
/// copied: the sync throws naming [culprit], nothing is uploaded or lost.
Future<void> expectIsolateSyncRefused(DatumManager<ConformanceEntity> manager, LocalSyncServer server, {required String culprit}) async {
  final events = <DatumSyncEvent<ConformanceEntity>>[];
  final listening = manager.eventStream.listen(events.add);
  for (final id in const ['a', 'b', 'c']) {
    await manager.push(item: _row(id), userId: isolateSyncUser);
  }
  await manager.push(item: (await manager.read('b', userId: isolateSyncUser))!.copyWith(name: 'edited'), userId: isolateSyncUser);
  await manager.delete(id: 'c', userId: isolateSyncUser);
  final queued = await manager.getPendingCount(isolateSyncUser);
  final requests = server.requestLog.length;

  await expectLater(
    manager.synchronize(isolateSyncUser),
    throwsA(isA<ArgumentError>().having((e) => '${e.message}', 'message', allOf(contains('Illegal argument in isolate message'), contains(culprit)))),
  );
  await Future<void>.delayed(Duration.zero);
  await listening.cancel();

  expect(server.requestLog, hasLength(requests), reason: 'nothing was sent');
  expect(await manager.getPendingCount(isolateSyncUser), queued, reason: 'the queue is intact');
  // Today only the caller learns of it: no event, and the status stays idle.
  expect(events.where((e) => e is DatumSyncStartedEvent || e is DatumSyncErrorEvent), isEmpty);
  expect(manager.currentStatus.status, DatumSyncStatus.idle);

  // The same store syncs once the cycle runs on the calling isolate.
  final inline = await isolateSyncManager(manager.localAdapter, server, useIsolateSync: false);
  addTearDown(inline.dispose);
  final result = await inline.synchronize(isolateSyncUser);
  expect(result.failedCount, 0);
  expect(result.syncedCount, queued);
  expect(await inline.getPendingCount(isolateSyncUser), 0);
  expect(server.storage[isolateSyncUser]!.keys, unorderedEquals(['a', 'b']));
  expect(server.storage[isolateSyncUser]!['b']!['name'], 'edited');
}

/// What the calling isolate saw of the cycle run by [syncWithWritesDuring].
typedef InterleavedSync = ({
  DatumSyncResult<ConformanceEntity> result,

  /// Operations queued before the cycle started.
  int queuedBefore,

  /// The longest time this isolate's event loop did not run a 1 ms timer.
  Duration longestStall,

  /// Every value `statusSignal` took, starting with the one before the cycle.
  List<DatumSyncStatus> statuses,
});

/// Syncs a queue of creates (`new-i`), two edits (`edit-i`) and two deletes
/// (`gone-i`) while the calling isolate writes `late-i` rows: half once the
/// cycle is under way, half after its first upload. [server] also has
/// `pull-i` rows new to this device. Checks that the cycle is announced here
/// and that [server] ends up with everything queued before it.
Future<InterleavedSync> syncWithWritesDuring(
  DatumManager<ConformanceEntity> manager,
  LocalSyncServer server, {
  required int newRows,
  required int pulledRows,
  required int lateRows,
}) async {
  // Both sides hold these, so an edit goes out as an update, not a create.
  for (final id in const ['edit-0', 'edit-1', 'gone-0', 'gone-1']) {
    final shared = _row(id);
    server.seed(isolateSyncUser, shared.toDatumMap());
    await manager.localAdapter.create(shared);
  }
  for (var i = 0; i < pulledRows; i++) {
    server.seed(isolateSyncUser, _row('pull-$i').toDatumMap());
  }
  for (var i = 0; i < newRows; i++) {
    await manager.push(item: _row('new-$i'), userId: isolateSyncUser);
  }
  for (final id in const ['edit-0', 'edit-1']) {
    await manager.push(item: (await manager.read(id, userId: isolateSyncUser))!.copyWith(name: 'edited'), userId: isolateSyncUser);
  }
  for (final id in const ['gone-0', 'gone-1']) {
    await manager.delete(id: id, userId: isolateSyncUser);
  }
  final queuedBefore = await manager.getPendingCount(isolateSyncUser);

  final statuses = <DatumSyncStatus>[];
  final unsubscribe = manager.statusSignal.subscribe((snapshot) => statuses.add(snapshot.status));
  var started = 0;
  var completed = 0;
  final listening = [manager.onSyncStarted.listen((_) => started++), manager.onSyncCompleted.listen((_) => completed++)];

  final clock = Stopwatch()..start();
  var lastTick = Duration.zero;
  var longestStall = Duration.zero;
  void tick([Timer? _]) {
    final now = clock.elapsed;
    if (now - lastTick > longestStall) longestStall = now - lastTick;
    lastTick = now;
  }

  final ticker = Timer.periodic(const Duration(milliseconds: 1), tick);

  // Slow answers keep the cycle running long enough to write during it.
  server.latency = const Duration(milliseconds: 5);
  final requests = server.requestLog.length;
  var running = true;
  final cycle = manager.synchronize(isolateSyncUser).whenComplete(() => running = false);
  Future<void> writeLateRowsAfter(bool Function(String request) seen, int from, int to) async {
    while (running && !server.requestLog.skip(requests).any(seen)) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    for (var i = from; i < to; i++) {
      await manager.push(item: _row('late-$i'), userId: isolateSyncUser);
    }
  }

  await writeLateRowsAfter((_) => true, 0, lateRows ~/ 2);
  // An upload shows the push has read the queue: these rows are too late for it.
  await writeLateRowsAfter((request) => request == 'POST /entities', lateRows ~/ 2, lateRows);
  expect(running, isTrue, reason: 'the late rows must be written while the cycle runs');
  final result = await cycle;
  tick();
  ticker.cancel();
  server.latency = Duration.zero;
  await Future<void>.delayed(Duration.zero);
  unsubscribe();
  for (final subscription in listening) {
    await subscription.cancel();
  }

  expect((started, completed), (1, 1), reason: 'the cycle is announced on the calling isolate');
  final stored = server.storage[isolateSyncUser]!;
  expect(stored.keys, containsAll([for (var i = 0; i < newRows; i++) 'new-$i', for (var i = 0; i < pulledRows; i++) 'pull-$i']));
  expect([stored['edit-0']!['name'], stored['edit-1']!['name']], ['edited', 'edited']);
  expect(stored.keys, isNot(anyOf(contains('gone-0'), contains('gone-1'))));

  return (result: result, queuedBefore: queuedBefore, longestStall: longestStall, statuses: statuses);
}

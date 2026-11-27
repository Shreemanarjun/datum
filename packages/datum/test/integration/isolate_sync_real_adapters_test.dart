@TestOn('vm')
library;

import 'package:datum/datum.dart';
import 'package:datum_test/datum_test.dart';
import 'package:test/test.dart';

/// An in-memory adapter the manager does not listen to: a listened change
/// stream cannot be sent to an isolate.
class _SendableMemoryAdapter extends InMemoryLocalAdapter<ConformanceEntity> {
  _SendableMemoryAdapter() : super(fromMap: ConformanceEntity.fromMap);

  @override
  Stream<DatumChangeDetail<ConformanceEntity>>? changeStream() => null;
}

/// `useIsolateSync` over real sockets. `Isolate.run` copies the adapters:
/// none is proxied, so each must be sendable and reach the same storage.
void main() {
  late LocalSyncServer server;

  setUp(() async {
    server = LocalSyncServer();
    await server.start();
  });

  tearDown(() => server.stop());

  Future<DatumManager<ConformanceEntity>> device(LocalAdapter<ConformanceEntity> local, {bool useIsolateSync = true}) async {
    final manager = await isolateSyncManager(local, server, useIsolateSync: useIsolateSync);
    addTearDown(manager.dispose);
    return manager;
  }

  test('an InMemoryLocalAdapter cannot be sent to the sync isolate once the manager listens to its change stream: the sync throws, nothing is uploaded or lost', () async {
    final manager = await device(InMemoryLocalAdapter<ConformanceEntity>(fromMap: ConformanceEntity.fromMap));

    await expectIsolateSyncRefused(manager, server, culprit: "Instance of 'InMemoryLocalAdapter<ConformanceEntity>'");
  });

  test('a remote adapter that has talked to the server from the main isolate cannot be sent while its connection is kept alive', () async {
    final manager = await device(_SendableMemoryAdapter());
    expect(await manager.remoteAdapter.isConnected(), isTrue);

    await expectIsolateSyncRefused(manager, server, culprit: "Instance of 'HttpRemoteAdapter<ConformanceEntity>'");
  });

  test('a sendable in-memory adapter syncs on the isolate over real sockets, but the main isolate keeps its own store: nothing is dequeued or pulled there', () async {
    const newRows = 40;
    const pulledRows = 2000;
    const lateRows = 10;
    final lateIds = [for (var i = 0; i < lateRows; i++) 'late-$i'];

    final inline = await device(InMemoryLocalAdapter<ConformanceEntity>(fromMap: ConformanceEntity.fromMap), useIsolateSync: false);
    final inlineRun = await syncWithWritesDuring(inline, server, newRows: newRows, pulledRows: pulledRows, lateRows: lateRows);
    expect(inlineRun.statuses, contains(DatumSyncStatus.syncing));
    server
      ..storage.clear()
      ..metadata.clear()
      ..requestLog.clear();

    final manager = await device(_SendableMemoryAdapter());
    final run = await syncWithWritesDuring(manager, server, newRows: newRows, pulledRows: pulledRows, lateRows: lateRows);

    // The isolate uploaded its copy of the queue over real sockets.
    expect(run.result.failedCount, 0);
    expect(run.result.syncedCount, run.queuedBefore);
    expect(server.storage[isolateSyncUser]!.keys, isNot(contains(anyOf(lateIds))));
    // Today its writes to the copied store are lost with the isolate: here
    // every uploaded operation is still queued and no pulled row arrived.
    expect(await manager.getPendingCount(isolateSyncUser), run.queuedBefore + lateRows);
    final local = {for (final row in await manager.readAll(userId: isolateSyncUser)) row.id};
    expect(local, containsAll([...lateIds, 'new-0', 'edit-0']));
    expect(local.where((id) => id.startsWith('pull-')), isEmpty);
    // The status stays in the isolate too: `statusSignal` never says `syncing`.
    expect(run.statuses, everyElement(DatumSyncStatus.idle));

    // The next cycle copies the queue again: the late rows reach the server,
    // no row is lost there, and this isolate's queue still never drains.
    final next = await manager.synchronize(isolateSyncUser);
    expect(next.failedCount, 0);
    final stored = server.storage[isolateSyncUser]!;
    expect(stored.keys, containsAll([...lateIds, for (var i = 0; i < newRows; i++) 'new-$i', for (var i = 0; i < pulledRows; i++) 'pull-$i']));
    expect(stored, hasLength(newRows + pulledRows + lateRows + 2));
    expect(await manager.getPendingCount(isolateSyncUser), run.queuedBefore + lateRows);

    // Measured, not a benchmark: the test server answers on this isolate too.
    print('in-memory longest main-isolate stall: inline ${inlineRun.longestStall.inMicroseconds / 1000} ms, isolate ${run.longestStall.inMicroseconds / 1000} ms');
    expect(run.longestStall, lessThan(inlineRun.longestStall + const Duration(milliseconds: 250)));
  });
}

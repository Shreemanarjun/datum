@TestOn('vm')
library;

import 'dart:async';

import 'package:datum/datum.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../harness/http_remote_adapter.dart';
import '../harness/local_sync_server.dart';
import '../mocks/mock_connectivity_checker.dart';
import '../mocks/test_entity.dart';

// Live changes over a real socket: devices read the server's SSE change feed
// while it is cut, loses, repeats, delays and reorders events.

const _user = 'u1';

MockConnectivityChecker _connected() {
  final c = MockConnectivityChecker();
  when(() => c.isConnected).thenAnswer((_) async => true);
  when(() => c.onStatusChange).thenAnswer((_) => const Stream<bool>.empty());
  return c;
}

/// One clock for all devices: every edit is later than the one before it,
/// so "last write" means the same thing on every run.
final _t0 = DateTime.now();
int _ticks = 0;
DateTime _stamp() => _t0.add(Duration(milliseconds: ++_ticks));

/// Waits until [condition] holds. The engine applies live changes on its own
/// schedule, so a test waits for the state it expects instead of sleeping.
Future<void> _until(FutureOr<bool> Function() condition, String what) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!await condition()) {
    if (DateTime.now().isAfter(deadline)) fail('timed out waiting for $what');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// One device, and what its app was told.
class _Device {
  _Device(this.name, this.manager, InMemoryLocalAdapter<TestEntity> local) {
    _subscriptions = [
      manager.onLiveChangesApplied.listen((e) => live.add(e.count)),
      manager.onConflict.listen((e) => conflicts.add(e.remoteData?.name ?? '')),
      manager.onSyncCompleted.listen((_) => cycles++),
      local.changeStream()!.listen((c) => writes.add('${c.entityId}@${c.type == DatumOperationType.delete ? 'deleted' : c.data?.version}')),
    ];
  }

  final String name;
  final DatumManager<TestEntity> manager;

  /// Rows in each `LiveChangesAppliedEvent`.
  final live = <int>[];

  /// The remote row's name in each conflict reported.
  final conflicts = <String>[];

  /// Every write to the local store, as `id@version`.
  final writes = <String>[];

  /// Sync cycles completed.
  int cycles = 0;
  late final List<StreamSubscription<void>> _subscriptions;

  /// Rows received live so far.
  int get received => live.fold(0, (total, count) => total + count);

  /// Creates the row, or edits it (next version). Not synced.
  Future<void> put(String id, String name) async {
    final current = await manager.read(id, userId: _user);
    final next = current == null ? TestEntity.create(id, _user, name).copyWith(modifiedAt: _stamp()) : current.copyWith(name: name, version: current.version + 1, modifiedAt: _stamp());
    await manager.push(item: next, userId: _user);
  }

  Future<DatumSyncResult<TestEntity>> sync() => manager.synchronize(_user);
  Future<int> pending() => manager.getPendingCount(_user);

  /// id -> `name@version` of every row on the device.
  Future<Map<String, String>> rows() async => {for (final e in await manager.readAll(userId: _user)) e.id: '${e.name}@${e.version}'};

  Future<void> dispose() async {
    for (final subscription in _subscriptions) {
      await subscription.cancel();
    }
    await manager.dispose();
  }
}

// Scenarios: sync.live.http (packages/datum/doc/SYNC_SCENARIOS.md)
void main() {
  late LocalSyncServer server;
  final devices = <_Device>[];

  /// [count] devices (A, B, C) whose feeds are connected. C pulls by cursor,
  /// from the path its feed is on; A and B pull by timestamp.
  Future<List<_Device>> fleet(int count, {DatumConflictResolver<TestEntity>? resolver}) async {
    for (var i = 0; i < count; i++) {
      final local = InMemoryLocalAdapter<TestEntity>(fromMap: TestEntity.fromJson);
      final manager = DatumManager<TestEntity>(
        localAdapter: local,
        remoteAdapter: (i == 2 ? CursorHttpRemoteAdapter<TestEntity>.new : HttpRemoteAdapter<TestEntity>.new)(baseUri: server.baseUri, fromMap: TestEntity.fromJson, liveChanges: true, liveChangesUserId: _user),
        connectivity: _connected(),
        // Hard deletes: the feed's delete events are part of what these tests follow.
        datumConfig: DatumConfig<TestEntity>(enableLogging: false, defaultConflictResolver: resolver, remoteEventDebounceTime: const Duration(milliseconds: 10), deleteBehavior: DeleteBehavior.hardDelete),
      );
      await manager.initialize();
      devices.add(_Device('ABC'[i], manager, local));
    }
    await _until(() => server.openFeeds == count, '$count feeds to connect');
    return devices;
  }

  /// id -> `name@version` of every row on the server.
  Map<String, String> onServer() => {for (final row in (server.storage[_user] ?? {}).values) row['id'] as String: '${row['name']}@${row['version']}'};

  /// Every device has exactly the server's rows and nothing left to upload.
  Future<void> expectAllEqualServer(String when) async {
    for (final d in devices) {
      expect(await d.rows(), onServer(), reason: '$when: device ${d.name} against the server');
      expect(await d.pending(), 0, reason: '$when: device ${d.name} has nothing left to upload');
    }
  }

  setUp(() async {
    server = LocalSyncServer();
    await server.start();
  });

  tearDown(() async {
    for (final d in devices) {
      await d.dispose();
    }
    devices.clear();
    await server.stop();
  });

  test('a change synced by one device is saved on the others without a sync, reported there with its row count, and not reported to its author', () async {
    final [a, b, c] = await fleet(3);

    // A creates a row and syncs. B and C get it over their feed.
    await a.put('x', 'made on A');
    final uploaded = await a.sync();
    expect((uploaded.syncedCount, uploaded.failedCount), (1, 0));
    await _until(() => b.live.isNotEmpty && c.live.isNotEmpty, 'B and C to receive the row');
    for (final d in [b, c]) {
      expect(d.live, [1], reason: '${d.name}: one event, one row');
      expect(await d.rows(), {'x': 'made on A@1'}, reason: d.name);
      expect(d.writes, ['x@1'], reason: '${d.name}: saved once');
      expect(d.cycles, 0, reason: '${d.name} did not sync');
      expect(await d.manager.getLastSyncResult(_user), isNull, reason: '${d.name}: receiving a change is not a sync');
      expect(await d.pending(), 0, reason: '${d.name}: a received change is not queued for upload');
      expect(d.conflicts, isEmpty, reason: d.name);
    }

    // B edits the row. A's feed returned A its own row first, then B's edit:
    // only the edit is a received change.
    await b.put('x', 'edited on B');
    await b.sync();
    await _until(() => a.live.isNotEmpty && c.live.length == 2, 'A and C to receive the edit');
    expect(a.live, [1], reason: 'the echo of its own row was not reported');
    expect(c.live, [1, 1]);
    expect(a.writes, ['x@1', 'x@2'], reason: 'the echo was not saved again');
    expect(await a.rows(), {'x': 'edited on B@2'});
    expect(await c.rows(), {'x': 'edited on B@2'});

    // Three rows uploaded by one sync, and a row of another user in between:
    // the count is of rows, and a feed carries its own user's rows only.
    for (final id in ['c1', 'c2', 'c3']) {
      await c.put(id, 'made on C');
    }
    server.seed('someone-else', TestEntity.create('theirs', 'someone-else', 'not for u1').toDatumMap(target: MapTarget.remote));
    expect((await c.sync()).syncedCount, 3);
    await _until(() => a.received == 4 && b.received == 4, 'A and B to receive three rows');
    expect(await a.rows(), {'x': 'edited on B@2', 'c1': 'made on C@1', 'c2': 'made on C@1', 'c3': 'made on C@1'});
    expect(await b.rows(), await a.rows());

    // A deletes the row: it disappears on B and C.
    await a.manager.delete(id: 'x', userId: _user);
    await a.sync();
    await _until(() => b.received == 5 && c.received == 3, 'B and C to receive the delete');
    expect((await b.rows()).keys, unorderedEquals(['c1', 'c2', 'c3']));
    expect((await c.rows()).keys, unorderedEquals(['c1', 'c2', 'c3']));

    // One more write from elsewhere. Each feed delivers in order, so once it
    // is here, every echo before it has been dealt with.
    server.seed(_user, TestEntity.create('last', _user, 'made elsewhere').toDatumMap(target: MapTarget.remote));
    await _until(() => a.received == 5 && b.received == 6 && c.received == 4, 'everyone to receive the last row');
    expect((a.received, b.received, c.received), (5, 6, 4), reason: 'changes made by the others, never their own');
    expect(a.writes, ['x@1', 'x@2', 'c1@1', 'c2@1', 'c3@1', 'x@deleted', 'last@1'], reason: 'A: every change saved once');
    expect(b.writes, ['x@1', 'x@2', 'c1@1', 'c2@1', 'c3@1', 'x@deleted', 'last@1'], reason: 'B: every change saved once');
    expect(c.writes, ['x@1', 'x@2', 'c1@1', 'c2@1', 'c3@1', 'x@deleted', 'last@1'], reason: 'C: every change saved once');
    for (final d in devices) {
      expect(await d.manager.readAll(userId: 'someone-else'), isEmpty, reason: '${d.name}: another user\'s row was not sent to it');
      expect(d.conflicts, isEmpty, reason: d.name);
    }
    expect((a.cycles, b.cycles, c.cycles), (2, 1, 1), reason: 'nobody synced to receive anything');
    await expectAllEqualServer('at the end');
  });

  test('a device whose feed drops reconnects by itself, and what it missed comes with its next sync, saved once and without a conflict', () async {
    final [a, b] = await fleet(2);
    await a.put('x', 'before');
    await a.sync();
    await _until(() => b.received == 1, 'B to receive the first row');

    // Every feed connection is cut, and the server refuses new ones.
    server
      ..failMatcher = ((method, path) => path == '/changes')
      ..remainingFailures = 1000;
    final from = server.requestLog.length;
    int attempts() => server.requestLog.skip(from).where((r) => r == 'GET /changes').length;
    final down = Stopwatch()..start();
    server.severFeeds();
    expect(server.openFeeds, 0);

    // What A does meanwhile reaches the server, and nobody else.
    await a.put('x', 'edited while B was cut off');
    await a.put('missed', 'made while B was cut off');
    expect((await a.sync()).failedCount, 0);

    // Each device tries again after 50, 100 and 200 ms: three tries each
    // cannot take less than 350 ms.
    await _until(() => attempts() >= 6, 'both devices to try three times');
    expect(down.elapsed, greaterThan(const Duration(milliseconds: 300)), reason: 'a refused device waits longer each time');
    expect(server.openFeeds, 0);
    expect(await b.rows(), {'x': 'before@1'}, reason: 'nothing reached B');

    // The server accepts connections again: both feeds come back unasked.
    server.remainingFailures = 0;
    await _until(() => server.openFeeds == 2, 'both feeds to reconnect');
    expect(b.cycles, 0, reason: 'reconnecting is not a sync');

    // Later changes arrive again. What happened in between is not replayed.
    await a.put('later', 'made after the reconnect');
    await a.sync();
    await _until(() => b.received == 2, 'B to receive the later row');
    expect(await b.rows(), {'x': 'before@1', 'later': 'made after the reconnect@1'});

    // B's next sync brings the rest.
    final caughtUp = await b.sync();
    expect((caughtUp.failedCount, caughtUp.conflictsResolved), (0, 0));
    expect(await b.rows(), {'x': 'edited while B was cut off@2', 'missed': 'made while B was cut off@1', 'later': 'made after the reconnect@1'});
    expect(b.writes, unorderedEquals(['x@1', 'later@1', 'x@2', 'missed@1']), reason: 'each row saved once: the sync did not save the live row again');
    expect(b.conflicts, isEmpty);
    expect(b.received, 2, reason: 'rows that came with the sync are not live changes');

    // And the feed is still there afterwards.
    await a.manager.delete(id: 'missed', userId: _user);
    await a.sync();
    await _until(() => b.received == 3, 'B to receive the delete');
    expect(await b.rows(), await a.rows());
    await expectAllEqualServer('at the end');
  });

  test('an event delivered a second time, or after a newer one of the same row, changes nothing and is not reported', () async {
    final [a, b] = await fleet(2);
    // The server sends one event every 60 ms: a repeated or late event
    // arrives after the device has dealt with the one before it.
    server.feedLatency = const Duration(milliseconds: 60);
    await a.put('x', 'v1');
    await a.sync();
    await _until(() => b.received == 1, 'B to receive v1');

    // v2 is delivered twice. The row made after it arrives behind the repeat.
    server.duplicateNextFeedEvents = 1;
    await a.put('x', 'v2');
    await a.sync();
    await a.put('after', 'made after the repeat');
    await a.sync();
    await _until(() async => (await b.rows()).containsKey('after'), 'B to receive the row behind the repeat');
    expect(server.duplicateNextFeedEvents, 0);
    expect(b.live, [1, 1, 1], reason: 'v1, v2 and the row after it: the repeat is not a change');
    expect(b.writes, ['x@1', 'x@2', 'after@1']);
    expect(await b.rows(), {'x': 'v2@2', 'after': 'made after the repeat@1'});

    // v3 is held back until v4 has been sent, so it arrives late.
    server.swapNextFeedEvents = true;
    await a.put('x', 'v3');
    await a.sync();
    await a.put('x', 'v4');
    await a.sync();
    await a.put('after', 'made after the late event');
    await a.sync();
    await _until(() async => (await b.rows())['after'] == 'made after the late event@2', 'B to receive the row behind the late event');
    expect(server.swapNextFeedEvents, isFalse);
    expect(b.live, [1, 1, 1, 1, 1], reason: 'v4 and the row after it: v3 came too late to be a change');
    expect(b.writes, ['x@1', 'x@2', 'after@1', 'x@4', 'after@2'], reason: 'v3 was never saved');
    expect(await b.rows(), {'x': 'v4@4', 'after': 'made after the late event@2'});
    expect(b.conflicts, isEmpty);
    expect((b.cycles, await b.pending()), (0, 0));

    // A sync afterwards finds nothing to do.
    await b.sync();
    expect(b.writes, hasLength(5));
    await expectAllEqualServer('at the end');
  });

  test('an older event that arrives together with the newer one does not roll the row back', () async {
    final [a, b] = await fleet(2);
    await a.put('x', 'v1');
    await a.sync();
    await _until(() => b.received == 1, 'B to receive v1');

    // v2 is held back until v3 has been sent: B reads both at once.
    server.swapNextFeedEvents = true;
    await a.put('x', 'v2');
    await a.sync();
    await a.put('x', 'v3');
    await a.sync();
    await a.put('after', 'made after the late event');
    await a.sync();
    await _until(() async => (await b.rows()).containsKey('after'), 'B to receive the row behind the late event');
    expect(await b.rows(), {'x': 'v3@3', 'after': 'made after the late event@1'});
    expect(b.writes, ['x@1', 'x@3', 'after@1'], reason: 'v2 was never saved');
    expect(b.received, 3);
  });

  test('an event that arrives twice in one batch is reported once', () async {
    final [a, b] = await fleet(2);
    server.duplicateNextFeedEvents = 1;
    await a.put('x', 'v1');
    await a.sync();
    await a.put('after', 'made after the repeat');
    await a.sync();
    await _until(() async => (await b.rows()).containsKey('after'), 'B to receive the row behind the repeat');
    expect(b.writes, ['x@1', 'after@1']);
    expect(b.received, 2);
  });

  /// B has an unsynced edit of a row when A's edit of it arrives live.
  /// [bLast]: B made its edit after A. [keepsMine]: what B's resolver decides.
  Future<void> competingEdit(DatumConflictResolver<TestEntity> resolver, {required bool bLast, required bool keepsMine}) async {
    final [a, b, c] = await fleet(3, resolver: resolver);
    await a.put('x', 'base');
    await a.sync();
    await _until(() => b.received == 1 && c.received == 1, 'B and C to receive the row');

    if (!bLast) await b.put('x', 'mine');
    await a.put('x', 'theirs');
    if (bLast) await b.put('x', 'mine');
    expect(await b.pending(), 1);
    await a.sync();
    await _until(() => b.conflicts.isNotEmpty && c.received == 2, 'the conflict on B, and C to receive the edit');
    expect(b.conflicts, ['theirs'], reason: 'the resolver was asked once');
    expect(await c.rows(), {'x': 'theirs@2'}, reason: 'C had no edit of its own: it just takes the row');
    expect(c.conflicts, isEmpty);
    if (keepsMine) {
      expect(await b.rows(), {'x': 'mine@3'}, reason: 'the kept edit is a later version of the row it turned down');
      expect(await b.pending(), 1, reason: 'the edit is still to be uploaded, once');
      expect(b.received, 1, reason: 'a row the resolver turned down is not a received change');
    } else {
      await _until(() => b.received == 2, 'B to report the row it took');
      expect(await b.rows(), {'x': 'theirs@2'});
      expect(await b.pending(), 0, reason: 'the losing edit is not uploaded later');
    }

    // B syncs. Its edit, if kept, reaches the others over their feeds.
    final result = await b.sync();
    expect((result.failedCount, result.syncedCount), (0, keepsMine ? 1 : 0));
    final winner = keepsMine ? 'mine@3' : 'theirs@2';
    expect(onServer(), {'x': winner});
    await _until(() async => (await a.rows())['x'] == winner && (await c.rows())['x'] == winner, 'A and C to have the row that won');
    await expectAllEqualServer('after B synced');
    expect(b.conflicts, ['theirs'], reason: 'the sync did not report the same conflict again');
    // B's edit went up one version above A's: the devices that hold A's
    // just take it.
    for (final d in [a, c]) {
      expect(d.conflicts, isEmpty, reason: d.name);
    }

    // Nothing keeps being rewritten: another sync on every device uploads
    // nothing, saves nothing and reports nothing.
    final stored = server.changeSeq;
    final before = [for (final d in devices) (d.writes.length, d.received, d.conflicts.length)];
    for (final d in devices) {
      expect((await d.sync()).failedCount, 0, reason: d.name);
    }
    expect(server.changeSeq, stored, reason: 'no device uploaded anything more');
    expect([for (final d in devices) (d.writes.length, d.received, d.conflicts.length)], before);
    await expectAllEqualServer('after one more sync each');
  }

  test('a live change to a row with an unsynced edit goes to the resolver: remote priority takes it and drops the edit', () => competingEdit(RemotePriorityResolver<TestEntity>(), bLast: true, keepsMine: false));
  test('a live change to a row with an unsynced edit goes to the resolver: last write wins takes a newer remote edit', () => competingEdit(LastWriteWinsResolver<TestEntity>(), bLast: false, keepsMine: false));
  test('a live change to a row with an unsynced edit goes to the resolver: last write wins keeps a newer local edit and the next sync uploads it', () => competingEdit(LastWriteWinsResolver<TestEntity>(), bLast: true, keepsMine: true));

  test('an edit this device has already overruled, arriving late over the feed, is not uploaded again over a newer row', () async {
    final [a, b, c] = await fleet(3);
    await a.put('x', 'base');
    await a.sync();
    await _until(() => b.received == 1 && c.received == 1, 'B and C to receive the row');

    // All three edit the row at once. C's edit is the last.
    await a.put('x', 'A');
    await b.put('x', 'B');
    await c.put('x', 'C');
    // A uploads; the feed holds that event back until B has uploaded too.
    server.swapNextFeedEvents = true;
    await a.sync();
    await b.sync();
    expect(b.conflicts, ['A'], reason: 'B met A\'s edit in its pull and kept its own');
    expect(onServer(), {'x': 'B@3'});
    // The feed now delivers A's edit, behind B's upload. One more row goes
    // behind both: once it is here, B has met A's edit a second time.
    server.seed(_user, TestEntity.create('after', _user, 'made after the late event').toDatumMap(target: MapTarget.remote));
    await _until(() async => (await b.rows()).containsKey('after'), 'B to receive the row behind the late event');

    await c.sync();
    expect(onServer()['x'], 'B@3', reason: 'C met B\'s row, a later version than its own edit, and took it');
    await b.sync();
    expect(onServer()['x'], 'B@3', reason: 'B had nothing of its own left to upload');
    expect(await b.rows(), onServer());
  });

  /// Three devices take turns for four rounds (catch up, edit an own row and
  /// the shared one, upload) with [fault] injected before every turn.
  Future<void> burst(void Function() fault) async {
    final [a, b, c] = await fleet(3);
    for (var round = 0; round < 4; round++) {
      // A feed that was cut is back before the next round.
      await _until(() => server.openFeeds == 3, 'the feeds to be connected');
      // A different device starts each round.
      for (final d in [a, b, c, a, b].skip(round % 3).take(3)) {
        fault();
        expect((await d.sync()).failedCount, 0, reason: 'round $round, device ${d.name} catching up');
        await d.put('own-${d.name}', '${d.name} round $round');
        await d.put('shared', '${d.name} round $round');
        expect((await d.sync()).syncedCount, 2, reason: 'round $round, device ${d.name} uploading');
      }
    }
    for (final d in [a, b, c]) {
      expect((await d.sync()).failedCount, 0, reason: 'last sync, device ${d.name}');
    }
    expect(onServer(), {'own-A': 'A round 3@4', 'own-B': 'B round 3@4', 'own-C': 'C round 3@4', 'shared': 'C round 3@12'});
    await expectAllEqualServer('after one sync each');

    // The feed may still hold events: a last row from elsewhere goes behind
    // them, so once it is here they are too.
    server
      ..dropNextFeedEvents = 0
      ..duplicateNextFeedEvents = 0
      ..swapNextFeedEvents = false;
    await _until(() => server.openFeeds == 3, 'the feeds to be connected');
    server.seed(_user, TestEntity.create('last', _user, 'made elsewhere').toDatumMap(target: MapTarget.remote));
    await _until(() async => [for (final d in devices) await d.rows()].every((rows) => rows.containsKey('last')), 'every device to receive the last row');
    await expectAllEqualServer('once the feed has delivered everything');
    for (final d in devices) {
      expect(d.cycles, 9, reason: '${d.name} did not sync again');
      expect(d.conflicts, isEmpty, reason: '${d.name}: every edit was made on the latest row, so nothing the feed did is a conflict');
    }
  }

  var turns = 0;
  <String, void Function()>{
    'three devices editing while their feeds are cut again and again end identical after one sync each': () {
      // Once a round, after the first device's turn: its changes get through.
      if (turns++ % 3 == 1) server.severFeeds();
    },
    'three devices editing while the feed loses events end identical after one sync each': () => server.dropNextFeedEvents = 1,
    'three devices editing while the feed repeats events end identical after one sync each': () => server.duplicateNextFeedEvents = 1,
    'three devices editing while the feed delivers late end identical after one sync each': () => server.feedLatency = const Duration(milliseconds: 5),
    'three devices editing while the feed delivers out of order end identical after one sync each': () => server.swapNextFeedEvents = true,
  }.forEach((name, fault) => test(name, () => burst(fault)));
}

import 'package:datum/datum.dart';
import 'package:test/test.dart';

import 'conformance_entity.dart';
import 'in_memory_remote_adapter.dart';
import 'sync_stack_conformance.dart';

const _user = 'u1';
const _id = 'x';
const _seedName = 'x-v1';

/// What [shownName] gives a deleted or absent row.
final _gone = shownName(null);

/// Edits are stamped in the past, one second apart: a later edit is the later
/// write, and a delete (stamped now by the engine) is later than any edit.
final _epoch = DateTime.utc(2025);

/// Rounds of "both devices sync" a fleet may take to come to rest.
const _maxRounds = 8;

/// Device A's three actions, then device B's.
const _actions = ['A edits', 'A deletes', 'A syncs', 'B edits', 'B deletes', 'B syncs'];

typedef _Config = ({
  String label,
  DatumConflictResolver<ConformanceEntity> Function() resolver,
  SyncDirection direction,
  bool guarded,
});

// Local priority on both devices is documented not to converge: left out.
final _configs = <_Config>[
  for (final (policy, resolver) in <(String, DatumConflictResolver<ConformanceEntity> Function())>[
    ('last write wins', LastWriteWinsResolver<ConformanceEntity>.new),
    ('remote priority', RemotePriorityResolver<ConformanceEntity>.new),
    ('merge', mergingResolver),
  ])
    for (final direction in [SyncDirection.pullThenPush, SyncDirection.pushThenPull])
      for (final guarded in [false, true])
        (label: '$policy, ${direction.name}, remote ${guarded ? 'guards writes' : 'accepts every write'}', resolver: resolver, direction: direction, guarded: guarded),
];

typedef _Device = ({String name, DatumManager<ConformanceEntity> manager, LocalAdapter<ConformanceEntity> local, TestConnectivityChecker connectivity});

/// A device with something unsynced starts a sync and the remote row is no
/// longer the one it last saw.
typedef _Meeting = ({String device, String mine, String theirs, int conflictsBefore});

/// Runs the Datum **exhaustive interleaving suite**: two devices, one row,
/// and EVERY sequence of up to [maxActions] actions, an action being one
/// device editing the row, deleting it or syncing. Each sequence runs twice:
/// with the row in sync on both devices, and with no row yet (the first edit
/// creates it). Then the devices sync in turn until nothing changes, and:
///
/// 1. both devices and the remote show the same thing;
/// 2. nothing is queued, and another round of syncs writes nothing;
/// 3. wherever an unsynced change met a row the other device had changed to
///    something else, a conflict was reported from then on, except where the
///    contract says the last upload wins: a remote that accepts every write,
///    rows without vector clocks, devices that upload before they look;
/// 4. what is shown was written by a device (or merges such values) and was
///    not replaced by a device that showed it.
///
/// One test per resolver policy, sync direction and kind of in-memory remote
/// (12 in all). 6 actions make 1,554 sequences of up to 4, and 9,330 of up to
/// 5. A sequence that deletes a row the device does not have is not counted:
/// the engine ignores that delete, so it is the shorter sequence without it.
///
/// ```dart
/// runInterleavingExhaustiveTests(
///   name: 'InMemoryLocal',
///   createLocal: () async =>
///       InMemoryLocalAdapter(fromMap: ConformanceEntity.fromMap)..initialize(),
/// );
/// ```
// Scenarios: sync.exhaustive (packages/datum/doc/SYNC_SCENARIOS.md)
void runInterleavingExhaustiveTests({
  required String name,
  required Future<LocalAdapter<ConformanceEntity>> Function() createLocal,
  int maxActions = 4,
}) {
  group('$name exhaustive interleavings', () {
    for (final config in _configs) {
      test('two devices agree after every order of up to $maxActions edits, deletes and syncs: ${config.label}', () async {
        var ran = 0, covered = 0;
        for (final seeded in [true, false]) {
          for (final sequence in _sequences(maxActions)) {
            await _Run(createLocal, config, sequence, seeded: seeded).play() ? ran++ : covered++;
          }
        }
        // ignore: avoid_print
        print('[exhaustive] ${config.label}: $ran sequences ($covered more are a shorter one)');
      });
    }

    // The engine fault this suite found (B edits, B syncs, B edits, A edits): A's edit won the conflict and
    // replaced B's first edit at the same version, then B's second edit replaced A's unnoticed.
    test(
      'an unsynced edit made from a row that was since replaced at the same version is reported as a conflict',
      () => _Run(createLocal, _configs.first, [3, 5, 3, 0], seeded: true).play(),
    );
  });
}

/// Every sequence of 1 to [max] actions, as indexes into [_actions].
Iterable<List<int>> _sequences(int max) sync* {
  var longest = <List<int>>[[]];
  for (var length = 1; length <= max; length++) {
    longest = [
      for (final sequence in longest)
        for (var action = 0; action < _actions.length; action++) [...sequence, action],
    ];
    yield* longest;
  }
}

/// One sequence on a fresh fleet.
class _Run {
  _Run(this.createLocal, this.config, this.sequence, {required this.seeded});

  final Future<LocalAdapter<ConformanceEntity>> Function() createLocal;
  final _Config config;
  final List<int> sequence;
  final bool seeded;

  final backend = InMemoryRemoteBackend();
  final devices = <_Device>[];

  /// The remote row each device saw at the end of its last sync.
  final seen = <String, ConformanceEntity?>{};
  final meetings = <_Meeting>[];

  /// How many of the first [meetings] the contract lets pass unreported.
  var excused = 0;

  /// Every value written, and the ones the device showing them then replaced.
  final written = <String>{};
  final replaced = <String>{};
  var edits = 0, conflicts = 0, localWrites = 0;

  ConformanceEntity? get _remote => switch (backend.rows[_user]?[_id]) {
    final map? => ConformanceEntity.fromMap(map),
    null => null,
  };

  Future<ConformanceEntity?> _local(_Device d) => d.local.read(_id, userId: _user);

  /// False when the sequence is the same as a shorter one (see [_act]).
  Future<bool> play() async {
    try {
      for (final name in ['A', 'B']) {
        devices.add(await _boot(name));
      }
      if (seeded) await _seed();
      for (final action in sequence) {
        if (!await _act(devices[action ~/ 3], action % 3)) return false;
      }
      await _settle();
      await _checkInvariants();
      return true;
    } on TestFailure {
      rethrow;
    } on Object catch (e, stack) {
      await _fail('threw $e\n$stack');
    } finally {
      for (final d in devices) {
        await d.manager.dispose();
        await d.connectivity.dispose();
      }
    }
  }

  Future<_Device> _boot(String name) async {
    final local = await createLocal();
    final remote = config.guarded
        ? GuardedInMemoryRemoteAdapter<ConformanceEntity>(backend: backend, fromMap: ConformanceEntity.fromMap)
        : InMemoryRemoteAdapter<ConformanceEntity>(backend: backend, fromMap: ConformanceEntity.fromMap);
    final connectivity = TestConnectivityChecker();
    final manager = DatumManager<ConformanceEntity>(
      localAdapter: local,
      remoteAdapter: remote,
      connectivity: connectivity,
      datumConfig: DatumConfig<ConformanceEntity>(
        enableLogging: false,
        deleteBehavior: DeleteBehavior.softDelete,
        defaultConflictResolver: config.resolver(),
        defaultSyncDirection: config.direction,
      ),
    );
    await manager.initialize();
    manager.onConflict.listen((_) => conflicts++);
    manager.onDataChange.listen((_) => localWrites++);
    return (name: name, manager: manager, local: local, connectivity: connectivity);
  }

  Future<void> _seed() async {
    await devices.first.manager.push(item: ConformanceEntity.make(_id, userId: _user, name: _seedName, modifiedAt: _epoch), userId: _user);
    for (final d in devices) {
      await _sync(d);
    }
  }

  /// False when the action did nothing: a delete of a row the device does
  /// not have, which the engine ignores.
  Future<bool> _act(_Device d, int kind) async {
    final before = await _local(d);
    switch (kind) {
      case 0:
        final name = '${d.name.toLowerCase()}${++edits}';
        final at = _epoch.add(Duration(seconds: edits));
        // An edit of a deleted row brings it back.
        final item = before?.copyWith(name: name, isDeleted: false, modifiedAt: at) ?? ConformanceEntity.make(_id, userId: _user, name: name, modifiedAt: at);
        await d.manager.push(item: item, userId: _user);
        _wrote(name, over: before);
      case 1:
        if (!await d.manager.delete(id: _id, userId: _user)) return false;
        _wrote(_gone, over: before);
      default:
        await _sync(d);
    }
    return true;
  }

  void _wrote(String value, {required ConformanceEntity? over}) {
    written.add(value);
    // Deletes are not told apart, so "deleted" is never marked as replaced.
    if (shownName(over) != _gone) replaced.add(shownName(over));
  }

  String _print(ConformanceEntity? row) => row == null ? 'absent' : '${shownName(row)} v${row.version} at ${row.modifiedAt.toUtc().toIso8601String()}';

  Future<String> _state() async => [
    for (final d in devices) '${d.name}=${_print(await _local(d))} (${await d.manager.getPendingCount(_user)} queued)',
    'remote=${_print(_remote)}',
  ].join(' | ');

  Future<Never> _fail(String what) async => fail(
    '$what\n'
    '  sequence: ${sequence.map((a) => _actions[a]).join(', ')} (${seeded ? 'row in sync on both devices' : 'no row yet'})\n'
    '  configuration: ${config.label}\n'
    '  final: ${await _state()}; conflicts reported: $conflicts',
  );

  /// Syncs [d], first noting whether an unsynced change of its meets a row
  /// the other device changed: the contract promises a decision there.
  Future<DatumSyncResult<ConformanceEntity>> _sync(_Device d) async {
    // Events of earlier actions arrive on a later turn of the event loop.
    await Future<void>.delayed(Duration.zero);
    final local = await _local(d), remote = _remote, last = seen[d.name];
    final changed = _print(remote) != _print(last);
    final unsynced = await d.manager.getPendingCount(_user) > 0;
    if (changed && unsynced) {
      meetings.add((device: d.name, mine: shownName(local), theirs: shownName(remote), conflictsBefore: conflicts));
    }
    // The documented exception (SYNC_ENGINE_AUDIT.md, "What the remote has to provide", third row): the remote accepts every write, rows have no vector clock and devices upload before they look.
    // A device with nothing unsynced that then finds a row with more edits than its own takes it as an update, so the uploads that crossed before are never noticed.
    final lastUploadWins = !config.guarded && config.direction == SyncDirection.pushThenPull;
    if (lastUploadWins && changed && !unsynced && (remote?.version ?? 0) > (local?.version ?? 0)) excused = meetings.length;

    final result = await d.manager.synchronize(_user);
    seen[d.name] = _remote;
    if (result.failedCount != 0) await _fail('${d.name} failed to sync: ${result.error}');
    return result;
  }

  /// Each device syncs in turn until two full rounds change nothing.
  Future<void> _settle() async {
    var before = await _state();
    for (var round = 0, quiet = 0; quiet < 2; round++) {
      if (round == _maxRounds) await _fail('still changing after $_maxRounds rounds of syncs');
      for (final d in devices) {
        await _sync(d);
      }
      final after = await _state();
      quiet = after == before ? quiet + 1 : 0;
      before = after;
    }
  }

  Future<void> _checkInvariants() async {
    final shown = {for (final d in devices) shownName(await _local(d)), shownName(_remote)};
    if (shown.length != 1) await _fail('the devices and the remote disagree');

    for (final d in devices) {
      if (await d.manager.getPendingCount(_user) != 0) await _fail('${d.name} still has uploads queued');
    }
    await Future<void>.delayed(Duration.zero);
    final writesBefore = localWrites, remoteBefore = _print(_remote);
    var uploads = 0;
    for (final d in devices) {
      uploads += (await _sync(d)).syncedCount;
    }
    await Future<void>.delayed(Duration.zero);
    if (uploads != 0 || localWrites != writesBefore || _print(_remote) != remoteBefore) await _fail('at rest, another round of syncs still writes');

    await _checkNothingLostSilently();
    await _checkProvenance(shown.single);
  }

  /// A meeting of two different values is followed by a conflict report,
  /// unless the contract excuses it.
  Future<void> _checkNothingLostSilently() async {
    for (final m in meetings.skip(excused)) {
      if (m.mine == m.theirs || conflicts > m.conflictsBefore) continue;
      await _fail('${m.device} synced an unsynced "${m.mine}" over "${m.theirs}" from the other device and no conflict was reported');
    }
  }

  /// [shown] joins (when merged) values that were written, and is not one
  /// that the device showing it replaced.
  Future<void> _checkProvenance(String shown) async {
    final ok = written.isEmpty ? shown == (seeded ? _seedName : _gone) : shown.split('+').every(written.contains) && !replaced.contains(shown);
    if (!ok) await _fail('"$shown" is not a value in force: written $written, replaced by the device that showed them $replaced');
  }
}

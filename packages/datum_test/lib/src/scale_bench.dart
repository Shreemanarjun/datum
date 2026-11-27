import 'dart:io';
import 'dart:math' as math;

import 'package:datum/datum.dart';
import 'package:test/test.dart';

import 'bench.dart';
import 'conformance_entity.dart';
import 'in_memory_remote_adapter.dart';
import 'sync_stack_conformance.dart' show TestConnectivityChecker;

const _u1 = 'u1';
const _rowCount = 50000;
const _mb = 1024 * 1024;

/// The data set of the scale benchmarks: 50,000 rows of user `u1`.
List<ConformanceEntity> _rows() => [for (var i = 0; i < _rowCount; i++) ConformanceEntity.make('e$i', userId: _u1, name: 'n$i', value: i)];

/// Loads [_rows] into the empty [local] and returns a manager over it and an
/// in-memory remote holding the same rows, with every [changedEvery]th row
/// edited there (null: none).
Future<DatumManager<ConformanceEntity>> _manager(LocalAdapter<ConformanceEntity> local, {int? changedEvery}) async {
  final rows = _rows();
  await local.createAll(rows);
  final backend = InMemoryRemoteBackend();
  backend.rows[_u1] = {
    for (final (i, row) in rows.indexed) row.id: (changedEvery != null && i % changedEvery == 0 ? row.copyWith(name: 'changed') : row).toDatumMap(target: MapTarget.remote),
  };
  final manager = DatumManager<ConformanceEntity>(
    localAdapter: local,
    remoteAdapter: InMemoryRemoteAdapter<ConformanceEntity>(backend: backend, fromMap: ConformanceEntity.fromMap),
    connectivity: TestConnectivityChecker(),
    datumConfig: const DatumConfig<ConformanceEntity>(enableLogging: false),
  );
  await manager.initialize();
  return manager;
}

/// Throws unless [result] is of a sync that pulled exactly the rows the
/// remote had [changed], and nothing else.
Future<void> _checkSync(DatumManager<ConformanceEntity> manager, DatumSyncResult<ConformanceEntity> result, {required int changed}) async {
  final pulled = (await manager.localAdapter.readAll(userId: _u1)).where((e) => e.name == 'changed').length;
  if (result.failedCount != 0 || pulled != changed || (result.bytesPulledInCycle == 0) != (changed == 0)) {
    throw StateError('the sync pulled $pulled rows (${result.bytesPulledInCycle} bytes), expected $changed; ${result.failedCount} failed');
  }
}

/// Times its argument and records the resident memory when it ends.
typedef _Timed = Future<Duration> Function(Future<void> Function() body);

Future<Duration> _timedSync(LocalAdapter<ConformanceEntity> a, _Timed timed, {int? changedEvery}) async {
  final m = await _manager(a, changedEvery: changedEvery);
  late final DatumSyncResult<ConformanceEntity> result;
  final elapsed = await timed(() async => result = await m.synchronize(_u1));
  await _checkSync(m, result, changed: changedEvery == null ? 0 : _rowCount ~/ changedEvery);
  await m.dispose();
  return elapsed;
}

/// Runs the 50,000-row benchmark of one local adapter: bulk load, `readAll`,
/// first `watchAll` emission (and `watchCount`, with [watchCount]) and a full
/// sync against an in-memory remote. Prints the [runBenchSuite] timing table
/// and a resident-memory table.
///
/// [withAdapter] runs its argument on a fresh, initialized, empty adapter.
Future<void> runScaleBenchSuite(
  String title,
  List<String> args,
  Future<Duration> Function(Future<Duration> Function(LocalAdapter<ConformanceEntity> adapter) body) withAdapter, {
  bool watchCount = false,
}) async {
  Future<Duration> loaded(LocalAdapter<ConformanceEntity> a, _Timed timed, Future<void> Function() read) async {
    await a.createAll(_rows());
    return timed(read);
  }

  final cases = <String, Future<Duration> Function(LocalAdapter<ConformanceEntity> a, _Timed timed)>{
    'createAll 50000': (a, timed) {
      final rows = _rows();
      return timed(() => a.createAll(rows));
    },
    'readAll(u1), 50000 rows': (a, timed) => loaded(a, timed, () => a.readAll(userId: _u1)),
    'watchAll(u1) first emission, 50000 rows': (a, timed) => loaded(a, timed, () => a.watchAll(userId: _u1)!.first),
    if (watchCount) 'watchCount(u1) first emission, 50000 rows': (a, timed) => loaded(a, timed, () => a.watchCount(userId: _u1)!.first),
    'synchronize, 50000 rows, nothing to transfer': _timedSync,
    'synchronize, 50000 rows, 1% changed remotely': (a, timed) => _timedSync(a, timed, changedEvery: 100),
  };
  final rss = <String, ({int current, int peak})>{};
  await runBenchSuite(title, args.contains('--runs') ? args : const ['--runs', '3'], {
    for (final MapEntry(key: name, value: run) in cases.entries)
      name: () => withAdapter(
            (a) => run(a, (body) async {
              final watch = Stopwatch()..start();
              await body();
              final elapsed = watch.elapsed;
              rss[name] = (current: math.max(rss[name]?.current ?? 0, ProcessInfo.currentRss), peak: ProcessInfo.maxRss);
              return elapsed;
            }),
          ),
  });
  print('\n| case | mode | RSS MB | peak RSS MB |\n|---|---|---:|---:|');
  for (final MapEntry(key: name, value: (:current, :peak)) in rss.entries) {
    print('| $name | ${isAot ? 'AOT' : 'JIT'} | ${current ~/ _mb} | ${peak ~/ _mb} |');
  }
}

/// Registers a test that loads 50,000 rows into the adapter of
/// [createLocal], syncs them against a remote holding the same rows, and
/// fails when the process's peak resident memory grew by [maxRssGrowthMb] or
/// more. Call it from a test file of its own: the peak is per process.
void runScaleMemoryGuardTest({
  required String name,
  required Future<LocalAdapter<ConformanceEntity>> Function() createLocal,
  required int maxRssGrowthMb,
}) {
  test('$name: loading 50,000 rows and syncing them with nothing to transfer '
      'raises peak resident memory by less than $maxRssGrowthMb MB', () async {
    final local = await createLocal();
    final before = ProcessInfo.maxRss;
    final manager = await _manager(local);
    addTearDown(manager.dispose);

    final result = await manager.synchronize(_u1);

    final grownMb = (ProcessInfo.maxRss - before) ~/ _mb;
    print('peak resident memory grew $grownMb MB');
    await _checkSync(manager, result, changed: 0);
    expect(grownMb, lessThan(maxRssGrowthMb));
  });
}

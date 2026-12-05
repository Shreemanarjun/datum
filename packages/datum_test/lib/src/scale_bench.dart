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

/// The data set of the scale benchmarks: [count] rows of user `u1`.
List<ConformanceEntity> _rows([int count = _rowCount]) => [for (var i = 0; i < count; i++) ConformanceEntity.make('e$i', userId: _u1, name: 'n$i', value: i)];

/// A manager over [local] and an in-memory remote holding [remoteRows].
Future<(DatumManager<ConformanceEntity>, InMemoryRemoteBackend)> _stack(LocalAdapter<ConformanceEntity> local, Iterable<ConformanceEntity> remoteRows) async {
  final backend = InMemoryRemoteBackend();
  backend.rows[_u1] = {for (final row in remoteRows) row.id: row.toDatumMap(target: MapTarget.remote)};
  final manager = DatumManager<ConformanceEntity>(
    localAdapter: local,
    remoteAdapter: InMemoryRemoteAdapter<ConformanceEntity>(backend: backend, fromMap: ConformanceEntity.fromMap),
    connectivity: TestConnectivityChecker(),
    datumConfig: const DatumConfig<ConformanceEntity>(enableLogging: false),
  );
  await manager.initialize();
  return (manager, backend);
}

/// Loads [count] rows into the empty [local] and returns a manager over it
/// and an in-memory remote holding the same rows, with every
/// [changedEvery]th row edited there (null: none).
Future<DatumManager<ConformanceEntity>> _manager(LocalAdapter<ConformanceEntity> local, {int? changedEvery, int count = _rowCount}) async {
  final rows = _rows(count);
  await local.createAll(rows);
  return (await _stack(local, [for (final (i, row) in rows.indexed) changedEvery != null && i % changedEvery == 0 ? row.copyWith(name: 'changed') : row])).$1;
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

Future<Duration> _timedSync(LocalAdapter<ConformanceEntity> a, _Timed timed, int count, {int? changedEvery}) async {
  final m = await _manager(a, changedEvery: changedEvery, count: count);
  late final DatumSyncResult<ConformanceEntity> result;
  final elapsed = await timed(() async => result = await m.synchronize(_u1));
  await _checkSync(m, result, changed: changedEvery == null ? 0 : (count / changedEvery).ceil());
  await m.dispose();
  return elapsed;
}

/// A first install: the store is empty and the remote holds [count] rows.
Future<Duration> _timedFirstPull(LocalAdapter<ConformanceEntity> a, _Timed timed, int count) async {
  final (m, _) = await _stack(a, _rows(count));
  late final DatumSyncResult<ConformanceEntity> result;
  final elapsed = await timed(() async => result = await m.synchronize(_u1));
  final stored = (await a.readAll(userId: _u1)).length;
  if (result.failedCount != 0 || stored != count) throw StateError('the first pull stored $stored of $count rows; ${result.failedCount} failed');
  await m.dispose();
  return elapsed;
}

/// A long time offline: [count] rows written here, then uploaded in one sync.
Future<Duration> _timedOfflineUpload(LocalAdapter<ConformanceEntity> a, _Timed timed, int count, {required bool timeWrites}) async {
  final (m, backend) = await _stack(a, const []);
  final rows = _rows(count);
  Future<void> write() => m.saveMany(items: rows, userId: _u1);
  late final DatumSyncResult<ConformanceEntity> result;
  Future<void> upload() async => result = await m.synchronize(_u1);
  final Duration elapsed;
  if (timeWrites) {
    elapsed = await timed(write);
    await upload();
  } else {
    await write();
    elapsed = await timed(upload);
  }
  final uploaded = backend.rows[_u1]?.length ?? 0, queued = await m.getPendingCount(_u1);
  if (result.failedCount != 0 || uploaded != count || queued != 0) throw StateError('the upload sent $uploaded of $count rows, $queued still queued; ${result.failedCount} failed');
  await m.dispose();
  return elapsed;
}

/// Runs the scale benchmark of one local adapter at `--rows` rows (default
/// 50,000): bulk load, `readAll`, first `watchAll` emission (and
/// `watchCount`, with [watchCount]), syncs against an in-memory remote, a
/// first pull into an empty store and an upload of rows written offline.
/// Prints the [runBenchSuite] timing table, then for each case the resident
/// memory before the timed part, the process's peak, and the longest
/// event-loop stall. `--only <text>` runs the cases whose name contains it.
///
/// [withAdapter] runs its argument on a fresh, initialized, empty adapter.
Future<void> runScaleBenchSuite(
  String title,
  List<String> args,
  Future<Duration> Function(Future<Duration> Function(LocalAdapter<ConformanceEntity> adapter) body) withAdapter, {
  bool watchCount = false,
}) async {
  final n = parseIntArg(args, 'rows') ?? _rowCount;
  Future<Duration> loaded(LocalAdapter<ConformanceEntity> a, _Timed timed, Future<void> Function() read) async {
    await a.createAll(_rows(n));
    return timed(read);
  }

  final cases = <String, Future<Duration> Function(LocalAdapter<ConformanceEntity> a, _Timed timed)>{
    'createAll $n': (a, timed) {
      final rows = _rows(n);
      return timed(() => a.createAll(rows));
    },
    'readAll(u1), $n rows': (a, timed) => loaded(a, timed, () => a.readAll(userId: _u1)),
    'watchAll(u1) first emission, $n rows': (a, timed) => loaded(a, timed, () => a.watchAll(userId: _u1)!.first),
    if (watchCount) 'watchCount(u1) first emission, $n rows': (a, timed) => loaded(a, timed, () => a.watchCount(userId: _u1)!.first),
    'synchronize, $n rows, nothing to transfer': (a, timed) => _timedSync(a, timed, n),
    'synchronize, $n rows, 1% changed remotely': (a, timed) => _timedSync(a, timed, n, changedEvery: 100),
    'first sync pulls $n rows into an empty store': (a, timed) => _timedFirstPull(a, timed, n),
    'saveMany $n rows offline': (a, timed) => _timedOfflineUpload(a, timed, n, timeWrites: true),
    'synchronize uploads $n rows written offline': (a, timed) => _timedOfflineUpload(a, timed, n, timeWrites: false),
  };
  final only = args.contains('--only') ? args[args.indexOf('--only') + 1] : '';
  final seen = <String, ({int before, int peak, Duration stall})>{};
  await runBenchSuite(
    '$title, $n rows',
    args.contains('--runs') ? args : const ['--runs', '3'],
    {
      for (final MapEntry(key: name, value: run) in cases.entries)
        if (name.contains(only))
          name: () => withAdapter(
                (a) => run(a, (body) async {
                  final before = ProcessInfo.currentRss;
                  final watch = Stopwatch()..start();
                  final (_, stall) = await withLongestStall(body);
                  final elapsed = watch.elapsed;
                  final last = seen[name];
                  seen[name] = (before: math.max(last?.before ?? 0, before), peak: ProcessInfo.maxRss, stall: last == null || stall > last.stall ? stall : last.stall);
                  return elapsed;
                }),
              ),
    },
    // A warm-up run of a million rows costs as much as the timed one.
    warmup: n > 100000 ? 0 : 1,
  );
  // The peak is the process's: run one case per process (`--only`) to read it per case.
  print('\n| case | mode | RSS before MB | peak RSS MB | longest stall ms |\n|---|---|---:|---:|---:|');
  for (final MapEntry(key: name, value: (:before, :peak, :stall)) in seen.entries) {
    print('| $name | ${isAot ? 'AOT' : 'JIT'} | ${before ~/ _mb} | ${peak ~/ _mb} | ${stall.inMilliseconds} |');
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

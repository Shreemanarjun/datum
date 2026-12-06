// End-to-end integration + performance benchmark suite for the Datum sync
// engine, running on a real device/simulator.
//
// The full journey — local writes, queries, reactive watch, push/pull sync,
// incremental cycles, conflict convergence, offline replay, soft deletes,
// user isolation, and schema migrations — runs twice against a real
// in-process HTTP sync server (LocalSyncServer from datum_test):
//
//   1. SQLite (datum_sqlite — file-backed, query pushdown, real DDL migration)
//   2. Hive   (datum_hive — box-backed, raw-map migration)
//
// 1,000 writes, reads, updates and pulls per backend. Every phase is timed; a benchmark table is printed at the end and reported
// through the integration_test binding for machine consumption.
//
// Run on an iOS simulator:
//   flutter test integration_test/datum_e2e_perf_test.dart -d <simulator-udid>
import 'dart:io';

import 'package:datum/datum.dart';
import 'package:datum_hive/datum_hive.dart';
import 'package:datum_sqlite/datum_sqlite.dart';
import 'package:datum_test/datum_test.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce_flutter/hive_flutter.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sqlite3/sqlite3.dart' as sql;

// ---------------------------------------------------------------------------
// Entity
// ---------------------------------------------------------------------------

class BenchItem extends DatumEntity {
  const BenchItem({
    required this.id,
    required this.userId,
    required this.title,
    this.priority = 0,
    this.done = false,
    required this.createdAt,
    required this.modifiedAt,
    required this.version,
    this.isDeleted = false,
  });

  factory BenchItem.fromMap(Map<String, dynamic> map) => BenchItem(
        id: map['id'] as String? ?? '',
        userId: map['userId'] as String? ?? '',
        title: map['title'] as String? ?? '',
        priority: (map['priority'] as num?)?.toInt() ?? 0,
        done: map['done'] as bool? ?? false,
        createdAt: DateTime.tryParse(map['createdAt'] as String? ?? '') ??
            DateTime(2000),
        modifiedAt: DateTime.tryParse(map['modifiedAt'] as String? ?? '') ??
            DateTime(2000),
        version: (map['version'] as num?)?.toInt() ?? 1,
        isDeleted: map['isDeleted'] as bool? ?? false,
      );

  @override
  final String id;
  @override
  final String userId;
  final String title;
  final int priority;
  final bool done;
  @override
  final DateTime createdAt;
  @override
  final DateTime modifiedAt;
  @override
  final int version;
  @override
  final bool isDeleted;

  @override
  Map<String, dynamic> toDatumMap({MapTarget target = MapTarget.local}) => {
        'id': id,
        'userId': userId,
        'title': title,
        'priority': priority,
        'done': done,
        'createdAt': createdAt.toIso8601String(),
        'modifiedAt': modifiedAt.toIso8601String(),
        'version': version,
        'isDeleted': isDeleted,
      };

  @override
  Map<String, dynamic>? diff(covariant DatumEntityInterface oldVersion) {
    if (oldVersion is! BenchItem) return toDatumMap(target: MapTarget.remote);
    final delta = <String, dynamic>{};
    if (title != oldVersion.title) delta['title'] = title;
    if (priority != oldVersion.priority) delta['priority'] = priority;
    if (done != oldVersion.done) delta['done'] = done;
    if (delta.isEmpty) return null;
    delta['modifiedAt'] = modifiedAt.toIso8601String();
    delta['version'] = version;
    return delta;
  }

  BenchItem copyWith(
          {String? title,
          int? priority,
          bool? done,
          bool? isDeleted,
          DateTime? modifiedAt,
          int? version}) =>
      BenchItem(
        id: id,
        userId: userId,
        title: title ?? this.title,
        priority: priority ?? this.priority,
        done: done ?? this.done,
        createdAt: createdAt,
        modifiedAt: modifiedAt ?? DateTime.now(),
        version: version ?? this.version + 1,
        isDeleted: isDeleted ?? this.isDeleted,
      );

  @override
  List<Object?> get props => [...super.props, title, priority, done];
}

BenchItem make(String id,
    {String userId = 'u1', String title = 'item', int priority = 0}) {
  final now = DateTime.now();
  return BenchItem(
    id: id,
    userId: userId,
    title: title,
    priority: priority,
    createdAt: now,
    modifiedAt: now,
    version: 1,
  );
}

// ---------------------------------------------------------------------------
// Typed runtime schema for BenchItem (the no-codegen type-safety layer)
// ---------------------------------------------------------------------------

abstract final class BenchFields {
  static final title = DatumFieldSpec<BenchItem, String>('title',
      getter: (e) => e.title, defaultValue: '');
  static final priority = DatumFieldSpec<BenchItem, int>('priority',
      getter: (e) => e.priority, defaultValue: 0);
  static final done = DatumFieldSpec<BenchItem, bool>('done',
      getter: (e) => e.done, defaultValue: false);
}

final benchCore = datumCoreFieldSpecs<BenchItem>();

/// One declaration powering typed queries, decode-as-fromMap, derived SQLite
/// columns, and auto-migration in the groups below.
final benchSchema = DatumSchema<BenchItem>(
  name: 'bench_items',
  fields: [
    ...benchCore.all,
    BenchFields.title,
    BenchFields.priority,
    BenchFields.done
  ],
  construct: (r) => BenchItem(
    id: r(benchCore.id),
    userId: r(benchCore.userId),
    title: r(BenchFields.title),
    priority: r.getOr(BenchFields.priority, 0),
    done: r.getOr(BenchFields.done, false),
    createdAt: r(benchCore.createdAt),
    modifiedAt: r(benchCore.modifiedAt),
    version: r(benchCore.version),
    isDeleted: r.getOr(benchCore.isDeleted, false),
  ),
);

/// The upgrade target for the auto-migration groups: `name` → `title` via a
/// rename hint, plus new `priority`/`done` columns with defaults.
DatumSchema<BenchItem> legacyUpgradeSchema(String name) =>
    DatumSchema<BenchItem>(
      name: name,
      fields: [
        ...benchCore.all,
        DatumFieldSpec<BenchItem, String>('title',
            renamedFrom: 'name', defaultValue: ''),
        BenchFields.priority,
        BenchFields.done,
      ],
    );

Map<String, dynamic> legacyRow(String id, {String name = 'legacy'}) => {
      'id': id,
      'userId': 'u1',
      'name': name,
      'legacy': 1,
      'createdAt': '2026-01-01T00:00:00.000Z',
      'modifiedAt': '2026-01-01T00:00:00.000Z',
      'version': 1,
      'isDeleted': false,
    };

// ---------------------------------------------------------------------------
// Benchmark collector
// ---------------------------------------------------------------------------

class Bench {
  final entries =
      <({String section, String label, Duration elapsed, int ops})>[];
  String section = '';

  Future<R> run<R>(String label, Future<R> Function() body,
      {int ops = 1}) async {
    final sw = Stopwatch()..start();
    final result = await body();
    sw.stop();
    entries
        .add((section: section, label: label, elapsed: sw.elapsed, ops: ops));
    return result;
  }

  Map<String, dynamic> toReport() => {
        for (final e in entries)
          '${e.section} / ${e.label}': {
            'totalMicros': e.elapsed.inMicroseconds,
            'ops': e.ops,
            'microsPerOp': e.elapsed.inMicroseconds / e.ops,
          },
      };

  void printReport() {
    String pad(String s, int w) => s.length >= w ? s : s + ' ' * (w - s.length);
    String lpad(String s, int w) =>
        s.length >= w ? s : ' ' * (w - s.length) + s;
    final buffer = StringBuffer()
      ..writeln('')
      ..writeln(
          '══ Datum E2E benchmarks ══════════════════════════════════════════════════')
      ..writeln('${pad('section', 9)} ${pad('phase', 38)} ${lpad('ops', 5)} '
          '${lpad('total ms', 9)} ${lpad('µs/op', 9)} ${lpad('ops/s', 9)}');
    for (final e in entries) {
      final microsPerOp = e.elapsed.inMicroseconds / e.ops;
      final opsPerSec = e.elapsed.inMicroseconds == 0
          ? 0
          : e.ops * 1e6 / e.elapsed.inMicroseconds;
      buffer.writeln(
          '${pad(e.section, 9)} ${pad(e.label, 38)} ${lpad('${e.ops}', 5)} '
          '${lpad((e.elapsed.inMicroseconds / 1000).toStringAsFixed(1), 9)} '
          '${lpad(microsPerOp.toStringAsFixed(1), 9)} '
          '${lpad(opsPerSec.toStringAsFixed(0), 9)}');
    }
    buffer.writeln(
        '══════════════════════════════════════════════════════════════════════════');
    // ignore: avoid_print
    print(buffer);
  }
}

// ---------------------------------------------------------------------------
// Per-backend suite
// ---------------------------------------------------------------------------

const batchSize = 1000;
const pullSize = 1000;
const stressSize = 10000;

class SuiteContext {
  late Directory dir;
  late LocalSyncServer server;
  late TestConnectivityChecker connectivity;
  late LocalAdapter<BenchItem> local;
  late DatumManager<BenchItem> manager;
  sql.Database? database; // SQLite only.
  String table = 'bench_items';

  /// A second remote adapter acting as "another device / the backend itself".
  Future<HttpRemoteAdapter<BenchItem>> seeder() async {
    final adapter = HttpRemoteAdapter<BenchItem>(
        baseUri: server.baseUri, fromMap: BenchItem.fromMap);
    await adapter.initialize();
    return adapter;
  }
}

void registerBackendSuite({
  required String backend,
  required Bench bench,
  required Future<LocalAdapter<BenchItem>> Function(SuiteContext ctx)
      createLocal,
  required Future<void> Function(SuiteContext ctx) runMigrationPhase,
}) {
  group('E2E · $backend + local HTTP sync server', () {
    final ctx = SuiteContext();

    setUpAll(() async {
      bench.section = backend;
      ctx.dir = await Directory.systemTemp.createTemp('datum_e2e_$backend');
      ctx.server = LocalSyncServer();
      await ctx.server.start();
      ctx.connectivity = TestConnectivityChecker();
      ctx.local = await createLocal(ctx);

      await bench.run('Datum.initialize', () async {
        final result = await Datum.initialize(
          config: DatumConfig<BenchItem>(enableLogging: false),
          connectivityChecker: ctx.connectivity,
          registrations: [
            DatumRegistration<BenchItem>(
              localAdapter: ctx.local,
              remoteAdapter: HttpRemoteAdapter<BenchItem>(
                  baseUri: ctx.server.baseUri, fromMap: BenchItem.fromMap),
            ),
          ],
        );
        if (!result.isSuccess()) {
          // ignore: avoid_print
          print('Datum.initialize failed for $backend: ${result.errorOrNull}');
        }
        expect(result.isSuccess(), isTrue);
      });
      ctx.manager = Datum.manager<BenchItem>();
    });

    tearDownAll(() async {
      try {
        await Datum.instance.dispose().timeout(const Duration(seconds: 30));
      } on StateError {
        // Initialization failed earlier — nothing to dispose.
        Datum.resetForTesting();
      }
      await ctx.server.stop();
      ctx.database?.dispose();
      await ctx.dir.delete(recursive: true);
    });

    testWidgets('local batch write: saveMany × $batchSize', (tester) async {
      final items = [
        for (var i = 0; i < batchSize; i++)
          make('b$i', title: 'batch $i', priority: i % 5)
      ];
      await bench.run('local write (saveMany)',
          () => ctx.manager.saveMany(items: items, userId: 'u1'),
          ops: batchSize);
      expect(await ctx.manager.count(userId: 'u1'), batchSize);
    });

    testWidgets('read by id × $batchSize returns every row', (tester) async {
      var found = 0;
      await bench.run('read by id', () async {
        for (var i = 0; i < batchSize; i++) {
          if ((await ctx.manager.read('b$i', userId: 'u1'))?.title == 'batch $i') found++;
        }
      }, ops: batchSize);
      expect(found, batchSize);
    });

    testWidgets('update × $batchSize, one push each, keeps every edit', (tester) async {
      await bench.run('update (read + push)', () async {
        for (var i = 0; i < batchSize; i++) {
          final item = (await ctx.manager.read('b$i', userId: 'u1'))!;
          await ctx.manager.push(item: item.copyWith(title: 'edited $i', modifiedAt: DateTime.now()), userId: 'u1');
        }
      }, ops: batchSize);
      final all = await ctx.manager.readAll(userId: 'u1');
      expect(all, hasLength(batchSize));
      expect(all.where((e) => e.title == 'edited ${e.id.substring(1)}'), hasLength(batchSize));
    });

    testWidgets('query: filter + sort + paginate', (tester) async {
      const iterations = 20;
      late List<BenchItem> page;
      await bench.run('filtered sorted page query', () async {
        for (var i = 0; i < iterations; i++) {
          page = await ctx.manager.query(
            const DatumQuery(
              filters: [
                Filter('priority', FilterOperator.greaterThanOrEqual, 3)
              ],
              sorting: [SortDescriptor('priority', descending: true)],
              limit: 20,
            ),
            source: DataSource.local,
            userId: 'u1',
          );
        }
      }, ops: iterations);
      expect(page, isNotEmpty);
      expect(page.length, lessThanOrEqualTo(20));
      expect(page.every((e) => e.priority >= 3), isTrue);
    });

    testWidgets('reactive watch emits on write', (tester) async {
      // A hard timeout so a non-emitting stream fails the test instead of
      // hanging the whole simulator run for the 10-minute default timeout.
      final emitted = ctx.manager
          .watchAll(userId: 'u1')
          .firstWhere((all) => all.any((e) => e.id == 'watched'))
          .timeout(const Duration(seconds: 15));
      await bench.run('watch stream latency (1 write)', () async {
        await ctx.manager
            .push(item: make('watched', title: 'observe me'), userId: 'u1');
        await emitted;
      });
    });

    testWidgets('sync push: all pending operations reach the server',
        (tester) async {
      final result = await bench.run(
        'sync push (${batchSize + 1} ops)',
        () => ctx.manager.synchronize('u1'),
        ops: batchSize + 1,
      );
      expect(result.failedCount, 0);
      expect(ctx.server.storage['u1']?.length, batchSize + 1);
      expect(ctx.server.storage['u1']!.values.where((row) => '${row['title']}'.startsWith('edited ')), hasLength(batchSize), reason: 'every edit reached the server');
    });

    testWidgets('incremental second cycle is a near no-op', (tester) async {
      final requestsBefore = ctx.server.requestLog.length;
      final result = await bench.run('idle sync cycle (nothing changed)',
          () => ctx.manager.synchronize('u1'));
      expect(result.failedCount, 0);
      expect(result.syncedCount, 0,
          reason: 'nothing changed since the previous cycle');
      expect(
          ctx.server.requestLog.length - requestsBefore, lessThanOrEqualTo(4),
          reason:
              'an idle cycle should only need a metadata check plus at most a light pull');
    });

    testWidgets('pull: $pullSize remote-born rows land locally',
        (tester) async {
      final seeder = await ctx.seeder();
      for (var i = 0; i < pullSize; i++) {
        await seeder.create(make('srv$i', title: 'server born $i'));
      }
      // Invalidate the client's cached metadata hash so the pull actually runs
      // (out-of-band server writes don't update the sync metadata on their own).
      ctx.server.pokeMetadata('u1');
      final result = await bench.run('sync pull ($pullSize remote rows)',
          () => ctx.manager.synchronize('u1'),
          ops: pullSize);
      expect(result.failedCount, 0);
      final local = await ctx.local.read('srv0', userId: 'u1');
      expect(local?.title, 'server born 0');
      expect(await ctx.manager.count(userId: 'u1'), batchSize + 1 + pullSize);
    });

    testWidgets('conflict: newer remote edit wins (LWW convergence)',
        (tester) async {
      final mine = (await ctx.local.read('b0', userId: 'u1'))!;
      final seeder = await ctx.seeder();
      await seeder.update(mine.copyWith(
        title: 'edited remotely',
        version: mine.version + 1,
        modifiedAt: DateTime.now().add(const Duration(seconds: 2)),
      ));
      ctx.server.pokeMetadata('u1');
      await bench.run(
          'conflict cycle (remote newer)', () => ctx.manager.synchronize('u1'));
      expect(
          (await ctx.local.read('b0', userId: 'u1'))?.title, 'edited remotely');
    });

    testWidgets('conflict: stale remote does not clobber newer local',
        (tester) async {
      final mine = (await ctx.local.read('b1', userId: 'u1'))!;
      final newerLocal = mine.copyWith(title: 'kept local');
      await ctx.manager.push(item: newerLocal, userId: 'u1');
      await ctx.manager.synchronize('u1');

      final seeder = await ctx.seeder();
      await seeder.update(mine.copyWith(
        title: 'stale remote',
        version: 1,
        modifiedAt: DateTime.now().subtract(const Duration(days: 1)),
      ));
      ctx.server.pokeMetadata('u1');
      await bench.run(
          'conflict cycle (remote stale)', () => ctx.manager.synchronize('u1'));
      expect((await ctx.local.read('b1', userId: 'u1'))?.title, 'kept local');
    });

    testWidgets('offline queue + replay when connectivity returns',
        (tester) async {
      ctx.connectivity.setOnline(false);
      await ctx.manager.push(
          item: make('offline1', title: 'queued while offline'), userId: 'u1');
      expect(ctx.server.storage['u1']?['offline1'], isNull);
      expect(await ctx.manager.getPendingOperations('u1'), isNotEmpty);

      ctx.connectivity.setOnline(true);
      final result = await bench.run(
          'offline replay (1 queued op)', () => ctx.manager.synchronize('u1'));
      expect(result.failedCount, 0);
      expect(ctx.server.storage['u1']?['offline1']?['title'],
          'queued while offline');
    });

    testWidgets('soft delete propagates to the server', (tester) async {
      await ctx.manager.delete(id: 'offline1', userId: 'u1');
      await bench.run('delete + sync', () => ctx.manager.synchronize('u1'));
      expect(await ctx.local.read('offline1', userId: 'u1'), isNull);
      final onServer = ctx.server.storage['u1']?['offline1'];
      expect(onServer == null || onServer['isDeleted'] == true, isTrue);
    });

    testWidgets('users are isolated end to end', (tester) async {
      await ctx.manager.push(
          item: make('theirs', userId: 'u2', title: 'other user'),
          userId: 'u2');
      await ctx.manager.synchronize('u2');
      final mine = await ctx.local.readAll(userId: 'u1');
      final theirs = await ctx.local.readAll(userId: 'u2');
      expect(mine.map((e) => e.id), isNot(contains('theirs')));
      expect(theirs.map((e) => e.id), ['theirs']);
      expect(ctx.server.storage['u2']?.keys, ['theirs']);
    });

    testWidgets('oversized push: $stressSize rows queued offline upload in one sync', (tester) async {
      await ctx.manager.saveMany(items: [for (var i = 0; i < stressSize; i++) make('x$i', userId: 'big', title: 'stress $i', priority: i % 7)], userId: 'big');
      final (result, stall) = await bench.run('sync push ($stressSize ops)', () => withLongestStall(() => ctx.manager.synchronize('big')), ops: stressSize);
      // ignore: avoid_print
      print('[$backend] longest UI-isolate stall, $stressSize-op push: ${stall.inMicroseconds / 1000} ms');
      expect(result.failedCount, 0);
      expect(stall, lessThan(const Duration(milliseconds: 100)), reason: 'the UI isolate must never freeze');
      expect(await ctx.manager.getPendingCount('big'), 0);
      final rows = ctx.server.storage['big']!;
      expect(rows, hasLength(stressSize));
      expect([for (var i = 0; i < stressSize; i++) rows['x$i']?['title']], [for (var i = 0; i < stressSize; i++) 'stress $i']);
      expect((await bench.run('idle sync ($stressSize rows)', () => ctx.manager.synchronize('big'))).syncedCount, 0);
    });

    testWidgets('oversized pull: $stressSize remote rows land intact', (tester) async {
      for (var i = 0; i < stressSize; i++) {
        ctx.server.seed('big2', make('y$i', userId: 'big2', title: 'remote $i', priority: i % 7).toDatumMap(target: MapTarget.remote));
      }
      final (result, stall) = await bench.run('sync pull ($stressSize rows)', () => withLongestStall(() => ctx.manager.synchronize('big2')), ops: stressSize);
      // ignore: avoid_print
      print('[$backend] longest UI-isolate stall, $stressSize-row pull: ${stall.inMicroseconds / 1000} ms');
      expect(result.failedCount, 0);
      expect(stall, lessThan(const Duration(milliseconds: 100)), reason: 'the UI isolate must never freeze');
      final local = {for (final e in await ctx.local.readAll(userId: 'big2')) e.id: e};
      expect(local, hasLength(stressSize));
      expect(local.values.where((e) => e.title != 'remote ${e.id.substring(1)}' || e.priority != int.parse(e.id.substring(1)) % 7), isEmpty);
    });

    testWidgets('edits and deletes during a sync, then remote edits, converge on both sides', (tester) async {
      final seeder = await ctx.seeder();
      final inFlight = ctx.manager.synchronize('big');
      for (var i = 0; i < 300; i++) {
        final item = (await ctx.manager.read('x$i', userId: 'big'))!;
        await ctx.manager.push(item: item.copyWith(title: 'local edit $i', modifiedAt: DateTime.now()), userId: 'big');
      }
      for (var i = 300; i < 400; i++) {
        await ctx.manager.delete(id: 'x$i', userId: 'big');
      }
      expect((await inFlight).failedCount, 0);
      expect((await ctx.manager.synchronize('big')).failedCount, 0);
      // Another device edits rows this one never touched, and rows it edited.
      for (final i in [for (var i = 250; i < 300; i++) i, for (var i = 400; i < 450; i++) i]) {
        final row = (await ctx.local.read('x$i', userId: 'big'))!;
        await seeder.update(row.copyWith(title: 'remote edit $i', modifiedAt: DateTime.now().add(const Duration(seconds: 1)), version: row.version + 1));
      }
      await bench.run('converging sync (100 remote edits)', () => ctx.manager.synchronize('big'), ops: 100);
      expect(await ctx.manager.getPendingCount('big'), 0);
      String expected(int i) => i >= 250 && i < 300 || i >= 400 && i < 450 ? 'remote edit $i' : i < 250 ? 'local edit $i' : 'stress $i';
      final local = {for (final e in await ctx.local.readAll(userId: 'big')) e.id: e.title};
      final server = ctx.server.storage['big']!;
      for (var i = 0; i < stressSize; i++) {
        final deleted = i >= 300 && i < 400;
        expect(local['x$i'], deleted ? isNull : expected(i), reason: 'local x$i');
        expect(deleted ? server['x$i'] == null || server['x$i']!['isDeleted'] == true : server['x$i']?['title'] == expected(i), isTrue, reason: 'server x$i');
      }
    });

    testWidgets('schema migration: transform runs on stored rows',
        (tester) async {
      await runMigrationPhase(ctx);
      final all = await ctx.local.readAll(userId: 'u1');
      expect(all, isNotEmpty);
      expect(all.every((e) => e.priority >= 100), isTrue,
          reason: 'the migration chain adds 100 to every priority');
    });
  });
}

/// The one migration chain both backends run — raw-map rewrites on Hive,
/// real SQL on SQLite.
List<SchemaMigration> migrationChain() => [
      SchemaMigration(
        fromVersion: 0,
        toVersion: 1,
        operations: [
          ColumnOperation.transform(
            'priority',
            (value, row) => ((value as num?)?.toInt() ?? 0) + 100,
            sqlExpression: 'priority + 100',
          ),
        ],
      ),
    ];

// ---------------------------------------------------------------------------
// Migration deep-dive (adapter-level; no Datum singleton involved)
// ---------------------------------------------------------------------------

const migrationRows = 1000;

/// v0→1 add a column, v1→2 transform an existing one, v2→3 remove the added
/// column again — the same declarative chain runs as raw-map rewrites on Hive
/// and as ALTER TABLE / UPDATE DDL on SQLite.
List<SchemaMigration> deepChain() => [
      SchemaMigration(fromVersion: 0, toVersion: 1, operations: [
        ColumnOperation.add('tag', defaultValue: 'general'),
      ]),
      SchemaMigration(fromVersion: 1, toVersion: 2, operations: [
        ColumnOperation.transform(
          'priority',
          (value, row) => ((value as num?)?.toInt() ?? 0) + 100,
          sqlExpression: 'priority + 100',
        ),
      ]),
      SchemaMigration(fromVersion: 2, toVersion: 3, operations: [
        ColumnOperation.remove('tag'),
      ]),
    ];

/// A chain whose validation passes but whose execution fails mid-way.
List<SchemaMigration> gappedChain() => [
      SchemaMigration(fromVersion: 0, toVersion: 1, operations: [
        ColumnOperation.add('tag', defaultValue: 'general'),
      ]),
      // v1→2 is missing — MigrationPlan.resolve must reject the whole chain.
      SchemaMigration(fromVersion: 2, toVersion: 3, operations: [
        ColumnOperation.remove('tag'),
      ]),
    ];

void registerMigrationSuite({
  required String backend,
  required Bench bench,
  required Future<LocalAdapter<BenchItem>> Function(String storeName)
      createAdapter,
  required Future<MigrationResult> Function(
    LocalAdapter<BenchItem> adapter,
    String storeName,
    List<SchemaMigration> chain,
    int targetVersion,
  ) migrate,
  required List<SchemaMigration> Function() runtimeFailingChain,
  Future<void> Function()? destroy,
}) {
  group('Migration deep-dive · $backend', () {
    late LocalAdapter<BenchItem> mainAdapter;

    tearDownAll(() async {
      await destroy?.call();
    });

    Future<LocalAdapter<BenchItem>> seeded(String storeName, int rows) async {
      final adapter = await createAdapter(storeName);
      await adapter.createAll([
        for (var i = 0; i < rows; i++)
          make('m$i', title: 'row $i', priority: i % 10),
      ]);
      return adapter;
    }

    testWidgets(
        'multi-step chain (add → transform → remove) over $migrationRows rows',
        (tester) async {
      bench.section = backend;
      mainAdapter = await bench.run(
        'adapter createAll ($migrationRows rows)',
        () => seeded('mig_main', migrationRows),
        ops: migrationRows,
      );

      final result = await bench.run(
        'migration chain ×3 steps ($migrationRows rows)',
        () => migrate(mainAdapter, 'mig_main', deepChain(), 3),
        ops: migrationRows,
      );
      expect(result.success, isTrue,
          reason: 'migration failed: ${result.migrationError}');
      expect(await mainAdapter.getStoredSchemaVersion(), 3);

      final all = await mainAdapter.readAll(userId: 'u1');
      expect(all, hasLength(migrationRows));
      expect(all.every((e) => e.priority >= 100), isTrue);
      final raw = await mainAdapter.getAllRawData();
      expect(raw.any((row) => row.containsKey('tag')), isFalse,
          reason: 'the added column must be removed again by v2→3');
    });

    testWidgets('fail-fast: a gapped chain touches nothing', (tester) async {
      final adapter = await seeded('mig_gap', 50);
      final result = await migrate(adapter, 'mig_gap', gappedChain(), 3);
      expect(result.success, isFalse);
      expect(await adapter.getStoredSchemaVersion(), 0,
          reason: 'no step may run');
      final all = await adapter.readAll(userId: 'u1');
      expect(all.every((e) => e.priority < 10), isTrue,
          reason: 'data untouched');
    });

    testWidgets('rollback: a failing step restores data and version',
        (tester) async {
      final adapter = await seeded('mig_fail', 50);
      final result =
          await migrate(adapter, 'mig_fail', runtimeFailingChain(), 1);
      expect(result.success, isFalse);
      expect(await adapter.getStoredSchemaVersion(), 0);
      final all = await adapter.readAll(userId: 'u1');
      expect(all, hasLength(50));
      expect(all.every((e) => e.priority < 10), isTrue, reason: 'rolled back');
    });

    testWidgets('run-once: re-executing a completed chain is a no-op',
        (tester) async {
      final result = await bench.run(
        'migration re-run (already stamped)',
        () => migrate(mainAdapter, 'mig_main', deepChain(), 3),
      );
      expect(result.success, isTrue);
      final all = await mainAdapter.readAll(userId: 'u1');
      expect(all.every((e) => e.priority < 200), isTrue,
          reason: 'the transform must not run a second time');
    });

    testWidgets('downgrade: an older app leaves a newer store untouched', (tester) async {
      final before = await mainAdapter.getAllRawData();
      final result = await migrate(mainAdapter, 'mig_main', deepChain().take(1).toList(), 1);
      expect(result.success, isTrue, reason: 'nothing to run is not a failure');
      expect(await mainAdapter.getStoredSchemaVersion(), 3, reason: 'never stamped back');
      expect(await mainAdapter.getAllRawData(), before, reason: 'no step may run backwards');
    });

    testWidgets('every invalid chain fails before touching the store', (tester) async {
      SchemaMigration step(int from, int to) => SchemaMigration(fromVersion: from, toVersion: to, operations: [ColumnOperation.add('x$to', defaultValue: 1)]);
      // With asserts on, a backwards step cannot even be declared; without
      // them (profile, release) the plan must refuse it.
      SchemaMigration? backwards;
      try {
        backwards = step(2, 1);
      } on AssertionError {
        backwards = null;
      }
      final chains = {
        if (backwards != null) 'backwards step': [step(0, 1), backwards, step(1, 3)],
        'two steps start at v0': [step(0, 1), step(0, 2), step(1, 3)],
        'overshoots the target': [step(0, 1), step(1, 5)],
        'gap': gappedChain(),
        'empty': <SchemaMigration>[],
      };
      var n = 0;
      for (final MapEntry(key: name, value: chain) in chains.entries) {
        final store = 'mig_bad_${n++}';
        final adapter = await seeded(store, 20);
        final before = await adapter.getAllRawData();
        final result = await migrate(adapter, store, chain, 3);
        expect(result.success, isFalse, reason: name);
        expect(await adapter.getStoredSchemaVersion(), 0, reason: name);
        expect(await adapter.getAllRawData(), before, reason: name);
      }
    });
  });
}

// ---------------------------------------------------------------------------
// main
// ---------------------------------------------------------------------------

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final bench = Bench();

  registerBackendSuite(
    backend: 'sqlite',
    bench: bench,
    createLocal: (ctx) async {
      ctx.database = sql.sqlite3.open('${ctx.dir.path}/bench.db');
      // Datum.initialize calls adapter.initialize(); don't pre-initialize.
      return SqliteLocalAdapter<BenchItem>(
        database: ctx.database!,
        table: ctx.table,
        fromMap: BenchItem.fromMap,
        columns: const {
          'title': 'TEXT',
          'priority': 'INTEGER',
          'done': 'BOOLEAN'
        },
      );
    },
    runMigrationPhase: (ctx) async {
      final result = await SqlMigrationExecutor<BenchItem>(
        localAdapter: ctx.local,
        table: ctx.table,
        migrations: migrationChain(),
        targetVersion: 1,
        dialect: SqlDialect.sqlite,
        logger: DatumLogger(enabled: false),
      ).execute();
      expect(result.success, isTrue,
          reason: 'SQL migration failed: ${result.migrationError}');
    },
  );

  registerBackendSuite(
    backend: 'hive',
    bench: bench,
    createLocal: (ctx) async {
      Hive.init('${ctx.dir.path}/hive');
      // HiveLocalAdapter.initialize assigns `late final` boxes and is not
      // idempotent — Datum.initialize owns the single initialize() call.
      return HiveLocalAdapter<BenchItem>(
        entityBoxName: 'bench_${DateTime.now().microsecondsSinceEpoch}',
        fromMap: BenchItem.fromMap,
      );
    },
    runMigrationPhase: (ctx) async {
      final result = await MigrationExecutor<BenchItem>(
        localAdapter: ctx.local,
        migrations: migrationChain(),
        targetVersion: 1,
        logger: DatumLogger(enabled: false),
      ).execute();
      expect(result.success, isTrue,
          reason: 'map migration failed: ${result.migrationError}');
    },
  );

  // --- Migration deep-dive: sqlite (real DDL) ------------------------------
  {
    late Directory dir;
    sql.Database? db;
    registerMigrationSuite(
      backend: 'sqlite',
      bench: bench,
      createAdapter: (storeName) async {
        if (db == null) {
          dir = await Directory.systemTemp.createTemp('datum_mig_sqlite');
          db = sql.sqlite3.open('${dir.path}/mig.db');
        }
        final adapter = SqliteLocalAdapter<BenchItem>(
          database: db!,
          table: storeName,
          fromMap: BenchItem.fromMap,
          columns: const {
            'title': 'TEXT',
            'priority': 'INTEGER',
            'done': 'BOOLEAN'
          },
        );
        await adapter.initialize();
        return adapter;
      },
      migrate: (adapter, storeName, chain, targetVersion) =>
          SqlMigrationExecutor<BenchItem>(
        localAdapter: adapter,
        table: storeName,
        migrations: chain,
        targetVersion: targetVersion,
        dialect: SqlDialect.sqlite,
        logger: DatumLogger(enabled: false),
      ).execute(),
      // Generation succeeds, execution hits a missing column — the whole
      // transaction (DDL + DML) must roll back.
      runtimeFailingChain: () => [
        SchemaMigration(fromVersion: 0, toVersion: 1, operations: [
          ColumnOperation.transform(
            'priority',
            (value, row) => value,
            sqlExpression: 'no_such_column + 1',
          ),
        ]),
      ],
      destroy: () async {
        db?.dispose();
        db = null;
        await dir.delete(recursive: true);
      },
    );
  }

  // --- Migration deep-dive: hive (raw-map rewrites) ------------------------
  {
    Directory? dir;
    registerMigrationSuite(
      backend: 'hive',
      bench: bench,
      createAdapter: (storeName) async {
        if (dir == null) {
          dir = await Directory.systemTemp.createTemp('datum_mig_hive');
          Hive.init('${dir!.path}/hive');
        }
        final adapter = HiveLocalAdapter<BenchItem>(
          entityBoxName:
              '${storeName}_${DateTime.now().microsecondsSinceEpoch}',
          fromMap: BenchItem.fromMap,
        );
        await adapter.initialize();
        return adapter;
      },
      migrate: (adapter, storeName, chain, targetVersion) =>
          MigrationExecutor<BenchItem>(
        localAdapter: adapter,
        migrations: chain,
        targetVersion: targetVersion,
        logger: DatumLogger(enabled: false),
      ).execute(),
      // The closure blows up on a specific row — snapshot restore must kick in.
      runtimeFailingChain: () => [
        SchemaMigration(fromVersion: 0, toVersion: 1, operations: [
          ColumnOperation.transform(
            'priority',
            (value, row) =>
                (value as int) == 5 ? throw StateError('poison row') : value,
          ),
        ]),
      ],
      destroy: () async {
        await dir?.delete(recursive: true);
        dir = null;
      },
    );
  }

  // --- Typed schema: queries + codec against a real store on device -------
  group('Typed schema · queries and decode-as-fromMap (sqlite)', () {
    late Directory dir;
    late sql.Database db;
    late SqliteLocalAdapter<BenchItem> adapter;

    setUpAll(() async {
      bench.section = 'schema';
      dir = await Directory.systemTemp.createTemp('datum_schema');
      db = sql.sqlite3.open('${dir.path}/schema.db');
      // Columns derived from the schema; fromMap is the schema's decode.
      adapter = SqliteLocalAdapter<BenchItem>(
        database: db,
        table: 'typed_items',
        fromMap: benchSchema.decode,
        schema: benchSchema,
      );
      await adapter.initialize();
      await adapter.createAll([
        for (var i = 0; i < 60; i++)
          BenchItem(
            id: 's$i',
            userId: 'u1',
            title: 'typed $i',
            priority: i % 6,
            done: i.isEven,
            createdAt: DateTime.now(),
            modifiedAt: DateTime.now(),
            version: 1,
          ),
      ]);
    });

    tearDownAll(() async {
      db.dispose();
      await dir.delete(recursive: true);
    });

    testWidgets('schema-derived table round-trips entities through decode',
        (tester) async {
      final all = await adapter.readAll(userId: 'u1');
      expect(all, hasLength(60));
      final one = await adapter.read('s3', userId: 'u1');
      expect(one?.title, 'typed 3');
      expect(one?.priority, 3);
      expect(one?.done, isFalse);
    });

    testWidgets('typed whereField queries match the string path (SQL pushdown)',
        (tester) async {
      final typed = await bench.run(
        'typed query (whereField, pushdown)',
        () => adapter.query(
          DatumQueryBuilder<BenchItem>()
              .whereField(BenchFields.priority, isGreaterThanOrEqualTo: 4)
              .whereField(BenchFields.done, isEqualTo: true)
              .orderByField(BenchFields.title)
              .build(),
          userId: 'u1',
        ),
      );
      final viaStrings = await adapter.query(
        DatumQueryBuilder<BenchItem>()
            .where('priority', isGreaterThanOrEqualTo: 4)
            .where('done', isEqualTo: true)
            .orderBy('title')
            .build(),
        userId: 'u1',
      );
      expect(typed, isNotEmpty);
      expect(typed.map((e) => e.id).toList(),
          viaStrings.map((e) => e.id).toList());
      expect(typed.every((e) => e.priority >= 4 && e.done), isTrue);
    });

    testWidgets('strictColumns turns undeclared payload keys into errors',
        (tester) async {
      final strict = SqliteLocalAdapter<BenchItem>(
        database: db,
        table: 'strict_items',
        fromMap: BenchItem.fromMap,
        columns: const {
          'title': 'TEXT'
        }, // priority/done deliberately undeclared
        strictColumns: true,
      );
      await strict.initialize();
      await expectLater(
        strict.create(make('x1')),
        throwsA(isA<ArgumentError>()
            .having((e) => e.message, 'message', contains('priority'))),
      );
    });

    testWidgets('reader failures name the entity, field, and actual value',
        (tester) async {
      final broken = benchSchema.toMap(make('bad'))..['priority'] = 'high';
      expect(
        () => benchSchema.decode(broken),
        throwsA(isA<SchemaReadException>()
            .having((e) => e.entity, 'entity', 'bench_items')
            .having((e) => e.fieldName, 'fieldName', 'priority')
            .having((e) => e.message, 'message', contains('String (high)'))),
      );
      expect(benchSchema.validate(broken).single.field, 'priority');
    });
  });

  // --- Auto-migration: real DDL on a legacy SQLite store -------------------
  group('Auto-migration · sqlite (real DDL on device)', () {
    late Directory dir;
    late String dbPath;
    sql.Database? db;

    setUpAll(() async {
      bench.section = 'automig';
      dir = await Directory.systemTemp.createTemp('datum_automig');
      dbPath = '${dir.path}/auto.db';
    });

    tearDownAll(() async {
      db?.dispose();
      await dir.delete(recursive: true);
    });

    testWidgets(
        'legacy table reconciles: rename + adds + drop, values preserved',
        (tester) async {
      db = sql.sqlite3.open(dbPath);
      const rows = 500;
      final legacy = SqliteLocalAdapter<BenchItem>(
        database: db!,
        table: 'auto_items',
        fromMap: BenchItem.fromMap,
        columns: const {'name': 'TEXT', 'legacy': 'INTEGER'},
      );
      await legacy.initialize();
      await legacy.overwriteAllRawData(
          [for (var i = 0; i < rows; i++) legacyRow('a$i', name: 'legacy $i')]);

      final executor = AutoMigrationExecutor<BenchItem>(
        localAdapter: legacy,
        schema: legacyUpgradeSchema('auto_items'),
        dropRemovedColumns: true,
        logger: DatumLogger(enabled: false),
      );
      final outcome = await bench.run(
          'auto-migrate legacy table ($rows rows)', executor.execute,
          ops: rows);
      expect(outcome.success, isTrue, reason: '${outcome.error}');
      expect(outcome.applied, hasLength(4),
          reason: 'rename + two adds + one drop');

      final names = db!
          .select('PRAGMA table_info("auto_items")')
          .map((r) => r['name'])
          .toSet();
      expect(names, containsAll(['title', 'priority', 'done']));
      expect(names.intersection({'name', 'legacy'}), isEmpty);

      // The upgraded app reads through an adapter built from the new schema.
      final upgraded = SqliteLocalAdapter<BenchItem>(
        database: db!,
        table: 'auto_items',
        fromMap: benchSchema.decode,
        schema: benchSchema,
      );
      await upgraded.initialize();
      final migrated = await upgraded.readAll(userId: 'u1');
      expect(migrated, hasLength(rows));
      expect(migrated.first.title, startsWith('legacy '));
      expect(migrated.every((e) => e.priority == 0 && !e.done), isTrue);

      final again = await bench.run(
          'auto-migrate fingerprint fast path', executor.execute);
      expect(again.success, isTrue);
      expect(again.applied, isEmpty,
          reason: 'unchanged declaration skips the pass');
    });

    testWidgets('the fingerprint survives an app relaunch (fresh connection)',
        (tester) async {
      db!.dispose();
      db = sql.sqlite3.open(dbPath);
      final reopened = SqliteLocalAdapter<BenchItem>(
        database: db!,
        table: 'auto_items',
        fromMap: benchSchema.decode,
        schema: benchSchema,
      );
      await reopened.initialize();
      expect(await reopened.getStoredSchemaFingerprint(),
          '${legacyUpgradeSchema('auto_items').fingerprint}+drop');
      final executor = AutoMigrationExecutor<BenchItem>(
        localAdapter: reopened,
        schema: legacyUpgradeSchema('auto_items'),
        dropRemovedColumns: true,
        logger: DatumLogger(enabled: false),
      );
      expect(await executor.needsMigration(), isFalse,
          reason: 'fast path across relaunch');
    });

    testWidgets(
        'fail-fast: a non-nullable field without a default touches nothing',
        (tester) async {
      final legacy = SqliteLocalAdapter<BenchItem>(
        database: db!,
        table: 'failfast_items',
        fromMap: BenchItem.fromMap,
        columns: const {'name': 'TEXT'},
      );
      await legacy.initialize();
      await legacy.overwriteAllRawData(
          [legacyRow('f1', name: 'keep me')..remove('legacy')]);

      final badSchema = DatumSchema<BenchItem>(name: 'failfast_items', fields: [
        ...benchCore.all,
        DatumFieldSpec<BenchItem, String>(
            'title'), // non-nullable, no default, no hint
      ]);
      final outcome = await AutoMigrationExecutor<BenchItem>(
        localAdapter: legacy,
        schema: badSchema,
        logger: DatumLogger(enabled: false),
      ).execute();
      expect(outcome.success, isFalse);
      expect(outcome.error, isA<MigrationException>());
      expect('${outcome.error}', contains('"title"'));

      final names = db!
          .select('PRAGMA table_info("failfast_items")')
          .map((r) => r['name'])
          .toSet();
      expect(names, contains('name'), reason: 'nothing was touched');
      expect(names, isNot(contains('title')));
      expect(await legacy.getStoredSchemaFingerprint(), isNull,
          reason: 'failures never stamp');
    });
  });

  // --- Auto-migration: raw-map path on a legacy Hive store -----------------
  group('Auto-migration · hive (raw maps on device)', () {
    late Directory dir;

    setUpAll(() async {
      bench.section = 'automig';
      dir = await Directory.systemTemp.createTemp('datum_automig_hive');
      Hive.init('${dir.path}/hive');
    });

    tearDownAll(() async {
      await dir.delete(recursive: true);
    });

    testWidgets('legacy box reconciles and the stamp survives a box reopen',
        (tester) async {
      const rows = 300;
      const boxName = 'auto_hive_items';
      final legacy = HiveLocalAdapter<BenchItem>(
          entityBoxName: boxName, fromMap: BenchItem.fromMap);
      await legacy.initialize();
      await legacy.overwriteAllRawData(
          [for (var i = 0; i < rows; i++) legacyRow('h$i', name: 'hive $i')]);

      final schema = legacyUpgradeSchema(boxName);
      final outcome = await bench.run(
        'hive auto-migrate legacy box ($rows rows)',
        () => AutoMigrationExecutor<BenchItem>(
          localAdapter: legacy,
          schema: schema,
          dropRemovedColumns: true,
          logger: DatumLogger(enabled: false),
        ).execute(),
        ops: rows,
      );
      expect(outcome.success, isTrue, reason: '${outcome.error}');

      final raw = await legacy.getAllRawData();
      expect(raw, hasLength(rows));
      expect(
          raw.every((r) =>
              r['title'] != null && r['priority'] == 0 && r['done'] == false),
          isTrue);
      expect(raw.any((r) => r.containsKey('name') || r.containsKey('legacy')),
          isFalse);
      await legacy.dispose();

      // Relaunch: reopen the same box, fast path via the persisted stamp.
      final reopened = HiveLocalAdapter<BenchItem>(
          entityBoxName: boxName, fromMap: BenchItem.fromMap);
      await reopened.initialize();
      expect(await reopened.getStoredSchemaFingerprint(), '${schema.fingerprint}+drop');
      final executor = AutoMigrationExecutor<BenchItem>(
        localAdapter: reopened,
        schema: schema,
        dropRemovedColumns: true,
        logger: DatumLogger(enabled: false),
      );
      expect(await executor.needsMigration(), isFalse);
      await reopened.dispose();
    });
  });

  // --- Auto-migration: the full stack (Datum.initialize + sync) ------------
  group('Auto-migration · full stack (Datum.initialize + sync)', () {
    late Directory dir;
    late sql.Database db;
    late LocalSyncServer server;

    setUpAll(() async {
      bench.section = 'stack';
      dir = await Directory.systemTemp.createTemp('datum_stack');
      db = sql.sqlite3.open('${dir.path}/stack.db');
      server = LocalSyncServer();
      await server.start();
    });

    tearDownAll(() async {
      try {
        await Datum.instance.dispose().timeout(const Duration(seconds: 30));
      } on StateError {
        Datum.resetForTesting();
      }
      await server.stop();
      db.dispose();
      await dir.delete(recursive: true);
    });

    testWidgets(
        'initialize reconciles a legacy store, then sync works on the new shape',
        (tester) async {
      const rows = 50;
      final seedAdapter = SqliteLocalAdapter<BenchItem>(
        database: db,
        table: 'stack_items',
        fromMap: BenchItem.fromMap,
        columns: const {'name': 'TEXT', 'legacy': 'INTEGER'},
      );
      await seedAdapter.initialize();
      await seedAdapter.overwriteAllRawData(
          [for (var i = 0; i < rows; i++) legacyRow('k$i', name: 'stack $i')]);

      final schema = legacyUpgradeSchema('stack_items');
      final local = SqliteLocalAdapter<BenchItem>(
        database: db,
        table: 'stack_items',
        fromMap: benchSchema.decode,
        schema: benchSchema,
      );
      final result =
          await bench.run('Datum.initialize with autoMigrate', () async {
        return Datum.initialize(
          config: DatumConfig<BenchItem>(
            enableLogging: false,
            schema: schema,
            autoMigrate: true,
            autoMigrateDropColumns: true,
          ),
          connectivityChecker: TestConnectivityChecker(),
          registrations: [
            DatumRegistration<BenchItem>(
              localAdapter: local,
              remoteAdapter: HttpRemoteAdapter<BenchItem>(
                  baseUri: server.baseUri, fromMap: BenchItem.fromMap),
            ),
          ],
        );
      });
      expect(result.isSuccess(), isTrue, reason: '${result.errorOrNull}');

      final manager = Datum.manager<BenchItem>();
      final migrated = await manager.readAll(userId: 'u1');
      expect(migrated, hasLength(rows));
      expect(migrated.first.title, startsWith('stack '));

      // The reconciled store keeps syncing: push a new item and synchronize.
      // (The seeded legacy rows were written raw — no pending ops — so only
      // the fresh write is due for upload.)
      await manager.push(
          item: make('fresh', title: 'post-migration'), userId: 'u1');
      final sync = await bench.run(
          'sync after auto-migration', () => manager.synchronize('u1'));
      expect(sync.failedCount, 0);
      expect(server.storage['u1']?['fresh']?['title'], 'post-migration');
    });
  });

  // --- Performance: incremental sync at scale (cursor-based delta) ---------
  group('Performance · incremental sync at scale (sqlite + cursor delta)', () {
    const scaleRows = 1000;
    const changedRows = 10;
    final ctx = SuiteContext();

    setUpAll(() async {
      bench.section = 'scale';
      ctx.dir = await Directory.systemTemp.createTemp('datum_scale');
      ctx.server = LocalSyncServer();
      await ctx.server.start();
      ctx.connectivity = TestConnectivityChecker();
      ctx.database = sql.sqlite3.open('${ctx.dir.path}/scale.db');
      ctx.local = SqliteLocalAdapter<BenchItem>(
        database: ctx.database!,
        table: 'scale_items',
        fromMap: BenchItem.fromMap,
        columns: const {
          'title': 'TEXT',
          'priority': 'INTEGER',
          'done': 'BOOLEAN'
        },
      );
      final result = await Datum.initialize(
        config: DatumConfig<BenchItem>(enableLogging: false),
        connectivityChecker: ctx.connectivity,
        registrations: [
          DatumRegistration<BenchItem>(
            localAdapter: ctx.local,
            // The cursor-capable adapter — the engine prefers the /changes
            // feed over timestamps or full pulls once a cursor is stored.
            remoteAdapter: CursorHttpRemoteAdapter<BenchItem>(
                baseUri: ctx.server.baseUri, fromMap: BenchItem.fromMap),
          ),
        ],
      );
      expect(result.isSuccess(), isTrue, reason: '${result.errorOrNull}');
      ctx.manager = Datum.manager<BenchItem>();
    });

    tearDownAll(() async {
      try {
        await Datum.instance.dispose().timeout(const Duration(seconds: 30));
      } on StateError {
        Datum.resetForTesting();
      }
      await ctx.server.stop();
      ctx.database?.dispose();
      await ctx.dir.delete(recursive: true);
    });

    testWidgets('baseline: $scaleRows-row dataset full sync', (tester) async {
      final items = [
        for (var i = 0; i < scaleRows; i++)
          make('s$i', title: 'scale $i', priority: i % 7)
      ];
      await bench.run('local write ($scaleRows rows)',
          () => ctx.manager.saveMany(items: items, userId: 'u1'),
          ops: scaleRows);
      final result = await bench.run('full sync push ($scaleRows ops)',
          () => ctx.manager.synchronize('u1'),
          ops: scaleRows);
      expect(result.failedCount, 0);
      expect(ctx.server.storage['u1']?.length, scaleRows);
    });

    testWidgets('cursor delta pulls only the $changedRows changed rows',
        (tester) async {
      final seeder = await ctx.seeder();
      for (var i = 0; i < changedRows; i++) {
        final current = (await ctx.local.read('s$i', userId: 'u1'))!;
        await seeder.update(current.copyWith(
          title: 'delta $i',
          version: current.version + 1,
          modifiedAt: DateTime.now().add(const Duration(seconds: 2)),
        ));
      }
      ctx.server.pokeMetadata('u1');

      final mark = ctx.server.requestLog.length;
      final result = await bench.run(
        'cursor delta pull ($changedRows of $scaleRows)',
        () => ctx.manager.synchronize('u1'),
        ops: changedRows,
      );
      expect(result.failedCount, 0);
      for (var i = 0; i < changedRows; i++) {
        expect((await ctx.local.read('s$i', userId: 'u1'))?.title, 'delta $i');
      }
      final requests = ctx.server.requestLog.sublist(mark);
      expect(requests.any((r) => r.startsWith('GET /changes')), isTrue,
          reason: 'the delta cycle must use the cursor change feed');
      expect(requests.contains('GET /entities'), isFalse,
          reason: 'no full-table pull once a cursor is established');
    });

    testWidgets('idle cycle stays flat with $scaleRows rows', (tester) async {
      final mark = ctx.server.requestLog.length;
      final result = await bench.run(
          'idle cycle at $scaleRows rows', () => ctx.manager.synchronize('u1'));
      expect(result.failedCount, 0);
      expect(result.syncedCount, 0);
      expect(ctx.server.requestLog.length - mark, lessThanOrEqualTo(4),
          reason:
              'an idle cycle must stay O(1) in requests regardless of dataset size');
    });
  });

  group('CRDT · collaborative text (backend-independent)', () {
    testWidgets('RgaText typing and two-replica merge converge',
        (tester) async {
      bench.section = 'crdt';
      var doc = RgaText(replicaId: 'device-a');
      await bench.run('RgaText append (300 chars)', () async {
        for (var i = 0; i < 300; i++) {
          doc = doc.insert(doc.length, 'x');
        }
      }, ops: 300);
      expect(doc.length, 300);

      var other = RgaText.fromMap(doc.toMap(), replicaId: 'device-b');
      doc = doc.insert(0, 'A');
      other = other.insert(other.length, 'B');
      await bench.run('RgaText merge (divergent replicas)', () async {
        doc = doc.merge(other);
        other = other.merge(doc);
      });
      expect(doc.value, other.value);
      expect(doc.value.startsWith('A'), isTrue);
      expect(doc.value.endsWith('B'), isTrue);
    });
  });

  group('report', () {
    testWidgets('publish benchmark table', (tester) async {
      bench.printReport();
      binding.reportData = {'datum_e2e_benchmarks': bench.toReport()};
    });
  });
}

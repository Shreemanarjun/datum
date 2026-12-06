import 'package:datum/datum.dart';
import 'package:test/test.dart';

import 'conformance_entity.dart';
import 'in_memory_remote_adapter.dart';
import 'sync_stack_conformance.dart' show TestConnectivityChecker;

/// [ConformanceEntity] as an updated app stores it: `name` is now `title`,
/// and `priority` is new.
class _UpgradedEntity extends ConformanceEntity {
  _UpgradedEntity._(ConformanceEntity old, this.priority)
    : super(
        id: old.id,
        userId: old.userId,
        name: old.name,
        value: old.value,
        modifiedAt: old.modifiedAt,
        createdAt: old.createdAt,
        version: old.version,
        isDeleted: old.isDeleted,
      );

  factory _UpgradedEntity.fromMap(Map<String, dynamic> map) => _UpgradedEntity._(
    ConformanceEntity.fromMap({...map, 'name': map['title']}),
    (map['priority'] as num?)?.toInt() ?? 0,
  );

  final int priority;

  @override
  Map<String, dynamic> toDatumMap({MapTarget target = MapTarget.local}) => {
    ...super.toDatumMap(target: target)..remove('name'),
    'title': name,
    'priority': priority,
  };

  @override
  Map<String, dynamic>? diff(covariant DatumEntityInterface oldVersion) {
    final delta = super.diff(oldVersion);
    if (delta != null && delta.containsKey('name')) delta['title'] = delta.remove('name');
    return delta;
  }
}

/// Runs the Datum **migration conformance suite** against a local adapter.
///
/// Certifies that datum's migration machinery ([SchemaMigration] chains run
/// through [MigrationExecutor], or [SqlMigrationExecutor] on SQL stores)
/// behaves correctly on the adapter under test:
///
/// - a valid chain transforms data, stamps the target version, and flips
///   `needsMigration` to false;
/// - an invalid chain (gap) fails fast without touching data or version;
/// - a mid-chain failure restores the original data and version (snapshot
///   restore on the map path, transaction rollback on the SQL path);
/// - a partially-migrated store resumes from its stored version without
///   re-running earlier steps;
/// - with [reopenLocal], a successful migration is run-once across a
///   simulated app relaunch;
/// - the migration history (`getMigrationHistory`) lists every applied step
///   in order, records a failing step as failed, and survives a relaunch;
/// - with [upgradeLocal] (reopens the same store with the given `fromMap`),
///   operations queued before an app update are migrated with the rows (the
///   update renames `name` to `title` and adds `priority`) and upload in the
///   new shape; a failed migration leaves them as they were.
///
/// Every test receives a fresh adapter from [createLocal] (already
/// initialized) seeded with two [ConformanceEntity] rows, and disposes it
/// afterwards ([destroyLocal] runs after dispose for extra teardown).
///
/// The suite's standard chain is v0 -> v1 (transform `value` by +100, SQL
/// counterpart `value + 100`) then v1 -> v2 (add `archived`, default false).
/// On the map path over typed adapters the added column may not survive the
/// entity round-trip, so the suite asserts on version + transformed values
/// and only asserts the added column where `getAllRawData` shows it.
///
/// Map path (schemaless stores — Hive, in-memory):
///
/// ```dart
/// runMigrationConformanceTests(
///   name: 'HiveLocalAdapter',
///   createLocal: () async { ... },
///   reopenLocal: () async { /* same box name */ },
/// );
/// ```
///
/// SQL path (adapters mixing in [RawQueryCapable]) — pass [sqlPath] and the
/// adapter's [table] so the chain runs as real `ALTER TABLE`/`UPDATE`
/// statements:
///
/// ```dart
/// runMigrationConformanceTests(
///   name: 'SqliteLocalAdapter',
///   createLocal: () async { ... },
///   sqlPath: true,
///   table: 'conformance_migration',
/// );
/// ```
// Scenarios: store.migration (packages/datum/doc/SYNC_SCENARIOS.md)
void runMigrationConformanceTests({
  required String name,
  required Future<LocalAdapter<ConformanceEntity>> Function() createLocal,
  Future<void> Function(LocalAdapter<ConformanceEntity> adapter)? destroyLocal,
  Future<LocalAdapter<ConformanceEntity>> Function()? reopenLocal,
  Future<LocalAdapter<ConformanceEntity>> Function(ConformanceEntity Function(Map<String, dynamic> map) fromMap)? upgradeLocal,
  bool sqlPath = false,
  String? table,
}) {
  if (sqlPath && table == null) {
    throw ArgumentError.notNull(
      'table (required when sqlPath is true: SqlMigrationExecutor needs the '
      'table its ALTER TABLE/UPDATE statements target)',
    );
  }

  group('$name migration conformance', () {
    final logger = DatumLogger(enabled: false);
    late LocalAdapter<ConformanceEntity> adapter;

    setUp(() async {
      adapter = await createLocal();
      await adapter.create(
        ConformanceEntity.make('m1', name: 'first', value: 1),
      );
      await adapter.create(
        ConformanceEntity.make('m2', name: 'second', value: 9),
      );
    });

    tearDown(() async {
      await adapter.dispose();
      await destroyLocal?.call(adapter);
    });

    /// The standard conformance chain: transform then add.
    List<SchemaMigration> standardChain() => [
      SchemaMigration(
        fromVersion: 0,
        toVersion: 1,
        operations: [
          ColumnOperation.transform(
            'value',
            (value, _) => (value as num).toInt() + 100,
            sqlExpression: 'value + 100',
          ),
        ],
      ),
      SchemaMigration(
        fromVersion: 1,
        toVersion: 2,
        operations: [ColumnOperation.add('archived', defaultValue: false)],
      ),
    ];

    /// Step 1 succeeds, step 2 fails — per-path failure mechanics.
    List<SchemaMigration> failingChain() => [
      standardChain().first,
      SchemaMigration(
        fromVersion: 1,
        toVersion: 2,
        operations: [
          if (sqlPath)
            // Statement generation succeeds; execution hits a missing
            // column, so the adapter's transaction must roll back.
            ColumnOperation.row(
              (row) => row,
              sql: ['UPDATE $table SET nonexistent_col = 1'],
            )
          else
            ColumnOperation.row(
              (row) =>
                  throw StateError('simulated mid-chain migration failure'),
            ),
        ],
      ),
    ];

    /// Builds the executor matching the adapter's migration path.
    ({
      Future<bool> Function() needsMigration,
      Future<MigrationResult> Function() execute,
    })
    executorFor(List<SchemaMigration> migrations, {int targetVersion = 2}) {
      if (sqlPath) {
        final executor = SqlMigrationExecutor<ConformanceEntity>(
          localAdapter: adapter,
          table: table!,
          migrations: migrations,
          targetVersion: targetVersion,
          logger: logger,
        );
        return (
          needsMigration: executor.needsMigration,
          execute: executor.execute,
        );
      }
      final executor = MigrationExecutor<ConformanceEntity>(
        localAdapter: adapter,
        migrations: migrations,
        targetVersion: targetVersion,
        logger: logger,
      );
      return (
        needsMigration: executor.needsMigration,
        execute: executor.execute,
      );
    }

    /// The seeded entities' `value`s, ordered by id (`m1` then `m2`).
    Future<List<int>> storedValues() async {
      final all = await adapter.readAll(userId: 'conformance-user');
      final sorted = [...all]..sort((a, b) => a.id.compareTo(b.id));
      return sorted.map((e) => e.value).toList();
    }

    /// Asserts the added `archived` column on every row — but only where the
    /// adapter's raw representation actually shows it (typed map-path
    /// adapters may drop columns the entity does not model).
    Future<void> expectArchivedWhereVisible() async {
      final raw = await adapter.getAllRawData();
      if (raw.isEmpty || !raw.first.containsKey('archived')) return;
      for (final row in raw) {
        expect(
          row['archived'],
          anyOf(false, 0),
          reason: 'added column must carry its default on every row',
        );
      }
    }

    test(
      'valid chain transforms values, stamps the target version, and flips needsMigration',
      () async {
        final executor = executorFor(standardChain());
        expect(await executor.needsMigration(), isTrue);

        final result = await executor.execute();

        expect(result.success, isTrue, reason: '${result.migrationError}');
        expect(await storedValues(), [
          101,
          109,
        ], reason: 'v0 -> v1 transform applied once to every row');
        expect(
          await adapter.getStoredSchemaVersion(),
          2,
          reason: 'version stamped at target',
        );
        expect(await executor.needsMigration(), isFalse);
        await expectArchivedWhereVisible();
      },
    );

    test(
      'invalid chain (gap) fails fast with no data or version change',
      () async {
        // v1 -> v2 is missing: the plan cannot reach the target.
        final executor = executorFor([
          standardChain().first,
          SchemaMigration(
            fromVersion: 2,
            toVersion: 3,
            operations: [ColumnOperation.add('never', defaultValue: 0)],
          ),
        ], targetVersion: 3);

        final result = await executor.execute();

        expect(result.success, isFalse);
        expect(result.migrationError, isA<MigrationException>());
        expect(await storedValues(), [
          1,
          9,
        ], reason: 'an unresolvable plan must not touch the store');
        expect(
          await adapter.getStoredSchemaVersion(),
          0,
          reason: 'version untouched by an invalid plan',
        );
      },
    );

    test('mid-chain failure restores original data and version', () async {
      final executor = executorFor(failingChain());

      final result = await executor.execute();

      expect(result.success, isFalse);
      expect(result.migrationError, isNotNull);
      expect(await storedValues(), [
        1,
        9,
      ], reason: 'step 1\'s transform must not survive step 2\'s failure');
      expect(
        await adapter.getStoredSchemaVersion(),
        0,
        reason: 'version must roll back with the data',
      );
    });

    test('migration history lists every applied step, in order', () async {
      expect(await adapter.getMigrationHistory(), isEmpty);
      final before = DateTime.now().toUtc().subtract(const Duration(seconds: 1));

      final result = await executorFor(standardChain()).execute();
      expect(result.success, isTrue, reason: '${result.migrationError}');

      final history = await adapter.getMigrationHistory();
      expect(
        [for (final r in history) (r.fromVersion, r.toVersion, r.succeeded)],
        [(0, 1, true), (1, 2, true)],
      );
      for (final record in history) {
        expect(record.name, isNotEmpty);
        expect(record.appliedAt.isAfter(before), isTrue);
        expect(record.error, isNull);
        if (!sqlPath) expect(record.rowCount, 2);
      }

      // A no-op re-run adds nothing.
      await executorFor(standardChain()).execute();
      expect(await adapter.getMigrationHistory(), hasLength(2));
    });

    test('a failed chain records only the failing step, as failed', () async {
      final result = await executorFor(failingChain()).execute();
      expect(result.success, isFalse);

      final history = await adapter.getMigrationHistory();
      expect(history, hasLength(1), reason: 'the rolled-back first step is not "applied"');
      expect((history.single.fromVersion, history.single.toVersion), (1, 2));
      expect(history.single.succeeded, isFalse);
      expect(history.single.error, isNotEmpty);
    });

    test('resume from stored version runs only the remaining steps', () async {
      // Simulate a store that already completed v0 -> v1 (values NOT yet
      // transformed by this run's chain — only steps >= 1 may execute).
      await adapter.setStoredSchemaVersion(1);

      final executor = executorFor(standardChain());
      expect(await executor.needsMigration(), isTrue);

      final result = await executor.execute();

      expect(result.success, isTrue, reason: '${result.migrationError}');
      expect(await storedValues(), [
        1,
        9,
      ], reason: 'the v0 -> v1 transform must not run again on a v1 store');
      expect(await adapter.getStoredSchemaVersion(), 2);
      expect(await executor.needsMigration(), isFalse);
      await expectArchivedWhereVisible();
    });

    if (reopenLocal != null) {
      test('a successful migration runs once across an app relaunch', () async {
        final first = executorFor(standardChain());
        final result = await first.execute();
        expect(result.success, isTrue, reason: '${result.migrationError}');
        expect(await storedValues(), [101, 109]);

        // Simulated relaunch: fresh adapter over the same store.
        await adapter.dispose();
        adapter = await reopenLocal();

        final second = executorFor(standardChain());
        expect(
          await second.needsMigration(),
          isFalse,
          reason: 'the stored version must survive the relaunch',
        );

        final rerun = await second.execute();
        expect(rerun.success, isTrue);
        expect(await storedValues(), [
          101,
          109,
        ], reason: 'a second launch must be a no-op, not another +100');
        expect(await adapter.getStoredSchemaVersion(), 2);
        expect(
          [for (final r in await adapter.getMigrationHistory()) r.toVersion],
          [1, 2],
          reason: 'the migration history must survive the relaunch',
        );
      });
    }

    if (upgradeLocal != null) {
      _queuedOperationTests(
        local: () => adapter,
        reopen: (fromMap) async => adapter = await upgradeLocal(fromMap),
        migrate: (migrations, targetVersion) => executorFor(migrations, targetVersion: targetVersion).execute(),
        failingChain: failingChain,
      );
    }
  });
}

typedef _Decoder = ConformanceEntity Function(Map<String, dynamic> map);

/// The tests for operations queued when a migration runs. [reopen] opens the
/// store again with a decoder, [migrate] runs a chain on the open store.
void _queuedOperationTests({
  required LocalAdapter<ConformanceEntity> Function() local,
  required Future<LocalAdapter<ConformanceEntity>> Function(_Decoder fromMap) reopen,
  required Future<MigrationResult> Function(List<SchemaMigration> migrations, int targetVersion) migrate,
  required List<SchemaMigration> Function() failingChain,
}) {
  const user = 'conformance-user';
  final backend = InMemoryRemoteBackend();
  final managers = <DatumManager<ConformanceEntity>>[];
  late TestConnectivityChecker connectivity;

  setUp(() {
    backend.reset();
    connectivity = TestConnectivityChecker();
  });

  tearDown(() async {
    for (final manager in managers) {
      await manager.dispose();
    }
    managers.clear();
    await connectivity.dispose();
  });

  /// A manager over the open store whose remote reads rows with [fromMap].
  Future<DatumManager<ConformanceEntity>> boot(
    _Decoder fromMap, {
    int schemaVersion = 0,
  }) async {
    final manager = DatumManager<ConformanceEntity>(
      localAdapter: local(),
      remoteAdapter: InMemoryRemoteAdapter<ConformanceEntity>(backend: backend, fromMap: fromMap),
      connectivity: connectivity,
      datumConfig: DatumConfig<ConformanceEntity>(enableLogging: false, schemaVersion: schemaVersion),
    );
    await manager.initialize();
    managers.add(manager);
    return manager;
  }

  /// Before the update: syncs a, b and c, queues offline a create, an edit
  /// (a delta), a delete and a parked edit, then closes. Returns the queue.
  Future<List<DatumSyncOperation<ConformanceEntity>>> queueOffline() async {
    final manager = await boot(ConformanceEntity.fromMap);
    final adapter = local();
    for (final id in ['a', 'b', 'c']) {
      await manager.push(item: ConformanceEntity.make(id, name: 'name-$id', value: 1), userId: user);
    }
    expect((await manager.synchronize(user)).failedCount, 0);
    expect(backend.rows[user]?.keys, unorderedEquals(['a', 'b', 'c']));

    connectivity.setOnline(false);
    await manager.push(item: ConformanceEntity.make('d', name: 'name-d', value: 4), userId: user);
    await manager.push(item: (await adapter.read('a', userId: user))!.copyWith(name: 'edited-a'), userId: user);
    // A hard delete: the queue then holds one operation of each kind.
    await manager.delete(id: 'b', userId: user, behavior: DeleteBehavior.hardDelete);
    await manager.push(item: (await adapter.read('c', userId: user))!.copyWith(name: 'edited-c'), userId: user);
    final last = (await adapter.getPendingOperations(user)).last;
    await adapter.addPendingOperation(user, last.copyWith(parkedError: 'rejected', retryCount: 2));

    final queue = await adapter.getPendingOperations(user);
    expect(
      [for (final op in queue) (op.type, op.entityId)],
      [
        (DatumOperationType.create, 'd'),
        (DatumOperationType.update, 'a'),
        (DatumOperationType.delete, 'b'),
        (DatumOperationType.update, 'c'),
      ],
    );
    expect(queue[1].delta, containsPair('name', 'edited-a'), reason: 'the edit is queued as a delta');
    await manager.dispose();
    return queue;
  }

  test('operations queued before an app update are migrated with the rows and upload in the new shape', () async {
    final before = await queueOffline();

    // The app update: the same store, read in the new shape.
    final adapter = await reopen(_UpgradedEntity.fromMap);
    final update = SchemaMigration(
      fromVersion: 0,
      toVersion: 1,
      operations: [
        ColumnOperation.rename('name', to: 'title'),
        ColumnOperation.add('priority', defaultValue: 3),
      ],
    );
    final result = await migrate([update], 1);
    expect(result.success, isTrue, reason: '${result.migrationError}');

    Object identity(DatumSyncOperation<ConformanceEntity> op) =>
        (op.id, op.type, op.entityId, op.retryCount, op.parkedError, op.baseVersion, op.timestamp.millisecondsSinceEpoch);
    final after = await adapter.getPendingOperations(user);
    expect(after.map(identity), before.map(identity), reason: 'the same operations, in the same order');
    expect((after.last.isParked, after.last.retryCount), (true, 2), reason: 'the parked operation stays parked');
    expect(after.map((op) => op.delta), everyElement(isNull), reason: 'a delta written for the old schema is not sent');
    expect(after.map((op) => op.data?.name), ['name-d', 'edited-a', anyOf(isNull, 'name-b'), 'edited-c']);

    final raw = await (adapter as PendingQueueMigrationCapable).getRawPendingOperations();
    expect(raw.map((op) => op['id']), before.map((op) => op.id));
    for (final data in raw.map((op) => op['data'] as Map?).nonNulls) {
      expect(data.containsKey('name'), isFalse, reason: 'the old key is gone from the payload');
      expect(data['title'], isNotEmpty);
      expect(data['priority'], 3, reason: 'the added field carries its default');
    }
    final rows = {for (final row in await adapter.readAll(userId: user)) row.id: row};
    expect(
      [for (final id in ['m1', 'a', 'c', 'd']) (rows[id]!.name, (rows[id]! as _UpgradedEntity).priority)],
      [('first', 3), ('edited-a', 3), ('edited-c', 3), ('name-d', 3)],
      reason: 'the rows are migrated too',
    );

    // The server takes the new shape with the update.
    backend.rows[user]!.updateAll((_, row) => update.migrate(row));
    connectivity.setOnline(true);
    final manager = await boot(_UpgradedEntity.fromMap, schemaVersion: 1);
    expect((await manager.synchronize(user)).failedCount, 0);
    expect(
      [for (final op in await manager.getPendingOperations(user)) (op.entityId, op.isParked)],
      [('c', true)],
      reason: 'everything but the parked operation is uploaded',
    );
    expect(await manager.retryParkedOperations(user), 1);
    expect((await manager.synchronize(user)).failedCount, 0);
    expect(await manager.getPendingOperations(user), isEmpty);

    expect(
      {
        for (final MapEntry(key: id, value: row) in backend.rows[user]!.entries)
          id: (row['title'], row['priority'], row.containsKey('name')),
      },
      {'a': ('edited-a', 3, false), 'c': ('edited-c', 3, false), 'd': ('name-d', 3, false)},
      reason: 'the remote holds the rows in the new shape; b is deleted',
    );
  });

  test('a failed migration leaves the rows and the queued operations as they were', () async {
    await queueOffline();
    final adapter = await reopen(ConformanceEntity.fromMap);
    final queue = adapter as PendingQueueMigrationCapable;
    final rows = await adapter.getAllRawData();
    final queued = await queue.getRawPendingOperations();
    expect(queued, hasLength(4));

    final result = await migrate(failingChain(), 2);

    expect(result.success, isFalse);
    expect(await adapter.getAllRawData(), unorderedEquals(rows));
    expect(await queue.getRawPendingOperations(), queued);
    expect(await adapter.getStoredSchemaVersion(), 0);
  });
}

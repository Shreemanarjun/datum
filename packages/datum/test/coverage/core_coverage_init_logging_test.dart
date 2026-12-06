import 'package:datum/datum.dart';
import 'package:mocktail/mocktail.dart';
import 'package:test/test.dart';

import '../core/non_relational_test_entity.dart';
import '../mocks/mock_adapters.dart';
import '../mocks/mock_connectivity_checker.dart';
import '../mocks/test_entity.dart';

class _NoopMiddleware extends DatumMiddleware<TestEntity> {}

class _EntityObserver extends DatumObserver<TestEntity> {}

class _GlobalObserver extends GlobalDatumObserver {}

/// A request strategy that is neither Sequential nor SkipConcurrent, to hit
/// the "custom request strategy" logging branch.
class _CustomRequestStrategy implements DatumSyncRequestStrategy {
  const _CustomRequestStrategy();

  @override
  Future<T> execute<T>(
    Future<T> Function() action, {
    required bool Function() isSyncInProgress,
    required T Function() onSkipped,
  }) =>
      action();

  @override
  void dispose() {}
}

/// A local adapter whose user discovery fails, to exercise the warning path
/// in the pending-operations summary.
class _ThrowingUserIdsAdapter extends MockLocalAdapter<TestEntity> {
  _ThrowingUserIdsAdapter() : super(fromJson: TestEntity.fromJson);

  @override
  Future<List<String>> getAllUserIds() async => throw StateError('cannot list users');
}

MockConnectivityChecker _connectivity() {
  final checker = MockConnectivityChecker();
  when(() => checker.isConnected).thenAnswer((_) async => true);
  when(() => checker.onStatusChange).thenAnswer((_) => const Stream<bool>.empty());
  return checker;
}

void main() {
  tearDown(() async {
    if (Datum.instanceOrNull != null) {
      await Datum.instance.dispose();
    }
    Datum.resetForTesting();
  });

  group('TypeSafeManagerRegistry guards', () {
    test('get<DatumEntityInterface>() rejects the base interface', () {
      final registry = TypeSafeManagerRegistry();
      expect(
        () => registry.get<DatumEntityInterface>(),
        throwsA(isA<ArgumentError>().having((e) => e.message, 'message', contains('Cannot use DatumEntityInterface directly'))),
      );
    });

    test('getByType(DatumEntityInterface) rejects the base interface', () {
      final registry = TypeSafeManagerRegistry();
      expect(
        () => registry.getByType(DatumEntityInterface),
        throwsA(isA<ArgumentError>().having((e) => e.message, 'message', contains('Cannot use DatumEntityInterface directly'))),
      );
    });
  });

  group('type utilities', () {
    test('sameTypes matches identical types and rejects different ones', () {
      expect(sameTypes<String, String>(), isTrue);
      expect(sameTypes<TestEntity, TestEntity>(), isTrue);
      expect(sameTypes<String, int>(), isFalse);
      // Sub-typing alone is not "the same type".
      expect(sameTypes<DatumEntityInterface, TestEntity>(), isFalse);
    });
  });

  group('Datum.initialize logging variants', () {
    test('logs targeted initial user, pullThenPush, parallel/skip strategies, clearAndFetch, observers and middlewares', () async {
      final sink = CollectingLogSink();
      final logger = DatumLogger(colors: false, sink: sink);

      final result = await Datum.initialize(
        config: DatumConfig(
          autoStartSync: true,
          initialUserId: () async => 'auto-user',
          coldStartConfig: const ColdStartConfig(strategy: ColdStartStrategy.disabled),
          defaultSyncDirection: SyncDirection.pullThenPush,
          syncExecutionStrategy: const ParallelStrategy(),
          syncRequestStrategy: const SkipConcurrentStrategy(),
          defaultUserSwitchStrategy: UserSwitchStrategy.clearAndFetch,
        ),
        connectivityChecker: _connectivity(),
        logger: logger,
        observers: [_GlobalObserver()],
        registrations: [
          DatumRegistration<TestEntity>(
            localAdapter: MockLocalAdapter<TestEntity>(fromJson: TestEntity.fromJson),
            remoteAdapter: MockRemoteAdapter<TestEntity>(fromJson: TestEntity.fromJson),
            middlewares: [_NoopMiddleware()],
            observers: [_EntityObserver()],
          ),
        ],
      );

      expect(result.isSuccess(), isTrue);
      final logOutput = sink.messages.join('\n');
      // initialUserId is a callback: the log shows who it names, not the
      // closure.
      expect(logOutput, contains('Targeting initial user: auto-user'));
      expect(logOutput, isNot(contains('Closure')));
      expect(logOutput, contains('Remote changes will be pulled before pushing local changes'));
      expect(logOutput, contains('processed in parallel batches'));
      expect(logOutput, contains('skipped if a sync is already in progress'));
      expect(logOutput, contains('Clears new user\'s local data'));
      expect(logOutput, contains('Global Observers Registered (1)'));
      expect(logOutput, contains('Middlewares (1)'));
      expect(logOutput, contains('Observers (1)'));
    });

    test('logs user discovery, pushOnly, custom request strategy, promptIfUnsyncedData and non-relational entity', () async {
      final sink = CollectingLogSink();
      final logger = DatumLogger(colors: false, sink: sink);

      final result = await Datum.initialize(
        config: const DatumConfig(
          autoStartSync: true,
          coldStartConfig: ColdStartConfig(strategy: ColdStartStrategy.disabled),
          defaultSyncDirection: SyncDirection.pushOnly,
          syncRequestStrategy: _CustomRequestStrategy(),
          defaultUserSwitchStrategy: UserSwitchStrategy.promptIfUnsyncedData,
        ),
        connectivityChecker: _connectivity(),
        logger: logger,
        registrations: [
          DatumRegistration<NonRelationalTestEntity>(
            localAdapter: MockLocalAdapter<NonRelationalTestEntity>(),
            remoteAdapter: MockRemoteAdapter<NonRelationalTestEntity>(),
          ),
        ],
      );

      expect(result.isSuccess(), isTrue);
      final logOutput = sink.messages.join('\n');
      expect(logOutput, contains('Discovering all local users to sync'));
      expect(logOutput, contains('Only local changes will be pushed to the remote'));
      expect(logOutput, contains('Using custom request strategy'));
      expect(logOutput, contains('Fails switch if previous user has unsynced data'));
      expect(logOutput, contains('Relational: false'));
    });

    test('logs pullOnly, keepLocal, last sync time and transferred data for known users', () async {
      final sink = CollectingLogSink();
      final logger = DatumLogger(colors: false, sink: sink);

      final localAdapter = MockLocalAdapter<TestEntity>(fromJson: TestEntity.fromJson);
      localAdapter.addLocalItem('u1', TestEntity.create('e1', 'u1', 'One'));
      await localAdapter.updateSyncMetadata(
        DatumSyncMetadata(
          userId: 'u1',
          lastSyncTime: DateTime.now().subtract(const Duration(minutes: 5)),
        ),
        'u1',
      );
      await localAdapter.saveLastSyncResult(
        'u1',
        const DatumSyncResult<TestEntity>(
          userId: 'u1',
          duration: Duration(seconds: 1),
          syncedCount: 1,
          failedCount: 0,
          conflictsResolved: 0,
          pendingOperations: [],
          totalBytesPushed: 2048,
          totalBytesPulled: 1024,
          bytesPushedInCycle: 512,
          bytesPulledInCycle: 256,
        ),
      );

      final result = await Datum.initialize(
        config: const DatumConfig(
          defaultSyncDirection: SyncDirection.pullOnly,
          defaultUserSwitchStrategy: UserSwitchStrategy.keepLocal,
        ),
        connectivityChecker: _connectivity(),
        logger: logger,
        registrations: [
          DatumRegistration<TestEntity>(
            localAdapter: localAdapter,
            remoteAdapter: MockRemoteAdapter<TestEntity>(fromJson: TestEntity.fromJson),
          ),
        ],
      );

      expect(result.isSuccess(), isTrue);
      final logOutput = sink.messages.join('\n');
      expect(logOutput, contains('Only remote changes will be pulled to local'));
      expect(logOutput, contains('Switches user without any data modifications'));
      // Last sync time was present, so the "ago" branch is used.
      expect(logOutput, contains('ago'));
      expect(logOutput, isNot(contains('Never synced')));
      // Byte counters from the persisted last sync result.
      expect(logOutput, contains('Total Data: ↑2.00 KB / ↓1.00 KB'));
      expect(logOutput, contains('Last Sync: ↑0.50 KB / ↓0.25 KB'));
    });

    test('logs pushThenPull, an initial user that cannot be resolved, and the latest sync among the stores', () async {
      final sink = CollectingLogSink();
      final local = InMemoryLocalAdapter<TestEntity>(fromMap: TestEntity.fromJson);
      await local.initialize();
      await local.create(TestEntity.create('e1', 'u1', 'One'));
      await local.updateSyncMetadata(DatumSyncMetadata(userId: 'u1', lastSyncTime: DateTime.now().subtract(const Duration(minutes: 5))), 'u1');
      // Another entity type of the same user synced more recently.
      final other = MockLocalAdapter<NonRelationalTestEntity>();
      await other.updateSyncMetadata(DatumSyncMetadata(userId: 'u1', lastSyncTime: DateTime.now().subtract(const Duration(minutes: 1))), 'u1');

      final result = await Datum.initialize(
        config: DatumConfig(
          autoStartSync: true,
          coldStartConfig: const ColdStartConfig(strategy: ColdStartStrategy.disabled),
          defaultSyncDirection: SyncDirection.pushThenPull,
          initialUserId: () async => throw StateError('session store is locked'),
        ),
        connectivityChecker: _connectivity(),
        logger: DatumLogger(colors: false, sink: sink),
        registrations: [
          DatumRegistration<TestEntity>(localAdapter: local, remoteAdapter: MockRemoteAdapter<TestEntity>(fromJson: TestEntity.fromJson)),
          DatumRegistration<NonRelationalTestEntity>(localAdapter: other, remoteAdapter: MockRemoteAdapter<NonRelationalTestEntity>()),
        ],
      );

      expect(result.isSuccess(), isTrue, reason: '${result.errorOrNull}');
      final logOutput = sink.messages.join('\n');
      expect(logOutput, contains('Local changes will be pushed before pulling remote changes'));
      expect(logOutput, contains('unknown (Bad state: session store is locked)'));
      expect(logOutput, contains('Last Sync: 1m ago'));
      expect(logOutput, isNot(contains('Never synced')));
    });

    test('the summary adds up every entity type and closes each branch once', () async {
      final sink = CollectingLogSink();
      final logger = DatumLogger(colors: false, sink: sink);
      DatumSyncResult<E> moved<E extends DatumEntityInterface>(int pushed, int pulled) => DatumSyncResult<E>(
            userId: 'u1',
            duration: const Duration(seconds: 1),
            syncedCount: 1,
            failedCount: 0,
            conflictsResolved: 0,
            pendingOperations: const [],
            totalBytesPushed: pushed,
            totalBytesPulled: pulled,
          );
      final first = MockLocalAdapter<TestEntity>(fromJson: TestEntity.fromJson)..addLocalItem('u1', TestEntity.create('e1', 'u1', 'One'));
      await first.saveLastSyncResult('u1', moved<TestEntity>(2048, 0));
      final second = MockLocalAdapter<NonRelationalTestEntity>(fromJson: (map) => NonRelationalTestEntity.create(map['id'] as String, 'u1', map['name'] as String))
        ..addLocalItem('u1', NonRelationalTestEntity.create('n1', 'u1', 'Two'));
      await second.saveLastSyncResult('u1', moved<NonRelationalTestEntity>(1024, 4096));

      final result = await Datum.initialize(
        config: const DatumConfig(),
        connectivityChecker: _connectivity(),
        logger: logger,
        registrations: [
          DatumRegistration<TestEntity>(localAdapter: first, remoteAdapter: MockRemoteAdapter<TestEntity>(fromJson: TestEntity.fromJson)),
          DatumRegistration<NonRelationalTestEntity>(localAdapter: second, remoteAdapter: _GuardedRemote()),
        ],
      );
      expect(result.isSuccess(), isTrue);
      final log = sink.messages.join('\n');

      // What two uploads at the same moment end as depends on the remote.
      expect('🛡️  Overlapping uploads:'.allMatches(log), hasLength(2), reason: 'one per entity type');
      expect(log, contains('Overlapping uploads: the last one stays unless rows carry a vector clock (the remote adapter is not GuardedWriteCapable)'));
      expect(log, contains('Overlapping uploads: refused by the remote, then resolved'));
      // And so does how much a pull has to read.
      expect('📥 Pulls:'.allMatches(log), hasLength(2), reason: 'one per entity type');
      expect(log, contains('Pulls: the whole table whenever something changed (the remote adapter is neither CursorSyncCapable nor DeltaSyncCapable)'));
      expect(log, contains('Pulls: changes since the last sync (by timestamp); a full read comes a page at a time'));

      // The first entity type alone pulled nothing; the user pulled 4 KB.
      expect(log, contains('Total Data: ↑3.00 KB / ↓4.00 KB'));
      // Items that have a sibling after them branch, the last one closes.
      expect(log, contains('├─ 🧩 Entity: TestEntity'));
      expect(log, contains('└─ 🧩 Entity: NonRelationalTestEntity'));
      expect(log, contains('├─ ✨ Manager for TestEntity ready.'));
      expect(log, contains('└─ ✨ Manager for NonRelationalTestEntity ready.'));
      expect(log, isNot(contains('└─ 🔧 Custom Config')), reason: 'a line always follows it');
      expect('🤝 Relational:'.allMatches(log), hasLength(2), reason: 'one per entity type, as its last line');
      expect(log, contains('└─ 🤝 Relational: true\n'));
      expect(log, contains('└─ 🤝 Relational: false\n'));
    });

    test('warns when a local adapter cannot enumerate user ids', () async {
      final sink = CollectingLogSink();
      final logger = DatumLogger(colors: false, sink: sink);

      final result = await Datum.initialize(
        config: const DatumConfig(),
        connectivityChecker: _connectivity(),
        logger: logger,
        registrations: [
          DatumRegistration<TestEntity>(
            localAdapter: _ThrowingUserIdsAdapter(),
            remoteAdapter: MockRemoteAdapter<TestEntity>(fromJson: TestEntity.fromJson),
          ),
        ],
      );

      expect(result.isSuccess(), isTrue);
      final logOutput = sink.messages.join('\n');
      expect(logOutput, contains('Could not get user IDs from _ThrowingUserIdsAdapter'));
      expect(logOutput, contains('No local users found yet'));
    });

    test('initialize is idempotent: a second call returns the existing instance', () async {
      final first = await Datum.initialize(
        config: const DatumConfig(enableLogging: false),
        connectivityChecker: _connectivity(),
      );
      expect(first.isSuccess(), isTrue);

      final second = await Datum.initialize(
        config: const DatumConfig(enableLogging: false),
        connectivityChecker: _connectivity(),
      );

      expect(second.isSuccess(), isTrue);
      expect(identical(first.getSuccess(), second.getSuccess()), isTrue);
      expect(identical(second.getSuccess(), Datum.instance), isTrue);
    });
  });
}

class _GuardedRemote extends MockRemoteAdapter<NonRelationalTestEntity>
    with GuardedWriteCapable<NonRelationalTestEntity>, DeltaSyncCapable<NonRelationalTestEntity>, PagedReadCapable<NonRelationalTestEntity> {
  @override
  Future<List<NonRelationalTestEntity>> readSince(DateTime since, {String? userId, DatumSyncScope? scope}) => readAll(userId: userId, scope: scope);

  @override
  Future<({List<NonRelationalTestEntity> items, String? nextCursor})> readPage(String? cursor, {String? userId, DatumSyncScope? scope}) async =>
      (items: await readAll(userId: userId, scope: scope), nextCursor: null);

  @override
  Future<Set<String>> createAllIfAbsent(List<NonRelationalTestEntity> entities) async => const {};

  @override
  Future<void> patchIfUnchanged({required String id, required Map<String, dynamic> delta, required int baseVersion, String? userId}) async {}

  @override
  Future<void> deleteIfUnchanged(String id, {required int baseVersion, String? userId}) async {}
}

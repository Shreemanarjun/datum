import 'package:datum/datum.dart';
import 'package:test/test.dart';
import 'package:mocktail/mocktail.dart';
import 'dart:async';

import '../mocks/mock_connectivity_checker.dart';
import '../mocks/test_entity.dart';
import '../mocks/forward_bulk_writes.dart';

class MockedRemoteAdapter<T extends DatumEntityInterface> extends Mock implements RemoteAdapter<T> {}

class MockedLocalAdapter<T extends DatumEntityInterface> extends Mock with ForwardBulkWrites<T> implements LocalAdapter<T> {}

class MockDatumObserver<T extends DatumEntityInterface> extends Mock implements DatumObserver<T> {}

/// A custom logger for tests that omits stack traces for cleaner output.
class TestLogger extends DatumLogger {
  TestLogger() : super(enabled: true);

  @override
  void error(String message, [StackTrace? stackTrace]) {
    super.error(message); // Call the base method without the stack trace.
  }
}

void main() {
  group('Delta Sync Integration Tests', () {
    late DatumManager<TestEntity> manager;
    late MockedLocalAdapter<TestEntity> localAdapter;
    late MockedRemoteAdapter<TestEntity> remoteAdapter;
    late MockConnectivityChecker connectivityChecker;
    late MockDatumObserver<TestEntity> mockObserver;

    setUpAll(() {
      registerFallbackValue(TestEntity.create('fb', 'fb', 'fb'));
      registerFallbackValue(<String, dynamic>{});
      registerFallbackValue(const DatumSyncMetadata(userId: 'fb', dataHash: 'fb'));
      registerFallbackValue(
        DatumSyncOperation<TestEntity>(
          id: 'fb-op',
          userId: 'fb',
          entityId: 'fb-entity',
          type: DatumOperationType.create,
          timestamp: DateTime(0),
        ),
      );
      registerFallbackValue(
        DatumChangeDetail<TestEntity>(
          type: DatumOperationType.create,
          entityId: 'fb',
          userId: 'fb',
          timestamp: DateTime(0),
        ),
      );
      registerFallbackValue(
        const DatumSyncResult(
          userId: 'fallback',
          syncedCount: 0,
          failedCount: 0,
          conflictsResolved: 0,
          pendingOperations: <DatumSyncOperation<TestEntity>>[],
          duration: Duration.zero,
        ),
      );
      registerFallbackValue(
        DatumConflictContext(
          userId: 'fb',
          entityId: 'fb',
          type: DatumConflictType.bothModified,
          detectedAt: DateTime(0),
        ),
      );
    });

    Future<DatumManager<TestEntity>> setupManager({
      DatumConfig<TestEntity>? config,
    }) async {
      localAdapter = MockedLocalAdapter<TestEntity>();
      remoteAdapter = MockedRemoteAdapter<TestEntity>();
      connectivityChecker = MockConnectivityChecker();
      mockObserver = MockDatumObserver<TestEntity>();

      // Common stubs for local adapter
      when(() => localAdapter.initialize()).thenAnswer((_) async {});
      when(() => localAdapter.dispose()).thenAnswer((_) async {});

      when(
        () => localAdapter.read(any(), userId: any(named: 'userId')),
      ).thenAnswer((_) async => null);
      when(
        () => localAdapter.getPendingOperations(any()),
      ).thenAnswer((_) async => []);
      when(
        () => localAdapter.addPendingOperation(any(), any()),
      ).thenAnswer((_) async {});
      when(
        () => localAdapter.removePendingOperation(any()),
      ).thenAnswer((_) async {});
      when(
        () => localAdapter.getSyncMetadata(any()),
      ).thenAnswer((_) async => null as DatumSyncMetadata?);
      when(
        () => localAdapter.updateSyncMetadata(any(), any()),
      ).thenAnswer((_) async {});
      when(
        () => localAdapter.getStoredSchemaVersion(),
      ).thenAnswer((_) async => 0);
      when(
        () => localAdapter.readAll(userId: any(named: 'userId')),
      ).thenAnswer((_) async => []);
      when(
        () => localAdapter.getLastSyncResult(any()),
      ).thenAnswer((_) async => null);
      when(
        () => localAdapter.saveLastSyncResult(any(), any()),
      ).thenAnswer((_) async {});
      when(
        () => localAdapter.saveLastSyncResult(any(), any()),
      ).thenAnswer((_) async {});
      when(
        () => localAdapter.changeStream(),
      ).thenAnswer((_) => const Stream<DatumChangeDetail<TestEntity>>.empty());
      when(
        () => localAdapter.patch(
          id: any(named: 'id'),
          delta: any(named: 'delta'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer(
        (inv) async => TestEntity.create('patched', 'user1', 'Patched locally'),
      );

      // Stub observer methods to prevent tests from hanging.
      // Mocktail's default for async methods is a Future that never completes.
      when(() => mockObserver.onSyncStart()).thenAnswer((_) {});
      when(() => mockObserver.onSyncEnd(any())).thenAnswer((_) {});
      when(() => mockObserver.onCreateStart(any())).thenAnswer((_) {});
      when(() => mockObserver.onCreateEnd(any())).thenAnswer((_) {});
      when(() => mockObserver.onUpdateStart(any())).thenAnswer((_) {});
      when(() => mockObserver.onUpdateEnd(any())).thenAnswer((_) {});
      when(() => mockObserver.onDeleteStart(any())).thenAnswer((_) {});
      when(
        () => mockObserver.onDeleteEnd(any(), success: any(named: 'success')),
      ).thenAnswer((_) {});
      when(
        () => mockObserver.onConflictDetected(any(), any(), any()),
      ).thenAnswer((_) {});

      manager = DatumManager<TestEntity>(
        localAdapter: localAdapter, // Use the real mock adapter
        remoteAdapter: remoteAdapter,
        datumConfig: config ?? const DatumConfig(),
        connectivity: connectivityChecker,
        localObservers: [mockObserver],
        logger: TestLogger(),
      );

      // Stub required methods for the mock remote adapter
      when(() => connectivityChecker.isConnected).thenAnswer((_) async => true);
      when(
        () => remoteAdapter.changeStream,
      ).thenAnswer((_) => const Stream<DatumChangeDetail<TestEntity>>.empty());
      when(() => remoteAdapter.initialize()).thenAnswer((_) async {});
      when(() => remoteAdapter.dispose()).thenAnswer((_) async {});

      // Stub for pull phase to prevent null-future errors
      when(
        () => localAdapter.readByIds(any(), userId: any(named: 'userId')),
      ).thenAnswer((_) async => {});

      // Stub the patch method for remote adapter
      when(
        () => remoteAdapter.patch(
          id: any(named: 'id'),
          delta: any(named: 'delta'),
          userId: any(named: 'userId'),
        ),
      ).thenAnswer(
        (inv) async => TestEntity.create('patched', 'user1', 'Patched from remote'),
      );
      when(
        () => remoteAdapter.readAll(
          userId: any(named: 'userId'),
          scope: any(named: 'scope'),
        ),
      ).thenAnswer((_) async => []);
      when(
        () => remoteAdapter.updateSyncMetadata(any(), any()),
      ).thenAnswer((_) async {});
      when(
        () => remoteAdapter.getSyncMetadata(any()),
      ).thenAnswer((_) async => null as DatumSyncMetadata?);

      // Stub batch operations
      when(() => remoteAdapter.createAll(any())).thenAnswer((_) async {});
      when(() => remoteAdapter.updateAll(any())).thenAnswer((_) async {});
      when(
        () => remoteAdapter.deleteAll(any(), userId: any(named: 'userId')),
      ).thenAnswer((_) async {});

      await manager.initialize();
      return manager;
    }

    setUp(() async {
      await setupManager();
    });

    tearDown(() async {
      await manager.dispose();
    });

    test(
      'uses delta sync (patch) for updates to minimize network traffic',
      () async {
        // 1. ARRANGE: Create and sync an initial entity.
        final pendingOps = <DatumSyncOperation<TestEntity>>[];
        final initialEntity = TestEntity.create('delta-e1', 'user1', 'Initial');
        when(
          () => localAdapter.read(initialEntity.id, userId: 'user1'),
        ).thenAnswer((_) async => initialEntity);
        // The scripted store holds what its reads and patches return.
        var stored = initialEntity;
        when(() => localAdapter.readAll(userId: 'user1')).thenAnswer((_) async => [stored]);

        when(() => remoteAdapter.create(any())).thenAnswer((_) async {});
        when(() => localAdapter.removePendingOperation(any())).thenAnswer((
          inv,
        ) async {
          final opId = inv.positionalArguments.first as String;
          pendingOps.removeWhere((op) => op.id == opId);
        });

        // Stub getPendingOperations for this test
        final createOp = DatumSyncOperation<TestEntity>(
          id: 'op-delta-e1-create',
          userId: 'user1',
          entityId: initialEntity.id,
          type: DatumOperationType.create,
          timestamp: initialEntity.modifiedAt,
          data: initialEntity,
        );
        pendingOps.add(createOp);
        when(
          () => localAdapter.getPendingOperations('user1'),
        ).thenAnswer((_) async => pendingOps);

        await manager.push(item: initialEntity, userId: 'user1');
        await manager.synchronize('user1');

        // Verify it was pushed fully the first time.
        verify(() => remoteAdapter.create(any())).called(1);
        expect(await manager.getPendingCount('user1'), 0);

        // 2. ACT: Update only one field of the entity and push it.
        final updatedEntity = initialEntity.copyWith(name: 'Updated Name');
        when(
          () => localAdapter.patch(
            id: any(named: 'id'),
            delta: any(named: 'delta'),
            userId: any(named: 'userId'),
          ),
        ).thenAnswer((_) async => stored = updatedEntity);
        await manager.push(item: updatedEntity, userId: 'user1');

        // Update the stub to reflect the new pending 'update' operation.
        final updateOp = DatumSyncOperation<TestEntity>(
          id: 'op-delta-e1-update',
          userId: 'user1',
          entityId: updatedEntity.id,
          type: DatumOperationType.update,
          timestamp: updatedEntity.modifiedAt,
          delta: updatedEntity.diff(initialEntity),
          data: updatedEntity,
        );
        pendingOps.add(updateOp);

        // Sync again.
        await manager.synchronize('user1');

        // 3. ASSERT: Verify that `patch` was called with only the changed field.
        final capturedDelta = verify(
          () => remoteAdapter.patch(
            id: 'delta-e1',
            userId: 'user1',
            delta: captureAny(named: 'delta'),
          ),
        ).captured.single as Map<String, dynamic>;

        // The delta contains the changed 'name' field plus the ordering
        // metadata (modifiedAt/version) that generated diffs carry.
        expect(capturedDelta.keys.toSet(), {'name', 'modifiedAt', 'version'});
        expect(capturedDelta['name'], 'Updated Name');

        // The observer API has changed. We can verify the DataChangeEvent.
        // This is implicitly tested by the push() method's event emission.

        // Verify the queue is empty after the delta sync.
        expect(await manager.getPendingCount('user1'), 0);
      },
    );

    test('does not create a patch operation if there are no changes', () async {
      // 1. ARRANGE: Create and sync an initial entity.
      final initialEntity = TestEntity.create('delta-e2', 'user1', 'Initial');
      when(
        () => localAdapter.read(initialEntity.id, userId: 'user1'),
      ).thenAnswer((_) async => initialEntity);
      await manager.push(item: initialEntity, userId: 'user1');
      // No need to sync, push() doesn't queue if no changes
      expect(await manager.getPendingCount('user1'), 0);

      // 2. ACT: Push the exact same entity again.
      await manager.push(item: initialEntity, userId: 'user1');

      // 3. ASSERT: No pending operation should be created.
      verifyNever(() => localAdapter.addPendingOperation(any(), any()));
      expect(await manager.getPendingCount('user1'), 0);

      // Sync again to be sure.
      await manager.synchronize('user1');

      // `patch` should never have been called because there was no diff.
      verifyNever(
        () => remoteAdapter.patch(
          id: any(named: 'id'),
          delta: any(named: 'delta'),
          userId: any(named: 'userId'),
        ),
      );
    });

    test('converts a patch to a push if remote entity does not exist', () async {
      final pendingOps = <DatumSyncOperation<TestEntity>>[];
      // 1. ARRANGE: Create and sync an initial entity.
      final initialEntity = TestEntity.create('delta-e3', 'user1', 'Initial');
      when(
        () => localAdapter.read(initialEntity.id, userId: 'user1'),
      ).thenAnswer((_) async => initialEntity);
      // Stub the create for the initial push
      when(
        () => remoteAdapter.create(
          any(that: predicate((e) => (e as TestEntity).id == initialEntity.id)),
        ),
      ).thenAnswer((_) async {});

      // The initial entity is assumed to be synced. We are only testing the update.
      // No need to actually perform the initial push/sync.

      // 2. ACT: Update the entity locally.
      final updatedEntity = initialEntity.copyWith(name: 'Updated Name');
      await manager.push(item: updatedEntity, userId: 'user1');

      // Arrange for the patch to fail with an EntityNotFoundException,
      // simulating that the item was deleted on the remote.
      when(
        () => remoteAdapter.patch(
          id: any(named: 'id'),
          delta: any(named: 'delta'),
          userId: any(named: 'userId'),
        ),
      ).thenThrow(
        const EntityNotFoundException(message: 'Entity delta-e3 not found on remote.'),
      );

      // The fallback-to-push logic is now internal to the sync engine.
      // Awaiting a sync will now throw the exception if the retry (as push) fails.
      // For this test, we stub the create for the *updated* entity.
      when(
        () => remoteAdapter.create(
          any(that: predicate((e) => (e as TestEntity).id == updatedEntity.id)),
        ),
      ).thenAnswer((_) async {});
      final updateOp = DatumSyncOperation(
        id: 'op-update',
        userId: 'user1',
        entityId: updatedEntity.id,
        type: DatumOperationType.update,
        timestamp: DateTime.now(),
        data: updatedEntity,
        delta: updatedEntity.diff(initialEntity),
      );
      pendingOps.add(updateOp);
      when(
        () => localAdapter.getPendingOperations('user1'),
      ).thenAnswer((_) async => pendingOps);
      when(() => localAdapter.removePendingOperation('op-update')).thenAnswer(
        (_) async => pendingOps.removeWhere((op) => op.id == 'op-update'),
      );

      // Sync again.
      await manager.synchronize('user1');

      // 3. ASSERT: The engine should have caught the exception and retried
      // the operation as a full `create` (since it's not found).
      verify(
        () => remoteAdapter.patch(
          id: any(named: 'id'),
          delta: any(named: 'delta'),
          userId: any(named: 'userId'),
        ),
      ).called(1);
      verify(
        () => remoteAdapter.create(
          any(that: predicate((e) => (e as TestEntity).id == updatedEntity.id)),
        ),
      ).called(1);

      // The queue should be empty after the successful fallback push.
      expect(await manager.getPendingCount('user1'), 0);
    });

    test('retries a patch operation on network failure', () async {
      // Re-initialize manager with retries enabled
      // We can't use setUp for this one-off config, so we handle it manually.
      await manager.dispose(); // Dispose the one from setUp      await setupManager(
      // Create a local manager for this test to avoid interfering with the
      // group's setUp/tearDown cycle.
      await setupManager(
        config: DatumConfig(
          errorRecoveryStrategy: DatumErrorRecoveryStrategy(
            maxRetries: 3,
            shouldRetry: (error) async {
              return error is NetworkException;
            },
          ),
        ),
      );

      // 1. ARRANGE: Create and sync an initial entity.
      final initialEntity = TestEntity.create('delta-e4', 'user1', 'Initial');
      when(
        () => localAdapter.read(initialEntity.id, userId: 'user1'),
      ).thenAnswer((_) async => initialEntity);
      // The scripted store holds what its reads and patches return.
      var stored = initialEntity;
      when(() => localAdapter.readAll(userId: 'user1')).thenAnswer((_) async => [stored]);
      when(() => remoteAdapter.create(any())).thenAnswer((_) async {});
      when(() => localAdapter.getPendingOperations('user1')).thenAnswer(
        (_) async => [
          DatumSyncOperation(
            id: 'op-create',
            userId: 'user1',
            entityId: initialEntity.id,
            type: DatumOperationType.create,
            timestamp: DateTime.now(),
            data: initialEntity,
          ),
        ],
      );
      await manager.push(item: initialEntity, userId: 'user1');
      await manager.synchronize('user1');

      // 2. ACT: Update and push, but make the patch fail once.
      final updatedEntity = initialEntity.copyWith(name: 'Updated Name');
      when(
        () => localAdapter.patch(id: any(named: 'id'), delta: any(named: 'delta'), userId: any(named: 'userId')),
      ).thenAnswer((_) async => stored = updatedEntity);
      await manager.push(item: updatedEntity, userId: 'user1');

      when(
        () => remoteAdapter.patch(
          id: any(named: 'id'),
          delta: any(named: 'delta'),
          userId: any(named: 'userId'),
        ),
      ).thenThrow(const NetworkException(message: 'Simulated network failure'));

      var op = DatumSyncOperation<TestEntity>(
        id: 'op-update',
        userId: 'user1',
        entityId: updatedEntity.id,
        type: DatumOperationType.update,
        timestamp: DateTime.now(),
        delta: updatedEntity.diff(initialEntity),
        data: updatedEntity,
      );
      when(
        () => localAdapter.getPendingOperations('user1'),
      ).thenAnswer((_) async => [op]);
      when(
        () => localAdapter.addPendingOperation(
          'user1',
          any(
            that: predicate((o) => (o as DatumSyncOperation).id == 'op-update'),
          ),
        ),
      ).thenAnswer((inv) async {
        op = inv.positionalArguments[1] as DatumSyncOperation<TestEntity>;
      });

      // 3. ASSERT: The sync will fail, but the operation will be retried.
      final result = await manager.synchronize('user1');
      expect(result.failedCount, 0); // Retryable ops are not "failed"
      expect(result.pendingOperations, hasLength(1));
      expect(result.pendingOperations.first.retryCount, 1);
    });

    test('fails permanently on non-retryable error', () async {
      // 1. ARRANGE
      // Create a local manager for this test to avoid interfering with the
      // group's setUp/tearDown cycle.
      final testManager = await setupManager(
        config: DatumConfig(
          errorRecoveryStrategy: DatumErrorRecoveryStrategy(
            maxRetries: 3,
            shouldRetry: (e) => Future.value(e is NetworkException),
          ),
        ),
      );

      final entity = TestEntity.create('delta-e5', 'user1', 'Will Fail');
      const nonRetryableException = AdapterException(message: 'mocked_local_adapter', error: 'Invalid data format');

      final pendingOpsList = <DatumSyncOperation<TestEntity>>[];
      // Stub the remote create to throw a non-retryable error
      when(() => remoteAdapter.create(any())).thenAnswer((_) => Future.error(nonRetryableException));

      // Set up a pending operation in the queue
      final op = DatumSyncOperation<TestEntity>(
        id: 'op-fail',
        userId: 'user1',
        entityId: entity.id,
        type: DatumOperationType.create,
        timestamp: DateTime.now(),
        data: entity,
        retryCount: 0,
      );
      pendingOpsList.add(op);
      when(
        () => localAdapter.getPendingOperations('user1'),
      ).thenAnswer((_) async => pendingOpsList);
      when(() => localAdapter.removePendingOperation('op-fail')).thenAnswer(
        (_) async => pendingOpsList.removeWhere((o) => o.id == 'op-fail'),
      );

      // 2. ACT & ASSERT
      // The synchronize call should fail by re-throwing the exception.
      Object? caughtException;
      try {
        await testManager.synchronize('user1');
        fail('Expected an exception to be thrown.');
      } catch (e) {
        caughtException = e;
      }

      expect(caughtException, isA<AdapterException>());
      expect(caughtException, nonRetryableException);

      // 3. VERIFY
      // Verify that the operation was NOT updated for a retry.
      verifyNever(
        () => localAdapter.addPendingOperation(
          'user1',
          any(that: predicate((o) => (o as DatumSyncOperation).retryCount > 0)),
        ),
      );

      // The operation is parked: kept queued with its error, never dropped.
      verifyNever(() => localAdapter.removePendingOperation('op-fail'));
      final parked = verify(() => localAdapter.addPendingOperation('user1', captureAny())).captured.single as DatumSyncOperation;
      expect(parked.id, 'op-fail');
      expect(parked.isParked, isTrue);

      await testManager.dispose();
    });

    test('emits onSyncError event on synchronization failure', () async {
      // 1. ARRANGE
      final testManager = await setupManager(
        config: const DatumConfig(
          errorRecoveryStrategy: DatumErrorRecoveryStrategy(
            maxRetries: 0, // No retries
            shouldRetry: _neverRetry, // Never retry for this test
          ),
        ),
      );
      const exception = NetworkException(message: 'Remote is down');
      final entity = TestEntity.create('delta-e6', 'user1', 'Will Fail');

      // Use a completer to capture the emitted error event.
      final errorCompleter = Completer<DatumSyncErrorEvent>();
      testManager.onSyncError.listen(errorCompleter.complete);

      // Stub the remote create to throw an error
      when(() => remoteAdapter.create(any())).thenAnswer((_) => Future.error(exception));

      // Set up a pending operation
      final op = DatumSyncOperation<TestEntity>(
        id: 'op-fail-event',
        userId: 'user1',
        entityId: entity.id,
        type: DatumOperationType.create,
        timestamp: DateTime.now(),
        data: entity,
      );
      when(
        () => localAdapter.getPendingOperations('user1'),
      ).thenAnswer((_) async => [op]);

      // 2. ACT & ASSERT
      // Expect the synchronize call to throw the exception.
      Object? caughtException;
      try {
        await testManager.synchronize('user1');
        fail('Expected an exception to be thrown.');
      } catch (e) {
        caughtException = e;
      }

      expect(caughtException, isA<NetworkException>());
      expect(caughtException, exception);

      // Await the captured error event.
      final errorEvent = await errorCompleter.future.timeout(const Duration(seconds: 5));

      // 3. ASSERT
      // Assert the properties of the emitted event.
      expect(errorEvent.userId, 'user1');
      expect(errorEvent.error, isA<NetworkException>());
      expect(errorEvent.error, exception);

      await testManager.dispose();
    });

    test('cancels sync mid-process when manager is disposed', () async {
      // 1. ARRANGE
      // Re-initialize manager with a sequential strategy to make cancellation predictable
      await manager.dispose();
      await setupManager(
        config: const DatumConfig(
          syncExecutionStrategy: SequentialStrategy(),
          remoteSyncBatchSize: 1,
        ),
      );

      final operations = List.generate(
        5,
        (i) => DatumSyncOperation<TestEntity>(
          id: 'op-cancel-$i',
          userId: 'user1',
          entityId: 'cancel-$i',
          type: DatumOperationType.create,
          timestamp: DateTime.now(),
          data: TestEntity.create('cancel-$i', 'user1', 'Cancel Test $i'),
        ),
      );

      when(
        () => localAdapter.getPendingOperations('user1'),
      ).thenAnswer((_) async => operations);

      // Make remote operations slow to allow time for cancellation
      when(() => remoteAdapter.create(any())).thenAnswer((_) async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });

      // 2. ACT
      // Start the sync but don't await it yet
      final syncFuture = manager.synchronize('user1');

      // Wait for a short time, enough for some but not all operations to complete
      await Future<void>.delayed(const Duration(milliseconds: 120));

      // Cancel the sync by disposing the manager
      await manager.dispose();

      // Now await the result of the sync operation
      final result = await syncFuture;

      // 3. ASSERT
      expect(result.wasCancelled, isTrue);
      expect(result.syncedCount, isPositive);
      expect(result.syncedCount, lessThan(5));
    });

    group('SyncDirection options', () {
      test('pushOnly sync direction only pushes local changes', () async {
        // 1. ARRANGE
        final localOp = DatumSyncOperation<TestEntity>(
          id: 'op-push-only',
          userId: 'user1',
          entityId: 'push-only-e1',
          type: DatumOperationType.create,
          timestamp: DateTime.now(),
          data: TestEntity.create('push-only-e1', 'user1', 'Push Only'),
        );
        final remoteItem = TestEntity.create(
          'remote-only-e1',
          'user1',
          'Should not be pulled',
        );

        // Stub for push
        when(
          () => localAdapter.getPendingOperations('user1'),
        ).thenAnswer((_) async => [localOp]);
        when(() => remoteAdapter.create(any())).thenAnswer((_) async {});
        when(
          () => localAdapter.removePendingOperation(any()),
        ).thenAnswer((_) async {});

        // Stub for pull (to verify it's NOT called)
        when(
          () => remoteAdapter.readAll(
            userId: 'user1',
            scope: any(named: 'scope'),
          ),
        ).thenAnswer((_) async => [remoteItem]);

        // 2. ACT
        final result = await manager.synchronize(
          'user1',
          options: const DatumSyncOptions(direction: SyncDirection.pushOnly),
        );

        // 3. ASSERT
        expect(result.syncedCount, 1);
        verify(
          () => remoteAdapter.create(
            any(that: predicate<TestEntity>((e) => e.id == 'push-only-e1')),
          ),
        ).called(1);

        // Verify pull was NOT performed
        verifyNever(
          () => remoteAdapter.readAll(
            userId: 'user1',
            scope: any(named: 'scope'),
          ),
        );
        verifyNever(
          () => localAdapter.create(
            any(that: predicate<TestEntity>((e) => e.id == 'remote-only-e1')),
          ),
        );
      });

      test('pullOnly sync direction only pulls remote changes', () async {
        // 1. ARRANGE
        final localOp = DatumSyncOperation<TestEntity>(
          id: 'op-pull-only',
          userId: 'user1',
          entityId: 'pull-only-e1',
          type: DatumOperationType.create,
          timestamp: DateTime.now(),
          data: TestEntity.create(
            'pull-only-e1',
            'user1',
            'Should not be pushed',
          ),
        );
        final remoteItem = TestEntity.create(
          'remote-pull-e1',
          'user1',
          'Should be pulled',
        );

        // Stub for push (to verify it's NOT called)
        when(
          () => localAdapter.getPendingOperations('user1'),
        ).thenAnswer((_) async => [localOp]);

        // Stub for pull
        when(
          () => remoteAdapter.readAll(
            userId: 'user1',
            scope: any(named: 'scope'),
          ),
        ).thenAnswer((_) async => [remoteItem]);
        when(() => localAdapter.create(any())).thenAnswer((_) async {});

        // 2. ACT
        await manager.synchronize(
          'user1',
          options: const DatumSyncOptions(direction: SyncDirection.pullOnly),
        );

        // 3. ASSERT
        // Verify pull was performed
        verify(
          () => localAdapter.create(
            any(that: predicate<TestEntity>((e) => e.id == 'remote-pull-e1')),
          ),
        ).called(1);

        // Verify push was NOT performed
        verifyNever(() => remoteAdapter.create(any()));
      });

      test(
        'pullThenPush sync direction executes in the correct order',
        () async {
          // 1. ARRANGE
          when(() => localAdapter.getPendingOperations('user1')).thenAnswer(
            (_) async => [
              DatumSyncOperation<TestEntity>(
                id: 'op',
                userId: 'user1',
                entityId: 'e1',
                type: DatumOperationType.create,
                timestamp: DateTime.now(),
                data: TestEntity.create('e1', 'user1', 'Test'),
              ),
            ],
          );
          when(() => remoteAdapter.create(any())).thenAnswer((_) async {});
          when(
            () => localAdapter.removePendingOperation(any()),
          ).thenAnswer((_) async {});

          // 2. ACT
          await manager.synchronize(
            'user1',
            options: const DatumSyncOptions(
              direction: SyncDirection.pullThenPush,
            ),
          );

          // 3. ASSERT
          verifyInOrder([
            // Pull phase
            () => remoteAdapter.readAll(
                  userId: 'user1',
                  scope: any(named: 'scope'),
                ),
            // Push phase
            () => remoteAdapter.create(any()),
          ]);
        },
      );
    });

    test('passes query from DatumSyncOptions to manager synchronize', () async {
      // 1. ARRANGE
      const customQuery = DatumQuery(filters: [Filter('status', FilterOperator.equals, 'active')]);

      // Test that the manager's synchronize method accepts options with query
      const optionsWithQuery = DatumSyncOptions<TestEntity>(
        query: customQuery,
      );

      // Stub the remote adapter to accept the query parameter
      when(
        () => remoteAdapter.readAll(
          userId: 'user1',
          scope: any(named: 'scope'),
        ),
      ).thenAnswer((invocation) async {
        // Verify that the scope contains our custom query
        final scope = invocation.namedArguments[#scope] as DatumSyncScope?;
        expect(scope?.query, customQuery);
        return [];
      });

      // 2. ACT
      // Call synchronize with options containing the query
      await manager.synchronize(
        'user1',
        options: optionsWithQuery,
      );

      // 3. ASSERT
      // The verification happens in the stub above - if the query doesn't match, the test will fail
      verify(
        () => remoteAdapter.readAll(
          userId: 'user1',
          scope: any(named: 'scope'),
        ),
      ).called(1);
    });

    test('DatumSyncOptions with query can be created and used', () async {
      // 1. ARRANGE
      const customQuery = DatumQuery(filters: [Filter('status', FilterOperator.equals, 'active')]);

      // Test that DatumSyncOptions can be created with a query
      const optionsWithQuery = DatumSyncOptions<TestEntity>(
        query: customQuery,
        direction: SyncDirection.pullOnly, // Use pullOnly to avoid push operations
      );

      // Stub the remote adapter to return some data that matches the query
      final remoteItem = TestEntity.create('remote-e1', 'user1', 'Remote Item');
      // Mock the remote adapter to return data when called with any scope
      when(
        () => remoteAdapter.readAll(
          userId: any(named: 'userId'),
          scope: any(named: 'scope'),
        ),
      ).thenAnswer((invocation) async {
        // For this test, just return the item regardless of scope
        // In a real implementation, the adapter would apply the query from scope
        return [remoteItem];
      });

      when(() => localAdapter.create(any())).thenAnswer((_) async {});

      // 2. ACT
      // Call synchronize with options containing the query
      final result = await manager.synchronize(
        'user1',
        options: optionsWithQuery,
      );

      // 3. ASSERT
      // Verify that the sync completed and the query was accepted
      // Note: syncedCount is 0 for pull operations as per design (only push operations count)
      expect(result.syncedCount, 0);
      verify(
        () => remoteAdapter.readAll(
          userId: 'user1',
          scope: any(named: 'scope'),
        ),
      ).called(1);
      // Verify that localAdapter.create was called to store the remote item
      verify(() => localAdapter.create(any())).called(1);
    });

    test('partial sync using query filters entities during pull synchronization', () async {
      // 1. ARRANGE
      // Create a query that only pulls active entities
      const activeOnlyQuery = DatumQuery(filters: [Filter('name', FilterOperator.equals, 'Active Entity')]);

      const optionsWithQuery = DatumSyncOptions<TestEntity>(
        query: activeOnlyQuery,
        direction: SyncDirection.pullOnly, // Only pull to test filtering
      );

      // Stub remote adapter to return entities that should be filtered
      final remoteEntities = [
        TestEntity.create('remote-active', 'user1', 'Active Entity'),
        TestEntity.create('remote-inactive', 'user1', 'Inactive Entity'),
        TestEntity.create('remote-active-2', 'user1', 'Active Entity'),
      ];

      // Mock the remote adapter to simulate filtering based on query
      // In a real implementation, the adapter would apply the query from scope
      when(
        () => remoteAdapter.readAll(
          userId: 'user1',
          scope: any(named: 'scope'),
        ),
      ).thenAnswer((invocation) async {
        final scope = invocation.namedArguments[#scope] as DatumSyncScope?;
        if (scope?.query != null) {
          // Simulate filtering: only return entities with name "Active Entity"
          return remoteEntities.where((e) => e.name == 'Active Entity').toList();
        }
        return remoteEntities; // Return all if no query
      });

      // Stub local adapter to create pulled entities
      final createdEntities = <TestEntity>[];
      when(() => localAdapter.create(any())).thenAnswer((invocation) async {
        createdEntities.add(invocation.positionalArguments.first as TestEntity);
      });

      // 2. ACT
      // Call synchronize with query filter for pull operation
      final result = await manager.synchronize(
        'user1',
        options: optionsWithQuery,
      );

      // 3. ASSERT
      // Verify that only entities matching the query were pulled and created locally
      expect(result.syncedCount, 0); // Pull operations don't increment syncedCount
      expect(createdEntities.length, 2); // Only active entities should be created

      // Check that only active entities were created
      final createdNames = createdEntities.map((e) => e.name).toSet();
      expect(createdNames, contains('Active Entity'));
      expect(createdNames, isNot(contains('Inactive Entity')));

      // Verify the scope was passed with the query
      verify(
        () => remoteAdapter.readAll(
          userId: 'user1',
          scope: any(named: 'scope'),
        ),
      ).called(1);
    });

    test('partial sync with complex query filters during pull operation', () async {
      // 1. ARRANGE
      // Create a query that filters entities with names containing "Important"
      const importantQuery = DatumQuery(filters: [Filter('name', FilterOperator.contains, 'Important')]);

      const optionsWithQuery = DatumSyncOptions<TestEntity>(
        query: importantQuery,
        direction: SyncDirection.pullOnly,
      );

      // Stub remote adapter to return various entities
      final remoteEntities = [
        TestEntity.create('remote-1', 'user1', 'Important Task 1'),
        TestEntity.create('remote-2', 'user1', 'Regular Task'),
        TestEntity.create('remote-3', 'user1', 'Important Task 2'),
        TestEntity.create('remote-4', 'user1', 'Another Regular Task'),
      ];

      // Mock the remote adapter to simulate filtering
      when(
        () => remoteAdapter.readAll(
          userId: 'user1',
          scope: any(named: 'scope'),
        ),
      ).thenAnswer((invocation) async {
        final scope = invocation.namedArguments[#scope] as DatumSyncScope?;
        if (scope?.query != null) {
          // Simulate filtering: only return entities with "Important" in name
          return remoteEntities.where((e) => e.name.contains('Important')).toList();
        }
        return remoteEntities;
      });

      // Stub local adapter to create pulled entities
      final createdEntities = <TestEntity>[];
      when(() => localAdapter.create(any())).thenAnswer((invocation) async {
        createdEntities.add(invocation.positionalArguments.first as TestEntity);
      });

      // 2. ACT
      final result = await manager.synchronize(
        'user1',
        options: optionsWithQuery,
      );

      // 3. ASSERT
      // Verify that only entities matching the complex query were pulled
      expect(result.syncedCount, 0); // Pull operations don't increment syncedCount
      expect(createdEntities.length, 2); // Only important entities should be created

      // Check that only important entities were created
      for (final entity in createdEntities) {
        expect(entity.name, contains('Important'));
      }

      // Verify specific entities were created
      final createdIds = createdEntities.map((e) => e.id).toSet();
      expect(createdIds, contains('remote-1'));
      expect(createdIds, contains('remote-3'));
      expect(createdIds, isNot(contains('remote-2')));
      expect(createdIds, isNot(contains('remote-4')));
    });
  });
}

Future<bool> _neverRetry(DatumException e) async => false;

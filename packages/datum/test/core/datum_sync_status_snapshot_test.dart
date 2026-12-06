import 'package:datum/source/core/health/datum_health.dart';
import 'package:datum/source/core/models/datum_sync_status_snapshot.dart';
import 'package:test/test.dart';

void main() {
  group('DatumSyncStatusSnapshot', () {
    test('initial factory creates a correct snapshot', () {
      final snapshot = DatumSyncStatusSnapshot.initial('user1');

      expect(snapshot.userId, 'user1');
      expect(snapshot.status, DatumSyncStatus.idle);
      expect(snapshot.pendingOperations, 0);
      expect(snapshot.completedOperations, 0);
      expect(snapshot.failedOperations, 0);
      expect(snapshot.progress, 0.0);
      expect(snapshot.hasUnsyncedData, isFalse);
      expect(snapshot.hasFailures, isFalse);
      expect(snapshot.lastStartedAt, isNull);
      expect(snapshot.lastCompletedAt, isNull);
      expect(snapshot.errors, isEmpty);
      expect(snapshot.syncedCount, 0);
      expect(snapshot.conflictsResolved, 0);
      expect(snapshot.hasFailures, isFalse);
    });

    test('hasUnsyncedData returns true when pendingOperations > 0', () {
      final snapshot = DatumSyncStatusSnapshot.initial(
        'user1',
      ).copyWith(pendingOperations: 5);
      expect(snapshot.hasUnsyncedData, isTrue);
    });

    test('hasUnsyncedData returns false when pendingOperations is 0', () {
      final snapshot = DatumSyncStatusSnapshot.initial(
        'user1',
      ).copyWith(pendingOperations: 0);
      expect(snapshot.hasUnsyncedData, isFalse);
    });

    test('hasFailures returns true when failedOperations > 0', () {
      final snapshot = DatumSyncStatusSnapshot.initial(
        'user1',
      ).copyWith(failedOperations: 1);
      expect(snapshot.hasFailures, isTrue);
    });

    test('hasFailures returns false when failedOperations is 0', () {
      final snapshot = DatumSyncStatusSnapshot.initial(
        'user1',
      ).copyWith(failedOperations: 0);
      expect(snapshot.hasFailures, isFalse);
    });

    test('copyWith creates a new instance with updated values', () {
      final initial = DatumSyncStatusSnapshot.initial('user1');
      final now = DateTime.now();
      final copied = initial.copyWith(
        status: DatumSyncStatus.syncing,
        pendingOperations: 10,
        progress: 0.5,
        lastStartedAt: now,
        errors: [Exception('Test Error')],
      );

      expect(copied.status, DatumSyncStatus.syncing);
      expect(copied.pendingOperations, 10);
      expect(copied.progress, 0.5);
      expect(copied.lastStartedAt, now);
      expect(copied.errors, hasLength(1));
      expect(copied.userId, initial.userId); // Unchanged
    });

    test(
      'copyWith creates an identical copy when no arguments are provided',
      () {
        final initial = DatumSyncStatusSnapshot.initial('user1');
        final copied = initial.copyWith();
        expect(copied.status, initial.status);
        expect(copied.pendingOperations, initial.pendingOperations);
      },
    );

    group('Equality and HashCode', () {
      final now = DateTime.now();
      const health = DatumHealth(status: DatumSyncHealth.syncing);
      final errors = [Exception('Test')];
      final snapshot1 = DatumSyncStatusSnapshot(
        userId: 'user1',
        status: DatumSyncStatus.syncing,
        pendingOperations: 5,
        completedOperations: 2,
        failedOperations: 1,
        progress: 0.4,
        lastStartedAt: now,
        errors: errors,
        syncedCount: 2,
        conflictsResolved: 1,
        health: health,
      );

      test('instances with same values are equal', () {
        final snapshot2 = DatumSyncStatusSnapshot(
          userId: 'user1',
          status: DatumSyncStatus.syncing,
          pendingOperations: 5,
          completedOperations: 2,
          failedOperations: 1,
          progress: 0.4,
          lastStartedAt: now,
          errors: errors,
          syncedCount: 2,
          conflictsResolved: 1,
          health: health,
        );

        expect(snapshot1, equals(snapshot2));
        expect(snapshot1.hashCode, equals(snapshot2.hashCode));
      });

      // The comparison is written by hand (it runs on every status write),
      // so each field has to be named here: one entry per field.
      test('instances differ when any one field differs', () {
        final variants = <String, DatumSyncStatusSnapshot>{
          'status': snapshot1.copyWith(status: DatumSyncStatus.completed),
          'pendingOperations': snapshot1.copyWith(pendingOperations: 10),
          'completedOperations': snapshot1.copyWith(completedOperations: 9),
          'failedOperations': snapshot1.copyWith(failedOperations: 9),
          'progress': snapshot1.copyWith(progress: 0.8),
          'lastStartedAt': snapshot1.copyWith(lastStartedAt: now.add(const Duration(seconds: 1))),
          'lastCompletedAt': snapshot1.copyWith(lastCompletedAt: now),
          'errors': snapshot1.copyWith(errors: []),
          'syncedCount': snapshot1.copyWith(syncedCount: 9),
          'conflictsResolved': snapshot1.copyWith(conflictsResolved: 9),
          'health': snapshot1.copyWith(health: const DatumHealth(status: DatumSyncHealth.healthy)),
          'userId': DatumSyncStatusSnapshot(
            userId: 'user2',
            status: snapshot1.status,
            pendingOperations: 5,
            completedOperations: 2,
            failedOperations: 1,
            progress: 0.4,
            lastStartedAt: now,
            errors: errors,
            syncedCount: 2,
            conflictsResolved: 1,
            health: health,
          ),
        };
        expect(variants.keys.where((field) => !'$snapshot1'.contains('$field: ')), isEmpty);
        expect(variants, hasLength(12), reason: 'a new field needs an entry here and a line in ==');
        for (final MapEntry(key: field, value: other) in variants.entries) {
          expect(snapshot1 == other, isFalse, reason: field);
          expect(other == snapshot1, isFalse, reason: field);
          expect(snapshot1.hashCode == other.hashCode, isFalse, reason: field);
        }
        // Lists are compared by content.
        final sameErrors = snapshot1.copyWith(errors: [...errors]);
        expect(snapshot1, sameErrors);
        expect(snapshot1.hashCode, sameErrors.hashCode);
        expect(snapshot1 == Object(), isFalse);
      });
    });

    test('toString provides a useful representation', () {
      final now = DateTime.now();
      final snapshot = DatumSyncStatusSnapshot(
        userId: 'user-xyz',
        status: DatumSyncStatus.syncing,
        pendingOperations: 10,
        completedOperations: 5,
        failedOperations: 1,
        progress: 0.5,
        lastStartedAt: now,
        errors: [Exception('Network Error')],
        syncedCount: 4,
        conflictsResolved: 1,
        health: const DatumHealth(status: DatumSyncHealth.degraded),
      );

      final stringRepresentation = snapshot.toString();

      expect(stringRepresentation, contains('userId: user-xyz'));
      expect(stringRepresentation, contains('status: DatumSyncStatus.syncing'));
      expect(stringRepresentation, contains('pendingOperations: 10'));
      expect(stringRepresentation, contains('completedOperations: 5'));
      expect(stringRepresentation, contains('failedOperations: 1'));
      expect(stringRepresentation, contains('progress: 0.5'));
      expect(stringRepresentation, contains('lastStartedAt: $now'));
      expect(stringRepresentation, contains('errors: [Exception: Network Error]'));
      expect(stringRepresentation, contains('syncedCount: 4'));
      expect(stringRepresentation, contains('conflictsResolved: 1'));
      expect(
        stringRepresentation,
        contains(
          'health: DatumHealth(DatumSyncHealth.degraded, AdapterHealthStatus.healthy, AdapterHealthStatus.healthy)',
        ),
      );
    });
  });
}

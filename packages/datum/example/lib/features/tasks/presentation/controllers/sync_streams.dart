import 'package:datum/datum.dart';
import 'package:example/features/tasks/data/entities/task.dart';

/// Ids of [userId]'s tasks with operations still queued for upload, live.
Stream<Set<String>> pendingTaskIds(String userId) => Datum.manager<Task>()
    .watchPendingOperations(userId)
    .map((ops) => {for (final op in ops) op.entityId});

/// Last sync time for [userId], refreshed after every completed sync.
Stream<DateTime?> lastSyncTime(String userId) async* {
  yield await Datum.instance.getLastSyncTime(userId);
  yield* Datum.instance.events
      .where((e) => e is DatumSyncCompletedEvent && e.userId == userId)
      .asyncMap((_) => Datum.instance.getLastSyncTime(userId));
}

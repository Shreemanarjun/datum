import 'package:datum/source/adapter/local_adapter.dart';
import 'package:datum/source/core/models/datum_entity.dart';
import 'package:datum/source/core/models/datum_sync_operation.dart';
import 'package:datum/source/utils/datum_logger.dart';

/// Manages the queue of pending synchronization operations for a specific entity type [T].
///
/// This class acts as a high-level abstraction over the [LocalAdapter]'s
/// queueing mechanism. It provides a simple API to enqueue, dequeue, update,
/// and retrieve pending operations that are waiting to be synchronized with
/// a remote data source.
class QueueManager<T extends DatumEntityInterface> {
  final LocalAdapter<T> localAdapter;
  final DatumLogger logger;

  /// Creates a new [QueueManager].
  ///
  /// Requires a [localAdapter] to persist the queue and a [logger] for output.
  QueueManager({required this.localAdapter, required this.logger});

  /// Adds a new synchronization [operation] to the queue for its user.
  /// Changes with every write to the queue, so a reader can tell whether
  /// what it loaded is still current.
  int get revision => _revision;
  int _revision = 0;

  Future<void> enqueue(DatumSyncOperation<T> operation) async {
    _revision++;
    await localAdapter.addPendingOperation(operation.userId, operation);
  }

  /// Removes a synchronization operation from the queue by its [operationId].
  ///
  /// This is typically called after an operation has been successfully synced.
  Future<void> dequeue(String operationId) async {
    _revision++;
    _removed++;
    await localAdapter.removePendingOperation(operationId);
  }

  /// Removes the operations [operationIds] from the queue in one write.
  Future<void> dequeueAll(List<String> operationIds) async {
    if (operationIds.isEmpty) return;
    _revision++;
    _removed += operationIds.length;
    await localAdapter.removePendingOperations(operationIds);
  }

  /// Updates an existing synchronization [operation] in the queue.
  ///
  /// This is useful for scenarios like incrementing a retry count on a failed
  /// operation. The underlying [LocalAdapter.addPendingOperation] is expected
  /// to handle replacement if an operation with the same ID already exists.
  Future<void> update(DatumSyncOperation<T> operation) async {
    _revision++;
    await localAdapter.addPendingOperation(operation.userId, operation);
  }

  /// Operations removed so far: tells a reader of the queue by pages how
  /// many of the ones it read are still queued.
  int get removed => _removed;
  int _removed = 0;

  /// The queued operations of [userId] after the first [offset]; see
  /// [LocalAdapter.getPendingOperationsPage].
  Future<List<DatumSyncOperation<T>>> getPendingPage(String userId, {required int limit, int offset = 0}) => localAdapter.getPendingOperationsPage(userId, limit: limit, offset: offset);

  /// Retrieves a list of all pending synchronization operations for a given [userId].
  Future<List<DatumSyncOperation<T>>> getPending(String userId) async {
    return localAdapter.getPendingOperations(userId);
  }

  /// Returns the number of pending synchronization operations for a given [userId].
  Future<int> getPendingCount(String userId) async {
    return localAdapter.getPendingOperationCount(userId);
  }

  /// Clears all data for a specific [userId], including pending operations.
  ///
  /// This is a destructive action and should be used with care, for example,
  /// when a user logs out and their local data should be wiped.
  Future<void> clear(String userId) async {
    _revision++;
    await localAdapter.clearUserData(userId);
  }

  /// Disposes of any resources held by the queue manager.
  ///
  /// Currently a no-op, but provided for API consistency and future use.
  Future<void> dispose() async {}
}

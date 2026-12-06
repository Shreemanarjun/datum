import 'package:datum/datum.dart';

/// Routes bulk writes through the per-item methods so a mocktail mock's
/// `create`/`update` stubs keep working when the engine writes in bulk.
mixin ForwardBulkWrites<T extends DatumEntityInterface> implements LocalAdapter<T> {
  @override
  Future<int> getPendingOperationCount(String userId) async => (await getPendingOperations(userId)).length;

  @override
  Future<List<DatumSyncOperation<T>>> getPendingOperationsPage(String userId, {required int limit, int offset = 0}) async => (await getPendingOperations(userId)).skip(offset).toList();

  @override
  Future<void> removePendingOperations(List<String> operationIds) async {
    for (final id in operationIds) {
      await removePendingOperation(id);
    }
  }

  @override
  Future<void> createAll(List<T> entities) async {
    for (final entity in entities) {
      await create(entity);
    }
  }

  @override
  Future<void> updateAll(List<T> entities) async {
    for (final entity in entities) {
      await update(entity);
    }
  }
}

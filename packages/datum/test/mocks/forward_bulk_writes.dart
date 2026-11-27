import 'package:datum/datum.dart';

/// Routes bulk writes through the per-item methods so a mocktail mock's
/// `create`/`update` stubs keep working when the engine writes in bulk.
mixin ForwardBulkWrites<T extends DatumEntityInterface> implements LocalAdapter<T> {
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

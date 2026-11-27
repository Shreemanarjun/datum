import 'package:datum/datum.dart';
import 'package:datum_test/datum_test.dart';

/// The large-queue suite over datum's own InMemoryLocalAdapter. The sync
/// takes about 4 s on an M1 Pro (the adapter scans its queue per removal).
void main() {
  runLargeQueueConformanceTests(
    name: 'InMemoryLocal',
    createLocal: () async {
      final adapter = InMemoryLocalAdapter<ConformanceEntity>(
        fromMap: ConformanceEntity.fromMap,
      );
      await adapter.initialize();
      return adapter;
    },
    syncBudget: const Duration(seconds: 20),
  );
}

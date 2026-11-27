import 'package:datum/datum.dart';
import 'package:datum_test/datum_test.dart';

/// The exhaustive interleaving suite over datum's own InMemoryLocalAdapter.
void main() {
  runInterleavingExhaustiveTests(
    name: 'InMemoryLocal',
    createLocal: () async {
      final adapter = InMemoryLocalAdapter<ConformanceEntity>(
        fromMap: ConformanceEntity.fromMap,
      );
      await adapter.initialize();
      return adapter;
    },
  );
}

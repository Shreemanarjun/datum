import 'package:datum/datum.dart';
import 'package:datum_test/src/conformance_entity.dart';
import 'package:datum_test/src/migration_conformance.dart';

/// The migration conformance suite certifying datum's own reference adapter
/// (map path; in-memory storage has no persistence, so no reopenLocal).
void main() {
  late InMemoryLocalAdapter<ConformanceEntity> adapter;
  var decode = ConformanceEntity.fromMap;

  runMigrationConformanceTests(
    name: 'InMemoryLocalAdapter',
    createLocal: () async {
      decode = ConformanceEntity.fromMap;
      adapter = InMemoryLocalAdapter<ConformanceEntity>(fromMap: (map) => decode(map));
      await adapter.initialize();
      return adapter;
    },
    // Nothing persists: the updated app is the same store with a new decoder.
    upgradeLocal: (fromMap) async {
      decode = fromMap;
      return adapter;
    },
  );
}

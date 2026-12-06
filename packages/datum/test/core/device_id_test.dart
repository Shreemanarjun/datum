import 'package:datum/datum.dart';
import 'package:datum_test/datum_test.dart';
import 'package:test/test.dart';

const _u = 'u1';

void main() {
  test('Datum.initialize(deviceId:) reaches every manager, and the devices of one account add up in the sync metadata', () async {
    final backend = InMemoryRemoteBackend();
    // One install: a store of its own, the shared remote.
    Future<void> syncAs(String? deviceId, String rowId) async {
      Datum.resetForTesting();
      final datum = (await Datum.initialize(
        config: const DatumConfig(enableLogging: false, autoStartSync: false),
        connectivityChecker: TestConnectivityChecker(),
        deviceId: deviceId,
        registrations: [
          DatumRegistration<ConformanceEntity>(
            localAdapter: InMemoryLocalAdapter<ConformanceEntity>(fromMap: ConformanceEntity.fromMap),
            remoteAdapter: InMemoryRemoteAdapter<ConformanceEntity>(backend: backend, fromMap: ConformanceEntity.fromMap),
          ),
        ],
      ))
          .fold((error, _) => throw error, (datum) => datum);
      addTearDown(Datum.resetForTesting);
      final manager = Datum.manager<ConformanceEntity>();
      expect(datum.deviceId, deviceId);
      expect(manager.deviceId, deviceId);
      await manager.push(item: ConformanceEntity.make(rowId, userId: _u), userId: _u);
      final result = await manager.synchronize(_u);
      expect(result.failedCount, 0);
      expect(result.syncedCount, greaterThan(0));
      expect((await manager.localAdapter.getSyncMetadata(_u))?.deviceId, deviceId);
      await datum.dispose();
    }

    await syncAs(null, 'a');
    expect(backend.metadata[_u]!.deviceId, isNull);
    expect(backend.metadata[_u]!.devices, isNull, reason: 'an install without an id lists nothing');

    await syncAs('phone', 'b');
    expect(backend.metadata[_u]!.deviceId, 'phone');
    expect(backend.metadata[_u]!.devices!.keys, ['phone']);
    final phoneSyncedAt = backend.metadata[_u]!.devices!['phone']!;

    // A second install starts with an empty store: it learns of the phone from the remote.
    await syncAs('tablet', 'c');
    final after = backend.metadata[_u]!;
    expect(after.deviceId, 'tablet', reason: 'the last device to sync');
    expect(after.allDeviceIds, unorderedEquals(['phone', 'tablet']));
    expect(after.deviceCount, 2);
    expect(after.devices!['phone'], phoneSyncedAt, reason: "another device's time is carried over, not rewritten");
    expect(after.devices!['tablet']!.isBefore(phoneSyncedAt), isFalse);
    expect(after.hasDeviceSynced('laptop'), isFalse);
    expect(backend.rows[_u]!.keys, unorderedEquals(['a', 'b', 'c']), reason: 'every install uploaded its row');
  });
}

import 'package:datum/source/adapter/adapter_capabilities.dart';
import 'package:datum/source/adapter/local_adapter.dart';
import 'package:datum/source/core/models/datum_entity.dart';
import 'package:datum/source/core/models/datum_sync_metadata.dart';
import 'package:datum/source/core/models/datum_sync_operation.dart';
import 'package:datum/source/core/models/datum_sync_result.dart';
import 'package:datum/source/core/models/migration_record.dart';

/// Keeps a [LocalAdapter]'s pending queue, sync metadata, last sync result, schema version and migration history in a key-value store the adapter supplies.
///
/// The keys belong to one adapter: two adapters must not share them. Call [clearUserSyncState] from `clearUserData` and [clearSyncState] from `clear`.
mixin SyncStateInKeyValueStore<T extends DatumEntityInterface> on LocalAdapter<T> implements PendingQueueMigrationCapable {
  /// The value stored under [key], or null when there is none.
  Future<Map<String, dynamic>?> readSyncState(String key);

  /// Stores the JSON-compatible [value] under [key]; null deletes the key.
  Future<void> writeSyncState(String key, Map<String, dynamic>? value);

  /// The keys that start with [prefix], in the order they were first written.
  Future<List<String>> syncStateKeys(String prefix);

  /// Decodes an entity from its stored map: queued operations hold entities.
  T Function(Map<String, dynamic> map) get fromMap;

  static const _queue = 'queue/', _metadata = 'metadata/', _lastResult = 'last_result/', _migrations = 'migrations/', _schemaVersion = 'schema_version';

  Future<List<Map<String, dynamic>>> _values(String prefix) async => [
        for (final key in await syncStateKeys(prefix))
          // A key deleted since the listing is skipped.
          if (await readSyncState(key) case final value?) value,
      ];

  Future<void> _deleteAll(String prefix) async {
    for (final key in await syncStateKeys(prefix)) {
      await writeSyncState(key, null);
    }
  }

  Map<String, dynamic> _operation(Map<String, dynamic> queued) => Map<String, dynamic>.from(queued['operation'] as Map);

  @override
  Future<List<DatumSyncOperation<T>>> getPendingOperations(String userId) async => [
        for (final queued in await _values(_queue))
          if (queued['owner'] == userId) DatumSyncOperation<T>.fromMap(_operation(queued), fromMap),
      ];

  @override
  Future<int> getPendingOperationCount(String userId) async => (await _values(_queue)).where((queued) => queued['owner'] == userId).length;

  @override
  Future<void> addPendingOperation(String userId, DatumSyncOperation<T> operation) => writeSyncState('$_queue${operation.id}', {'owner': userId, 'operation': operation.toMap()});

  @override
  Future<void> removePendingOperation(String operationId) => writeSyncState('$_queue$operationId', null);

  @override
  Future<List<Map<String, dynamic>>> getRawPendingOperations() async => [for (final queued in await _values(_queue)) _operation(queued)];

  @override
  Future<void> overwriteRawPendingOperations(List<Map<String, dynamic>> operations) async {
    // Deleted first: a key written again would keep its old place in the queue.
    await _deleteAll(_queue);
    for (final operation in operations) {
      await writeSyncState('$_queue${operation['id']}', {'owner': operation['userId'], 'operation': operation});
    }
  }

  @override
  Future<DatumSyncMetadata?> getSyncMetadata(String userId) async => switch (await readSyncState('$_metadata$userId')) { final map? => DatumSyncMetadata.fromMap(map), null => null };

  @override
  Future<void> updateSyncMetadata(DatumSyncMetadata metadata, String userId) => writeSyncState('$_metadata$userId', metadata.toMap());

  @override
  Future<DatumSyncResult<T>?> getLastSyncResult(String userId) async => switch (await readSyncState('$_lastResult$userId')) { final map? => DatumSyncResult<T>.fromMap(map), null => null };

  @override
  Future<void> saveLastSyncResult(String userId, DatumSyncResult<T> result) => writeSyncState('$_lastResult$userId', result.toMap());

  @override
  Future<int> getStoredSchemaVersion() async => (await readSyncState(_schemaVersion))?['version'] as int? ?? 0;

  @override
  Future<void> setStoredSchemaVersion(int version) => writeSyncState(_schemaVersion, {'version': version});

  @override
  Future<List<MigrationRecord>> getMigrationHistory() async => [for (final map in await _values(_migrations)) MigrationRecord.fromMap(map)];

  // The history is never cleared, so its length is the next free key.
  @override
  Future<void> recordMigration(MigrationRecord record) async => writeSyncState('$_migrations${(await syncStateKeys(_migrations)).length}', record.toMap());

  /// Removes [userId]'s queue, sync metadata and last sync result.
  Future<void> clearUserSyncState(String userId) async {
    for (final key in await syncStateKeys(_queue)) {
      if ((await readSyncState(key))?['owner'] == userId) await writeSyncState(key, null);
    }
    await writeSyncState('$_metadata$userId', null);
    await writeSyncState('$_lastResult$userId', null);
  }

  /// Removes every user's queue, sync metadata and last sync result; the schema version and the migration history stay.
  Future<void> clearSyncState() async {
    for (final prefix in const [_queue, _metadata, _lastResult]) {
      await _deleteAll(prefix);
    }
  }
}

import 'dart:async';
import 'dart:isolate';

import 'package:datum/datum.dart';
import 'package:sqlite3/sqlite3.dart';

import 'sqlite_local_adapter.dart';

/// What to run on the worker (null cancels the stream of that id), and
/// whether it returns a stream to forward.
typedef _Request = (int id, FutureOr<Object?> Function()? run, bool stream);

/// A value, or an error with its stack. [done] ends a stream.
typedef _Reply = (int id, Object? value, Object? error, String? stack, bool done);

// The worker's side. Top-level state belongs to the isolate that reads it.
late Database _database;
final _adapters = <String, SqliteLocalAdapter>{};
final _forwarded = <int, StreamSubscription<Object?>>{};

void _worker(SendPort toCaller) {
  final requests = ReceivePort();
  toCaller.send(requests.sendPort);
  requests.listen((message) async {
    final (id, run, stream) = message as _Request;
    if (run == null) {
      await _forwarded.remove(id)?.cancel();
      return;
    }
    void fail(Object error, StackTrace stack, {required bool done}) {
      try {
        toCaller.send((id, null, error, '$stack', done));
      } on ArgumentError {
        // The error holds something an isolate cannot send.
        toCaller.send((id, null, StateError('$error'), '$stack', done));
      }
    }

    try {
      final result = await run();
      if (!stream) return toCaller.send((id, result, null, null, true));
      _forwarded[id] = (result! as Stream<Object?>).listen(
        (event) => toCaller.send((id, event, null, null, false)),
        onError: (Object error, StackTrace stack) => fail(error, stack, done: false),
        onDone: () => toCaller.send((id, null, null, null, true)),
      );
    } on Object catch (error, stack) {
      fail(error, stack, done: true);
    }
  });
}

// What the worker runs is built here, outside the classes: a closure made in
// a method could capture `this`, which cannot be sent.
void Function() _opening(String path, List<String> pragmas) => () {
      _database = sqlite3.open(path);
      for (final pragma in pragmas) {
        _database.execute('PRAGMA $pragma');
      }
    };

void _closing() => _database.dispose();

Future<void> Function() _building<T extends DatumEntityInterface>(
  String table,
  T Function(Map<String, dynamic> map) fromMap,
  Map<String, String> columns,
  DatumSchema<T>? schema,
  bool strictColumns,
) =>
    () => (_adapters[table] = SqliteLocalAdapter<T>(database: _database, table: table, fromMap: fromMap, columns: columns, schema: schema, strictColumns: strictColumns)).initialize();

Future<void> Function() _disposing(String table) => () async => _adapters.remove(table)?.dispose();

R Function() _onAdapter<R>(String table, R Function(SqliteLocalAdapter a) run) => () => run(_adapters[table]!);

/// A SQLite database on a worker isolate: no statement, and no wait for the
/// disk, runs on the isolate that uses it. One backs every
/// [IsolatedSqliteLocalAdapter] of an app.
final class IsolatedSqlite {
  IsolatedSqlite._(this._isolate, this._replies, this._toWorker);

  /// Opens the database file at [path] on a new worker. The default
  /// [pragmas] make a commit not wait for the disk: a power cut may undo the
  /// last ones, the file stays consistent.
  static Future<IsolatedSqlite> open(String path, {List<String> pragmas = const ['journal_mode=WAL', 'synchronous=NORMAL']}) async {
    final port = ReceivePort();
    final replies = StreamIterator<Object?>(port);
    final isolate = await Isolate.spawn(_worker, port.sendPort, onExit: port.sendPort);
    await replies.moveNext();
    final db = IsolatedSqlite._(isolate, replies, replies.current! as SendPort);
    unawaited(db._answer());
    try {
      await db._request(_opening(path, pragmas));
    } on Object {
      isolate.kill();
      rethrow;
    }
    return db;
  }

  final Isolate _isolate;
  final StreamIterator<Object?> _replies;
  final SendPort _toWorker;
  final _calls = <int, Completer<Object?>>{};
  final _streams = <int, MultiStreamController<Object?>>{};
  var _nextId = 0;
  var _stopped = false;

  Future<void> _answer() async {
    // A null is the worker's exit.
    while (await _replies.moveNext() && _replies.current != null) {
      _deliver(_replies.current! as _Reply);
    }
    await _replies.cancel();
    _stopped = true;
    // Whatever still waits would wait forever.
    for (final call in _calls.values) {
      call.completeError(StateError('The SQLite worker has stopped.'));
    }
    for (final stream in _streams.values) {
      unawaited(stream.close());
    }
  }

  void _deliver(_Reply reply) {
    final (id, value, error, stack, done) = reply;
    final trace = stack == null ? null : StackTrace.fromString(stack);
    final call = _calls.remove(id);
    if (call != null) return error == null ? call.complete(value) : call.completeError(error, trace);
    final stream = done ? _streams.remove(id) : _streams[id];
    if (error != null) stream?.addError(error, trace);
    if (done) {
      unawaited(stream?.close());
    } else if (error == null) {
      stream?.add(value);
    }
  }

  Future<R> _request<R>(FutureOr<R> Function() run) async {
    if (_stopped) throw StateError('The SQLite worker has stopped.');
    final id = _nextId++;
    _toWorker.send((id, run, false));
    return await (_calls[id] = Completer<Object?>()).future as R;
  }

  Stream<R> _forward<R>(Stream<Object?>? Function() open) => Stream<R>.multi((controller) {
        final id = _nextId++;
        _streams[id] = controller;
        _toWorker.send((id, open, true));
        controller.onCancel = () {
          if (_streams.remove(id) != null) _toWorker.send((id, null, true));
        };
      });

  /// Closes the database and stops the worker.
  Future<void> close() async {
    if (_stopped) return;
    await _request(_closing);
    _stopped = true;
    _isolate.kill();
  }
}

/// [SqliteLocalAdapter] on an [IsolatedSqlite]: the same tables and
/// behaviour, every call answered by the worker.
class IsolatedSqliteLocalAdapter<T extends DatumEntityInterface> extends LocalAdapter<T>
    with TransactionalAdapter, PaginatedAdapter, WatchableAdapter, RawQueryCapable, SqlSchemaCapable, SchemaFingerprintCapable, PendingQueueMigrationCapable {
  /// The arguments of [SqliteLocalAdapter.new]. [fromMap] and [schema] are
  /// sent to the worker: static or top-level functions, not closures over state.
  IsolatedSqliteLocalAdapter({
    required this.database,
    required this.table,
    required this.fromMap,
    this.columns = const {},
    this.schema,
    this.strictColumns = false,
  });

  final IsolatedSqlite database;
  final String table;
  final T Function(Map<String, dynamic> map) fromMap;
  final Map<String, String> columns;
  final DatumSchema<T>? schema;
  final bool strictColumns;

  // The closures passed here name no `T`: one that did would capture `this`,
  // which cannot be sent.
  Future<R> _call<R>(FutureOr<Object?> Function(SqliteLocalAdapter a) run) async => await database._request(_onAdapter(table, run)) as R;
  Stream<R> _watch<R>(Stream<Object?>? Function(SqliteLocalAdapter a) open) => database._forward(_onAdapter(table, open));

  @override
  String get sqlTable => table;

  @override
  Future<void> initialize() => database._request(_building(table, fromMap, columns, schema, strictColumns));

  @override
  Future<void> dispose() => database._request(_disposing(table));

  /// The adapter's own transaction, begun and ended on the worker; [action]
  /// runs here.
  @override
  Future<R> transaction<R>(Future<R> Function() action) async {
    await _call((a) => a.database.execute('BEGIN IMMEDIATE'));
    try {
      final result = await action();
      await _call((a) => a.database.execute('COMMIT'));
      return result;
    } catch (_) {
      await _call((a) => a.database.execute('ROLLBACK'));
      rethrow;
    }
  }

  @override
  Future<List<T>> readAll({String? userId}) => _call((a) => a.readAll(userId: userId));
  @override
  Future<T?> read(String id, {String? userId}) => _call((a) => a.read(id, userId: userId));
  @override
  Future<Map<String, T>> readByIds(List<String> ids, {required String userId}) => _call((a) => a.readByIds(ids, userId: userId));
  @override
  Future<List<String>> getAllUserIds() => _call((a) => a.getAllUserIds());
  @override
  Future<PaginatedResult<T>> readAllPaginated(PaginationConfig config, {String? userId}) => _call((a) => a.readAllPaginated(config, userId: userId));
  @override
  Future<List<T>> query(DatumQuery query, {String? userId}) => _call((a) => a.query(query, userId: userId));
  @override
  Future<void> create(T entity) => _call((a) => a.create(entity));
  @override
  Future<void> update(T entity) => _call((a) => a.update(entity));
  @override
  Future<void> createAll(List<T> entities) => _call((a) => a.createAll(entities));
  @override
  Future<void> updateAll(List<T> entities) => _call((a) => a.updateAll(entities));
  @override
  Future<T> patch({required String id, required Map<String, dynamic> delta, String? userId}) => _call((a) => a.patch(id: id, delta: delta, userId: userId));
  @override
  Future<bool> delete(String id, {String? userId}) => _call((a) => a.delete(id, userId: userId));
  @override
  Future<void> deleteAll(List<String> ids, {String? userId}) => _call((a) => a.deleteAll(ids, userId: userId));
  @override
  Future<void> clearUserData(String userId) => _call((a) => a.clearUserData(userId));
  @override
  Future<void> clear() => _call((a) => a.clear());
  @override
  Future<List<DatumSyncOperation<T>>> getPendingOperations(String userId) => _call((a) => a.getPendingOperations(userId));
  @override
  Future<List<DatumSyncOperation<T>>> getPendingOperationsPage(String userId, {required int limit, int offset = 0}) => _call((a) => a.getPendingOperationsPage(userId, limit: limit, offset: offset));
  @override
  Future<int> getPendingOperationCount(String userId) => _call((a) => a.getPendingOperationCount(userId));
  @override
  Future<void> addPendingOperation(String userId, DatumSyncOperation<T> operation) => _call((a) => a.addPendingOperation(userId, operation));
  @override
  Future<void> removePendingOperation(String operationId) => _call((a) => a.removePendingOperation(operationId));
  @override
  Future<void> removePendingOperations(List<String> operationIds) => _call((a) => a.removePendingOperations(operationIds));
  @override
  Future<List<Map<String, dynamic>>> getRawPendingOperations() => _call((a) => a.getRawPendingOperations());
  @override
  Future<void> overwriteRawPendingOperations(List<Map<String, dynamic>> operations) => _call((a) => a.overwriteRawPendingOperations(operations));
  @override
  Future<DatumSyncMetadata?> getSyncMetadata(String userId) => _call((a) => a.getSyncMetadata(userId));
  @override
  Future<void> updateSyncMetadata(DatumSyncMetadata metadata, String userId) => _call((a) => a.updateSyncMetadata(metadata, userId));
  @override
  Future<void> saveLastSyncResult(String userId, DatumSyncResult<T> result) => _call((a) => a.saveLastSyncResult(userId, result));
  @override
  Future<DatumSyncResult<T>?> getLastSyncResult(String userId) => _call((a) => a.getLastSyncResult(userId));
  @override
  Future<int> getStoredSchemaVersion() => _call((a) => a.getStoredSchemaVersion());
  @override
  Future<void> setStoredSchemaVersion(int version) => _call((a) => a.setStoredSchemaVersion(version));
  @override
  Future<List<MigrationRecord>> getMigrationHistory() => _call((a) => a.getMigrationHistory());
  @override
  Future<void> recordMigration(MigrationRecord record) => _call((a) => a.recordMigration(record));
  @override
  Future<String?> getStoredSchemaFingerprint() => _call((a) => a.getStoredSchemaFingerprint());
  @override
  Future<void> setStoredSchemaFingerprint(String fingerprint) => _call((a) => a.setStoredSchemaFingerprint(fingerprint));
  @override
  Future<List<Map<String, dynamic>>> getAllRawData({String? userId}) => _call((a) => a.getAllRawData(userId: userId));
  @override
  Future<void> overwriteAllRawData(List<Map<String, dynamic>> data, {String? userId}) => _call((a) => a.overwriteAllRawData(data, userId: userId));
  @override
  Future<List<DatumRawRow>> rawQuery(DatumRawQuery query, {String? userId}) => _call((a) => a.rawQuery(query, userId: userId));
  @override
  Future<int> getStorageSize({String? userId}) => _call((a) => a.getStorageSize(userId: userId));

  @override
  Stream<DatumChangeDetail<T>> changeStream() => _watch((a) => a.changeStream());
  @override
  Stream<List<T>> watchAll({String? userId, bool includeInitialData = true}) => _watch((a) => a.watchAll(userId: userId, includeInitialData: includeInitialData));
  @override
  Stream<T?> watchById(String id, {String? userId}) => _watch((a) => a.watchById(id, userId: userId));
  @override
  Stream<PaginatedResult<T>> watchAllPaginated(PaginationConfig config, {String? userId}) => _watch((a) => a.watchAllPaginated(config, userId: userId));
  @override
  Stream<List<T>> watchQuery(DatumQuery query, {String? userId}) => _watch((a) => a.watchQuery(query, userId: userId));
  @override
  Stream<int> watchCount({DatumQuery? query, String? userId}) => _watch((a) => a.watchCount(query: query, userId: userId));
  @override
  Stream<T?> watchFirst({DatumQuery? query, String? userId}) => _watch((a) => a.watchFirst(query: query, userId: userId));
}

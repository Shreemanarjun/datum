import 'dart:async';
import 'dart:convert';

import 'package:datum/datum.dart';
import 'package:sqlite3/sqlite3.dart';

/// A [LocalAdapter] backed by a real SQLite database (`package:sqlite3`).
///
/// Unlike schemaless adapters, entities live in a real table with one column
/// per field, which unlocks the SQL-native half of the Datum feature set:
///
/// - **Query pushdown** — [query] compiles the [DatumQuery] to SQL via
///   `toSql` and lets SQLite filter/sort/limit, instead of loading
///   everything and matching in memory.
/// - **Real transactions** — [transaction] maps to `BEGIN`/`COMMIT`/
///   `ROLLBACK`, and SQLite rolls DDL and DML back together.
/// - **Native schema migrations** — mixes in [RawQueryCapable], so
///   `SqlMigrationExecutor` can run `SchemaMigration` chains as real
///   `ALTER TABLE`/`UPDATE` statements against the table.
/// - **Reactive watch streams** — change-notified re-reads, advertised via
///   [WatchableAdapter].
///
/// ```dart
/// final adapter = SqliteLocalAdapter<Task>(
///   database: sqlite3.open('app.db'), // or sqlite3.openInMemory()
///   table: 'tasks',
///   fromMap: Task.fromMap,
///   columns: {'title': 'TEXT', 'priority': 'INTEGER', 'done': 'BOOLEAN'},
/// );
/// await adapter.initialize();
/// ```
///
/// [columns] declares the entity's payload columns (`toDatumMap` keys →
/// SQLite types); the sync core columns (`id`, `userId`, `modifiedAt`,
/// `createdAt`, `version`, `isDeleted`) are created automatically. Columns
/// declared `BOOLEAN` are stored as 0/1 and decoded back to `bool`.
///
/// On Flutter, add `sqlite3_flutter_libs` to bundle the SQLite binary.
class SqliteLocalAdapter<T extends DatumEntityInterface> extends LocalAdapter<T>
    with
        TransactionalAdapter,
        PaginatedAdapter,
        WatchableAdapter,
        RawQueryCapable,
        SqlSchemaCapable,
        SchemaFingerprintCapable,
        PendingQueueMigrationCapable {
  SqliteLocalAdapter({
    required this.database,
    required this.table,
    required this.fromMap,
    this.columns = const {},
    this.schema,
    this.strictColumns = false,
  });

  /// The open SQLite database. The adapter does not own it exclusively;
  /// several adapters (one per entity type) can share one database.
  final Database database;

  /// The table entities of type [T] live in.
  final String table;

  /// Deserializes a row map into an entity.
  final T Function(Map<String, dynamic> map) fromMap;

  /// Payload columns: `toDatumMap` key → SQLite column type. When empty and
  /// [schema] is given, the payload columns are derived from it instead.
  final Map<String, String> columns;

  /// The declared runtime schema; derives the payload columns when [columns]
  /// is empty, and backs `DatumConfig.autoMigrate` reconciliation.
  final DatumSchema<T>? schema;

  /// When true, writing or patching a payload key that is not a declared
  /// column throws instead of silently dropping it.
  final bool strictColumns;

  // Rows are keyed by (id, userId): different users may own the same entity
  // id, matching the LocalAdapter contract. A single-column id PK let one
  // user's INSERT OR REPLACE silently overwrite another user's row.
  static const Map<String, String> _coreColumns = {
    'id': 'TEXT NOT NULL',
    'userId': 'TEXT NOT NULL',
    'modifiedAt': 'TEXT',
    'createdAt': 'TEXT',
    'version': 'INTEGER',
    'isDeleted': 'BOOLEAN',
  };

  final _changeController = StreamController<DatumChangeDetail<T>>.broadcast();

  String get _pendingOpsTable => '${table}__pending_ops';
  String get _syncStateTable => '${table}__sync_state';
  String get _metaTable => '${table}__meta';

  /// The migration history table: one row per applied or failed step.
  String get _migrationsTable => '${table}__migrations';

  @override
  String get sqlTable => table;

  String _q(String ident) => '"${ident.replaceAll('"', '""')}"';

  /// The effective payload columns: explicit [columns] win, else derived
  /// from [schema] (minus the core sync columns it also declares).
  late final Map<String, String> _payloadColumns = columns.isNotEmpty
      ? columns
      : ({...?schema?.sqlColumns()}
          ..removeWhere((key, _) => _coreColumns.containsKey(key)));

  /// Every column of the entity table, in declaration order.
  late final List<String> _allColumns = [
    ..._coreColumns.keys,
    ..._payloadColumns.keys,
  ];

  /// Columns decoded back to `bool` (declared BOOLEAN, or the core flag).
  late final Set<String> _boolColumns = {
    'isDeleted',
    for (final MapEntry(:key, :value) in _payloadColumns.entries)
      if (value.toUpperCase().contains('BOOL')) key,
  };

  @override
  Future<void> initialize() async {
    final defs = [
      for (final MapEntry(:key, :value) in _coreColumns.entries)
        '${_q(key)} $value',
      for (final MapEntry(:key, :value) in _payloadColumns.entries)
        '${_q(key)} $value',
      'PRIMARY KEY (${_q('id')}, ${_q('userId')})',
    ].join(', ');
    database
      ..execute('CREATE TABLE IF NOT EXISTS ${_q(table)} ($defs)')
      ..execute(
        'CREATE TABLE IF NOT EXISTS ${_q(_pendingOpsTable)} '
        '(id TEXT PRIMARY KEY, user_id TEXT NOT NULL, payload TEXT NOT NULL)',
      )
      ..execute(
        'CREATE INDEX IF NOT EXISTS ${_q('${_pendingOpsTable}_user')} '
        'ON ${_q(_pendingOpsTable)} (user_id)',
      )
      ..execute(
        'CREATE TABLE IF NOT EXISTS ${_q(_syncStateTable)} '
        '(user_id TEXT PRIMARY KEY, metadata TEXT, last_result TEXT)',
      )
      ..execute(
        'CREATE TABLE IF NOT EXISTS ${_q(_metaTable)} (key TEXT PRIMARY KEY, value TEXT NOT NULL)',
      )
      ..execute(
        'CREATE TABLE IF NOT EXISTS ${_q(_migrationsTable)} ('
        'seq INTEGER PRIMARY KEY AUTOINCREMENT, name TEXT NOT NULL, '
        'from_version INTEGER NOT NULL, to_version INTEGER NOT NULL, '
        'applied_at TEXT NOT NULL, duration_micros INTEGER NOT NULL, '
        'row_count INTEGER, error TEXT)',
      );
    _migrateLegacyPrimaryKey();
    // The (id, userId) primary key can't serve `WHERE userId = ?`.
    database.execute(
      'CREATE INDEX IF NOT EXISTS ${_q('${table}_userId')} '
      'ON ${_q(table)} (${_q('userId')})',
    );
  }

  /// Tables created before composite keying carry `id TEXT PRIMARY KEY`,
  /// which lets one user's `INSERT OR REPLACE` overwrite another user's row.
  /// SQLite cannot alter a primary key in place, so rebuild the table with
  /// `PRIMARY KEY (id, userId)`, preserving every existing column (including
  /// ones added by manual migrations that this adapter doesn't declare).
  void _migrateLegacyPrimaryKey() {
    final info = database.select('PRAGMA table_info(${_q(table)})');
    if (info.isEmpty) return;
    final composite = info.any(
      (row) => row['name'] == 'userId' && (row['pk'] as int) > 0,
    );
    if (composite) return;

    final names = [for (final row in info) row['name'] as String];
    final defs = [
      for (final row in info)
        '${_q(row['name'] as String)} ${row['type']}'
            '${(row['notnull'] as int) == 1 ? ' NOT NULL' : ''}'
            '${row['dflt_value'] != null ? ' DEFAULT ${row['dflt_value']}' : ''}',
      'PRIMARY KEY (${_q('id')}, ${_q('userId')})',
    ].join(', ');
    final columnList = names.map(_q).join(', ');
    final rebuilt = '${table}__pk_rebuild';

    database.execute('BEGIN IMMEDIATE');
    try {
      database
        ..execute('CREATE TABLE ${_q(rebuilt)} ($defs)')
        ..execute(
          'INSERT INTO ${_q(rebuilt)} ($columnList) SELECT $columnList FROM ${_q(table)}',
        )
        ..execute('DROP TABLE ${_q(table)}')
        ..execute('ALTER TABLE ${_q(rebuilt)} RENAME TO ${_q(table)}')
        ..execute('COMMIT');
    } catch (_) {
      database.execute('ROLLBACK');
      rethrow;
    }
  }

  // --- Row codecs ----------------------------------------------------------

  Object? _encode(Object? value) => switch (value) {
    bool() => value ? 1 : 0,
    DateTime() => value.toIso8601String(),
    _ => value,
  };

  Map<String, dynamic> _decodeRow(Map<String, Object?> row) => {
    for (final MapEntry(:key, :value) in row.entries)
      key: _boolColumns.contains(key) ? (value == 1 || value == true) : value,
  };

  T _entityFromRow(Map<String, Object?> row) => fromMap(_decodeRow(row));

  void _notify(
    String entityId,
    String userId,
    DatumOperationType type,
    T? data,
  ) {
    if (_changeController.isClosed) return;
    _changeController.add(
      DatumChangeDetail<T>(
        entityId: entityId,
        userId: userId,
        type: type,
        data: data,
        timestamp: DateTime.now(),
      ),
    );
  }

  // --- Reads ---------------------------------------------------------------

  @override
  Future<List<T>> readAll({String? userId}) async {
    // Page by page with pauses: reading a big table does not hold the isolate.
    final budget = EventLoopBudget();
    final all = <T>[];
    String? cursor;
    do {
      final page = await readAllPaginated(PaginationConfig(pageSize: 1000, cursor: cursor), userId: userId);
      all.addAll(page.items);
      cursor = page.nextCursor;
      await budget.pause();
    } while (cursor != null);
    return all;
  }

  @override
  Future<T?> read(String id, {String? userId}) async {
    final rows = userId == null
        ? database.select('SELECT * FROM ${_q(table)} WHERE ${_q('id')} = ?', [
            id,
          ])
        : database.select(
            'SELECT * FROM ${_q(table)} WHERE ${_q('id')} = ? AND ${_q('userId')} = ?',
            [id, userId],
          );
    return rows.isEmpty ? null : _entityFromRow(rows.first);
  }

  @override
  Future<Map<String, T>> readByIds(
    List<String> ids, {
    required String userId,
  }) async {
    if (ids.isEmpty) return {};
    final placeholders = List.filled(ids.length, '?').join(', ');
    final rows = database.select(
      'SELECT * FROM ${_q(table)} WHERE ${_q('userId')} = ? AND ${_q('id')} IN ($placeholders)',
      [userId, ...ids],
    );
    return {for (final row in rows) row['id'] as String: _entityFromRow(row)};
  }

  @override
  Future<List<String>> getAllUserIds() async {
    return database
        .select('SELECT DISTINCT ${_q('userId')} FROM ${_q(table)}')
        .map((r) => r['userId'] as String)
        .toList();
  }

  @override
  Future<PaginatedResult<T>> readAllPaginated(
    PaginationConfig config, {
    String? userId,
  }) async {
    final args = userId != null ? [userId] : <Object?>[];
    // A cursor is [total, id, userId] of the last row: the next page starts
    // after that key, so a walk over the table is linear (OFFSET re-reads
    // what it skips) and a row rewritten meanwhile is not read twice.
    final cursor = config.cursor == null ? null : jsonDecode(config.cursor!) as List;
    final total = cursor?[0] as int? ?? await _countRows(table, userId == null ? '' : '${_q('userId')} = ?', args);
    final page = (config.currentPage ?? 1).clamp(1, 1 << 31);
    final order = 'ORDER BY ${_q('id')}, ${_q('userId')}';
    // One row more than the page tells whether another page follows.
    final rows = cursor != null
        ? database.select(
            // `+` keeps the planner off the userId index, which would sort the whole table for every page.
            'SELECT * FROM ${_q(table)} WHERE ${userId != null ? '+${_q('userId')} = ? AND' : ''} (${_q('id')}, ${_q('userId')}) > (?, ?) $order LIMIT ?',
            [...args, cursor[1], cursor[2], config.pageSize + 1],
          )
        : database.select('SELECT * FROM ${_q(table)} ${userId != null ? 'WHERE +${_q('userId')} = ?' : ''} $order LIMIT ? OFFSET ?', [...args, config.pageSize + 1, (page - 1) * config.pageSize]);
    final items = rows.take(config.pageSize).map(_entityFromRow).toList();
    final hasMore = rows.length > config.pageSize;
    return PaginatedResult(
      items: items,
      totalCount: total,
      currentPage: page,
      totalPages: total == 0 ? 0 : (total / config.pageSize).ceil(),
      hasMore: hasMore,
      nextCursor: hasMore ? jsonEncode([total, items.last.id, items.last.userId]) : null,
    );
  }

  @override
  Future<List<T>> query(DatumQuery query, {String? userId}) async {
    final (:sql, :params) = _scopedSql(query, userId);
    return database.select(sql, params).map(_entityFromRow).toList();
  }

  Future<int> _count(DatumQuery? query, String? userId) async {
    if (query == null) return _countRows(table, userId == null ? '' : '${_q('userId')} = ?', [?userId]);
    final (:sql, :params) = _scopedSql(query, userId);
    return database.select('SELECT COUNT(*) AS c FROM ($sql)', params).first['c'] as int;
  }

  /// Counts the rows of [table] that match [where], a range of rowids at a
  /// time with pauses: one COUNT over a million rows holds a frame twice over.
  Future<int> _countRows(String table, String where, List<Object?> args) async {
    final last = database.select('SELECT MAX(rowid) AS m FROM ${_q(table)}').first['m'] as int? ?? 0;
    final budget = EventLoopBudget();
    var count = 0;
    for (var from = 0; from < last; from += 50000) {
      count += database.select('SELECT COUNT(*) AS c FROM ${_q(table)} WHERE ${where.isEmpty ? '' : '$where AND '}rowid > ? AND rowid <= ?', [...args, from, from + 50000]).first['c'] as int;
      await budget.pause();
    }
    return count;
  }

  ({String sql, List<Object?> params}) _scopedSql(
    DatumQuery query,
    String? userId,
  ) {
    // Push the query down to SQLite. User scoping joins the query's own
    // filters so LIMIT/OFFSET apply AFTER scoping, as callers expect.
    // The caller's filters are wrapped in a composite so the userId scope
    // ALWAYS ANDs with them — appending it flat would make it just another
    // alternative under LogicalOperator.or, leaking other users' rows.
    final scoped = userId == null
        ? query
        : DatumQuery(
            filters: [
              if (query.filters.isNotEmpty)
                CompositeFilter(query.filters, query.logicalOperator),
              Filter('userId', FilterOperator.equals, userId),
            ],
            sorting: query.sorting,
            limit: query.limit,
            offset: query.offset,
            logicalOperator: LogicalOperator.and,
          );
    final (:sql, :params) = scoped.toSql(table);
    // Filter values arrive as Dart objects (DateTime, bool) that sqlite3's
    // binder rejects or misreads — encode them like the write path does.
    return (sql: sql, params: params.map(_encode).toList());
  }

  // --- Writes --------------------------------------------------------------

  /// Throws when [strictColumns] is on and [keys] contains undeclared ones.
  void _checkDeclared(Iterable<String> keys) {
    if (!strictColumns) return;
    final unknown = keys.where((k) => !_allColumns.contains(k)).toList();
    if (unknown.isNotEmpty) {
      throw ArgumentError(
        'Undeclared column(s) for "$table": ${unknown.join(', ')}. '
        'Declare them in columns:/schema:, or disable strictColumns.',
      );
    }
  }

  /// [entity]'s map with the key columns taken from the entity itself, so an
  /// entity whose map spells them differently (`user_id`) still lands in them.
  Map<String, dynamic> _rowOf(T entity) => {...entity.toDatumMap(), 'id': entity.id, 'userId': entity.userId};

  /// Upserts a row from its map form, covering the table's known columns.
  void _insertRow(Map<String, dynamic> map) {
    _checkDeclared(map.keys);
    final cols = _allColumns.where(map.containsKey).toList();
    final placeholders = List.filled(cols.length, '?').join(', ');
    database.execute(
      'INSERT OR REPLACE INTO ${_q(table)} '
      '(${cols.map(_q).join(', ')}) VALUES ($placeholders)',
      [for (final c in cols) _encode(map[c])],
    );
  }

  @override
  Future<void> create(T entity) async {
    _insertRow(_rowOf(entity));
    _notify(entity.id, entity.userId, DatumOperationType.create, entity);
  }

  @override
  Future<void> update(T entity) async {
    _insertRow(_rowOf(entity));
    _notify(entity.id, entity.userId, DatumOperationType.update, entity);
  }

  @override
  Future<void> createAll(List<T> entities) =>
      _writeAll(entities, DatumOperationType.create);

  @override
  Future<void> updateAll(List<T> entities) =>
      _writeAll(entities, DatumOperationType.update);

  /// Runs [writes] in ONE transaction (one commit/fsync instead of one per
  /// statement), joining the caller's transaction if one is already open.
  void _atomic(void Function() writes) {
    final owns = database.autocommit;
    if (owns) database.execute('BEGIN IMMEDIATE');
    try {
      writes();
      if (owns) database.execute('COMMIT');
    } catch (_) {
      if (owns) database.execute('ROLLBACK');
      rethrow;
    }
  }

  Future<void> _writeAll(List<T> entities, DatumOperationType type) async {
    if (entities.isEmpty) return;
    _atomic(() {
      for (final entity in entities) {
        _insertRow(_rowOf(entity));
      }
    });
    for (final entity in entities) {
      _notify(entity.id, entity.userId, type, entity);
    }
  }

  @override
  Future<T> patch({
    required String id,
    required Map<String, dynamic> delta,
    String? userId,
  }) async {
    _checkDeclared(delta.keys);
    final cols = delta.keys.where(_allColumns.contains).toList();
    if (cols.isNotEmpty) {
      final assignments = cols.map((c) => '${_q(c)} = ?').join(', ');
      final where = userId != null
          ? '${_q('id')} = ? AND ${_q('userId')} = ?'
          : '${_q('id')} = ?';
      database.execute('UPDATE ${_q(table)} SET $assignments WHERE $where', [
        for (final c in cols) _encode(delta[c]),
        id,
        if (userId != null) userId,
      ]);
    }
    final patched = await read(id, userId: userId);
    if (patched == null) {
      throw EntityNotFoundException(
        message: 'Cannot patch $id: not found in $table',
      );
    }
    _notify(id, patched.userId, DatumOperationType.update, patched);
    return patched;
  }

  @override
  Future<bool> delete(String id, {String? userId}) async {
    final existing = await read(id, userId: userId);
    if (existing == null) return false;
    // Scope the DELETE like the read above — rows are keyed by (id, userId),
    // so an unscoped delete-by-id would take other users' rows with it.
    if (userId != null) {
      database.execute(
        'DELETE FROM ${_q(table)} WHERE ${_q('id')} = ? AND ${_q('userId')} = ?',
        [id, userId],
      );
    } else {
      database.execute('DELETE FROM ${_q(table)} WHERE ${_q('id')} = ?', [id]);
    }
    _notify(id, existing.userId, DatumOperationType.delete, existing);
    return true;
  }

  @override
  Future<void> clearUserData(String userId) async {
    database
      ..execute('DELETE FROM ${_q(table)} WHERE ${_q('userId')} = ?', [userId])
      ..execute('DELETE FROM ${_q(_pendingOpsTable)} WHERE user_id = ?', [
        userId,
      ])
      ..execute('DELETE FROM ${_q(_syncStateTable)} WHERE user_id = ?', [
        userId,
      ]);
    _notify('*', userId, DatumOperationType.delete, null);
  }

  @override
  Future<void> clear() async {
    database
      ..execute('DELETE FROM ${_q(table)}')
      ..execute('DELETE FROM ${_q(_pendingOpsTable)}')
      ..execute('DELETE FROM ${_q(_syncStateTable)}');
    _notify('*', '', DatumOperationType.delete, null);
  }

  // --- Pending operations --------------------------------------------------

  @override
  Future<List<DatumSyncOperation<T>>> getPendingOperations(
    String userId,
  ) async {
    // A page at a time, decoded with pauses: a long queue never holds a frame.
    const page = 500;
    final budget = EventLoopBudget();
    final ops = <DatumSyncOperation<T>>[];
    for (var after = 0;;) {
      final rows = database.select(
        'SELECT rowid, payload FROM ${_q(_pendingOpsTable)} WHERE user_id = ? AND rowid > ? ORDER BY rowid LIMIT $page',
        [userId, after],
      );
      ops.addAll(await budget.mapAll(rows, _operationFromRow));
      if (rows.length < page) return ops;
      after = rows.last['rowid'] as int;
      await budget.pause();
    }
  }

  DatumSyncOperation<T> _operationFromRow(Row row) => DatumSyncOperation<T>.fromMap(Map<String, dynamic>.from(jsonDecode(row['payload'] as String) as Map), fromMap);

  @override
  Future<List<DatumSyncOperation<T>>> getPendingOperationsPage(String userId, {required int limit, int offset = 0}) => EventLoopBudget().mapAll(
        database.select('SELECT payload FROM ${_q(_pendingOpsTable)} WHERE user_id = ? ORDER BY rowid LIMIT ? OFFSET ?', [userId, limit, offset]),
        _operationFromRow,
      );

  @override
  Future<int> getPendingOperationCount(String userId) => _countRows(_pendingOpsTable, 'user_id = ?', [userId]);

  @override
  Future<void> addPendingOperation(
    String userId,
    DatumSyncOperation<T> operation,
  ) async {
    database.execute(
      // Upsert keeps the rowid, so a retried op holds its queue position
      // (INSERT OR REPLACE would re-insert it at the end).
      'INSERT INTO ${_q(_pendingOpsTable)} (id, user_id, payload) VALUES (?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET user_id = excluded.user_id, payload = excluded.payload',
      [operation.id, userId, jsonEncode(operation.toMap())],
    );
  }

  @override
  Future<void> removePendingOperation(String operationId) async {
    database.execute('DELETE FROM ${_q(_pendingOpsTable)} WHERE id = ?', [
      operationId,
    ]);
  }

  @override
  Future<void> removePendingOperations(List<String> operationIds) async {
    // One statement is one commit: a commit per operation made a long upload slow.
    for (var i = 0; i < operationIds.length; i += 500) {
      final ids = operationIds.skip(i).take(500).toList();
      database.execute('DELETE FROM ${_q(_pendingOpsTable)} WHERE id IN (${List.filled(ids.length, '?').join(', ')})', ids);
    }
  }

  @override
  Future<List<Map<String, dynamic>>> getRawPendingOperations() async => [
    for (final row in database.select('SELECT payload FROM ${_q(_pendingOpsTable)} ORDER BY rowid'))
      Map<String, dynamic>.from(jsonDecode(row['payload'] as String) as Map),
  ];

  @override
  Future<void> overwriteRawPendingOperations(List<Map<String, dynamic>> operations) async => _atomic(() {
    database.execute('DELETE FROM ${_q(_pendingOpsTable)}');
    for (final op in operations) {
      database.execute(
        'INSERT INTO ${_q(_pendingOpsTable)} (id, user_id, payload) VALUES (?, ?, ?)',
        [op['id'], op['userId'], jsonEncode(op)],
      );
    }
  });

  // --- Sync state ----------------------------------------------------------

  @override
  Future<DatumSyncMetadata?> getSyncMetadata(String userId) async {
    final rows = database.select(
      'SELECT metadata FROM ${_q(_syncStateTable)} WHERE user_id = ?',
      [userId],
    );
    final raw = rows.isEmpty ? null : rows.first['metadata'] as String?;
    if (raw == null) return null;
    return DatumSyncMetadata.fromMap(
      Map<String, dynamic>.from(jsonDecode(raw) as Map),
    );
  }

  @override
  Future<void> updateSyncMetadata(
    DatumSyncMetadata metadata,
    String userId,
  ) async {
    database.execute(
      'INSERT INTO ${_q(_syncStateTable)} (user_id, metadata) VALUES (?, ?) '
      'ON CONFLICT(user_id) DO UPDATE SET metadata = excluded.metadata',
      [userId, jsonEncode(metadata.toMap())],
    );
  }

  @override
  Future<void> saveLastSyncResult(
    String userId,
    DatumSyncResult<T> result,
  ) async {
    database.execute(
      'INSERT INTO ${_q(_syncStateTable)} (user_id, last_result) VALUES (?, ?) '
      'ON CONFLICT(user_id) DO UPDATE SET last_result = excluded.last_result',
      [userId, jsonEncode(result.toMap())],
    );
  }

  @override
  Future<DatumSyncResult<T>?> getLastSyncResult(String userId) async {
    final rows = database.select(
      'SELECT last_result FROM ${_q(_syncStateTable)} WHERE user_id = ?',
      [userId],
    );
    final raw = rows.isEmpty ? null : rows.first['last_result'] as String?;
    if (raw == null) return null;
    return DatumSyncResult<T>.fromMap(
      Map<String, dynamic>.from(jsonDecode(raw) as Map),
    );
  }

  @override
  Future<int> getStoredSchemaVersion() async {
    final rows = database.select(
      "SELECT value FROM ${_q(_metaTable)} WHERE key = 'schema_version'",
    );
    return rows.isEmpty ? 0 : int.parse(rows.first['value'] as String);
  }

  @override
  Future<List<MigrationRecord>> getMigrationHistory() async => [
        for (final row in database.select('SELECT * FROM ${_q(_migrationsTable)} ORDER BY seq'))
          MigrationRecord(
            name: row['name'] as String,
            fromVersion: row['from_version'] as int,
            toVersion: row['to_version'] as int,
            appliedAt: DateTime.parse(row['applied_at'] as String),
            duration: Duration(microseconds: row['duration_micros'] as int),
            rowCount: row['row_count'] as int?,
            error: row['error'] as String?,
          ),
      ];

  @override
  Future<void> recordMigration(MigrationRecord record) async {
    database.execute(
      'INSERT INTO ${_q(_migrationsTable)} (name, from_version, to_version, applied_at, duration_micros, row_count, error) '
      'VALUES (?, ?, ?, ?, ?, ?, ?)',
      [
        record.name,
        record.fromVersion,
        record.toVersion,
        record.appliedAt.toUtc().toIso8601String(),
        record.duration.inMicroseconds,
        record.rowCount,
        record.error,
      ],
    );
  }

  @override
  Future<void> setStoredSchemaVersion(int version) async {
    database.execute(
      "INSERT OR REPLACE INTO ${_q(_metaTable)} (key, value) VALUES ('schema_version', ?)",
      ['$version'],
    );
  }

  @override
  Future<String?> getStoredSchemaFingerprint() async {
    final rows = database.select(
      "SELECT value FROM ${_q(_metaTable)} WHERE key = 'schema_fingerprint'",
    );
    return rows.isEmpty ? null : rows.first['value'] as String;
  }

  @override
  Future<void> setStoredSchemaFingerprint(String fingerprint) async {
    database.execute(
      "INSERT OR REPLACE INTO ${_q(_metaTable)} (key, value) VALUES ('schema_fingerprint', ?)",
      [fingerprint],
    );
  }

  // --- Raw data / migrations ----------------------------------------------

  @override
  Future<List<Map<String, dynamic>>> getAllRawData({String? userId}) async {
    final rows = userId == null
        ? database.select('SELECT * FROM ${_q(table)}')
        : database.select(
            'SELECT * FROM ${_q(table)} WHERE ${_q('userId')} = ?',
            [userId],
          );
    return rows.map(_decodeRow).toList();
  }

  @override
  Future<void> overwriteAllRawData(
    List<Map<String, dynamic>> data, {
    String? userId,
  }) async {
    if (userId != null) {
      database.execute('DELETE FROM ${_q(table)} WHERE ${_q('userId')} = ?', [
        userId,
      ]);
    } else {
      database.execute('DELETE FROM ${_q(table)}');
    }
    data.forEach(_insertRow);
  }

  @override
  Future<List<DatumRawRow>> rawQuery(
    DatumRawQuery query, {
    String? userId,
  }) async {
    final sql = query.sql;
    if (sql == null) {
      throw ArgumentError(
        'SqliteLocalAdapter.rawQuery requires DatumRawQuery.sql',
      );
    }
    final head = sql.trimLeft().toUpperCase();
    if (head.startsWith('SELECT') || head.startsWith('PRAGMA')) {
      return database.select(sql, query.args).map(_decodeRow).toList();
    }
    database.execute(sql, query.args);
    return const [];
  }

  // --- Transactions --------------------------------------------------------

  @override
  Future<R> transaction<R>(Future<R> Function() action) async {
    database.execute('BEGIN IMMEDIATE');
    try {
      final result = await action();
      database.execute('COMMIT');
      return result;
    } catch (_) {
      database.execute('ROLLBACK');
      rethrow;
    }
  }

  // --- Reactive ------------------------------------------------------------

  @override
  Stream<DatumChangeDetail<T>>? changeStream() => _changeController.stream;

  Stream<S> _watch<S>(
    Future<S> Function() read, {
    String? userId,
    String? entityId,
    bool includeInitialData = true,
  }) => rereadingWatch(
    _changeController.stream.where(
      (e) =>
          e.entityId == '*' ||
          ((userId == null || e.userId == userId) &&
              (entityId == null || e.entityId == entityId)),
    ),
    read,
    includeInitialData: includeInitialData,
  );

  @override
  Stream<List<T>>? watchAll({String? userId, bool includeInitialData = true}) =>
      _watch(
        () => readAll(userId: userId),
        userId: userId,
        includeInitialData: includeInitialData,
      );

  @override
  Stream<T?>? watchById(String id, {String? userId}) =>
      _watch(() => read(id, userId: userId), userId: userId, entityId: id);

  @override
  Stream<List<T>>? watchQuery(DatumQuery query, {String? userId}) =>
      _watch(() => this.query(query, userId: userId), userId: userId);

  @override
  Stream<int>? watchCount({DatumQuery? query, String? userId}) =>
      _watch(() => _count(query, userId), userId: userId);

  @override
  Stream<T?>? watchFirst({DatumQuery? query, String? userId}) =>
      _watch(() async {
        final items = await this.query(
          (query ?? const DatumQuery()).copyWith(limit: 1),
          userId: userId,
        );
        return items.isEmpty ? null : items.first;
      }, userId: userId);

  @override
  Stream<PaginatedResult<T>>? watchAllPaginated(
    PaginationConfig config, {
    String? userId,
  }) => _watch(() => readAllPaginated(config, userId: userId), userId: userId);

  // --- Lifecycle -----------------------------------------------------------

  @override
  Future<int> getStorageSize({String? userId}) async {
    final rows = await getAllRawData(userId: userId);
    return utf8.encode(jsonEncode(rows)).length;
  }

  @override
  Future<void> dispose() async {
    if (!_changeController.isClosed) await _changeController.close();
    // The database is shared/caller-owned; the caller closes it.
  }
}

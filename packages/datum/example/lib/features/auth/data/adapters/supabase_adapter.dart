import 'dart:async';
import 'dart:convert';
import 'dart:ui';

import 'package:datum/datum.dart';
import 'package:example/bootstrap.dart';
import 'package:example/const/secrets.dart';

import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:recase/recase.dart';

/// Retries a dropped realtime subscription with capped exponential backoff
/// (1, 2, 4, 8, 16, then every 30 seconds). It never gives up.
class _SubscriptionRetryManager {
  Timer? _retryTimer;
  Timer? _settled;
  int _attempts = 0;

  bool get hasFailures => _attempts > 0;

  void scheduleRetry(
      String tableName, bool isAuthenticated, VoidCallback retry) {
    if (_retryTimer != null || !isAuthenticated) return;
    _settled?.cancel();
    final delay = Duration(seconds: _attempts < 5 ? 1 << _attempts : 30);
    _attempts++;
    talker.warning(
        'Realtime for $tableName dropped; retry $_attempts in ${delay.inSeconds}s');
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      retry();
    });
  }

  /// The feed reports it is subscribed. A server that drops it again at once
  /// (the table is gone) must not restart the backoff: the failures are
  /// forgotten only once the feed has stayed up for half a minute.
  void subscribed() {
    _retryTimer?.cancel();
    _retryTimer = null;
    _settled?.cancel();
    _settled = Timer(const Duration(seconds: 30), () => _attempts = 0);
  }

  void reset() {
    subscribed();
    _settled?.cancel();
    _attempts = 0;
  }

  void dispose() => reset();
}

class _SupabaseAdapterState<T extends DatumEntityInterface> {
  RealtimeChannel? channel;
  StreamController<DatumChangeDetail<T>>? streamController;
  final Map<String, RealtimeChannel> relatedChannels = {};
  final _SubscriptionRetryManager retryManager = _SubscriptionRetryManager();

  // Authentication
  StreamSubscription<AuthState>? authSubscription;
  bool isAuthenticated = false;
  final StreamController<bool> authStateController =
      StreamController<bool>.broadcast();
}

class SupabaseRemoteAdapter<T extends DatumEntityInterface>
    extends RemoteAdapter<T>
    with DeltaSyncCapable<T>, GuardedWriteCapable<T>, GuardedBatchWriteCapable<T>, PagedReadCapable<T> {
  final String tableName;
  final T Function(Map<String, dynamic>) fromMap;
  final SupabaseClient? _clientOverride;

  SupabaseRemoteAdapter({
    required this.tableName,
    required this.fromMap,
    SupabaseClient? clientOverride,
  }) : _clientOverride = clientOverride;

  // Static state registry to keep adapter instances sendable
  static final Map<String, _SupabaseAdapterState> _states = {};

  // Per table AND client: two clients (accounts/devices) on one table must not
  // share a realtime channel, auth flag or change stream.
  String get _stateKey =>
      '$tableName#${_clientOverride == null ? 'default' : identityHashCode(_clientOverride)}';

  _SupabaseAdapterState<T> get _state {
    final state = _states[_stateKey] ??= _SupabaseAdapterState<T>();
    return state as _SupabaseAdapterState<T>;
  }

  // Core components accessors
  RealtimeChannel? get _channel => _state.channel;
  set _channel(RealtimeChannel? value) => _state.channel = value;

  StreamController<DatumChangeDetail<T>>? get _streamController =>
      _state.streamController;
  set _streamController(StreamController<DatumChangeDetail<T>>? value) =>
      _state.streamController = value;

  Map<String, RealtimeChannel> get _relatedChannels => _state.relatedChannels;

  _SubscriptionRetryManager get _retryManager => _state.retryManager;

  // Authentication accessors
  StreamSubscription<AuthState>? get _authSubscription =>
      _state.authSubscription;
  set _authSubscription(StreamSubscription<AuthState>? value) =>
      _state.authSubscription = value;

  bool get _isAuthenticated => _state.isAuthenticated;
  set _isAuthenticated(bool value) => _state.isAuthenticated = value;

  StreamController<bool> get _authStateController => _state.authStateController;

  SupabaseClient get _client {
    if (_clientOverride != null) return _clientOverride!;

    try {
      // Check if Supabase is already initialized in this isolate
      return Supabase.instance.client;
    } catch (_) {
      // Not initialized, do it now. This happens in worker isolates.
      // We use the secrets directly since they are constants.
      Supabase.initialize(
        url: Secrets.SUPABASE_URL,
        publishableKey: Secrets.SUPABASE_ANON_KEY,
      );
      return Supabase.instance.client;
    }
  }

  // One row per (user, entity table): every manager has its own hashes and
  // counts, so managers never overwrite each other's sync state.
  String get _metadataTableName => 'sync_metadata';

  Stream<bool> get authStateStream => _authStateController.stream;

  /// Runs a PostgREST call with its failures mapped onto Datum exceptions: a
  /// missing or expired session is an [AuthenticationException] (sync
  /// pauses), an RLS rejection an [AuthorizationException] (the write parks).
  Future<R> _guarded<R>(Future<R> Function() call) async {
    if (_client.auth.currentSession == null) {
      throw const AuthenticationException(message: 'No Supabase session');
    }
    try {
      return await call();
    } on PostgrestException catch (e) {
      final (:code, :message) = _postgresError(e);
      final details = e.toJson();
      if (code == '401' || code.startsWith('PGRST30')) {
        throw AuthenticationException(message: message, details: details);
      }
      if (code == '42501') {
        throw AuthorizationException(message: message, details: details);
      }
      // Class 22 (data) / 23 (integrity): the row itself is rejected.
      if (code.startsWith('22') || code.startsWith('23')) {
        throw ValidationException(message: message, details: details);
      }
      // A table or column this app version uses is not there (any more).
      if (const {'PGRST204', 'PGRST205', '42703', '42P01', '42804'}
          .contains(code)) {
        throw BadRequestException(
            message: "The server's '$tableName' table does not match this "
                'app version: $message',
            details: details);
      }
      rethrow;
    }
  }

  /// A server row as an entity. A row this app version cannot read (the
  /// server's columns changed) fails with the table, the row and the cause.
  T _entity(Map<String, dynamic> row) {
    try {
      return fromMap(_toCamelCase(row));
    } on DatumException {
      rethrow;
    } on Object catch (e) {
      throw SerializationException(
          message: "This app version cannot read row ${row['id']} of "
              "'$tableName': $e");
    }
  }

  /// The Postgres error inside [e]. PostgREST may deliver it JSON-encoded in
  /// the message with only the HTTP status as the code.
  static ({String code, String message}) _postgresError(PostgrestException e) {
    try {
      final inner = jsonDecode(e.message);
      if (inner is Map && inner['code'] is String) {
        return (code: inner['code'] as String, message: '${inner['message']}');
      }
    } on FormatException {
      // Plain message.
    }
    return (code: e.code ?? '', message: e.message);
  }

  /// Rows changed since [since], by the server-maintained `updated_at`.
  @override
  Future<List<T>> readSince(DateTime since,
          {String? userId, DatumSyncScope? scope}) =>
      _guarded(() => _pagedRows(() {
            PostgrestFilterBuilder query = _client
                .from(tableName)
                .select()
                .gt('updated_at', since.toUtc().toIso8601String());
            if (userId != null) query = query.eq('user_id', userId);
            for (final condition in scope?.query.filters ?? const []) {
              query = _applyFilter(query, condition);
            }
            return query;
          }));

  @override
  Future<bool> delete(String id, {String? userId}) => _guarded(() async {
        try {
          final response = await _client
              .from(tableName)
              .delete()
              .eq(
                'id',
                id,
              )
              .select();
          return response.isNotEmpty;
        } on PostgrestException catch (e) {
          // PGRST116: "Cannot coerce the result to a single JSON object" - means no rows were affected
          if (e.code == 'PGRST116') {
            return false;
          }
          rethrow;
        }
      });

  @override
  Future<AdapterHealthStatus> checkHealth() async {
    try {
      // Check authentication first
      if (_client.auth.currentSession?.accessToken == null) {
        return AdapterHealthStatus.unhealthy;
      }

      // Perform a lightweight query to verify DB connectivity
      await _client.from(tableName).select('id').limit(1).maybeSingle();
      return AdapterHealthStatus.healthy;
    } catch (e) {
      talker.error("❌ [Adapter] Health check failed for table: $tableName", e);
      return AdapterHealthStatus.unhealthy;
    }
  }

  @override
  Future<List<T>> readAll({String? userId, DatumSyncScope? scope}) =>
      _guarded(() => _readAll(userId, scope));

  Future<List<T>> _readAll(String? userId, DatumSyncScope? scope) =>
      _pagedRows(() => _rowsOf(userId, scope));

  /// The engine's full read, a page at a time: a first pull of a large
  /// table is never held as one list.
  @override
  Future<({List<T> items, String? nextCursor})> readPage(String? cursor,
          {String? userId, DatumSyncScope? scope}) =>
      _guarded(() => _page(() => _rowsOf(userId, scope), cursor));

  PostgrestFilterBuilder _rowsOf(String? userId, DatumSyncScope? scope) {
    PostgrestFilterBuilder query = _client.from(tableName).select();
    // Row-level security may let a session see more than its own rows
    // (shared data, a stale session): a sync for one user pulls only theirs.
    if (userId != null) query = query.eq('user_id', userId);
    for (final condition in scope?.query.filters ?? const []) {
      query = _applyFilter(query, condition);
    }
    return query;
  }

  /// The rows of [select] after id [after], and the id to go on from:
  /// PostgREST returns at most `max_rows` (1,000) per request. Keyed by id,
  /// so a delete cannot shift a page.
  Future<({List<T> items, String? nextCursor})> _page(
      PostgrestFilterBuilder Function() select, String? after) async {
    const size = 1000;
    var query = select();
    if (after != null) query = query.gt('id', after);
    final List batch = await query.order('id', ascending: true).limit(size);
    final items = await EventLoopBudget()
        .mapAll(batch, (row) => _entity(row as Map<String, dynamic>));
    final next = batch.length < size ? null : (batch.last as Map)['id'];
    return (items: items, nextCursor: next as String?);
  }

  /// Every row of [select], read page by page.
  Future<List<T>> _pagedRows(PostgrestFilterBuilder Function() select) async {
    final rows = <T>[];
    String? after;
    do {
      final page = await _page(select, after);
      rows.addAll(page.items);
      after = page.nextCursor;
    } while (after != null);
    return rows;
  }

  @override
  Future<T?> read(String id, {String? userId}) async {
    final response = await _client.from(tableName).select().eq('id', id);

    if (response.length > 1) {
      return null;
    }
    return _entity(response.first);
  }

  @override
  Future<DatumSyncMetadata?> getSyncMetadata(String userId) async {
    talker.info(
        "🔍 [Adapter] getSyncMetadata called for userId: $userId, table: $_metadataTableName");

    try {
      talker.debug(
          "🔍 [Adapter] Executing query: SELECT from $_metadataTableName WHERE user_id = $userId");
      final response = await _client
          .from(_metadataTableName)
          .select()
          .eq('user_id', userId)
          .eq('entity_table', tableName)
          .maybeSingle();

      talker.info(
          "✅ [Adapter] getSyncMetadata query successful, response: ${response != null ? 'found' : 'null'}");

      if (response == null) {
        talker.debug(
            "🔍 [Adapter] No sync metadata found for user $userId, returning null");
        return null;
      }

      talker.debug("🔍 [Adapter] Parsing sync metadata response: $response");
      final metadata = DatumSyncMetadata.fromMap(response);
      talker.info(
          "✅ [Adapter] Successfully parsed sync metadata for user $userId");
      return metadata;
    } catch (e, stackTrace) {
      talker.error("❌ [Adapter] getSyncMetadata failed for user $userId - $e",
          stackTrace);
      rethrow;
    }
  }

  @override
  Future<bool> isConnected() async {
    try {
      // Perform a lightweight query to verify connectivity
      // optimizing for speed with limit(1) and maybeSingle()
      await _client.from(tableName).select('id').limit(1).maybeSingle();
      return true;
    } catch (e) {
      talker.debug("Connectivity check failed: $e");
      return false;
    }
  }

  @override
  Future<void> create(T entity) => _guarded(() async {
        final data = _toSnakeCase(entity.toDatumMap(target: MapTarget.remote));
        // Ensure userId is in the payload
        data['user_id'] = entity.userId;
        final response = await _client
            .from(tableName)
            .upsert(data, onConflict: 'id')
            .select()
            .maybeSingle();
        if (response == null) {
          throw Exception(
            'Failed to push item: upsert did not return the expected record. Check RLS policies.',
          );
        }
      });

  /// Why a guarded write touched no row: it is gone, or another device
  /// moved it past [baseVersion].
  Future<Never> _refused(String id, int baseVersion) async {
    final row = await _client
        .from(tableName)
        .select('version')
        .eq('id', id)
        .maybeSingle();
    if (row == null) {
      throw EntityNotFoundException(
          message: 'Entity with id $id not found in table $tableName');
    }
    throw ConflictException(
        message:
            'Row $id in $tableName is at version ${row['version']}, past $baseVersion');
  }

  // One statement each: Postgres checks and writes, or does neither.
  @override
  Future<Set<String>> createAllIfAbsent(List<T> entities) => _guarded(() async {
        if (entities.isEmpty) return const {};
        final rows = [
          for (final e in entities)
            _toSnakeCase(e.toDatumMap(target: MapTarget.remote))
              ..['user_id'] = e.userId
        ];
        final created = await _client
            .from(tableName)
            .upsert(rows, onConflict: 'id', ignoreDuplicates: true)
            .select('id');
        final taken = {for (final e in entities) e.id}
          ..removeAll(created.map((row) => row['id']));
        if (taken.isEmpty) return taken;
        // A taken id this session cannot read is someone else's row.
        final readable = await _client
            .from(tableName)
            .select('id')
            .inFilter('id', taken.toList());
        if (readable.length < taken.length) {
          throw AuthorizationException(
              message: 'An id is already used by a row of another account '
                  'in $tableName');
        }
        return taken;
      });

  @override
  Future<void> patchIfUnchanged({
    required String id,
    required Map<String, dynamic> delta,
    required int baseVersion,
    String? userId,
  }) =>
      _guarded(() async {
        final written = await _client
            .from(tableName)
            .update(_toSnakeCase(delta))
            .eq('id', id)
            .lte('version', baseVersion)
            .select('id');
        if (written.isEmpty) await _refused(id, baseVersion);
      });

  /// One call for a batch of edits: `datum_patch_if_unchanged` (see
  /// supabase/migrations) checks and writes each row in one statement.
  @override
  Future<({Set<String> refused, Set<String> missing})> patchAllIfUnchanged(
          List<GuardedPatch> patches) =>
      _guarded(() async {
        final result = await _client.rpc<Map<String, dynamic>>(
          'datum_patch_if_unchanged',
          params: {
            'target': 'public.$tableName',
            'patches': [
              for (final p in patches)
                {'id': p.id, 'base': p.baseVersion, 'delta': _toSnakeCase(p.delta)}
            ],
          },
        );
        Set<String> ids(String key) => {...(result[key] as List).cast<String>()};
        return (refused: ids('refused'), missing: ids('missing'));
      });

  @override
  Future<void> deleteIfUnchanged(
    String id, {
    required int baseVersion,
    String? userId,
  }) =>
      _guarded(() async {
        final deleted = await _client
            .from(tableName)
            .delete()
            .eq('id', id)
            .lte('version', baseVersion)
            .select('id');
        if (deleted.isEmpty) await _refused(id, baseVersion);
      });

  @override
  Future<T> patch({
    required String id,
    required Map<String, dynamic> delta,
    String? userId,
  }) =>
      _guarded(() async {
        try {
          final snakeCaseDelta = _toSnakeCase(delta);
          final response = await _client
              .from(tableName)
              .update(snakeCaseDelta)
              .eq('id', id)
              .select()
              .maybeSingle();
          if (response == null) {
            throw EntityNotFoundException(
              message:
                  'Failed to patch item: record not found or RLS policy prevented selection.',
            );
          }
          return _entity(response);
        } on PostgrestException catch (e) {
          // PGRST116: "Cannot coerce the result to a single JSON object" - means no rows were affected
          if (e.code == 'PGRST116') {
            throw EntityNotFoundException(
              message:
                  'Entity with id $id not found in table $tableName during patch operation',
            );
          }
          rethrow;
        }
      });

  @override
  Stream<List<T>>? watchAll({String? userId, DatumSyncScope? scope}) {
    talker.info(
        "👀 [Adapter] watchAll called for table: $tableName, userId: $userId");

    if (!_isAuthenticated) {
      talker.warning("Cannot watch table '$tableName': user not authenticated");
      return null;
    }

    late StreamController<List<T>> controller;
    RealtimeChannel? channel;

    Future<void> fetchAndEmit() async {
      try {
        talker.debug(
            "🔄 [Adapter] Fetching current data for watchAll on table: $tableName");
        final items = await readAll(userId: userId, scope: scope);
        if (!controller.isClosed) {
          controller.add(items);
          talker.debug(
              "✅ [Adapter] Emitted ${items.length} items for watchAll on table: $tableName");
        }
      } catch (e, stackTrace) {
        talker.error(
            "❌ [Adapter] Failed to fetch data for watchAll on table '$tableName': $e",
            stackTrace);
        if (!controller.isClosed) {
          controller.addError(e);
        }
      }
    }

    void setupRealtimeSubscription() {
      final channelName = 'watchAll:$tableName:${userId ?? 'all'}';

      talker.debug(
          "📡 [Adapter] Setting up realtime subscription for watchAll on table: $tableName");

      channel = _client.channel(channelName).onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: tableName,
            callback: (payload) {
              talker.info(
                  '📡 [Adapter] Change detected for watchAll on table: $tableName - ${payload.eventType}');

              // For watchAll, we need to re-fetch all data when any change occurs
              // In a production app, you might want to be more selective about when to re-fetch
              fetchAndEmit();
            },
          );

      channel?.subscribe(
        (status, error) {
          talker.debug(
              "📡 [Adapter] watchAll subscription status for table '$tableName': $status");
          if (error != null) {
            talker.error(
                "❌ [Adapter] watchAll subscription error for table '$tableName': $error");
            if (!controller.isClosed) {
              controller.addError(error);
            }
          } else if (status == RealtimeSubscribeStatus.subscribed) {
            talker.info(
                "✅ [Adapter] Successfully subscribed to watchAll for table: $tableName");
          }
        },
      );

      if (channel != null) {
        _relatedChannels[channelName] = channel!;
      }
    }

    controller = StreamController<List<T>>.broadcast(
      onListen: () {
        talker.debug(
            "👂 [Adapter] watchAll stream listened for table: $tableName");
        // Fetch initial data
        fetchAndEmit();
        // Setup realtime subscription
        setupRealtimeSubscription();
      },
      onCancel: () async {
        talker.debug(
            "🚫 [Adapter] watchAll stream cancelled for table: $tableName");
        if (channel != null) {
          await _client.removeChannel(channel!);
          _relatedChannels.remove('watchAll:$tableName:${userId ?? 'all'}');
        }
      },
    );

    return controller.stream;
  }

  @override
  Stream<T?>? watchById(String id, {String? userId}) {
    talker.info(
        "👀 [Adapter] watchById called for table: $tableName, id: $id, userId: $userId");

    if (!_isAuthenticated) {
      talker.warning("Cannot watch table '$tableName': user not authenticated");
      return null;
    }

    late StreamController<T?> controller;
    RealtimeChannel? channel;

    Future<void> fetchAndEmit() async {
      try {
        talker.debug(
            "🔄 [Adapter] Fetching current data for watchById on table: $tableName, id: $id");
        final item = await read(id, userId: userId);
        if (!controller.isClosed) {
          controller.add(item);
          talker.debug(
              "✅ [Adapter] Emitted item for watchById on table: $tableName, id: $id (found: ${item != null})");
        }
      } catch (e, stackTrace) {
        talker.error(
            "❌ [Adapter] Failed to fetch data for watchById on table '$tableName', id '$id': $e",
            stackTrace);
        if (!controller.isClosed) {
          controller.addError(e);
        }
      }
    }

    void setupRealtimeSubscription() {
      final channelName = 'watchById:$tableName:$id';

      talker.debug(
          "📡 [Adapter] Setting up realtime subscription for watchById on table: $tableName, id: $id");

      channel = _client.channel(channelName).onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: tableName,
            filter: PostgresChangeFilter(
              type: PostgresChangeFilterType.eq,
              column: 'id',
              value: id,
            ),
            callback: (payload) {
              talker.info(
                  '📡 [Adapter] Change detected for watchById on table: $tableName, id: $id - ${payload.eventType}');

              // For watchById, we emit the updated item or null for deletes
              if (payload.eventType == PostgresChangeEvent.delete) {
                if (!controller.isClosed) {
                  controller.add(null);
                  talker.debug(
                      "✅ [Adapter] Emitted null for deleted item in watchById on table: $tableName, id: $id");
                }
              } else {
                // For insert/update, fetch and emit the current item
                fetchAndEmit();
              }
            },
          );

      channel?.subscribe(
        (status, error) {
          talker.debug(
              "📡 [Adapter] watchById subscription status for table '$tableName', id '$id': $status");
          if (error != null) {
            talker.error(
                "❌ [Adapter] watchById subscription error for table '$tableName', id '$id': $error");
            if (!controller.isClosed) {
              controller.addError(error);
            }
          } else if (status == RealtimeSubscribeStatus.subscribed) {
            talker.info(
                "✅ [Adapter] Successfully subscribed to watchById for table: $tableName, id: $id");
          }
        },
      );

      if (channel != null) {
        _relatedChannels[channelName] = channel!;
      }
    }

    controller = StreamController<T?>.broadcast(
      onListen: () {
        talker.debug(
            "👂 [Adapter] watchById stream listened for table: $tableName, id: $id");
        // Fetch initial data
        fetchAndEmit();
        // Setup realtime subscription
        setupRealtimeSubscription();
      },
      onCancel: () async {
        talker.debug(
            "🚫 [Adapter] watchById stream cancelled for table: $tableName, id: $id");
        if (channel != null) {
          await _client.removeChannel(channel!);
          _relatedChannels.remove('watchById:$tableName:$id');
        }
      },
    );

    return controller.stream;
  }

  @override
  Stream<List<T>>? watchQuery(DatumQuery query, {String? userId}) {
    talker.info(
        "👀 [Adapter] watchQuery called for table: $tableName, userId: $userId");

    if (!_isAuthenticated) {
      talker.warning("Cannot watch table '$tableName': user not authenticated");
      return null;
    }

    late StreamController<List<T>> controller;
    RealtimeChannel? channel;

    Future<void> fetchAndEmit() async {
      try {
        talker.debug(
            "🔄 [Adapter] Fetching current data for watchQuery on table: $tableName");
        final items = await this.query(query, userId: userId);
        if (!controller.isClosed) {
          controller.add(items);
          talker.debug(
              "✅ [Adapter] Emitted ${items.length} items for watchQuery on table: $tableName");
        }
      } catch (e, stackTrace) {
        talker.error(
            "❌ [Adapter] Failed to fetch data for watchQuery on table '$tableName': $e",
            stackTrace);
        if (!controller.isClosed) {
          controller.addError(e);
        }
      }
    }

    void setupRealtimeSubscription() {
      final channelName = 'watchQuery:$tableName:${userId ?? 'all'}';

      talker.debug(
          "📡 [Adapter] Setting up realtime subscription for watchQuery on table: $tableName");

      channel = _client.channel(channelName).onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: tableName,
            callback: (payload) {
              talker.info(
                  '📡 [Adapter] Change detected for watchQuery on table: $tableName - ${payload.eventType}');

              // For watchQuery, we need to re-evaluate the query when any change occurs
              // In a production app, you might want to be more selective about when to re-fetch
              // based on whether the changed record matches the query filters
              fetchAndEmit();
            },
          );

      channel?.subscribe(
        (status, error) {
          talker.debug(
              "📡 [Adapter] watchQuery subscription status for table '$tableName': $status");
          if (error != null) {
            talker.error(
                "❌ [Adapter] watchQuery subscription error for table '$tableName': $error");
            if (!controller.isClosed) {
              controller.addError(error);
            }
          } else if (status == RealtimeSubscribeStatus.subscribed) {
            talker.info(
                "✅ [Adapter] Successfully subscribed to watchQuery for table: $tableName");
          }
        },
      );

      if (channel != null) {
        _relatedChannels[channelName] = channel!;
      }
    }

    controller = StreamController<List<T>>.broadcast(
      onListen: () {
        talker.debug(
            "👂 [Adapter] watchQuery stream listened for table: $tableName");
        // Fetch initial data
        fetchAndEmit();
        // Setup realtime subscription
        setupRealtimeSubscription();
      },
      onCancel: () async {
        talker.debug(
            "🚫 [Adapter] watchQuery stream cancelled for table: $tableName");
        if (channel != null) {
          await _client.removeChannel(channel!);
          _relatedChannels.remove('watchQuery:$tableName:${userId ?? 'all'}');
        }
      },
    );

    return controller.stream;
  }

  @override
  Future<void> updateSyncMetadata(
      DatumSyncMetadata metadata, String userId) async {
    // Check if user is authenticated before attempting to update sync metadata
    if (!_isAuthenticated) {
      talker.warning(
          "Skipping sync metadata update for user $userId: User is not authenticated");
      return;
    }

    talker
        .debug("Updating sync metadata for user: $userId with data: $metadata");
    final data = _toSnakeCase(metadata.toMap());
    data['user_id'] = userId;
    data['entity_table'] = tableName;

    try {
      await _client
          .from(_metadataTableName)
          .upsert(data, onConflict: 'user_id,entity_table');
    } catch (e) {
      // Handle RLS policy violations gracefully
      if (e is PostgrestException && e.code == '42501') {
        talker.warning(
            "Failed to update sync metadata due to RLS policy violation. User may have logged out.");
        // Mark as unauthenticated to prevent further attempts
        _updateAuthenticationState(false);
      } else {
        // Re-throw other exceptions
        rethrow;
      }
    }
  }

  @override
  Stream<DatumChangeDetail<T>>? get changeStream {
    _streamController ??= StreamController<DatumChangeDetail<T>>.broadcast(
      onListen: _subscribeToChanges,
      onCancel: unsubscribeFromChanges,
    );
    return _streamController?.stream;
  }

  void _subscribeToChanges() {
    talker.info("Subscribing to Supabase changes for table: $tableName");

    // Check authentication state before subscribing
    final currentUser = _client.auth.currentUser;
    final hasSession = _client.auth.currentSession != null;
    talker.debug(
        "Subscription attempt - Authenticated: $_isAuthenticated, Current user: ${currentUser?.id}, Has session: $hasSession");

    if (!_isAuthenticated) {
      talker.warning(
          "Attempting to subscribe to table '$tableName' while not authenticated. Delaying subscription until authenticated.");
      // Don't attempt subscription if not authenticated - let auth monitoring handle it
      return;
    }
    // Called from several places; a second channel on the same topic would
    // close the first one.
    if (_channel != null) return;

    try {
      talker.debug("Creating realtime channel for table: $tableName");
      _channel = _client
          .channel(
            'public:$tableName',
          )
          .onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: tableName,
            callback: (payload) {
              talker.info(
                  'Received Supabase change: ${payload.eventType} for table: $tableName');
              talker.debug('Payload: $payload');

              DatumOperationType? type;
              Map<String, dynamic>? record;

              switch (payload.eventType) {
                case PostgresChangeEvent.insert:
                  type = DatumOperationType.create;
                  record = payload.newRecord;
                  talker.debug('Insert event detected for table: $tableName');
                  break;
                case PostgresChangeEvent.update:
                  type = DatumOperationType.update;
                  record = payload.newRecord;
                  talker.debug('Update event detected for table: $tableName');
                  break;
                case PostgresChangeEvent.delete:
                  type = DatumOperationType.delete;
                  record = payload.oldRecord;
                  talker.debug('Delete event detected for table: $tableName');
                  break;
                case PostgresChangeEvent.all:
                  talker.debug(
                      'Received "all" event type for table: $tableName, ignoring.');
                  break;
              }

              if (type != null && record != null) {
                talker.debug(
                    'Processing change of type $type for record: $record in table: $tableName');
                final T item;
                try {
                  item = _entity(record);
                } on DatumException catch (e) {
                  // The next pull reports it; a live event has no caller to tell.
                  talker.error('Live change dropped: ${e.message}');
                  return;
                }
                // When a delete event comes from Supabase, the oldRecord might only
                // contain the ID. If the userId is missing, we assume the change
                // belongs to the currently authenticated user.
                final userId = item.userId.isNotEmpty
                    ? item.userId
                    : _client.auth.currentUser?.id;
                if (userId == null) {
                  talker.warning(
                      'Could not determine userId for change in table: $tableName, dropping event.');
                  return;
                }
                _streamController?.add(
                  DatumChangeDetail<T>(
                    type: type,
                    entityId: item.id,
                    userId: userId,
                    timestamp: item.modifiedAt,
                    data: item,
                  ),
                );
                talker.info(
                    'Successfully processed and streamed change for ${item.id} in table: $tableName');
              } else {
                talker.warning(
                    'Change event received for table: $tableName but not processed (type or record was null).');
              }
            },
          );

      talker.debug("Subscribing to channel for table: $tableName");
      final channel = _channel;
      channel?.subscribe(
        (status, error) {
          // Ignore late events from a channel that was replaced or removed.
          if (!identical(channel, _channel)) return;
          talker.info(
              "Channel subscription status for table '$tableName': $status");
          if (error != null) {
            talker.error(
                "Channel subscription error for table '$tableName': $error");
            _handleSubscriptionError();
          } else if (status == RealtimeSubscribeStatus.subscribed) {
            talker.info(
                "Successfully subscribed to changes for table: $tableName");
            _onSubscriptionRestored();
          } else if (status == RealtimeSubscribeStatus.closed) {
            talker.warning("Channel closed for table: $tableName");
            _handleSubscriptionError();
          } else if (status == RealtimeSubscribeStatus.timedOut) {
            talker
                .error("Channel subscription timed out for table: $tableName");
            _handleSubscriptionError();
          } else if (status == RealtimeSubscribeStatus.channelError) {
            talker.error("Channel error occurred for table: $tableName");
            _handleSubscriptionError();
          }
        },
      );

      talker.debug("Channel subscription initiated for table: $tableName");
    } catch (e, stackTrace) {
      talker.error("Failed to subscribe to changes for table '$tableName': $e",
          stackTrace);
      _channel = null;
    }
  }

  @override
  Future<void> unsubscribeFromChanges() async {
    talker.debug("Unsubscribing from changes for table: $tableName");

    if (_channel != null) {
      talker.debug("Removing main channel for table: $tableName");
      await _client.removeChannel(_channel!);
      _channel = null;
      talker
          .info("Successfully unsubscribed from changes for table: $tableName");
    } else {
      talker.debug("No active channel to unsubscribe for table: $tableName");
    }

    // Unsubscribe from all related entity channels
    if (_relatedChannels.isNotEmpty) {
      talker.debug(
          "Cleaning up ${_relatedChannels.length} related channels for table: $tableName");
      for (final entry in _relatedChannels.entries) {
        await _client.removeChannel(entry.value);
        talker.debug("Removed related channel: ${entry.key}");
      }
      _relatedChannels.clear();
    }
  }

  @override
  Future<void> resubscribeToChanges() async {
    talker.info("Resubscribing to changes for table: $tableName");
    talker.debug(
        "Current channel state: ${_channel != null ? 'active' : 'null'}");

    try {
      await unsubscribeFromChanges();
      talker.debug(
          "Successfully unsubscribed, now subscribing again for table: $tableName");
      _subscribeToChanges();
      talker.info("Resubscription process completed for table: $tableName");
    } catch (e, stackTrace) {
      talker.error(
          "Failed to resubscribe to changes for table '$tableName': $e",
          stackTrace);
    }
  }

  Future<void> clearSyncMetadata(String userId) async {
    await _client
        .from(_metadataTableName)
        .delete()
        .eq('user_id', userId)
        .eq('entity_table', tableName);
  }

  // Authentication monitoring methods
  void startAuthMonitoring() {
    if (_authSubscription != null) return; // Already monitoring

    talker.info(
        "Starting authentication state monitoring for $tableName adapter");
    _authSubscription = _client.auth.onAuthStateChange.listen(
      (AuthState authState) {
        final isAuthenticated = authState.session != null;
        _updateAuthenticationState(isAuthenticated);

        if (!isAuthenticated) {
          talker.info("User logged out, stopping sync for $tableName adapter");
          // Stop syncing when user logs out
          _retryManager.reset();
          unsubscribeFromChanges();
        } else {
          talker.info("User logged in, resuming sync for $tableName adapter");
          // Resume syncing when user logs in
          if (_channel == null) {
            _subscribeToChanges();
          }
        }
      },
      onError: (error) {
        talker.error("Auth state monitoring error: $error");
      },
    );

    // Set initial state
    final currentSession = _client.auth.currentSession;
    _updateAuthenticationState(currentSession != null);
  }

  Future<void> _stopAuthMonitoring() async {
    if (_authSubscription != null) {
      await _authSubscription!.cancel();
      _authSubscription = null;
      talker.info(
          "Stopped authentication state monitoring for $tableName adapter");
    }
  }

  void _updateAuthenticationState(bool isAuthenticated) {
    if (_isAuthenticated != isAuthenticated) {
      _isAuthenticated = isAuthenticated;
      _authStateController.add(isAuthenticated);
      talker.debug(
          "Authentication state changed: $isAuthenticated for $tableName adapter");
    }
  }

  // Subscription management
  void _handleSubscriptionError() {
    // Drop the dead channel so the retry builds a fresh one.
    final dead = _channel;
    _channel = null;
    if (dead != null) unawaited(_client.removeChannel(dead));
    _retryManager.scheduleRetry(
        tableName, _isAuthenticated, _subscribeToChanges);
  }

  void _onSubscriptionRestored() {
    final hadFailures = _retryManager.hasFailures;
    _retryManager.subscribed();

    if (hadFailures) {
      talker.info(
          "Subscription restored for table: $tableName after failures. Pulling what was missed.");
      unawaited(_catchUpAfterRestoration());
    } else {
      talker.debug(
          "Subscription restored for table: $tableName (no failures detected)");
    }
  }

  /// Changes made while the feed was down were never delivered: pull them.
  Future<void> _catchUpAfterRestoration() async {
    final userId = _client.auth.currentUser?.id;
    if (userId == null || !Datum.isInitialized) return;
    try {
      await Datum.manager<T>().synchronize(
        userId,
        options: DatumSyncOptions<T>(
          direction: SyncDirection.pullOnly,
          reason: 'realtime-restored',
        ),
      );
    } catch (e, stackTrace) {
      talker.error(
          'Catch-up after realtime restoration failed for $tableName: $e',
          stackTrace);
    }
  }

  @override
  Future<void> dispose() async {
    _retryManager.dispose();
    await unsubscribeFromChanges();
    await _streamController?.close();
    await _stopAuthMonitoring();
    await _authStateController.close();
    // Closed controllers must not be handed to the next adapter for this key.
    _states.remove(_stateKey);
    return super.dispose();
  }

  @override
  Future<void> initialize() async {
    talker.info("Initializing SupabaseRemoteAdapter for table: $tableName");
    talker.debug(
        "Current channel state: ${_channel != null ? 'exists' : 'null'}");

    try {
      // Start monitoring authentication state FIRST
      talker.debug("Starting authentication monitoring for table: $tableName");
      startAuthMonitoring();

      // Wait a brief moment for auth state to stabilize
      await Future.delayed(const Duration(milliseconds: 100));

      // Only attempt subscription if authenticated
      if (_isAuthenticated && _channel == null) {
        talker.debug(
            "User is authenticated, ensuring clean state and subscribing for table: $tableName");
        await unsubscribeFromChanges();
        _subscribeToChanges();
      } else if (!_isAuthenticated) {
        talker.debug(
            "User not authenticated during initialization, subscription will be handled by auth monitoring for table: $tableName");
      } else {
        talker.debug(
            "Channel already exists for table: $tableName, skipping subscription during initialization");
      }

      talker.info(
          "Successfully initialized SupabaseRemoteAdapter for table: $tableName");
    } catch (e, stackTrace) {
      talker.error(
          "Failed to initialize SupabaseRemoteAdapter for table '$tableName': $e",
          stackTrace);
      rethrow;
    }

    // The Supabase client is initialized globally, so no specific
    // initialization is needed for this adapter instance.
    return Future.value();
  }

  @override
  Future<List<T>> query(DatumQuery query, {String? userId}) async {
    PostgrestFilterBuilder queryBuilder = _client.from(tableName).select();

    for (final condition in query.filters) {
      queryBuilder = _applyFilter(queryBuilder, condition);
    }

    final response = await queryBuilder;

    return response.map<T>(_entity).toList();
  }

  @override
  Future<void> update(T entity) => _guarded(() async {
        // `upsert` both creates and replaces the entity.
        final data = _toSnakeCase(entity.toDatumMap(target: MapTarget.remote));
        data['user_id'] = entity.userId;
        try {
          await _client.from(tableName).upsert(data, onConflict: 'id');
        } catch (e, stack) {
          talker.error(
              '❌ [Adapter] update failed for table: $tableName', e, stack);
          rethrow;
        }
      });

  @override
  Future<void> createAll(List<T> entities) => _guarded(() async {
        if (entities.isEmpty) return;
        talker.info("Batch creating ${entities.length} items in $tableName");

        final data = entities.map((e) {
          final map = _toSnakeCase(e.toDatumMap(target: MapTarget.remote));
          map['user_id'] = e.userId;
          return map;
        }).toList();

        try {
          // Use efficient batch upsert
          await _client.from(tableName).upsert(data, onConflict: 'id');
          talker.info(
              "✅ [Adapter] Batch create successful for table: $tableName");
        } catch (e, stack) {
          talker.error(
              "❌ [Adapter] createAll failed for table: $tableName", e, stack);
          rethrow;
        }
      });

  @override
  Future<void> updateAll(List<T> entities) async {
    // Upsert handles both create and update efficiently
    return createAll(entities);
  }

  @override
  Future<void> deleteAll(List<String> ids, {String? userId}) =>
      _guarded(() async {
        if (ids.isEmpty) return;
        talker.info("Batch deleting ${ids.length} items from $tableName");

        try {
          await _client.from(tableName).delete().inFilter('id', ids);
          talker.info(
              "✅ [Adapter] Batch delete successful for table: $tableName");
        } catch (e, stack) {
          talker.error(
              "❌ [Adapter] deleteAll failed for table: $tableName", e, stack);
          rethrow;
        }
      });

  PostgrestFilterBuilder _applyFilter(
    PostgrestFilterBuilder builder,
    FilterCondition condition,
  ) {
    if (condition is Filter) {
      final field = condition.field.snakeCase;
      final value = condition.value;

      switch (condition.operator) {
        case FilterOperator.equals:
          return builder.eq(field, value);
        case FilterOperator.notEquals:
          return builder.neq(field, value);
        case FilterOperator.lessThan:
          return builder.lt(field, value);
        case FilterOperator.lessThanOrEqual:
          return builder.lte(field, value);
        case FilterOperator.greaterThan:
          return builder.gt(field, value);
        case FilterOperator.greaterThanOrEqual:
          return builder.gte(field, value);
        case FilterOperator.arrayContains:
          return builder.contains(field, value);
        case FilterOperator.isIn:
          return builder.inFilter(field, value as List);
        default:
          talker.warning('Unsupported query operator: ${condition.operator}');
      }
    } else if (condition is CompositeFilter) {
      // Note: Supabase PostgREST builder doesn't directly support nested OR/AND
      // in this fluent way. This is a simplified implementation. For complex
      // nested logic, you might need to use `rpc` calls to database functions.
      final filters = condition.conditions.map((c) {
        // This is a simplified conversion and might not work for all cases.
        return '${(c as Filter).field.snakeCase}.${(c).operator.name}.${c.value}';
      }).join(',');
      return builder.filter(condition.operator.name, 'any', filters);
    }
    return builder;
  }

  @override
  Future<List<R>> fetchRelated<R extends DatumEntityInterface>(
    RelationalDatumEntity parent,
    String relationName,
    RemoteAdapter<R> relatedAdapter,
  ) async {
    final relatedSupabaseAdapter = relatedAdapter as SupabaseRemoteAdapter<R>;
    final relatedTableName = relatedSupabaseAdapter.tableName;

    PostgrestFilterBuilder queryBuilder =
        _client.from(relatedTableName).select();

    final relation = parent.relations[relationName];

    switch (relation) {
      case BelongsTo(:var foreignKey, :var localKey):
        final relatedKeyValue = parent.toDatumMap()[localKey];
        if (relatedKeyValue == null) {
          return [];
        }
        queryBuilder = queryBuilder.eq(foreignKey.snakeCase, relatedKeyValue);
        break;
      case HasMany(:final foreignKey, :final localKey):
      case HasOne(:final foreignKey, :final localKey):
        // The foreign key is in the related table, pointing to the parent.
        final foreignKeyColumn = foreignKey.snakeCase;
        final localKeyValue = parent.toDatumMap()[localKey];
        if (localKeyValue == null) {
          return [];
        }
        queryBuilder = queryBuilder.eq(foreignKeyColumn, localKeyValue);
        break;
      case ManyToMany(
          :final otherForeignKey,
          :final otherLocalKey,
          :final thisForeignKey,
          :final thisLocalKey,
        ):
        // Get the pivot table name from the pivot entity
        // Note: usage of Datum.manager() without type arguments assumes a default manager or specific config
        // Safeguard against missing adapter or wrong type
        RemoteAdapter? pivotAdapter;
        try {
          pivotAdapter = Datum.managerByType(relation.pivotType).remoteAdapter;
        } catch (e) {
          talker.warning(
              "Could not resolve pivot adapter via Datum.managerByType(${relation.pivotType}): $e");
        }

        if (pivotAdapter is! SupabaseRemoteAdapter) {
          talker.error(
              'Pivot adapter must be a SupabaseRemoteAdapter to fetch ManyToMany relations.');
          return [];
        }
        final pivotTableName = pivotAdapter.tableName;

        // Get parent ID
        final parentIdValue = parent.toDatumMap()[thisLocalKey];
        if (parentIdValue == null) {
          return [];
        }

        // Query the junction table to find the IDs of related entities
        final junctionRecords = await _client
            .from(pivotTableName)
            .select(otherForeignKey.snakeCase)
            .eq(thisForeignKey.snakeCase, parentIdValue);

        if (junctionRecords.isEmpty) {
          return [];
        }

        // Extract the IDs of the related entities
        final relatedIds = junctionRecords
            .map((record) => record[otherForeignKey.snakeCase])
            .whereType<String>()
            .toList();

        if (relatedIds.isEmpty) {
          return [];
        }

        // Query the related table using the extracted IDs
        queryBuilder =
            queryBuilder.inFilter(otherLocalKey.snakeCase, relatedIds);
        break;
      case null:
        throw ArgumentError(
            'Relation "$relationName" not found for parent entity.');
    }

    final response = await queryBuilder;

    return response
        .map<R>((json) => relatedSupabaseAdapter.fromMap(_toCamelCase(json)))
        .toList();
  }

  Stream<List<R>> watchRelated<R extends DatumEntityInterface>(
    RelationalDatumEntity parent,
    String relationName,
    RemoteAdapter<R> relatedAdapter,
  ) {
    final relatedSupabaseAdapter = relatedAdapter as SupabaseRemoteAdapter<R>;
    final relatedTableName = relatedSupabaseAdapter.tableName;
    final relation = parent.relations[relationName];

    if (relation == null) {
      throw ArgumentError(
          'Relation "$relationName" not found for parent entity.');
    }

    // Create a stream controller for this relationship
    late StreamController<List<R>> controller;
    RealtimeChannel? channel;

    Future<void> fetchAndEmit() async {
      try {
        final items =
            await fetchRelated<R>(parent, relationName, relatedAdapter);
        if (!controller.isClosed) {
          controller.add(items);
        }
      } catch (e) {
        if (!controller.isClosed) {
          controller.addError(e);
        }
      }
    }

    void setupRealtimeSubscription() {
      final channelName =
          'related:$relatedTableName:${parent.id}:$relationName';

      channel = _client.channel(channelName).onPostgresChanges(
            event: PostgresChangeEvent.all,
            schema: 'public',
            table: relatedTableName,
            callback: (payload) {
              talker
                  .info('Related entity change detected in $relatedTableName');

              // Re-fetch and emit updated data when changes occur
              fetchAndEmit();
            },
          );

      // For ManyToMany relationships, also watch the pivot table
      if (relation is ManyToMany) {
        final pivotAdapter =
            Datum.managerByType(relation.pivotType).remoteAdapter;
        if (pivotAdapter is SupabaseRemoteAdapter) {
          final pivotTableName = pivotAdapter.tableName;
          final pivotChannelName =
              'pivot:$pivotTableName:${parent.id}:$relationName';

          final pivotChannel = _client
              .channel(pivotChannelName)
              .onPostgresChanges(
                event: PostgresChangeEvent.all,
                schema: 'public',
                table: pivotTableName,
                callback: (payload) {
                  talker.info('Pivot table change detected in $pivotTableName');
                  fetchAndEmit();
                },
              );

          pivotChannel.subscribe();
          _relatedChannels[pivotChannelName] = pivotChannel;
        }
      }

      channel?.subscribe();
      if (channel != null) {
        _relatedChannels[channelName] = channel!;
      }
    }

    controller = StreamController<List<R>>.broadcast(
      onListen: () {
        // Fetch initial data
        fetchAndEmit();

        // Setup realtime subscription
        setupRealtimeSubscription();
      },
      onCancel: () async {
        if (channel != null) {
          await _client.removeChannel(channel!);
          _relatedChannels
              .remove('related:$relatedTableName:${parent.id}:$relationName');
        }

        // Clean up pivot channel if it exists
        if (relation is ManyToMany) {
          final pivotAdapter =
              Datum.managerByType(relation.pivotType).remoteAdapter;
          if (pivotAdapter is SupabaseRemoteAdapter) {
            final pivotTableName = pivotAdapter.tableName;
            final pivotChannelName =
                'pivot:$pivotTableName:${parent.id}:$relationName';
            final pivotChannel = _relatedChannels[pivotChannelName];
            if (pivotChannel != null) {
              await _client.removeChannel(pivotChannel);
              _relatedChannels.remove(pivotChannelName);
            }
          }
        }
      },
    );

    return controller.stream;
  }
}

Map<String, dynamic> _toSnakeCase(Map<String, dynamic> map) {
  final newMap = <String, dynamic>{};
  map.forEach((key, value) {
    newMap[key.snakeCase] = value;
  });
  return newMap;
}

Map<String, dynamic> _toCamelCase(Map<String, dynamic> map) {
  final newMap = <String, dynamic>{};
  map.forEach((key, value) {
    newMap[key.camelCase] = value;
  });
  return newMap;
}

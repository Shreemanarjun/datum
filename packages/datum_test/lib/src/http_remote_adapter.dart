import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:datum/datum.dart';

/// A real HTTP-backed [RemoteAdapter] used with [LocalSyncServer] to exercise
/// the engine over actual sockets. Maps transport/HTTP failures onto Datum's
/// exception taxonomy exactly the way a production REST adapter should:
///
/// - connection errors (socket/HTTP-parse)     → [NetworkException] (retryable)
/// - HTTP 5xx                                  → [NetworkException] (retryable)
/// - HTTP 404                                  → [EntityNotFoundException]
/// - HTTP 409                                  → [ConflictException]
/// - other non-2xx                             → [NetworkException] (not retryable)
///
/// With [liveChanges], [changeStream] is the server's live feed
/// (`GET /changes`, Server-Sent Events). It reopens by itself after a drop
/// and replays nothing.
class HttpRemoteAdapter<T extends DatumEntityInterface> extends RemoteAdapter<T>
    with DeltaSyncCapable<T> {
  HttpRemoteAdapter({required this.baseUri, required this.fromMap, this.liveChanges = false, this.liveChangesUserId});

  final Uri baseUri;
  final T Function(Map<String, dynamic> map) fromMap;

  /// Whether [changeStream] delivers the server's live feed (null otherwise).
  final bool liveChanges;

  /// The user whose changes the live feed carries (every user's when null).
  final String? liveChangesUserId;

  final HttpClient _client = HttpClient()
    ..connectionTimeout = const Duration(seconds: 5);

  @override
  String get name => 'HttpRemoteAdapter';

  @override
  Future<void> initialize() async {}

  @override
  Stream<DatumChangeDetail<T>>? get changeStream => _changes?.stream;

  @override
  Future<void> dispose() async {
    _feedRetry?.cancel();
    unawaited(_changes?.close());
    _client.close(force: true);
  }

  // --- Live feed (Server-Sent Events) --------------------------------------

  static const _feedMinBackoff = Duration(milliseconds: 50);
  static const _feedMaxBackoff = Duration(seconds: 1);

  late final StreamController<DatumChangeDetail<T>>? _changes = liveChanges ? StreamController(onListen: _openFeed) : null;
  Duration _feedBackoff = _feedMinBackoff;
  Timer? _feedRetry;

  /// Reads the feed until it ends, then opens it again after a backoff: 50 ms
  /// doubling to 1 s, back to 50 ms once the server accepts a connection.
  Future<void> _openFeed() async {
    final changes = _changes!;
    try {
      final userId = liveChangesUserId;
      final request = await _client.getUrl(baseUri.replace(path: '/changes', queryParameters: userId == null ? null : {'userId': userId}));
      request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
      final response = await request.close();
      if (response.statusCode == 200) _feedBackoff = _feedMinBackoff;
      // One event is one `data:` line; a refusal's body has none.
      await for (final line in response.transform(utf8.decoder).transform(const LineSplitter())) {
        if (line.startsWith('data:') && !changes.isClosed) _addChange(changes, line.substring(5));
      }
    } on Object {
      // Dropped, refused or unreachable: opened again below.
    }
    if (changes.isClosed) return;
    _feedRetry = Timer(_feedBackoff, _openFeed);
    _feedBackoff = _feedBackoff * 2 > _feedMaxBackoff ? _feedMaxBackoff : _feedBackoff * 2;
  }

  /// Decodes one feed event. A malformed one is reported on the stream and
  /// the feed goes on.
  void _addChange(StreamController<DatumChangeDetail<T>> changes, String json) {
    try {
      final event = Map<String, dynamic>.from(_decode(json) as Map);
      final type = DatumOperationType.values.byName(event['type'] as String);
      final row = fromMap(Map<String, dynamic>.from(event['data'] as Map));
      changes.add(DatumChangeDetail<T>(
        type: type,
        entityId: row.id,
        userId: event['userId'] as String,
        // When the change was made: a delete leaves the row's time as it was.
        timestamp: type == DatumOperationType.delete ? DateTime.parse(event['at'] as String) : row.modifiedAt,
        data: row,
      ));
    } on Object catch (e, stack) {
      changes.addError(e, stack);
    }
  }

  Future<(int, String)> _request(
    String method,
    String path, {
    String? userId,
    Object? body,
    Map<String, String>? query,
  }) async {
    try {
      final params = {'userId': ?userId, ...?query};
      final uri = baseUri.replace(
        path: path,
        queryParameters: params.isEmpty ? null : params,
      );
      final request = await _client.openUrl(method, uri);
      // A resent write carries the same key, so the server applies it once.
      // The row id tells apart the requests of one bulk engine call.
      final key = method == 'GET' ? null : DatumWriteContext.idempotencyKey;
      if (key != null) request.headers.set('Idempotency-Key', '$key:${body is Map && body['id'] != null ? body['id'] : path}');
      if (body != null) {
        request.headers.contentType = ContentType.json;
        request.write(jsonEncode(body));
      }
      final response = await request.close();
      final text = await utf8.decodeStream(response);
      final retryAfter = int.tryParse(response.headers.value(HttpHeaders.retryAfterHeader) ?? '');
      if (retryAfter != null && response.statusCode >= 400) {
        // The server named its own wait: surface it so the engine honors it.
        throw NetworkException(
          message: 'Server responded ${response.statusCode}: $text',
          retryAfter: Duration(seconds: retryAfter),
          statusCode: response.statusCode,
        );
      }
      return (response.statusCode, text);
    } on SocketException catch (e) {
      throw NetworkException(
        message: 'Connection failed: ${e.message}',
        isRetryable: true,
      );
    } on HttpException catch (e) {
      // Includes "connection closed before full header" (severed sockets).
      throw NetworkException(
        message: 'HTTP transport error: ${e.message}',
        isRetryable: true,
      );
    }
  }

  /// Decodes a JSON body, mapping malformed payloads (proxy mangling,
  /// truncation) onto Datum's [SerializationException].
  Object? _decode(String text) {
    try {
      return jsonDecode(text);
    } on FormatException catch (e) {
      throw SerializationException(
        message: 'Malformed response from remote: ${e.message}',
      );
    }
  }

  Never _fail(int status, String body, {String? id}) {
    if (status == 404) {
      throw EntityNotFoundException(
        message: 'Entity ${id ?? '?'} not found on remote',
      );
    }
    if (status == 409) {
      throw ConflictException(
        message: 'Remote rejected write (version conflict): $body',
      );
    }
    if (status == 401) {
      throw AuthenticationException(message: 'Server responded 401: $body');
    }
    if (status == 410) {
      throw ResyncRequiredException(message: 'Server responded 410: $body');
    }
    throw NetworkException(
      message: 'Server responded $status: $body',
      // 408 (timeout) and 429 (rate limit) are worth another try, like 5xx.
      isRetryable: status >= 500 || status == 408 || status == 429,
      statusCode: status,
    );
  }

  @override
  Future<List<T>> readAll({String? userId, DatumSyncScope? scope}) =>
      _readEntities(userId: userId, scope: scope);

  @override
  Future<List<T>> readSince(
    DateTime since, {
    String? userId,
    DatumSyncScope? scope,
  }) => _readEntities(
    userId: userId,
    scope: scope,
    query: {'modifiedSince': since.toIso8601String()},
  );

  @override
  Future<DateTime?> remoteNow() async {
    final (status, text) = await _request('GET', '/time');
    if (status != 200) _fail(status, text);
    return DateTime.parse((_decode(text) as Map)['now'] as String);
  }

  Future<List<T>> _readEntities({
    String? userId,
    DatumSyncScope? scope,
    Map<String, String>? query,
  }) async {
    final (status, text) = await _request(
      'GET',
      '/entities',
      userId: userId,
      query: query,
    );
    if (status != 200) _fail(status, text);
    final items = (_decode(text) as List)
        .map((raw) => fromMap(Map<String, dynamic>.from(raw as Map)))
        .toList();
    if (scope != null) {
      return DatumQueryMatcher.apply(items, scope.query);
    }
    return items;
  }

  @override
  Future<T?> read(String id, {String? userId}) async {
    final (status, text) = await _request(
      'GET',
      '/entities/$id',
      userId: userId,
    );
    if (status == 404) return null;
    if (status != 200) _fail(status, text, id: id);
    return fromMap(Map<String, dynamic>.from(_decode(text) as Map));
  }

  @override
  Future<List<T>> query(DatumQuery query, {String? userId}) async {
    return DatumQueryMatcher.apply(await readAll(userId: userId), query);
  }

  @override
  Future<void> create(T entity) async {
    final (status, text) = await _request(
      'POST',
      '/entities',
      body: entity.toDatumMap(target: MapTarget.remote),
    );
    if (status != 200 && status != 201) _fail(status, text, id: entity.id);
  }

  @override
  Future<void> update(T entity) async {
    final (status, text) = await _request(
      'PUT',
      '/entities/${entity.id}',
      body: entity.toDatumMap(target: MapTarget.remote),
    );
    if (status != 200) _fail(status, text, id: entity.id);
  }

  @override
  Future<T> patch({
    required String id,
    required Map<String, dynamic> delta,
    String? userId,
  }) async {
    final (status, text) = await _request(
      'PATCH',
      '/entities/$id',
      userId: userId,
      body: delta,
    );
    if (status != 200) _fail(status, text, id: id);
    return fromMap(Map<String, dynamic>.from(_decode(text) as Map));
  }

  @override
  Future<bool> delete(String id, {String? userId}) async {
    final (status, text) = await _request(
      'DELETE',
      '/entities/$id',
      userId: userId,
    );
    if (status != 200) _fail(status, text, id: id);
    return (_decode(text) as Map)['deleted'] as bool;
  }

  @override
  Future<DatumSyncMetadata?> getSyncMetadata(String userId) async {
    final (status, text) = await _request('GET', '/metadata/$userId');
    if (status == 404) return null;
    if (status != 200) _fail(status, text);
    return DatumSyncMetadata.fromMap(
      Map<String, dynamic>.from(_decode(text) as Map),
    );
  }

  @override
  Future<void> updateSyncMetadata(
    DatumSyncMetadata metadata,
    String userId,
  ) async {
    final (status, text) = await _request(
      'PUT',
      '/metadata/$userId',
      body: metadata.toMap(),
    );
    if (status != 200) _fail(status, text);
  }

  @override
  Future<bool> isConnected() async {
    try {
      final (status, _) = await _request('GET', '/health');
      return status == 200;
    } on Object {
      return false;
    }
  }
}

/// [HttpRemoteAdapter] variant that pulls incrementally from the server's
/// **change feed** (`GET /changes?cursor=`) via [CursorSyncCapable] — the
/// reference implementation of cursor-based delta sync. Kept as a separate
/// type so the base adapter continues to exercise the timestamp
/// ([DeltaSyncCapable]) path; the engine prefers the cursor path when an
/// adapter advertises both.
class CursorHttpRemoteAdapter<T extends DatumEntityInterface>
    extends HttpRemoteAdapter<T>
    with CursorSyncCapable<T> {
  CursorHttpRemoteAdapter({required super.baseUri, required super.fromMap, super.liveChanges, super.liveChangesUserId});

  // A cursor feed keeps no watermark, so nothing needs the server's clock.
  @override
  Future<DateTime?> remoteNow() async => null;

  @override
  Future<CursorPage<T>> readChanges(
    String? cursor, {
    String? userId,
    DatumSyncScope? scope,
  }) async {
    final (status, text) = await _request(
      'GET',
      '/changes',
      userId: userId,
      query: {'cursor': ?cursor},
    );
    if (status != 200) _fail(status, text);
    final body = Map<String, dynamic>.from(_decode(text) as Map);
    var items = (body['items'] as List)
        .map((raw) => fromMap(Map<String, dynamic>.from(raw as Map)))
        .toList();
    if (scope != null) {
      items = DatumQueryMatcher.apply(items, scope.query);
    }
    return (items: items, nextCursor: body['nextCursor'] as String);
  }
}

import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';

/// The queued operations a remote write is being made for.
///
/// A remote adapter may read it inside its write methods to send the backend
/// a key under which a resent write is applied once:
///
/// ```dart
/// final key = DatumWriteContext.idempotencyKey;
/// if (key != null) headers['Idempotency-Key'] = key;
/// ```
abstract final class DatumWriteContext {
  static const _zoneKey = #datumWriteOperationIds;

  /// The ids of the operations the current call uploads, in order: one for a
  /// single write, several for a bulk one. Empty outside an upload.
  static List<String> get operationIds => (Zone.current[_zoneKey] as List<String>?) ?? const [];

  /// One key for the whole call: the operation's id, or a digest of the ids
  /// of a bulk call. Null outside an upload.
  static String? get idempotencyKey => switch (operationIds) {
        [] => null,
        [final id] => id,
        final ids => sha256.convert(utf8.encode(ids.join(','))).toString(),
      };

  /// Runs [upload] as the upload of the operations [ids]. Called by the
  /// sync engine around every remote write.
  static Future<R> run<R>(List<String> ids, Future<R> Function() upload) => runZoned(upload, zoneValues: {_zoneKey: ids});
}

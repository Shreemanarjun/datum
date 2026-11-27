import 'package:datum/source/core/models/datum_entity.dart';
import 'package:datum/source/core/utils/hash_generator.dart';

/// Per-user cache of the order-independent content hash and entity count
/// that back sync-metadata stamping.
///
/// After every sync cycle the engine stamps metadata with a content hash of
/// the full local dataset. Recomputing that is O(n) (a `readAll` plus a
/// SHA-256 per entity), so the hash is computed once per user and then kept
/// up to date: a write chokepoint that knows the row before and after it
/// calls [apply], one that does not calls [invalidate].
///
/// Correctness note: writes that bypass both the manager and the adapter's
/// `changeStream` (out-of-band storage edits) are invisible to the cache —
/// the same writes are already invisible to queueing and reactivity. The
/// cache can be disabled wholesale with
/// `DatumConfig.enableMetadataHashCache: false`.
class MetadataHashCache {
  final Map<String, ({DatumRollingHash hash, int count})> _entries = {};

  /// Counts the writes reported: a hash computed while it moved may have
  /// missed a row and must not be stored.
  int get revision => _revision;
  int _revision = 0;

  /// The cached hash/count for [userId], or null when a recompute is needed.
  ({String hash, int count})? peek(String userId) {
    final entry = _entries[userId];
    return entry == null ? null : (hash: entry.hash.value, count: entry.count);
  }

  /// Whether [userId] has an entry for [apply] to update.
  bool tracks(String userId) => _entries.containsKey(userId);

  /// Stores a freshly computed [hash]/[count] for [userId].
  void store(String userId, {required String hash, required int count}) {
    _entries[userId] = (hash: DatumRollingHash(hash), count: count);
  }

  /// Applies one row change to [userId]'s entry: [before] is the stored row
  /// that was replaced or removed, [after] the row stored now. Without an
  /// entry nothing is kept: the next sync computes the full hash.
  void apply(String userId, {DatumEntityInterface? before, DatumEntityInterface? after}) {
    _revision++;
    final entry = _entries[userId];
    if (entry == null || identical(before, after)) return;
    if (before != null) entry.hash.remove(before);
    if (after != null) entry.hash.add(after);
    _entries[userId] = (hash: entry.hash, count: entry.count + (after == null ? 0 : 1) - (before == null ? 0 : 1));
  }

  /// Drops [userId]'s entry: for a write whose rows before and after are
  /// not both known.
  void invalidate(String userId) {
    _revision++;
    _entries.remove(userId);
  }

  /// Drops every entry (bulk operations: migrations, clear, user switches).
  void invalidateAll() {
    _revision++;
    _entries.clear();
  }
}

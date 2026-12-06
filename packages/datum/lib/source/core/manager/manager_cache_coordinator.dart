import 'package:datum/source/core/models/data_source.dart';
import 'package:datum/source/core/models/datum_entity.dart';
import 'package:datum/source/core/query/datum_query.dart';
import 'package:datum/source/utils/datum_logger.dart';

import '../engine/metadata_hash_cache.dart';
import '../utils/lru_cache.dart';

/// Internal collaborator of `DatumManager` that owns all manager-level cache
/// state: the query cache and the sync-metadata hash cache.
///
/// This class is an implementation detail of the manager and is NOT exported
/// from the package barrel.
class ManagerCacheCoordinator<T extends DatumEntityInterface> {
  ManagerCacheCoordinator({
    required int maxQueryCacheSize,
    required DatumLogger logger,
  })  : queryCache = LRUCache(maxQueryCacheSize),
        _logger = logger;

  final DatumLogger _logger;

  /// Cache for query results
  final LRUCache<String, List<T>> queryCache;

  /// Shared with the sync engine: manager CRUD invalidates entries so the
  /// engine can reuse the content hash on idle cycles.
  final MetadataHashCache metadataHashCache = MetadataHashCache();

  /// Creates a cache key for a query.
  ///
  /// Every part of the query that affects results must reach the key —
  /// two queries that differ only in logical operator, nested composite
  /// contents, or null sort order must never collide.
  String createQueryCacheKey(DatumQuery query, DataSource source, String? userId) {
    final buffer = StringBuffer();
    buffer.write('${T.toString()}:${source.name}');
    if (userId != null) buffer.write(':$userId');
    buffer.write(':op=${query.logicalOperator.name}');

    String condition(FilterCondition filter) => switch (filter) {
          Filter() => '${filter.field}${filter.operator}${filter.value}',
          CompositeFilter() => 'composite:${filter.operator.name}(${filter.conditions.map(condition).join(';')})',
          _ => filter.toString(),
        };

    // Include filters in cache key (order matters for consistency)
    if (query.filters.isNotEmpty) {
      buffer.write(':filters=');
      for (final filter in query.filters) {
        buffer
          ..write(condition(filter))
          ..write(';');
      }
    }

    // Include sorting in cache key
    if (query.sorting.isNotEmpty) {
      buffer.write(':sort=');
      for (final sort in query.sorting) {
        buffer.write('${sort.field}${sort.descending ? 'desc' : 'asc'}${sort.nullSortOrder.name};');
      }
    }

    // Include limit/offset in cache key
    if (query.limit != null) {
      buffer.write(':limit=${query.limit}');
    }
    if (query.offset != null) {
      buffer.write(':offset=${query.offset}');
    }

    return buffer.toString();
  }

  /// Gets cached query results.
  List<T>? getCachedQuery(String cacheKey) {
    final cached = queryCache[cacheKey];
    if (cached != null) {
      _logger.debug('Using cached query results for key: $cacheKey');
    }
    return cached;
  }

  /// Caches query results.
  void cacheQuery(String cacheKey, List<T> results) {
    queryCache[cacheKey] = results;
    _logger.debug('Cached query results for key: $cacheKey (${results.length} entities)');
  }

  /// Clears all caches. Useful for testing or when data consistency is critical.
  void clearCaches() {
    queryCache.clear();
    _logger.debug('All caches cleared');
  }

  /// Invalidates caches that might be affected by changes to an entity.
  void invalidateCachesForEntity(T entity) {
    // Any cached query may hold this entity.
    queryCache.clear();
    _logger.debug('Invalidated caches for entity ${entity.runtimeType}:${entity.id}');
  }

  /// Gets cache statistics for monitoring and debugging.
  Map<String, int> getCacheStats() {
    return {
      'queries': queryCache.length,
    };
  }
}

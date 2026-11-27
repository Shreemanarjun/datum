import 'dart:async';

import 'package:datum/source/core/errors/datum_exception.dart';
import 'package:datum/source/core/models/datum_entity.dart';
import 'package:datum/source/core/models/datum_sync_operation.dart';

/// Defines the execution strategy for processing the sync queue.
abstract class DatumSyncExecutionStrategy {
  /// A strategy that processes pending operations one by one.
  const factory DatumSyncExecutionStrategy.sequential() = SequentialStrategy;

  /// A strategy that processes pending operations in parallel batches.
  const factory DatumSyncExecutionStrategy.parallel({int batchSize}) = ParallelStrategy;

  /// Executes the push operations according to the strategy.
  ///
  /// - [operations]: The list of operations to process.
  /// - [processOperation]: A function that processes a single operation.
  /// - [isCancelled]: A function to check if the sync has been cancelled.
  /// - [onProgress]: A callback to report progress.
  Future<void> execute<T extends DatumEntityInterface>(
    List<DatumSyncOperation<T>> operations,
    Future<void> Function(DatumSyncOperation<T> operation) processOperation,
    bool Function() isCancelled,
    void Function(int completed, int total) onProgress,
  );
}

/// Processes pending operations one by one.
/// This is safer and less resource-intensive.
class SequentialStrategy implements DatumSyncExecutionStrategy {
  /// Creates a strategy that processes operations sequentially.
  const SequentialStrategy();

  @override
  Future<void> execute<T extends DatumEntityInterface>(
    List<DatumSyncOperation<T>> operations,
    Future<void> Function(DatumSyncOperation<T> operation) processOperation,
    bool Function() isCancelled,
    void Function(int completed, int total) onProgress,
  ) async {
    var completedOps = 0;
    final totalOps = operations.length;
    // Iterate over a copy to prevent concurrent modification errors.
    for (final operation in operations.toList()) {
      if (isCancelled()) {
        break;
      }
      try {
        await processOperation(operation);
        completedOps++;
        onProgress(completedOps, totalOps);
      } catch (e) {
        // If an error occurs, rethrow it to be handled by the caller.
        // This ensures that the sync process stops on failure.
        rethrow;
      }
    }
  }
}

/// Processes pending operations in parallel batches.
class ParallelStrategy implements DatumSyncExecutionStrategy {
  /// Creates a strategy that processes operations in parallel.
  ///
  /// [batchSize] determines how many operations are processed concurrently.
  /// [failFast] if true, stops processing remaining operations when the first error occurs.
  const ParallelStrategy({this.batchSize = 10, this.failFast = true});

  /// The number of operations to process concurrently in a single batch.
  final int batchSize;

  /// Whether to stop processing when the first error occurs.
  final bool failFast;

  @override
  Future<void> execute<T extends DatumEntityInterface>(
    List<DatumSyncOperation<T>> operations,
    Future<void> Function(DatumSyncOperation<T> operation) processOperation,
    bool Function() isCancelled,
    void Function(int completed, int total) onProgress,
  ) async {
    final totalOps = operations.length;
    final errors = <Object>[];

    // Guard against misconfiguration: batchSize <= 0 previously never advanced
    // `i`, spinning forever on empty sublists (or throwing RangeError when
    // negative).
    final effectiveBatchSize = batchSize < 1 ? 1 : batchSize;

    for (var i = 0; i < totalOps; i += effectiveBatchSize) {
      if (isCancelled()) break;

      final end = (i + effectiveBatchSize < totalOps) ? i + effectiveBatchSize : totalOps;
      final batch = operations.sublist(i, end);

      // failFast throws before reporting, so progress is only reported for a
      // successful batch; otherwise it is reported even when errors occurred.
      if (failFast) {
        await _runFailFast(batch, processOperation);
      } else {
        errors.addAll(await _runCollectingErrors(batch, processOperation));
      }
      onProgress(end, totalOps);
    }

    // After all batches are processed, if we collected any errors (in non-failFast mode),
    // throw the first one to signal that the overall sync failed.
    if (errors.isNotEmpty) {
      throw errors.first is DatumException
          ? errors.first
          : DatumException.fromError(
              errors.first,
              code: DatumExceptionCode.unknown,
            );
    }
  }

  /// Runs [batch] concurrently, rethrowing the first failure once every
  /// sibling has settled.
  static Future<void> _runFailFast<T extends DatumEntityInterface>(
    List<DatumSyncOperation<T>> batch,
    Future<void> Function(DatumSyncOperation<T> operation) processOperation,
  ) async {
    // Use Future.wait with eagerError for fail-fast behavior
    final futures = batch.map((op) => processOperation(op)).toList();
    try {
      await Future.wait(futures, eagerError: true);
    } catch (e) {
      // Wait for every dispatched sibling to settle before rethrowing, so no
      // write is still in flight when the failure is reported.
      await Future.wait<void>(
        futures.map((f) => f.then<void>((_) {}, onError: (_, __) {})),
      );
      rethrow;
    }
  }

  /// Runs [batch] concurrently and returns every failure.
  static Future<Iterable<Object>> _runCollectingErrors<T extends DatumEntityInterface>(
    List<DatumSyncOperation<T>> batch,
    Future<void> Function(DatumSyncOperation<T> operation) processOperation,
  ) async {
    final results = await Future.wait(
      batch.map((op) async {
        try {
          await processOperation(op);
          return null; // Success
        } catch (e) {
          return e; // Failure
        }
      }),
    );
    return results.whereType<Object>();
  }
}

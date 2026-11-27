import 'dart:async';

/// Keeps a long loop from holding the isolate for a whole frame: [pause]
/// lets the event loop run once the work since the last pause passed 4 ms.
class EventLoopBudget {
  final _sincePause = Stopwatch()..start();

  /// Whether the budget is spent: check it in a tight loop, and [pause] only
  /// then, to skip an async call per item.
  bool get due => _sincePause.elapsedMilliseconds >= 4;

  /// Returns at once while under budget. Call between units of work, never
  /// inside a transaction.
  Future<void> pause() async {
    if (!due) return;
    // A zero timer, not a microtask: timers and frames get their turn.
    await Future<void>.delayed(Duration.zero);
    _sincePause.reset();
  }

  /// [convert] over [items], yielding whenever the budget runs out: parsing a
  /// big batch of rows never holds a frame.
  Future<List<R>> mapAll<S, R>(Iterable<S> items, R Function(S item) convert) async {
    final out = <R>[];
    for (final item in items) {
      out.add(convert(item));
      if (due) await pause();
    }
    return out;
  }
}

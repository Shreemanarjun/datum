import 'dart:async';

/// Keeps a long loop from holding the isolate for a whole frame: [pause]
/// lets the event loop run once the work since the last pause passed 4 ms.
class EventLoopBudget {
  final _sincePause = Stopwatch()..start();

  /// Returns at once while under budget. Call between units of work, never
  /// inside a transaction.
  Future<void> pause() async {
    if (_sincePause.elapsedMilliseconds < 4) return;
    // A zero timer, not a microtask: timers and frames get their turn.
    await Future<void>.delayed(Duration.zero);
    _sincePause.reset();
  }
}

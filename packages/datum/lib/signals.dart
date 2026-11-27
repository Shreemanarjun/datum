/// The whole of `signals_core`, so an app needs no dependency of its own to
/// build on the engine's signals:
///
/// ```dart
/// import 'package:datum/datum.dart';
/// import 'package:datum/signals.dart';
///
/// final busy = computed(() => Datum.manager<Task>().statusSignal.value.status == DatumSyncStatus.syncing);
/// ```
///
/// A Flutter app that uses `signals_flutter` imports that instead of this
/// file: it defines its own `signal`, `computed`, `readonly` and `lazySignal`.
library;

export 'package:signals_core/signals_core.dart';

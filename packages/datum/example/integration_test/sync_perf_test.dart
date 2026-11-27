// Frame times and memory of the example app while it syncs, in profile mode
// on a real device or emulator (not an iOS simulator: no profile mode there):
//
//   flutter drive --profile -d <device> \
//     --driver=test_driver/integration_test.dart \
//     --target=integration_test/sync_perf_test.dart \
//     --dart-define=SUPABASE_URL=http://127.0.0.1:54321 \
//     --dart-define=SUPABASE_ANON_KEY=<PUBLISHABLE_KEY>
//
// Skipped unless SUPABASE_URL is defined.
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:datum/datum.dart';
import 'package:example/const/secrets.dart';
import 'package:example/features/tasks/data/entities/task.dart';
import 'package:example/main.dart' as app;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

const _live = bool.hasEnvironment('SUPABASE_URL');
const _password = 'datum-local-pass';
const _rows = 300;

Future<void> _until(WidgetTester tester, bool Function() done, String what, {Duration timeout = const Duration(seconds: 60)}) async {
  final end = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await tester.pump(const Duration(milliseconds: 16));
  }
}

bool _shows(Finder finder) => finder.evaluate().isNotEmpty;

int _percentile(List<int> sorted, double p) => sorted[((sorted.length - 1) * p).round()];

// Scenarios: device.perf (packages/datum/doc/SYNC_SCENARIOS.md)
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('on a device: frames stay inside their budget and memory stays level while $_rows rows arrive, the list scrolls and edits upload', (tester) async {
    final email = 'datum-perf-${DateTime.now().microsecondsSinceEpoch}@example.com';
    final other = SupabaseClient(Secrets.SUPABASE_URL, Secrets.SUPABASE_ANON_KEY, authOptions: const AuthClientOptions(authFlowType: AuthFlowType.implicit, autoRefreshToken: false));
    addTearDown(other.dispose);
    final userId = (await other.auth.signUp(email: email, password: _password)).user!.id;

    final reportError = FlutterError.onError;
    app.main();
    final login = find.widgetWithText(ShadButton, 'Login');
    final dashboard = find.text('Dashboard Overview');
    await _until(tester, () => _shows(login) || _shows(dashboard), 'the app to start');
    FlutterError.onError = reportError;
    if (_shows(dashboard)) {
      await Supabase.instance.client.auth.signOut();
      await _until(tester, () => _shows(login), 'the login page after signing out');
    }
    // Signed in through the client: typing needs the test keyboard, which a
    // profile build does not have (the login form has its own test).
    await Supabase.instance.client.auth.signInWithPassword(email: email, password: _password);
    await _until(tester, () => _shows(dashboard), 'the dashboard after signing in');
    await tester.tap(find.byIcon(LucideIcons.listTodo).hitTestable().first);
    await _until(tester, () => _shows(find.text('No tasks yet')), 'the empty task list');

    final frames = <FrameTiming>[];
    void collect(List<FrameTiming> timings) => frames.addAll(timings);
    SchedulerBinding.instance.addTimingsCallback(collect);
    final rssBefore = ProcessInfo.currentRss;

    // The other device adds the rows in bursts; they arrive over the feed.
    final tasks = Datum.manager<Task>();
    String stamp() => DateTime.now().toUtc().toIso8601String();
    const bursts = 12;
    for (var burst = 0; burst < bursts; burst++) {
      await other.from('tasks').upsert([
        for (var i = 0; i < _rows ~/ bursts; i++)
          {'id': const Uuid().v4(), 'user_id': userId, 'title': 'task $burst-$i', 'is_completed': false, 'is_deleted': false, 'version': 1, 'created_at': stamp(), 'modified_at': stamp()},
      ]);
      await tester.pump(const Duration(milliseconds: 500));
    }
    Future<int> stored() async => (await tasks.readAll(userId: userId)).length;
    var count = 0;
    Future<void> settle(Duration time) async {
      final end = DateTime.now().add(time);
      while (count < _rows && DateTime.now().isBefore(end)) {
        count = await stored();
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    await settle(const Duration(seconds: 15));
    // A feed may drop events under load; the next sync brings the rest.
    final missedLive = _rows - count;
    if (missedLive > 0) await tasks.synchronize(userId);
    await settle(const Duration(seconds: 30));
    expect(count, _rows, reason: 'rows stored after the feed and one sync');

    // Scroll through the list and back.
    final list = find.byType(Scrollable).hitTestable().first;
    for (var i = 0; i < 6; i++) {
      await tester.fling(list, Offset(0, i < 3 ? -600 : 600), 2500);
      await tester.pump(const Duration(milliseconds: 600));
    }

    // Edits made here, each uploaded by its own sync.
    for (var i = 0; i < 5; i++) {
      await tester.tap(find.byType(Checkbox).hitTestable().first);
      await tester.pump(const Duration(milliseconds: 400));
    }
    await _until(tester, () {
      tasks.getPendingCount(userId).then((n) => count = n);
      return count == 0;
    }, 'the edits to upload');
    await _until(tester, () => !_shows(find.textContaining('items synced')), 'the last toast to close');
    await tester.pump(const Duration(milliseconds: 500));

    SchedulerBinding.instance.removeTimingsCallback(collect);
    final build = [for (final f in frames) f.buildDuration.inMicroseconds]..sort();
    final raster = [for (final f in frames) f.rasterDuration.inMicroseconds]..sort();
    final report = {
      'frames': frames.length,
      'build_ms': {'p50': _percentile(build, 0.5) / 1000, 'p90': _percentile(build, 0.9) / 1000, 'p99': _percentile(build, 0.99) / 1000, 'max': build.last / 1000},
      'raster_ms': {'p50': _percentile(raster, 0.5) / 1000, 'p90': _percentile(raster, 0.9) / 1000, 'max': raster.last / 1000},
      'build_over_16ms': build.where((us) => us > 16667).length,
      'rss_growth_mb': (ProcessInfo.currentRss - rssBefore) / (1024 * 1024),
      'rows': await stored(),
      'rows_the_feed_missed': missedLive,
    };
    // ignore: avoid_print
    print('PERF ${jsonEncode(report)}');

    expect(frames.length, greaterThan(100), reason: 'the run rendered frames');
    final builds = report['build_ms']! as Map;
    expect(builds['p90'], lessThan(16.7), reason: 'nine frames in ten build inside one frame: $report');
    expect(report['build_over_16ms']! as int, lessThan(frames.length ~/ 20), reason: 'under 5% of frames miss their build budget: $report');
    expect(report['rss_growth_mb']! as double, lessThan(80), reason: 'memory: $report');
  }, skip: !_live);
}

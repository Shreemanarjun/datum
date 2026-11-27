// The example app on a device against a real Supabase, with a second client
// as the second device. Skipped unless SUPABASE_URL is defined. To run
// (an Android emulator needs `adb reverse tcp:54321 tcp:54321` first):
//
//   flutter test integration_test/sync_on_device_test.dart -d <device> \
//     --dart-define=SUPABASE_URL=http://127.0.0.1:54321 \
//     --dart-define=SUPABASE_ANON_KEY=<PUBLISHABLE_KEY>
import 'package:datum/datum.dart';
import 'package:example/const/secrets.dart';
import 'package:example/features/tasks/data/entities/task.dart';
import 'package:example/main.dart' as app;
import 'package:example/shared/widget/sync_timing_strip.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shadcn_ui/shadcn_ui.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

const _live = bool.hasEnvironment('SUPABASE_URL');
const _password = 'datum-local-pass';

/// Pumps frames until [done], so real network round trips can finish.
Future<void> _until(WidgetTester tester, bool Function() done, String what, {Duration timeout = const Duration(seconds: 30)}) async {
  final end = DateTime.now().add(timeout);
  while (!done()) {
    if (DateTime.now().isAfter(end)) fail('timed out waiting for $what');
    await tester.pump(const Duration(milliseconds: 100));
  }
}

bool _shows(Finder finder) => finder.evaluate().isNotEmpty;

// The Task entry of the strip; other types' syncs may be shown before it.
final _uploaded = RegExp(r'Task sync \d+ ms ↑1');

String _strip(WidgetTester tester) => tester.widget<Text>(find.descendant(of: find.byType(SyncTimingStrip), matching: find.byType(Text)).first).data!;

// Scenarios: device.auto (packages/datum/doc/SYNC_SCENARIOS.md)
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('on a device: an edit made here uploads in one sync, and edits made elsewhere arrive live', (tester) async {
    final email = 'datum-device-${DateTime.now().microsecondsSinceEpoch}@example.com';
    // The other device: its own client and session on the same account.
    final other = SupabaseClient(Secrets.SUPABASE_URL, Secrets.SUPABASE_ANON_KEY, authOptions: const AuthClientOptions(authFlowType: AuthFlowType.implicit, autoRefreshToken: false));
    addTearDown(other.dispose);
    final userId = (await other.auth.signUp(email: email, password: _password)).user!.id;

    // The app installs its own error handler when it starts; the test
    // binding wants its handler back before the test ends.
    final reportError = FlutterError.onError;
    app.main();
    final login = find.widgetWithText(ShadButton, 'Login');
    final dashboard = find.text('Dashboard Overview');
    await _until(tester, () => _shows(login) || _shows(dashboard), 'the app to start');
    FlutterError.onError = reportError;
    // A session left by an earlier run: start from the login page.
    if (_shows(dashboard)) {
      await Supabase.instance.client.auth.signOut();
      await _until(tester, () => _shows(login), 'the login page after signing out');
    }

    await tester.enterText(find.byType(EditableText).at(0), email);
    await tester.enterText(find.byType(EditableText).at(1), _password);
    await tester.tap(login);
    await _until(tester, () => _shows(dashboard), 'the dashboard after signing in');
    expect(Supabase.instance.client.auth.currentUser?.id, userId);
    await _until(tester, () => _strip(tester).contains('Task sync'), 'the first sync of the new session');

    final tasks = Datum.manager<Task>();
    final cycles = <DatumSyncResult<DatumEntityInterface>>[];
    final live = <LiveChangesAppliedEvent<Task>>[];
    final conflicts = <String>[];
    final subscriptions = [
      tasks.onSyncCompleted.listen((e) => e.result.wasSkipped ? null : cycles.add(e.result)),
      tasks.onLiveChangesApplied.listen(live.add),
      tasks.onConflict.listen((e) => conflicts.add(e.context.entityId)),
    ];
    addTearDown(() async {
      for (final subscription in subscriptions) {
        await subscription.cancel();
      }
    });

    // 1. A task made here: on screen at once, uploaded by exactly one sync.
    await tester.tap(find.byIcon(LucideIcons.listTodo).hitTestable().first);
    await _until(tester, () => _shows(find.text('No tasks yet')), 'the empty task list');
    // A toast may still cover the button for a moment.
    final add = find.byType(FloatingActionButton).hitTestable();
    await _until(tester, () => _shows(add), 'the add button to be reachable');
    await tester.tap(add);
    await _until(tester, () => _shows(find.text('Create Task')), 'the create dialog');
    await tester.enterText(find.byType(EditableText).first, 'made on this device');
    await tester.tap(find.text('Create'));
    await _until(tester, () => _shows(find.text('made on this device')) && _uploaded.hasMatch(_strip(tester)), 'the task and its upload in the strip');
    // Long enough for a second, pointless sync to have shown up.
    await tester.pump(const Duration(seconds: 1));
    expect(cycles.map((c) => c.syncedCount), [1], reason: 'one edit is one sync cycle');
    expect(_strip(tester), contains(_uploaded), reason: 'no later cycle replaced it');
    final rows = await other.from('tasks').select().eq('user_id', userId);
    expect(rows.map((r) => r['title']), ['made on this device'], reason: 'the other device can read it');
    expect(await tasks.getPendingCount(userId), 0);

    // 2. The other device changes it: shown here with no sync cycle. It
    // writes rows the way the table stores them.
    String stamp() => DateTime.now().toUtc().toIso8601String();
    final mine = rows.single;
    final changed = {...mine, 'title': 'changed on the other device', 'version': (mine['version'] as int) + 1, 'modified_at': stamp()};
    await other.from('tasks').upsert(changed);
    await _until(tester, () => _shows(find.text('changed on the other device')), 'the edit of the other device');
    await _until(tester, () => _strip(tester).contains('Task live ↓1'), 'the live change in the strip');
    expect(_shows(find.text('made on this device')), isFalse);

    // 3. The other device adds a task, then deletes it.
    final theirs = {...mine, 'id': const Uuid().v4(), 'title': 'made on the other device', 'version': 1, 'created_at': stamp(), 'modified_at': stamp()};
    await other.from('tasks').upsert(theirs);
    await _until(tester, () => _shows(find.text('made on the other device')), 'the task of the other device');
    await other.from('tasks').upsert({...theirs, 'is_deleted': true, 'version': 2, 'modified_at': stamp()});
    await _until(tester, () => !_shows(find.text('made on the other device')), 'the delete of the other device');

    // Received changes are not uploads, conflicts or sync cycles.
    expect(live.fold<int>(0, (sum, e) => sum + e.count), 3);
    expect(cycles, hasLength(1), reason: 'live changes run no sync cycle');
    expect(conflicts, isEmpty);
    expect(await tasks.getPendingCount(userId), 0);
    expect((await tasks.readAll(userId: userId)).where((t) => !t.isDeleted).map((t) => t.title), ['changed on the other device']);

    // 4. Ticking the task here uploads once more, on top of their edit.
    final tick = find.byType(Checkbox).hitTestable();
    await _until(tester, () => _shows(tick), 'the checkbox to be reachable');
    await tester.tap(tick.first);
    await _until(tester, () => _uploaded.hasMatch(_strip(tester)), 'the tick to upload');
    await tester.pump(const Duration(seconds: 1));
    expect(cycles.map((c) => c.syncedCount), [1, 1]);
    final server = (await other.from('tasks').select().eq('id', mine['id'] as String)).single;
    expect((server['title'], server['is_completed'], server['version']), ('changed on the other device', true, (changed['version'] as int) + 1));
    expect(conflicts, isEmpty);

    // The toast's animation must be over before the app is torn down.
    await _until(tester, () => !_shows(find.textContaining('items synced')), 'the last toast to close');
    await tester.pump(const Duration(milliseconds: 500));
  }, skip: !_live);
}

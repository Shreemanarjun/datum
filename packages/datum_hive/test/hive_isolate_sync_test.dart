@TestOn('vm')
library;

import 'dart:io';

import 'package:datum/datum.dart';
import 'package:datum_hive/datum_hive.dart';
import 'package:datum_test/datum_test.dart';
import 'package:hive_ce/hive_ce.dart';
import 'package:test/test.dart';

/// `useIsolateSync` copies the adapters into the sync isolate. Open boxes
/// cannot be copied, so today neither Hive adapter can be used with it.
void main() {
  late Directory dir;
  late LocalSyncServer server;

  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('datum_hive_isolate_sync');
    Hive.init(dir.path);
    await IsolatedHive.init('${dir.path}/isolated');
  });

  tearDownAll(() async {
    await Hive.close();
    await IsolatedHive.close();
    await dir.delete(recursive: true);
  });

  setUp(() async {
    server = LocalSyncServer();
    await server.start();
  });

  tearDown(() => server.stop());

  Future<void> expectRefused(LocalAdapter<ConformanceEntity> local, {required String culprit}) async {
    final manager = await isolateSyncManager(local, server);
    addTearDown(manager.dispose);
    await expectIsolateSyncRefused(manager, server, culprit: culprit);
  }

  test('a HiveLocalAdapter with open file boxes cannot be sent to the sync isolate: the sync throws, nothing is uploaded or lost', () async {
    await expectRefused(
      HiveLocalAdapter<ConformanceEntity>(entityBoxName: 'plain', fromMap: ConformanceEntity.fromMap),
      culprit: "Instance of 'HiveLocalAdapter<ConformanceEntity>'",
    );
  });

  // Its boxes talk to the Hive isolate through ports and streams held in
  // fields, so the isolated variant is not the partner of `useIsolateSync`.
  test('an IsolatedHiveLocalAdapter with open boxes cannot be sent to the sync isolate either', () async {
    await expectRefused(
      IsolatedHiveLocalAdapter<ConformanceEntity>(entityBoxName: 'isolated', fromMap: ConformanceEntity.fromMap),
      culprit: "Instance of 'IsolatedHiveLocalAdapter<ConformanceEntity>'",
    );
  });
}

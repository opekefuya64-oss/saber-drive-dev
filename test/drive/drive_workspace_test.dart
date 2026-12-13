import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/drive/drive_demo.dart';
import 'package:saber/data/drive/drive_runtime.dart';
import 'package:saber/data/drive/drive_workspace.dart';
import 'package:saber/data/drive/queued_drive_sample.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_sync_coordinator.dart';
import 'package:saber/data/tools/stroke_properties.dart';

import '../utils/simulated_drive.dart';
import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late DriveWorkspace demo;
  late QueuedDriveSample auth;
  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    StrokeOptionsExtension.setDefaults();
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('saber-workspace-');
    auth = QueuedDriveSample(root, 'fake');
    await auth.activate();
    demo = DriveWorkspace.sample(root, 'fake');
  });
  tearDown(() => root.delete(recursive: true));

  test('entirely offline handout self-check restores ink, searchable PDF and verified attachment', () async {
    final checked = await DriveDemo.check(root);
    expect(checked.snapshot.members, hasLength(2));
    expect(checked.strokes, 12);
    expect(checked.sourceLength, greaterThan(0));
    expect(checked.pdf.lengthSync(), greaterThan(0));
    final probe = Platform.environment['SABER_PDF_PROBE'];
    if (probe != null) await checked.pdf.copy('$probe/offline-demo.pdf');
    await checked.dispose();
    expect(checked.pdf.existsSync(), isFalse);
    expect((await demo.status()).jobs, isEmpty);
  });

  test(
    'development configuration cannot publish private files or restored copies',
    () async {
      expect(personalDriveAccepted, isFalse);
      DriveRuntime.bindEditor(root);
      expect(FileManager.accountForNewNote, isNull);
      expect(FileManager.onDriveCommit, isNull);
      expect(
        DriveWorkspace.boundWriter(root, NoteFileGroupStore(root)),
        isNull,
      );
      expect(
        () => DriveWorkspace.personal(root, 'fake', NoteFileGroupStore(root)),
        throwsStateError,
      );
      final reader = DriveWorkspace.sample(root, 'fake', reader: true);
      await expectLater(reader.generate(), throwsA(isA<LostNoteSyncLease>()));
      final snapshot = await demo.generate();
      expect(
        await demo.editorCommit(snapshot, created: true, urgent: true),
        isFalse,
      );
      expect((await reader.status()).notes, isEmpty);
      expect((await demo.status()).jobs, hasLength(2));
      await auth.deactivate();
      final cloud = SimDrive();
      final api = cloud.client();
      addTearDown(api.close);
      expect(await demo.pump(api, allowed: () => true), isFalse);
      expect(cloud.requests, 0);
    },
  );

  test(
    'generated sample persists both outputs and replays on manual sync',
    () async {
      final server = SimDrive();
      final api = server.client();
      addTearDown(api.close);
      await demo.setOptions(const DriveOptions(automatic: false, pdf: false));
      await demo.generate();
      expect((await demo.status()).jobs.single['output'], 'source');
      await demo.requestNow();
      await demo.pump(api, allowed: () => true);
      expect(server.requests, 0);
      await demo.pump(api, allowed: () => true, manual: true);
      expect(server.source.name, 'Linear algebra.sba');
      final reopened = DriveWorkspace.sample(root, 'fake');
      expect(reopened.options.pdf, isFalse);
      await reopened.setOptions(const DriveOptions(automatic: true, pdf: true));
      await reopened.requestNow();
      await reopened.pump(api, allowed: () => true);
      expect(server.pdf.name, 'Linear algebra.pdf');
      final first = server.source.id;
      await reopened.generate();
      await reopened.requestNow();
      await reopened.pump(api, allowed: () => true);
      expect(server.source.id, first);
      expect(server.source.tags['saberVersion'], '2');
      expect(server.pdf.tags['saberVersion'], '2');
      expect((await reopened.status()).jobs, isEmpty);
    },
  );

  test(
    'only Wi-Fi requires the Wi-Fi transport even on unmetered networks',
    () {
      const on = DriveOptions(wifiOnly: true);
      expect(on.allows([ConnectivityResult.wifi]), isTrue);
      expect(on.allows([ConnectivityResult.mobile]), isFalse);
      expect(on.allows([ConnectivityResult.ethernet]), isFalse);
      expect(on.allows([ConnectivityResult.none]), isFalse);
      expect(
        on.copyWith(wifiOnly: false).allows([ConnectivityResult.mobile]),
        isTrue,
      );
    },
  );

  test(
    'a corrupt policy fails closed and account settings stay separate',
    () async {
      await demo.setOptions(
        const DriveOptions(automatic: true, wifiOnly: true),
      );
      final other = DriveWorkspace.sample(root, 'another');
      expect(other.active, isFalse);
      expect(other.options.wifiOnly, isFalse);
      await File('${demo.base.path}/options.json').writeAsString('{');
      expect(demo.options.automatic, isFalse);
      expect(demo.options.wifiOnly, isTrue);
      expect(demo.options.pdf, isFalse);
    },
  );
}

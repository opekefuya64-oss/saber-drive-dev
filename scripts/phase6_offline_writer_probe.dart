// Standalone acceptance harness for the otherwise-disabled notebook writer.
// Run ONLY via flutter test, without an OAuth client or device. It injects
// a MockClient, uses an empty temporary store and never calls the Google SDK.
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/drive/drive_demo.dart';
import 'package:saber/data/drive/drive_library.dart';
import 'package:saber/data/drive/drive_runtime.dart';
import 'package:saber/data/drive/drive_workspace.dart';
import 'package:saber/data/drive/queued_drive_sample.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/tools/stroke_properties.dart';

import '../test/utils/simulated_drive.dart';
import '../test/utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  if (!personalDriveAccepted ||
      const String.fromEnvironment('SABER_DRIVE_WEB_CLIENT_ID').isNotEmpty) {
    throw StateError(
      'Use the isolated test command without OAuth configuration',
    );
  }
  const identity = 'synthetic-writer';
  const path = '/Courses/Linear Algebra';
  late Directory temp, support;
  late DriveWorkspace writer;
  late QueuedDriveSample account;
  late List<NotePart> media;
  late SimDrive remote;
  late Completer<Duration> wake;
  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    StrokeOptionsExtension.setDefaults();
  });
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('saber-isolated-writer-');
    final root = await Directory('${temp.path}/notebook').create();
    support = await Directory('${temp.path}/support').create();
    await FileManager.init(
      documentsDirectory: root.path,
      shouldWatchRootDirectory: false,
    );
    account = QueuedDriveSample(support, identity);
    await account.activate();
    writer = DriveWorkspace.personal(support, identity, FileManager.noteGroups);
    await writer.setOptions(const DriveOptions(automatic: true));
    remote = SimDrive();
    wake = Completer<Duration>();
    DriveRuntime.schedule = (space, delay) async {
      if (!wake.isCompleted) wake.complete(delay);
    };
    // No online session. This is exactly the cold-start capture hook.
    DriveRuntime.bindEditor(support);
    final sample = NoteFileGroupStore(Directory('${temp.path}/synthetic'));
    final version = await DriveDemo.write(sample);
    media = [
      for (int i = 0; i < version.members.length; i++)
        (file: sample.member(version, i), bytes: null),
    ];
  });
  tearDown(() async {
    DriveRuntime.disconnect();
    DriveRuntime.schedule = null;
    await temp.delete(recursive: true);
  });

  test('offline first save, paired publication, blank-reader rebuild and editable recovery', () async {
    expect(DriveRuntime.current, isNull);
    final committed = await FileManager.commitLocalNote(
      path,
      media,
      previous: null,
    );
    expect(committed.enrolledAccount, account.account);
    expect((await writer.status()).jobs, hasLength(2));
    expect(
      await wake.future.timeout(const Duration(seconds: 5)),
      lessThanOrEqualTo(const Duration(seconds: 6)),
    );
    wake = Completer<Duration>();
    await FileManager.requestLocalSyncOnExit(path);
    expect(
      await wake.future.timeout(const Duration(seconds: 5)),
      Duration.zero,
    );
    expect(remote.requests, 0);

    final api = remote.client();
    addTearDown(api.close);
    expect(await writer.pump(api, allowed: () => true), isFalse);
    final published = await writer.status();
    expect(published.jobs, isEmpty);
    expect(published.notes.single['source_version'], 1);
    expect(published.notes.single['pdf_version'], 1);
    expect(remote.managed, hasLength(2));
    final serverId = remote.source.id;
    final pdfId = remote.pdf.id;

    // A separate fresh app support directory and physical library. No
    // manifest, file ID or SQLite file is copied from the writing device.
    final other = await Directory('${temp.path}/fresh-support').create();
    await QueuedDriveSample(other, identity).activate();
    final files = NoteFileGroupStore(Directory('${temp.path}/fresh-library'));
    final fresh = DriveWorkspace.personal(other, identity, files);
    await fresh.bindOwner();
    final reader = DriveLibrary(
      workspace: fresh,
      createClient: () => remote.client(),
      isCurrent: () => true,
    );
    expect(await reader.listing(), isEmpty);
    expect(await reader.refresh(), 1);
    expect(await reader.refresh(), 1);
    final item = (await reader.listing()).single;
    expect(item.path, path);
    expect(item.state, LibraryState.remote);
    final result = await reader.open(item.id);
    expect(result.digest, committed.digest);
    await files.verifyInstalled(result);
    await FileManager.init(
      documentsDirectory: files.root.path,
      shouldWatchRootDirectory: false,
    );
    final restored = await EditorCoreInfo.loadFromFilePath(path);
    addTearDown(restored.dispose);
    expect(restored.pages.first.strokes, hasLength(12));
    expect(restored.readOnly, isFalse);
    expect(remote.source.id, serverId);
    expect(remote.pdf.id, pdfId);
    expect(remote.commits, 2);
    expect(remote.downloads, 1);
  });

  test(
    'crash after head before index discovers only opted-in new creations',
    () async {
      final files = writer.store;
      final known = await files.commit('/old', media, expected: null);
      final logged = await files.commit(
        path,
        media,
        expected: null,
        enrollNewFor: FileManager.accountForNewNote!(files),
      );
      expect((await writer.status()).notes, isEmpty);
      await files.move(path, '/Courses/Renamed');
      await files.moveFolder('/Courses', '/Math');
      final restart = DriveWorkspace.boundWriter(
        support,
        FileManager.noteGroups,
      )!;
      await restart.replay();
      await restart.replay();
      final status = await restart.status();
      expect(status.notes.single['path'], '/Math/Renamed');
      expect(status.notes.single['store_id'], logged.noteId);
      expect(status.jobs, hasLength(2));
      expect(known.enrolledAccount, isNull);
      expect(remote.requests, 0);
    },
  );

  test(
    'new notes cannot silently switch owners or opt in on a later edit',
    () async {
      await writer.setOptions(const DriveOptions(automatic: false));
      final old = await FileManager.commitLocalNote(
        '/local',
        media,
        previous: null,
      );
      expect(old.enrolledAccount, isNull);
      await writer.setOptions(const DriveOptions(automatic: true));
      final updated = await writer.store.commit(
        '/local',
        [
          (file: null, bytes: [1, 2, 3]),
        ],
        expected: old,
        enrollNewFor: account.account,
      );
      expect(updated.enrolledAccount, isNull);
      final foreign = QueuedDriveSample(support, 'different');
      await foreign.activate();
      expect(DriveWorkspace.boundWriter(support, writer.store), isNull);
      final rejected = await FileManager.commitLocalNote(
        '/foreign',
        media,
        previous: null,
      );
      expect(rejected.enrolledAccount, isNull);
      await account.activate();
      await writer.replay();
      expect((await writer.status()).notes, isEmpty);
      expect(wake.isCompleted, isFalse);
      expect(remote.requests, 0);
    },
  );
}

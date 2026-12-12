import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_library.dart';
import 'package:saber/data/drive/drive_workspace.dart';
import 'package:saber/data/drive/queued_drive_sample.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';
import 'package:saber/data/tools/stroke_properties.dart';
import 'package:saber/pages/home/drive_library_page.dart';
import 'package:saber/pages/home/drive_self_check.dart';

import '../utils/simulated_drive.dart';
import '../utils/test_mock_channel_handlers.dart';

class _PageSource extends DriveLibrary {
  new(DriveWorkspace space)
    : super(
        workspace: space,
        createClient: () => throw StateError('unexpected client'),
        isCurrent: () => true,
      );
  var scans = 0;
  var pinned = false;
  var offline = false;
  @override
  Future<int> recover() async => 0;
  @override
  Future<int> refresh() async {
    if (offline) throw const DriveFailure(DriveFailureCode.network, 'test');
    scans++;
    return 2;
  }

  @override
  Future<void> pin(String id, bool value) async {
    expect(id, 'local');
    pinned = value;
  }

  @override
  Future<List<LibraryItem>> listing() async => scans == 0
      ? []
      : [
          (
            id: 'local',
            path: '/Math/Matrices',
            local: 2,
            source: 2,
            pdf: 2,
            pinned: pinned,
            state: LibraryState.synced,
            error: null,
            bytes: 2048,
            accessed: 0,
          ),
          (
            id: 'remote',
            path: '/Science/Optics',
            local: 0,
            source: 4,
            pdf: 3,
            pinned: false,
            state: LibraryState.remote,
            error: null,
            bytes: 0,
            accessed: null,
          ),
        ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    StrokeOptionsExtension.setDefaults();
  });

  test('reader, writer and editable sample are separate, including offline edits and account changes', () async {
    final temp = await Directory.systemTemp.createTemp('demo-library-');
    addTearDown(() => temp.delete(recursive: true));
    final server = SimDrive();
    final auth = QueuedDriveSample(temp, 'demo');
    await auth.activate();
    final writer = DriveWorkspace.sample(temp, 'demo');
    final scope = DriveWorkspace.sample(temp, 'demo', reader: true);
    final library = DriveLibrary(
      workspace: scope,
      createClient: server.client,
      isCurrent: () => true,
    );
    final original = await writer.generate();
    await writer.requestNow();
    final api = server.client();
    addTearDown(api.close);
    expect(await writer.pump(api, allowed: () => true), isFalse);
    final requests = server.requests;
    expect(await library.listing(), isEmpty);
    expect(await library.recover(), 0);
    expect(server.requests, requests);
    expect(await library.refresh(), 1);
    final remote = (await library.listing()).single;
    expect(remote.state, LibraryState.remote);
    expect(remote.bytes, 0);
    expect(remote.local, 0);
    final installed = await library.open(remote.id);
    expect(installed.digest, original.digest);
    expect(installed.noteId, isNot(original.noteId));
    expect(
      (await library.listing()).single.bytes,
      original.members.fold<int>(0, (n, m) => n + m.length),
    );
    await library.pin(remote.id, true);
    final item = (await library.listing()).single;
    expect(item.pinned, isTrue);
    expect(item.state, LibraryState.synced);
    final editable = NoteFileGroupStore(Directory('${temp.path}/editor'));
    Future<NoteSnapshot> copy() => copyDemoForEditor(
      source: scope.store,
      snapshot: installed,
      destination: editable,
      check: library.check,
    );
    final first = await copy();
    expect(first.digest, installed.digest);
    final info = (await SnapshotDocument.open(editable, first)).page(0);
    try {
      info.pages.single.strokes.last.addPoint(const Offset(120, 148));
      final (body, assets) = info.saveToBinary(currentPageIndex: 0);
      final updated = await editable.commit(first.path, [
        (bytes: body, file: null),
        for (int i = 0; i < assets.length; i++) assets.source(i),
      ], expected: first);
      expect(updated.digest, isNot(first.digest));
      expect((await copy()).digest, updated.digest);
    } finally {
      info.dispose();
    }
    server.offline = true;
    final start = server.requests;
    expect((await library.open(remote.id)).digest, original.digest);
    expect(await scope.pump(api, allowed: () => true, manual: true), isFalse);
    expect((await writer.status()).jobs, isEmpty);
    expect((await scope.status()).jobs, isEmpty);
    expect(server.requests, start);
    await QueuedDriveSample(temp, 'second').activate();
    await expectLater(library.listing(), throwsA(isA<DriveFailure>()));
    await expectLater(library.open(remote.id), throwsA(isA<DriveFailure>()));
    await expectLater(copy(), throwsA(isA<DriveFailure>()));
    final other = DriveWorkspace.sample(temp, 'second', reader: true);
    expect((await other.status()).notes, isEmpty);
    expect(server.commits, 2);
    expect(server.requests, start);
  });

  testWidgets(
    'the offline self-check offers no upload and does not start itself',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: DriveSelfCheck())),
      );
      expect(find.text('运行本机自检'), findsOneWidget);
      expect(find.text('打开可编辑副本'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    },
  );

  testWidgets(
    'read-only list opens cached first, searches, pins and retains entries after an offline scan',
    (tester) async {
      final reader = _PageSource(
        DriveWorkspace.sample(Directory('unused'), 'synthetic', reader: true),
      );
      await tester.pumpWidget(
        MaterialApp(home: DriveLibraryPage(library: reader)),
      );
      await tester.pumpAndSettle();
      expect(reader.scans, 0);
      await tester.tap(find.text('从 Drive 重建列表'));
      await tester.pumpAndSettle();
      expect(reader.scans, 1);
      expect(find.text('Math/Matrices'), findsOneWidget);
      expect(find.text('Science/Optics'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'mat');
      await tester.pumpAndSettle();
      expect(find.text('Science/Optics'), findsNothing);
      await tester.tap(find.byTooltip('始终离线保留'));
      await tester.pumpAndSettle();
      expect(reader.pinned, isTrue);
      reader.offline = true;
      await tester.tap(find.byTooltip('重新读取 Drive 目录'));
      await tester.pumpAndSettle();
      expect(find.text(driveIssueLabel('network')), findsOneWidget);
      expect(find.text('Math/Matrices'), findsOneWidget);
      expect(find.byTooltip('取消离线保留'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}

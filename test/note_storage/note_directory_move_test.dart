import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/local_note_index.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';

import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late NoteFileGroupStore store;
  late List<NoteSnapshot> originals;
  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('note-folder-move-');
    store = NoteFileGroupStore(root);
    await FileManager.init(
      documentsDirectory: root.path,
      shouldWatchRootDirectory: false,
    );
    originals = [
      for (final path in [
        '/course/week1',
        '/course/deep/week2',
        '/coursework/other',
      ])
        await store.commit(path, [
          (bytes: path.codeUnits, file: null),
          (bytes: [0, 1, 2, 3], file: null),
        ], expected: null),
    ];
    File('${root.path}/course/deep/legacy.sbn').writeAsStringSync('unchanged');
    File('${root.path}/course/week1.sbn2.p').writeAsStringSync('preview');
  });
  tearDown(() => root.delete(recursive: true));

  Future<void> verify() async {
    for (final item in originals) {
      final moved = item.path.replaceFirst('/course/', '/renamed/');
      final current = await store.open(moved);
      expect(current?.noteId, item.noteId);
      expect(current?.version, item.version);
      expect(current?.digest, item.digest);
      await store.verifyInstalled(current!);
      if (moved != item.path) expect(await store.open(item.path), isNull);
    }
    expect(
      File('${root.path}/renamed/deep/legacy.sbn').readAsStringSync(),
      'unchanged',
    );
    expect(
      File('${root.path}/renamed/week1.sbn2.p').readAsStringSync(),
      'preview',
    );
    expect(await store.committedHeads().length, 3);
  }

  test('FileManager folder rename moves versions, legacy paths and previews without losing identity', () async {
    await FileManager.reconcileLocalIndex();
    final db = noteIndexFile(store);
    final index = NoteMetadataIndex(db);
    addTearDown(index.close);
    final ids = {
      for (final row in index.notes(localOnlyLibrary))
        row['path'] as String: row['id'],
    };
    await FileManager.renameDirectory('/course', 'renamed');
    await verify();
    await FileManager.reconcileLocalIndex();
    for (final entry in ids.entries) {
      final path = entry.key.replaceFirst('/course/', '/renamed/');
      expect(
        index.noteAt(localOnlyLibrary, path)?['id'],
        entry.value,
        reason: path,
      );
      if (entry.key != path)
        expect(index.noteAt(localOnlyLibrary, entry.key), isNull);
    }
    final current = (await store.open('/renamed/week1'))!;
    final next = await store.commit(current.path, [
      (bytes: [44], file: null),
    ], expected: current);
    expect(next.noteId, originals.first.noteId);
    expect(next.version, 2);
  });

  for (final stage in FolderMoveStage.values) {
    test('recover folder move after ${stage.name}', () async {
      await expectLater(
        store.moveFolder(
          '/course',
          '/renamed',
          afterStage: (step) {
            if (step == stage) throw StateError('interrupted');
          },
        ),
        throwsStateError,
      );
      store = NoteFileGroupStore(root);
      await store.recoverAll();
      await store.recoverAll();
      await verify();
    });
  }

  test(
    'a folder move cannot overwrite existing files or move internal paths',
    () async {
      final canary = File('${root.path}/renamed/existing.sbn2')
        ..createSync(recursive: true)
        ..writeAsStringSync('protected');
      await expectLater(
        store.moveFolder('/course', '/renamed'),
        throwsA(isA<FileSystemException>()),
      );
      await expectLater(
        store.moveFolder('/course', '/../outside'),
        throwsArgumentError,
      );
      await expectLater(
        store.moveFolder('/course', '/.saber-local-versions'),
        throwsArgumentError,
      );
      expect(canary.readAsStringSync(), 'protected');
      expect(
        (await store.open('/course/week1'))?.digest,
        originals.first.digest,
      );
    },
  );

  test(
    'save and rename cannot mutate the same directory concurrently',
    () async {
      final first = originals.first;
      final active = NoteFileGroupStore(
        root,
        afterStage: (stage) async {
          if (stage != .prepared) return;
          await expectLater(
            store.moveFolder('/course', '/renamed'),
            throwsA(isA<FileSystemException>()),
          );
        },
      );
      await active.commit(first.path, [
        (file: null, bytes: [6]),
      ], expected: first);
      expect((await store.open(first.path))?.version, 2);
    },
    timeout: const Timeout(Duration(seconds: 10)),
  );

  test('a changed projection stops a folder move', () async {
    final changed = File('${root.path}/course/week1.sbn2.0')
      ..writeAsStringSync('different');
    await expectLater(
      store.moveFolder('/course', '/renamed'),
      throwsA(isA<FileSystemException>()),
    );
    expect(changed.readAsStringSync(), 'different');
    expect(Directory('${root.path}/renamed').existsSync(), isFalse);
  });
}

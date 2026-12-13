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
  const name = '/folder/local';
  late Directory root;
  late NoteFileGroupStore files;
  late File database;
  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('saber-identity-test-');
    await FileManager.init(
      documentsDirectory: root.path,
      shouldWatchRootDirectory: false,
    );
    files = FileManager.noteGroups;
    database = noteIndexFile(files);
  });
  tearDown(() => root.delete(recursive: true));
  Future<NoteSnapshot> create(int value) async {
    final snapshot = await files.commit(name, [
      (file: null, bytes: [value]),
      (file: null, bytes: [1, 2, 3]),
    ], expected: null);
    await recordLocalSnapshot(database, snapshot);
    return snapshot;
  }

  for (final folder in [false, true]) {
    test(
      'explicit UI removal frees a name and keeps independent versions (folder=$folder)',
      () async {
        final original = await create(10);
        final first = await runNoteIndex(
          database,
          (index) => index.noteAt(localOnlyLibrary, name)!['id'],
        );
        if (folder) {
          await FileManager.deleteDirectory('/folder');
        } else {
          await FileManager.deleteFile('$name.sbn2');
        }
        expect(await files.open(name), isNull);
        expect(
          await runNoteIndex(
            database,
            (index) => index.queue(localOnlyLibrary).length,
          ),
          0,
        );
        final fresh = await create(12);
        expect(fresh.noteId, isNot(original.noteId));
        expect(fresh.version, 1);
        await files.verify(original);
        expect(await files.member(original, 0).readAsBytes(), [10]);
        await expectLater(
          files.commit(name, [
            (bytes: [19], file: null),
          ], expected: original),
          throwsStateError,
        );
        final index = NoteMetadataIndex(database);
        try {
          final latest = index.notes(localOnlyLibrary).single;
          expect(latest['id'], isNot(first));
          expect(latest['store_id'], fresh.noteId);
          expect(index.queue(localOnlyLibrary).single['note_id'], latest['id']);
        } finally {
          index.close();
        }
      },
    );
  }

  test('a stopped partial removal restores missing members without deleting survivors', () async {
    final original = await create(11);
    final body = File('${root.path}$name.sbn2');
    await expectLater(
      files.withUserRemoval(name, () async {
        await body.delete();
        throw StateError('stopped');
      }),
      throwsStateError,
    );
    await FileManager.noteGroups.recoverAll();
    final recovered = (await files.open(name))!;
    expect(recovered.noteId, original.noteId);
    await files.verifyInstalled(recovered);
    expect(await body.readAsBytes(), [11]);
  });

  test(
    'a crash after explicit removal replays only the index change',
    () async {
      final original = await create(13);
      final stopped = NoteFileGroupStore(
        root,
        onRetired: (path, id) async => throw StateError('stopped'),
      );
      await expectLater(
        stopped.withUserRemoval(name, () async {
          await File('${root.path}$name.sbn2').delete();
          await File('${root.path}$name.sbn2.0').delete();
        }),
        throwsStateError,
      );
      await FileManager.noteGroups.recoverAll();
      await FileManager.noteGroups.recoverAll();
      expect(await files.open(name), isNull);
      final fresh = await create(17);
      expect(fresh.noteId, isNot(original.noteId));
      await files.verify(original);
    },
  );

  test(
    'only the owning library is paused and an old lease cannot acknowledge',
    () async {
      final original = await create(9);
      const owner = (account: 'owner', library: 'drive-personal');
      const foreign = (account: 'other', library: 'drive-personal');
      final index = NoteMetadataIndex(database);
      try {
        final id = index.record(owner, original, now: 1, enqueueSource: true);
        index.record(foreign, original, now: 1, enqueueSource: true);
        final active = index.claim(owner, 9999)!;
        await File('${files.directory.path}/drive-owner')
            .writeAsString(owner.account);
        await FileManager.deleteFile('$name.sbn2');
        expect(index.queue(owner).single['conflict'], 1);
        expect(index.readNote(owner, id)?['source_issue'], 'local_removed');
        expect(index.checkpoint(active, {}, 10000), isFalse);
        expect(index.queue(foreign).single['conflict'], 0);
        expect(index.claim(foreign, 10000), isNotNull);
        await recordLocalSnapshot(database, original);
        expect(index.notes(localOnlyLibrary), isEmpty);
        expect(index.queue(localOnlyLibrary), isEmpty);
      } finally {
        index.close();
      }
    },
  );

  test(
    'a missing projection is never interpreted as an explicit user removal',
    () async {
      final original = await create(3);
      final file = File('${root.path}$name.sbn2');
      await file.rename('${file.path}.outside');
      await files.recoverAll();
      await expectLater(create(5), throwsStateError);
      await files.verify(original);
      expect(
        await runNoteIndex(
          database,
          (index) => index.queue(localOnlyLibrary).length,
        ),
        1,
      );
    },
  );

  test(
    'a legacy registration follows a single file move before its first edit',
    () async {
      final file = File('${root.path}$name.sbn');
      await file.parent.create(recursive: true);
      await file.writeAsBytes([12]);
      final id = await runNoteIndex(
        database,
        (index) => index.registerPath(localOnlyLibrary, name, 1),
      );
      await FileManager.moveFile('$name.sbn', '/folder/other.sbn');
      final index = NoteMetadataIndex(database);
      try {
        expect(index.noteAt(localOnlyLibrary, '/folder/other')?['id'], id);
        expect(index.noteAt(localOnlyLibrary, name), isNull);
        expect(index.queue(localOnlyLibrary), isEmpty);
      } finally {
        index.close();
      }
    },
  );
}

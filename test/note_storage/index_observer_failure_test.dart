import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/local_note_index.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:sqlite3/sqlite3.dart';

import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const path = '/course';
  late Directory root;
  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('saber-index-outage-');
    await FileManager.init(
      documentsDirectory: root.path,
      shouldWatchRootDirectory: false,
    );
  });
  tearDown(() async {
    FileManager.onDriveCommit = null;
    await root.delete(recursive: true);
  });
  Future<NoteSnapshot> write(int value, [NoteSnapshot? previous]) =>
      FileManager.commitLocalNote(path, [
        (file: null, bytes: [value]),
        (file: null, bytes: [9]),
      ], previous: previous);

  test(
    'newer database schema cannot turn a durable save into a stale editor',
    () async {
      final groups = FileManager.noteGroups;
      final db = noteIndexFile(groups);
      await db.parent.create(recursive: true);
      final next = sqlite3.open(db.path);
      next.execute('PRAGMA user_version = 99');
      next.close();

      final first = await write(1);
      final latest = await write(2, first);
      await FileManager.requestLocalSyncOnExit(path);
      await FileManager.reconcileLocalIndex();
      expect(latest.version, 2);
      expect(FileManager.hadIndexWarning, isTrue);
      await groups.verify(latest);
      expect(await groups.member(latest, 0).readAsBytes(), [2]);
      final held = sqlite3.open(db.path);
      expect(held.select('PRAGMA user_version').single.values.single, 99);
      held.close();

      // Simulate bringing back the compatible index in this temporary fixture.
      await db.rename('${db.path}.fixture');
      await FileManager.reconcileLocalIndex();
      final current = NoteMetadataIndex(db);
      try {
        expect(current.versionForStore(localOnlyLibrary, latest.noteId), 2);
      } finally {
        current.close();
      }
    },
  );

  test(
    'a library switch cannot receive a pending save from another root',
    () async {
      final first = FileManager.noteGroups;
      final other = await Directory.systemTemp.createTemp(
        'saber-other-library-',
      );
      addTearDown(() => other.delete(recursive: true));
      var observerCalls = 0;
      FileManager.onDriveCommit = (
        snapshot, {
        required created,
        required urgent,
      }) async => observerCalls++;
      final saving = write(1);
      FileManager.documentsDirectory = other.path;
      final snapshot = await saving;
      expect(observerCalls, 0);
      expect(FileManager.hadIndexWarning, isFalse);
      expect(noteIndexFile(FileManager.noteGroups).existsSync(), isFalse);
      expect(await FileManager.noteGroups.open(path), isNull);
      expect(await first.member(snapshot, 0).readAsBytes(), [1]);
      final index = NoteMetadataIndex(noteIndexFile(first));
      try {
        expect(index.versionForStore(localOnlyLibrary, snapshot.noteId), 1);
      } finally {
        index.close();
      }
    },
  );

  test(
    'a failed sync observer cannot lose a later local edit or block exit',
    () async {
      var calls = 0;
      FileManager.onDriveCommit =
          (snapshot, {required created, required urgent}) async {
            calls++;
            throw StateError('Simulated outbox conflict');
          };
      final first = await write(1);
      final latest = await write(2, first);
      await FileManager.requestLocalSyncOnExit(path);
      expect(calls, 3);
      expect(FileManager.hadIndexWarning, isTrue);
      final reopened = (await FileManager.noteGroups.open(path))!;
      expect(reopened.digest, latest.digest);
      expect(reopened.version, 2);
      expect(await FileManager.noteGroups.member(reopened, 0).readAsBytes(), [
        2,
      ]);
      final index = NoteMetadataIndex(noteIndexFile(FileManager.noteGroups));
      try {
        expect(index.versionForStore(localOnlyLibrary, reopened.noteId), 2);
      } finally {
        index.close();
      }
    },
  );
}

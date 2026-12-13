import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/nextcloud/saber_syncer.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';

import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  const backend = SaberSyncInterface();
  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('saber-boundaries-');
    await FileManager.init(
      documentsDirectory: root.path,
      shouldWatchRootDirectory: false,
    );
  });
  tearDown(() => root.delete(recursive: true));

  test(
    'private protocol files are absent from both UI and Nextcloud enumerations',
    () async {
      final dir = FileManager.noteGroups.directory;
      for (final name in [
        'index.sqlite',
        'downloads/restore.sba',
        'notes/journal.json',
        'blobs/summary',
        'staging/part',
        'snapshots/test.sbn2',
      ]) {
        File('${dir.path}/$name')
          ..createSync(recursive: true)
          ..writeAsStringSync('canary');
      }
      expect(
        await FileManager.getAllFiles(
          includeExtensions: true,
          includeAssets: true,
        ),
        isEmpty,
      );
      expect(await backend.findLocalChanges(), isEmpty);
    },
  );

  test('internal files cannot be uploaded, downloaded or remotely deleted through a queued item', () async {
    final file = File('${FileManager.noteGroups.directory.path}/index.sqlite')
      ..createSync(recursive: true)
      ..writeAsStringSync('protected');
    final entry = SaberSyncFile(
      localFile: file,
      remoteFile: null,
      remotePath: 'test.sbe',
    );
    await expectLater(
      backend.getSyncFileFromLocalFile(file),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      backend.readLocalFile(entry),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      backend.writeLocalFile(entry, Uint8List(0)),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      backend.downloadRemoteFile(entry),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      backend.uploadRemoteFile(entry, Uint8List(0)),
      throwsA(isA<FileSystemException>()),
    );
    expect(file.readAsStringSync(), 'protected');
  });

  test(
    'a Drive owner excludes Nextcloud from normal files in that same library',
    () async {
      final file = File('${root.path}/canary.sbn2')
        ..writeAsStringSync('protected');
      File('${FileManager.noteGroups.directory.path}/drive-owner')
        ..createSync(recursive: true)
        ..writeAsStringSync('fake');
      expect(FileManager.hasDriveOwner, isTrue);
      expect(await backend.findLocalChanges(), isEmpty);
      expect(await backend.findRemoteChanges(), isEmpty);
      await expectLater(
        backend.getSyncFileFromLocalFile(file),
        throwsA(isA<FileSystemException>()),
      );
      expect(file.readAsStringSync(), 'protected');
    },
  );

  test(
    'a legacy background worker must not replay a live local commit',
    () async {
      const path = '/writing';
      final original = await FileManager.noteGroups.commit(path, [
        (file: null, bytes: [1]),
      ], expected: null);
      final simulation = NoteFileGroupStore(
        root,
        afterStage: (stage) {
          if (stage == NoteCommitStage.prepared)
            throw StateError('pause before projection');
        },
      );
      await expectLater(
        simulation.commit(path, [
          (file: null, bytes: [2]),
        ], expected: original),
        throwsStateError,
      );
      final projected = File('${root.path}$path.sbn2');
      expect(await projected.readAsBytes(), [1]);
      await FileManager.init(
        documentsDirectory: root.path,
        recoverLocalGroups: false,
      );
      expect(await projected.readAsBytes(), [1]);
      final recovered = await FileManager.noteGroups.recoverAll();
      expect(recovered.single.version, 2);
      expect(await projected.readAsBytes(), [2]);
    },
  );

  test(
    'guard normalizes separators and protects private paths at any depth',
    () {
      for (final path in [
        '/${NoteFileGroupStore.storageName}/staging/file',
        'folder/${NoteFileGroupStore.storageName}/blob',
        r'\.SABER-LOCAL-VERSIONS\folder',
        '/notes/../.saber-local-versions/db',
      ]) {
        expect(FileManager.isNoteStorePath(path), isTrue);
      }
      expect(FileManager.isNoteStorePath('/folder/essay.sbn2'), isFalse);
      expect(
        FileManager.isNoteStorePath('/.saber-local-versions-example/note.sbn2'),
        isFalse,
      );
    },
  );
}

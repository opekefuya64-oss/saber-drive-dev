import 'dart:io';

import 'package:bson/bson.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_catalog.dart';
import 'package:saber/data/drive/drive_restore.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_source_archive.dart';
import 'package:saber/data/note_storage/note_sync_coordinator.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';
import 'package:saber/data/tools/stroke_properties.dart';

import '../utils/drive_fixture.dart';
import '../utils/simulated_drive.dart';
import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DriveFixture writer, reader;
  late SimDrive cloud;
  late Directory dir;
  late NoteSnapshot original;
  late String id;
  late NoteLibrary library;

  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    StrokeOptionsExtension.setDefaults();
  });
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('drive-reinstall-');
    writer = DriveFixture(Directory('${dir.path}/writer'));
    cloud = writer.server..pageLength = 1;
    original = await writer.save();
    await writer.drain();
    expect(writer.jobs, isEmpty);
    id = writer.noteId;
    reader = DriveFixture(Directory('${dir.path}/reader'), server: cloud)
      ..noteId = id;
    library = reader.library;
  });
  tearDown(() async {
    writer.dispose();
    reader.dispose();
    await dir.delete(recursive: true);
  });

  Future<int> refresh() => DriveCatalog(tree: reader.tree).refresh();
  DriveRestore restore() =>
      DriveRestore(tree: reader.tree, store: reader.store);
  File body() => File('${reader.root.path}${writer.path}.sbn2');
  void stillVirtual() {
    expect(reader.value('cloud_only'), 1);
    expect(reader.value('local_version'), 0);
    expect(reader.value('snapshot'), isNull);
    expect(reader.jobs, isEmpty);
    expect(body().existsSync(), isFalse);
  }

  test('empty device rebuilds, taps join, opens editable ink offline, then updates the original IDs', () async {
    File('${writer.root.path}/test-course.pdf').deleteSync();
    original = await writer.save(imageMiB: 1);
    expect(original.members.last.length, greaterThan(1000000));
    await writer.drain();
    final ids = [cloud.source.id, cloud.pdf.id];
    final reserved = cloud.reserved;
    expect(await refresh(), 1);
    reader.index.setPinned(library, id, pinned: true);
    reader.reopen();
    expect(await refresh(), 1);
    expect(reader.index.notes(library), hasLength(1));
    stillVirtual();
    expect(reader.value('path'), writer.path);
    expect(reader.value('source_version'), 2);
    expect(reader.value('pdf_version'), 2);
    expect(reader.value('keep_offline'), 1);
    expect(cloud.downloads, 0);
    expect(cloud.reserved, reserved);
    final progress = <RestoreStep>[];
    final first = DriveRestore(
      tree: reader.tree,
      store: reader.store,
      progress: (step, received, total) {
        expect(received, inInclusiveRange(0, total));
        progress.add(step);
      },
    ).open(id);
    expect(restore().open(id), same(first));
    final result = await first;
    expect(progress.toSet(), {
      RestoreStep.download,
      RestoreStep.verify,
      RestoreStep.install,
    });
    expect(result.digest, original.digest);
    expect(result.members, original.members);
    expect(result.version, 2);
    expect(cloud.downloads, 1);
    expect(reader.jobs, isEmpty);
    expect(reader.value('local_version'), 2);
    expect(reader.value('cloud_only'), 0);
    expect(reader.value('keep_offline'), 1);
    expect(reader.index.restores(library), isEmpty);
    final requests = cloud.requests;
    cloud.offline = true;
    reader.reopen();
    final offline = await restore().open(id);
    final editor = (await SnapshotDocument.open(reader.store, offline)).page(0);
    try {
      expect(editor.pages.single.strokes, isNotEmpty);
      expect(editor.readOnly, isFalse);
    } finally {
      editor.dispose();
    }
    expect(cloud.requests, requests);
    cloud.offline = false;
    await reader.save();
    expect(reader.noteId, id);
    await reader.drain();
    expect(reader.jobs, isEmpty);
    expect(reader.value('source_version'), 3);
    expect(reader.value('pdf_version'), 3);
    expect([cloud.source.id, cloud.pdf.id], ids);
    expect(cloud.managed, hasLength(2));
    expect(cloud.reserved, reserved);
  });

  test(
    'catalog is paged and source can recover even with no PDF tree',
    () async {
      writer.path = '/线性代数/第二讲';
      await writer.save();
      await writer.drain();
      cloud.files.values
              .singleWhere((f) => f.tags['saberPhase1'] == 'pdf')
              .trashed =
          true;
      expect(await refresh(), 2);
      expect(reader.value('pdf_version'), 0);
      expect((await restore().open(id)).digest, original.digest);
      expect(cloud.downloads, 1);
      expect(reader.jobs, isEmpty);
    },
  );

  test(
    'missing, trashed, changed and incomplete scans never erase a local copy',
    () async {
      await refresh();
      await restore().open(id);
      cloud.incomplete = true;
      await expectLater(refresh(), throwsA(isA<DriveFailure>()));
      expect(reader.value('source_issue'), isNull);
      cloud.incomplete = false;
      cloud.source.trashed = true;
      expect(await refresh(), 0);
      expect(reader.value('source_issue'), 'missing');
      cloud.source.trashed = false;
      cloud.source.version++;
      cloud.pdf.trashed = true;
      await refresh();
      expect(reader.value('source_issue'), 'changed');
      expect(reader.value('pdf_issue'), 'missing');
      expect((await restore().open(id)).digest, original.digest);
      expect(reader.value('local_version'), 1);
      expect(reader.jobs, isEmpty);
    },
  );

  test('stale virtual receipt is blocked until the newer managed generation is scanned', () async {
    await refresh();
    final latest = await writer.save();
    await writer.drain();
    await expectLater(restore().open(id), throwsA(isA<DriveFailure>()));
    stillVirtual();
    expect(cloud.downloads, 0);
    await refresh();
    expect(reader.value('source_version'), 2);
    expect((await restore().open(id)).digest, latest.digest);
  });

  test('catalog refuses duplicate IDs and untrusted remote names before materializing paths', () async {
    final s = cloud.source;
    final duplicate = SimFile(
      'copy',
      'copy.sba',
      s.parent,
      s.mime,
      s.tags,
      s.bytes,
    );
    cloud.files[duplicate.id] = duplicate;
    await expectLater(refresh(), throwsA(isA<DriveFailure>()));
    expect(reader.index.notes(library), isEmpty);
    duplicate.trashed = true;
    for (final name in [
      '../escape',
      '/root',
      'a\\b',
      '.saber-local-versions',
      'AUX',
      'con.sbn',
      'a:',
      'x.',
    ]) {
      s.name = '$name.sba';
      await expectLater(refresh(), throwsFormatException);
      expect(reader.index.notes(library), isEmpty);
    }
    expect(cloud.downloads, 0);
  });

  test('offline, corrupted media and cancellation allow retry without a partial note', () async {
    await refresh();
    cloud.offline = true;
    await expectLater(restore().open(id), throwsA(isA<DriveFailure>()));
    stillVirtual();
    cloud.offline = false;
    cloud.corruptDownload = true;
    await expectLater(restore().open(id), throwsA(isA<DriveFailure>()));
    stillVirtual();
    cloud.corruptDownload = false;
    var cancel = false;
    final request = DriveRestore(
      tree: reader.tree,
      store: reader.store,
      cancelled: () => cancel,
      progress: (step, done, _) {
        if (done > 0) cancel = true;
      },
    );
    await expectLater(request.open(id), throwsA(isA<DriveDownloadCancelled>()));
    stillVirtual();
    expect(reader.index.restores(library).single['last_error'], 'cancelled');
    expect(
      Directory('${reader.store.directory.path}/downloads').listSync(),
      isEmpty,
    );
    reader.reopen();
    expect((await restore().open(id)).digest, original.digest);
  });

  test('account loss and remote change during download both abort before publishing', () async {
    await refresh();
    cloud.duringDownload = () {
      reader.active = false;
    };
    await expectLater(restore().open(id), throwsA(isA<LostNoteSyncLease>()));
    reader.active = true;
    stillVirtual();
    cloud.duringDownload = () {
      cloud.source.version++;
    };
    await expectLater(restore().open(id), throwsA(isA<DriveFailure>()));
    stillVirtual();
    final another = (account: 'different', library: library.library);
    expect(reader.index.notes(another), isEmpty);
    expect(reader.index.restores(another), isEmpty);
  });

  test(
    'expired lease can be taken over but an obsolete owner cannot commit',
    () async {
      await refresh();
      final second = reader.open();
      try {
        final old = reader.index.beginRestore(library, id, 100);
        expect(
          () => second.beginRestore(library, id, 101),
          throwsA(isA<RestoreInProgress>()),
        );
        final later = 101 + NoteMetadataIndex.leaseTime.inMilliseconds;
        final current = second.beginRestore(library, id, later);
        expect(current.storeId, old.storeId);
        expect(current.ticket, isNot(old.ticket));
        expect(
          () => reader.index.renewRestore(old, later),
          throwsA(isA<RestoreInProgress>()),
        );
        reader.index.suspendRestore(old, 'cancelled');
        expect(second.restores(library).single['ticket'], current.ticket);
        second.suspendRestore(current, 'cancelled');
      } finally {
        second.close();
      }
      expect((await restore().open(id)).digest, original.digest);
    },
  );

  for (final suffix in ['', '.0', '.99']) {
    test('an existing local file ($suffix) is never replaced', () async {
      await refresh();
      final existing = File('${body().path}$suffix')
        ..createSync(recursive: true);
      existing.writeAsStringSync('protected');
      await expectLater(
        restore().open(id),
        throwsA(isA<FileSystemException>()),
      );
      expect(existing.readAsStringSync(), 'protected');
      expect(reader.value('cloud_only'), 1);
      expect(reader.jobs, isEmpty);
    });
  }

  test(
    'a directory link cannot route recovery outside the note root',
    () async {
      await refresh();
      final outside = Directory('${dir.path}/outside')..createSync();
      Link(body().parent.path).createSync(outside.path);
      await expectLater(
        restore().open(id),
        throwsA(isA<FileSystemException>()),
      );
      stillVirtual();
      expect(outside.listSync(), isEmpty);
    },
    skip: Platform.isWindows,
  );

  test('tampered archive with a matching transport checksum cannot pass the group digest', () async {
    final file = cloud.source;
    file.tags['saberGroup'] = sha256.convert([1, 2]).toString();
    cloud.pdf.trashed = true;
    await refresh();
    await expectLater(restore().open(id), throwsFormatException);
    stillVirtual();
  });

  for (final missing in [true, false]) {
    test(
      'valid ZIP and group hash still require actual assets and valid page references (missing=$missing)',
      () async {
        final body = writer.store.member(original, 0).readAsBytesSync();
        final json = BsonCodec.deserialize(BsonBinary.from(body));
        json['z'][0]['b']['pdfi'] = 42;
        final wrong = await writer.store.commit(writer.path, [
          (bytes: BsonCodec.serialize(json).byteList, file: null),
          if (!missing) (file: writer.store.member(original, 1), bytes: null),
        ], expected: original);
        final archive = File('${dir.path}/test.sba');
        await writeSnapshotSba(writer.store, wrong, archive);
        final file = cloud.source;
        file.bytes = archive.readAsBytesSync();
        file.tags['saberGroup'] = wrong.digest;
        file.tags['saberSha256'] = sha256.convert(file.bytes).toString();
        cloud.pdf.trashed = true;
        await refresh();
        await expectLater(restore().open(id), throwsFormatException);
        stillVirtual();
      },
    );
  }

  for (final stage in NoteCommitStage.values) {
    test(
      'restart after ${stage.name} replays the intended group and SQL exactly once',
      () async {
        await refresh();
        final faulty = NoteFileGroupStore(
          reader.root,
          afterStage: (s) {
            if (s == stage) throw StateError('interrupted');
          },
        );
        await expectLater(
          DriveRestore(tree: reader.tree, store: faulty).open(id),
          throwsStateError,
        );
        expect(reader.value('cloud_only'), 1);
        expect(reader.jobs, isEmpty);
        reader.reopen();
        cloud.offline = true;
        final before = cloud.requests;
        expect(await restore().recoverInstalled(), 1);
        reader.reopen();
        expect(await restore().recoverInstalled(), 0);
        expect((await restore().open(id)).digest, original.digest);
        expect(reader.value('local_version'), 1);
        expect(reader.index.restores(library), isEmpty);
        expect(reader.jobs, isEmpty);
        expect(cloud.requests, before);
        expect(cloud.downloads, 1);
      },
    );
  }

  for (final step in RestoreStep.values) {
    test(
      'restart at ${step.name} resumes without acknowledging an incomplete group',
      () async {
        await refresh();
        final faulty = DriveRestore(
          tree: reader.tree,
          store: reader.store,
          afterStep: (s) {
            if (s == step) throw StateError('interrupted');
          },
        );
        await expectLater(faulty.open(id), throwsStateError);
        reader.reopen();
        if (step.index < RestoreStep.installed.index) {
          stillVirtual();
          expect(await restore().recoverInstalled(), 0);
        } else {
          cloud.offline = true;
          expect(
            await restore().recoverInstalled(),
            step == .installed ? 1 : 0,
          );
        }
        expect((await restore().open(id)).digest, original.digest);
        expect(reader.index.restores(library), isEmpty);
        expect(reader.jobs, isEmpty);
      },
    );
  }
}

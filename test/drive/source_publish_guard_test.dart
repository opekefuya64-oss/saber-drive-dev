import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_catalog.dart';
import 'package:saber/data/drive/drive_restore.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_source_archive.dart';
import 'package:saber/data/note_storage/note_source_limits.dart';
import 'package:saber/data/tools/stroke_properties.dart';

import '../utils/drive_course.dart';
import '../utils/drive_fixture.dart';
import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupMockPathProvider();
  setupMockFlutterSecureStorage();
  FlavorConfig.setup();
  StrokeOptionsExtension.setDefaults();
  late Directory root;
  late DriveFixture f;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('saber-source-guard-');
    f = DriveFixture(Directory('${root.path}/main'));
  });

  tearDown(() async {
    f.dispose();
    await root.delete(recursive: true);
  });

  Future<NoteSnapshot> invalidPage({NoteSnapshot? prior}) async {
    final file = File('${root.path}/one-page.pdf');
    writeCoursePdf(file, 1);
    final editor = makeCourse(file, [1]); // Page two of a single page.
    try {
      final local = await commitCourse(
        f.store,
        editor,
        path: f.path,
        expected: prior,
      );
      await f.store.verify(local); // Valid hashes and a complete group.
      f.record(local);
      return local;
    } finally {
      editor.dispose();
    }
  }

  Future<void> checkFreshRestore(NoteSnapshot expected) async {
    final second = DriveFixture(
      Directory('${root.path}/reinstall'),
      server: f.server,
    );
    addTearDown(second.dispose);
    expect(await DriveCatalog(tree: second.tree).refresh(), 1);
    final restored = await DriveRestore(
      tree: second.tree,
      store: second.store,
    ).open(f.noteId);
    expect(restored.digest, expected.digest);
    await second.store.verifyInstalled(restored);
  }

  test(
    'a valid group with a missing PDF page cannot replace a recoverable source',
    () async {
      final first = await f.save();
      await f.drain();
      final oldId = f.server.source.id;
      final bytes = f.server.source.bytes.toList();
      final bad = await invalidPage(prior: first);
      expect(await f.run(), isTrue); // Source only.
      f.reopen();
      await checkFreshRestore(first);
      expect(f.server.source.id, oldId);
      expect(f.server.source.bytes, bytes);
      expect(f.server.sessions, 2);
      expect(f.server.commits, 2);
      expect(f.value('source_version'), 1);
      expect(f.value('local_version'), 2);
      expect((await f.store.open(f.path))!.digest, bad.digest);
      await f.store.verify(first);
      await f.store.verify(bad);
    },
  );

  test('the first invalid source never opens a media session', () async {
    final bad = await invalidPage();
    expect(await f.run(), isTrue);
    expect(f.server.sessions, 0);
    expect(f.server.managed, isEmpty);
    expect(f.value('source_version'), 0);
    expect(f.jobs.firstWhere((j) => j['output'] == 'source')['conflict'], 1);
    await f.store.verify(bad);
  });

  test(
    'a later correction restarts the network debounce after a long pause',
    () async {
      final bad = await invalidPage();
      await f.drain();
      f.now += 600000;
      f.index.requestLibraryNow(f.library, f.now);
      expect(await f.run(), isFalse);
      f.record(bad);
      expect(await f.run(), isFalse);
      await f.save(urgent: false);
      expect(f.index.nextWake(f.library), f.now + 6000);
      expect(f.jobs.map((j) => j['last_error']), everyElement(isNull));
      f.now += 5999;
      expect(await f.run(), isFalse);
      f.now++;
      await f.drain();
      expect(f.jobs, isEmpty);
      expect(f.server.commits, 2);
    },
  );

  test(
    'save arriving during validation retains its delay and reserved id',
    () async {
      await invalidPage();
      final stale = f.index.claim(f.library, f.now, output: NoteOutput.source)!;
      expect(
        f.index.checkpoint(stale, {
          'draft': true,
          'parent': 'previous-folder',
          'id': 'reserved',
        }, f.now),
        isTrue,
      );
      f.now += 2500;
      final corrected = await f.save(urgent: false);
      f.now += 1400;
      expect(f.index.rejectInvalidDraft(stale, f.now), isTrue);
      expect(f.index.rejectInvalidDraft(stale, f.now), isFalse);
      f.reopen();
      expect(
        f.index.claim(f.library, f.now, output: NoteOutput.source),
        isNull,
      );
      f.now += 4600;
      final next = f.index.claim(f.library, f.now, output: NoteOutput.source)!;
      expect(next.version, corrected.version);
      expect(next.operationId, isNot(stale.operationId));
      expect(next.checkpoint, {'id': 'reserved', 'draft': true});
      expect(f.index.rejectInvalidDraft(stale, f.now), isFalse);
    },
  );

  test('a late invalid result cannot release a lease after another worker takes it', () async {
    await invalidPage();
    final expired = f.index.claim(f.library, f.now, output: NoteOutput.source)!;
    expect(f.index.checkpoint(expired, {'draft': true}, f.now), isTrue);
    f.now += NoteMetadataIndex.leaseTime.inMilliseconds + 1;
    final active = f.index.claim(f.library, f.now, output: NoteOutput.source)!;
    expect(active.lease, isNot(expired.lease));
    expect(f.index.rejectInvalidDraft(expired, f.now), isFalse);
    expect(f.index.checkpoint(active, {'draft': true}, f.now), isTrue);
  });

  test(
    'an ambiguous upload never becomes a replaceable malformed draft',
    () async {
      await invalidPage();
      final claim = f.index.claim(f.library, f.now, output: NoteOutput.source)!;
      expect(
        f.index.checkpoint(claim, {
          'draft': true,
          'session': 'uncertain',
          'finalSent': true,
        }, f.now),
        isTrue,
      );
      expect(f.index.rejectInvalidDraft(claim, f.now), isFalse);
      f.now += NoteMetadataIndex.leaseTime.inMilliseconds + 1;
      await f.run();
      await f.save();
      f.reopen();
      await f.drain();
      expect(f.value('source_version'), 0);
      expect(f.jobs.single['active'], 1);
      expect(f.jobs.single['wanted'], 2);
      expect(f.jobs.single['last_error'], 'format');
      expect(f.jobs.single['conflict'], 1);
      expect(f.server.managed.map((file) => file.tags['saberPhase1']), [
        'notePdf',
      ]);
    },
  );

  test(
    'a corrected save replaces only the rejected local drafts after restart',
    () async {
      final first = await f.save();
      await f.drain();
      final ids = [f.server.source.id, f.server.pdf.id];
      final requests = f.server.requests;
      await invalidPage(prior: first);
      await f.drain();
      expect(f.server.requests, requests);
      expect(f.jobs, hasLength(2));
      expect(f.jobs.map((j) => j['last_error']), everyElement('local_format'));
      expect(f.index.nextWake(f.library), isNull);
      f.reopen();
      final corrected = await f.save();
      expect(corrected.version, 3);
      f.reopen();
      await f.drain();
      expect(f.jobs, isEmpty);
      expect(f.server.sessions, 4);
      expect(f.server.commits, 4);
      expect([f.server.source.id, f.server.pdf.id], ids);
      expect(f.value('source_version'), 3);
      expect(f.value('pdf_version'), 3);
      await checkFreshRestore(corrected);
    },
  );

  test(
    'a malformed PDF attachment cannot become an editable cloud backup',
    () async {
      final file = File('${root.path}/damaged.pdf')
        ..writeAsStringSync('%PDF-1.7\ntruncated');
      final editor = makeCourse(file, [0]);
      addTearDown(editor.dispose);
      final local = await commitCourse(f.store, editor, path: f.path);
      f.record(local);
      expect(await f.run(), isTrue);
      expect(f.server.sessions, 0);
      expect(f.value('source_version'), 0);
      expect(
        f.jobs.firstWhere((j) => j['output'] == 'source')['last_error'],
        'local_format',
      );
      await f.store.verify(local);
    },
  );

  test(
    'legacy sessions outside the restore limit cannot send new bytes',
    () async {
      await f.save();
      final claim = f.index.claim(f.library, f.now, output: NoteOutput.source)!;
      expect(
        f.index.checkpoint(claim, {
          'size': maxSourceBytes + 1,
          'session': 'old',
          'finalSent': true,
        }, f.now),
        isTrue,
      );
      f.reopen();
      f.now += NoteMetadataIndex.leaseTime.inMilliseconds + 1;
      expect(await f.run(), isTrue);
      expect(f.server.requests, 0);
      expect(f.value('source_version'), 0);
      final stopped = f.jobs.firstWhere((j) => j['output'] == 'source');
      expect(stopped['last_error'], 'format');
      expect(stopped['conflict'], 1);
      expect(stopped['active'], 1);
    },
  );

  test(
    'a matching hash on an older staged SBA cannot skip the restore checks',
    () async {
      final bad = await invalidPage();
      final claim = f.index.claim(f.library, f.now, output: NoteOutput.source)!;
      final file = File(
        '${f.store.directory.path}/deliveries/${claim.operationId}.sba',
      );
      await file.parent.create(recursive: true);
      await writeSnapshotSba(f.store, bad, file);
      final hash = await DriveFingerprint.ofFile(file.path);
      expect(
        f.index.checkpoint(claim, {
          'size': hash.size,
          'sha256': hash.sha256Hex,
          'md5': hash.md5Hex,
        }, f.now),
        isTrue,
      );
      f.reopen();
      f.now += NoteMetadataIndex.leaseTime.inMilliseconds + 1;
      expect(await f.run(), isTrue);
      expect(f.server.sessions, 0);
      expect(f.value('source_version'), 0);
      expect(file.existsSync(), isTrue);
      expect(
        (await DriveFingerprint.ofFile(file.path)).sha256Hex,
        hash.sha256Hex,
      );
      await f.save();
      f.reopen();
      await f.drain();
      expect(
        f.server.managed.where(
          (item) => item.tags['saberPhase1'] == 'noteSource',
        ),
        isEmpty,
      );
      expect(f.jobs.single['conflict'], 1);
      expect(f.jobs.single['output'], 'source');
      expect(f.jobs.single['active'], 1);
      expect(f.jobs.single['wanted'], 2);
      expect(file.existsSync(), isTrue);
    },
  );
}

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/note_storage/local_note_index.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:sqlite3/sqlite3.dart';

const library = (account: 'test-account', library: 'study');
const other = (account: 'another-account', library: 'study');
const remote = (id: 'test-file-id', version: '2', revision: 'r2');

void main() {
  late Directory directory;
  late File database;
  late NoteMetadataIndex index;

  NoteSnapshot snapshot(int version, {String path = '/course'}) => NoteSnapshot(
    noteId: 'test-store-id',
    path: path,
    version: version,
    committedAt: version * 1000,
    members: [(digest: version.toString().padLeft(64, '0'), length: 1)],
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('saber-note-index-');
    database = File('${directory.path}/notes.sqlite');
    index = NoteMetadataIndex(database);
  });

  tearDown(() async {
    index.close();
    await directory.delete(recursive: true);
  });

  test(
    'editor reads touch only the matching local and owning records',
    () async {
      final saved = snapshot(1);
      const owner = (account: 'owner', library: 'drive-personal');
      const other = (account: 'other', library: 'drive-personal');
      final local = index.record(localOnlyLibrary, saved, now: 1);
      final linked = index.record(owner, saved, now: 1);
      final foreign = index.record(other, saved, now: 1);
      await File('${directory.path}/drive-owner').writeAsString('owner');
      await recordEditorAccess(database, saved.path, saved.noteId, 61);
      await recordEditorAccess(database, saved.path, saved.noteId, 5);
      await recordEditorAccess(database, saved.path, 'unrelated', 100);
      expect(index.readNote(localOnlyLibrary, local)?['accessed_at'], 61);
      expect(index.readNote(owner, linked)?['accessed_at'], 61);
      expect(index.readNote(other, foreign)?['accessed_at'], 1);
      expect(index.readNote(owner, linked)?['modified_at'], saved.committedAt);
      expect(index.readNote(owner, linked)?['local_version'], 1);
      expect(index.queue(owner), isEmpty);
    },
  );

  test('upgrade a populated v2 index without losing a pending generation', () {
    final id = index.record(
      library,
      snapshot(1),
      now: 100,
      enqueueSource: true,
    );
    index.setPinned(library, id, pinned: true);
    index.close();
    final previous = sqlite3.open(database.path);
    try {
      previous.execute('''
          DROP TABLE restores;
          ALTER TABLE notes DROP COLUMN source_issue;
          ALTER TABLE notes DROP COLUMN pdf_issue;
          PRAGMA user_version=2;
      ''');
    } finally {
      previous.close();
    }
    index = NoteMetadataIndex(database);
    expect(index.readNote(library, id)?['keep_offline'], 1);
    expect(index.readNote(library, id)?['source_issue'], isNull);
    expect(index.queue(library).single['wanted'], 1);
    expect(index.restores(library), isEmpty);
  });

  test(
    'register legacy without promoting it, then reconcile rename by stable id',
    () {
      final id = index.registerPath(library, '/course', 100);
      expect(index.readNote(library, id)?['local_version'], 0);
      expect(index.record(library, snapshot(1), now: 101), id);
      expect(
        index.record(library, snapshot(1, path: '/renamed'), now: 102),
        id,
      );
      expect(index.readNote(library, id)?['path'], '/renamed');
      expect(index.readNote(library, id)?['pdf_version'], 0);
      expect(index.claim(library, 100000), isNull);
    },
  );

  test('outbox survives reopening and debounces to a ceiling', () {
    final id = index.record(library, snapshot(1), now: 0, enqueueSource: true);
    for (var i = 1; i < 9; i++) {
      index.record(
        library,
        snapshot(i + 1),
        now: i * 3500,
        enqueueSource: true,
      );
    }
    index.close();
    index = NoteMetadataIndex(database);
    expect(index.nextWake(library), 30000);
    expect(index.claim(library, 29999), isNull);
    final claim = index.claim(library, 30000)!;
    expect(claim.key.noteId, id);
    expect(claim.version, 9);
  });

  test('late background yield cannot park an active foreground upload', () {
    index.record(library, snapshot(1), now: 0, enqueueReadingCopy: true);
    final background = index.claim(library, 6000, foreground: false)!;
    expect(index.checkpoint(background, {'id': 'reserved'}, 6050), isTrue);
    final now = 6050 + NoteMetadataIndex.leaseTime.inMilliseconds;
    final foreground = index.claim(library, now)!;
    expect(index.deferUntilForeground(background, now + 1), isFalse);
    expect(index.queue(library).single['last_error'], isNull);
    expect(index.deferUntilForeground(foreground, now + 2), isTrue);
    expect(index.nextWake(library, foreground: false), isNull);
    expect(index.claim(library, now + 3, foreground: false), isNull);
    final resumed = index.claim(library, now + 3)!;
    expect(resumed.operationId, background.operationId);
    expect(resumed.checkpoint['id'], 'reserved');
    expect(index.deferUntilForeground(foreground, now + 4), isFalse);
    expect(index.finish(resumed, remote, now + 5), isTrue);
    expect(index.queue(library), isEmpty);
  });

  test('expired worker lease continues the same uncertain operation', () {
    final id = index.record(library, snapshot(1), now: 0, enqueueSource: true);
    final first = index.claim(library, 6000)!;
    final worker = NoteMetadataIndex(database);
    addTearDown(worker.close);
    expect(worker.claim(library, 6000), isNull);
    expect(
      index.checkpoint(first, {'session': 'durable-test-session'}, 6100),
      isTrue,
    );
    final now = 6100 + NoteMetadataIndex.leaseTime.inMilliseconds;
    final recovered = worker.claim(library, now)!;
    expect(recovered.operationId, first.operationId);
    expect(recovered.checkpoint['session'], 'durable-test-session');
    expect(index.finish(first, remote, now), isFalse);
    expect(index.readNote(library, id)?['source_version'], 0);
    expect(worker.finish(recovered, remote, now + 1), isTrue);
    expect(index.readNote(library, id)?['source_version'], 1);
  });

  test('an old completion cannot acknowledge work edited during upload', () {
    final id = index.record(library, snapshot(1), now: 0, enqueueSource: true);
    final first = index.claim(library, 6000)!;
    index.record(library, snapshot(2), now: 7000, enqueueSource: true);
    expect(index.finish(first, remote, 8000), isTrue);
    expect(index.readNote(library, id)?['source_version'], 1);
    expect(index.readNote(library, id)?['local_version'], 2);
    expect(index.claim(library, 13000)?.version, 2);
  });

  test(
    'released drafts reuse only the reserved id and retain the new delay',
    () {
      final id = index.record(
        library,
        snapshot(1),
        now: 0,
        enqueueSource: true,
      );
      final first = index.claim(library, 6000)!;
      expect(
        index.checkpoint(first, {
          'draft': true,
          'id': 'reserved',
          'parent': 'first-folder',
        }, 6020),
        isTrue,
      );
      index.record(
        library,
        snapshot(2, path: '/renamed'),
        now: 6100,
        enqueueSource: true,
        delay: const Duration(minutes: 3),
      );
      expect(index.fail(first, 6200, error: 'network'), isTrue);
      index.close();
      index = NoteMetadataIndex(database);
      expect(index.claim(library, 8200), isNull);
      expect(index.nextWake(library), 186100);
      final draft = index.claim(library, 186100)!;
      expect(draft.key.noteId, id);
      expect(draft.version, 2);
      expect(draft.snapshot.path, '/renamed');
      expect(draft.operationId, isNot(first.operationId));
      expect(draft.checkpoint, {'draft': true, 'id': 'reserved'});
      expect(draft.attempts, 1);
      expect(index.finish(first, remote, 186101), isFalse);
      expect(index.readNote(library, id)?['source_version'], 0);
      expect(index.finish(draft, remote, 186102), isTrue);
      expect(index.readNote(library, id)?['source_version'], 2);
    },
  );

  test('a waiting draft does not block another due output', () {
    index.record(library, snapshot(1), now: 0, enqueueSource: true);
    final first = index.claim(library, 6000)!;
    expect(index.checkpoint(first, {'draft': true}, 6001), isTrue);
    expect(index.fail(first, 6100, error: 'network'), isTrue);
    index.record(
      library,
      snapshot(2),
      now: 6200,
      enqueueSource: true,
      delay: const Duration(minutes: 3),
    );
    index.record(library, snapshot(2), now: 6201, enqueueReadingCopy: true);
    final next = index.claim(library, 12201)!;
    expect(next.key.output, NoteOutput.pdf);
    expect(next.version, 2);
    expect(index.finish(next, remote, 12202), isTrue);
    expect(index.nextWake(library), 186200);
  });

  for (final extra in <Map<String, dynamic>>[
    {'session': 'uncertain'},
    {'finalSent': true},
    {'metadataOnly': true},
    {'sha256': 'completed-bytes'},
    {'future-field': 1},
    {'draft': false},
  ]) {
    test('never retarget a checkpoint with ${extra.keys.single}', () {
      index.record(library, snapshot(1), now: 0, enqueueSource: true);
      final first = index.claim(library, 6000)!;
      final prior = {'draft': true, 'id': 'reserved', ...extra};
      expect(index.checkpoint(first, prior, 6001), isTrue);
      expect(index.fail(first, 6002, error: 'network'), isTrue);
      index.record(library, snapshot(2), now: 6050, enqueueSource: true);
      final after = index.claim(library, 30000)!;
      expect(after.version, 1);
      expect(after.operationId, first.operationId);
      expect(after.checkpoint, prior);
    });
  }

  test('lease expiry by itself cannot replace a prior draft', () {
    index.record(library, snapshot(1), now: 0, enqueueSource: true);
    final first = index.claim(library, 6000)!;
    expect(index.checkpoint(first, {'draft': true}, 6001), isTrue);
    expect(index.fail(first, 6002, error: 'network'), isTrue);
    final active = index.claim(library, 8002)!;
    index.record(library, snapshot(2), now: 8100, enqueueSource: true);
    final current = index.claim(
      library,
      8002 + NoteMetadataIndex.leaseTime.inMilliseconds,
    )!;
    expect(current.version, 1);
    expect(current.operationId, active.operationId);
    expect(current.lease, isNot(active.lease));
  });

  test('account data is partitioned and retry backoff survives restart', () {
    index.record(library, snapshot(1), now: 0, enqueueSource: true);
    final first = index.claim(library, 6000)!;
    expect(index.claim(other, 6000), isNull);
    expect(index.fail(first, 6000), isTrue);
    index.close();
    index = NoteMetadataIndex(database);
    expect(index.claim(library, 7999), isNull);
    final next = index.claim(library, 8000)!;
    expect(next.operationId, first.operationId);
    expect(index.fail(next, 8001, conflict: true), isTrue);
    expect(index.nextWake(library), isNull);
  });

  test(
    'repair an interrupted index commit from the published filesystem head',
    () async {
      final store = NoteFileGroupStore(directory);
      final published = await store.commit('/course', [
        (file: null, bytes: [8]),
      ], expected: null);
      // Reopen independently, as if the app ended before indexing the file commit.
      await rebuildLocalIndex(NoteFileGroupStore(directory), ['/course']);
      final rebuilt = NoteMetadataIndex(noteIndexFile(store));
      addTearDown(rebuilt.close);
      final id = rebuilt.registerPath(localOnlyLibrary, '/course', 0);
      expect(
        rebuilt.readNote(localOnlyLibrary, id)?['local_version'],
        published.version,
      );
      expect(
        rebuilt.claim(other, DateTime.now().millisecondsSinceEpoch + 20000),
        isNull,
      );
      expect(
        rebuilt
            .claim(
              localOnlyLibrary,
              DateTime.now().millisecondsSinceEpoch + 20000,
            )
            ?.snapshot
            .digest,
        published.digest,
      );
    },
  );
}

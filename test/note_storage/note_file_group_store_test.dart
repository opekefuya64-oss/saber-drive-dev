import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';

void main() {
  const path = '/course/note';
  late Directory directory;
  late NoteFileGroupStore store;

  List<NotePart> group(int ink, List<int> attachments) => [
    (file: null, bytes: [ink]),
    for (final attachment in attachments) (file: null, bytes: [attachment]),
  ];

  File projection([String suffix = '']) =>
      File('${directory.path}$path.sbn2$suffix');

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('saber-note-group-');
    store = NoteFileGroupStore(directory);
  });

  tearDown(() => directory.delete(recursive: true));

  for (final fault in NoteCommitStage.values) {
    test('replay after interruption at ${fault.name}', () async {
      final old = await store.commit(path, group(1, [5, 6]), expected: null);
      final broken = NoteFileGroupStore(
        directory,
        afterStage: (stage) {
          if (stage == fault) throw StateError('injected interruption');
        },
      );
      await expectLater(
        broken.commit(path, group(2, [9]), expected: old),
        throwsStateError,
      );
      final recovered = await NoteFileGroupStore(directory).open(path);
      expect(recovered?.version, 2);
      expect(recovered?.noteId, old.noteId);
      expect(await projection().readAsBytes(), [2]);
      expect(await projection('.0').readAsBytes(), [9]);
      expect(projection('.1').existsSync(), isFalse);
      expect(await store.member(old, 2).readAsBytes(), [6]);
      await store.verify(recovered!);
      expect((await store.open(path))?.version, 2);
    });
  }

  test(
    'roll back partial projection if the candidate cannot be verified',
    () async {
      final old = await store.commit(path, group(1, [5]), expected: null);
      final broken = NoteFileGroupStore(
        directory,
        afterStage: (stage) {
          if (stage == .attachment) throw StateError('injected interruption');
        },
      );
      await expectLater(
        broken.commit(path, group(2, [9]), expected: old),
        throwsStateError,
      );
      expect(await projection('.0').readAsBytes(), [9]);
      final digest = sha256.convert([2]).toString();
      await File('${store.directory.path}/blobs/$digest').writeAsBytes([99]);
      final recovered = await store.open(path);
      expect(recovered?.version, old.version);
      expect(await projection().readAsBytes(), [1]);
      expect(await projection('.0').readAsBytes(), [5]);
    },
  );

  test('reject another editor holding a stale committed version', () async {
    final old = await store.commit(path, group(1, [5]), expected: null);
    final first = store.commit(path, group(2, [5]), expected: old);
    final stale = store.commit(path, group(3, [5]), expected: old);
    await expectLater(stale, throwsStateError);
    expect((await first).version, 2);
    expect(await projection().readAsBytes(), [2]);
  });

  test('keep external edits and prior immutable versions intact', () async {
    final old = await store.commit(path, group(1, [5]), expected: null);
    await projection('.0').writeAsBytes([7]);
    await expectLater(
      store.commit(path, group(2, [5]), expected: old),
      throwsA(isA<FileSystemException>()),
    );
    expect(await projection('.0').readAsBytes(), [7]);
    expect(await store.member(old, 1).readAsBytes(), [5]);
  });

  test(
    'register an existing group without modifying it and reuse attachment',
    () async {
      await projection().parent.create(recursive: true);
      await projection().writeAsBytes([1]);
      await projection('.0').writeAsBytes([5]);
      final modification = await projection('.0').lastModified();
      final old = (await store.open(path, adopt: true))!;
      final next = await store.commit(path, [
        (file: null, bytes: [2]),
        (file: store.member(old, 1), bytes: null),
      ], expected: old);
      expect(store.member(next, 1).path, store.member(old, 1).path);
      expect(await projection('.0').lastModified(), modification);
      expect(await store.member(old, 0).readAsBytes(), [1]);
    },
  );

  test(
    'a move keeps the note UUID, version and previous snapshot references',
    () async {
      const destination = '/another folder/moved';
      final old = await store.commit(path, group(1, [5]), expected: null);
      expect(await store.move(path, destination), isTrue);
      final next = (await store.open(destination))!;
      expect(next.noteId, old.noteId);
      expect(next.version, old.version);
      expect(next.digest, old.digest);
      expect(await store.open(path), isNull);
      expect(await store.member(old, 1).readAsBytes(), [5]);
      expect(await File('${directory.path}$destination.sbn2.0').readAsBytes(), [
        5,
      ]);
    },
  );
}

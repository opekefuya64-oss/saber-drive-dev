import 'dart:convert';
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

  for (final suffix in ['', '.0', '.1']) {
    test(
      'replay protects a foreign modification made after journal preparation ($suffix)',
      () async {
        final original = await store.commit(
          path,
          group(1, [3]),
          expected: null,
        );
        final interrupted = NoteFileGroupStore(
          directory,
          afterStage: (stage) {
            if (stage == .prepared) throw StateError('process exit');
          },
        );
        await expectLater(
          interrupted.commit(path, group(2, [4, 5]), expected: original),
          throwsStateError,
        );
        final target = projection(suffix);
        await target.writeAsBytes([0x55, 0x66], flush: true);
        final reopened = NoteFileGroupStore(directory);
        await expectLater(
          reopened.open(path),
          throwsA(isA<FileSystemException>()),
        );
        expect(await target.readAsBytes(), [0x55, 0x66]);
        if (suffix != '') expect(await projection().readAsBytes(), [1]);
        if (suffix != '.0') expect(await projection('.0').readAsBytes(), [3]);
        if (suffix != '.1') expect(projection('.1').existsSync(), isFalse);
        expect((await reopened.committedHeads().single).version, 1);
        await reopened.verify(original);
      },
    );
  }

  test('an externally replaced extra attachment cannot be retired', () async {
    final original = await store.commit(path, group(1, [3, 4]), expected: null);
    final changed = NoteFileGroupStore(
      directory,
      afterStage: (stage) async {
        if (stage == .prepared) await projection('.1').writeAsBytes([10]);
      },
    );
    await expectLater(
      changed.commit(path, group(2, [5]), expected: original),
      throwsA(isA<FileSystemException>()),
    );
    expect(await projection('.1').readAsBytes(), [10]);
    expect(await projection('.0').readAsBytes(), [3]);
    expect(await projection().readAsBytes(), [1]);
    expect((await store.committedHeads().single).version, 1);
  });

  test('reject path traversal and version gaps in a replay record', () async {
    final original = await store.commit(path, group(1, [3]), expected: null);
    final invalid = original.toJson()..['noteId'] = '../other';
    expect(() => NoteSnapshot.fromJson(invalid), throwsFormatException);
    final slot = await Directory('${store.directory.path}/notes').list().single;
    final pending = File('${slot.path}/pending.json');
    await pending.writeAsString(jsonEncode(original.toJson()..['version'] = 3));
    await expectLater(store.open(path), throwsStateError);
    expect(await projection().readAsBytes(), [1]);
  });

  test('startup recovers independent notes around a conflict', () async {
    final broken = NoteFileGroupStore(
      directory,
      afterStage: (stage) {
        if (stage == .prepared) throw StateError('process exit');
      },
    );
    for (final name in [path, '/other', '/third']) {
      await expectLater(
        broken.commit(name, group(9, [4]), expected: null),
        throwsStateError,
      );
    }
    await projection().parent.create(recursive: true);
    await projection().writeAsBytes([12]);
    final errors = <Object>[];
    final replayed = await store.recoverAll(
      onNoteError: (e, _) => errors.add(e),
    );
    expect(replayed.map((s) => s.path), unorderedEquals(['/other', '/third']));
    expect(errors.single, isA<FileSystemException>());
    expect(await projection().readAsBytes(), [12]);
    await expectLater(store.recoverAll(), throwsA(isA<FileSystemException>()));
  });

  test(
    'an external edit during interrupted move is kept at the source',
    () async {
      final first = await store.commit(path, group(1, [4]), expected: null);
      final broken = NoteFileGroupStore(
        directory,
        afterStage: (stage) {
          if (stage == .attachment) throw StateError('process exit');
        },
      );
      await expectLater(broken.move(path, '/new'), throwsStateError);
      await projection().writeAsBytes([12, 13]);
      await expectLater(
        store.recoverAll(),
        throwsA(isA<FileSystemException>()),
      );
      expect(await projection().readAsBytes(), [12, 13]);
      expect(await projection('.0').readAsBytes(), [4]);
      expect(await store.open('/new'), isNull);
      await store.verify(first);
    },
  );

  test(
    'misplaced head cannot substitute another path or enter the catalog',
    () async {
      final first = await store.commit(path, group(1, [5]), expected: null);
      final slot = await Directory('${store.directory.path}/notes')
          .list()
          .single;
      final other = await store.commit('/other', group(2, [4]), expected: null);
      await File('${slot.path}/head.json')
          .writeAsString(jsonEncode(other.toJson()));
      await expectLater(store.open(path), throwsFormatException);
      await expectLater(store.committedHeads().toList(), throwsFormatException);
      await expectLater(
        store.commit(path, group(3, [4]), expected: first),
        throwsFormatException,
      );
      expect(await projection().readAsBytes(), [1]);
      expect((await store.open('/other'))?.noteId, other.noteId);
    },
  );

  test(
    'same version cannot substitute different bytes or a different owner',
    () async {
      final first = await store.commit(path, group(1, [5]), expected: null);
      final other = await store.commit('/other', group(2, [4]), expected: null);
      for (final invalid in [
        first.toJson()..['members'] = other.toJson()['members'],
        first.toJson()..['enrolledAccount'] = 'f' * 64,
      ]) {
        await expectLater(
          store.commit(
            path,
            group(2, [5]),
            expected: NoteSnapshot.fromJson(invalid),
          ),
          throwsStateError,
        );
      }
      expect((await store.open(path))?.version, 1);
      expect(await projection().readAsBytes(), [1]);
    },
  );

  test(
    'large file copies preserve a short final block and share no mutable bytes',
    () async {
      final file = File('${directory.path}/input.pdf');
      final bytes = List<int>.generate(
        2 * 1024 * 1024 + 7,
        (i) => (i * 17) & 255,
      );
      final expected = sha256.convert(bytes).toString();
      await file.writeAsBytes(bytes, flush: true);
      final snapshot = await store.commit(path, [
        (file: null, bytes: [1]),
        (file: file, bytes: null),
      ], expected: null);
      expect(snapshot.members[1].digest, expected);
      await file.writeAsBytes([0]);
      expect(
        (await sha256.bind(projection('.0').openRead()).first).toString(),
        expected,
      );
      await projection('.0').writeAsBytes([2]);
      await store.verify(snapshot);
      expect(await store.member(snapshot, 1).length(), bytes.length);
      expect(
        await Directory('${store.directory.path}/staging').list().isEmpty,
        isTrue,
      );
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
      final modification = projection('.0').lastModifiedSync();
      final old = (await store.open(path, adopt: true))!;
      final next = await store.commit(path, [
        (file: null, bytes: [2]),
        (file: store.member(old, 1), bytes: null),
      ], expected: old);
      expect(store.member(next, 1).path, store.member(old, 1).path);
      expect(projection('.0').lastModifiedSync(), modification);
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

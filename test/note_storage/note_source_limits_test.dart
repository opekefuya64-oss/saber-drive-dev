import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_source_archive.dart';
import 'package:saber/data/note_storage/note_source_limits.dart';
import 'package:saber/data/note_storage/note_source_reader.dart';

void main() {
  SnapshotPart part(int bytes) => (digest: '0' * 64, length: bytes);

  test('both ends bound archive bytes, decoded bytes and the BSON body', () {
    expect(() => checkSourceLength(maxSourceBytes), returnsNormally);
    expect(() => checkSourceLength(maxSourceBytes + 1), throwsFormatException);
    expect(() => checkSourceLength(21), throwsFormatException);
    expect(
      () => checkSourceMembers([part(maxSourceBodyBytes)]),
      returnsNormally,
    );
    expect(
      () => checkSourceMembers([part(maxSourceBodyBytes + 1)]),
      throwsFormatException,
    );
    expect(
      () => checkSourceMembers([
        part(maxCompressedBodyBytes),
        part(maxSourceBytes - maxCompressedBodyBytes + 1),
      ]),
      throwsFormatException,
    );
    expect(
      () => checkSourceMembers([part(512), part(0)]),
      throwsFormatException,
    );
  });

  test('member counts fit the numeric attachment namespace', () {
    expect(() => checkSourceMembers([]), throwsFormatException);
    expect(
      () => checkSourceMembers(List.filled(8192, part(1))),
      returnsNormally,
    );
    expect(sourceMemberName(8191), 'main.sbn2.8190');
    expect(
      () => checkSourceMembers(List.filled(8193, part(1))),
      throwsFormatException,
    );
  });

  test(
    'ZIP overhead counts even if expanded members fit the restore limit',
    () {
      const body = maxCompressedBodyBytes + 1;
      // Two local headers, two central records, two copies of each filename,
      // and the end-of-central-directory record. Neither entry is compressed.
      const minimum = 2 * (30 + 46) + 2 * (9 + 11) + 22;
      const attachment = maxSourceBytes - body - minimum;
      expect(
        () => checkSourceMembers([part(body), part(attachment)]),
        returnsNormally,
      );
      expect(
        () => checkSourceMembers([part(body), part(attachment + 1)]),
        throwsFormatException,
      );
    },
  );

  test('reject oversized metadata before opening any file or creating a destination', () async {
    final root = await Directory.systemTemp.createTemp('saber-over-limit-');
    addTearDown(() => root.delete(recursive: true));
    final synthetic = NoteSnapshot(
      noteId: 'sample',
      path: '/test',
      version: 1,
      committedAt: 1,
      members: [part(20), part(maxSourceBytes - 20)],
    );
    await expectLater(
      writeSnapshotSba(
        NoteFileGroupStore(root),
        synthetic,
        File('${root.path}/output.sba'),
      ),
      throwsFormatException,
    );
    expect(root.listSync(), isEmpty);
  });

  test(
    'actual stored ZIP header lengths and restored member bytes agree',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'saber-limit-roundtrip-',
      );
      addTearDown(() => root.delete(recursive: true));
      final store = NoteFileGroupStore(root);
      final body = Uint8List(maxCompressedBodyBytes + 1)..last = 9;
      final asset = Uint8List(257)..last = 8;
      final snapshot = await store.commit('/test', [
        (bytes: body, file: null),
        (bytes: asset, file: null),
      ], expected: null);
      final file = File('${root.path}/source.sba');
      await writeSnapshotSba(store, snapshot, file);
      expect(file.lengthSync(), body.length + asset.length + 214);
      final parts = await readSnapshotSba(
        file,
        root,
        expectedDigest: snapshot.digest,
      );
      expect(parts.map((file) => file.lengthSync()), [
        body.length,
        asset.length,
      ]);
      expect(parts[0].readAsBytesSync().last, 9);
      expect(parts[1].readAsBytesSync().last, 8);
    },
  );
}

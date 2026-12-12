import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_source_reader.dart';

void main() {
  late Directory root;
  late File input;
  final content = Uint8List.fromList([1, 2, 3, 4, 5, 6]);
  final part = (
    digest: sha256.convert(content).toString(),
    length: content.length,
  );
  final digest = NoteSnapshot.groupDigest([part]);
  setUp(() async {
    root = await Directory.systemTemp.createTemp('source-reader-');
    input = File('${root.path}/source.sba');
  });
  tearDown(() => root.delete(recursive: true));
  Uint8List zip(List<String> names) {
    final archive = Archive();
    for (final name in names) {
      archive.addFile(
        ArchiveFile(name, content.length, content)
          ..compression = CompressionType.none,
      );
    }
    return ZipEncoder().encodeBytes(archive);
  }

  Future<List<File>> read(Uint8List bytes, {String? expected}) {
    input.writeAsBytesSync(bytes);
    return readSnapshotSba(input, root, expectedDigest: expected ?? digest);
  }

  test(
    'ordinary stored member is extracted only to an internal numbered file',
    () async {
      final members = await read(zip(['main.sbn2']));
      expect(members.single.readAsBytesSync(), content);
      expect(members.single.uri.pathSegments.last, 'part-0');
    },
  );
  for (final bad in [
    '../bad',
    'main.sbn2/..',
    'main.sbn2.0',
    'main.sbn2.00',
    'other.sbn2',
    'C:/tmp',
    '/main.sbn2',
  ]) {
    test('refuse an unsupported entry name or missing body ($bad)', () async {
      await expectLater(read(zip([bad])), throwsFormatException);
      expect(root.listSync(), hasLength(1));
    });
  }
  test(
    'non-contiguous and duplicated attachment indices fail before extraction',
    () async {
      final expected = NoteSnapshot.groupDigest([part, part, part]);
      await expectLater(
        read(zip(['main.sbn2', 'main.sbn2.1'])),
        throwsFormatException,
      );
      final bytes = zip(['main.sbn2', 'main.sbn2.0', 'main.sbn2.1']);
      // Corrupt both the local and directory names with an identical index.
      const old = 'main.sbn2.1';
      for (int i = 0; i + old.length <= bytes.length; i++) {
        if (String.fromCharCodes(bytes, i, i + old.length) == old)
          bytes[i + old.length - 1] = 48;
      }
      await expectLater(read(bytes, expected: expected), throwsFormatException);
      expect(root.listSync(), hasLength(1));
    },
  );
  test('mismatched local header, link type, encryption and oversized directories fail closed', () async {
    final bytes = zip(['main.sbn2']);
    final meta = ByteData.sublistView(bytes);
    final central = meta.getUint32(bytes.length - 6, Endian.little);
    final local = Uint8List.fromList(bytes);
    local[30] ^= 1;
    await expectLater(read(local), throwsFormatException);
    final link = Uint8List.fromList(bytes);
    ByteData.sublistView(link)
        .setUint32(central + 38, 0xa1ff0000, Endian.little);
    await expectLater(read(link), throwsFormatException);
    final encrypted = Uint8List.fromList(bytes);
    encrypted[6] |= 1;
    encrypted[central + 8] |= 1;
    await expectLater(read(encrypted), throwsFormatException);
    meta.setUint32(bytes.length - 10, 0xffffffff, Endian.little);
    await expectLater(read(bytes), throwsFormatException);
    expect(root.listSync(), hasLength(1));
  });
  test(
    'same-length corruption fails CRC even with a matching group hash',
    () async {
      final bytes = zip(['main.sbn2']);
      bytes[30 + 'main.sbn2'.length] ^= 1;
      final changed = Uint8List.fromList(content);
      changed[0] ^= 1;
      final modified = NoteSnapshot.groupDigest([
        (digest: sha256.convert(changed).toString(), length: changed.length),
      ]);
      await expectLater(read(bytes, expected: modified), throwsFormatException);
    },
  );
  test('existing staging paths are not followed or overwritten', () async {
    final previous = File('${root.path}/part-0')..writeAsStringSync('owner');
    await expectLater(
      read(zip(['main.sbn2'])),
      throwsA(isA<FileSystemException>()),
    );
    expect(previous.readAsStringSync(), 'owner');
  });
}

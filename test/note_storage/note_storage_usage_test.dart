import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_storage_usage.dart';

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('saber-usage-');
  });
  tearDown(() => root.delete(recursive: true));

  test('measures a library without opening notes or modifying files', () async {
    const hidden = NoteFileGroupStore.storageName;
    final sizes = {
      'one.sbn': 5,
      'one.sbn.p': 3,
      'sub/second.sbn2': 4,
      'sub/second.sbn2.0': 24,
      'sub/second.sbn2.12': 7,
      'sub/second.sbn2.p': 9,
      'sub/other.bin': 6,
      '$hidden/notes/key/head.json': 2,
      '$hidden/blobs/shared': 24,
      '$hidden/index.sqlite': 7,
      '$hidden/downloads/item/part-1': 8,
      '$hidden/deliveries/export.pdf': 5,
      '$hidden/staging/temp': 3,
      '$hidden/source-packages/item.sba': 4,
    };
    final times = <String, DateTime>{};
    for (final entry in sizes.entries) {
      final file = File('${root.path}/${entry.key}');
      await file.parent.create(recursive: true);
      await file.writeAsBytes(List.filled(entry.value, 41));
      times[p.normalize(file.path)] = file.lastModifiedSync();
    }
    final result = await NoteStorageUsage.measure(root);
    expect(result.notes, 2);
    expect(result.body, 9);
    expect(result.previews, 12);
    expect(result.attachments, 31);
    expect(result.blobs, 24);
    expect(result.metadata, 9);
    expect(result.working, 20);
    expect(result.other, 6);
    expect(result.total, sizes.values.reduce((a, b) => a + b));
    expect(result.skipped, 0);
    final actual = <String, DateTime>{};
    await for (final file in root.list(recursive: true)) {
      if (file is File)
        actual[p.normalize(file.path)] = file.lastModifiedSync();
    }
    expect(actual, times);
  });

  test(
    'does not create a database or root while counting an empty library',
    () async {
      final empty = Directory('${root.path}/missing');
      final result = await NoteStorageUsage.measure(empty);
      expect(result.total, 0);
      expect(empty.existsSync(), isFalse);
    },
  );

  test('ignores aliases and recursive symlinks', () async {
    final file = File('${root.path}/note.sbn2');
    await file.writeAsBytes([1, 2, 3]);
    await Link('${root.path}/alias.sbn2').create(file.path);
    await Link('${root.path}/loop').create(root.path);
    final result = await NoteStorageUsage.measure(root);
    expect(result.notes, 1);
    expect(result.total, 3);
    expect(result.skipped, 2);
  }, skip: Platform.isWindows);
}

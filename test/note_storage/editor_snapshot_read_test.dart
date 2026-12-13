import 'dart:io';

import 'package:bson/bson.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';

import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const path = '/lecture';
  late Directory root;
  late NoteFileGroupStore store;
  late NoteSnapshot head;

  List<int> note(int spacing) =>
      BsonCodec.serialize({'v': EditorCoreInfo.sbnVersion, 'l': spacing})
          .byteList;

  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('saber-editor-read-');
    await FileManager.init(
      documentsDirectory: root.path,
      shouldWatchRootDirectory: false,
    );
    store = FileManager.noteGroups;
    head = await store.commit(path, [
      (file: null, bytes: note(32)),
      (file: null, bytes: [1, 2, 3]),
    ], expected: null);
  });
  tearDown(() => root.delete(recursive: true));

  test('verified body and regular attachment can be opened', () async {
    final loaded = await EditorCoreInfo.loadFromFilePath(path);
    expect(loaded.readOnly, isFalse);
    expect(loaded.lineHeight, 32);
    expect(loaded.committedSnapshot?.digest, head.digest);
    loaded.dispose();
  });

  test('a substituted editable projection is protected without rewriting either copy', () async {
    final projected = File('${root.path}$path.sbn2');
    await projected.writeAsBytes(note(43), flush: true);
    final loaded = await EditorCoreInfo.loadFromFilePath(path);
    expect(loaded.readOnly, isTrue);
    loaded.dispose();
    expect(await projected.readAsBytes(), note(43));
    expect(await store.member(head, 0).readAsBytes(), note(32));
  });

  for (final fault in [
    'same-size body substitution',
    'missing attachment',
    'truncated attachment',
    'bad head',
  ]) {
    test('$fault does not open as a writable note', () async {
      final projection = File('${root.path}$path.sbn2');
      switch (fault) {
        case 'same-size body substitution':
          expect(note(42).length, note(32).length);
          await store.member(head, 0).writeAsBytes(note(42), flush: true);
        case 'missing attachment':
          await store.member(head, 1).delete();
        case 'truncated attachment':
          await store.member(head, 1).writeAsBytes([1]);
        case 'bad head':
          final slot = await Directory('${store.directory.path}/notes')
              .list()
              .single;
          await File('${slot.path}/head.json').writeAsString('{');
      }
      final loaded = await EditorCoreInfo.loadFromFilePath(path);
      expect(loaded.readOnly, isTrue);
      expect(loaded.committedSnapshot, isNull);
      expect(loaded.pages, isNotEmpty);
      loaded.dispose();
      expect(await projection.readAsBytes(), note(32));
      expect(await File('${projection.path}.0').readAsBytes(), [1, 2, 3]);
    });
  }
}

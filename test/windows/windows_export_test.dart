import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/data/drive/drive_demo.dart';
import 'package:saber/data/editor/windows_close_guard.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';
import 'package:saber/data/tools/stroke_properties.dart';
import 'package:saber/data/windows/windows_export.dart';
import 'package:saber/data/windows/windows_import.dart';

import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root, exports;
  late NoteFileGroupStore writer, reader;
  late NoteSnapshot example;
  setUpAll(() async {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    StrokeOptionsExtension.setDefaults();
    await pdfrxFlutterInitialize();
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('saber-win-');
    writer = NoteFileGroupStore(Directory(p.join(root.path, '课件 笔记')));
    reader = NoteFileGroupStore(Directory(p.join(root.path, '迁移目标')));
    exports = await Directory(p.join(root.path, '导出的文件')).create();
    example = await DriveDemo.write(writer);
  });
  tearDown(() => root.delete(recursive: true));

  Future<File> export({required bool pdf}) async =>
      (await WindowsExport().write(
        store: writer,
        versions: [example],
        folder: exports,
        pdf: pdf,
      )).single;

  Future<NoteSnapshot> restore(File input, {void Function()? check}) =>
      importWindowsArchive(
        archive: input,
        path: '/读书笔记',
        store: reader,
        check: check ?? () {},
        installed: (snapshot) => reader.verifyInstalled(snapshot),
      );

  test(
    'searchable PDF under a Chinese path without replacing a previous export',
    () async {
      final reserved = File(p.join(exports.path, 'Linear algebra.pdf'));
      await reserved.writeAsString('preserve this file');
      final pdf = await export(pdf: true);
      expect(p.basename(pdf.path), 'Linear algebra (2).pdf');
      expect(await reserved.readAsString(), 'preserve this file');
      final doc = await PdfDocument.openFile(pdf.path);
      try {
        expect(doc.pages, hasLength(1));
        expect(
          (await doc.pages.first.loadText())!.fullText,
          contains('Linear algebra'),
        );
      } finally {
        await doc.dispose();
      }
      expect(exports.listSync(), hasLength(2));
      await writer.verifyInstalled(example);
    },
  );

  test(
    'a local archive restores all ink without binding it to an account',
    () async {
      final archive = await export(pdf: false);
      final installed = await restore(archive);
      expect(installed.digest, example.digest);
      expect(installed.enrolledAccount, isNull);
      expect(installed.noteId, isNot(example.noteId));
      final page = (await SnapshotDocument.open(reader, installed)).page(0);
      try {
        expect(page.pages.single.strokes, hasLength(12));
        expect(page.pages.single.backgroundImage, isNotNull);
      } finally {
        page.dispose();
      }
      await expectLater(restore(archive), throwsA(anything));
      await reader.verifyInstalled(installed);
      await writer.verifyInstalled(example);
      expect(archive.existsSync(), isTrue);
    },
  );

  test('handles an original Saber main.sbn2 archive', () async {
    final parts = await SnapshotDocument.open(writer, example);
    final page = parts.page(0);
    final archive = File(p.join(exports.path, 'original.sba'));
    try {
      await archive.writeAsBytes(await page.saveToSba(currentPageIndex: 0));
      final installed = await restore(archive);
      expect(installed.members, hasLength(2));
    } finally {
      page.dispose();
    }
  });

  test(
    'damaged or interrupted archives never expose an incomplete note',
    () async {
      final archive = await export(pdf: false);
      var calls = 0;
      await expectLater(
        restore(
          archive,
          check: () {
            if (++calls == 3) throw StateError('library changed');
          },
        ),
        throwsStateError,
      );
      expect(await reader.open('/读书笔记'), isNull);
      final bytes = await archive.readAsBytes();
      bytes[bytes.length ~/ 2] ^= 1;
      await archive.writeAsBytes(bytes);
      await expectLater(restore(archive), throwsA(anything));
      expect(await reader.open('/读书笔记'), isNull);
      expect(
        Directory(p.join(reader.directory.path, 'downloads')).listSync(),
        isEmpty,
      );
    },
  );

  test('rejects export into the live note tree', () async {
    await expectLater(
      WindowsExport().write(
        store: writer,
        versions: [example],
        folder: writer.directory,
        pdf: true,
      ),
      throwsA(isA<ExportInsideLibrary>()),
    );
  });

  test(
    'close waits for a running export and reports a cancelled write',
    () async {
      final guard = WindowsCloseGuard();
      var closed = false;
      final gate = Completer<void>();
      final writing = guard.protect(() => gate.future);
      final closing = guard.request(() async {
        closed = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      gate.completeError(const FileSystemException());
      await expectLater(writing, throwsA(isA<FileSystemException>()));
      expect(await closing, isFalse);
      expect(closed, isFalse);
      expect(
        await guard.request(() async {
          closed = true;
        }),
        isTrue,
      );
    },
  );
}

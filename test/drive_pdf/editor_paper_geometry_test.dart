import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/components/canvas/image/editor_image.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/editor/page.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/tools/stroke_properties.dart';
import 'package:saber/pages/editor/editor.dart';

import '../utils/drive_course.dart';
import '../utils/test_mock_channel_handlers.dart';

class _Import extends EditorState {
  var saves = 0;

  @override
  void autosaveAfterDelay() => saves++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late File source;
  setUpAll(() async {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    StrokeOptionsExtension.setDefaults();
    await pdfrxFlutterInitialize();
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('saber-pdf-pages-');
    source = File('${root.path}/mixed.pdf');
    writeCoursePdf(source, 4);
  });
  tearDown(() => root.delete(recursive: true));

  void release(EditorCoreInfo book) {
    addTearDown(() async {
      book.dispose();
      await book.assetCache.pdfDocumentCache.released;
    });
  }

  _Import editor() {
    final book = EditorCoreInfo(filePath: '/book')..pages.add(EditorPage());
    final e = _Import()..coreInfo = book;
    addTearDown(e.filenameTextEditingController.dispose);
    release(book);
    return e;
  }

  test(
    'import measures each crop and rotation before recording editor sizes',
    () async {
      final e = editor();
      expect(await e.importPdfFromFilePath(source.path), isTrue);
      expect(e.saves, 1);
      expect(e.coreInfo.pages, hasLength(5));
      for (var i = 0; i < 4; i++) {
        final page = e.coreInfo.pages[i];
        final image = page.backgroundImage! as PdfEditorImage;
        final expected = i.isEven ? const Size(440, 300) : const Size(300, 440);
        expect(image.pdfPage, i);
        expect(image.naturalSize, expected, reason: 'PDF page ${i + 1}');
        expect(page.size.aspectRatio, closeTo(expected.aspectRatio, .00001));
      }
    },
  );

  test('different crop on page three is not inherited from page one', () async {
    const crop = '/CropBox [35 45 475 345]';
    const changed = '/CropBox [35 45 335 255]';
    final bytes = await source.readAsString();
    final third = bytes.indexOf(
      crop,
      bytes.indexOf(crop, bytes.indexOf(crop) + 1) + 1,
    );
    expect(third, isPositive);
    expect(crop.length, changed.length);
    await source.writeAsString(bytes.replaceFirst(crop, changed, third));
    final e = editor();
    expect(await e.importPdfFromFilePath(source.path), isTrue);
    final page = e.coreInfo.pages[2];
    expect(page.backgroundImage!.naturalSize, const Size(300, 210));
    expect(page.size.aspectRatio, closeTo(300 / 210, .00001));
  });

  test(
    'a restored note beginning on PDF page four completes its first load',
    () async {
      final book = makeCourse(source, [3, 0, 0, 1, null, 2, 3]);
      release(book);
      final first = book.pages.first.backgroundImage! as PdfEditorImage;
      final same = book.pages[6].backgroundImage! as PdfEditorImage;
      await Future.wait([first.firstLoad(), same.firstLoad()])
          .timeout(const Duration(seconds: 3));
      final doc = await book.assetCache.pdfDocumentCache.load(source.path);
      expect(doc.pages[3].isLoaded, isTrue);
      expect(doc.pages[3].size, const Size(300, 440));
      expect(doc.pages[3].rotation.index, 3);
    },
  );

  test(
    'large handouts load only requested pages before an explicit full import',
    () async {
      writeCoursePdf(source, 300);
      final e = editor();
      final cache = e.coreInfo.assetCache.pdfDocumentCache;
      final last = await cache.load(source.path, pageIndex: 299);
      expect(last.pages, hasLength(300));
      expect(last.pages.where((p) => p.isLoaded).map((p) => p.pageNumber), [
        1,
        300,
      ]);
      expect(last.pages.last.size, const Size(300, 440));
      final pages = await Future.wait([
        for (final i in [1, 2, 1, 2, 299])
          cache.load(source.path, pageIndex: i),
      ]);
      for (final doc in pages) {
        expect(identical(doc, last), isTrue);
      }
      expect(last.pages.where((p) => p.isLoaded).map((p) => p.pageNumber), [
        1,
        2,
        3,
        300,
      ]);
      expect(await e.importPdfFromFilePath(source.path), isTrue);
      expect(e.coreInfo.pages, hasLength(301));
      expect(last.pages.every((p) => p.isLoaded), isTrue);
      for (final (i, page) in e.coreInfo.pages.take(300).indexed) {
        expect(
          page.backgroundImage!.naturalSize,
          i.isEven ? const Size(440, 300) : const Size(300, 440),
        );
      }
    },
  );

  test('inline attachment measures only the requested sheet', () async {
    final cache = editor().coreInfo.assetCache.pdfDocumentCache;
    final doc = await cache.load(
      'inline.pdf',
      pdfBytes: await source.readAsBytes(),
      pageIndex: 1,
    );
    expect(doc.pages[1].size, const Size(300, 440));
    expect(doc.pages[1].rotation.index, 1);
    expect(doc.pages.map((p) => p.isLoaded), [true, true, false, false]);
  });

  test('a failed first open does not poison the cache', () async {
    final cache = editor().coreInfo.assetCache.pdfDocumentCache;
    final missing = File('${root.path}/recoverable.pdf');
    await expectLater(
      cache.load(missing.path, pageIndex: 1),
      throwsA(isA<PdfException>()),
    );
    await source.copy(missing.path);
    final doc = await cache.load(missing.path, pageIndex: 1);
    expect(doc.pages[1].size, const Size(300, 440));
  });

  test('the notebook can be closed while a later page is opening', () async {
    final book = makeCourse(source, [3, 1, 0]);
    final first = book.pages.first.backgroundImage! as PdfEditorImage;
    final loading = first.firstLoad();
    book.dispose();
    await loading.timeout(const Duration(seconds: 3));
    expect(book.assetCache.pdfDocumentCache.isDisposed, isTrue);
  });

  test(
    'switching notes during import cannot insert into the new notebook',
    () async {
      final e = editor();
      final old = e.coreInfo;
      final pending = e.importPdfFromFilePath(source.path);
      final next = EditorCoreInfo(filePath: '/next')..pages.add(EditorPage());
      addTearDown(next.dispose);
      e.coreInfo = next;
      expect(await pending, isFalse);
      expect(old.pages, hasLength(1));
      expect(next.pages, hasLength(1));
      expect(e.saves, 0);
    },
  );

  test(
    'legacy ink stays in its old frame without changing measured pages',
    () async {
      final book = makeCourse(source, [3, 0, 1]);
      release(book);
      final doc = await book.assetCache.pdfDocumentCache.load(source.path);
      final page = book.pages.lastWhere((p) => p.backgroundImage != null);
      final image = page.backgroundImage! as PdfEditorImage;
      expect(image.legacyFrame(doc), isNull);
      expect(
        (book.pages.first.backgroundImage! as PdfEditorImage).legacyFrame(doc),
        isNull,
      );
      image.naturalSize = doc.pages.first.size;
      final size = image.legacyFrame(doc)!;
      expect(
        size(const Size(880, 600), doc.pages[1], null),
        const Size(880, 600),
      );
      expect(
        size(const Size(8800, 6000), doc.pages[1], null).width,
        closeTo(440 * 300 / 72, .001),
      );
      expect(doc.pages[1].size, const Size(300, 440));
      expect(image.naturalSize, const Size(440, 300));
      image.naturalSize = const Size(999, 700);
      expect(image.legacyFrame(doc), isNull);
    },
  );
}

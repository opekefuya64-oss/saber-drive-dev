import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/data/drive_pdf/silent_pdf_export.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/editor/page.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/tools/stroke_properties.dart';

import '../utils/drive_course.dart';
import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late File source;
  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    StrokeOptionsExtension.setDefaults();
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('saber-paper-');
    source = File('${root.path}/handout.pdf');
    writeCoursePdf(source, 4);
  });
  tearDown(() => root.delete(recursive: true));

  Future<PdfDocument> render(EditorCoreInfo course) async {
    addTearDown(course.dispose);
    final store = NoteFileGroupStore(root);
    final committed = await commitCourse(store, course);
    final file = File('${root.path}/reading.pdf');
    await SilentPdfExport.write(
      store,
      committed,
      file,
      allowRasterization: false,
    );
    await store.verify(committed);
    final pdf = await PdfDocument.openFile(file.path);
    addTearDown(pdf.dispose);
    return pdf;
  }

  void expectSize(PdfPage page, double w, double h) {
    expect(page.width, closeTo(w, .01));
    expect(page.height, closeTo(h, .01));
  }

  Future<void> checkInk(PdfPage page) async {
    final bitmap = (await page.render(
      fullWidth: page.width * 2,
      fullHeight: page.height * 2,
      backgroundColor: 0xffffffff,
    ))!;
    try {
      List<int> bgr(double y) {
        final index =
            ((y * bitmap.height).floor() * bitmap.width +
                (.25 * bitmap.width).floor()) *
            4;
        return bitmap.pixels.sublist(index, index + 3);
      }

      expect(bgr(.15), [0, 0, 255]);
      final marker = bgr(.35);
      expect(marker[0], inInclusiveRange(130, 175));
      expect(marker[1], greaterThan(222));
      expect(marker[2], greaterThan(222));
    } finally {
      bitmap.dispose();
    }
  }

  test('inserted and trailing paper follow the rotated, cropped PDF at print scale', () async {
    final pdf = await render(makeCourse(source, [3, null, null, 1, null]));
    expect(pdf.pages, hasLength(5));
    for (final i in [0, 3]) {
      expectSize(pdf.pages[i], 300, 440);
      expect(pdf.pages[i].rotation.index, i == 0 ? 3 : 1);
    }
    for (final i in [1, 2, 4]) {
      expectSize(pdf.pages[i], 440, 300);
      await checkInk(pdf.pages[i]);
    }
  });

  test(
    'paper before the first PDF uses its area and keeps its own orientation',
    () async {
      final info = makeCourse(source, [null, null, 2, 0]);
      // This is the actual size created by Editor.insertPageAfter.
      info.pages.insert(1, EditorPage());
      final pdf = await render(info);
      expect(pdf.pages, hasLength(5));
      for (final i in [0, 2]) {
        expectSize(pdf.pages[i], 440, 300);
        await checkInk(pdf.pages[i]);
      }
      final scale = math.sqrt(440 * 300 / (1000 * 1400));
      expectSize(pdf.pages[1], 1000 * scale, 1400 * scale);
      expect(pdf.pages[3].rotation.index, 2);
      expect((await pdf.pages[4].loadText())!.fullText, contains('Topic 1'));
    },
  );

  test(
    'paper follows each physical crop even when saved natural size is stale',
    () async {
      const crop = '/CropBox [35 45 475 345]';
      const half = '/CropBox [35 45 255 195]';
      final content = await source.readAsString();
      final second = content.indexOf(crop, content.indexOf(crop) + crop.length);
      expect(second, isPositive);
      expect(crop.length, half.length);
      await source.writeAsString(content.replaceFirst(crop, half, second));
      final pdf = await render(makeCourse(source, [0, null, 1, null, 2]));
      expectSize(pdf.pages[0], 440, 300);
      expectSize(pdf.pages[1], 440, 300);
      expectSize(pdf.pages[2], 150, 220);
      expectSize(pdf.pages[3], 220, 150);
      expectSize(pdf.pages[4], 440, 300);
      await checkInk(pdf.pages[3]);
    },
  );

  test('standalone paper retains its original Saber units', () async {
    final info = makeCourse(source, [null, null]);
    final size = info.pages[0].size;
    final pdf = await render(info);
    expect(pdf.pages, hasLength(2));
    for (final page in pdf.pages) {
      expectSize(page, size.width, size.height);
      await checkInk(page);
    }
  });

  test('an explicit custom paper size in a handout stays untouched', () async {
    final info = makeCourse(source, [1, 0]);
    info.pages.insert(1, EditorPage(size: const Size(612, 792)));
    final pdf = await render(info);
    expect(pdf.pages, hasLength(3));
    expectSize(pdf.pages[1], 612, 792);
  });
}

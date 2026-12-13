// Linux Flutter probe. Only use with the output of phase6_chinese_course.py.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/data/drive_pdf/silent_pdf_export.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_source_archive.dart';
import 'package:saber/data/note_storage/note_source_reader.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';
import 'package:saber/data/tools/stroke_properties.dart';

import '../test/utils/drive_course.dart';
import '../test/utils/test_mock_channel_handlers.dart';

const _titles = ['向量加法', '向量的差', '数乘与方向', '正交投影'];
const _phrases = ['平行四边形法则', '从一个终点到另一个终点', '负数使向量反向', '沿垂线投到水平轴上'];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupMockPathProvider();
  setupMockFlutterSecureStorage();
  FlavorConfig.setup();
  StrokeOptionsExtension.setDefaults();
  const runs = <String, List<int?>>{
    'ordered': [0, 1, 2, 3],
    'repeated': [3, 0, 0, 1, null, 2, 3],
  };
  for (final entry in runs.entries) {
    test('Chinese content and independent ink, ${entry.key}', () async {
      final root = await Directory.systemTemp.createTemp('saber-zh-');
      addTearDown(() => root.delete(recursive: true));
      final folder = Platform.environment['SABER_ZH_PROBE']!;
      final input = await File('$folder/zh-original.pdf')
          .copy('${root.path}/fixture.pdf');
      final output = File('$folder/zh-${entry.key}.pdf');
      final source = File('$folder/zh-${entry.key}.sba');
      expect(source.existsSync(), isFalse, reason: 'Keep existing archives');
      expect(
        output.existsSync(),
        isFalse,
        reason: 'Use an empty output folder',
      );
      final store = NoteFileGroupStore(root);
      final order = entry.value;
      final info = makeCourse(input, order);
      addTearDown(info.dispose);
      if (entry.key == 'repeated') {
        // Same original twice in one import batch. Red only, then yellow only.
        info.pages[1].strokes.removeAt(0);
        info.pages[2].strokes.removeLast();
        // The same rotated original appears again after a paper sheet.
        info.pages[6].strokes.clear();
      }
      final note = await commitCourse(store, info);
      expect(note.members, hasLength(2));
      await input.delete();
      await File('${root.path}/course.sbn2.0').delete();
      // Exercise the same immutable source writer used by the Drive publisher.
      await writeSnapshotSba(store, note, source);
      final stage = await root.createTemp('independent-reader-');
      final parts = await readSnapshotSba(
        source,
        stage,
        expectedDigest: note.digest,
      );
      expect(parts, hasLength(2));
      final restored = await SnapshotDocument.read(parts);
      await restored.validateForRestore();
      expect(
        await parts.last.readAsBytes(),
        await File('$folder/zh-original.pdf').readAsBytes(),
      );
      stdout.writeln(
        'SBA ${entry.key}: ${await source.length()} bytes, group ${note.digest}',
      );
      expect(await SilentPdfExport.write(store, note, output), order.length);
      await store.verify(note);
      final original = await PdfDocument.openFile('$folder/zh-original.pdf');
      addTearDown(original.dispose);
      final pdf = await PdfDocument.openFile(output.path);
      try {
        expect(pdf.pages, hasLength(order.length));
        for (final (i, n) in order.indexed) {
          final page = pdf.pages[i];
          if (n == null) {
            // A landscape insert follows the neighboring physical crop.
            final paper = info.pages[i].size;
            expect(paper.width / paper.height, closeTo(440 / 300, .00001));
            expect(page.width, closeTo(440, .01));
            expect(page.height, closeTo(300, .01));
            continue;
          }
          final text = (await page.loadText())!.fullText;
          expect(text, contains('线性代数'));
          expect(text, contains(_titles[n]));
          expect(text, contains(_phrases[n]));
          expect(page.rotation.index, n);
          expect(page.width, closeTo(n.isEven ? 440 : 300, .1));
          expect(page.height, closeTo(n.isEven ? 300 : 440, .1));
          final image = await _render(page);
          try {
            List<int> sample(double y) {
              final offset =
                  ((y * image.height).round() * image.width +
                      (.533 * image.width).round()) *
                  4;
              return image.pixels.sublist(offset, offset + 3);
            }

            final red = sample(.15);
            final yellow = sample(.35);
            final repeated = entry.key == 'repeated';
            final base = await _render(original.pages[n]);
            try {
              _readPixels(base, image, '${entry.key} page=${i + 1}');
            } finally {
              base.dispose();
            }
            if (repeated && (i == 2 || i == 6)) {
              expect(red, [255, 255, 255]);
            } else {
              expect(red.first, lessThan(10));
              expect(red[1], lessThan(10));
              expect(red.last, greaterThan(245));
            }
            if (repeated && (i == 1 || i == 6)) {
              expect(yellow, [255, 255, 255]);
            } else {
              expect(yellow.first, inInclusiveRange(130, 175));
              expect(yellow[1], greaterThan(222));
              expect(yellow.last, greaterThan(222));
            }
          } finally {
            image.dispose();
          }
        }
      } finally {
        await pdf.dispose();
      }
    });
  }
}

Future<PdfImage> _render(PdfPage page) async => (await page.render(
  backgroundColor: 0xffffffff,
  fullWidth: page.width * 2,
  fullHeight: page.height * 2,
))!;

// Measure exactly the same screen regions as the independent reader checks.
void _readPixels(PdfImage base, PdfImage result, String label) {
  final w = base.width;
  final h = base.height;
  expect(result.width, w);
  expect(result.height, h);
  expect(w * h, 528000);
  final a = base.pixels;
  final b = result.pixels;
  final red = (.15 * h).round();
  final yellow = (.35 * h).round();
  final left = (.055 * w).floor();
  final right = (.60 * w).floor();
  var count = 0;
  var maximum = 0;
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      if (x >= left &&
          x < right &&
          ((y - red).abs() <= 13 || (y - yellow).abs() <= 26))
        continue;
      final offset = 4 * (w * y + x);
      var differs = false;
      for (var ch = 0; ch < 3; ch++) {
        final delta = (a[offset + ch] - b[offset + ch]).abs();
        if (delta > 0) differs = true;
        if (delta > maximum) maximum = delta;
      }
      if (differs) count++;
    }
  }
  stdout.writeln('PDFium $label outside=$count max=$maximum');
}

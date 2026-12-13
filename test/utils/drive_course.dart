import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:perfect_freehand/perfect_freehand.dart';
import 'package:saber/components/canvas/_circle_stroke.dart';
import 'package:saber/components/canvas/_rectangle_stroke.dart';
import 'package:saber/components/canvas/_stroke.dart';
import 'package:saber/components/canvas/image/editor_image.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/editor/page.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';

/// Deterministic, non-personal source. Pages share their actual Type 1 font,
/// have different rotations, non-zero crop origins, text and vector graphics.
/// Optional RGB scans allow measuring large, genuinely referenced resources.
void writeCoursePdf(File target, int count, {int imagesMiB = 0}) {
  final out = target.openSync(mode: FileMode.write);
  final offsets = <int>[0];
  void line(String s) => out.writeFromSync(ascii.encode('$s\n'));
  void start(int id) {
    assert(offsets.length == id);
    offsets.add(out.positionSync());
    line('$id 0 obj');
  }

  try {
    line('%PDF-1.7');
    start(1);
    line('<< /Type /Catalog /Pages 2 0 R >>\nendobj');
    start(2);
    final kids = List.generate(count, (i) => '${4 + 2 * i} 0 R').join(' ');
    line('<< /Type /Pages /Kids [$kids] /Count $count >>\nendobj');
    start(3);
    line('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj');
    final rows = imagesMiB * 1024 * 1024 ~/ (count * 3 * 1024);
    for (int i = 0; i < count; i++) {
      final page = 4 + 2 * i;
      final rotate = (i % 4) * 90;
      final image = rows == 0
          ? ''
          : '/XObject << /Img ${4 + 2 * count + i} 0 R >>';
      start(page);
      line(
        '<< /Type /Page /Parent 2 0 R /Rotate $rotate '
        '/MediaBox [0 0 520 380] /CropBox [35 45 475 345] '
        '/Resources << /Font << /F1 3 0 R >> $image >> /Contents ${page + 1} 0 R >>\nendobj',
      );
      start(page + 1);
      final stream =
          '${rows == 0 ? "" : "q 80 0 0 50 50 50 cm /Img Do Q\n"}'
          '0 0 1 rg 150 100 30 30 re f\n'
          '0 0 0 rg BT /F1 18 Tf 110 180 Td (Topic ${i + 1} vector text) Tj ET\n';
      line(
        '<< /Length ${stream.length} >>\nstream\n${stream}endstream\nendobj',
      );
    }
    if (rows > 0) {
      // Precompressed deterministic high-entropy scans. Dense scans are a
      // better traffic stress case than a repeating, tiny RGB pattern.
      final rng = Random(731);
      final scan = Uint8List.fromList(
        List.generate(3 * 1024 * rows, (_) => rng.nextInt(256)),
      );
      for (int i = 0; i < count; i++) {
        ByteData.sublistView(scan).setUint32(0, i);
        final payload = zlib.encode(scan);
        start(4 + 2 * count + i);
        line(
          '<< /Type /XObject /Subtype /Image /Width 1024 /Height $rows '
          '/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /FlateDecode '
          '/Length ${payload.length} >>\nstream',
        );
        out.writeFromSync(payload);
        line('\nendstream\nendobj');
      }
    }
    final xref = out.positionSync();
    line('xref\n0 ${offsets.length}\n0000000000 65535 f ');
    for (final offset in offsets.skip(1)) {
      line('${offset.toString().padLeft(10, "0")} 00000 n ');
    }
    line(
      'trailer\n<< /Size ${offsets.length} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF',
    );
    out.flushSync();
  } finally {
    out.closeSync();
  }
}

EditorCoreInfo makeCourse(File pdf, List<int?> order, {bool shapes = false}) {
  final info = EditorCoreInfo(filePath: '/course')..backgroundPattern = .lined;
  for (final (i, n) in order.indexed) {
    final natural = n == null || n.isEven
        ? const Size(440, 300)
        : const Size(300, 440);
    final size = EditorPage.normalizePageSize(natural.width, natural.height);
    final page = EditorPage(
      size: size,
      backgroundImage: n == null
          ? null
          : PdfEditorImage(
              id: info.nextImageId++,
              assetCache: info.assetCache,
              pdfBytes: null,
              pdfFile: pdf,
              pdfPage: n,
              pageIndex: i,
              pageSize: size,
              naturalSize: natural,
              onMoveImage: null,
              onDeleteImage: null,
              onMiscChange: null,
              newImage: false,
            ),
    );
    final w = size.width;
    final h = size.height;
    for (final highlight in [true, false]) {
      final y = h * (highlight ? .35 : .15);
      final stroke = Stroke(
        color: highlight ? const Color(0xffffff00) : const Color(0xffff0000),
        pressureEnabled: false,
        options: StrokeOptions(
          size: highlight ? 64 : 24,
          thinning: 0,
          streamline: 0,
        )..isComplete = true,
        pageIndex: i,
        page: page,
        toolId: highlight ? .highlighter : .ballpointPen,
      )..addPoints([Offset(w * .1, y), Offset(w * .3, y), Offset(w * .55, y)]);
      page.strokes.add(stroke);
    }
    if (shapes) {
      page.strokes.add(
        CircleStroke(
          color: Colors.green,
          pressureEnabled: false,
          options: StrokeOptions(size: 14),
          pageIndex: i,
          page: page,
          toolId: .shapePen,
          center: Offset(w * .8, h * .75),
          radius: 60,
        ),
      );
      page.strokes.add(
        RectangleStroke(
          color: Colors.purple,
          pressureEnabled: false,
          options: StrokeOptions(size: 14),
          pageIndex: i,
          page: page,
          toolId: .shapePen,
          rect: Rect.fromLTWH(w * .5, h * .7, 130, 80),
        ),
      );
    }
    info.pages.add(page);
  }
  info.pages.add(EditorPage());
  return info;
}

Future<NoteSnapshot> commitCourse(
  NoteFileGroupStore files,
  EditorCoreInfo info, {
  NoteSnapshot? expected,
  String path = '/course',
}) async {
  final (bytes, assets) = info.saveToBinary(currentPageIndex: 0);
  final snapshot = await files.commit(path, [
    (bytes: bytes, file: null),
    for (int i = 0; i < assets.length; i++) assets.source(i),
  ], expected: expected);
  assets.bindCommittedFiles(files, snapshot);
  return snapshot;
}

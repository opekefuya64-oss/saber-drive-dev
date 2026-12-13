import 'dart:io';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart' show Color, Offset, Size;
import 'package:path/path.dart' as p;
import 'package:pdf/pdf.dart' show PdfColor, PdfPageFormat;
import 'package:pdf/widgets.dart' as pw;
import 'package:pdfrx/pdfrx.dart';
import 'package:perfect_freehand/perfect_freehand.dart';
import 'package:saber/components/canvas/_stroke.dart';
import 'package:saber/components/canvas/image/editor_image.dart';
import 'package:saber/data/drive_pdf/silent_pdf_export.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/editor/page.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_source_archive.dart';
import 'package:saber/data/note_storage/note_source_reader.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';
import 'package:saber_file_digest/saber_file_digest.dart';
import 'package:uuid/uuid.dart';

/// Only app-generated inputs are used here. This verification works without
/// Google Play services and never opens the user's notebook or a network API.
abstract final class DriveDemo {
  static const path = '/Saber Demo/Linear algebra';
  static const _searchable = 'Linear algebra';
  static const _size = Size(500, 700);
  static Future<Uint8List> _handout() async {
    final doc = pw.Document();
    const ink = PdfColor.fromInt(0xff153455);
    const green = PdfColor.fromInt(0xff087b67);
    doc.addPage(
      pw.Page(
        pageFormat: PdfPageFormat(_size.width, _size.height, marginAll: 40),
        build: (_) => pw.Column(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            pw.Text(
              'SABER     /     STUDY SHEET                                      01',
              style: pw.TextStyle(
                color: green,
                fontSize: 10,
                font: pw.Font.courierBold(),
              ),
            ),
            pw.SizedBox(height: 24),
            pw.Text(
              _searchable,
              style: pw.TextStyle(
                color: ink,
                fontSize: 32,
                font: pw.Font.helveticaBold(),
              ),
            ),
            pw.SizedBox(height: 10),
            pw.Text(
              '2 x 2 matrices     /     The identity matrix',
              style: const pw.TextStyle(color: ink, fontSize: 14),
            ),
            pw.SizedBox(height: 18),
            pw.Container(height: 1, color: green),
            pw.SizedBox(height: 22),
            pw.Text(
              'Write a matrix A such that Av = v for every vector v.',
              style: const pw.TextStyle(color: ink, fontSize: 15),
            ),
            pw.SizedBox(height: 12),
            pw.Text(
              'Show your work below.',
              style: const pw.TextStyle(color: green, fontSize: 11),
            ),
            pw.SizedBox(height: 6),
            for (int i = 0; i < 10; i++)
              pw.Container(
                height: 36,
                decoration: const pw.BoxDecoration(
                  border: pw.Border(
                    bottom: pw.BorderSide(
                      color: PdfColor.fromInt(0xffdbe7eb),
                      width: .6,
                    ),
                  ),
                ),
              ),
            pw.Spacer(),
            pw.Text(
              'SABER DRIVE DEV    /    SYNTHETIC SAMPLE',
              style: pw.TextStyle(
                color: green,
                font: pw.Font.courier(),
                fontSize: 9,
              ),
            ),
          ],
        ),
      ),
    );
    return doc.save();
  }

  static Future<NoteSnapshot> write(NoteFileGroupStore store) async {
    final prior = await store.open(path);
    final variant = (prior?.version ?? 0) % 8;
    final size = EditorPage.normalizePageSize(_size.width, _size.height);
    final info = EditorCoreInfo.fromJson(
      {
        'v': EditorCoreInfo.sbnVersion,
        'l': 64,
        'lt': 1,
        'z': [
          {'w': size.width, 'h': size.height},
        ],
      },
      filePath: path,
      onlyFirstPage: true,
    );
    try {
      final page = info.pages.single;
      page.backgroundImage = PdfEditorImage(
        id: info.nextImageId++,
        assetCache: info.assetCache,
        pdfBytes: await _handout(),
        pdfFile: null,
        pdfPage: 0,
        pageIndex: 0,
        pageSize: size,
        naturalSize: _size,
        onMoveImage: null,
        onDeleteImage: null,
        onMiscChange: null,
        newImage: false,
      );
      void line(List<Offset> points, {bool highlight = false}) {
        final linePoints = <Offset>[points.first * 2];
        for (int i = 1; i < points.length; i++) {
          final a = points[i - 1], b = points[i];
          final steps = ((a - b).distance / 3).ceil();
          for (int step = 1; step <= steps; step++) {
            linePoints.add(Offset.lerp(a, b, step / steps)! * 2);
          }
        }
        final stroke = Stroke(
          page: page,
          pageIndex: 0,
          pressureEnabled: false,
          toolId: highlight ? .highlighter : .ballpointPen,
          color: highlight ? const Color(0xffffdb22) : const Color(0xff2154a6),
          options: StrokeOptions(
            size: highlight ? 33 : 6,
            thinning: 0,
            streamline: 0,
          )..isComplete = true,
        )..addPoints(linePoints);
        page.strokes.add(stroke);
      }

      line([const Offset(44, 190), const Offset(374, 190)], highlight: true);
      for (final points in <List<Offset>>[
        [const Offset(74, 320), const Offset(97, 258), const Offset(120, 320)],
        [const Offset(84, 299), const Offset(111, 299)],
        [const Offset(140, 285), const Offset(178, 285)],
        [const Offset(140, 299), const Offset(178, 299)],
        [
          const Offset(218, 248),
          const Offset(203, 248),
          const Offset(203, 341),
          const Offset(218, 341),
        ],
        [
          const Offset(311, 248),
          const Offset(326, 248),
          const Offset(326, 341),
          const Offset(311, 341),
        ],
        [
          const Offset(230, 269),
          const Offset(237, 261),
          const Offset(237, 283),
        ],
        [
          const Offset(289, 313),
          const Offset(296, 305),
          const Offset(296, 328),
        ],
        for (final (x, y) in [(296.0, 272.0), (237.0, 316.0)])
          [
            Offset(x, y - 11),
            Offset(x - 8, y - 8),
            Offset(x - 9, y + 5),
            Offset(x, y + 12),
            Offset(x + 8, y + 5),
            Offset(x + 7, y - 8),
            Offset(x, y - 11),
          ],
        [
          const Offset(359, 293),
          Offset(374, 308 + variant * 2.0),
          const Offset(411, 263),
        ],
      ]) {
        line(points);
      }
      final (body, assets) = info.saveToBinary(currentPageIndex: 0);
      return await store.commit(path, [
        (file: null, bytes: body),
        for (int i = 0; i < assets.length; i++) assets.source(i),
      ], expected: prior);
    } finally {
      info.dispose();
    }
  }

  // Exercise the actual Android plugin across two block boundaries. The
  // reference checksums come from an independent implementation (hashlib).
  static Future<bool> _checkDigest(Directory scratch) async {
    if (!Platform.isAndroid) return false;
    final sample = File(p.join(scratch.path, 'digest.bin'));
    final bytes = Uint8List(524291);
    for (var i = 0; i < 524288; i++) {
      bytes[i] = i & 255;
    }
    bytes.setAll(524288, const [97, 98, 99]);
    await sample.writeAsBytes(bytes);
    final actual = await androidFileDigest(sample, withMd5: true);
    await sample.delete();
    if (actual == null) return false;
    if (actual.sha256 !=
            '0141ca1555fde2794f5ab74ccb92488fe4d0bc219b8e839d26dad16c99a5890a' ||
        actual.md5 != '7b65d8e64acde44247b0d70105386be6') {
      throw const FormatException('Incorrect Android digest');
    }
    return true;
  }

  static Future<DemoCheck> check(Directory privateCache) async {
    final scratch = await privateCache.createTemp('saber-demo-');
    try {
      final nativeVerified = await _checkDigest(scratch);
      final writer = NoteFileGroupStore(
        Directory(p.join(scratch.path, 'writer')),
      );
      final reader = NoteFileGroupStore(
        Directory(p.join(scratch.path, 'reader')),
      );
      final original = await write(writer);
      final archive = File(p.join(scratch.path, 'source.sba'));
      final pdf = File(p.join(scratch.path, 'reading.pdf'));
      await writeSnapshotSba(writer, original, archive);
      final pages = await SilentPdfExport.write(writer, original, pdf);
      final doc = await PdfDocument.openFile(pdf.path);
      try {
        final text = await doc.pages.first.loadText();
        if (pages != 1 ||
            doc.pages.length != pages ||
            text == null ||
            !text.fullText.contains(_searchable)) {
          throw const FormatException('Missing searchable handout text');
        }
      } finally {
        await doc.dispose();
      }
      final parts = await readSnapshotSba(
        archive,
        scratch,
        expectedDigest: original.digest,
      );
      final document = await SnapshotDocument.read(parts);
      await document.validateEditorPages();
      await document.validateAssets();
      final installed = await reader.installRestore(
        path: path,
        storeId: const Uuid().v4(),
        version: original.version,
        expectedDigest: original.digest,
        parts: parts,
        beforeCommit: () {},
      );
      await reader.verifyInstalled(installed);
      final reopened = await SnapshotDocument.open(reader, installed);
      final editor = reopened.page(0);
      try {
        final page = editor.pages.single;
        if (editor.readOnly ||
            page.backgroundImage is! PdfEditorImage ||
            page.strokes.length != 12 ||
            installed.digest != original.digest) {
          throw const FormatException('Incomplete restored demo');
        }
        return DemoCheck._(
          scratch,
          reader,
          installed,
          pdf,
          archive.lengthSync(),
          pdf.lengthSync(),
          page.strokes.length,
          nativeVerified,
        );
      } finally {
        editor.dispose();
      }
    } catch (_) {
      await scratch.delete(recursive: true);
      rethrow;
    }
  }
}

class DemoCheck {
  const new _(
    this._scratch,
    this.store,
    this.snapshot,
    this.pdf,
    this.sourceLength,
    this.pdfLength,
    this.strokes,
    this.nativeVerified,
  );
  final Directory _scratch;
  final NoteFileGroupStore store;
  final NoteSnapshot snapshot;
  final File pdf;
  final int sourceLength, pdfLength, strokes;
  final bool nativeVerified;
  Future<void> dispose() async {
    if (_scratch.existsSync()) await _scratch.delete(recursive: true);
  }
}

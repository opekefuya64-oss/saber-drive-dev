import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/painting.dart';
import 'package:flutter_svg/flutter_svg.dart' show vg;
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/components/canvas/image/editor_image.dart';
import 'package:saber/data/drive_pdf/pdfium_writer.dart';
import 'package:saber/data/drive_pdf/saber_paths.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/editor/editor_exporter.dart';
import 'package:saber/data/editor/page.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';
import 'package:saber/data/raster_surface_unavailable.dart';

/// Silent, cancellable export of a specific committed snapshot. No sharing,
/// save dialogs, BuildContext, live editor or mutable projection is involved.
abstract final class SilentPdfExport {
  static Future<void> _tail = Future.value();

  static Future<int> write(
    NoteFileGroupStore store,
    NoteSnapshot snapshot,
    File destination, {
    bool allowRasterization = true,
    bool Function()? cancelled,
    void Function(int done, int total)? progress,
  }) async {
    final previous = _tail;
    final done = Completer<void>();
    _tail = done.future;
    try {
      await previous;
      if (destination.existsSync()) throw StateError('PDF already exists');
      await destination.parent.create(recursive: true);
      final temp = await destination.parent.createTemp('.export-');
      final staged = File(p.join(temp.path, 'render.part'));
      try {
        void check() {
          if (cancelled?.call() ?? false) throw const PdfExportCancelled();
        }

        check();
        final note = await SnapshotDocument.open(store, snapshot);
        final sheets = _sheets(note);
        check();
        await pdfrxFlutterInitialize(processWidePdfiumGate: Platform.isAndroid);
        await Pdfrx.runAsBackgroundWork(() async {
          final writer = await PdfiumWriter.create(sheets);
          try {
            for (final (i, sheet) in sheets.indexed) {
              check();
              final page = note.page(i);
              try {
                final image = await _renderExtras(page, allowRasterization);
                final ink = await inkPaths(page.pages.single);
                await writer.overlay(
                  i,
                  sheet,
                  paper: paperPaths(page),
                  image: image,
                  ink: ink,
                );
              } finally {
                page.dispose();
              }
              progress?.call(i + 1, sheets.length);
              await Future<void>.delayed(Duration.zero);
            }
            check();
            await writer.write(staged, sheets.length);
          } finally {
            await writer.close();
          }
        });
        check();
        if (destination.existsSync()) throw StateError('PDF already exists');
        await staged.rename(destination.path);
        return sheets.length;
      } finally {
        await temp.delete(recursive: true);
      }
    } finally {
      done.complete();
    }
  }

  static List<PdfSheet> _sheets(SnapshotDocument note) {
    final sheets = <PdfSheet>[];
    for (final (i, raw) in note.pages.indexed) {
      final page = raw as Map;
      final bg = page['b'] as Map?;
      final isPdf = bg?['e'] == '.pdf';
      // Saber appends a blank sheet for continued writing. Keep internal
      // blank sheets (including user-inserted ones) and standalone blanks.
      if (i > 0 &&
          i == note.pages.length - 1 &&
          bg == null &&
          page['s'] == null &&
          page['i'] == null &&
          page['q'] == null)
        break;
      final width = (page['w'] as num).toDouble();
      final height = (page['h'] as num).toDouble();
      // Normalized editor dimensions describe aspect and drawing space.
      // They are not PDF points. Exclude custom sizes and image backdrops.
      const area = EditorPage.defaultWidth * EditorPage.defaultHeight;
      sheets.add((
        width: width,
        height: height,
        matchPaper: bg == null && (width * height - area).abs() < 1,
        source: isPdf ? note.assets[bg!['a'] as int] : null,
        sourcePage: isPdf ? bg!['pdfi'] as int : 0,
      ));
    }
    return sheets;
  }
}

class PdfExportCancelled implements Exception {
  const new();
}

/// Only rich text, images and textured pencil need pixels. The PDF background,
/// grid, marker and pen paths never go through this layer. Decode one image
/// at a time and render from the immutable asset, not its thumbnail.
Future<PdfLayer?> _renderExtras(
  EditorCoreInfo info,
  bool allowRasterization,
) async {
  final page = info.pages.single;
  final background = page.backgroundImage;
  final withImage = background != null && background is! PdfEditorImage;
  final pencils = page.strokes.where((s) => s.toolId == .pencil).toList();
  final rich = !page.quill.controller.document.isEmpty() || pencils.isNotEmpty;
  if (!rich && !withImage && page.images.isEmpty) return null;
  // PDFium and vector ink remain available to a background worker.
  if (!allowRasterization) throw const RasterSurfaceUnavailable();
  EditorExporter.requireSurface();

  final size = page.size;
  final scale = math.min(
    2.0,
    math.min(
      6144 / size.longestSide,
      math.sqrt(6000000 / (size.width * size.height)),
    ),
  );
  if (scale < 1) throw const FormatException('Oversize image layer');
  final width = (size.width * scale).round();
  final height = (size.height * scale).round();
  final recording = ui.PictureRecorder();
  final canvas = ui.Canvas(recording)
    ..scale(width / size.width, height / size.height);
  final bounds = Offset.zero & size;
  try {
    if (withImage) await _drawAsset(canvas, background, bounds, true);
    if (rich) {
      // Use the editor's actual Quill layout and pencil shader, on transparent
      // paper, without loading the source PDF into any widget.
      final extras = page.copyWith(strokes: pencils, images: [])
        ..backgroundImage = null;
      final layer = await EditorExporter.screenshotPage(
        coreInfo: info.copyWith(
          pages: [extras],
          backgroundColor: const Color(0x00000000),
          backgroundPattern: .none,
        ),
        pageIndex: 0,
        pixelRatio: scale,
      );
      try {
        canvas.drawImageRect(
          layer,
          Rect.fromLTWH(0, 0, layer.width.toDouble(), layer.height.toDouble()),
          bounds,
          Paint(),
        );
      } finally {
        layer.dispose();
      }
    }
    for (final image in page.images) {
      await _drawAsset(canvas, image, bounds, false);
    }
    final picture = recording.endRecording();
    try {
      EditorExporter.requireSurface();
      final image = await picture.toImage(width, height);
      try {
        EditorExporter.requireSurface();
        final bytes = await image.toByteData(
          format: ui.ImageByteFormat.rawStraightRgba,
        );
        if (bytes == null)
          throw const FormatException('Missing annotation layer');
        return (
          width: width,
          height: height,
          rgba: TransferableTypedData.fromList([bytes]),
        );
      } finally {
        image.dispose();
      }
    } finally {
      picture.dispose();
    }
  } finally {
    if (recording.isRecording) recording.endRecording().dispose();
  }
}

Future<void> _drawAsset(
  ui.Canvas canvas,
  EditorImage image,
  Rect bounds,
  bool background,
) async {
  final dst = background ? bounds : image.dstRect;
  if (dst.isEmpty) throw const FormatException('Missing image size');
  void draw(Size natural, void Function(Rect, Rect) paint) {
    final logical = image.naturalSize.isEmpty ? natural : image.naturalSize;
    final crop = image.srcRect.isEmpty ? Offset.zero & logical : image.srcRect;
    final src = Rect.fromLTRB(
      crop.left * natural.width / logical.width,
      crop.top * natural.height / logical.height,
      crop.right * natural.width / logical.width,
      crop.bottom * natural.height / logical.height,
    );
    final fitted = applyBoxFit(
      background ? image.backgroundFit : BoxFit.fill,
      src.size,
      dst.size,
    );
    paint(
      Alignment.center.inscribe(fitted.source, src),
      Alignment.center.inscribe(fitted.destination, dst),
    );
  }

  if (image is PngEditorImage) {
    final file = (image.imageProvider as FileImage).file;
    final buffer = await ui.ImmutableBuffer.fromFilePath(file.path);
    if (!EditorExporter.canRasterize) {
      buffer.dispose();
      throw const RasterSurfaceUnavailable();
    }
    final codec = await ui.instantiateImageCodecWithSize(
      buffer,
      getTargetSize: (w, h) {
        final scale = math.min(1.0, math.sqrt(12000000 / (w * h)));
        return ui.TargetImageSize(
          width: math.max(1, (w * scale).round()),
          height: math.max(1, (h * scale).round()),
        );
      },
    );
    try {
      EditorExporter.requireSurface();
      final frame = await codec.getNextFrame();
      final bitmap = frame.image;
      try {
        draw(
          Size(bitmap.width.toDouble(), bitmap.height.toDouble()),
          (src, dst) => canvas.drawImageRect(
            bitmap,
            src,
            dst,
            Paint()..filterQuality = FilterQuality.high,
          ),
        );
      } finally {
        bitmap.dispose();
      }
    } finally {
      codec.dispose();
    }
  } else if (image is SvgEditorImage) {
    final info = await vg.loadPicture(image.svgLoader, null);
    try {
      draw(info.size, (src, dst) {
        canvas.save();
        canvas.clipRect(dst);
        canvas.translate(dst.left, dst.top);
        canvas.scale(dst.width / src.width, dst.height / src.height);
        canvas.translate(-src.left, -src.top);
        canvas.drawPicture(info.picture);
        canvas.restore();
      });
    } finally {
      info.picture.dispose();
    }
  } else {
    throw const FormatException('Unsupported inline document');
  }
}

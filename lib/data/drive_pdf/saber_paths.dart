import 'dart:math' as math;
import 'dart:ui';

import 'package:material_ui/material_ui.dart' show Colors;
import 'package:saber/components/canvas/_canvas_background_painter.dart';
import 'package:saber/components/canvas/_circle_stroke.dart';
import 'package:saber/components/canvas/_rectangle_stroke.dart';
import 'package:saber/components/canvas/_stroke.dart';
import 'package:saber/components/canvas/inner_canvas.dart';
import 'package:saber/data/drive_pdf/pdfium_writer.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/editor/page.dart';
import 'package:saber/data/tools/highlighter.dart';

typedef _Contour = List<List<double>>;

List<InkPath> paperPaths(EditorCoreInfo editor) {
  final page = editor.pages.single;
  if (page.backgroundImage != null) return const [];
  final color = editor.backgroundColor ?? InnerCanvas.defaultBackgroundColor;
  final paper = <InkPath>[
    InkPath(color.toARGB32(), [_rounded(Offset.zero & page.size, 0)]),
  ];
  final lines = <int, List<_Contour>>{};
  final dots = <int, List<_Contour>>{};
  final width = editor.lineThickness.toDouble();
  for (final mark in CanvasBackgroundPainter.getPatternElements(
    pattern: editor.backgroundPattern,
    size: page.size,
    lineHeight: editor.lineHeight,
  )) {
    final color = (mark.secondaryColor ? Colors.red : Colors.blue)
        .withValues(alpha: 0.2)
        .toARGB32();
    if (mark.isLine) {
      (lines[color] ??= []).add([_xy(mark.start), _xy(mark.end)]);
    } else {
      final radius = width * 4 / 3;
      (dots[color] ??= []).add(
        _rounded(Rect.fromCircle(center: mark.start, radius: radius), radius),
      );
    }
  }
  for (final entry in lines.entries) {
    paper.add(InkPath(entry.key, entry.value, width: width, closed: false));
  }
  for (final entry in dots.entries) {
    paper.add(InkPath(entry.key, entry.value));
  }
  return paper;
}

Future<List<InkPath>> inkPaths(EditorPage page) async {
  final markers = <InkPath>[];
  final ink = <InkPath>[];
  final slice = Stopwatch()..start();
  for (final stroke in page.strokes) {
    if (stroke.isEmpty || stroke.toolId == .pencil) continue;
    final size = stroke.options.size;
    final color = stroke.color.toARGB32();
    if (!size.isFinite || size <= 0)
      throw const FormatException('Invalid stroke');
    if (stroke.toolId == .highlighter) {
      // One transparency group per consecutive color, like CanvasPainter.
      final tint = stroke.color.withAlpha(Highlighter.alpha).toARGB32();
      if (markers.isEmpty || markers.last.argb != tint) {
        markers.add(InkPath(tint, [], darken: true));
      }
      markers.last.contours.add(_smooth(stroke));
    } else if (stroke is CircleStroke) {
      final rect = Rect.fromCircle(
        center: stroke.center,
        radius: stroke.radius,
      );
      ink.add(InkPath(color, [_rounded(rect, stroke.radius)], width: size));
    } else if (stroke is RectangleStroke) {
      ink.add(InkPath(color, [_rounded(stroke.rect, size / 4)], width: size));
    } else {
      ink.add(InkPath(color, [_smooth(stroke)]));
    }
    if (slice.elapsedMilliseconds >= 4) {
      await Future<void>.delayed(Duration.zero);
      slice.reset();
    }
  }
  return [...markers, ...ink];
}

List<double> _xy(Offset p) => [p.dx, p.dy];

/// Exact cubic equivalent of Stroke.smoothPathFromPolygon's quadratic arcs.
/// Work only on a private decoded stroke, as calculating a stroke's outline
/// can cache simulated pressure back into its points.
_Contour _smooth(Stroke stroke) {
  final points = stroke.highQualityPolygon;
  if (points.isEmpty || !points.first.isFinite) {
    throw const FormatException('Invalid stroke outline');
  }
  var current = points.first;
  final path = [_xy(current)];
  if (!stroke.options.isComplete) {
    return [...path, ...points.skip(1).map(_xy)];
  }
  for (int i = 1; i < points.length - 1; i++) {
    final control = points[i];
    final end = (control + points[i + 1]) / 2;
    final a = (current + control * 2) / 3;
    final b = (end + control * 2) / 3;
    path.add([a.dx, a.dy, b.dx, b.dy, end.dx, end.dy]);
    current = end;
  }
  return path;
}

_Contour _rounded(Rect rect, double radius) {
  final l = rect.left, t = rect.top, r = rect.right, b = rect.bottom;
  if (radius == 0)
    return [
      [l, t],
      [r, t],
      [r, b],
      [l, b],
    ];
  final a = math.min(radius, rect.shortestSide / 2);
  const tangent = 0.5522847498307936;
  final d = a * (1 - tangent);
  return [
    [l + a, t],
    [r - a, t],
    [r - d, t, r, t + d, r, t + a],
    [r, b - a],
    [r, b - d, r - d, b, r - a, b],
    [l + a, b],
    [l + d, b, l, b - d, l, b - a],
    [l, t + a],
    [l, t + d, l + d, t, l + a, t],
  ];
}

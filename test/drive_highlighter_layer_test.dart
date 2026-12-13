import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:perfect_freehand/perfect_freehand.dart';
import 'package:saber/components/canvas/_canvas_painter.dart';
import 'package:saber/components/canvas/_stroke.dart';
import 'package:saber/data/editor/page.dart';
import 'package:saber/data/extensions/color_extensions.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/tools/highlighter.dart';
import 'package:saber/data/tools/stroke_properties.dart';

import 'utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    StrokeOptionsExtension.setDefaults();
  });

  for (final invert in [true, false]) {
    for (final scale in [.25, .87, 1.0, 2.25]) {
      test(
        'highlighter pixels match full layers, scale $scale invert $invert',
        () async {
          final page = EditorPage();
          addTearDown(page.dispose);
          const yellow = Color(0x64ffff00);
          const blue = Color(0x644366d9);
          void add(Color color, double x, double y, {bool pen = false}) {
            page.strokes.add(
              Stroke(
                color: color,
                pressureEnabled: false,
                options: StrokeOptions(
                  size: pen ? 3 : 22,
                  thinning: 0,
                  streamline: 0,
                )..isComplete = true,
                pageIndex: 0,
                page: page,
                toolId: pen ? .ballpointPen : .highlighter,
              )..addPoints([
                Offset(x, y),
                Offset(x + 77.4, y + 16),
                Offset(x + 114.2, y - 23.9),
              ]),
            );
          }

          add(yellow, 11.2, 56);
          add(Colors.black, 38, 44, pen: true);
          add(yellow, 41.9, 50.1);
          add(blue, 23, 65);
          add(yellow, 29, 46);
          add(yellow, 130, 190);
          add(blue, 320, 212);
          for (final count in [0, 1, 3, 5, 7]) {
            final marks = page.strokes.take(count).toList();
            final original = await _paint(
              page,
              marks,
              scale,
              invert,
              original: true,
            );
            final changed = await _paint(
              page,
              marks,
              scale,
              invert,
              original: false,
            );
            var changes = 0;
            for (int i = 0; i < original.length; i++) {
              if (original[i] != changed[i]) changes++;
            }
            expect(changes, 0, reason: '$count strokes');
          }
        },
      );
    }
  }
}

Future<Uint8List> _paint(
  EditorPage page,
  List<Stroke> marks,
  double zoom,
  bool invert, {
  required bool original,
}) async {
  const size = Size(400, 260);
  final recorder = ui.PictureRecorder();
  final c = Canvas(recorder)..clipRect(Offset.zero & size);
  c.drawPaint(Paint()..color = const Color(0xff5d7a98));
  c.drawRect(
    const Rect.fromLTWH(50, 0, 140, 103),
    Paint()..color = Colors.white,
  );
  c.drawCircle(
    const Offset(163, 101),
    59,
    Paint()..color = const Color(0x88335909),
  );
  c.translate(3.2, 9.4);
  c.scale(zoom);
  if (original) {
    // Reference the original grouping, opacity and painter order explicitly.
    final layerPaint = Paint()
      ..blendMode = invert ? BlendMode.lighten : BlendMode.darken
      ..color = Colors.white.withAlpha(Highlighter.alpha);
    Path path(Stroke mark) =>
        zoom < .9 ? mark.lowQualityPath : mark.highQualityPath;
    Color? last;
    for (final mark in marks) {
      if (mark.toolId != .highlighter) continue;
      final color = mark.color.withValues(alpha: 1).withInversion(invert);
      if (last != color) {
        if (last != null) c.restore();
        c.saveLayer(Offset.zero & size, layerPaint);
        last = color;
      }
      c.drawPath(path(mark), Paint()..color = color);
    }
    if (last != null) c.restore();
    for (final mark in marks) {
      if (mark.toolId == .highlighter) continue;
      c.drawPath(path(mark), Paint()..color = mark.color.withInversion(invert));
    }
  } else {
    CanvasPainter(
      invert: invert,
      strokes: marks,
      laserStrokes: const [],
      currentStroke: null,
      currentSelection: null,
      primaryColor: Colors.blue,
      page: page,
      showPageIndicator: false,
      pageIndex: 0,
      totalPages: 1,
      currentScale: zoom,
      defaultTextStyle: const TextStyle(),
    ).paint(c, size);
  }
  expect(c.getSaveCount(), 1);
  final picture = recorder.endRecording();
  final image = await picture.toImage(400, 260);
  try {
    return (await image.toByteData())!.buffer.asUint8List();
  } finally {
    image.dispose();
    picture.dispose();
  }
}

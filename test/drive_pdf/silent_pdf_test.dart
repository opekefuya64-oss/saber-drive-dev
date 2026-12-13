import 'dart:io';
import 'dart:ui' as ui;

import 'package:bson/bson.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:perfect_freehand/perfect_freehand.dart';
import 'package:saber/components/canvas/_stroke.dart';
import 'package:saber/components/canvas/image/editor_image.dart';
import 'package:saber/components/canvas/pencil_shader.dart';
import 'package:saber/data/drive_pdf/silent_pdf_export.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';
import 'package:saber/data/raster_surface_unavailable.dart';
import 'package:saber/data/tools/stroke_properties.dart';

import '../utils/drive_course.dart';
import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late File input;
  late File output;
  late NoteFileGroupStore store;
  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    StrokeOptionsExtension.setDefaults();
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('saber-silent-');
    store = NoteFileGroupStore(root);
    input = File('${root.path}/in.pdf');
    output = File('${root.path}/result.pdf');
    writeCoursePdf(input, 4);
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  test(
    'searchable cropped 0/90/180/270 source, blank insert and reordered pages',
    () async {
      const order = [2, 0, null, 3, 1, 0];
      final info = makeCourse(input, order, shapes: true);
      addTearDown(info.dispose);
      final note = await commitCourse(store, info);
      expect(note.members, hasLength(2));
      // Remove both live inputs. Rendering may only read immutable members.
      await input.delete();
      await File('${root.path}/course.sbn2.0').delete();
      final progress = <int>[];
      final count = await SilentPdfExport.write(
        store,
        note,
        output,
        progress: (done, total) => progress.add(done),
      );
      expect(count, order.length);
      expect(progress, [1, 2, 3, 4, 5, 6]);
      final probe = Platform.environment['SABER_PDF_PROBE'];
      if (probe != null) {
        await output.copy('$probe/annotated.pdf');
        await store.member(note, 1).copy('$probe/original.pdf');
      }
      final pdf = await PdfDocument.openFile(output.path);
      try {
        expect(pdf.pages, hasLength(order.length));
        for (final (i, n) in order.indexed) {
          final page = pdf.pages[i];
          if (n != null) {
            expect(
              (await page.loadText())?.fullText,
              contains('Topic ${n + 1} vector text'),
            );
            expect(page.width, closeTo(n.isEven ? 440 : 300, 0.1));
            expect(page.height, closeTo(n.isEven ? 300 : 440, 0.1));
            expect(page.rotation.index, n % 4);
          }
          final bitmap = (await page.render(backgroundColor: 0xffffffff))!;
          try {
            final pixel = _pixel(bitmap, .25, .15);
            expect(
              pixel[0],
              lessThan(10),
              reason: 'red at page $i, BGRA $pixel',
            );
            expect(pixel[1], lessThan(10));
            expect(pixel[2], greaterThan(245));
            final marker = _pixel(bitmap, .25, .35);
            expect(
              marker[0],
              inInclusiveRange(130, 175),
              reason: 'marker $i, BGRA $marker',
            );
            expect(marker[1], greaterThan(222));
            expect(marker[2], greaterThan(222));
          } finally {
            bitmap.dispose();
          }
        }
      } finally {
        await pdf.dispose();
      }
    },
  );

  test('paused export keeps vector output and defers GPU layers', () async {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    if (binding.lifecycleState == null) {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
    final info = makeCourse(input, [0]);
    addTearDown(info.dispose);
    final plain = await commitCourse(store, info);
    info.pages.first.quill.controller.document.insert(0, 'Deferred text');
    final rich = await commitCourse(store, info, expected: plain);
    final vector = File('${root.path}/vector.pdf');
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    try {
      expect(await SilentPdfExport.write(store, plain, vector), 1);
      await expectLater(
        SilentPdfExport.write(store, rich, output),
        throwsA(isA<RasterSurfaceUnavailable>()),
      );
      expect(output.existsSync(), isFalse);
      expect(
        root.listSync().where((e) => e.path.contains('.export-')),
        isEmpty,
      );
    } finally {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    }
    expect(await SilentPdfExport.write(store, rich, output), 1);
    final pdf = await PdfDocument.openFile(output.path);
    try {
      expect(
        (await pdf.pages.single.loadText())?.fullText,
        contains('Topic 1'),
      );
    } finally {
      await pdf.dispose();
    }
  });

  test('vector source and ink survive a transparent image layer', () async {
    final info = makeCourse(input, [1]);
    addTearDown(info.dispose);
    info.pages.first.images.add(
      SvgEditorImage(
        id: 4,
        assetCache: info.assetCache,
        svgFile: null,
        svgString:
            '<svg width="100" height="50" xmlns="http://www.w3.org/2000/svg">'
            '<rect width="100" height="50" fill="#00ff00"/></svg>',
        pageIndex: 0,
        pageSize: info.pages.first.size,
        naturalSize: const Size(100, 50),
        dstRect: const Rect.fromLTWH(100, 650, 300, 150),
        onMoveImage: null,
        onDeleteImage: null,
        onMiscChange: null,
      ),
    );
    final snapshot = await commitCourse(store, info);
    await SilentPdfExport.write(store, snapshot, output);
    final probe = Platform.environment['SABER_PDF_PROBE'];
    if (probe != null) await output.copy('$probe/image-layer.pdf');
    final pdf = await PdfDocument.openFile(output.path);
    try {
      final page = pdf.pages.single;
      expect((await page.loadText())?.fullText, contains('Topic 2'));
      final bitmap = (await page.render(backgroundColor: 0xffffffff))!;
      try {
        expect(_pixel(bitmap, .23, .51), [0, 255, 0, 255]);
        expect(_pixel(bitmap, .25, .15), [0, 0, 255, 255]);
      } finally {
        bitmap.dispose();
      }
    } finally {
      await pdf.dispose();
    }
  });

  test(
    'typed text remains visible over searchable PDF with PNG asset',
    () async {
      await PencilShader.init();
      final font = FontLoader('Neucha')
        ..addFont(
          rootBundle.load('assets/google_fonts/Neucha/Neucha-Regular.ttf'),
        );
      await font.load();
      final info = makeCourse(input, [0]);
      addTearDown(info.dispose);
      final first = info.pages.first;
      first.quill.controller.document.insert(0, 'Quill');
      first.strokes.add(
        Stroke(
          color: Colors.black,
          pressureEnabled: false,
          options: StrokeOptions(size: 30)..isComplete = true,
          pageIndex: 0,
          page: first,
          toolId: .pencil,
        )..addPoints(const [Offset(822, 820), Offset(1100, 820)]),
      );
      final recording = ui.PictureRecorder();
      ui.Canvas(recording).drawColor(const Color(0xffff00ff), BlendMode.src);
      final picture = recording.endRecording();
      final png = await picture.toImage(64, 64);
      final bytes = await png.toByteData(format: ui.ImageByteFormat.png);
      png.dispose();
      picture.dispose();
      first.images.add(
        PngEditorImage(
          id: 4,
          assetCache: info.assetCache,
          extension: '.png',
          imageProvider: MemoryImage(bytes!.buffer.asUint8List()),
          pageIndex: 0,
          pageSize: first.size,
          naturalSize: const Size(64, 64),
          dstRect: const Rect.fromLTWH(100, 650, 120, 120),
          onMoveImage: null,
          onDeleteImage: null,
          onMiscChange: null,
        ),
      );
      final snapshot = await commitCourse(store, info);
      await SilentPdfExport.write(store, snapshot, output);
      final probe = Platform.environment['SABER_PDF_PROBE'];
      if (probe != null) await output.copy('$probe/quill-layer.pdf');
      final pdf = await PdfDocument.openFile(output.path);
      try {
        final page = pdf.pages.single;
        expect((await page.loadText())?.fullText, contains('Topic 1'));
        final bitmap = (await page.render(backgroundColor: 0xffffffff))!;
        try {
          expect(_pixel(bitmap, .11, .72), [255, 0, 255, 255]);
          final top = bitmap.pixels.sublist(0, bitmap.width * 30 * 4);
          expect(
            top.any((component) => component < 128),
            isTrue,
            reason: 'The typed text at the top must not disappear.',
          );
        } finally {
          bitmap.dispose();
        }
      } finally {
        await pdf.dispose();
      }
    },
  );

  test('cancel leaves no partial file and a retry succeeds', () async {
    final info = makeCourse(input, [0, 1]);
    addTearDown(info.dispose);
    final snapshot = await commitCourse(store, info);
    var stop = false;
    await expectLater(
      SilentPdfExport.write(
        store,
        snapshot,
        output,
        progress: (n, total) => stop = true,
        cancelled: () => stop,
      ),
      throwsA(isA<PdfExportCancelled>()),
    );
    expect(output.existsSync(), isFalse);
    expect(root.listSync().where((e) => e.path.contains('.export-')), isEmpty);
    expect(await SilentPdfExport.write(store, snapshot, output), 2);
    await expectLater(
      SilentPdfExport.write(store, snapshot, output),
      throwsStateError,
    );
  });

  test(
    'reject missing assets, newer layouts, invalid pages and broken PDF',
    () async {
      final info = makeCourse(input, [0]);
      addTearDown(info.dispose);
      final (json, _) = info.toJson();
      final body = File('${root.path}/bad.sbn2');
      for (final value in [
        {...json, 'v': 99},
        json,
        {...json, 'z': []},
      ]) {
        await body.writeAsBytes(BsonCodec.serialize(value).byteList);
        await expectLater(SnapshotDocument.read([body]), throwsFormatException);
      }
      await input.writeAsString('damaged');
      final snapshot = await commitCourse(store, info);
      await expectLater(
        SilentPdfExport.write(store, snapshot, output),
        throwsFormatException,
      );
      expect(output.existsSync(), isFalse);
    },
  );
}

List<int> _pixel(PdfImage bitmap, double x, double y) {
  final start =
      ((bitmap.height * y).floor() * bitmap.width +
          (x * bitmap.width).floor()) *
      4;
  return bitmap.pixels.sublist(start, start + 4);
}

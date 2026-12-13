// Explicit synthetic performance check. Import means editor dimensions are
// available, excluding first frame, save, PDF export and network.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/tools/stroke_properties.dart';
import 'package:saber/pages/editor/editor.dart';

import '../test/utils/drive_course.dart';
import '../test/utils/test_mock_channel_handlers.dart';

class _ImportOnly extends EditorState {
  @override
  void autosaveAfterDelay() {}
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupMockPathProvider();
  setupMockFlutterSecureStorage();
  FlavorConfig.setup();
  StrokeOptionsExtension.setDefaults();
  setUpAll(() => pdfrxFlutterInitialize());
  const old = bool.fromEnvironment('SABER_UNMEASURED_PDF_BASELINE');
  for (final (count, size) in [(100, 20), (200, 100), (300, 200)]) {
    test(
      'capture real editor geometry for $count pages and $size MiB',
      () async {
        final root = await Directory.systemTemp.createTemp('saber-import-');
        addTearDown(() => root.delete(recursive: true));
        final file = File('${root.path}/handout.pdf');
        writeCoursePdf(file, count, imagesMiB: size);
        for (var run = 1; run <= 3; run++) {
          final info = makeCourse(file, const []);
          final editor = _ImportOnly()..coreInfo = info;
          final watch = Stopwatch()..start();
          var previous = 0;
          var longestGap = 0;
          void sample() {
            final now = watch.elapsedMicroseconds;
            longestGap = math.max(longestGap, now - previous);
            previous = now;
          }

          final timer = Timer.periodic(
            const Duration(milliseconds: 5),
            (_) => sample(),
          );
          try {
            final imported = await editor.importPdfFromFilePath(file.path);
            watch.stop();
            sample();
            timer.cancel();
            expect(imported, isTrue);
            expect(info.pages.length, count + 1);
            var incorrect = 0;
            for (var n = 0; n < count; n++) {
              final expected = n.isEven
                  ? const Size(440, 300)
                  : const Size(300, 440);
              final page = info.pages[n];
              if (page.backgroundImage!.naturalSize != expected ||
                  (page.size.aspectRatio - expected.aspectRatio).abs() >
                      .00001) {
                incorrect++;
              }
            }
            expect(incorrect, old ? count ~/ 2 : 0);
            final row = <String, int>{
              'run': run,
              'mib': size,
              'pages': count,
              'fileBytes': file.lengthSync(),
              'wrong': incorrect,
              'importUs': watch.elapsedMicroseconds,
              'eventLoopGapUs': longestGap,
            };
            if (!old) {
              final reader = makeCourse(file, [count - 1]);
              try {
                final last = reader.pages.first.backgroundImage!;
                watch
                  ..reset()
                  ..start();
                await last.firstLoad().timeout(const Duration(seconds: 5));
                watch.stop();
                row['coldLastPageUs'] = watch.elapsedMicroseconds;
              } finally {
                reader.dispose();
              }
            }
            stdout.writeln('GEOMETRY ${jsonEncode(row)}');
          } finally {
            timer.cancel();
            editor.filenameTextEditingController.dispose();
            info.dispose();
          }
        }
      },
    );
  }
}

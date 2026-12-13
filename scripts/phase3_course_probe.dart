import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/data/drive_pdf/silent_pdf_export.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_source_archive.dart';
import 'package:saber/data/tools/stroke_properties.dart';

import '../test/utils/drive_course.dart';
import '../test/utils/test_mock_channel_handlers.dart';
import 'phase2_storage_probe.dart' show mockTransfer, writeBytes;

// Explicitly run with flutter test scripts/phase3_course_probe.dart on Linux.
// An event-loop timer is NOT a stylus, frame or Android background measurement.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupMockPathProvider();
  setupMockFlutterSecureStorage();
  FlavorConfig.setup();
  StrokeOptionsExtension.setDefaults();
  for (final (count, mib) in [(100, 20), (200, 100), (300, 200)]) {
    test('synthetic $count pages $mib MiB', () async {
      final root = await Directory.systemTemp.createTemp('saber-course-');
      addTearDown(() => root.delete(recursive: true));
      final input = File('${root.path}/handout.pdf');
      final sba = File('${root.path}/source.sba');
      final pdf = File('${root.path}/export.pdf');
      writeCoursePdf(input, count, imagesMiB: mib);
      final store = NoteFileGroupStore(root);
      final info = makeCourse(input, List.generate(count, (i) => i));
      addTearDown(info.dispose);
      final values = <String, int>{
        'count': count,
        'targetMiB': mib,
        'originalBytes': input.lengthSync(),
      };
      final watch = Stopwatch();
      int start = 0;
      void begin() {
        start = writeBytes();
        watch
          ..reset()
          ..start();
      }

      void end(String key) {
        watch.stop();
        values['${key}Ms'] = watch.elapsedMilliseconds;
        values['${key}WriteBytes'] = writeBytes() - start;
      }

      begin();
      final first = await commitCourse(store, info);
      end('initial');
      expect(first.members.length, 2);
      info.pages.first.strokes.last.addPoint(const Offset(840, 148));
      begin();
      final inSession = await commitCourse(store, info, expected: first);
      end('inSession');
      expect(inSession.version, first.version + 1);
      expect(inSession.members.last, first.members.last);
      final reopened = makeCourse(
        store.member(first, 1),
        List.generate(count, (i) => i),
      );
      addTearDown(reopened.dispose);
      reopened.pages.first.strokes.last.addPoint(const Offset(876, 154));
      begin();
      final next = await commitCourse(store, reopened, expected: inSession);
      expect(next.version, inSession.version + 1);
      end('ink');
      expect(next.members.last, first.members.last);
      begin();
      await writeSnapshotSba(store, next, sba);
      end('sba');
      final baseline = ProcessInfo.currentRss;
      var rss = baseline;
      final beats = <int>[];
      int prev = 0;
      final heartbeat = Stopwatch()..start();
      final sampler = Timer.periodic(const Duration(milliseconds: 8), (_) {
        final now = heartbeat.elapsedMicroseconds;
        beats.add(now - prev);
        prev = now;
        rss = max(rss, ProcessInfo.currentRss);
      });
      begin();
      try {
        expect(await SilentPdfExport.write(store, next, pdf), count);
      } finally {
        end('export');
        sampler.cancel();
      }
      values['rssInitialBytes'] = baseline;
      values['rssSampledPeakBytes'] = rss;
      values['processHighWaterBytes'] = ProcessInfo.maxRss;
      beats.sort();
      if (beats.isNotEmpty) {
        values['timerP95us'] = beats[(beats.length * .95).floor()];
        values['timerMaxUs'] = beats.last;
      }
      final check = await PdfDocument.openFile(pdf.path);
      try {
        expect(check.pages, hasLength(count));
        for (final n in [0, count ~/ 2, count - 1]) {
          expect(
            (await check.pages[n].loadText())!.fullText,
            contains('Topic ${n + 1} vector text'),
          );
        }
      } finally {
        await check.dispose();
      }
      values['sbaBytes'] = sba.lengthSync();
      values['pdfBytes'] = pdf.lengthSync();
      values['stagedBothBytes'] = sba.lengthSync() + pdf.lengthSync();
      values['sourceMockBytes'] = await mockTransfer(sba);
      values['pdfMockBytes'] = await mockTransfer(pdf);
      final row = jsonEncode(values);
      // ignore: avoid_print
      print(row);
      final path = Platform.environment['SABER_PDF_PROBE'];
      if (path != null) {
        File('$path/course-$count.json').writeAsStringSync('$row\n');
        // Optional emulator inputs. Export only the synthetic PDF generated
        // by this test, after the final performance sample has been taken.
        if (const bool.fromEnvironment('SABER_KEEP_TEST_HANDOUTS')) {
          await input.copy('$path/Handout-$mib-MiB.pdf');
        }
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  }
}

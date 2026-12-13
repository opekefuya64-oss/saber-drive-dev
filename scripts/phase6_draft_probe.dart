// Linux-only, explicitly invoked large-file measurement. All requests go to a
// synthetic receiver on local disk. No Google client or real notebook involved.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_source_reader.dart';
import 'package:saber/data/note_storage/note_sync_coordinator.dart';
import 'package:saber/data/tools/stroke_properties.dart';

import '../test/utils/drive_course.dart';
import '../test/utils/drive_fixture.dart';
import '../test/utils/drive_ink_probe.dart';
import '../test/utils/test_mock_channel_handlers.dart';

void main() {
  const baseline = bool.fromEnvironment('SABER_EXPECT_DRAFT_BASELINE');
  TestWidgetsFlutterBinding.ensureInitialized();
  setupMockPathProvider();
  setupMockFlutterSecureStorage();
  FlavorConfig.setup();
  StrokeOptionsExtension.setDefaults();

  for (final (pages, mib) in [(100, 20), (200, 100), (300, 200)]) {
    test('offline preflight on $mib MiB then two more edits', () async {
      final root = await Directory.systemTemp.createTemp('saber-reconnect-');
      addTearDown(() => root.delete(recursive: true));
      final remote = CourseReceiver(
        await root.createTemp('receiver-'),
        mib,
        holdFirstTransfer: false,
      );
      final f = DriveFixture(root, server: remote);
      addTearDown(f.dispose);
      final pdf = File('${root.path}/course.pdf');
      writeCoursePdf(pdf, pages, imagesMiB: mib);
      final info = makeCourse(pdf, List.generate(pages, (i) => i));
      addTearDown(info.dispose);
      var snapshot = await commitCourse(f.store, info, path: f.path);
      final attachment = snapshot.members.last;
      f.record(snapshot);
      remote.offline = true;
      await f.drain();
      expect(f.jobs, hasLength(2));
      expect(f.jobs.map((j) => j['last_error']), everyElement('network'));
      expect(remote.sessions, 0);
      for (final version in [2, 3]) {
        f.now += 500;
        info.pages.first.strokes.last.addPoint(Offset(800 + version * 8, 156));
        snapshot = await commitCourse(
          f.store,
          info,
          path: f.path,
          expected: snapshot,
        );
        expect(snapshot.members.last, attachment);
        expect(snapshot.version, version);
        f.record(snapshot);
      }
      f.reopen();
      remote.offline = false;
      f.now += 999;
      expect(await f.run(), isFalse);
      final watch = Stopwatch()..start();
      f.now++;
      await f.drain();
      final firstWave = remote.bytes;
      final delay = sourceDelay(snapshot).inMilliseconds;
      f.now += delay;
      await f.drain();
      watch.stop();
      expect(f.jobs, isEmpty);
      expect(remote.commits, baseline ? 4 : 2);
      expect(remote.sessions, remote.commits);
      expect(remote.managed, hasLength(2));
      expect(f.value('source_version'), 3);
      expect(f.value('pdf_version'), 3);
      for (final file in remote.managed) {
        expect(file.tags['saberVersion'], '3');
        expect(file.tags['saberGroup'], snapshot.digest);
      }
      final sourceBytes = await remote.sourceFile.length();
      final pdfBytes = await remote.pdfFile.length();
      expect(remote.bytes, firstWave + sourceBytes + pdfBytes);
      if (baseline) {
        expect(firstWave, greaterThan(mib * 1024 * 1024));
      } else {
        expect(firstWave, 0);
      }
      final parts = await readSnapshotSba(
        remote.sourceFile,
        await root.createTemp('verify-'),
        expectedDigest: snapshot.digest,
      );
      expect(parts.length, snapshot.members.length);
      final document = await PdfDocument.openFile(remote.pdfFile.path);
      try {
        expect(document.pages, hasLength(pages));
        for (final number in [0, pages ~/ 2, pages - 1]) {
          expect(
            (await document.pages[number].loadText())!.fullText,
            contains('Topic ${number + 1} vector text'),
          );
        }
      } finally {
        await document.dispose();
      }
      final value = jsonEncode({
        'baseline': baseline,
        'MiB': mib,
        'pages': pages,
        'delayMs': delay,
        'firstWaveBytes': firstWave,
        'latestSourceBytes': sourceBytes,
        'latestPdfBytes': pdfBytes,
        'totalBytes': remote.bytes,
        'commits': remote.commits,
        'sessions': remote.sessions,
        'chunks': remote.chunks,
        'elapsedMs': watch.elapsedMilliseconds,
        'pending': f.jobs.length,
        'version': snapshot.version,
      });
      // ignore: avoid_print
      print('OFFLINE_RESULT $value');
    }, timeout: const Timeout(Duration(minutes: 12)));
  }
}

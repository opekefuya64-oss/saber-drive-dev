import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_catalog.dart';
import 'package:saber/data/drive/drive_restore.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_source_archive.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';
import 'package:saber/data/tools/stroke_properties.dart';
import 'package:uuid/uuid.dart';

import '../test/utils/drive_course.dart';
import '../test/utils/drive_fixture.dart';
import '../test/utils/simulated_drive.dart';
import '../test/utils/test_mock_channel_handlers.dart';
import 'phase2_storage_probe.dart' show writeBytes;

/// Real files with an in-process streaming HTTP transport. The test server
/// holds no in-memory copy of the media, even for the 300-page data set.
class _Course extends SimFile {
  new(this.hash, String parent, Map<String, String> tags)
    : super(
        'source1',
        'lecture.sba',
        parent,
        'application/octet-stream',
        tags,
        Uint8List(0),
      );
  final DriveFingerprint hash;
  @override
  Map<String, dynamic> get metadata => {
    ...super.metadata,
    'size': '${hash.size}',
    'md5Checksum': hash.md5Hex,
    'sha256Checksum': hash.sha256Hex,
  };
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setupMockPathProvider();
  setupMockFlutterSecureStorage();
  FlavorConfig.setup();
  StrokeOptionsExtension.setDefaults();
  for (final (count, mib) in [(100, 20), (200, 100), (300, 200)]) {
    test('stream and restore $count pages $mib MiB after reinstall', () async {
      final root = await Directory.systemTemp.createTemp('restore-course-');
      addTearDown(() => root.delete(recursive: true));
      final source = File('${root.path}/handout.pdf');
      final archive = File('${root.path}/source.sba');
      writeCoursePdf(source, count, imagesMiB: mib);
      final store = NoteFileGroupStore(Directory('${root.path}/input'));
      final info = makeCourse(source, List.generate(count, (i) => i));
      addTearDown(info.dispose);
      final original = await commitCourse(store, info, path: '/lecture');
      await writeSnapshotSba(store, original, archive);
      final checksum = await DriveFingerprint.ofFile(archive.path);
      final seed = DriveFixture(Directory('${root.path}/seed'));
      addTearDown(seed.dispose);
      final folders = await seed.tree.roots(create: true);
      final remote = seed.server;
      final id = const Uuid().v4();
      remote.files['source1'] = _Course(
        checksum,
        folders.source,
        noteProperties(
          space: .sample,
          key: (library: seed.library, noteId: id, output: .source),
          version: original.version,
          operation: const Uuid().v4(),
          group: original.digest,
          sha256: checksum.sha256Hex,
        ),
      );
      final target = DriveFixture(
        Directory('${root.path}/reinstall'),
        server: remote,
      );
      addTearDown(target.dispose);
      var received = 0;
      final fallback = MockClient(remote.handle);
      addTearDown(fallback.close);
      final client = DriveApi(
        MockClient.streaming((request, stream) async {
          if (request.url.queryParameters['alt'] == 'media') {
            return http.StreamedResponse(
              archive.openRead().map((bytes) {
                received += bytes.length;
                return bytes;
              }),
              200,
            );
          }
          final copy = http.Request(request.method, request.url)
            ..headers.addAll(request.headers);
          return fallback.send(copy);
        }),
        ({rejectedToken}) async => 'test-only',
      );
      addTearDown(client.close);
      final tree = DriveTree(
        api: client,
        index: target.index,
        library: target.library,
        space: .sample,
        check: () {},
      );
      expect(await DriveCatalog(tree: tree).refresh(), 1);
      expect(received, 0);
      final rss = ProcessInfo.currentRss;
      var peak = rss, scratchPeak = 0, totalPeak = 0;
      final clock = Stopwatch()..start();
      final times = <String, int>{};
      final memory = <String, int>{};
      int intervalPeak = 0;
      final before = writeBytes();
      final beats = <int>[];
      var last = 0;
      final sampling = Timer.periodic(const Duration(milliseconds: 10), (t) {
        final current = clock.elapsedMicroseconds;
        beats.add(current - last);
        last = current;
        intervalPeak = max(intervalPeak, ProcessInfo.currentRss);
        peak = max(peak, intervalPeak);
        if (t.tick % 10 != 0) return;
        // Logical file sizes, not filesystem allocation. Sample only private paths.
        int scratch = 0, total = 0;
        try {
          for (final file
              in target.root
                  .listSync(recursive: true, followLinks: false)
                  .whereType<File>()) {
            final size = file.statSync().size;
            if (size < 0) continue;
            total += size;
            if (file.path.contains('/downloads/') ||
                file.path.contains('/staging/'))
              scratch += size;
          }
        } on FileSystemException {
          return;
        }
        scratchPeak = max(scratchPeak, scratch);
        totalPeak = max(totalPeak, total);
      });
      final restore = DriveRestore(
        tree: tree,
        store: target.store,
        afterStep: (step) {
          times[step.name] = clock.elapsedMilliseconds;
          memory[step.name] = max(intervalPeak, ProcessInfo.currentRss) - rss;
          intervalPeak = 0;
        },
      );
      late final NoteSnapshot installed;
      try {
        installed = await restore.open(id);
      } finally {
        clock.stop();
        sampling.cancel();
      }
      final writes = writeBytes() - before;
      expect(installed.digest, original.digest);
      expect(received, archive.lengthSync());
      expect(target.jobs, isEmpty);
      expect(target.index.restores(target.library), isEmpty);
      final doc = await SnapshotDocument.open(target.store, installed);
      expect(doc.pages.length, greaterThanOrEqualTo(count));
      final lastPage = doc.page(count - 1);
      try {
        expect(lastPage.pages.single.strokes, isNotEmpty);
      } finally {
        lastPage.dispose();
      }
      beats.sort();
      final row = jsonEncode({
        'pages': count,
        'targetMiB': mib,
        'mockMediaBytes': received,
        'writeBytes': writes,
        'elapsedMs': clock.elapsedMilliseconds,
        'timesMs': times,
        'stagePeakOverStartBytes': memory,
        'scratchSampledPeakBytes': scratchPeak,
        'totalSampledPeakBytes': totalPeak,
        'rssStart': rss,
        'rssPeak': peak,
        'rssGrowth': peak - rss,
        'timerP95us': beats[(beats.length * .95).floor()],
        'timerMaxUs': beats.last,
      });
      // ignore: avoid_print
      print(row);
      final path = Platform.environment['SABER_PDF_PROBE'];
      if (path != null)
        File('$path/restore-$count.json').writeAsStringSync('$row\n');
    }, timeout: const Timeout(Duration(minutes: 10)));
  }
}

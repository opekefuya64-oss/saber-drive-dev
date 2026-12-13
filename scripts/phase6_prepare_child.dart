// Explicitly launched by phase6_prepare_process.dart. Never addresses a
// device, a Google endpoint or the user's notebook.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_source_reader.dart';
import 'package:saber/data/tools/stroke_properties.dart';

import '../test/utils/drive_course.dart';
import '../test/utils/drive_fixture.dart';
import '../test/utils/drive_ink_probe.dart';
import '../test/utils/simulated_drive.dart';
import '../test/utils/test_mock_channel_handlers.dart';

void main() {
  final env = Platform.environment;
  final path = env['SABER_PROBE_ROOT'];
  final interrupt = env['SABER_PROBE_ACTION'] == 'interrupt';
  if (!Platform.isLinux ||
      p.basename(Platform.resolvedExecutable) != 'flutter_tester' ||
      path == null ||
      !p.basename(path).startsWith('saber-prepare-probe-') ||
      !['interrupt', 'resume'].contains(env['SABER_PROBE_ACTION'])) {
    throw StateError('Use the isolated Linux process harness');
  }
  final output = NoteOutput.values.byName(env['SABER_PROBE_OUTPUT']!);
  final source = output == NoteOutput.source;
  final size = int.parse(env['SABER_PROBE_MIB']!);
  final pages = const {20: 100, 100: 200, 200: 300}[size]!;
  TestWidgetsFlutterBinding.ensureInitialized();
  setupMockPathProvider();
  setupMockFlutterSecureStorage();
  FlavorConfig.setup();
  StrokeOptionsExtension.setDefaults();
  test('interrupted ${output.name} preparation', () async {
    final root = Directory(path);
    final receiver = CourseReceiver(
      await Directory('$path/receiver').create(),
      size,
      holdFirstTransfer: false,
    );
    final f = DriveFixture(root, server: receiver);
    addTearDown(f.dispose);
    final pending = Directory('${f.store.directory.path}/deliveries');
    final dirs = File('$path/folders.json');
    if (interrupt) {
      expect(dirs.existsSync(), isFalse);
      final input = File('$path/course.pdf');
      writeCoursePdf(input, pages, imagesMiB: size);
      final course = makeCourse(input, List.generate(pages, (i) => i));
      addTearDown(course.dispose);
      final snapshot = await commitCourse(f.store, course, path: f.path);
      final id = f.index.record(
        f.library,
        snapshot,
        now: f.now,
        enqueueSource: source,
        enqueueReadingCopy: !source,
      );
      f.index.requestNow(f.library, id, f.now);
      final roots = await f.tree.roots(create: true);
      await f.tree.directory(roots, f.path, output, create: true);
      await dirs.writeAsString(
        jsonEncode([for (final item in receiver.files.values) item.metadata]),
        flush: true,
      );
      final monitor = Timer.periodic(const Duration(milliseconds: 2), (timer) {
        if (!pending.existsSync()) return;
        for (final item in pending.listSync(
          recursive: true,
          followLinks: false,
        )) {
          if (item is! File ||
              p.basename(item.path) != (source ? 'prepared' : 'render.part')) {
            continue;
          }
          final bytes = item.statSync().size;
          if (bytes < size * 1024 * 384 || bytes > size * 1024 * 896) continue;
          timer.cancel();
          expect(receiver.sessions, 0);
          final marker = File('$path/interrupt');
          marker.writeAsStringSync(
            '$pid ${ProcessSignal.sigkill.signalNumber} $bytes',
          );
          if (!Process.killPid(pid, ProcessSignal.sigkill)) {
            marker.deleteSync();
            fail('Signal failed');
          }
        }
      });
      addTearDown(monitor.cancel);
      await f.run();
      fail('Missed the partial preparation window');
    }
    // Only remote folders existed before preparation. Restore those exact
    // empty directories to a new mock server, keeping the original ID pool.
    for (final raw in jsonDecode(await dirs.readAsString()) as List) {
      final dir = DriveFile.fromJson(raw as Map<String, dynamic>);
      expect(dir.mimeType, driveFolderMime);
      receiver.files[dir.id] = SimFile(
        dir.id,
        dir.name,
        dir.parents.single,
        dir.mimeType,
        dir.properties,
        Uint8List(0),
      );
      receiver.reserved++;
    }
    int bytes() => pending
        .listSync(recursive: true, followLinks: false)
        .whereType<File>()
        .fold(0, (sum, file) => sum + file.lengthSync());
    final orphan = bytes();
    expect(orphan, greaterThanOrEqualTo(512 * 1024));
    final snapshot = (await f.store.open(f.path))!;
    await f.store.verify(snapshot);
    expect(f.jobs.single['active'], 1);
    f.noteId = f.jobs.single['note_id'] as String;
    expect(await f.run(), isFalse);
    f.now += NoteMetadataIndex.leaseTime.inMilliseconds + 1;
    await f.drain();
    expect(f.jobs, isEmpty);
    expect(f.value('${output.name}_version'), 1);
    expect(receiver.commits, 1);
    expect(receiver.sessions, 1);
    expect(orphan, lessThan(receiver.bytes));
    expect(receiver.managed.single.id, 'drive${receiver.reserved + 1}');
    expect(receiver.managed.single.tags['saberGroup'], snapshot.digest);
    if (source) {
      final parts = await readSnapshotSba(
        receiver.sourceFile,
        await root.createTemp('verify-'),
        expectedDigest: snapshot.digest,
      );
      expect(parts, hasLength(snapshot.members.length));
    } else {
      final doc = await PdfDocument.openFile(receiver.pdfFile.path);
      try {
        expect(doc.pages, hasLength(pages));
        expect(
          (await doc.pages.last.loadText())!.fullText,
          contains('Topic $pages vector text'),
        );
      } finally {
        await doc.dispose();
      }
    }
    await f.store.verify(snapshot);
    final left = bytes();
    // ignore: avoid_print
    print(
      'RECOVER ${output.name} partial=$orphan remaining=$left uploaded=${receiver.bytes} commits=${receiver.commits} pending=${f.jobs.length}',
    );
    expect(left, env['SABER_PROBE_BASELINE'] == 'true' ? orphan : 0);
    if (left == 0) expect(pending.listSync(), isEmpty);
  }, timeout: const Timeout(Duration(minutes: 4)));
}

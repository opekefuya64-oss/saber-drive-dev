import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppLifecycleState;

import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/tools/stroke_properties.dart';

import '../utils/drive_course.dart';
import '../utils/drive_fixture.dart';
import '../utils/simulated_drive.dart';
import '../utils/test_mock_channel_handlers.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late DriveFixture f;
  late SimDrive cloud;
  setUpAll(() {
    setupMockPathProvider();
    setupMockFlutterSecureStorage();
    FlavorConfig.setup();
    StrokeOptionsExtension.setDefaults();
  });
  setUp(() async {
    f = DriveFixture(await Directory.systemTemp.createTemp('paired-drive-'));
    cloud = f.server;
  });
  tearDown(() async {
    f.dispose();
    await f.root.delete(recursive: true);
  });

  test(
    'two durable outputs reuse folder and file IDs across saves and restart',
    () async {
      cloud.loseFolder = true;
      await f.save(urgent: false);
      expect(f.jobs, hasLength(2));
      expect(await f.run(), isFalse);
      f.now += 6000;
      await f.drain();
      expect(f.jobs, isEmpty, reason: '${f.jobs}');
      expect(cloud.files, hasLength(8));
      final source = cloud.source;
      final pdf = cloud.pdf;
      expect(source.name, '第一讲.sba');
      expect(pdf.name, '第一讲.pdf');
      expect(source.tags['saberGroup'], pdf.tags['saberGroup']);
      expect(source.tags['saberNote'], f.noteId);
      expect(pdf.mime, 'application/pdf');
      expect(f.value('source_version'), 1);
      expect(f.value('pdf_version'), 1);
      final rendered = await PdfDocument.openData(pdf.bytes);
      try {
        expect(
          (await rendered.pages[2].loadText())?.fullText,
          contains('Topic 3'),
        );
      } finally {
        await rendered.dispose();
      }
      f.reopen();
      await f.save();
      await f.save();
      await f.drain();
      expect(f.jobs, isEmpty);
      expect(cloud.files, hasLength(8));
      expect(cloud.source.id, source.id);
      expect(cloud.pdf.id, pdf.id);
      expect(cloud.patches, 2);
      expect(cloud.pdf.tags['saberVersion'], '3');
      expect(cloud.source.tags['saberVersion'], '3');
      expect(f.value('source_version'), 3);
      expect(f.value('pdf_version'), 3);
      expect(
        Directory('${f.store.directory.path}/deliveries').listSync(),
        isEmpty,
      );
    },
  );

  test(
    'offline before preparation only sends the latest pair on retry',
    () async {
      await f.save(imageMiB: 1);
      cloud.offline = true;
      await f.drain();
      expect(cloud.sessions, 0);
      expect(f.jobs.map((j) => j['last_error']), everyElement('network'));
      await f.save();
      await f.save();
      f.reopen();
      cloud.offline = false;
      f.now += 1999;
      expect(await f.run(), isFalse);
      f.now++;
      await f.drain();
      // Include the debounce interval of the new edit after a failed attempt.
      f.now += 4000;
      await f.drain();
      expect(f.value('local_version'), 3);
      expect(f.value('source_version'), 3);
      expect(f.value('pdf_version'), 3);
      expect(f.jobs, isEmpty);
      expect(cloud.commits, 2);
      expect(cloud.sessions, 2);
      expect(
        cloud.managed.map((e) => e.tags['saberVersion']),
        everyElement('3'),
      );
    },
  );

  test('new edits keep the server wait without sending a rejected preflight version', () async {
    await f.save();
    await f.drain();
    final before = [cloud.source.id, cloud.pdf.id];
    await f.save();
    cloud.retrySeconds = 240;
    await f.drain();
    expect(cloud.commits, 2);
    cloud.retrySeconds = null;
    await f.save();
    f.reopen();
    f.index.requestLibraryNow(f.library, f.now);
    f.now += 239999;
    expect(await f.run(), isFalse);
    f.now++;
    await f.drain();
    expect(cloud.commits, 4);
    expect(cloud.patches, 2);
    expect([cloud.source.id, cloud.pdf.id], before);
    expect(f.value('source_version'), 3);
    expect(f.value('pdf_version'), 3);
    expect(f.jobs, isEmpty);
  });

  test(
    'a partially sent source must be reconciled even after a new commit',
    () async {
      await f.save(imageMiB: 1);
      cloud.loseChunk = true;
      await f.run();
      expect(cloud.commits, 0);
      expect(cloud.sessions, 1);
      await f.save();
      f.reopen();
      f.now += 2000;
      await f.drain();
      expect(cloud.probes, 1);
      expect(f.value('source_version'), 1);
      expect(cloud.source.tags['saberVersion'], '1');
      f.now += 4000;
      await f.drain();
      expect(cloud.sessions, 3);
      expect(cloud.commits, 3);
      expect(cloud.source.tags['saberVersion'], '2');
      expect(cloud.pdf.tags['saberVersion'], '2');
      expect(f.jobs, isEmpty);
    },
  );

  test('move uses metadata PATCH without media re-upload', () async {
    await f.save();
    await f.drain();
    final before = cloud.source.id;
    expect(await f.store.move(f.path, '/物理/复习'), isTrue);
    f.path = '/物理/复习';
    f.record((await f.store.open(f.path))!);
    await f.drain();
    expect(f.jobs, isEmpty);
    expect(cloud.sessions, 2);
    expect(cloud.source.id, before);
    expect(cloud.source.name, '复习.sba');
    expect(cloud.pdf.name, '复习.pdf');
    expect(cloud.files[cloud.pdf.parent]?.name, '物理');
    expect(cloud.files[cloud.source.parent]?.name, '物理');
  });

  test(
    'headless rich PDF waits for the surface while Source completes',
    () async {
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      if (binding.lifecycleState == null) {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      final input = File('${f.root.path}/rich.pdf');
      writeCoursePdf(input, 1);
      final info = makeCourse(input, [0]);
      addTearDown(info.dispose);
      info.pages.first.quill.controller.document.insert(0, 'Render on return');
      f.record(await commitCourse(f.store, info, path: f.path));
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      try {
        await f.drain();
        expect(f.value('source_version'), 1);
        expect(f.value('pdf_version'), 0);
        expect(cloud.commits, 1);
        final deferred = f.jobs.single;
        expect(deferred['last_error'], 'foreground');
        expect(deferred['conflict'], 0);
        expect(deferred['attempts'], 0);
        expect(deferred['lease_until'], isNull);
        expect(deferred['active'], 1);
        f.reopen();
        expect(f.index.nextWake(f.library), lessThanOrEqualTo(f.now));
        expect(f.index.nextWake(f.library, foreground: false), isNull);
        expect(
          f.index.claim(f.library, f.now + 600000, foreground: false),
          isNull,
        );
      } finally {
        binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      await f.drain();
      expect(f.value('source_version'), 1);
      expect(f.value('pdf_version'), 1);
      expect(cloud.commits, 2);
      expect(f.jobs, isEmpty);
    },
  );

  test(
    'worker defers only the rich layer and keeps publishing newer source',
    () async {
      final input = File('${f.root.path}/worker.pdf');
      writeCoursePdf(input, 1);
      final info = makeCourse(input, [0]);
      addTearDown(info.dispose);
      info.pages.first.quill.controller.document.insert(0, 'First');
      final first = await commitCourse(f.store, info, path: f.path);
      f.record(first);
      final background = f.coordinator(foreground: false);
      addTearDown(background.dispose);
      expect(await background.runOne(), isTrue);
      expect(await background.runOne(), isTrue);
      expect(await background.runOne(), isFalse);
      expect(f.value('source_version'), 1);
      expect(f.value('pdf_version'), 0);
      expect(f.jobs.single['last_error'], 'foreground');
      expect(cloud.sessions, 1);
      info.pages.first.quill.controller.document.insert(0, 'Second');
      f.record(
        await commitCourse(f.store, info, path: f.path, expected: first),
      );
      expect(await background.runOne(), isTrue);
      expect(await background.runOne(), isFalse);
      expect(f.value('source_version'), 2);
      expect(f.value('pdf_version'), 0);
      expect(cloud.commits, 2);
      expect(f.index.nextWake(f.library, foreground: false), isNull);
      f.reopen();
      await f.drain();
      expect(f.value('pdf_version'), 2);
      expect(f.jobs, isEmpty);
      // Two sources were already committed. Only the latest unsent PDF
      // should consume media bytes when the foreground surface returns.
      expect(cloud.sessions, 3);
      expect(cloud.commits, 3);
      expect(
        cloud.files.values.where((file) => file.name.endsWith('.pdf')),
        hasLength(1),
      );
    },
  );

  test(
    'lost PDF completion is confirmed without another render or new media',
    () async {
      await f.save();
      await f.run();
      cloud.loseFinal = true;
      await f.run();
      expect(f.value('source_version'), 1);
      expect(f.value('pdf_version'), 0);
      expect(f.jobs.single['last_error'], 'network');
      final id = cloud.pdf.id;
      f.reopen();
      f.now += 2000;
      await f.run();
      expect(f.value('pdf_version'), 1);
      expect(cloud.commits, 2);
      expect(cloud.pdf.id, id);
      expect(f.jobs, isEmpty);
    },
  );

  test('reopen after dropped chunk asks Drive for the exact offset', () async {
    await f.save(imageMiB: 1);
    cloud.loseChunk = true;
    await f.run();
    expect(f.value('source_version'), 0);
    f.reopen();
    f.now += 2000;
    await f.drain();
    expect(cloud.probes, 1);
    expect(cloud.starts.where((x) => x == 256 * 1024), hasLength(2));
    expect(cloud.commits, 2);
    expect(f.jobs, isEmpty);
  });

  test(
    'lease covers both outputs and only completed versions are confirmed',
    () async {
      await f.save();
      final entered = Completer<void>();
      final wait = Completer<void>();
      cloud.beforeFinal = () => entered.complete();
      cloud.pauseFinal = wait;
      final task = f.run();
      await entered.future.timeout(const Duration(seconds: 4));
      expect(await f.run(), isFalse);
      expect(
        f.index.nextWake(f.library),
        f.now + NoteMetadataIndex.leaseTime.inMilliseconds,
      );
      await f.save();
      cloud.beforeFinal = null;
      wait.complete();
      await task;
      expect(f.value('source_version'), 1);
      expect(f.value('local_version'), 2);
      f.now += 6000;
      await f.drain();
      expect(f.jobs, isEmpty);
      expect(cloud.source.tags['saberVersion'], '2');
      expect(cloud.pdf.tags['saberVersion'], '2');
      expect(cloud.commits, 3);
    },
  );

  test(
    'switched account cannot acknowledge activity or claim the other library',
    () async {
      await f.save();
      cloud.beforeFinal = () => f.active = false;
      await f.run();
      expect(f.value('source_version'), 0);
      expect(
        f.index.claim((account: 'other', library: f.library.library), f.now),
        isNull,
      );
      expect(await f.run(), isFalse);
      f.active = true;
      cloud.beforeFinal = null;
      f.now += NoteMetadataIndex.leaseTime.inMilliseconds;
      await f.drain();
      expect(f.jobs, isEmpty);
      expect(cloud.commits, 2);
    },
  );

  for (final mutation in [
    'foreign update',
    'trash',
    'missing',
    'folder disappears',
  ]) {
    test('no automatic replacement on $mutation', () async {
      await f.save();
      await f.drain();
      final id = cloud.source.id;
      final revision = cloud.source.version;
      switch (mutation) {
        case 'foreign update':
          cloud.source.version++;
        case 'trash':
          cloud.source.trashed = true;
        case 'missing':
          cloud.files.remove(id);
        case 'folder disappears':
          cloud.files.remove(cloud.source.parent);
      }
      await f.save();
      await f.drain();
      expect(f.value('source_version'), 1);
      expect(f.value('local_version'), 2);
      expect(f.jobs.single['conflict'], 1);
      expect(
        cloud.files[id]?.version,
        mutation == 'foreign update'
            ? revision + 1
            : mutation == 'missing'
            ? null
            : revision,
      );
    });
  }

  test(
    'when server ignores the final fence, version gap blocks subsequent writes',
    () async {
      await f.save();
      await f.drain();
      await f.save();
      cloud.beforeFinal = () => cloud.source.version++;
      await f.run();
      cloud.beforeFinal = null;
      expect(cloud.source.version, 3);
      expect(f.value('source_version'), 1);
      expect(f.jobs.firstWhere((j) => j['output'] == 'source')['conflict'], 1);
      await f.save();
      await f.drain();
      expect(cloud.source.version, 3);
      expect(f.value('pdf_version'), 3);
    },
  );

  test(
    'ambiguous final with an expired session freezes only that output',
    () async {
      await f.save();
      cloud.dropFinal = true;
      await f.run();
      expect(
        f.jobs.firstWhere((j) => j['output'] == 'source')['last_error'],
        'network',
      );
      await f.save();
      await f.run(); // The independent PDF publishes before the Source retry.
      cloud.expire = true;
      f.now += 2000;
      await f.drain();
      cloud.expire = false;
      f.now += 30000;
      await f.drain();
      expect(f.jobs.single['output'], 'source');
      expect(f.jobs.single['conflict'], 1);
      expect(f.value('source_version'), 0);
      expect(cloud.managed.single.id, cloud.pdf.id);
      expect(cloud.pdf.tags['saberVersion'], '2');
    },
  );

  test('stale PDF upload may resume only the identical staged bytes', () async {
    await f.save(imageMiB: 1);
    await f.run();
    cloud.loseChunk = true;
    await f.run();
    final temp = Directory('${f.store.directory.path}/deliveries')
        .listSync()
        .whereType<File>()
        .single;
    expect(temp.path, endsWith('.pdf'));
    await temp.writeAsString('corrupt');
    f.reopen();
    f.now += 2000;
    await f.run();
    expect(f.jobs.single['last_error'], 'integrity');
    expect(cloud.commits, 1);
    expect(f.value('source_version'), 1);
    expect(f.value('pdf_version'), 0);
  });

  test(
    'folder rename keeps both remote file IDs and the stable local UUID',
    () async {
      await f.save();
      await f.drain();
      final id = f.noteId;
      final pair = [cloud.source.id, cloud.pdf.id];
      await f.store.moveFolder(
        '/线性代数',
        '/矩阵',
        onMoved: (from, to, moved) async {
          expect(moved, hasLength(1));
          f.path = moved.single.path;
          f.record(moved.single);
        },
      );
      expect(f.noteId, id);
      expect(f.jobs, hasLength(2));
      await f.drain();
      expect(f.jobs, isEmpty);
      expect([cloud.source.id, cloud.pdf.id], pair);
      expect(cloud.files[cloud.source.parent]?.name, '矩阵');
      expect(cloud.files[cloud.pdf.parent]?.name, '矩阵');
      expect(cloud.managed, hasLength(2));
    },
  );

  test(
    'metadata-only move while publishing is not lost at acknowledgement',
    () async {
      await f.save();
      final originalId = f.noteId;
      cloud.beforeFinal = () async {
        cloud.beforeFinal = null;
        expect(await f.store.move(f.path, '/倒数/重命名'), isTrue);
        f.path = '/倒数/重命名';
        f.record((await f.store.open(f.path))!);
      };
      await f.drain();
      expect(f.noteId, originalId);
      expect(cloud.source.name, '重命名.sba');
      expect(cloud.pdf.name, '重命名.pdf');
      expect(cloud.commits, 2);
      expect(f.jobs, isEmpty);
    },
  );

  test('offline edits persist, long Retry-After survives restart and quota is distinct', () async {
    await f.save();
    cloud.offline = true;
    await f.run();
    expect(f.jobs.any((j) => j['last_error'] == 'network'), isTrue);
    cloud.offline = false;
    cloud.retrySeconds = 240;
    await f.run();
    f.now += 2000;
    await f.run();
    cloud.retrySeconds = null;
    f.reopen();
    expect(await f.run(), isFalse);
    f.now += 240000;
    cloud.quotaReason = 'storageQuotaExceeded';
    await f.run();
    expect(f.jobs.any((j) => j['last_error'] == 'storage'), isTrue);
    cloud.quotaReason = null;
    f.now += 30000;
    await f.drain();
    expect(f.jobs, isEmpty);
  });

  test(
    'incomplete folder search or foreign duplicate never creates a second tree',
    () async {
      cloud.incomplete = true;
      await expectLater(
        f.tree.roots(create: true),
        throwsA(isA<DriveFailure>()),
      );
      expect(cloud.files, isEmpty);
      cloud.incomplete = false;
      final roots = await f.tree.roots(create: true);
      cloud.pageLength = 1;
      final copied = cloud.files[roots.source]!;
      cloud.files['other'] = SimFile(
        'other',
        copied.name,
        copied.parent,
        copied.mime,
        {},
        copied.bytes,
      );
      await expectLater(
        f.tree.roots(create: true),
        throwsA(isA<DriveFailure>()),
      );
      expect(cloud.files, hasLength(5));
    },
  );
}

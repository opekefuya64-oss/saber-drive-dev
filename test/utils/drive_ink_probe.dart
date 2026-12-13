// Test-only Android entry used from scripts/phase6_android_worker_probe.dart.
// The harness connects EXACTLY one newly generated course to a disk-backed
// MockClient. No OAuth, sockets, real-library switch or file picker is used.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart' show debugPrintSynchronously;
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/drive/drive_workspace.dart';
import 'package:saber/data/drive/paired_note_publisher.dart';
import 'package:saber/data/file_manager/file_manager.dart';
import 'package:saber/data/flavor_config.dart';
import 'package:saber/data/note_storage/local_note_index.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_source_reader.dart';
import 'package:saber/data/note_storage/note_sync_coordinator.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';
import 'package:saber/data/prefs.dart';
import 'package:saber/data/routes.dart';
import 'package:saber/data/sentry/sentry_init.dart'
    show disableSentryForTesting;
import 'package:saber/data/tools/stroke_properties.dart';
import 'package:saber/main.dart' as app;

import 'drive_course.dart';
import 'simulated_drive.dart';

int _now() => DateTime.now().millisecondsSinceEpoch;
void _mark(String value) =>
    debugPrintSynchronously('SABER_INK ${_now()} $value');

void _check(bool value, String name) {
  if (!value) throw StateError(name);
}

Future<void> _guard(Future<void> Function() action) async {
  try {
    await action();
  } catch (e, stack) {
    _mark(
      'FAIL ${e.runtimeType} ${e is StateError ? e.message : ""} ${stack.toString().split("\n").first}',
    );
  }
}

Future<void> runInkProbe(Directory support) async {
  _check(
    Platform.isAndroid &&
        !personalDriveAccepted &&
        const String.fromEnvironment('SABER_DRIVE_WEB_CLIENT_ID').isEmpty &&
        support.parent.parent.path.endsWith(
          '/com.adilhanney.saber.drivedev.workerprobe',
        ),
    'wrong application',
  );
  disableSentryForTesting();
  Stows.markAsOnMainIsolate();
  FlavorConfig.setup(shouldCheckForUpdatesByDefault: false);
  StrokeOptionsExtension.setDefaults();
  var selected = false;
  runApp(
    MaterialApp(
      home: Scaffold(
        body: Row(
          mainAxisAlignment: MainAxisAlignment.spaceEvenly,
          children: [
            for (final mib in [20, 100, 200])
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () {
                    if (selected) return;
                    selected = true;
                    unawaited(_guard(() => _open(support, mib)));
                  },
                  child: Center(child: Text('$mib MiB · synthetic course')),
                ),
              ),
          ],
        ),
      ),
    ),
  );
  _mark('choose');
}

Future<void> _open(Directory support, int mib) async {
  _mark('prepare mib=$mib');
  await stows.customDataDir.waitUntilRead();
  _check(stows.customDataDir.value == null, 'custom library');
  final root = await FileManager.getDefaultDocumentsDirectory();
  _check(root.startsWith('${support.parent.parent.path}/'), 'document sandbox');
  final store = NoteFileGroupStore(Directory(root));
  final count = switch (mib) {
    20 => 100,
    100 => 200,
    _ => 300,
  };
  final path = '/Probe $mib ${_now()}';
  final folder = await support.createTemp('foreground-');
  final course = File('${folder.path}/background.pdf');
  await Isolate.run(() => writeCoursePdf(course, count, imagesMiB: mib));
  final info = makeCourse(course, List.generate(count, (i) => i));
  final seed = await commitCourse(store, info, path: path);
  info.dispose();
  await course.delete();
  app.App.initialLocation = RoutePaths.editFilePath(path);
  await app.appRunner([]);
  _check(
    FileManager.documentsDirectory == root && FileManager.useLocalNoteGroups,
    'test storage',
  );
  await stows.editorFingerDrawing.waitUntilRead();
  stows.editorFingerDrawing.value = true;
  final probe = _Exercise(store, folder, seed, count, mib);
  FileManager.onDriveCommit =
      (snapshot, {required created, required urgent}) async {
        if (snapshot.noteId != seed.noteId || snapshot.path != path) return;
        _mark('local v=${snapshot.version} urgent=$urgent');
        if (probe.started) await probe.queue(snapshot);
      };
  HardwareKeyboard.instance.addHandler((event) {
    if (event is! KeyDownEvent) return false;
    switch (event.logicalKey) {
      case LogicalKeyboardKey.f7:
        stows.editorFingerDrawing.value = !stows.editorFingerDrawing.value;
        _mark('finger=${stows.editorFingerDrawing.value}');
        return true;
      case LogicalKeyboardKey.f8:
      case LogicalKeyboardKey.f9:
        if (probe.started) return false;
        unawaited(
          _guard(() => probe.begin(event.logicalKey == LogicalKeyboardKey.f9)),
        );
        return true;
      case LogicalKeyboardKey.f10:
        if (!probe.started || probe.finishing) return false;
        unawaited(_guard(probe.finish));
        return true;
      default:
        return false;
    }
  });
  _mark('ready mib=$mib pages=$count');
}

class _Exercise {
  new(this.store, this.folder, this.seed, this.pages, this.mib);
  final NoteFileGroupStore store;
  final Directory folder;
  final NoteSnapshot seed;
  final int pages, mib;
  late final File db = noteIndexFile(store);
  late final NoteLibrary library = (
    account: seed.noteId,
    library: DriveSpace.sample.key,
  );
  late final remote = CourseReceiver(folder, mib, holdFirstTransfer: true);
  late final api = DriveApi(
    MockClient(remote.handle),
    ({rejectedToken}) async => 'test-only',
  );
  NoteMetadataIndex _index() => NoteMetadataIndex(db);
  late final _publisher = PairedNotePublisher(
    api: api,
    library: library,
    space: DriveSpace.sample,
    store: store,
    openIndex: _index,
    accountActive: () => true,
  );
  late final coordinator = NoteSyncCoordinator(
    openIndex: _index,
    library: library,
    output: null,
    canPublish: () => true,
    publish: (claim, prior, checkpoint) async {
      _check(
        claim.snapshot.noteId == seed.noteId &&
            claim.snapshot.path == seed.path,
        'input',
      );
      final role = claim.key.output.name;
      _mark('start output=$role v=${claim.version}');
      final result = await _publisher.publish(claim, prior, checkpoint);
      _mark('receipt output=$role v=${claim.version}');
      return result;
    },
  );
  var started = false, finishing = false, active = false;
  late Future<bool> first;
  Future<void> queue(NoteSnapshot version) async {
    if (!active) return;
    final scope = library;
    await runNoteIndex(db, (index) {
      final prior = index.versionForStore(scope, version.noteId);
      if (prior != null && prior >= version.version) return;
      index.record(
        scope,
        version,
        now: _now(),
        enqueueSource: true,
        enqueueReadingCopy: true,
        delay: Duration.zero,
      );
    });
    _mark('queue v=${version.version}');
  }

  Future<void> begin(bool run) async {
    started = true;
    active = run;
    final current = (await store.open(seed.path))!;
    _check(
      current.version == 1 && current.digest == seed.digest,
      'non-pristine seed',
    );
    if (!run) {
      _mark('control');
      return;
    }
    await queue(current);
    first = coordinator.runOne();
  }

  Future<void> finish() async {
    finishing = true;
    final latest = (await store.open(seed.path))!;
    _check(latest.version > 1, 'no committed strokes');
    await store.verifyInstalled(latest);
    final local = await SnapshotDocument.open(store, latest);
    final strokes = _count(local);
    _mark('readback v=${latest.version} strokes=$strokes');
    _check(strokes == 10, 'expected 8 new strokes plus 2 originals');
    if (active) {
      _check(await first, 'missing first upload');
      await queue(latest);
      for (int n = 0; n < 4; n++) {
        if (!await coordinator.runOne()) break;
      }
      final index = _index();
      try {
        final note = index.notes(library).single;
        final jobs = index.queue(library);
        _mark(
          'versions local=${note["local_version"]} source=${note["source_version"]} pdf=${note["pdf_version"]} pending=${jobs.length}',
        );
        _check(
          jobs.isEmpty &&
              note['local_version'] == latest.version &&
              note['source_version'] == latest.version &&
              note['pdf_version'] == latest.version,
          'receipt versions',
        );
      } finally {
        index.close();
        coordinator.dispose();
        api.close();
      }
      _check(
        remote.commits == 3 &&
            remote.managed.length == 2 &&
            remote.source.version == 2 &&
            remote.pdf.version == 1,
        'unexpected client history',
      );
      for (final output in remote.managed) {
        _check(
          output.tags['saberGroup'] == latest.digest &&
              output.tags['saberVersion'] == '${latest.version}',
          'stale publication',
        );
      }
      final extract = await folder.createTemp('unpack-');
      final parts = await readSnapshotSba(
        remote.sourceFile,
        extract,
        expectedDigest: latest.digest,
      );
      final restored = await SnapshotDocument.read(parts);
      _check(_count(restored) == strokes, 'lost strokes');
      final doc = await PdfDocument.openFile(remote.pdfFile.path);
      try {
        final text = await doc.pages.first.loadText();
        _check(
          doc.pages.length == pages &&
              text != null &&
              text.fullText.contains('Topic 1 vector text'),
          'reading copy',
        );
      } finally {
        await doc.dispose();
      }
      _mark(
        'verified pages=$pages commits=${remote.commits} chunks=${remote.chunks} bytes=${remote.bytes}',
      );
    }
    await folder.delete(recursive: true);
    _mark('PASS mib=$mib active=$active strokes=$strokes v=${latest.version}');
  }

  int _count(SnapshotDocument document) {
    final first = document.page(0);
    try {
      return first.pages.single.strokes.length;
    } finally {
      first.dispose();
    }
  }
}

// SimDrive retains its HTTP directory, id, ETag and query handling. Only the
// media are streamed to the fixture's private scratch folder instead of RAM.
// One writer, no retries injected here. Socket-loss cases have a separate test.
class _Received extends SimFile {
  new(
    String id,
    String name,
    String parent,
    String mime,
    Map<String, String> tags,
    this.file,
  ) : super(id, name, parent, mime, tags, Uint8List(0));
  final File file;
  late final DriveFingerprint hash;
  @override
  Map<String, dynamic> get metadata => {
    ...super.metadata,
    'size': '${hash.size}',
    'sha256Checksum': hash.sha256Hex,
    'md5Checksum': hash.md5Hex,
  };
}

class CourseReceiver extends SimDrive {
  new(this.folder, this.mib, {required this.holdFirstTransfer});
  final Directory folder;
  final int mib;
  final bool holdFirstTransfer;
  File get sourceFile => (source as _Received).file;
  File get pdfFile => (pdf as _Received).file;
  late _Received _target;
  late RandomAccessFile sink;
  late int total;
  var offset = 0, bytes = 0;
  late String session;
  @override
  Future<http.Response> handle(http.Request request) async {
    _check(
      request.headers['Authorization'] == 'Bearer test-only',
      'mock authorization',
    );
    if (request.method != 'PUT') {
      final result = await super.handle(request);
      if (request.url.queryParameters['uploadType'] == 'resumable' &&
          result.statusCode == 200) {
        final body = jsonDecode(request.body) as Map;
        final id = body['id'] as String? ?? request.url.pathSegments.last;
        final previous = files[id];
        _target = _Received(
          id,
          body['name'] as String,
          (body['parents'] as List?)?.single as String? ?? previous!.parent,
          request.headers['X-Upload-Content-Type']!,
          Map<String, String>.from(body['appProperties'] as Map),
          File('${folder.path}/received-$sessions'),
        )..version = (previous?.version ?? 0) + 1;
        total = int.parse(request.headers['X-Upload-Content-Length']!);
        session = result.headers['location']!;
        offset = 0;
        sink = await _target.file.open(mode: FileMode.write);
      }
      return result;
    }
    final data = request.bodyBytes;
    final end = offset + data.length;
    _check(
      request.url.toString() == session &&
          request.headers['Content-Range'] ==
              'bytes $offset-${end - 1}/$total' &&
          end <= total,
      'chunk mismatch',
    );
    if (offset == 0)
      _mark(
        'transfer n=$sessions role=${_target.tags["saberPhase1"]} v=${_target.tags["saberVersion"]} bytes=$total',
      );
    // A fixed delay per chunk for the initial transfer keeps the gestures
    // inside a known interval. It is not a throughput measurement.
    if (holdFirstTransfer && sessions == 1)
      await Future<void>.delayed(Duration(milliseconds: 24000 ~/ mib));
    await sink.writeFrom(data);
    offset = end;
    bytes += data.length;
    chunks++;
    if (offset < total)
      return http.Response('', 308, headers: {'range': 'bytes=0-${end - 1}'});
    await sink.close();
    _target.hash = await DriveFingerprint.ofFile(_target.file.path);
    _check(
      _target.hash.size == total &&
          _target.hash.sha256Hex == _target.tags['saberSha256'],
      'digest',
    );
    files[_target.id] = _target;
    commits++;
    _mark('receive n=$sessions total=$total chunks=$chunks');
    return http.Response.bytes(
      utf8.encode(jsonEncode(_target.metadata)),
      200,
      headers: {'etag': _target.etag, 'content-type': 'application/json'},
    );
  }
}

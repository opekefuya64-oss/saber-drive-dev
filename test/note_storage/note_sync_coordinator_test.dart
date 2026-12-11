import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/queued_drive_sample.dart';
import 'package:saber/data/note_storage/drive_note_source_publisher.dart';
import 'package:saber/data/note_storage/local_note_index.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_sync_coordinator.dart';

const library = (account: 'account', library: 'lab');

void main() {
  late Directory directory;
  late NoteFileGroupStore store;
  late NoteMetadataIndex index;
  late _Drive drive;
  late DriveApi api;
  late int now;
  late NoteSyncCoordinator runner;

  Future<String> commit(int body) async {
    final previous = await store.open('/sample');
    final snapshot = await store.commit('/sample', [
      (file: null, bytes: [body]),
      (file: null, bytes: List<int>.filled(290000, 95)),
    ], expected: previous);
    return index.record(library, snapshot, now: now, enqueueSource: true);
  }

  NoteSyncCoordinator createRunner({bool Function()? enabled}) =>
      NoteSyncCoordinator(
        openIndex: () => NoteMetadataIndex(File('${directory.path}/index.db')),
        library: library,
        publish: DriveNoteSourcePublisher(
          api: api,
          store: store,
          accountId: 'account',
          sourceFolderId: 'source',
        ).publish,
        canPublish: enabled ?? () => true,
        clock: () => now,
      );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('saber-queued-source-');
    store = NoteFileGroupStore(directory);
    index = NoteMetadataIndex(File('${directory.path}/index.db'));
    drive = _Drive();
    api = DriveApi(
      MockClient(drive.handle),
      ({rejectedToken}) async => 'synthetic-token',
      chunkSize: 256 * 1024,
      pause: (_) async {},
    );
    now = 0;
    runner = createRunner();
  });

  tearDown(() async {
    runner.dispose();
    api.close();
    index.close();
    await directory.delete(recursive: true);
  });

  test('queue uses persisted debounce and uploads a restorable SBA', () async {
    final note = await commit(3);
    now = 5999;
    expect(await runner.runOne(), isFalse);
    now++;
    expect(await runner.runOne(), isTrue);
    expect(index.readNote(library, note)?['source_version'], 1);
    final file = drive.files.values.single;
    final archive = ZipDecoder().decodeBytes(file.bytes, verify: true);
    expect(archive.files.map((member) => member.name), [
      'main.sbn2',
      'main.sbn2.0',
    ]);
    expect(archive.files.first.content, [3]);
    expect(archive.files.last.size, 290000);
  });

  test('lost commit acknowledgement reconciles the same reserved id', () async {
    final note = await commit(4);
    now = 6000;
    drive.loseCommit = true;
    expect(await runner.runOne(), isTrue);
    expect(index.readNote(library, note)?['source_version'], 0);
    expect(drive.files, hasLength(1));
    now += 2000;
    expect(await runner.runOne(), isTrue);
    expect(index.readNote(library, note)?['source_version'], 1);
    expect(drive.reserved, 1);
    expect(drive.sessions, hasLength(1));
  });

  test('lost chunk acknowledgement resumes from the server offset', () async {
    final note = await commit(5);
    now = 6000;
    drive.loseChunk = true;
    expect(await runner.runOne(), isTrue);
    now += 2000;
    expect(await runner.runOne(), isTrue);
    expect(drive.offsets, [0, 256 * 1024]);
    expect(drive.statusQueries, 1);
    expect(index.readNote(library, note)?['source_version'], 1);
  });

  test(
    'reopens a synthetic head committed immediately before outbox loss',
    () async {
      final lab = QueuedDriveSample(directory, 'synthetic-identity');
      await lab.activate();
      await lab.configureSourceFolder('source');
      final snapshot = await lab.store.commit('/synthetic-ink', [
        (file: null, bytes: [1]),
      ], expected: null);
      expect(noteIndexFile(lab.store).existsSync(), isFalse);

      final reopened = QueuedDriveSample(directory, 'synthetic-identity');
      expect(await reopened.pump(api), isTrue);
      final db = NoteMetadataIndex(noteIndexFile(lab.store));
      try {
        expect(db.versionForStore(lab.library, snapshot.noteId), 1);
        expect(db.nextWake(lab.library), isNotNull);
      } finally {
        db.close();
      }
      expect(drive.reserved, 0);
    },
  );

  test('remote external modification freezes publication, retaining both versions locally', () async {
    final note = await commit(6);
    now = 6000;
    await runner.runOne();
    drive.files.values.single.version++;
    await commit(7);
    now = 12000;
    expect(await runner.runOne(), isTrue);
    expect(drive.files, hasLength(1));
    expect(index.readNote(library, note)?['source_version'], 1);
    expect(index.readNote(library, note)?['local_version'], 2);
    expect(index.nextWake(library), isNull);
  });

  test(
    'worker waits for the active job and later publishes the new version',
    () async {
      final note = await commit(8);
      now = 6000;
      final entered = Completer<void>();
      final unblock = Completer<void>();
      drive.beforeNextChunk = () {
        entered.complete();
        return unblock.future;
      };
      final foreground = runner.runOne();
      await entered.future;
      final worker = createRunner();
      try {
        expect(await commit(9), note);
        expect(await worker.runOne(), isFalse);
      } finally {
        unblock.complete();
        await foreground;
      }
      expect(index.readNote(library, note)?['source_version'], 1);
      expect(index.readNote(library, note)?['local_version'], 2);
      expect(drive.reserved, 1);
      now += 6000;
      try {
        expect(await worker.runOne(), isTrue);
      } finally {
        worker.dispose();
      }
      expect(index.readNote(library, note)?['source_version'], 2);
      expect(drive.files, hasLength(2));
    },
  );

  test(
    'switching the active account during setup stops before sending media',
    () async {
      final note = await commit(9);
      now = 6000;
      var active = true;
      drive.onOpenSession = () => active = false;
      final oldAccount = createRunner(enabled: () => active);
      try {
        await oldAccount.runOne();
      } finally {
        oldAccount.dispose();
      }
      expect(drive.offsets, isEmpty);
      expect(index.readNote(library, note)?['source_version'], 0);
      expect(index.claim((account: 'other', library: 'lab'), 990000), isNull);
    },
  );
}

class _Media {
  _Media(this.id, this.properties);

  final String id;
  final Map<String, dynamic> properties;
  final bytes = <int>[];
  var version = 1;

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': 'sample.sba',
    'mimeType': 'application/octet-stream',
    'parents': ['source'],
    'version': '$version',
    'headRevisionId': 'r$version',
    'size': '${bytes.length}',
    'sha256Checksum': sha256.convert(bytes).toString(),
    'appProperties': properties,
  };
}

class _Drive {
  final files = <String, _Media>{};
  final sessions = <String, _Media>{};
  final offsets = <int>[];
  var reserved = 0;
  var statusQueries = 0;
  var loseCommit = false;
  var loseChunk = false;
  Future<void> Function()? beforeNextChunk;
  void Function()? onOpenSession;

  http.Response _json(Object object) => http.Response(jsonEncode(object), 200);

  Future<http.Response> handle(http.Request request) async {
    final path = request.url.path;
    if (path.endsWith('/generateIds'))
      return _json({
        'ids': ['test_${++reserved}'],
      });
    if (request.method == 'GET') {
      final id = request.url.pathSegments.last;
      if (id == 'source') {
        return _json({
          'id': id,
          'name': 'Source',
          'mimeType': driveFolderMime,
          'version': '1',
          'appProperties': {'saberPhase1': 'source'},
        });
      }
      final value = files[id];
      return value == null ? http.Response('', 404) : _json(value.toJson());
    }
    if (request.method == 'POST') {
      final payload = jsonDecode(request.body) as Map<String, dynamic>;
      final id = payload['id'] as String;
      if (files.containsKey(id)) return http.Response('', 409);
      final session = 'session${sessions.length + 1}';
      sessions[session] = _Media(
        id,
        payload['appProperties'] as Map<String, dynamic>,
      );
      onOpenSession?.call();
      return http.Response(
        '',
        200,
        headers: {
          'location':
              'https://www.googleapis.com/upload/drive/v3/files?upload_id=$session',
        },
      );
    }
    if (request.method != 'PUT') throw StateError('Unexpected request');
    final file = sessions[request.url.queryParameters['upload_id']]!;
    final range = request.headers['content-range']!;
    http.Response offset() => http.Response(
      '',
      308,
      headers: {
        if (file.bytes.isNotEmpty) 'range': 'bytes=0-${file.bytes.length - 1}',
      },
    );
    if (range.startsWith('bytes */')) {
      statusQueries++;
      return files.containsKey(file.id) ? _json(file.toJson()) : offset();
    }
    if (beforeNextChunk case final callback?) {
      beforeNextChunk = null;
      await callback();
    }
    final parts = RegExp(r'bytes (\d+)-(\d+)/(\d+)').firstMatch(range)!;
    final start = int.parse(parts.group(1)!);
    expect(start, file.bytes.length);
    offsets.add(start);
    file.bytes.addAll(request.bodyBytes);
    if (loseChunk) {
      loseChunk = false;
      throw http.ClientException('lost synthetic chunk response');
    }
    if (file.bytes.length < int.parse(parts.group(3)!)) return offset();
    files[file.id] = file;
    if (loseCommit) {
      loseCommit = false;
      throw http.ClientException('lost synthetic final response');
    }
    return _json(file.toJson());
  }
}

import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:bson/bson.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_source_archive.dart';

Uint8List noteBody(int inkX) {
  final bson = BsonCodec.serialize({
    'v': 19,
    'ni': 1,
    'z': [
      {
        'w': 640.0,
        'h': 480.0,
        'b': {
          'e': '.pdf',
          'a': 0,
          'i': 0,
          'id': 0,
          'x': 0.0,
          'y': 0.0,
          'w': 640.0,
          'h': 480.0,
        },
      },
    ],
    'l': inkX,
  });
  return bson.byteList;
}

void writeLecturePdf(File target, int mebibytes) {
  final bytes = mebibytes * 1024 * 1024;
  final pageCount = mebibytes;
  final block = Uint8List(64 * 1024);
  final random = Random(8211);
  for (var i = 0; i < block.length; i++) {
    block[i] = random.nextInt(256);
  }
  final file = target.openSync(mode: FileMode.write);
  final offsets = <int>[0];
  void emit(String text) => file.writeStringSync(text);
  void start(int id) {
    if (id != offsets.length) throw StateError('Unexpected PDF object number');
    offsets.add(file.positionSync());
    emit('$id 0 obj\n');
  }

  try {
    emit('%PDF-1.4\n');
    start(1);
    emit('<< /Type /Catalog /Pages 2 0 R >>\nendobj\n');
    start(2);
    final pages = [for (var i = 0; i < pageCount; i++) '${4 + 3 * i} 0 R'];
    emit(
      '<< /Type /Pages /Count $pageCount /Kids [${pages.join(' ')}] >>\nendobj\n',
    );
    start(3);
    emit('<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>\nendobj\n');
    for (var page = 0; page < pageCount; page++) {
      final id = 4 + page * 3;
      start(id);
      emit(
        '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 640 480] '
        '/Resources << /Font << /F 3 0 R >> /XObject << /Im ${id + 1} 0 R >> >> '
        '/Contents ${id + 2} 0 R >>\nendobj\n',
      );
      start(id + 1);
      const width = 640;
      final rows = (bytes ~/ pageCount) ~/ (width * 3);
      var length = rows * width * 3;
      emit(
        '<< /Type /XObject /Subtype /Image /Width $width /Height $rows '
        '/ColorSpace /DeviceRGB /BitsPerComponent 8 /Length $length >>\nstream\n',
      );
      while (length > 0) {
        final count = min(length, block.length);
        file.writeFromSync(block, 0, count);
        length -= count;
      }
      emit('\nendstream\nendobj\n');
      start(id + 2);
      final content =
          'q 600 0 0 400 20 40 cm /Im Do Q BT /F 14 Tf 20 455 Td '
          '(Synthetic lecture page ${page + 1}) Tj ET\n';
      emit(
        '<< /Length ${content.length} >>\nstream\n${content}endstream\nendobj\n',
      );
    }
    final xref = file.positionSync();
    emit('xref\n0 ${offsets.length}\n0000000000 65535 f \n');
    for (final offset in offsets.skip(1)) {
      emit('${offset.toString().padLeft(10, '0')} 00000 n \n');
    }
    emit(
      'trailer\n<< /Size ${offsets.length} /Root 1 0 R >>\nstartxref\n$xref\n%%EOF\n',
    );
    file.flushSync();
  } finally {
    file.closeSync();
  }
}

// wchar counts bytes submitted to write calls, including on a WSL tmpfs.
// Physical writes depend on the filesystem and are not measured by this probe.
int writeBytes() {
  final line = File('/proc/self/io')
      .readAsLinesSync()
      .singleWhere((line) => line.startsWith('wchar:'));
  return int.parse(line.split(':').last.trim());
}

Future<int> mockTransfer(File file) async {
  var received = 0;
  final length = await file.length();
  final drive = DriveApi(
    MockClient((request) async {
      received += request.bodyBytes.length;
      if (received == length) return http.Response('', 200);
      return http.Response(
        '',
        308,
        headers: {'range': 'bytes=0-${received - 1}'},
      );
    }),
    ({rejectedToken}) async => 'synthetic-token',
  );
  final session = DriveApi.uploadSession(
    'https://www.googleapis.com/upload/drive/v3/files?upload_id=performance-fixture',
  );
  final input = await file.open();
  try {
    int? offset = 0;
    while (offset != null) {
      final start = offset;
      final bytes = await input.read(min(drive.chunkSize, length - start));
      offset = await drive.uploadPart(
        session,
        length,
        start: start,
        bytes: bytes,
      );
    }
  } finally {
    drive.close();
    await input.close();
  }
  if (received != length) throw StateError('Unexpected transport length');
  return received;
}

Future<void> benchmark() async {
  stdout.writeln(
    'target_mib,pdf_bytes,first_commit_ms,first_write_call_bytes,ink_commit_ms,ink_write_call_bytes,sba_ms,sba_bytes,sba_write_call_bytes,mock_upload_bytes,peak_rss_delta_kib',
  );
  for (final size in [20, 100, 200]) {
    final fixture = await Directory.systemTemp.createTemp('saber-probe-');
    final beforeRss = ProcessInfo.currentRss;
    var peak = beforeRss;
    final sampler = Timer.periodic(const Duration(milliseconds: 30), (_) {
      peak = max(peak, ProcessInfo.currentRss);
    });
    try {
      final input = File('${fixture.path}/lecture.pdf');
      writeLecturePdf(input, size);
      final store = NoteFileGroupStore(Directory('${fixture.path}/notes'));
      var before = writeBytes();
      final timer = Stopwatch()..start();
      final first = await store.commit('/class', [
        (file: null, bytes: noteBody(23)),
        (file: input, bytes: null),
      ], expected: null);
      final initialTime = timer.elapsedMilliseconds;
      final initialBytes = writeBytes() - before;
      before = writeBytes();
      timer.reset();
      final second = await store.commit('/class', [
        (file: null, bytes: noteBody(30)),
        (file: store.member(first, 1), bytes: null),
      ], expected: first);
      final saveTime = timer.elapsedMilliseconds;
      final saveBytes = writeBytes() - before;
      final archive = File('${fixture.path}/source.sba');
      before = writeBytes();
      timer.reset();
      await writeSnapshotSba(store, second, archive);
      final elapsed = timer.elapsedMilliseconds;
      final archiveWrites = writeBytes() - before;
      final length = await archive.length();
      final transferred = await mockTransfer(archive);
      stdout.writeln(
        [
          size,
          await input.length(),
          initialTime,
          initialBytes,
          saveTime,
          saveBytes,
          elapsed,
          length,
          archiveWrites,
          transferred,
          (peak - beforeRss) ~/ 1024,
        ].join(','),
      );
    } finally {
      sampler.cancel();
      await fixture.delete(recursive: true);
    }
  }
}

Future<void> interrupt(String path, NoteCommitStage failure) async {
  final directory = Directory(path);
  final store = NoteFileGroupStore(directory);
  final old = await store.commit('/probe', [
    (file: null, bytes: [1]),
    (file: null, bytes: [4]),
  ], expected: null);
  final interrupted = NoteFileGroupStore(
    directory,
    afterStage: (stage) {
      if (stage == failure) exit(73);
    },
  );
  await interrupted.commit('/probe', [
    (file: null, bytes: [2]),
    (file: null, bytes: [9]),
  ], expected: old);
  throw StateError('Process did not hit the selected interruption');
}

Future<void> recover(String path) async {
  final store = NoteFileGroupStore(Directory(path));
  await store.recoverAll();
  final recovered = (await store.open('/probe'))!;
  await store.verify(recovered);
  if (recovered.version != 2 ||
      File('$path/probe.sbn2').readAsBytesSync().single != 2 ||
      File('$path/probe.sbn2.0').readAsBytesSync().single != 9) {
    throw StateError('Interrupted file group did not recover');
  }
  stdout.writeln('Recovered immutable version ${recovered.version}');
}

Future<void> main(List<String> args) => switch (args.firstOrNull) {
  'benchmark' => benchmark(),
  'interrupt' => interrupt(args[1], NoteCommitStage.values.byName(args[2])),
  'recover' => recover(args[1]),
  _ => throw ArgumentError('Use benchmark, interrupt, or recover'),
};

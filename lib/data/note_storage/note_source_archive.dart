import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';

/// .sba remains ordinary ZIP. Store PDF/image attachments without recompression
/// so the encoder writes them in bounded chunks. The archive is reproducible
/// for a given immutable snapshot.
Future<void> writeSnapshotSba(
  NoteFileGroupStore files,
  NoteSnapshot snapshot,
  File destination,
) async {
  await files.verify(snapshot);
  final inputs = [
    for (var i = 0; i < snapshot.members.length; i++)
      files.member(snapshot, i).path,
  ];
  final outputPath = destination.path;
  await Isolate.run(() {
    final output = OutputFileStream(outputPath);
    final encoder = ZipEncoder()
      ..startEncode(output, modified: DateTime.utc(2000));
    try {
      for (final (i, path) in inputs.indexed) {
        final stream = InputFileStream(path);
        try {
          final member = ArchiveFile.stream(
            i == 0 ? 'main.sbn2' : 'main.sbn2.${i - 1}',
            stream,
          );
          if (i != 0 || stream.length > 1024 * 1024) {
            member.compression = CompressionType.none;
          }
          encoder.add(member);
        } finally {
          stream.closeSync();
        }
      }
      encoder.endEncode();
    } finally {
      output.closeSync();
    }
  });
}

import 'dart:io';
import 'dart:isolate';

import 'package:archive/archive_io.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_source_limits.dart';

/// .sba remains ordinary ZIP. Store PDF/image attachments without recompression
/// so the encoder writes them in bounded chunks. The archive is reproducible
/// for a given immutable snapshot.
Future<void> writeSnapshotSba(
  NoteFileGroupStore files,
  NoteSnapshot snapshot,
  File destination,
) async {
  checkSourceMembers(snapshot.members);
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
          final member = ArchiveFile.stream(sourceMemberName(i), stream);
          if (i != 0 || stream.length > maxCompressedBodyBytes) {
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
    checkSourceLength(File(outputPath).lengthSync());
  });
}

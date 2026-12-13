import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:saber/data/editor/windows_close_guard.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_source_reader.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';
import 'package:uuid/uuid.dart';

/// Restore a user-picked SBA into an unused path, independently of Drive.
Future<NoteSnapshot> importWindowsArchive({
  required File archive,
  required String path,
  required NoteFileGroupStore store,
  required void Function() check,
  required Future<void> Function(NoteSnapshot) installed,
}) => WindowsCloseGuard.instance.protect(() async {
  check();
  final folder = Directory(p.join(store.directory.path, 'downloads'));
  await folder.create(recursive: true);
  if (FileSystemEntity.isLinkSync(folder.path)) {
    throw const FileSystemException('Unsafe staging location');
  }
  final work = await folder.createTemp('restore-${const Uuid().v4()}-');
  try {
    final input = await unpackLocalArchive(archive, work);
    final doc = await SnapshotDocument.read(input.files);
    await doc.validateForRestore();
    check();
    final result = await store.installRestore(
      path: path,
      storeId: const Uuid().v4(),
      version: 1,
      expectedDigest: input.digest,
      parts: input.files,
      downloadDirectory: work,
      beforeCommit: check,
    );
    await store.verifyInstalled(result);
    check();
    await installed(result);
    return result;
  } finally {
    if (work.existsSync()) await work.delete(recursive: true);
  }
});

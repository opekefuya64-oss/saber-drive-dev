import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_sync_coordinator.dart';

/// Local records are deliberately isolated from authenticated Drive libraries.
/// Phase 2 does not transfer ownership of an existing notebook to an account.
const localOnlyLibrary = (account: 'local-only', library: 'default');

File noteIndexFile(NoteFileGroupStore store) =>
    File(p.join(store.directory.path, 'index.sqlite'));

NoteFileGroupStore localNoteGroups(Directory root) {
  final database = noteIndexFile(NoteFileGroupStore(root));
  return NoteFileGroupStore(
    root,
    onRetired: (path, storeId) async {
      if (!database.existsSync()) return;
      final owner = await _driveOwner(database);
      await runNoteIndex(
        database,
        (index) => index.retireLocalPath(
          localOnlyLibrary,
          path,
          storeId,
          owner: owner,
        ),
      );
    },
  );
}

Future<NoteLibrary?> _driveOwner(File database) async {
  final marker = File(p.join(database.parent.path, 'drive-owner'));
  return marker.existsSync()
      ? (account: await marker.readAsString(), library: DriveSpace.personal.key)
      : null;
}

/// A real editor open counts as access. Thumbnail rendering, catalog scans
/// and background exports must not make old notes look recently read.
Future<void> recordEditorAccess(
  File database,
  String path,
  String? storeId,
  int now,
) async {
  if (!database.existsSync()) return;
  final owner = await _driveOwner(database);
  await runNoteIndex(database, (index) {
    for (final library in [localOnlyLibrary, ?owner]) {
      final row = index.noteAt(library, path);
      if (row == null ||
          (row['store_id'] != storeId &&
              !(library == localOnlyLibrary && row['store_id'] == null))) {
        continue;
      }
      if (library == owner && storeId == null) continue;
      index.touch(library, row['id'] as String, now);
    }
  });
}

Future<void> reindexFileMove(File database, String from, String to) async {
  if (!database.existsSync()) return;
  await runNoteIndex(
    database,
    (index) => index.moveRegisteredPath(localOnlyLibrary, from, to),
  );
}

Future<T> runNoteIndex<T>(
  File file,
  T Function(NoteMetadataIndex index) action,
) async {
  await file.parent.create(recursive: true);
  final path = file.path;
  return Isolate.run(() {
    final index = NoteMetadataIndex(File(path));
    try {
      return action(index);
    } finally {
      index.close();
    }
  });
}

Future<void> recordLocalSnapshot(
  File database,
  NoteSnapshot snapshot, {
  bool urgent = false,
}) => runNoteIndex(database, (index) {
  final now = DateTime.now().millisecondsSinceEpoch;
  final id = index.record(
    localOnlyLibrary,
    snapshot,
    now: now,
    enqueueSource: true,
    delay: sourceDelay(snapshot),
  );
  if (urgent) index.requestNow(localOnlyLibrary, id, now);
});

Future<void> reindexFolderMove(
  File database,
  String from,
  String to,
  List<NoteSnapshot> snapshots,
) async {
  if (!database.existsSync() && snapshots.isEmpty) return;
  final now = DateTime.now().millisecondsSinceEpoch;
  await runNoteIndex(database, (index) {
    index.renameUnadopted(localOnlyLibrary, from, to);
    for (final snapshot in snapshots) {
      index.record(
        localOnlyLibrary,
        snapshot,
        now: now,
        enqueueSource: true,
        delay: sourceDelay(snapshot),
      );
    }
  });
}

Future<void> rebuildLocalIndex(
  NoteFileGroupStore store,
  Iterable<String> existingNotes,
) async {
  final database = noteIndexFile(store);
  final paths = existingNotes.toList();
  final snapshots = await store.committedHeads().toList();
  if (paths.isEmpty && snapshots.isEmpty) return;
  final now = DateTime.now().millisecondsSinceEpoch;
  final known = await runNoteIndex(database, (index) {
    final versions = <String, int>{};
    for (final snapshot in snapshots) {
      versions[snapshot.noteId] =
          index.versionForStore(localOnlyLibrary, snapshot.noteId) ?? 0;
    }
    return versions;
  });
  for (final snapshot in snapshots) {
    if (snapshot.version > (known[snapshot.noteId] ?? 0)) {
      await store.verify(snapshot);
    }
    await recordLocalSnapshot(database, snapshot);
  }
  await runNoteIndex(database, (index) {
    for (final path in paths) {
      index.registerPath(localOnlyLibrary, path, now);
    }
  });
}

import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart' show mapEquals;
import 'package:path/path.dart' as p;
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_catalog.dart';
import 'package:saber/data/drive/drive_restore.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/drive/drive_workspace.dart';
import 'package:saber/data/note_storage/local_note_index.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_source_limits.dart';
import 'package:uuid/uuid.dart';

enum LibraryState {
  local,
  remote,
  restoring,
  pending,
  uploading,
  partial,
  synced,
  conflict,
  error,
}

typedef LibraryItem = ({
  String id,
  String path,
  int local,
  int source,
  int pdf,
  bool pinned,
  LibraryState state,
  String? error,
  int bytes,
  int? accessed,
});

/// Account-scoped reader with no upload method. Lists load from SQLite first.
/// A refresh never constructs remote folders or writes placeholders.
class DriveLibrary {
  const new({
    required this.workspace,
    required this.createClient,
    required this.isCurrent,
  });

  final DriveWorkspace workspace;
  final DriveApi Function() createClient;
  final bool Function() isCurrent;

  void check() {
    if (!isCurrent() || !workspace.active) {
      throw const DriveFailure(
        DriveFailureCode.authorization,
        'Account changed',
      );
    }
  }

  Future<T> _withTree<T>(Future<T> Function(DriveTree tree) action) async {
    check();
    await workspace.prepare();
    check();
    final client = createClient();
    try {
      final index = workspace.openIndex();
      try {
        final tree = DriveTree(
          api: client,
          index: index,
          library: workspace.library,
          space: workspace.space,
          check: check,
        );
        final result = await action(tree);
        check();
        return result;
      } finally {
        index.close();
      }
    } finally {
      client.close();
    }
  }

  Future<int> recover() => _withTree(
    (tree) =>
        DriveRestore(tree: tree, store: workspace.store).recoverInstalled(),
  );

  Future<int> refresh() => _withTree((tree) async {
    await DriveRestore(tree: tree, store: workspace.store).recoverInstalled();
    return DriveCatalog(tree: tree).refresh();
  });

  Future<NoteSnapshot> open(
    String id, {
    bool Function()? cancelled,
    void Function(RestoreStep, int, int)? progress,
  }) => _withTree(
    (tree) => DriveRestore(
      tree: tree,
      store: workspace.store,
      cancelled: cancelled,
      progress: progress,
    ).open(id),
  );

  /// A Windows preview never downloads a source archive or creates a note.
  /// Verify both catalog receipts, so an old PDF is not presented as the
  /// latest source. These reads are checks, not atomic remote preconditions.
  Future<void> viewSamplePdf(
    String id,
    Future<void> Function(File pdf) view, {
    bool Function()? cancelled,
    void Function(int received, int total)? progress,
  }) async {
    if (!workspace.reader || workspace.space != DriveSpace.sample) {
      throw changedDriveItem;
    }
    void ensure() {
      check();
      if (cancelled?.call() ?? false) throw const DriveDownloadCancelled();
    }

    Directory? work;
    try {
      final file = await _withTree((tree) async {
        ensure();
        final note = tree.index.readNote(tree.library, id);
        if (note == null ||
            note['source_issue'] != null ||
            note['pdf_issue'] != null ||
            note['pdf_version'] != note['source_version']) {
          throw changedDriveItem;
        }
        final path = note['path'] as String;
        final roots = await tree.roots(create: false);
        Future<DriveFile> expected(NoteOutput output) async {
          ensure();
          final receipt = tree.index.verified((
            library: tree.library,
            noteId: id,
            output: output,
          ));
          if (receipt == null ||
              receipt['path'] != path ||
              receipt['group'] != note['digest'] ||
              receipt['noteVersion'] != note['source_version'] ||
              (receipt['size'] as int) > maxSourceBytes ||
              receipt['parent'] !=
                  await tree.directory(roots, path, output, create: false)) {
            throw changedDriveItem;
          }
          final remote = await tree.api.metadata(receipt['id'] as String);
          if (remote == null || remote.properties['saberNote'] != id) {
            throw changedDriveItem;
          }
          DriveCatalog.validate(remote, DriveSpace.sample, output);
          if (!mapEquals(driveReceipt(remote, path), receipt))
            throw changedDriveItem;
          return remote;
        }

        await expected(.source);
        final pdf = await expected(.pdf);
        ensure();
        final folder = work = await workspace.base.createTemp('read-');
        final destination = File(p.join(folder.path, 'preview.pdf'));
        final verified = await tree.api.download(
          pdf,
          destination,
          cancelled: () {
            ensure();
            return false;
          },
          progress: progress,
        );
        if (verified.sha256Hex != pdf.properties['saberSha256']) {
          throw changedDriveItem;
        }
        await expected(.source);
        await expected(.pdf);
        return destination;
      });
      ensure();
      await view(file);
    } finally {
      final folder = work;
      if (folder != null && folder.existsSync()) {
        await folder.delete(recursive: true);
      }
    }
  }

  Future<List<LibraryItem>> listing() async {
    check();
    final library = workspace.library;
    final list = await runNoteIndex(
      workspace.database,
      (index) => _list(index, library),
    );
    check();
    return list;
  }

  static List<LibraryItem> _list(NoteMetadataIndex index, NoteLibrary library) {
    final jobs = <String, List<Map<String, dynamic>>>{};
    for (final job in index.queue(library)) {
      jobs.putIfAbsent(job['note_id'] as String, () => []).add(job);
    }
    final restores = {for (final r in index.restores(library)) r['note_id']: r};
    final now = DateTime.now().millisecondsSinceEpoch;
    return index
        .notes(library)
        .map((row) {
          final id = row['id'] as String;
          final local = row['local_version'] as int;
          final source = row['source_version'] as int;
          final pdf = row['pdf_version'] as int;
          final restoring = restores[id];
          final tasks = jobs[id] ?? const [];
          final changed =
              row['source_issue'] != null ||
              row['pdf_issue'] != null ||
              tasks.any(
                (job) =>
                    job['conflict'] == 1 && job['last_error'] != 'local_format',
              );
          final error = changed
              ? 'conflict'
              : restoring?['last_error'] as String? ??
                    tasks
                        .map((j) => j['last_error'])
                        .whereType<String>()
                        .firstOrNull;
          final remote = row['cloud_only'] == 1;
          final state = switch (true) {
            _ when changed => LibraryState.conflict,
            _ when (restoring?['lease_until'] as int? ?? 0) > now =>
              LibraryState.restoring,
            _ when tasks.any((j) => (j['lease_until'] as int? ?? 0) > now) =>
              LibraryState.uploading,
            _ when error != null && error != 'cancelled' => LibraryState.error,
            _ when remote => LibraryState.remote,
            _
                when local > 0 &&
                    (source == local || pdf == local) &&
                    source != pdf =>
              LibraryState.partial,
            _ when tasks.isNotEmpty => LibraryState.pending,
            _ when local > 0 && local == source && local == pdf =>
              LibraryState.synced,
            _ => LibraryState.local,
          };
          final encoded = row['snapshot'] as String?;
          int bytes = 0;
          if (encoded != null) {
            final snapshot = NoteSnapshot.fromJson(
              jsonDecode(encoded) as Map<String, dynamic>,
            );
            bytes = snapshot.members.fold<int>(0, (sum, m) => sum + m.length);
          }
          return (
            id: id,
            path: row['path'] as String,
            local: local,
            source: source,
            pdf: pdf,
            pinned: row['keep_offline'] == 1,
            state: state,
            error: error,
            bytes: bytes,
            accessed: row['accessed_at'] as int?,
          );
        })
        .toList(growable: false);
  }

  Future<void> pin(String id, bool pinned) async {
    check();
    await workspace.pin(id, pinned: pinned);
    check();
  }
}

/// A lab note is opened as an explicitly requested, separate local copy. No
/// Drive ownership or queue is attached. Reopening keeps local edits intact.
Future<NoteSnapshot> copyDemoForEditor({
  required NoteFileGroupStore source,
  required NoteSnapshot snapshot,
  required NoteFileGroupStore destination,
  required void Function() check,
}) async {
  check();
  await source.verifyInstalled(snapshot);
  final id = const Uuid().v5(
    snapshot.noteId,
    'editable-sample-${snapshot.version}',
  );
  final path =
      '/Drive Demo/Linear algebra v${snapshot.version} - ${id.substring(0, 8)}';
  final previous = await destination.open(path);
  if (previous != null) {
    if (previous.noteId != id)
      throw const FileSystemException('Demo destination occupied');
    await destination.verifyInstalled(previous);
    check();
    return previous;
  }
  final result = await destination.installRestore(
    path: path,
    storeId: id,
    version: 1,
    expectedDigest: snapshot.digest,
    parts: [
      for (int i = 0; i < snapshot.members.length; i++)
        source.member(snapshot, i),
    ],
    beforeCommit: check,
  );
  check();
  await destination.verifyInstalled(result);
  return result;
}

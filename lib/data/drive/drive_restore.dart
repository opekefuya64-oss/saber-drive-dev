import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_catalog.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_source_reader.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';

enum RestoreStep { download, unpacked, verify, install, installed, indexed }

/// The same physical file group can be reached by multiple route instances.
/// Join taps in one isolate and use a durable lease between engines.
class DriveRestore {
  new({
    required this.tree,
    required this.store,
    this.cancelled,
    this.progress,
    this.afterStep,
    int Function()? clock,
  }) : now = clock ?? _now;

  final DriveTree tree;
  final NoteFileGroupStore store;
  final bool Function()? cancelled;
  final void Function(RestoreStep step, int done, int total)? progress;
  final FutureOr<void> Function(RestoreStep step)? afterStep;
  final int Function() now;
  static int _now() => DateTime.now().millisecondsSinceEpoch;
  static final _active =
      <(String, NoteLibrary, String), Future<NoteSnapshot>>{};
  NoteMetadataIndex get index => tree.index;
  NoteLibrary get library => tree.library;

  void _check() {
    if (cancelled?.call() ?? false) throw const DriveDownloadCancelled();
    tree.check();
  }

  Future<NoteSnapshot> open(String id) {
    final key = (store.root.absolute.path, library, id);
    return _active.putIfAbsent(
      key,
      () => _open(id).whenComplete(() {
        _active.remove(key);
      }),
    );
  }

  /// Reconcile the narrow crash window between the durable file head and the
  /// SQL receipt. A matching journal ticket is required, even when offline.
  Future<int> recoverInstalled() async {
    var completed = 0;
    for (final row in index.restores(library)) {
      _check();
      final id = row['note_id'] as String;
      final ticket = (
        library: library,
        id: id,
        ticket: row['ticket'] as String,
        storeId: row['store_id'] as String,
      );
      if (_active.containsKey((store.root.absolute.path, library, id)))
        continue;
      final existing = await _recover(ticket);
      if (existing != null) completed++;
    }
    await _cleanAbandoned();
    return completed;
  }

  Future<NoteSnapshot?> _recover(RestoreTicket ticket) async {
    final note = index.readNote(library, ticket.id)!;
    final path = note['path'] as String;
    NotePath.parts(path);
    final existing = await store.open(path);
    if (existing == null) return null;
    if (existing.noteId != ticket.storeId ||
        existing.digest != note['digest'] ||
        existing.version != note['source_version'])
      throw changedDriveItem;
    await store.verifyInstalled(existing);
    tree.check();
    index.finishRestore(ticket, existing, now());
    return existing;
  }

  Future<NoteSnapshot> _open(String id) async {
    _check();
    final note = index.readNote(library, id);
    if (note == null) throw changedDriveItem;
    final path = note['path'] as String;
    NotePath.parts(path);
    if (note['cloud_only'] == 0) {
      final snapshot = await store.open(path);
      if (snapshot == null ||
          snapshot.noteId != note['store_id'] ||
          snapshot.version < (note['local_version'] as int) ||
          (snapshot.version == note['local_version'] &&
              snapshot.digest != note['digest']))
        throw changedDriveItem;
      await store.verifyInstalled(snapshot);
      _check();
      index.touch(library, id, now());
      return snapshot;
    }
    final ticket = index.beginRestore(library, id, now());
    Directory? staging;
    var committing = false;
    // Keep the ticket while a large package is being hashed or decoded in
    // another isolate. A lost lease must be fenced again before publication.
    final heartbeat = Timer.periodic(const Duration(seconds: 30), (timer) {
      try {
        tree.check();
        index.renewRestore(ticket, now(), installing: committing);
      } catch (_) {
        timer.cancel();
      }
    });
    try {
      if (await _recover(ticket) case final snapshot?) return snapshot;
      final expected = index.verified((
        library: library,
        noteId: id,
        output: NoteOutput.source,
      ));
      if (expected == null ||
          expected['path'] != path ||
          expected['group'] != note['digest'] ||
          expected['noteVersion'] != note['source_version'] ||
          (expected['size'] as int) > maxSourceBytes)
        throw changedDriveItem;
      final roots = await tree.roots(create: false, allowMissingPdf: true);
      final parent = await tree.directory(roots, path, .source, create: false);
      if (parent != expected['parent']) throw changedDriveItem;

      Future<DriveFile> current() async {
        _check();
        final file = await tree.api.metadata(expected['id'] as String);
        if (file == null || file.properties['saberNote'] != id)
          throw changedDriveItem;
        DriveCatalog.validate(file, tree.space, .source);
        if (!mapEquals(driveReceipt(file, path), expected))
          throw changedDriveItem;
        return file;
      }

      final remote = await current();
      final total = remote.size!;
      final scratch = Directory(p.join(store.directory.path, 'downloads'));
      await scratch.create(recursive: true);
      final work = await scratch.createTemp('restore-${ticket.ticket}-');
      staging = work;
      final archive = File(p.join(work.path, 'source.sba'));
      var renewed = now();
      void renew({bool installing = false}) {
        _check();
        renewed = now();
        index.renewRestore(ticket, renewed, installing: installing);
      }

      renew();
      progress?.call(.download, 0, total);
      final check = await tree.api.download(
        remote,
        archive,
        cancelled: () {
          _check();
          return false;
        },
        progress: (received, size) {
          if (now() - renewed >= 15000) renew();
          progress?.call(.download, received, size);
        },
      );
      if (check.sha256Hex != expected['sha256']) throw changedDriveItem;
      await afterStep?.call(.download);
      renew();
      progress?.call(.verify, total, total);
      final members = await readSnapshotSba(
        archive,
        work,
        expectedDigest: expected['group'] as String,
      );
      await archive.delete(); // Our private transfer file, never a user note.
      await afterStep?.call(.unpacked);
      renew();
      final document = await SnapshotDocument.read(members);
      await document.validateEditorPages();
      await document.validateAssets();
      await afterStep?.call(.verify);
      renew();
      await current();
      progress?.call(.install, total, total);
      await afterStep?.call(.install);
      final snapshot = await store.installRestore(
        path: path,
        storeId: ticket.storeId,
        version: expected['noteVersion'] as int,
        expectedDigest: expected['group'] as String,
        parts: members,
        downloadDirectory: work,
        beforeCommit: () {
          renew(installing: true);
          committing = true;
        },
      );
      // After journal publication, finish the recoverable transition even
      // if the page was closed. An account change leaves the ticket intact.
      await afterStep?.call(.installed);
      tree.check();
      await store.verifyInstalled(snapshot);
      tree.check();
      index.finishRestore(ticket, snapshot, now());
      await afterStep?.call(.indexed);
      return snapshot;
    } catch (error) {
      index.suspendRestore(ticket, switch (error) {
        DriveDownloadCancelled() => 'cancelled',
        DriveFailure() => error.code.name,
        FileSystemException() => 'storage',
        _ => 'format',
      });
      rethrow;
    } finally {
      heartbeat.cancel();
      if (staging != null && staging.existsSync())
        await staging.delete(recursive: true);
    }
  }

  Future<void> _cleanAbandoned() async {
    final scratch = Directory(p.join(store.directory.path, 'downloads'));
    if (!scratch.existsSync()) return;
    final protected = index
        .restores(library)
        .where((r) => (r['lease_until'] as int) > now())
        .map((r) => r['ticket'] as String)
        .toSet();
    final owned = RegExp(r'^restore-([0-9a-f-]{36})-[a-zA-Z0-9]+$');
    await for (final item in scratch.list(followLinks: false)) {
      if (item is! Directory) continue;
      final match = owned.firstMatch(p.basename(item.path));
      if (match == null || protected.contains(match[1])) continue;
      if (item.statSync().modified.millisecondsSinceEpoch > now() - 86400000)
        continue;
      await item.delete(recursive: true);
    }
  }
}

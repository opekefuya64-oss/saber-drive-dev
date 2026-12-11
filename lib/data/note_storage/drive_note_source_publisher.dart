import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_source_archive.dart';
import 'package:saber/data/note_storage/note_sync_coordinator.dart';

/// A new immutable Drive file per source version protects the previous
/// revision even when a resumable final PUT has no documented atomic fence.
class DriveNoteSourcePublisher {
  DriveNoteSourcePublisher({
    required this.api,
    required this.store,
    required this.accountId,
    required this.sourceFolderId,
  });

  final DriveApi api;
  final NoteFileGroupStore store;
  final String accountId;
  final String sourceFolderId;

  static const _conflict = DriveFailure(
    DriveFailureCode.conflict,
    'Remote source changed or could not be confirmed',
  );

  Directory get _scratch =>
      Directory(p.join(store.directory.path, 'source-packages'));

  Future<void> _clearAbandonedPackages() async {
    final cutoff = DateTime.now().subtract(const Duration(days: 1));
    await for (final entry in _scratch.list(followLinks: false)) {
      if (entry is! Directory ||
          !p.basename(entry.path).startsWith('archive-') ||
          !(await entry.stat()).modified.isBefore(cutoff)) {
        continue;
      }
      final path = p.join(entry.path, 'source.sba');
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.file) {
        if (!(await File(path).lastModified()).isBefore(cutoff)) continue;
        await File(path).delete();
      }
      if (await entry.list(followLinks: false).isEmpty) await entry.delete();
    }
  }

  Future<RemoteNoteVersion> publish(
    SyncClaim claim,
    RemoteNoteVersion? previous,
    CommitCheckpoint checkpoint,
  ) async {
    if (claim.key.library.account != accountId || claim.key.output != .source) {
      throw const DriveFailure(
        DriveFailureCode.authorization,
        'Wrong Drive account or output',
      );
    }
    final state = Map<String, dynamic>.of(claim.checkpoint);
    void persist() => checkpoint(state);
    persist();

    Future<void> checkPrevious() async {
      if (previous == null) return;
      persist();
      final latest = await api.metadata(previous.id);
      if (latest == null ||
          latest.trashed ||
          latest.version != previous.version ||
          !latest.parents.contains(sourceFolderId)) {
        throw _conflict;
      }
    }

    await checkPrevious();
    await _scratch.create(recursive: true);
    await _clearAbandonedPackages();
    final work = await _scratch.createTemp('archive-');
    final archive = File(p.join(work.path, 'source.sba'));
    try {
      await writeSnapshotSba(store, claim.snapshot, archive);
      final fingerprint = await DriveFingerprint.read(archive.openRead());
      if (state['hash'] case final String hash
          when hash != fingerprint.sha256Hex) {
        throw const DriveFailure(
          DriveFailureCode.integrity,
          'Prepared source changed',
        );
      }
      state['hash'] = fingerprint.sha256Hex;
      persist();
      final id = state['fileId'] as String? ?? await api.reserveId();
      state['fileId'] = id;
      persist();

      Future<RemoteNoteVersion?> confirm() async {
        persist();
        final file = await api.metadata(id);
        if (file == null) return null;
        if (file.trashed ||
            !file.parents.contains(sourceFolderId) ||
            file.properties['saberPhase1'] != 'source' ||
            file.properties['saberOperation'] != claim.operationId) {
          throw _conflict;
        }
        if (!fingerprint.matches(file)) {
          throw const DriveFailure(
            DriveFailureCode.integrity,
            'Uploaded source failed verification',
          );
        }
        await checkPrevious();
        return (id: file.id, version: file.version, revision: file.revision);
      }

      if (await confirm() case final complete?) return complete;
      final savedSession = state['session'] as String?;
      final session = savedSession != null
          ? DriveApi.uploadSession(savedSession)
          : await api.startUpload(
              id: id,
              parent: sourceFolderId,
              name: '${claim.key.noteId}-v${claim.version}.sba',
              operationId: claim.operationId,
              size: fingerprint.size,
              role: 'source',
            );
      state['session'] = session.toString();
      persist();
      try {
        var offset = savedSession == null
            ? 0
            : await api.uploadPart(session, fingerprint.size);

        final input = await archive.open();
        try {
          while (offset != null) {
            final start = offset;
            final length = min(api.chunkSize, fingerprint.size - start);
            if (start + length == fingerprint.size) await checkPrevious();
            persist();
            await input.setPosition(start);
            final bytes = await input.read(length);
            if (bytes.length != length) {
              throw const DriveFailure(
                DriveFailureCode.integrity,
                'Prepared source truncated',
              );
            }
            offset = await api.uploadPart(
              session,
              fingerprint.size,
              start: start,
              bytes: bytes,
            );
            if (offset != null &&
                (offset <= start || offset > start + length)) {
              throw const DriveFailure(
                DriveFailureCode.network,
                'Upload offset needs recovery',
              );
            }
          }
        } finally {
          await input.close();
        }
      } on DriveFailure catch (failure) {
        if (failure.status != 404 && failure.status != 410) rethrow;
        if (await confirm() case final complete?) return complete;
        state.remove('session');
        persist();
        throw const DriveFailure(
          DriveFailureCode.network,
          'Upload session must be restarted',
        );
      }
      if (await confirm() case final complete?) return complete;
      throw const DriveFailure(
        DriveFailureCode.network,
        'Upload needs reconciliation',
      );
    } finally {
      if (archive.existsSync()) await archive.delete();
      await work.delete();
    }
  }
}

import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/drive_pdf/silent_pdf_export.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_source_archive.dart';
import 'package:saber/data/note_storage/note_sync_coordinator.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';

/// Each output has its own id, confirmed receipt and resumable session.
/// The coordinator keeps the active snapshot pinned across retries, including
/// ambiguous final PUTs. This is a single-writer protocol, not a Drive CAS.
class PairedNotePublisher {
  const new({
    required this.api,
    required this.library,
    required this.space,
    required this.store,
    required this.openIndex,
    required this.accountActive,
    this.foreground = true,
  });
  final DriveApi api;
  final NoteLibrary library;
  final DriveSpace space;
  final NoteFileGroupStore store;
  final NoteMetadataIndex Function() openIndex;
  final bool Function() accountActive;
  final bool foreground;

  Future<RemoteNoteVersion> publish(
    SyncClaim claim,
    RemoteNoteVersion? prior,
    CommitCheckpoint checkpoint,
  ) async {
    if (claim.key.library != library ||
        library.library != space.key ||
        claim.version != claim.snapshot.version ||
        !accountActive()) {
      throw const LostNoteSyncLease();
    }
    final index = openIndex();
    try {
      return await _Publication(this, index, claim, prior, checkpoint).run();
    } finally {
      index.close();
    }
  }
}

class _Publication {
  new(this.owner, this.index, this.claim, this.previous, this.checkpoint)
    : state = Map.of(claim.checkpoint);

  final PairedNotePublisher owner;
  final NoteMetadataIndex index;
  final SyncClaim claim;
  final RemoteNoteVersion? previous;
  final CommitCheckpoint checkpoint;
  final Map<String, dynamic> state;
  late final prior = index.verified(claim.key);
  DriveApi get api => owner.api;
  NoteOutput get output => claim.key.output;
  String get name => NotePath.filename(claim.snapshot.path, output);
  late final File staged = _file();
  late final String parent;
  late final String id;

  File _file() {
    if (!RegExp(r'^[0-9a-f-]{36}$').hasMatch(claim.operationId)) {
      throw const FormatException('Invalid operation');
    }
    return File(
      p.join(
        owner.store.directory.path,
        'deliveries',
        '${claim.operationId}.${output == .source ? "sba" : "pdf"}',
      ),
    );
  }

  void persist() {
    if (!owner.accountActive()) throw const LostNoteSyncLease();
    checkpoint(state);
  }

  DriveFingerprint get fingerprint => DriveFingerprint(
    state['size'] as int,
    state['sha256'] as String,
    state['md5'] as String,
  );

  Map<String, String> get properties => noteProperties(
    space: owner.space,
    key: claim.key,
    version: claim.version,
    operation: claim.operationId,
    group: claim.snapshot.digest,
    sha256: fingerprint.sha256Hex,
  );

  Future<RemoteNoteVersion> run() async {
    // A released preflight can be superseded until any version-specific
    // bytes or metadata mutation are ready. Never mark old sessions.
    if (state.isEmpty && !staged.existsSync()) state['draft'] = true;
    persist();
    await owner.store.verify(claim.snapshot);
    final tree = DriveTree(
      api: api,
      index: index,
      library: owner.library,
      space: owner.space,
      check: persist,
    );
    final roots = await tree.roots(create: true);
    parent = await tree.directory(
      roots,
      claim.snapshot.path,
      output,
      create: true,
    );
    if (state['parent'] != null && state['parent'] != parent)
      throw changedDriveItem;
    final saved = state['id'] as String?;
    if (previous != null &&
        (prior == null || (saved != null && previous!.id != saved))) {
      throw changedDriveItem;
    }
    final entries = await api.listEntries(parent);
    for (final entry in entries) {
      if ((entry.name.toLowerCase() == name.toLowerCase() ||
              entry.properties['saberNote'] == claim.key.noteId) &&
          entry.id != (previous?.id ?? saved))
        throw changedDriveItem;
    }
    id = previous?.id ?? saved ?? await api.reserveId();
    state['id'] = id;
    state['parent'] = parent;
    persist();
    final current = await api.metadata(id);
    if (_isMine(current)) return _confirm(current!);
    _checkBase(current);

    // A move at the same committed version is a metadata-only PATCH.
    if (current != null &&
        prior?['group'] == claim.snapshot.digest &&
        prior?['noteVersion'] == claim.version) {
      for (final key in ['size', 'sha256', 'md5']) {
        state[key] = prior![key];
      }
      state.remove('draft');
      state['metadataOnly'] = true;
      persist();
      await api.relocate(
        current,
        parent: parent,
        name: name,
        properties: properties,
      );
      return _readBack();
    }

    Uri? session;
    int? offset = 0;
    if (state['session'] case final String raw) {
      session = DriveApi.uploadSession(raw);
      try {
        persist();
        offset = await api.uploadPart(session, fingerprint.size);
        if (offset == null) return await _readBack();
      } on DriveFailure catch (e) {
        if (e.status != 404 && e.status != 410) rethrow;
        final remote = await api.metadata(id);
        if (_isMine(remote)) return _confirm(remote!);
        _checkBase(remote);
        // No proof that an old final request cannot still arrive. Stop here
        // instead of starting a second writer for the same id.
        if (state['finalSent'] == true) throw changedDriveItem;
        state.remove('session');
        session = null;
        offset = 0;
        persist();
      }
    }
    await _prepare(canRegenerate: session == null);
    final f = fingerprint;
    if (session == null) {
      final fresh = await api.metadata(id);
      if (_isMine(fresh)) return _confirm(fresh!);
      _checkBase(fresh);
      persist();
      session = await api.startUpload(
        id: id,
        parent: parent,
        name: name,
        operationId: claim.operationId,
        size: f.size,
        role: driveRole(output),
        mimeType: driveMime(output),
        previous: fresh,
        properties: properties,
        updateLocation: true,
      );
      state['session'] = session.toString();
      persist();
    }

    final input = await staged.open();
    try {
      while (offset != null) {
        final start = offset;
        final length = min(api.chunkSize, f.size - start);
        if (start < 0 || length <= 0) throw changedDriveItem;
        await input.setPosition(start);
        final bytes = await input.read(length);
        if (bytes.length != length) throw changedDriveItem;
        final last = start + length == f.size;
        if (last) {
          final before = await api.metadata(id);
          if (_isMine(before)) break;
          _checkBase(before);
          state['finalSent'] = true;
        }
        persist();
        try {
          offset = await api.uploadPart(
            session,
            f.size,
            start: start,
            bytes: bytes,
            mimeType: driveMime(output),
          );
        } on DriveFailure catch (failure) {
          if (failure.status == 404 ||
              failure.status == 410 ||
              failure.status == 409) {
            final after = await api.metadata(id);
            if (_isMine(after)) break;
            _checkBase(after);
            if (!last && failure.status != 409) {
              state.remove('session');
              persist();
              throw const DriveFailure(
                DriveFailureCode.network,
                'Expired upload session',
              );
            }
          }
          rethrow;
        }
        if (offset != null && (offset <= start || offset > start + length)) {
          throw const DriveFailure(
            DriveFailureCode.network,
            'Check upload offset',
          );
        }
      }
    } finally {
      await input.close();
    }
    return _readBack();
  }

  bool _isMine(DriveFile? file) =>
      file?.properties['saberOperation'] == claim.operationId;

  void _checkBase(DriveFile? file) {
    if (previous == null) {
      if (file != null) throw changedDriveItem;
      return;
    }
    if (file == null ||
        file.trashed ||
        file.id != previous!.id ||
        file.version != previous!.version ||
        file.revision != previous!.revision ||
        file.name != prior!['name'] ||
        file.parents.singleOrNull != prior!['parent'] ||
        file.properties['saberNote'] != claim.key.noteId ||
        file.properties['saberSpace'] != owner.space.key ||
        file.properties['saberPhase1'] != driveRole(output) ||
        file.properties['saberOperation'] != prior!['operation'] ||
        file.properties['saberGroup'] != prior!['group'] ||
        file.properties['saberSha256'] != prior!['sha256'] ||
        file.size != prior!['size'] ||
        (file.sha256Checksum != null &&
            file.sha256Checksum != prior!['sha256']) ||
        (file.md5Checksum != null && file.md5Checksum != prior!['md5'])) {
      throw changedDriveItem;
    }
  }

  Future<RemoteNoteVersion> _readBack() async {
    persist();
    final remote = await api.metadata(id);
    if (!_isMine(remote)) {
      _checkBase(remote);
      throw const DriveFailure(
        DriveFailureCode.network,
        'Awaiting confirmation',
      );
    }
    return _confirm(remote!);
  }

  Future<RemoteNoteVersion> _confirm(DriveFile file) async {
    if (state['size'] == null ||
        file.trashed ||
        file.id != id ||
        file.name != name ||
        file.parents.singleOrNull != parent ||
        file.mimeType != driveMime(output) ||
        properties.entries.any((e) => file.properties[e.key] != e.value) ||
        !fingerprint.matches(file)) {
      throw const DriveFailure(
        DriveFailureCode.integrity,
        'Remote verification failed',
      );
    }
    final old = int.tryParse(previous?.version ?? '');
    final latest = int.tryParse(file.version);
    if (old != null && latest != null && latest != old + 1) {
      // Drive may increment this for other changes too. A gap requires
      // review; a consecutive value alone never proves atomic replacement.
      throw changedDriveItem;
    }
    state['verified'] = driveReceipt(file, claim.snapshot.path);
    persist();
    if (staged.existsSync()) await staged.delete();
    return (id: file.id, version: file.version, revision: file.revision);
  }

  Future<void> _prepare({required bool canRegenerate}) async {
    persist();
    if (!staged.existsSync()) {
      // Re-rendering a PDF can change its trailer ID. Never combine bytes
      // from two renders in an active session.
      if (!canRegenerate && output == .pdf) throw changedDriveItem;
      await staged.parent.create(recursive: true);
      final scratch = await staged.parent.createTemp('prepare-');
      final temp = File(p.join(scratch.path, 'prepared'));
      try {
        if (output == .source) {
          final doc = await SnapshotDocument.open(owner.store, claim.snapshot);
          await doc.validateEditorPages();
          await writeSnapshotSba(owner.store, claim.snapshot, temp);
        } else {
          await SilentPdfExport.write(
            owner.store,
            claim.snapshot,
            temp,
            allowRasterization: owner.foreground,
            cancelled: () => !owner.accountActive(),
            progress: (n, total) {
              if (n % 20 == 0) persist();
            },
          );
        }
        // Clear the marker durably before the first prepared file appears.
        // A restart can now re-use it only with this exact operation.
        state.remove('draft');
        persist();
        if (!staged.existsSync()) await temp.rename(staged.path);
      } finally {
        await scratch.delete(recursive: true);
      }
    }
    final hash = await DriveFingerprint.ofFile(staged.path);
    if (hash.size == 0 ||
        (state['sha256'] != null &&
            state['sha256'] != hash.sha256Hex &&
            (!canRegenerate || output == .source))) {
      throw const DriveFailure(
        DriveFailureCode.integrity,
        'Staged bytes changed',
      );
    }
    state.remove('draft');
    state.addAll({
      'sha256': hash.sha256Hex,
      'md5': hash.md5Hex,
      'size': hash.size,
    });
    persist();
  }
}

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:saber/data/drive/drive_account_binding.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_authorization.dart';
import 'package:saber/data/note_storage/drive_note_source_publisher.dart';
import 'package:saber/data/note_storage/local_note_index.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_sync_coordinator.dart';

const driveQueueTestTask = 'saber-drive-test-source';

class QueuedDriveSample {
  new(this.storage, this.identity)
    : account = identityHash(identity),
      store = NoteFileGroupStore(
        Directory(
          p.join(storage.path, 'queued-samples', identityHash(identity)),
        ),
      );

  static const _path = '/synthetic-ink';
  final Directory storage;
  final String identity;
  final String account;
  final NoteFileGroupStore store;

  NoteLibrary get library => (account: account, library: 'test-source');
  File get _active => File(p.join(storage.path, 'active-test-account'));
  File get _folder => File(p.join(store.root.path, 'source-folder'));
  File get _database => noteIndexFile(store);

  static String identityHash(String identity) => driveAccountKey(identity);

  static Future<String?> activeAccount() async {
    final app = await getApplicationSupportDirectory();
    final active = File(
      p.join(app.path, 'drive-phase-1', 'active-test-account'),
    );
    if (!active.existsSync()) return null;
    final account = await active.readAsString();
    return RegExp(r'^[a-f0-9]{64}$').hasMatch(account) ? account : null;
  }

  bool get isActive =>
      _active.existsSync() && _active.readAsStringSync() == account;

  Future<void> activate() async {
    final staged = File('${_active.path}.tmp');
    await staged.writeAsString(account, flush: true);
    await staged.rename(_active.path);
  }

  Future<void> deactivate() async {
    if (isActive) await _active.delete();
  }

  Future<int> enqueue(List<int> Function(int version) serialize) async {
    final old = await store.open(_path);
    final snapshot = await store.commit(_path, [
      (file: null, bytes: serialize((old?.version ?? 0) + 1)),
    ], expected: old);
    await _record(snapshot);
    return snapshot.version;
  }

  Future<void> _record(NoteSnapshot snapshot) =>
      runNoteIndex(_database, (index) {
        index.record(
          library,
          snapshot,
          now: DateTime.now().millisecondsSinceEpoch,
          enqueueSource: true,
        );
      });

  Future<void> configureSourceFolder(String folder) async {
    await store.root.create(recursive: true);
    final staged = File('${_folder.path}.tmp');
    await staged.writeAsString(folder, flush: true);
    await staged.rename(_folder.path);
  }

  /// Returns true when there is more work ready or waiting for a retry.
  Future<bool> pump(DriveApi api) async {
    if (!isActive || !_folder.existsSync()) return false;
    final latest = await store.open(_path);
    if (latest == null) return false;
    final indexed =
        _database.existsSync() &&
        await runNoteIndex(_database, (index) {
          return index.versionForStore(library, latest.noteId) ==
              latest.version;
        });
    if (!indexed) {
      await store.verify(latest);
      await _record(latest);
    }
    final hasWork = await runNoteIndex(
      _database,
      (index) => index.nextWake(library, output: .source) != null,
    );
    if (!hasWork || !isActive) return false;
    final folderId = await _folder.readAsString();
    final folder = await api.metadata(folderId);
    if (folder == null ||
        folder.trashed ||
        folder.mimeType != driveFolderMime ||
        folder.properties['saberPhase1'] != 'source') {
      throw const DriveFailure(
        DriveFailureCode.conflict,
        'Test Source folder changed',
      );
    }
    final runner = NoteSyncCoordinator(
      openIndex: () => NoteMetadataIndex(_database),
      library: library,
      publish: DriveNoteSourcePublisher(
        api: api,
        store: store,
        accountId: account,
        sourceFolderId: folderId,
      ).publish,
      canPublish: () => isActive,
    );
    try {
      await runner.runOne();
    } finally {
      runner.dispose();
    }
    return runNoteIndex(
      _database,
      (index) => index.nextWake(library, output: .source) != null,
    );
  }
}

Future<bool> runQueuedDriveSampleWorker(Map<String, dynamic>? input) async {
  final expected = input?['account'] as String?;
  if (expected == null) return true;
  DriveApi? api;
  try {
    if (await QueuedDriveSample.activeAccount() != expected) return true;
    final app = await getApplicationSupportDirectory();
    final storage = Directory(p.join(app.path, 'drive-phase-1'));
    final clientId = await File(p.join(storage.path, 'web-client-id'))
        .readAsString();
    final auth = DriveAuthorization.instance;
    await auth.configure(clientId.trim());
    if (!await auth.restore(expected)) return true;
    final identity = auth.storageIdentity;
    if (identity == null ||
        QueuedDriveSample.identityHash(identity) != expected)
      return true;
    final lab = QueuedDriveSample(storage, identity);
    if (!lab.isActive || !await auth.hasDriveAccess() || !lab.isActive)
      return true;
    api = DriveApi.authenticated(auth.tokenProvider());
    return !await lab.pump(api);
  } on DriveFailure catch (failure) {
    return failure.code != .network;
  } on Exception {
    // Foreground reopening can re-establish a revoked or unavailable login.
    return false;
  } finally {
    api?.close();
  }
}

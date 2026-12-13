import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:path/path.dart' as p;
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_demo.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/drive/paired_note_publisher.dart';
import 'package:saber/data/drive/queued_drive_sample.dart';
import 'package:saber/data/note_storage/local_note_index.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/note_storage/note_sync_coordinator.dart';

/// The public development APK cannot enroll personal notes. Acceptance of
/// real OAuth, Drive updates and device recovery is a deployment prerequisite.
const personalDriveAccepted = bool.fromEnvironment('SABER_DRIVE_ACCEPTED');

class DriveOptions {
  const new({
    this.automatic = false,
    this.pdf = true,
    this.wifiOnly = false,
    this.coldDays = 7,
  });
  final bool automatic, pdf, wifiOnly;
  final int coldDays;

  DriveOptions copyWith({
    bool? automatic,
    bool? pdf,
    bool? wifiOnly,
    int? coldDays,
  }) => DriveOptions(
    automatic: automatic ?? this.automatic,
    pdf: pdf ?? this.pdf,
    wifiOnly: wifiOnly ?? this.wifiOnly,
    coldDays: coldDays ?? this.coldDays,
  );

  bool allows(List<ConnectivityResult> links) => wifiOnly
      ? links.contains(ConnectivityResult.wifi)
      : links.any((link) => link != ConnectivityResult.none);

  Map<String, dynamic> toJson() => {
    'automatic': automatic,
    'pdf': pdf,
    'wifi': wifiOnly,
    'coldDays': coldDays,
  };

  factory fromJson(Map<String, dynamic> json) => DriveOptions(
    automatic: json['automatic'] == true,
    pdf: json['pdf'] == true,
    wifiOnly: json['wifi'] == true,
    coldDays: (json['coldDays'] as int).clamp(1, 3650),
  );
}

typedef DriveStatus = ({
  List<Map<String, dynamic>> notes,
  List<Map<String, dynamic>> jobs,
  int? due,
});

/// The lab store lives in application support, not Saber's notebook. Its
/// only write entry point produces a fixed synthetic note from scratch.
class DriveWorkspace {
  new sample(this.support, String identity, {this.reader = false})
    : library = (
        account: QueuedDriveSample.identityHash(identity),
        library: DriveSpace.sample.key,
      ),
      space = DriveSpace.sample {
    store = NoteFileGroupStore(
      Directory(
        p.join(
          base.path,
          Platform.isWindows
              ? (reader ? 'r' : 'w')
              : (reader ? 'restore-device' : 'generated'),
        ),
      ),
    );
  }

  new personal(Directory support, String identity, NoteFileGroupStore files)
    : this._writer(support, QueuedDriveSample.identityHash(identity), files);

  new _writer(this.support, String account, NoteFileGroupStore files)
    : library = (account: account, library: DriveSpace.personal.key),
      space = DriveSpace.personal,
      reader = false {
    if (!personalDriveAccepted) throw StateError('Cloud acceptance pending');
    store = files;
  }

  /// Resolve local intent even on an offline cold start. This returns no
  /// credentials and cannot open an HTTP client. Both markers must agree.
  static DriveWorkspace? boundWriter(
    Directory support,
    NoteFileGroupStore store,
  ) {
    if (!personalDriveAccepted) return null;
    try {
      final marker = File(p.join(store.directory.path, 'drive-owner'));
      if (!marker.existsSync()) return null;
      final account = marker.readAsStringSync();
      if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(account)) return null;
      final workspace = DriveWorkspace._writer(support, account, store);
      return workspace.active ? workspace : null;
    } catch (_) {
      return null;
    }
  }

  final Directory support;
  final NoteLibrary library;
  final DriveSpace space;
  final bool reader;
  late final NoteFileGroupStore store;

  // New Windows test libraries use a shallower path for room under MAX_PATH.
  // Keep the complete account hash, separate reader/writer roots, and
  // existing layouts on every other platform.
  Directory get base => Platform.isWindows && space == DriveSpace.sample
      ? Directory(p.join(support.path, 's', library.account))
      : Directory(
          p.join(support.path, 'libraries', library.account, space.key),
        );
  File get database => noteIndexFile(store);
  File get _config => File(p.join(base.path, 'options.json'));
  File get _active => File(p.join(support.path, 'active-test-account'));
  File get _owner => File(p.join(store.directory.path, 'drive-owner'));
  bool get active {
    try {
      return _active.existsSync() &&
          _active.readAsStringSync() == library.account &&
          (space == DriveSpace.sample ||
              (personalDriveAccepted &&
                  _owner.existsSync() &&
                  _owner.readAsStringSync() == library.account));
    } catch (_) {
      return false;
    }
  }

  Future<void> prepare() async {
    await base.create(recursive: true);
    await database.parent.create(recursive: true);
  }

  DriveOptions get options {
    if (!_config.existsSync())
      return DriveOptions(automatic: space == DriveSpace.sample);
    try {
      return DriveOptions.fromJson(
        jsonDecode(_config.readAsStringSync()) as Map<String, dynamic>,
      );
    } catch (_) {
      // Never silently expand access on a corrupt settings record.
      return const DriveOptions(pdf: false, wifiOnly: true);
    }
  }

  /// Explicitly entering recovery can bind a new library without enabling
  /// uploads. Existing libraries cannot silently change their account.
  Future<void> bindOwner() async {
    if (reader ||
        space != .personal ||
        !personalDriveAccepted ||
        !_active.existsSync() ||
        _active.readAsStringSync() != library.account) {
      throw const LostNoteSyncLease();
    }
    await prepare();
    if (!_owner.existsSync()) {
      await _owner.create(exclusive: true);
      await _owner.writeAsString(library.account, flush: true);
    }
    if (!active) throw const LostNoteSyncLease();
  }

  Future<void> setOptions(DriveOptions options) async {
    if (reader) throw const LostNoteSyncLease();
    await prepare();
    if (space == .personal && options.automatic) await bindOwner();
    if (!active) throw const LostNoteSyncLease();
    final staged = File('${_config.path}.new');
    await staged.writeAsString(jsonEncode(options.toJson()), flush: true);
    await staged.rename(_config.path);
    if (options.automatic) await replay();
  }

  NoteMetadataIndex openIndex() => NoteMetadataIndex(database);

  Future<DriveStatus> status() {
    final scope = library;
    final pdf = options.pdf;
    return runNoteIndex(
      database,
      (index) => (
        notes: [
          for (final row in index.notes(scope)) Map<String, dynamic>.of(row),
        ],
        jobs: [
          for (final row in index.queue(scope)) Map<String, dynamic>.of(row),
        ],
        due: index.nextWake(scope, output: pdf ? null : .source),
      ),
    );
  }

  Future<int?> nextWake({bool foreground = true}) {
    final scope = library;
    final output = options.pdf ? null : NoteOutput.source;
    return runNoteIndex(
      database,
      (index) => index.nextWake(scope, output: output, foreground: foreground),
    );
  }

  Future<void> requestNow() {
    final scope = library;
    final now = DateTime.now().millisecondsSinceEpoch;
    return runNoteIndex(
      database,
      (index) => index.requestLibraryNow(scope, now),
    );
  }

  Future<void> pin(String noteId, {required bool pinned}) {
    final scope = library;
    return runNoteIndex(
      database,
      (index) => index.setPinned(scope, noteId, pinned: pinned),
    );
  }

  static const demoPath = DriveDemo.path;

  Future<NoteSnapshot> generate() async {
    if (reader || space != DriveSpace.sample || !active)
      throw const LostNoteSyncLease();
    await prepare();
    final snapshot = await DriveDemo.write(store);
    if (!active) throw const LostNoteSyncLease();
    await _record(snapshot, allowNew: true);
    return snapshot;
  }

  /// Called only after a reliable editor commit. Previously existing notes,
  /// imported files and notes owned by other accounts are never auto-adopted.
  Future<bool> editorCommit(
    NoteSnapshot snapshot, {
    required bool created,
    required bool urgent,
  }) async {
    if (!personalDriveAccepted || reader || space != .personal || !active)
      return false;
    return _record(
      snapshot,
      allowNew:
          snapshot.enrolledAccount == library.account &&
          options.automatic &&
          (!created || snapshot.version == 1),
      urgent: urgent,
    );
  }

  Future<bool> _record(
    NoteSnapshot snapshot, {
    required bool allowNew,
    bool urgent = false,
  }) {
    final scope = library;
    final settings = options;
    final now = DateTime.now().millisecondsSinceEpoch;
    return runNoteIndex(database, (index) {
      if (!allowNew && index.versionForStore(scope, snapshot.noteId) == null)
        return false;
      final id = index.record(
        scope,
        snapshot,
        now: now,
        enqueueSource: true,
        enqueueReadingCopy: settings.pdf,
        delay: sourceDelay(snapshot),
      );
      if (urgent) index.requestNow(scope, id, now);
      return true;
    });
  }

  /// Replay published heads only. A fresh index does not authorize discovery
  /// of private editor files. The sample workspace has one fixed input.
  Future<void> replay() async {
    if (!active || reader) return;
    if (space == .sample) {
      final demo = await store.open(demoPath);
      if (demo != null) {
        await store.verify(demo);
        await _record(demo, allowNew: true);
      }
      return;
    }
    final latest = await status();
    final byStore = {
      for (final n in latest.notes)
        if (n['store_id'] != null) n['store_id']: n,
    };
    final queued = {
      for (final job in latest.jobs) (job['note_id'], job['output']),
    };
    final settings = options;
    await for (final snapshot in store.committedHeads()) {
      if (!active) return;
      final row = byStore[snapshot.noteId];
      final enrolled =
          settings.automatic && snapshot.enrolledAccount == library.account;
      if (row == null && !enrolled) continue;
      if (row != null &&
          row['path'] == snapshot.path &&
          row['local_version'] == snapshot.version &&
          row['digest'] == snapshot.digest &&
          (row['source_version'] == snapshot.version ||
              queued.contains((row['id'], 'source'))) &&
          (!settings.pdf ||
              row['pdf_version'] == snapshot.version ||
              queued.contains((row['id'], 'pdf')))) {
        continue; // Do not rehash every course on every lifecycle event.
      }
      await store.verify(snapshot);
      await _record(snapshot, allowNew: enrolled);
    }
  }

  Future<bool> pump(
    DriveApi api, {
    required bool Function() allowed,
    bool manual = false,
    bool foreground = true,
    int limit = 4,
  }) async {
    if (reader) return false;
    final initial = options;
    bool canRun() =>
        allowed() &&
        active &&
        (manual || options.automatic) &&
        (space == .sample || personalDriveAccepted) &&
        (initial.wifiOnly || !options.wifiOnly) &&
        (!initial.pdf || options.pdf);
    if (!canRun()) return false;
    final coordinator = NoteSyncCoordinator(
      openIndex: openIndex,
      library: library,
      publish: PairedNotePublisher(
        api: api,
        library: library,
        space: space,
        store: store,
        openIndex: openIndex,
        accountActive: canRun,
        foreground: foreground,
      ).publish,
      canPublish: canRun,
      foreground: foreground,
      output: initial.pdf ? null : .source,
    );
    try {
      for (int i = 0; i < limit && canRun(); i++) {
        if (!await coordinator.runOne()) break;
      }
      return await nextWake(foreground: foreground) != null;
    } finally {
      coordinator.dispose();
    }
  }
}

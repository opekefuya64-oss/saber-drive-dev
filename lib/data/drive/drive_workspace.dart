import 'dart:convert';
import 'dart:io';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:perfect_freehand/perfect_freehand.dart';
import 'package:saber/components/canvas/_stroke.dart';
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/drive/paired_note_publisher.dart';
import 'package:saber/data/drive/queued_drive_sample.dart';
import 'package:saber/data/editor/editor_core_info.dart';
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
      Directory(p.join(base.path, reader ? 'restore-device' : 'generated')),
    );
  }

  new personal(this.support, String identity, NoteFileGroupStore files)
    : library = (
        account: QueuedDriveSample.identityHash(identity),
        library: DriveSpace.personal.key,
      ),
      space = DriveSpace.personal,
      reader = false {
    if (!personalDriveAccepted) throw StateError('Cloud acceptance pending');
    store = files;
  }

  final Directory support;
  final NoteLibrary library;
  final DriveSpace space;
  final bool reader;
  late final NoteFileGroupStore store;

  Directory get base =>
      Directory(p.join(support.path, 'libraries', library.account, space.key));
  File get database => noteIndexFile(store);
  File get _config => File(p.join(base.path, 'options.json'));
  File get _active => File(p.join(support.path, 'active-test-account'));
  File get _owner => File(p.join(store.directory.path, 'drive-owner'));
  bool get active =>
      _active.existsSync() &&
      _active.readAsStringSync() == library.account &&
      (space == DriveSpace.sample ||
          (personalDriveAccepted &&
              _owner.existsSync() &&
              _owner.readAsStringSync() == library.account));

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

  Future<void> setOptions(DriveOptions options) async {
    if (reader) throw const LostNoteSyncLease();
    await prepare();
    if (space == DriveSpace.personal &&
        options.automatic &&
        !_owner.existsSync()) {
      await _owner.create(exclusive: true);
      await _owner.writeAsString(library.account, flush: true);
    }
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

  static const demoPath = '/Saber Demo/Linear algebra';

  Future<NoteSnapshot> generate() async {
    if (reader || space != DriveSpace.sample || !active)
      throw const LostNoteSyncLease();
    await prepare();
    final previous = await store.open(demoPath);
    final version = (previous?.version ?? 0) + 1;
    final info = EditorCoreInfo.fromJson(
      {'v': EditorCoreInfo.sbnVersion, 'p': 'lined', 'l': 64, 'lt': 1},
      filePath: demoPath,
      onlyFirstPage: true,
    );
    try {
      final page = info.pages.single;
      final n = version % 8;
      for (final (i, points) in <List<Offset>>[
        [const Offset(122, 235), const Offset(780, 235)],
        [
          const Offset(135, 255),
          const Offset(235, 100),
          const Offset(335, 255),
        ],
        [const Offset(185, 190), const Offset(285, 190)],
        [const Offset(420, 165), const Offset(560, 165)],
        [const Offset(420, 215), const Offset(560, 215)],
        [
          const Offset(630, 174),
          Offset(695, 246.0 + n * 7),
          const Offset(818, 94),
        ],
      ].indexed) {
        final s = Stroke(
          page: page,
          pageIndex: 0,
          color: i == 0 ? const Color(0xffffdd00) : const Color(0xff15378c),
          pressureEnabled: false,
          options: StrokeOptions(
            size: i == 0 ? 56 : 12,
            thinning: 0,
            streamline: 0,
          )..isComplete = true,
          toolId: i == 0 ? .highlighter : .ballpointPen,
        )..addPoints(points);
        page.strokes.add(s);
      }
      final (body, _) = info.saveToBinary(currentPageIndex: 0);
      final snapshot = await store.commit(demoPath, [
        (file: null, bytes: body),
      ], expected: previous);
      await _record(snapshot, allowNew: true);
      return snapshot;
    } finally {
      info.dispose();
    }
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
      allowNew: created && options.automatic,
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
    final ids = (await status()).notes
        .map((n) => n['store_id'])
        .whereType<String>()
        .toSet();
    await for (final snapshot in store.committedHeads()) {
      if (!ids.contains(snapshot.noteId)) continue;
      await store.verify(snapshot);
      await _record(snapshot, allowNew: false);
    }
  }

  Future<bool> pump(
    DriveApi api, {
    required bool Function() allowed,
    bool manual = false,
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
      ).publish,
      canPublish: canRun,
      output: initial.pdf ? null : .source,
    );
    try {
      for (int i = 0; i < limit && canRun(); i++) {
        if (!await coordinator.runOne()) break;
      }
      return (await status()).due != null;
    } finally {
      coordinator.dispose();
    }
  }
}

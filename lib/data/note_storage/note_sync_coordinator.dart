import 'dart:async';

import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';
import 'package:saber/data/raster_surface_unavailable.dart';

typedef CommitCheckpoint = void Function(Map<String, dynamic> state);
typedef NotePublisher = Future<RemoteNoteVersion> Function(
  SyncClaim claim,
  RemoteNoteVersion? remote,
  CommitCheckpoint checkpoint,
);

class LostNoteSyncLease implements Exception {
  const new();
}

/// Only applies before the first remote mutation, without a staged file.
class InvalidLocalDraft implements Exception {
  const new();
}

/// Both a foreground timer and a background entry point use this runner.
/// This service holds no queue in memory. The database supplies the next wake
/// and fences every resumed upload with a lease specific to that attempt.
class NoteSyncCoordinator {
  new({
    required this.openIndex,
    required this.library,
    required this.publish,
    required this.canPublish,
    this.output = NoteOutput.source,
    this.foreground = true,
    int Function()? clock,
  }) : clock = clock ?? _now;

  final NoteMetadataIndex Function() openIndex;
  final NoteLibrary library;
  final NotePublisher publish;

  /// Null allows the paired Source/PDF publisher to service either queue.
  final NoteOutput? output;
  final bool foreground;
  final bool Function() canPublish;
  final int Function() clock;
  Timer? _wake;
  var _running = false;
  var _disposed = false;

  static int _now() => DateTime.now().millisecondsSinceEpoch;

  /// Called after durable note publication, on startup, or on foreground resume.
  void wake() {
    _wake?.cancel();
    if (_disposed || !canPublish() || _running) return;
    final index = openIndex();
    final int? due;
    try {
      due = index.nextWake(library, output: output, foreground: foreground);
    } finally {
      index.close();
    }
    if (due == null) return;
    final wait = due - clock();
    _wake = Timer(Duration(milliseconds: wait > 0 ? wait : 0), () async {
      // No progress includes a surface transition. Do not spin on a due
      // foreground job before the next explicit wake from the lifecycle.
      if (await runOne()) wake();
    });
  }

  void requestExitSync(String noteId) {
    if (_disposed) return;
    final index = openIndex();
    try {
      index.requestNow(library, noteId, clock());
    } finally {
      index.close();
    }
    wake();
  }

  Future<bool> runOne() async {
    if (_disposed || _running || !canPublish()) return false;
    _running = true;
    try {
      final index = openIndex();
      try {
        final claim = index.claim(
          library,
          clock(),
          output: output,
          foreground: foreground,
        );
        if (claim == null) return false;
        void checkpoint(Map<String, dynamic> state) {
          if (_disposed ||
              !canPublish() ||
              !index.checkpoint(claim, state, clock())) {
            throw const LostNoteSyncLease();
          }
        }

        try {
          final result = await publish(
            claim,
            index.remote(claim.key),
            checkpoint,
          );
          if (!_disposed && canPublish()) index.finish(claim, result, clock());
        } on LostNoteSyncLease {
          // The next owner must reconcile the same operation and checkpoint.
        } on RasterSurfaceUnavailable {
          index.deferUntilForeground(claim, clock());
          // A background worker can still service the remaining jobs. A
          // just-hidden foreground runner must refresh its lifecycle first.
          return !foreground;
        } on DriveFailure catch (failure) {
          index.fail(
            claim,
            clock(),
            conflict: failure.code == .conflict || failure.code == .integrity,
            error: failure.code.name,
            retryAfter: failure.retryAfter,
          );
        } on InvalidLocalDraft {
          if (!index.rejectInvalidDraft(claim, clock())) {
            index.fail(claim, clock(), conflict: true, error: 'format');
          }
        } on FormatException {
          index.fail(claim, clock(), conflict: true, error: 'format');
        } on Exception {
          index.fail(claim, clock(), error: 'interrupted');
        }
        return true;
      } finally {
        index.close();
      }
    } finally {
      _running = false;
    }
  }

  void dispose() {
    _disposed = true;
    _wake?.cancel();
  }
}

/// Coalesce network traffic while preserving a maximum delay for large media.
Duration sourceDelay(NoteSnapshot snapshot) {
  final total = snapshot.members.fold<int>(0, (sum, part) => sum + part.length);
  // A full source plus a reading copy of a 200 MiB scan costs ~400 MiB.
  // Bound sustained editing to one batch per 9/3 minutes for large notes.
  if (total >= 100000000) return const Duration(minutes: 3);
  if (total >= 20000000) return const Duration(minutes: 1);
  return NoteMetadataIndex.debounce;
}

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:saber_file_digest/saber_file_digest.dart';
import 'package:uuid/uuid.dart';

part 'note_directory_move.dart';
part 'note_group_restore.dart';
part 'note_retirement.dart';

typedef NotePart = ({File? file, List<int>? bytes});
typedef SnapshotPart = ({String digest, int length});

enum NoteCommitStage { prepared, attachment, body, cleaned, indexed }

class NoteSnapshot {
  new({
    required this.noteId,
    required this.path,
    required this.version,
    required this.committedAt,
    this.enrolledAccount,
    required List<SnapshotPart> members,
  }) : members = List.unmodifiable(members) {
    if (!_safeId.hasMatch(noteId) ||
        version < 1 ||
        members.isEmpty ||
        (enrolledAccount != null && !_hexDigest.hasMatch(enrolledAccount!))) {
      throw const FormatException('Invalid snapshot identity or version');
    }
  }

  factory fromJson(Map<String, dynamic> json) => NoteSnapshot(
    noteId: json['noteId'] as String,
    path: json['path'] as String,
    version: json['version'] as int,
    committedAt: json['committedAt'] as int,
    enrolledAccount: json['enrolledAccount'] as String?,
    members: (json['members'] as List).map((member) {
      final part = member as List;
      final digest = part[0] as String;
      final length = part[1] as int;
      if (!_hexDigest.hasMatch(digest) || length < 0) {
        throw const FormatException('Invalid snapshot member');
      }
      return (digest: digest, length: length);
    }).toList(),
  );

  final String noteId;
  final String path;
  final int version;
  final int committedAt;

  /// A one-way identity hash captured at an authorized editor creation.
  /// It stays in the local journal, never in the source archive or PDF.
  final String? enrolledAccount;
  final List<SnapshotPart> members;

  String get digest => groupDigest(members);

  static String groupDigest(List<SnapshotPart> members) => sha256
      .convert(utf8.encode(jsonEncode(members.map(_partJson).toList())))
      .toString();

  static final _safeId = RegExp(r'^[a-zA-Z0-9_-]{1,100}$');
  static final _hexDigest = RegExp(r'^[a-f0-9]{64}$');
  static List<Object> _partJson(SnapshotPart part) => [
    part.digest,
    part.length,
  ];

  Map<String, dynamic> toJson() => {
    'noteId': noteId,
    'path': path,
    'version': version,
    'committedAt': committedAt,
    'enrolledAccount': ?enrolledAccount,
    'members': members.map(_partJson).toList(),
  };
}

/// The journal is the recovery protocol. Canonical .sbn2 files remain readable
/// by Saber. The head manifest is the single publication point for consumers
/// that need the whole group, including synchronization.
class NoteFileGroupStore {
  new(this.root, {this.afterStage, this.onRetired});

  static const storageName = '.saber-local-versions';
  static const _uuid = Uuid();
  static final _operations = <String, Future<void>>{};
  static final _checked =
      <String, ({SnapshotPart part, DateTime modified, DateTime changed})>{};

  final Directory root;
  final FutureOr<void> Function(NoteCommitStage stage)? afterStage;
  final Future<void> Function(String path, String? storeId)? onRetired;

  Directory get directory => Directory(p.join(root.path, storageName));
  Directory get _journalDirectory => Directory(p.join(directory.path, 'notes'));
  Directory get _blobs => Directory(p.join(directory.path, 'blobs'));
  Directory get _staging => Directory(p.join(directory.path, 'staging'));
  static final _liveStaging = <String>{};

  File member(NoteSnapshot snapshot, int index) =>
      _blob(snapshot.members[index].digest);

  /// Reject substituted bodies and broken attachment sets before offering an
  /// editable page. Opening a scanned handout does not hash every PDF twice.
  /// Commits check referenced attachments and publication verifies all bytes.
  Future<Uint8List> readEditorBody(NoteSnapshot snapshot) {
    final parts = snapshot.members;
    final objects = _blobs.path;
    final projection = _projection(snapshot.path, 0).path;
    return Isolate.run(() async {
      for (final (i, part) in parts.indexed) {
        for (final path in [
          p.join(objects, part.digest),
          if (i == 0) projection else '$projection.${i - 1}',
        ]) {
          if (FileSystemEntity.typeSync(path, followLinks: false) !=
                  FileSystemEntityType.file ||
              File(path).lengthSync() != part.length) {
            throw const FileSystemException('Incomplete local note group');
          }
        }
      }
      final expected = parts.first.digest;
      final body = File(p.join(objects, expected)).readAsBytesSync();
      if (sha256.convert(body).toString() != expected ||
          (await sha256.bind(File(projection).openRead()).first).toString() !=
              expected) {
        throw const FileSystemException('Local note body mismatch');
      }
      return body;
    });
  }

  bool isWriting(String path) =>
      _operations.containsKey(_projection(path, 0).absolute.path);

  bool hasProjectionOrJournal(String path) =>
      _projection(path, 0).existsSync() ||
      isWriting(path) ||
      _pending(path).existsSync();

  Stream<NoteSnapshot> committedHeads() async* {
    if (!_journalDirectory.existsSync()) return;
    await for (final entry in _journalDirectory.list(followLinks: false)) {
      if (entry is! Directory) continue;
      final snapshot = await _load(File(p.join(entry.path, 'head.json')));
      if (snapshot == null || !_projection(snapshot.path, 0).existsSync())
        continue;
      yield snapshot;
    }
  }

  Future<NoteSnapshot?> open(String path, {bool adopt = false}) =>
      _exclusive(path, () async {
        await _recover(path);
        if (!_projection(path, 0).existsSync()) return null;
        return await _load(_head(path)) ?? (adopt ? await _adopt(path) : null);
      });

  Future<List<NoteSnapshot>> recoverAll({
    FolderMoved? onFolderMoved,
    void Function(Object error, StackTrace stack)? onNoteError,
  }) async {
    await _recoverFolderMoves(onFolderMoved);
    final recovered = <NoteSnapshot>[];
    if (!_journalDirectory.existsSync()) return recovered;
    await for (final entry in _journalDirectory.list(followLinks: false)) {
      if (entry is! Directory) continue;
      try {
        final retiring = await _load(File(p.join(entry.path, 'retiring.json')));
        if (retiring != null) {
          if (!p.equals(_slot(retiring.path).path, entry.path)) {
            throw const FormatException('Mismatched retirement slot');
          }
          await _exclusive(
            retiring.path,
            () => _recoverRetirement(retiring.path),
          );
        }
        final moveLog = File(p.join(entry.path, 'move.json'));
        if (moveLog.existsSync()) {
          final record =
              jsonDecode(await moveLog.readAsString()) as Map<String, dynamic>;
          final from = record['from'] as String;
          final to = NoteSnapshot.fromJson(
            record['to'] as Map<String, dynamic>,
          );
          if (!p.equals(_slot(from).path, entry.path)) {
            throw const FormatException('Move journal path mismatch');
          }
          await _withMoveLock(from, to.path, () => _finishMove(from, to));
        }
        final pending = File(p.join(entry.path, 'pending.json'));
        final snapshot = await _load(pending);
        if (snapshot == null) continue;
        if (_slot(snapshot.path).path != entry.path) {
          throw const FormatException('Note journal slot mismatch');
        }
        final result = await _exclusive(
          snapshot.path,
          () => _recover(snapshot.path),
        );
        if (result != null) recovered.add(result);
      } catch (error, stack) {
        // Startup can isolate a conflicted slot. Operations like a folder
        // rename still require all journals to resolve and omit this hook.
        if (onNoteError == null) rethrow;
        onNoteError(error, stack);
      }
    }
    return recovered;
  }

  Future<bool> move(String from, String to) => _withMoveLock(
    from,
    to,
    () async {
      await _recover(from);
      final previous = await _load(_head(from));
      if (previous == null) return false;
      if (_head(to).existsSync() ||
          _pending(to).existsSync() ||
          _retirement(to).existsSync() ||
          _moveLog(to).existsSync() ||
          _projection(to, 0).existsSync()) {
        throw StateError('A local note already exists at the move destination');
      }
      await _verifyProjection(previous);
      final moved = NoteSnapshot(
        noteId: previous.noteId,
        enrolledAccount: previous.enrolledAccount,
        path: to,
        version: previous.version,
        committedAt: previous.committedAt,
        members: previous.members,
      );
      await _writeRecord(_moveLog(from), {'from': from, 'to': moved.toJson()});
      await _finishMove(from, moved);
      return true;
    },
  );

  Future<T> _withMoveLock<T>(
    String from,
    String to,
    Future<T> Function() action,
  ) {
    if (from == to) throw ArgumentError('Move requires two distinct paths');
    final paths = [from, to]..sort();
    return _exclusive(paths.first, () => _exclusive(paths.last, action));
  }

  Future<void> _finishMove(String from, NoteSnapshot moved) async {
    final old = await _load(_head(from));
    final destination = await _load(_head(moved.path));
    if ((old == null && destination == null) ||
        _pending(from).existsSync() ||
        _pending(moved.path).existsSync() ||
        _moveLog(moved.path).existsSync() ||
        [old, destination].nonNulls.any(
          (s) =>
              s.noteId != moved.noteId ||
              s.version != moved.version ||
              s.digest != moved.digest,
        ) ||
        (old != null && old.path != from) ||
        (destination != null && destination.path != moved.path)) {
      throw const FileSystemException(
        'Move journal conflicts with another note',
      );
    }
    for (var i = 0; i < moved.members.length; i++) {
      await _checkDestination(_projection(from, i), moved.members[i]);
      final target = _projection(moved.path, i);
      if (target.existsSync() && !await _matches(target, moved.members[i])) {
        throw const FileSystemException('Move destination changed');
      }
    }
    await verify(moved);
    await _project(moved, obsolete: null);
    await _writeJson(_head(moved.path), moved);
    for (var i = moved.members.length - 1; i >= 0; i--) {
      final source = _projection(from, i);
      if (await _matches(source, moved.members[i], force: true))
        await source.delete();
    }
    if (_head(from).existsSync()) await _head(from).delete();
    await _moveLog(from).delete();
  }

  /// Imports an existing group's current bytes without modifying its files.
  Future<NoteSnapshot> _adopt(String path) async {
    final parts = <SnapshotPart>[];
    for (var index = 0; _projection(path, index).existsSync(); index++) {
      parts.add(await _stage((file: _projection(path, index), bytes: null)));
    }
    if (parts.isEmpty) throw StateError('Existing note disappeared');
    final snapshot = NoteSnapshot(
      noteId: _uuid.v4(),
      path: path,
      version: 1,
      committedAt: DateTime.now().millisecondsSinceEpoch,
      members: parts,
    );
    await _record(snapshot);
    return snapshot;
  }

  Future<NoteSnapshot> commit(
    String path,
    List<NotePart> parts, {
    required NoteSnapshot? expected,
    String? enrollNewFor,
  }) => _exclusive(path, () async {
    if (parts.isEmpty) throw ArgumentError('The note body is required');
    await _recover(path);
    final previous = await _load(_head(path));
    if (previous?.noteId != expected?.noteId ||
        previous?.version != expected?.version ||
        previous?.enrolledAccount != expected?.enrolledAccount ||
        previous?.digest != expected?.digest) {
      throw StateError('The note changed after this editor opened it');
    }
    if (previous == null) {
      if (_projection(path, 0).existsSync()) {
        throw StateError('An unregistered note already exists at this path');
      }
    } else {
      await _verifyProjection(previous);
    }
    final members = [for (final part in parts) await _stage(part)];
    if (previous != null && _sameGroup(previous.members, members))
      return previous;
    final next = NoteSnapshot(
      noteId: previous?.noteId ?? _uuid.v4(),
      enrolledAccount: previous == null
          ? enrollNewFor
          : previous.enrolledAccount,
      path: path,
      version: (previous?.version ?? 0) + 1,
      committedAt: DateTime.now().millisecondsSinceEpoch,
      members: members,
    );
    return _publish(next, previous);
  });

  Future<NoteSnapshot> _publish(
    NoteSnapshot next,
    NoteSnapshot? previous,
  ) async {
    final path = next.path;
    await _writeJson(_pending(path), next);
    await afterStage?.call(.prepared);
    await _project(next, obsolete: previous);
    await _record(next);
    await afterStage?.call(.indexed);
    await _pending(path).delete();
    return next;
  }

  Future<NoteSnapshot?> _recover(String path) async {
    await _recoverRetirement(path);
    final log = _pending(path);
    final pending = await _load(log);
    if (pending == null) return null;
    if (pending.path != path)
      throw const FormatException('Note journal path mismatch');
    final previous = await _load(_head(path));
    if (previous != null &&
        (previous.noteId != pending.noteId ||
            previous.enrolledAccount != pending.enrolledAccount ||
            previous.path != path ||
            pending.version > previous.version + 1)) {
      throw StateError('Mismatched note recovery identity');
    }
    if (previous != null && previous.version >= pending.version) {
      if (previous.version != pending.version ||
          previous.digest != pending.digest) {
        throw StateError('Conflicting note recovery journal');
      }
      await verify(previous);
      await _verifyProjection(previous);
      await log.delete();
      return previous;
    }

    try {
      await verify(pending);
    } on FileSystemException {
      if (previous == null) rethrow;
      await verify(previous);
      await _project(previous, obsolete: pending);
      await log.delete();
      return previous;
    }

    await _project(pending, obsolete: previous);
    await _record(pending);
    await log.delete();
    return pending;
  }

  Future<void> verify(NoteSnapshot snapshot) async {
    if (snapshot.members.isEmpty) {
      throw const FileSystemException('Snapshot is missing its body');
    }
    for (final part in snapshot.members) {
      if (!await _matches(_blob(part.digest), part, force: true)) {
        throw const FileSystemException('Snapshot member failed verification');
      }
    }
  }

  Future<void> _verifyProjection(NoteSnapshot snapshot) async {
    for (var i = 0; i < snapshot.members.length; i++) {
      if (!await _matches(_projection(snapshot.path, i), snapshot.members[i])) {
        throw const FileSystemException(
          'The local note was modified outside the editor',
        );
      }
    }
  }

  Future<void> _project(
    NoteSnapshot snapshot, {
    required NoteSnapshot? obsolete,
  }) async {
    SnapshotPart? prior(int i) =>
        obsolete != null && i < obsolete.members.length
        ? obsolete.members[i]
        : null;
    // A stopped process leaves a mixture of old and new projections. Check
    // the whole set before resuming, including attachments we would retire.
    for (
      var i = 0;
      i < snapshot.members.length || i < (obsolete?.members.length ?? 0);
      i++
    ) {
      final target = _projection(snapshot.path, i);
      if (i < snapshot.members.length &&
          await _matches(target, snapshot.members[i])) {
        continue;
      }
      await _checkDestination(target, prior(i));
    }
    for (final index in [
      for (var i = 1; i < snapshot.members.length; i++) i,
      0,
    ]) {
      final target = _projection(snapshot.path, index);
      final part = snapshot.members[index];
      if (!await _matches(target, part)) {
        await _publishFile(_blob(part.digest), target, part, prior(index));
      }
      await afterStage?.call(index == 0 ? .body : .attachment);
    }
    // Obsolete projected attachments are already protected by immutable blobs.
    if (obsolete != null) {
      for (var i = snapshot.members.length; i < obsolete.members.length; i++) {
        final target = _projection(snapshot.path, i);
        await _checkDestination(target, obsolete.members[i], force: true);
        if (target.existsSync()) await target.delete();
      }
    }
    await afterStage?.call(.cleaned);
  }

  Future<void> _record(NoteSnapshot snapshot) async {
    final version = File(
      p.join(
        directory.path,
        'snapshots',
        snapshot.noteId,
        '${snapshot.version}.json',
      ),
    );
    await _writeJson(version, snapshot);
    await _writeJson(_head(snapshot.path), snapshot);
  }

  Future<SnapshotPart> _stage(NotePart part) async {
    final source = part.file;
    final bytes = part.bytes;
    if ((source == null) == (bytes == null))
      throw ArgumentError('Invalid note member');
    if (source != null &&
        p.equals(p.dirname(source.absolute.path), _blobs.absolute.path) &&
        NoteSnapshot._hexDigest.hasMatch(p.basename(source.path))) {
      final saved = (
        digest: p.basename(source.path),
        length: await source.length(),
      );
      if (!await _matches(source, saved)) {
        throw const FileSystemException(
          'Immutable note member failed verification',
        );
      }
      return saved;
    }
    final digest = source == null
        ? await _hashBytes(bytes!)
        : await _hash(source);
    final length = source == null ? bytes!.length : await source.length();
    final checked = (digest: digest, length: length);
    final blob = _blob(digest);
    if (!blob.existsSync()) {
      final staged = source == null
          ? await _stageBytes(Stream.value(bytes!))
          : await _stageFile(source, length);
      try {
        if (!await _matches(staged, checked)) {
          throw const FileSystemException(
            'Note member changed while it was staged',
          );
        }
        await blob.parent.create(recursive: true);
        if (!blob.existsSync()) await _publishChecked(staged, blob, checked);
      } finally {
        await _eraseStaging(staged);
      }
    } else if (!await _matches(blob, checked)) {
      throw const FileSystemException(
        'Existing snapshot member failed verification',
      );
    }
    return checked;
  }

  Future<void> _checkDestination(
    File target,
    SnapshotPart? previous, {
    bool force = false,
  }) async {
    final type = FileSystemEntity.typeSync(target.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type != FileSystemEntityType.file ||
        previous == null ||
        !await _matches(target, previous, force: force)) {
      throw const FileSystemException('Note destination changed during save');
    }
  }

  Future<void> _publishFile(
    File source,
    File target,
    SnapshotPart part,
    SnapshotPart? replacing,
  ) async {
    final staged = await _stageFile(source, part.length);
    try {
      if (!await _matches(staged, part)) {
        throw const FileSystemException('Projected note member changed');
      }
      await target.parent.create(recursive: true);
      // Narrow the race after a long copy. This is not a filesystem CAS.
      await _checkDestination(target, replacing, force: true);
      await _publishChecked(staged, target, part);
    } finally {
      await _eraseStaging(staged);
    }
  }

  Future<void> _publishChecked(
    File staged,
    File target,
    SnapshotPart part,
  ) async {
    await staged.rename(target.path);
    _checked.remove(staged.path);
    _remember(target, part, target.statSync());
  }

  Future<void> _writeJson(File target, NoteSnapshot snapshot) async {
    await _writeRecord(target, snapshot.toJson());
  }

  Future<void> _writeRecord(File target, Object data) async {
    final staged = await _stageBytes(
      Stream.value(utf8.encode(jsonEncode(data))),
    );
    try {
      await target.parent.create(recursive: true);
      await staged.rename(target.path);
    } finally {
      await _eraseStaging(staged);
    }
  }

  Future<File> _stageBytes(Stream<List<int>> bytes) =>
      _withStaging((staged) async {
        final target = await staged.open(mode: FileMode.writeOnly);
        try {
          await for (final block in bytes) {
            await target.writeFrom(block);
          }
          await target.flush();
        } finally {
          await target.close();
        }
      });

  Future<File> _stageFile(File source, int length) {
    if (length < 1024 * 1024) return _stageBytes(source.openRead());
    return _withStaging(
      (staged) => _copyLarge(source.path, staged.path, length),
    );
  }

  // Reuse one buffer on a worker instead of scheduling thousands of reads
  // and writes on the editor isolate. Callers still hash the staged bytes.
  static Future<void> _copyLarge(String from, String to, int length) =>
      Isolate.run(() {
        final input = File(from).openSync();
        try {
          final output = File(to).openSync(mode: FileMode.writeOnly);
          try {
            final buffer = Uint8List(512 * 1024);
            var copied = 0;
            while (copied < length) {
              final count = input.readIntoSync(buffer);
              if (count == 0 || copied + count > length) {
                throw const FileSystemException(
                  'Attachment changed during copy',
                );
              }
              output.writeFromSync(buffer, 0, count);
              copied += count;
            }
            if (input.lengthSync() != length) {
              throw const FileSystemException('Attachment changed during copy');
            }
            output.flushSync();
          } finally {
            output.closeSync();
          }
        } finally {
          input.closeSync();
        }
      });

  Future<File> _withStaging(Future<void> Function(File) write) async {
    await _staging.create(recursive: true);
    final staged = File(p.join(_staging.path, _uuid.v4()));
    _liveStaging.add(staged.path);
    try {
      await write(staged);
      return staged;
    } catch (_) {
      await _eraseStaging(staged);
      rethrow;
    }
  }

  Future<void> _eraseStaging(File staged) async {
    try {
      if (staged.existsSync()) await staged.delete();
    } finally {
      _liveStaging.remove(staged.path);
    }
  }

  Future<void> removeAbandonedStaging() async {
    if (!_staging.existsSync()) return;
    final oldestLive = DateTime.now().subtract(const Duration(days: 1));
    await for (final entry in _staging.list(followLinks: false)) {
      if (entry is File &&
          !_liveStaging.contains(entry.path) &&
          entry.lastModifiedSync().isBefore(oldestLive)) {
        await entry.delete();
      }
    }
  }

  static Future<String> _hashBytes(List<int> bytes) async {
    if (bytes.length < 64 * 1024) return sha256.convert(bytes).toString();
    return Isolate.run(() => sha256.convert(bytes).toString());
  }

  static Future<String> _hash(File file) async {
    final native = await androidFileDigest(file);
    if (native != null) return native.sha256;
    return Isolate.run(() async {
      final digest = await sha256.bind(file.openRead()).first;
      return digest.toString();
    });
  }

  static Future<bool> _matches(
    File file,
    SnapshotPart part, {
    bool force = false,
  }) async {
    if (FileSystemEntity.isLinkSync(file.path)) return false;
    final before = file.statSync();
    if (before.type != FileSystemEntityType.file || before.size != part.length)
      return false;
    final cached = _checked[file.path];
    if (!force &&
        cached?.part == part &&
        cached?.modified == before.modified &&
        cached?.changed == before.changed) {
      return true;
    }
    if (await _hash(file) != part.digest) return false;
    final after = file.statSync();
    if (after.modified != before.modified ||
        after.changed != before.changed ||
        after.size != before.size) {
      return false;
    }
    _remember(file, part, after);
    return true;
  }

  static void _remember(File file, SnapshotPart part, FileStat stat) {
    if (_checked.length >= 2048) _checked.remove(_checked.keys.first);
    _checked[file.path] = (
      part: part,
      modified: stat.modified,
      changed: stat.changed,
    );
  }

  static bool _sameGroup(List<SnapshotPart> a, List<SnapshotPart> b) {
    if (a.length != b.length) return false;
    return a.indexed.every((entry) => entry.$2 == b[entry.$1]);
  }

  Future<NoteSnapshot?> _load(File file) async {
    if (!file.existsSync()) return null;
    final snapshot = NoteSnapshot.fromJson(
      jsonDecode(await file.readAsString()) as Map<String, dynamic>,
    );
    // A well-formed record in another path's slot must not redirect reads,
    // adoption, replay or catalog registration to a different note.
    if (!p.equals(_slot(snapshot.path).path, file.parent.path)) {
      throw const FormatException('Misplaced note record');
    }
    return snapshot;
  }

  File _blob(String digest) => File(p.join(_blobs.path, digest));
  File _head(String path) => File(p.join(_slot(path).path, 'head.json'));
  File _pending(String path) => File(p.join(_slot(path).path, 'pending.json'));
  File _moveLog(String path) => File(p.join(_slot(path).path, 'move.json'));

  Directory _slot(String path) => Directory(
    p.join(
      _journalDirectory.path,
      sha256.convert(utf8.encode(path)).toString(),
    ),
  );

  File _projection(String path, int index) {
    if (!path.startsWith('/') ||
        p.posix.normalize(path) != path ||
        path == '/' ||
        path.contains(':') ||
        path.contains(r'\') ||
        path.split('/').contains(storageName)) {
      throw ArgumentError('Invalid note path');
    }
    return File(
      p.join(
        root.path,
        '${path.substring(1)}.sbn2${index == 0 ? '' : '.${index - 1}'}',
      ),
    );
  }

  Future<T> _exclusive<T>(String path, Future<T> Function() action) async {
    final key = _projection(path, 0).absolute.path;
    if (NoteDirectoryMove._blocked(key)) {
      throw const FileSystemException('Folder rename in progress');
    }
    final previous = _operations[key];
    final release = Completer<void>();
    _operations[key] = release.future;
    try {
      await previous;
      return await action();
    } finally {
      if (identical(_operations[key], release.future)) _operations.remove(key);
      release.complete();
    }
  }
}

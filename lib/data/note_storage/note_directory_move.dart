part of 'note_file_group_store.dart';

enum FolderMoveStage { prepared, renamed, published, reindexed }

typedef FolderMoved = Future<void> Function(
  String from,
  String to,
  List<NoteSnapshot> moved,
);

/// A user-requested rename within one library. The filesystem moves the
/// directory once, so large PDFs are not copied. File-group heads live
/// outside it and are rebound by a separate, replayable record.
extension NoteDirectoryMove on NoteFileGroupStore {
  static final _busy = <String>{};
  Directory get _folderLogs =>
      Directory(p.join(directory.path, 'folder-moves'));

  static bool _blocked(String file) =>
      _busy.any((folder) => p.equals(folder, file) || p.isWithin(folder, file));

  Directory _folder(String path) {
    if (path == '/' ||
        !path.startsWith('/') ||
        path.contains(r'\') ||
        path.contains(':') ||
        p.posix.normalize(path) != path ||
        path
            .toLowerCase()
            .split('/')
            .contains(NoteFileGroupStore.storageName)) {
      throw ArgumentError('Invalid library folder');
    }
    final folder = Directory(p.join(root.path, path.substring(1)));
    var current = folder;
    while (!p.equals(current.absolute.path, root.absolute.path)) {
      if (!p.isWithin(root.absolute.path, current.absolute.path) ||
          FileSystemEntity.isLinkSync(current.path)) {
        throw const FileSystemException('Unsafe library folder');
      }
      current = current.parent;
    }
    return folder;
  }

  Future<void> _lockedFolders(
    String from,
    String to,
    Future<void> Function(Directory, Directory) action,
  ) async {
    final old = _folder(from);
    final next = _folder(to);
    if (!p.equals(old.parent.path, next.parent.path) ||
        p.equals(old.path, next.path)) {
      throw ArgumentError('Rename requires distinct sibling folders');
    }
    final paths = [old.absolute.path, next.absolute.path];
    if (paths.any(
      (folder) =>
          _blocked(folder) ||
          _busy.any((other) => p.isWithin(folder, other)) ||
          NoteFileGroupStore._operations.keys.any(
            (key) => p.isWithin(folder, key),
          ),
    )) {
      throw const FileSystemException(
        'An operation in this folder is still active',
      );
    }
    _busy.addAll(paths);
    try {
      await action(old, next);
    } finally {
      _busy.removeAll(paths);
    }
  }

  Future<void> moveFolder(
    String from,
    String to, {
    FolderMoved? onMoved,
    FutureOr<void> Function(FolderMoveStage stage)? afterStage,
  }) async {
    // Check before recovery too. Recovery itself acquires per-file locks
    // and must not wait on the save that requested this rename.
    final source = _folder(from);
    final target = _folder(to);
    if (NoteFileGroupStore._operations.keys.any(
      (key) =>
          p.isWithin(source.absolute.path, key) ||
          p.isWithin(target.absolute.path, key),
    )) {
      throw const FileSystemException('A save in this folder is still active');
    }
    await recoverAll(onFolderMoved: onMoved);
    await _lockedFolders(from, to, (old, next) async {
      if (!old.existsSync() ||
          FileSystemEntity.typeSync(next.path, followLinks: false) !=
              FileSystemEntityType.notFound) {
        throw const FileSystemException('Missing source or occupied folder');
      }
      final originals = <NoteSnapshot>[];
      await for (final file in old.list(recursive: true, followLinks: false)) {
        if (file is Link)
          throw const FileSystemException('Linked folder member');
        if (file is! File || !file.path.endsWith('.sbn2')) continue;
        final relative = p
            .relative(file.path, from: old.path)
            .replaceAll(r'\', '/');
        final path = p.posix.withoutExtension('$from/$relative');
        final snapshot = await _load(_head(path));
        if (snapshot == null) continue;
        final movedPath = '$to${path.substring(from.length)}';
        if (snapshot.path != path ||
            _head(movedPath).existsSync() ||
            _pending(movedPath).existsSync() ||
            _moveLog(movedPath).existsSync()) {
          throw const FileSystemException('Conflicting folder member');
        }
        await _verifyProjection(snapshot);
        originals.add(snapshot);
      }
      final log = File(
        p.join(_folderLogs.path, '${NoteFileGroupStore._uuid.v4()}.json'),
      );
      await _writeRecord(log, {
        'from': from,
        'to': to,
        'groups': [for (final s in originals) s.toJson()],
      });
      await afterStage?.call(.prepared);
      await _finishFolder(
        log,
        from,
        to,
        old,
        next,
        originals,
        onMoved,
        afterStage,
      );
    });
  }

  Future<void> _recoverFolderMoves(FolderMoved? onMoved) async {
    if (!_folderLogs.existsSync()) return;
    await for (final log in _folderLogs.list(followLinks: false)) {
      if (log is! File || !log.path.endsWith('.json')) continue;
      final record =
          jsonDecode(await log.readAsString()) as Map<String, dynamic>;
      final from = record['from'] as String;
      final to = record['to'] as String;
      final groups = (record['groups'] as List)
          .map((g) => NoteSnapshot.fromJson(g as Map<String, dynamic>))
          .toList();
      await _lockedFolders(
        from,
        to,
        (old, next) =>
            _finishFolder(log, from, to, old, next, groups, onMoved, null),
      );
    }
  }

  Future<void> _finishFolder(
    File log,
    String from,
    String to,
    Directory old,
    Directory next,
    List<NoteSnapshot> groups,
    FolderMoved? onMoved,
    FutureOr<void> Function(FolderMoveStage)? afterStage,
  ) async {
    final started = old.existsSync();
    if (started == next.existsSync() ||
        (started &&
            FileSystemEntity.typeSync(next.path, followLinks: false) !=
                FileSystemEntityType.notFound)) {
      throw const FileSystemException('Ambiguous directory rename');
    }
    final moved = <NoteSnapshot>[];
    for (final previous in groups) {
      if (!previous.path.startsWith('$from/'))
        throw const FormatException('Invalid folder journal');
      final current = NoteSnapshot(
        noteId: previous.noteId,
        enrolledAccount: previous.enrolledAccount,
        path: '$to${previous.path.substring(from.length)}',
        version: previous.version,
        committedAt: previous.committedAt,
        members: previous.members,
      );
      _projection(previous.path, 0);
      _projection(current.path, 0);
      final before = await _load(_head(previous.path));
      final after = await _load(_head(current.path));
      if ((before == null && after == null) ||
          [if (before != null) before, if (after != null) after].any(
            (head) =>
                head.noteId != previous.noteId ||
                head.digest != previous.digest ||
                head.version != previous.version,
          )) {
        throw const FileSystemException('Version changed during folder rename');
      }
      await _verifyProjection(started ? previous : current);
      moved.add(current);
    }
    if (started) await old.rename(next.path);
    await afterStage?.call(.renamed);
    for (final (i, head) in moved.indexed) {
      await _verifyProjection(head);
      await _writeJson(_head(head.path), head);
      final retired = _head(groups[i].path);
      if (retired.existsSync())
        await retired.delete(); // Superseded path pointer only.
      await afterStage?.call(.published);
    }
    await onMoved?.call(from, to, moved);
    await afterStage?.call(.reindexed);
    await log.delete();
  }
}

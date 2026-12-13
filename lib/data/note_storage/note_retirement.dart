part of 'note_file_group_store.dart';

/// Only the existing explicit removal action can create this journal. A
/// missing projection, a network listing or a scan never requests removal.
/// Replaying it never deletes a canonical file.
extension NoteRetirement on NoteFileGroupStore {
  File _retirement(String path) =>
      File(p.join(_slot(path).path, 'retiring.json'));

  Future<void> withUserRemoval(String path, Future<void> Function() remove) =>
      _exclusive(path, () async {
        if (_pending(path).existsSync() || _moveLog(path).existsSync()) {
          throw const FileSystemException(
            'Finish the pending note operation first',
          );
        }
        await _recoverRetirement(path);
        final previous = await _load(_head(path));
        if (previous == null) {
          await remove();
          await onRetired?.call(path, null);
          return;
        }
        if (previous.path != path) {
          throw const FormatException('Mismatched note removal');
        }
        await verifyInstalled(previous);
        await _writeJson(_retirement(path), previous);
        await remove();
        await _recoverRetirement(path);
      });

  Future<void> _recoverRetirement(String path) async {
    final log = _retirement(path);
    final snapshot = await _load(log);
    if (snapshot == null) return;
    final current = await _load(_head(path));
    if (snapshot.path != path ||
        _pending(path).existsSync() ||
        _moveLog(path).existsSync() ||
        (current != null &&
            (current.path != path ||
                snapshot.noteId != current.noteId ||
                snapshot.version != current.version ||
                snapshot.digest != current.digest))) {
      throw const FileSystemException('Conflicting removal journal');
    }
    final remaining = [
      for (int i = 0; i < snapshot.members.length; i++)
        if (FileSystemEntity.typeSync(
              _projection(path, i).path,
              followLinks: false,
            ) !=
            FileSystemEntityType.notFound)
          i,
    ];
    if (remaining.isNotEmpty) {
      // An interrupted removal can leave a subset of the group. Roll back
      // only absent members and never replace an externally changed file.
      if (current == null) {
        throw const FileSystemException('Removed path has been reused');
      }
      await verify(current);
      await _project(current, obsolete: null);
    } else {
      await onRetired?.call(path, snapshot.noteId);
      if (current != null) await _head(path).delete();
    }
    await log.delete();
  }
}

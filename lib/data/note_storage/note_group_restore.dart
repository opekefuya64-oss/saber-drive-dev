part of 'note_file_group_store.dart';

extension NoteGroupRestore on NoteFileGroupStore {
  /// Capture the input once. The editor measures the immutable object that
  /// will actually be installed, even for a file in a synced desktop folder.
  /// Never repurpose an existing editor path or attach a cloud account.
  Future<NoteSnapshot> createFromAttachment({
    required String path,
    required File source,
    required Future<List<int>> Function(File captured) buildBody,
    required void Function() beforeCommit,
  }) => _exclusive(path, () async {
    await _recover(path);
    if (await _load(_head(path)) != null) {
      throw StateError('Existing note protected');
    }
    await _checkEmpty(path);
    final attachment = await _stage((file: source, bytes: null));
    if (attachment.length == 0) throw const FormatException('Empty attachment');
    final body = await buildBody(_blob(attachment.digest));
    if (body.isEmpty) throw const FormatException('Empty note body');
    final main = await _stage((file: null, bytes: body));
    final next = NoteSnapshot(
      noteId: NoteFileGroupStore._uuid.v4(),
      path: path,
      version: 1,
      committedAt: DateTime.now().millisecondsSinceEpoch,
      members: [main, attachment],
    );
    await _checkEmpty(path);
    beforeCommit();
    return _publish(next, null);
  });

  /// Install only a decoded, independently verified remote group. The index
  /// reserves a local ID before download for post-commit crash recovery.
  Future<NoteSnapshot> installRestore({
    required String path,
    required String storeId,
    required int version,
    required String expectedDigest,
    required List<File> parts,
    required void Function() beforeCommit,
    Directory? downloadDirectory,
  }) => _exclusive(path, () async {
    if (version < 1 ||
        parts.isEmpty ||
        !RegExp(r'^[a-f0-9-]{36}$').hasMatch(storeId) ||
        !NoteSnapshot._hexDigest.hasMatch(expectedDigest)) {
      throw const FormatException('Invalid restore identity');
    }
    await _recover(path);
    final head = await _load(_head(path));
    if (head != null) {
      if (head.noteId != storeId ||
          head.version != version ||
          head.digest != expectedDigest) {
        throw StateError('Existing note protected');
      }
      await verify(head);
      await _verifyProjection(head);
      return head;
    }
    await _checkEmpty(path);
    final members = <SnapshotPart>[];
    // Private extracted downloads are already flushed, same-volume staging.
    // Reuse these after validation, without writing a second 200 MiB copy.
    final consume = downloadDirectory != null;
    if (consume &&
        (!p.equals(
              downloadDirectory.parent.path,
              p.join(directory.path, 'downloads'),
            ) ||
            !RegExp(r'^restore-[0-9a-f-]{36}-[a-zA-Z0-9]+$')
                .hasMatch(p.basename(downloadDirectory.path)) ||
            FileSystemEntity.isLinkSync(downloadDirectory.path))) {
      throw const FileSystemException('Unexpected restore staging directory');
    }
    for (final (i, file) in parts.indexed) {
      if (consume) {
        if (!p.equals(file.path, p.join(downloadDirectory.path, 'part-$i')) ||
            FileSystemEntity.isLinkSync(file.path)) {
          throw const FileSystemException('Unexpected restore input');
        }
        members.add((
          digest: await NoteFileGroupStore._hash(file),
          length: await file.length(),
        ));
      } else {
        members.add(await _stage((bytes: null, file: file)));
      }
    }
    final next = NoteSnapshot(
      noteId: storeId,
      path: path,
      version: version,
      committedAt: DateTime.now().millisecondsSinceEpoch,
      members: members,
    );
    if (next.digest != expectedDigest) {
      throw const FormatException('Remote group digest mismatch');
    }
    if (consume) {
      await _blobs.create(recursive: true);
      for (final (i, part) in members.indexed) {
        final target = _blob(part.digest);
        if (!target.existsSync()) {
          await _publishChecked(parts[i], target, part);
        } else if (!await NoteFileGroupStore._matches(
          target,
          part,
          force: true,
        )) {
          throw const FileSystemException('Existing restore blob changed');
        }
      }
    }
    await _checkEmpty(path);
    beforeCommit();
    return _publish(next, null);
  });

  Future<void> _checkEmpty(String path) async {
    final file = _projection(path, 0);
    var parent = file.parent;
    while (!p.equals(parent.absolute.path, root.absolute.path)) {
      if (!p.isWithin(root.absolute.path, parent.absolute.path) ||
          FileSystemEntity.isLinkSync(parent.path)) {
        throw const FileSystemException('Unsafe restore directory');
      }
      parent = parent.parent;
    }
    if (!file.parent.existsSync()) return;
    final name = p.basename(file.path).toLowerCase();
    await for (final entry in file.parent.list(followLinks: false)) {
      final child = p.basename(entry.path).toLowerCase();
      if (child == name ||
          child.startsWith('$name.') ||
          child == p.setExtension(name, '.sbn')) {
        throw const FileSystemException('Restore destination is occupied');
      }
    }
  }

  Future<void> verifyInstalled(NoteSnapshot snapshot) async {
    await verify(snapshot);
    await _verifyProjection(snapshot);
  }
}

import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;
import 'package:saber/data/drive_pdf/silent_pdf_export.dart';
import 'package:saber/data/editor/windows_close_guard.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_source_archive.dart';
import 'package:saber/data/note_storage/snapshot_document.dart';

/// A user-initiated local copy. Never publishes, modifies or reopens an
/// existing output. Only the requested snapshot is held during generation.
class WindowsExport {
  static final _moveNew = DynamicLibrary.open('kernel32.dll')
      .lookupFunction<
        Int32 Function(Pointer<Utf16>, Pointer<Utf16>),
        int Function(Pointer<Utf16>, Pointer<Utf16>)
      >('MoveFileW');

  Future<List<File>> write({
    required NoteFileGroupStore store,
    required List<NoteSnapshot> versions,
    required Directory folder,
    required bool pdf,
    void Function(int, int)? progress,
  }) {
    final captures = List<NoteSnapshot>.of(versions);
    return WindowsCloseGuard.instance.protect(
      () => _write(store, captures, folder, pdf, progress),
    );
  }

  Future<List<File>> _write(
    NoteFileGroupStore store,
    List<NoteSnapshot> versions,
    Directory folder,
    bool pdf,
    void Function(int, int)? progress,
  ) async {
    final target = await folder.resolveSymbolicLinks();
    final root = await store.root.resolveSymbolicLinks();
    if (p.equals(root, target) || p.isWithin(root, target)) {
      throw const ExportInsideLibrary();
    }
    final result = <File>[];
    for (final version in versions) {
      final name = p.posix.basename(version.path);
      if (name.trim().isEmpty ||
          name == '.' ||
          name == '..' ||
          RegExp(r'[<>:"/\\|?*\x00-\x1f]').hasMatch(name)) {
        throw const FormatException('Unsafe title');
      }
      final scratch = await folder.createTemp('.saber-copy-');
      try {
        final temporary = File(p.join(scratch.path, 'output.part'));
        await store.verify(version);
        if (pdf) {
          await SilentPdfExport.write(
            store,
            version,
            temporary,
            progress: progress,
          );
        } else {
          final doc = await SnapshotDocument.open(store, version);
          await doc.validateForRestore();
          await writeSnapshotSba(store, version, temporary);
        }
        if (await temporary.length() == 0) {
          throw const FileSystemException('Empty export');
        }
        result.add(
          await _publish(temporary, folder, name, pdf ? 'pdf' : 'sba'),
        );
      } finally {
        if (scratch.existsSync()) await scratch.delete(recursive: true);
      }
    }
    return result;
  }

  static Future<File> _publish(
    File temporary,
    Directory directory,
    String title,
    String extension,
  ) async {
    for (var i = 1; i <= 9999; i++) {
      final filename = i == 1 ? '$title.$extension' : '$title ($i).$extension';
      final target = File(p.join(directory.path, filename));
      if (FileSystemEntity.typeSync(target.path, followLinks: false) !=
          FileSystemEntityType.notFound)
        continue;
      // Unlike File.rename, MoveFileW fails if another process won the
      // destination name after the check. Both paths are on the same volume.
      if (Platform.isWindows) {
        final moved = using(
          (arena) => _moveNew(
            temporary.path.toNativeUtf16(allocator: arena),
            target.path.toNativeUtf16(allocator: arena),
          ),
        );
        if (moved != 0) return target;
        if (target.existsSync()) continue;
        throw const FileSystemException('Could not publish the new file');
      }
      // Non-Windows hosts exercise the renderer in tests only.
      return temporary.rename(target.path);
    }
    throw const FileSystemException('No unused destination name');
  }
}

class ExportInsideLibrary implements Exception {
  const new();
}

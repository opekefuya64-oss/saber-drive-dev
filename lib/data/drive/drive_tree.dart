import 'package:path/path.dart' as p;
import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';

enum DriveSpace {
  sample('drive-sample'),
  personal('drive-personal');

  new(this.key);
  final String key;
}

typedef DriveRoots = ({String root, String source, String pdf});

const changedDriveItem = DriveFailure(
  DriveFailureCode.conflict,
  'Drive identity, location or content changed',
);

/// Restrict restored names to normal, portable Saber path components. Never
/// use a remote value as a filesystem path before checking every component.
abstract final class NotePath {
  static final _invalid = RegExp(r'[\x00-\x1f\x7f\\/:*?"<>|]');
  static final _device = RegExp(
    r'^(con|prn|aux|nul|com[1-9]|lpt[1-9])(\.|$)',
    caseSensitive: false,
  );

  static void checkName(String name) {
    if (name.isEmpty ||
        name.startsWith('.') ||
        name.endsWith('.') ||
        name.trim() != name ||
        name.length > 180 ||
        _invalid.hasMatch(name) ||
        _device.hasMatch(name)) {
      throw const FormatException('Unsupported note name');
    }
  }

  static List<String> parts(String path) {
    if (path.toLowerCase().contains('/_whiteboard') ||
        !path.startsWith('/') ||
        path.length > 1500 ||
        p.posix.normalize(path) != path) {
      throw const FormatException('Unsafe note path');
    }
    final result = path.substring(1).split('/');
    if (result.length > 32)
      throw const FormatException('Too many path components');
    for (final part in result) {
      checkName(part);
    }
    return result;
  }

  static String filename(String path, NoteOutput output) =>
      '${parts(path).last}.${output == .source ? "sba" : "pdf"}';
}

/// Resolves only this app's tagged folders. Both workers share durable
/// preallocations. A previously confirmed folder is never recreated silently.
class DriveTree {
  new({
    required this.api,
    required this.index,
    required this.library,
    required this.space,
    required this.check,
  }) {
    if (library.library != space.key) throw changedDriveItem;
  }

  final DriveApi api;
  final NoteMetadataIndex index;
  final NoteLibrary library;
  final DriveSpace space;
  final void Function() check;

  Future<DriveRoots> roots({
    required bool create,
    bool allowMissingPdf = false,
  }) async {
    final sample = space == DriveSpace.sample;
    final parent = sample
        ? await _folder(
            'root',
            'Saber Drive Dev Tests',
            'wrapper',
            create: create,
          )
        : 'root';
    final root = await _folder(
      parent,
      'Saber_Notes',
      sample ? 'root' : 'personalRoot',
      create: create,
    );
    final source = await _folder(
      root,
      'Source',
      sample ? 'source' : 'personalSource',
      create: create,
    );
    final String pdf;
    try {
      pdf = await _folder(
        root,
        'PDF',
        sample ? 'pdf' : 'personalPdf',
        create: create,
      );
    } on DriveFailure catch (error) {
      if (!allowMissingPdf || create || error.code != .conflict) rethrow;
      // Source remains recoverable if the separate reading folder is lost.
      return (root: root, source: source, pdf: '');
    }
    return (root: root, source: source, pdf: pdf);
  }

  Future<String> directory(
    DriveRoots roots,
    String path,
    NoteOutput output, {
    required bool create,
  }) async {
    var parent = output == .source ? roots.source : roots.pdf;
    final names = NotePath.parts(path);
    for (final name in names.take(names.length - 1)) {
      parent = await _folder(parent, name, 'noteDirectory', create: create);
    }
    return parent;
  }

  Future<String> _folder(
    String parent,
    String name,
    String role, {
    required bool create,
  }) async {
    check();
    final saved = index.folder(library, parent, name);
    final entries = await api.listEntries(
      parent,
      folders: true,
      role: parent == 'root' && space == DriveSpace.sample ? role : null,
    );
    final matches = entries
        .where((f) => f.name.toLowerCase() == name.toLowerCase())
        .toList();
    if (matches.length > 1 ||
        (role != 'noteDirectory' &&
            entries.any(
              (file) =>
                  file.properties['saberPhase1'] == role && file.name != name,
            ))) {
      throw changedDriveItem;
    }
    final match = matches.singleOrNull;
    if (match != null &&
        (match.properties['saberPhase1'] != role || match.name != name)) {
      throw changedDriveItem;
    }
    if (saved == null && match == null && !create) throw changedDriveItem;
    final candidate =
        (saved?['file_id'] as String?) ?? match?.id ?? await api.reserveId();
    check();
    final id = index.reserveFolder(library, parent, name, role, candidate);
    if (match != null && match.id != id) throw changedDriveItem;
    var file = await api.metadata(id);
    if (file == null &&
        create &&
        match == null &&
        index.folder(library, parent, name)?['confirmed'] == 0) {
      check();
      await api.createFolder(id, parent, name, role);
      file = await api.metadata(id);
    }
    if (file == null ||
        file.trashed ||
        file.name != name ||
        file.mimeType != driveFolderMime ||
        file.parents.length != 1 ||
        (parent != 'root' && file.parents.single != parent) ||
        (parent == 'root' && saved?['confirmed'] == 1 && match == null) ||
        file.properties['saberPhase1'] != role) {
      throw changedDriveItem;
    }
    check();
    index.confirmFolder(library, id);
    return id;
  }
}

String driveRole(NoteOutput output) =>
    output == .source ? 'noteSource' : 'notePdf';

String driveMime(NoteOutput output) =>
    output == .source ? 'application/octet-stream' : 'application/pdf';

Map<String, String> noteProperties({
  required DriveSpace space,
  required SyncKey key,
  required int version,
  required String operation,
  required String group,
  required String sha256,
}) => {
  'saberSpace': space.key,
  'saberPhase1': driveRole(key.output),
  'saberOperation': operation,
  'saberNote': key.noteId,
  'saberVersion': '$version',
  'saberGroup': group,
  'saberSha256': sha256,
};

/// The local, verified receipt also records location. Only the small app
/// properties above travel on Drive. No local paths or account identifiers.
Map<String, dynamic> driveReceipt(DriveFile file, String path) => {
  'id': file.id,
  'version': file.version,
  'revision': file.revision,
  'parent': file.parents.single,
  'name': file.name,
  'path': path,
  'sha256': file.properties['saberSha256'],
  'size': file.size,
  'md5': file.md5Checksum ?? '',
  'group': file.properties['saberGroup'],
  'operation': file.properties['saberOperation'],
  'noteVersion': int.parse(file.properties['saberVersion']!),
};

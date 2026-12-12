import 'package:saber/data/drive/drive_api.dart';
import 'package:saber/data/drive/drive_tree.dart';
import 'package:saber/data/note_storage/note_metadata_index.dart';

/// Reconstructs an index from app-owned Drive metadata without downloading
/// or allocating placeholder files for any note. A scan never POSTs.
class DriveCatalog {
  const new({required this.tree});
  final DriveTree tree;

  static final _uuid = RegExp(
    r'^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
  );
  static final _digest = RegExp(r'^[0-9a-f]{64}$');
  static final _md5 = RegExp(r'^[0-9a-f]{32}$');

  static void validate(DriveFile file, DriveSpace space, NoteOutput output) {
    final tags = file.properties;
    final version = int.tryParse(tags['saberVersion'] ?? '');
    if (file.trashed ||
        file.mimeType != driveMime(output) ||
        file.parents.length != 1 ||
        tags['saberSpace'] != space.key ||
        tags['saberPhase1'] != driveRole(output) ||
        !_uuid.hasMatch(tags['saberNote'] ?? '') ||
        !_uuid.hasMatch(tags['saberOperation'] ?? '') ||
        !_digest.hasMatch(tags['saberGroup'] ?? '') ||
        !_digest.hasMatch(tags['saberSha256'] ?? '') ||
        version == null ||
        version < 1 ||
        version >= 0x7fffffffffffffff ||
        (file.size ?? 0) <= 0 ||
        file.version.isEmpty ||
        (file.sha256Checksum != null &&
            file.sha256Checksum != tags['saberSha256']) ||
        (file.sha256Checksum == null &&
            !_md5.hasMatch(file.md5Checksum ?? ''))) {
      throw changedDriveItem;
    }
  }

  Future<int> refresh() async {
    final roots = await tree.roots(create: false, allowMissingPdf: true);
    final sources = await _walk(roots.source, NoteOutput.source);
    final pdfs = roots.pdf.isEmpty
        ? <String, Map<String, dynamic>>{}
        : await _walk(roots.pdf, NoteOutput.pdf);
    final items = <CatalogItem>[];
    for (final entry in sources.entries) {
      final source = entry.value;
      final pdf = pdfs[entry.key];
      if (pdf != null &&
          source['noteVersion'] == pdf['noteVersion'] &&
          source['group'] != pdf['group'])
        throw changedDriveItem;
      items.add((
        id: entry.key,
        path: source['path'] as String,
        source: source,
        pdf: pdf,
      ));
    }
    tree.check();
    tree.index.reconcileCatalog(
      tree.library,
      items,
      DateTime.now().millisecondsSinceEpoch,
    );
    return items.length;
  }

  Future<Map<String, Map<String, dynamic>>> _walk(
    String root,
    NoteOutput output,
  ) async {
    final result = <String, Map<String, dynamic>>{};
    final visited = <String>{};
    final paths = <String>{};
    final pending = [(root, '')];
    final suffix = output == .source ? '.sba' : '.pdf';
    while (pending.isNotEmpty) {
      tree.check();
      final (parent, path) = pending.removeLast();
      if (!visited.add(parent) || visited.length > 10000)
        throw changedDriveItem;
      for (final file in await tree.api.listEntries(parent)) {
        final role = file.properties['saberPhase1'];
        if (role != 'noteDirectory' && role != driveRole(output)) continue;
        if (file.trashed || file.parents.singleOrNull != parent)
          throw changedDriveItem;
        if (role == 'noteDirectory') {
          NotePath.checkName(file.name);
          final child = '$path/${file.name}';
          NotePath.parts(child);
          if (file.mimeType != driveFolderMime ||
              !paths.add('dir:${child.toLowerCase()}')) {
            throw changedDriveItem;
          }
          final id = tree.index.reserveFolder(
            tree.library,
            parent,
            file.name,
            role!,
            file.id,
          );
          if (id != file.id) throw changedDriveItem;
          tree.index.confirmFolder(tree.library, id);
          pending.add((file.id, child));
          continue;
        }
        validate(file, tree.space, output);
        if (!file.name.endsWith(suffix)) throw changedDriveItem;
        final stem = file.name.substring(0, file.name.length - suffix.length);
        NotePath.checkName(stem);
        final notePath = '$path/$stem';
        NotePath.parts(notePath);
        final id = file.properties['saberNote']!;
        if (result.containsKey(id) || !paths.add(notePath.toLowerCase()))
          throw changedDriveItem;
        result[id] = driveReceipt(file, notePath);
      }
    }
    return result;
  }
}

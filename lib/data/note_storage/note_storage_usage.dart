import 'dart:io';
import 'dart:isolate';

import 'package:path/path.dart' as p;
import 'package:saber/data/note_storage/note_file_group_store.dart';

/// Logical file lengths, counted once per directory entry in this library.
/// This is a read-only estimate. It neither opens notes nor assesses whether
/// their contents could be removed. Links are excluded, even on desktop.
class NoteStorageUsage {
  var notes = 0, body = 0, attachments = 0, previews = 0;
  var blobs = 0, metadata = 0, working = 0, other = 0, skipped = 0;

  int get total =>
      body + attachments + previews + blobs + metadata + working + other;

  static Future<NoteStorageUsage> measure(Directory root) {
    final path = root.absolute.path;
    return Isolate.run(() => _scan(path));
  }

  static NoteStorageUsage _scan(String root) {
    final usage = NoteStorageUsage();
    final type = FileSystemEntity.typeSync(root, followLinks: false);
    if (type == FileSystemEntityType.notFound) return usage;
    if (type != FileSystemEntityType.directory) {
      throw const FileSystemException('Unavailable library directory');
    }
    final pending = [Directory(root)];
    final pattern = RegExp(r'\.sbn2?(?:\.(p|[0-9]+))?$', caseSensitive: false);
    while (pending.isNotEmpty) {
      final directory = pending.removeLast();
      try {
        if (FileSystemEntity.isLinkSync(directory.path)) {
          usage.skipped++;
          continue;
        }
        for (final entity in directory.listSync(followLinks: false)) {
          if (entity is Directory) {
            pending.add(entity);
          } else if (entity is File &&
              !FileSystemEntity.isLinkSync(entity.path)) {
            final stat = entity.statSync();
            if (stat.type != FileSystemEntityType.file) {
              usage.skipped++;
              continue;
            }
            final size = stat.size;
            final parts = p.split(p.relative(entity.path, from: root));
            if (parts.first == NoteFileGroupStore.storageName) {
              switch (parts.elementAtOrNull(1)) {
                case 'blobs':
                  usage.blobs += size;
                case 'staging' ||
                    'deliveries' ||
                    'downloads' ||
                    'source-packages':
                  usage.working += size;
                default:
                  usage.metadata += size;
              }
              continue;
            }
            final match = pattern.firstMatch(parts.last);
            if (match == null) {
              usage.other += size;
            } else if (match[1] == null) {
              usage.notes++;
              usage.body += size;
            } else if (match[1]!.toLowerCase() == 'p') {
              usage.previews += size;
            } else {
              usage.attachments += size;
            }
          } else {
            usage.skipped++;
          }
        }
      } on FileSystemException {
        usage.skipped++;
      }
    }
    return usage;
  }
}

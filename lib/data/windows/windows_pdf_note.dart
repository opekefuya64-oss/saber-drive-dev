import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/components/canvas/image/editor_image.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/editor/page.dart';
import 'package:saber/data/editor/windows_close_guard.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_source_limits.dart';

/// A local PDF remains read-only until the reader explicitly requests a
/// separate notebook. Each page then refers to the same immutable attachment.
Future<NoteSnapshot> createWindowsPdfNote({
  required File input,
  required FileStat opened,
  required int pageNumber,
  required int pageCount,
  required NoteFileGroupStore store,
  required String path,
  required void Function() check,
  required Future<void> Function(NoteSnapshot) installed,
}) => WindowsCloseGuard.instance.protect(() async {
  void checkSource() {
    check();
    final now = input.statSync();
    if (now.type != FileSystemEntityType.file ||
        now.size != opened.size ||
        now.modified != opened.modified ||
        now.changed != opened.changed) {
      throw const PdfInputChanged();
    }
  }

  checkSource();
  if (pageNumber < 1 ||
      pageNumber > pageCount ||
      pageCount > 10000 ||
      opened.size <= 0 ||
      opened.size >= maxSourceBytes ||
      p.extension(input.path).toLowerCase() != '.pdf') {
    throw const FormatException('Unsupported handout');
  }
  final snapshot = await store.createFromAttachment(
    source: input,
    path: path,
    beforeCommit: checkSource,
    buildBody: (file) async {
      checkSource();
      final info = EditorCoreInfo.forHandout(path);
      final cache = info.assetCache.pdfDocumentCache;
      try {
        // Measure every page from the captured bytes. Progressive viewer
        // placeholders can temporarily have the dimensions of the first page.
        final document = await cache.load(file.path);
        if (document.pages.length != pageCount) throw const PdfInputChanged();
        for (final (i, page) in document.pages.indexed) {
          final size = EditorPage.normalizePageSize(page.width, page.height);
          if (!page.isLoaded ||
              page.width <= 0 ||
              page.height <= 0 ||
              !page.width.isFinite ||
              !page.height.isFinite ||
              size.longestSide > 100000) {
            throw const FormatException('Invalid PDF page geometry');
          }
          info.pages.add(
            EditorPage(
              size: size,
              backgroundImage: PdfEditorImage(
                id: info.nextImageId++,
                assetCache: info.assetCache,
                pdfBytes: null,
                pdfFile: file,
                pdfPage: i,
                pageIndex: i,
                pageSize: size,
                naturalSize: page.size,
                onMoveImage: null,
                onDeleteImage: null,
                onMiscChange: null,
                newImage: false,
              ),
            ),
          );
          if ((i + 1) % 32 == 0) await Future<void>.delayed(Duration.zero);
        }
        final (body, assets) = info.saveToBinary(
          currentPageIndex: pageNumber - 1,
        );
        if (assets.length != 1 ||
            assets.source(0).file?.path != file.path ||
            body.length > maxSourceBodyBytes ||
            body.length + opened.size + 512 > maxSourceBytes) {
          throw const FormatException('Unsupported PDF note');
        }
        return body;
      } finally {
        info.dispose();
        await cache.released;
      }
    },
  );
  await store.verifyInstalled(snapshot);
  check();
  await installed(snapshot);
  return snapshot;
});

class PdfInputChanged implements Exception {
  const new();
}

import 'dart:async';
import 'dart:typed_data';

import 'package:pdfrx/pdfrx.dart';

class PdfDocumentCache {
  final _cache = <String, Future<PdfDocument>>{};
  final _measuring = <(String, int?), Future<void>>{};
  var _requests = 0;
  var _closing = false;
  bool get isDisposed => _closing;
  // Allocate only on disposal or an explicit wait. A fresh EditorCoreInfo
  // must remain sendable to the preview/export isolate.
  late final _released = Completer<void>();

  /// Windows retains native file locks until PDFium finishes closing.
  /// Callers that will move or delete an import can wait for that boundary.
  Future<void> get released => _released.future;

  /// An import needs the size of every page before constructing the notebook.
  /// A restored canvas only needs the visible page, indexed from zero.
  Future<PdfDocument> load(
    String filePath, {
    Uint8List? pdfBytes,
    int? pageIndex,
  }) async {
    if (_closing) throw StateError('Closed PDF cache');
    _requests++;
    try {
      final opening = _cache.putIfAbsent(
        filePath,
        () => pdfBytes == null
            ? PdfDocument.openFile(
                filePath,
                useProgressiveLoading: pageIndex != null,
              )
            : PdfDocument.openData(
                pdfBytes,
                useProgressiveLoading: pageIndex != null,
                sourceName: filePath,
              ),
      );
      final PdfDocument doc;
      try {
        doc = await opening;
      } catch (_) {
        if (identical(_cache[filePath], opening)) _cache.remove(filePath);
        rethrow;
      }
      if (_closing) return doc;

      // pdfrx initially copies page one's geometry into all placeholders.
      // ensureLoaded() only waits for a measurement. It does not start it.
      final ready = pageIndex == null
          ? doc.pages.every((p) => p.isLoaded)
          : doc.pages[pageIndex].isLoaded;
      if (!ready) {
        final key = (filePath, pageIndex);
        final task = _measuring.putIfAbsent(
          key,
          () => pageIndex == null
              ? doc.loadPagesProgressively<void>()
              : doc.reloadPages(pageNumbersToReload: [pageIndex + 1]),
        );
        try {
          await task;
        } finally {
          if (identical(_measuring[key], task)) _measuring.remove(key);
        }
      }
      return doc;
    } finally {
      _requests--;
      if (_closing && _requests == 0) _releaseDocuments();
    }
  }

  void dispose() {
    if (_closing) return;
    _closing = true;
    if (_requests == 0) _releaseDocuments();
  }

  void _releaseDocuments() {
    // Only successfully opened documents remain. Do not close native handles
    // while an import or an individual page measurement is still in flight.
    final documents = _cache.values.toList();
    _cache.clear();
    _released.complete(_closeAll(documents));
  }

  Future<void> _closeAll(List<Future<PdfDocument>> documents) async {
    await Future.wait([
      for (final document in documents) document.then((d) => d.dispose()),
    ]);
  }
}

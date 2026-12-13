import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:bson/bson.dart';
import 'package:flutter_svg/flutter_svg.dart' show vg, SvgFileLoader;
import 'package:pdfium_dart/pdfium_dart.dart' show FPDF_ERR_FORMAT;
import 'package:pdfrx/pdfrx.dart';
import 'package:saber/data/editor/editor_core_info.dart';
import 'package:saber/data/note_storage/note_file_group_store.dart';
import 'package:saber/data/note_storage/note_source_limits.dart';

/// Reader shared by silent export and restore. Only externally stored v19
/// assets are accepted. A bad reference must never fall back to an unrelated
/// live file with the same path, or silently turn into a blank editor page.
class SnapshotDocument {
  const new _(this._data, this.assets);

  final Map<String, dynamic> _data;
  final List<String> assets;
  List<dynamic> get pages => _data['z'] as List;

  static Future<SnapshotDocument> open(
    NoteFileGroupStore store,
    NoteSnapshot snapshot,
  ) async {
    await store.verify(snapshot);
    return read([
      for (int i = 0; i < snapshot.members.length; i++)
        store.member(snapshot, i),
    ]);
  }

  static Future<SnapshotDocument> read(List<File> members) async {
    if (members.isEmpty) throw const FormatException('Missing body');
    final paths = [for (final member in members) member.path];
    return Isolate.run(() => SnapshotDocument._decode(paths));
  }

  factory _decode(List<String> paths) {
    final body = File(paths.first);
    final size = body.lengthSync();
    if (size < 5 || size > maxSourceBodyBytes) {
      throw const FormatException('Invalid note length');
    }
    final bytes = body.readAsBytesSync();
    if (bytes.last != 0 ||
        ByteData.sublistView(bytes).getUint32(0, Endian.little) != size) {
      throw const FormatException('Invalid BSON length');
    }
    final json = BsonCodec.deserialize(BsonBinary.from(bytes));
    if (json['v'] != EditorCoreInfo.sbnVersion ||
        json['a'] != null ||
        json['s'] != null ||
        json['i'] != null ||
        json['z'] is! List ||
        (json['z'] as List).isEmpty ||
        (json['z'] as List).length > 10000 ||
        json['l'] is! int ||
        (json['l'] as int) <= 0 ||
        json['lt'] is! int ||
        (json['lt'] as int) <= 0) {
      throw const FormatException('Unsupported note layout');
    }
    final assets = paths.skip(1).toList(growable: false);
    final referenced = <int>{};
    for (final page in json['z'] as List) {
      if (page is! Map<String, dynamic>)
        throw const FormatException('Invalid page');
      for (final key in ['w', 'h']) {
        final v = page[key];
        if (v is! num || !v.isFinite || v <= 0 || v > 100000) {
          throw const FormatException('Invalid page size');
        }
      }
      for (final image in [
        if (page['b'] != null) page['b'],
        ...?page['i'] as List?,
      ]) {
        final n = image['a'];
        if (n is! int ||
            n < 0 ||
            n >= assets.length ||
            (image['e'] == '.pdf' &&
                (image['pdfi'] is! int || (image['pdfi'] as int) < 0))) {
          throw const FormatException('Missing attachment');
        }
        referenced.add(n);
      }
    }
    if (referenced.length != assets.length ||
        assets.any((asset) => File(asset).lengthSync() == 0)) {
      throw const FormatException('Inconsistent asset set');
    }
    return SnapshotDocument._(json, assets);
  }

  /// Limit Quill controllers and decoded assets to one page at a time.
  EditorCoreInfo page(int index) => EditorCoreInfo.fromJson(
    {
      ..._data,
      'z': [pages[index]],
      'c': 0,
    },
    filePath: '/immutable-snapshot',
    onlyFirstPage: true,
    immutableAssets: assets,
  );

  Future<void> validateEditorPages() async {
    for (int i = 0; i < pages.length; i++) {
      final editor = page(i);
      try {
        if (editor.readOnly || editor.pages.length != 1) {
          throw const FormatException('Unreadable note');
        }
      } finally {
        editor.dispose();
      }
      if (i % 8 == 0) await Future<void>.delayed(Duration.zero);
    }
  }

  /// Apply the same semantic checks before replacing a cloud source and
  /// before installing it on a new device. File hashes alone are insufficient.
  Future<void> validateForRestore() async {
    await validateEditorPages();
    await validateAssets();
  }

  /// Open each distinct backing asset once and validate every reference.
  Future<void> validateAssets() async {
    final checked = <int, String>{};
    final pageCounts = <int, int>{};
    for (final raw in pages) {
      final page = raw as Map;
      for (final image in [
        if (page['b'] != null) page['b'],
        ...?page['i'] as List?,
      ]) {
        final n = image['a'] as int;
        final ext = image['e'] as String? ?? '.jpg';
        if (checked[n] != null && checked[n] != ext) {
          throw const FormatException('Conflicting asset formats');
        }
        if (checked[n] == null) {
          final path = assets[n];
          switch (ext) {
            case '.pdf':
              await pdfrxFlutterInitialize(
                processWidePdfiumGate: Platform.isAndroid,
              );
              // PDFium can report page count without eagerly measuring every
              // page of a 300-page scanned handout during recovery.
              final PdfDocument doc;
              try {
                doc = await PdfDocument.openFile(
                  path,
                  useProgressiveLoading: true,
                );
              } on PdfPasswordException {
                throw const FormatException('Locked PDF attachment');
              } on PdfException catch (e) {
                // Keep I/O and runtime failures retryable.
                if (e.errorCode != FPDF_ERR_FORMAT) rethrow;
                throw const FormatException('Invalid PDF attachment');
              }
              try {
                pageCounts[n] = doc.pages.length;
              } finally {
                await doc.dispose();
              }
            case '.svg':
              final picture = await vg.loadPicture(
                SvgFileLoader(File(path)),
                null,
              );
              picture.picture.dispose();
              if (picture.size.isEmpty)
                throw const FormatException('Empty SVG');
            default:
              final buffer = await ui.ImmutableBuffer.fromFilePath(path);
              try {
                final descriptor = await ui.ImageDescriptor.encoded(buffer);
                descriptor.dispose();
              } finally {
                buffer.dispose();
              }
          }
          checked[n] = ext;
        }
        if (ext == '.pdf' && (image['pdfi'] as int) >= pageCounts[n]!) {
          throw const FormatException('Missing PDF page');
        }
      }
    }
  }
}

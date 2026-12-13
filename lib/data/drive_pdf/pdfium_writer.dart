import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

import 'package:ffi/ffi.dart';
import 'package:pdfium_dart/pdfium_dart.dart';
import 'package:pdfrx/pdfrx.dart' show PdfrxEntryFunctions;

// Value types only. Never send a live editor, ui.Image or FFI allocation to
// the render worker. One export owns its document until close().
typedef PdfSheet = ({
  double width,
  double height,
  bool matchPaper,
  String? source,
  int sourcePage,
});

typedef PdfLayer = ({int width, int height, TransferableTypedData rgba});

/// Each contour starts with x,y. Following segments have either 2 coordinates
/// (line) or 6 (cubic). Width zero denotes a filled path.
class InkPath {
  const new(
    this.argb,
    this.contours, {
    this.width = 0,
    this.closed = true,
    this.darken = false,
  });

  final int argb;
  final List<List<List<double>>> contours;
  final double width;
  final bool closed;
  final bool darken;
}

typedef _Decoration = ({
  int document,
  int index,
  PdfSheet sheet,
  List<InkPath> paper,
  PdfLayer? image,
  List<InkPath> ink,
});

/// pdfrx serializes calls to the shared PDFium library and allows interactive
/// renders between overlays. Never initialize a second copy of the library.
final class PdfiumWriter {
  new _(this._address);
  final int _address;
  var _closed = false;

  static Future<PdfiumWriter> create(List<PdfSheet> sheets) async {
    if (sheets.isEmpty) throw const FormatException('Empty document');
    final worker = PdfrxEntryFunctions.instance;
    await worker.init();
    try {
      return PdfiumWriter._(await worker.compute(_importPages, sheets));
    } on Exception {
      // The worker wraps callback exceptions. Keep paths and private data
      // out of both the retry database and status messages.
      throw const FormatException('Unreadable, signed or protected PDF');
    }
  }

  Future<void> overlay(
    int index,
    PdfSheet sheet, {
    required List<InkPath> paper,
    required PdfLayer? image,
    required List<InkPath> ink,
  }) {
    _checkOpen();
    return PdfrxEntryFunctions.instance.compute(_paintPage, (
      document: _address,
      index: index,
      sheet: sheet,
      paper: paper,
      image: image,
      ink: ink,
    ));
  }

  Future<void> write(File file, int count) {
    _checkOpen();
    return PdfrxEntryFunctions.instance.compute(_save, (
      _address,
      file.path,
      count,
    ));
  }

  void _checkOpen() {
    if (_closed) throw StateError('Closed PDF');
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    await PdfrxEntryFunctions.instance.compute(_close, _address);
  }
}

final _pdf = getPdfium();

void _require(bool success, String operation) {
  if (!success) throw FormatException('PDFium: $operation failed');
}

FPDF_DOCUMENT _open(String path) => using((arena) {
  final doc = _pdf.FPDF_LoadDocument(
    path.toNativeUtf8(allocator: arena).cast(),
    nullptr,
  );
  _require(doc != nullptr, 'open');
  return doc;
});

void _checkPermission(FPDF_DOCUMENT source) {
  if (_pdf.FPDF_GetSecurityHandlerRevision(source) != -1 ||
      _pdf.FPDF_GetSignatureCount(source) != 0) {
    throw const FormatException('Protected or signed PDF');
  }
}

int _importPages(List<PdfSheet> sheets) {
  // Common case: all original pages in order. Work on a separate read-only
  // PDFium handle and SaveAsCopy to a NEW file. This preserves the outline
  // and avoids importing all the embedded streams into a second document.
  final original = sheets.first.source;
  if (original != null &&
      sheets.indexed.every(
        (entry) =>
            entry.$2.source == original && entry.$2.sourcePage == entry.$1,
      )) {
    final source = _open(original);
    var retained = false;
    try {
      _checkPermission(source);
      if (_pdf.FPDF_GetPageCount(source) == sheets.length) {
        retained = true;
        return source.address;
      }
    } finally {
      if (!retained) _pdf.FPDF_CloseDocument(source);
    }
  }
  final doc = _pdf.FPDF_CreateNewDocument();
  _require(doc != nullptr, 'create');
  try {
    // Defer leading paper until the first physical crop is available.
    // No second open of a large source is needed to obtain its dimensions.
    final firstPdf = sheets.indexWhere((p) => p.source != null);
    final leading = firstPdf < 0 ? 0 : firstPdf;
    int start = leading;
    while (start < sheets.length) {
      final first = sheets[start];
      final path = first.source;
      if (path == null) {
        final index = start - leading;
        var end = start + 1;
        while (end < sheets.length && sheets[end].source == null) {
          end++;
        }
        _insertPaper(doc, sheets.getRange(start, end), index, index - 1);
        start = end;
        continue;
      }
      // Bulk import keeps references to shared fonts and page resources.
      var end = start + 1;
      while (end < sheets.length && sheets[end].source == path) {
        end++;
      }
      final source = _open(path);
      try {
        _checkPermission(source);
        final count = _pdf.FPDF_GetPageCount(source);
        using((arena) {
          final indices = arena<Int>(end - start);
          for (int i = start; i < end; i++) {
            final n = sheets[i].sourcePage;
            _require(n >= 0 && n < count, 'invalid source page');
            indices[i - start] = n;
          }
          _require(
            _pdf.FPDF_ImportPagesByIndex(
                  doc,
                  source,
                  indices,
                  end - start,
                  start - leading,
                ) !=
                0,
            'import',
          );
        });
      } finally {
        _pdf.FPDF_CloseDocument(source);
      }
      start = end;
    }
    if (leading > 0) _insertPaper(doc, sheets.take(leading), 0, 0);
    _require(_pdf.FPDF_GetPageCount(doc) == sheets.length, 'page count');
    return doc.address;
  } catch (_) {
    _pdf.FPDF_CloseDocument(doc);
    rethrow;
  }
}

// A run of inserted pages follows the previous PDF, or the first PDF when
// inserted at the front. Inspect the actual crop through PDFium, not the
// asset cache. Keep the editor aspect ratio, orientation and ink coordinates.
void _insertPaper(
  FPDF_DOCUMENT doc,
  Iterable<PdfSheet> sheets,
  int index,
  int reference,
) {
  double? area;
  if (reference >= 0 && sheets.any((p) => p.matchPaper)) {
    final anchor = _pdf.FPDF_LoadPage(doc, reference);
    _require(anchor != nullptr, 'paper reference');
    try {
      area = _pdf.FPDF_GetPageWidthF(anchor) * _pdf.FPDF_GetPageHeightF(anchor);
      _require(area.isFinite && area > 0, 'paper dimensions');
    } finally {
      _pdf.FPDF_ClosePage(anchor);
    }
  }
  for (final sheet in sheets) {
    final scale = area != null && sheet.matchPaper
        ? math.sqrt(area / (sheet.width * sheet.height))
        : 1.0;
    final page = _pdf.FPDFPage_New(
      doc,
      index++,
      sheet.width * scale,
      sheet.height * scale,
    );
    _require(page != nullptr, 'blank page');
    _pdf.FPDF_ClosePage(page);
  }
}

void _close(int address) =>
    _pdf.FPDF_CloseDocument(FPDF_DOCUMENT.fromAddress(address));

/// The editor uses top-left coordinates in normalized page units. Derive
/// the full affine transform from PDFium's rotated, cropped device viewport.
class _Transform {
  const new(this.a, this.b, this.c, this.d, this.e, this.f);
  final double a, b, c, d, e, f;

  factory of(FPDF_PAGE page, PdfSheet sheet) => using((arena) {
    const resolution = 16384;
    final x = arena<Double>();
    final y = arena<Double>();
    (double, double) at(int u, int v) {
      _require(
        _pdf.FPDF_DeviceToPage(
              page,
              0,
              0,
              resolution,
              resolution,
              0,
              u,
              v,
              x,
              y,
            ) !=
            0,
        'viewport',
      );
      return (x.value, y.value);
    }

    final (ox, oy) = at(0, 0);
    final (rx, ry) = at(resolution, 0);
    final (bx, by) = at(0, resolution);
    final w = sheet.width, h = sheet.height;
    final ratio =
        _pdf.FPDF_GetPageWidthF(page) / _pdf.FPDF_GetPageHeightF(page);
    _require((ratio * h / w - 1).abs() < 0.002, 'page aspect ratio');
    return _Transform(
      (rx - ox) / w,
      (ry - oy) / w,
      (bx - ox) / h,
      (by - oy) / h,
      ox,
      oy,
    );
  });
}

void _paintPage(_Decoration data) {
  final doc = FPDF_DOCUMENT.fromAddress(data.document);
  final page = _pdf.FPDF_LoadPage(doc, data.index);
  _require(page != nullptr, 'open page');
  try {
    final matrix = _Transform.of(page, data.sheet);
    if (data.paper.isEmpty && data.image == null && data.ink.isEmpty) return;
    for (final path in data.paper) {
      _path(page, path, matrix);
    }
    if (data.image case final layer?) {
      _image(doc, page, data.sheet, layer, matrix);
    }
    for (final path in data.ink) {
      _path(page, path, matrix);
    }
    _require(_pdf.FPDFPage_GenerateContent(page) != 0, 'page content');
  } finally {
    _pdf.FPDF_ClosePage(page);
  }
}

void _path(FPDF_PAGE page, InkPath path, _Transform m) {
  final first = path.contours.first.first;
  final obj = _pdf.FPDFPageObj_CreateNewPath(first[0], first[1]);
  _require(obj != nullptr, 'path');
  try {
    for (final (index, contour) in path.contours.indexed) {
      if (index > 0) {
        _require(
          _pdf.FPDFPath_MoveTo(obj, contour.first[0], contour.first[1]) != 0,
          'move',
        );
      }
      for (final v in contour.skip(1)) {
        _require(v.every((x) => x.isFinite), 'coordinates');
        final success = v.length == 2
            ? _pdf.FPDFPath_LineTo(obj, v[0], v[1])
            : _pdf.FPDFPath_BezierTo(obj, v[0], v[1], v[2], v[3], v[4], v[5]);
        _require(success != 0, 'segment');
      }
      if (path.closed) _require(_pdf.FPDFPath_Close(obj) != 0, 'close path');
    }
    final color = path.argb;
    final r = (color >> 16) & 255, g = (color >> 8) & 255, b = color & 255;
    final alpha = (color >> 24) & 255;
    if (path.width == 0) {
      _require(_pdf.FPDFPageObj_SetFillColor(obj, r, g, b, alpha) != 0, 'fill');
      _require(
        _pdf.FPDFPath_SetDrawMode(obj, FPDF_FILLMODE_WINDING, 0) != 0,
        'winding',
      );
    } else {
      _require(
        _pdf.FPDFPageObj_SetStrokeColor(obj, r, g, b, alpha) != 0,
        'stroke',
      );
      _require(_pdf.FPDFPageObj_SetStrokeWidth(obj, path.width) != 0, 'width');
      _require(
        _pdf.FPDFPath_SetDrawMode(obj, FPDF_FILLMODE_NONE, 1) != 0,
        'line',
      );
    }
    if (path.darken) {
      using(
        (arena) => _pdf.FPDFPageObj_SetBlendMode(
          obj,
          'Darken'.toNativeUtf8(allocator: arena).cast(),
        ),
      );
    }
    _pdf.FPDFPageObj_Transform(obj, m.a, m.b, m.c, m.d, m.e, m.f);
  } catch (_) {
    _pdf.FPDFPageObj_Destroy(obj);
    rethrow;
  }
  // PDFium owns (or frees) the object from this point on.
  _require(_pdf.FPDFPage_InsertObject(page, obj) != 0, 'insert path');
}

void _image(
  FPDF_DOCUMENT doc,
  FPDF_PAGE page,
  PdfSheet sheet,
  PdfLayer layer,
  _Transform m,
) {
  final rgba = layer.rgba.materialize().asUint8List();
  _require(rgba.length == layer.width * layer.height * 4, 'layer length');
  final bitmap = _pdf.FPDFBitmap_Create(layer.width, layer.height, 1);
  _require(bitmap != nullptr, 'bitmap');
  try {
    final stride = _pdf.FPDFBitmap_GetStride(bitmap);
    final pixels = _pdf.FPDFBitmap_GetBuffer(bitmap)
        .cast<Uint8>()
        .asTypedList(stride * layer.height);
    for (int y = 0, i = 0; y < layer.height; y++) {
      for (int x = 0, j = stride * y; x < layer.width; x++, i += 4, j += 4) {
        pixels[j] = rgba[i + 2];
        pixels[j + 1] = rgba[i + 1];
        pixels[j + 2] = rgba[i];
        pixels[j + 3] = rgba[i + 3];
      }
    }
    final obj = _pdf.FPDFPageObj_NewImageObj(doc);
    _require(obj != nullptr, 'image');
    final w = sheet.width, h = sheet.height;
    try {
      _require(
        _pdf.FPDFImageObj_SetBitmap(nullptr, 0, obj, bitmap) != 0,
        'alpha image',
      );
      _require(
        _pdf.FPDFImageObj_SetMatrix(
              obj,
              m.a * w,
              m.b * w,
              -m.c * h,
              -m.d * h,
              m.e + m.c * h,
              m.f + m.d * h,
            ) !=
            0,
        'image position',
      );
    } catch (_) {
      _pdf.FPDFPageObj_Destroy(obj);
      rethrow;
    }
    _require(_pdf.FPDFPage_InsertObject(page, obj) != 0, 'insert image');
  } finally {
    _pdf.FPDFBitmap_Destroy(bitmap);
  }
}

typedef _Writer =
    NativeCallable<
      Int Function(Pointer<FPDF_FILEWRITE>, Pointer<Void>, UnsignedLong)
    >;

void _save((int, String, int) job) {
  final (address, path, count) = job;
  final stream = File(path).openSync(mode: FileMode.write);
  Object? ioFailure;
  int write(Pointer<FPDF_FILEWRITE> _, Pointer<Void> bytes, int size) {
    if (ioFailure != null) return 0;
    try {
      stream.writeFromSync(bytes.cast<Uint8>().asTypedList(size));
      return 1;
    } catch (error) {
      ioFailure = error;
      return 0;
    }
  }

  final callback = _Writer.isolateLocal(write, exceptionalReturn: 0);
  try {
    using((arena) {
      final writer = arena<FPDF_FILEWRITE>();
      writer.ref.version = 1;
      writer.ref.WriteBlock = callback.nativeFunction;
      final result = _pdf.FPDF_SaveAsCopy(
        FPDF_DOCUMENT.fromAddress(address),
        writer,
        FPDF_NO_INCREMENTAL,
      );
      if (ioFailure != null) throw ioFailure!;
      _require(result != 0, 'save');
    });
    stream.flushSync();
  } finally {
    callback.close();
    stream.closeSync();
  }
  final check = _open(path);
  try {
    _require(_pdf.FPDF_GetPageCount(check) == count, 'output page count');
  } finally {
    _pdf.FPDF_CloseDocument(check);
  }
}

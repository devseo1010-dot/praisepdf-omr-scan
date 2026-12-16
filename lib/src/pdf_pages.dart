/// PDF pages through pdfium, as the converter needs them: page sizes and RGB renders. pdfium is not
/// thread-safe, so one isolate (the converter's page isolate) makes every call.
library;

import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:pdfium_dart/pdfium_dart.dart';

PDFium? _lib;
PDFium get _pdfium => _lib ??= getPdfium()..FPDF_InitLibrary();

/// One page as RGB bytes, 3 per pixel, row by row.
class RgbPage {
  final Uint8List rgb;
  final int width, height;
  const RgbPage(this.rgb, this.width, this.height);
}

/// Where the converter's pages come from. Called in the page isolate only.
abstract class PageSource {
  int get pageCount;

  /// PDF points, width then height.
  (double, double) pageSize(int index);

  /// The page at 300 dpi without annotations, as raster.py reads the music.
  RgbPage render(int index);

  /// Fingerprint of the input, so a resumed conversion only reuses pages of the same input.
  String get identity;
}

/// A PDF file. The document opens on first use, in the isolate that uses it.
class PdfPages implements PageSource {
  final String path;

  /// When set, each 300 dpi render appends "page width height hash" here, to check that two devices
  /// rendered the same pixels.
  final String? hashLog;
  PdfPages(this.path, {this.hashLog});

  int _doc = 0; // FPDF_DOCUMENT address, opened lazily so the object can cross isolates first

  FPDF_DOCUMENT get _document {
    if (_doc == 0) {
      final p = path.toNativeUtf8();
      try {
        final d = _pdfium.FPDF_LoadDocument(p.cast(), nullptr);
        if (d == nullptr) throw StateError('cannot open $path (pdfium error ${_pdfium.FPDF_GetLastError()})');
        _doc = d.address;
      } finally {
        calloc.free(p);
      }
    }
    return FPDF_DOCUMENT.fromAddress(_doc);
  }

  @override
  int get pageCount => _pdfium.FPDF_GetPageCount(_document);

  @override
  (double, double) pageSize(int index) {
    final page = _pdfium.FPDF_LoadPage(_document, index);
    try {
      return _sizeOf(page);
    } finally {
      _pdfium.FPDF_ClosePage(page);
    }
  }

  /// The page's size as the converter takes it, in points. Some scanners store a scan's pixels as
  /// points: a 600 dpi A4 page becomes 4960 × 7015 pt, seven times A4, and at 300 dpi that is 600
  /// million pixels, more than a phone can hold. A page longer than [_tooLong] is taken at A4 size
  /// (842 pt on its long side), its shape kept. Real pages (A3 is 1191 pt) and the 175 dpi scans
  /// stored the same way (1448 × 2048 pt, which convert well as they are) stay as they are.
  static (double, double) _sizeOf(FPDF_PAGE page) {
    final w = _pdfium.FPDF_GetPageWidthF(page), h = _pdfium.FPDF_GetPageHeightF(page);
    final long = w > h ? w : h;
    if (long <= _tooLong) return (w, h);
    final f = 842 / long;
    return (w * f, h * f);
  }

  static const _tooLong = 2500.0;

  @override
  RgbPage render(int index) {
    final r = renderAt(index, 300 / 72);
    if (hashLog != null)
      File(hashLog!).writeAsStringSync('${index + 1} ${r.width} ${r.height} ${fnv64(r.rgb)}\n', mode: FileMode.append);
    return r;
  }

  /// The page at [scale] pixels per point, white behind it, as omr_core's renderPage draws it.
  /// [annotations]: draw the page's annotations too (raster.py's staff-label OCR reads those).
  RgbPage renderAt(int index, double scale, {bool annotations = false}) => _render(index, scale, null, annotations);

  /// Only [box] (page points: left, top, right, bottom) of the page at [scale], so a strip can be
  /// read sharp without rendering the whole page that large.
  RgbPage renderRegion(int index, double scale, (double, double, double, double) box, {bool annotations = false}) =>
      _render(index, scale, box, annotations);

  RgbPage _render(int index, double scale, (double, double, double, double)? box, bool annotations) {
    final p = _pdfium;
    final page = p.FPDF_LoadPage(_document, index);
    final (pageW, pageH) = _sizeOf(page);
    final pw = (pageW * scale).round(), ph = (pageH * scale).round();
    final x0 = box == null ? 0 : (box.$1 * scale).floor().clamp(0, pw),
        y0 = box == null ? 0 : (box.$2 * scale).floor().clamp(0, ph);
    final w = box == null ? pw : ((box.$3 * scale).ceil().clamp(0, pw) - x0),
        h = box == null ? ph : ((box.$4 * scale).ceil().clamp(0, ph) - y0);
    if (w <= 0 || h <= 0) {
      p.FPDF_ClosePage(page);
      return RgbPage(Uint8List(0), 0, 0);
    }
    final bmp = p.FPDFBitmap_Create(w, h, 1);
    try {
      p.FPDFBitmap_FillRect(bmp, 0, 0, w, h, 0xFFFFFFFF);
      p.FPDF_RenderPageBitmap(bmp, page, -x0, -y0, pw, ph, 0, annotations ? FPDF_ANNOT : 0);
      final stride = p.FPDFBitmap_GetStride(bmp);
      final src = p.FPDFBitmap_GetBuffer(bmp).cast<Uint8>().asTypedList(stride * h);
      final rgb = Uint8List(w * h * 3);
      for (var y = 0; y < h; y++) {
        var s = y * stride, d = y * w * 3;
        for (var x = 0; x < w; x++, s += 4, d += 3) {
          rgb[d] = src[s + 2];
          rgb[d + 1] = src[s + 1];
          rgb[d + 2] = src[s];
        }
      }
      return RgbPage(rgb, w, h);
    } finally {
      p.FPDFBitmap_Destroy(bmp);
      p.FPDF_ClosePage(page);
    }
  }

  /// The file's length and a hash of its first and last 64 KB.
  @override
  String get identity {
    final f = File(path).openSync();
    try {
      final n = f.lengthSync();
      var h = 0xcbf29ce484222325;
      for (final at in [0, n > 65536 ? n - 65536 : 0]) {
        f.setPositionSync(at);
        for (final b in f.readSync(65536)) {
          h = (h ^ b) * 0x100000001b3;
        }
      }
      return 'pdf:$n:${h.toUnsigned(64).toRadixString(16)}';
    } finally {
      f.closeSync();
    }
  }

  void close() {
    if (_doc != 0) _pdfium.FPDF_CloseDocument(FPDF_DOCUMENT.fromAddress(_doc));
    _doc = 0;
  }
}

/// FNV-1a over 8-byte words, as hex.
String fnv64(Uint8List bytes) {
  var h = 0xcbf29ce484222325;
  final words = bytes.length ~/ 8;
  final view = bytes.buffer.asUint64List(bytes.offsetInBytes, words);
  for (var i = 0; i < words; i++) {
    h = (h ^ view[i]) * 0x100000001b3;
  }
  for (var i = words * 8; i < bytes.length; i++) {
    h = (h ^ bytes[i]) * 0x100000001b3;
  }
  return h.toUnsigned(64).toRadixString(16);
}

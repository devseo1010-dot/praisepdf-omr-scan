/// Page observations saved before the model workers finish; replay needs no native OCR.
library;

import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:image/image.dart' as png_image;
import 'package:omr_native/omr_native.dart';
import 'package:omr_core/omr_core.dart';
import '../back/cv_lite.dart' show connectedComponents;
import '../back/labels.dart';
import '../back/lyrics.dart' show lyricUnits;
import '../back/page_layout.dart';
import '../pdf_pages.dart';
import '../types.dart';
import 'navigation_masks.dart';

/// Rectangles and returned OCR boxes use page points, with a top-left origin.
abstract class PageTextOcr {
  Future<List<LabelBox>> read(int page);
  Future<List<LabelBox>> band(int page, (double, double, double, double) box);
  Future<List<LabelBox>> context(int page, (double, double, double, double) box, {bool enlarged = false}) =>
      enlarged ? crop(page, box) : band(page, box);
  Future<List<LabelBox>> crop(int page, (double, double, double, double) box) async => const [];

  /// A lyric band piece, read at twice the band's resolution, with [margin] pixels of white around it and the
  /// music marks in [erase] painted white.
  Future<List<LabelBox>> lyricCrop(
    int page,
    (double, double, double, double) box, {
    int margin = 0,
    InkMask? erase,
  }) async => const [];

  /// A lyric band read at [lyricCrop]'s resolution for words in Latin letters.
  Future<List<LabelBox>> latinCrop(int page, (double, double, double, double) box, {InkMask? erase}) async => const [];

  /// The words of [row] read with their wide gaps closed (see [closeWordGaps]); nothing when it has none.
  Future<List<LabelBox>> lyricWords(int page, LyricRow row, {InkMask? erase}) async => const [];
}

/// [marks] (1 on a music mark, in [binary]'s pixels; none when null) with the accents (> and <) between each
/// staff and the next added. The page segmentation does not mark accents, and one over or under a syllable reads
/// as a letter (는 as 극).
GrayImage accentMarks(Binary binary, List<PageSystem> systems, Uint8List? marks) {
  final w = binary.w, out = marks == null ? Uint8List(binary.px.length) : Uint8List.fromList(marks);
  for (var k = 0; k < systems.length; k++) {
    final staves = systems[k].staves;
    for (var i = 0; i < staves.length; i++) {
      final st = staves[i], u = st.unit;
      // To the next staff: accents over its notes reach up into these words' band.
      final bottom = math.min(
        st.maxY + 10 * u,
        i + 1 < staves.length
            ? staves[i + 1].minY
            : (k + 1 < systems.length ? systems[k + 1].staves.first.minY : binary.h.toDouble()),
      );
      final y0 = st.maxY.ceil() + 1, x0 = st.minX.floor().clamp(0, w).toInt();
      final band = binary.crop(y0, bottom.floor(), x0, st.maxX.ceil());
      if (band.w == 0 || band.h == 0) continue;
      final (:labels, :components) = connectedComponents(band.px, band.w, band.h);
      for (final c in components) {
        if (c.w < 0.8 * u || c.w > 2.4 * u || c.h < 0.5 * u || c.h > 1.8 * u || c.w < 0.9 * c.h) continue;
        // Per row, the leftmost and rightmost ink, from the component's left edge.
        final ls = <int>[], rs = <int>[];
        for (var y = c.y; y <= c.bottom; y++) {
          var l = c.w, r = -1;
          for (var x = c.x; x <= c.right; x++) {
            if (labels[y * band.w + x] == c.label) {
              if (x - c.x < l) l = x - c.x;
              r = x - c.x;
            }
          }
          ls.add(l);
          rs.add(r);
        }
        final greater = _chevron(ls, rs, c.w);
        final less = _chevron([for (final r in rs) c.w - 1 - r], [for (final l in ls) c.w - 1 - l], c.w);
        if (!greater && !less) continue;
        for (var y = c.y; y <= c.bottom; y++) {
          for (var x = c.x; x <= c.right; x++) {
            if (labels[y * band.w + x] == c.label) out[(y0 + y) * w + x0 + x] = 1;
          }
        }
      }
    }
  }
  return GrayImage(w, binary.h, out);
}

/// Whether rows with ink from [ls] to [rs] (from the left edge of a [w] wide shape) draw a >: a run of narrow rows,
/// most of the shape, that starts and ends at the left and reaches the right in its middle. A bar on one side (an
/// accent touching a tenuto or a beam) may take the other rows. ㄴ, ㄷ, ㄱ, ㅅ and ㅋ keep ink at one side or start
/// in the middle.
bool _chevron(List<int> ls, List<int> rs, int w) {
  final h = ls.length;
  var a = 0, b = -1;
  for (var y = 0; y < h;) {
    if (rs[y] < 0 || rs[y] - ls[y] >= 0.75 * w) {
      y++;
      continue;
    }
    var e = y;
    while (e + 1 < h && rs[e + 1] >= 0 && rs[e + 1] - ls[e + 1] < 0.75 * w) {
      e++;
    }
    if (e - y > b - a) (a, b) = (y, e);
    y = e + 1;
  }
  // A bar row next to the > can still be narrow where it has a gap: start and end where the ink is at the left.
  while (a < b && rs[a] >= 0.65 * w) {
    a++;
  }
  while (b > a && rs[b] >= 0.65 * w) {
    b--;
  }
  final n = b - a + 1;
  if (n < 4 || n < 0.5 * h) return false;
  var peak = a;
  for (var y = a; y <= b; y++) {
    if (rs[y] > rs[peak]) peak = y;
  }
  return rs[peak] >= 0.7 * w &&
      peak >= a + 0.25 * n &&
      peak <= b - 0.25 * n &&
      ls[peak] > 0.4 * w &&
      ls[a] < 0.3 * w &&
      ls[b] < 0.3 * w &&
      rs[a] < 0.65 * w &&
      rs[b] < 0.65 * w;
}

/// Music marks to keep out of lyric crops: [mask] is 1 on a mark, and one mask pixel is [sx] by [sy] page points.
class InkMask {
  final Uint8List _grown; // the marks grown by [_grow] mask pixels each way
  final int _w, _h;
  final double sx, sy;
  InkMask(GrayImage mask, this.sx, this.sy) : _w = mask.width, _h = mask.height, _grown = _grownBy(mask, _grow);

  /// The segmentation marks a notehead a little inside its ink, and the rim left over reads as letters (구 from a
  /// staff line over a notehead's edge): marks grow by this many mask pixels.
  static const _grow = 2;

  static Uint8List _grownBy(GrayImage mask, int r) {
    final w = mask.width, h = mask.height, rows = Uint8List(w * h), out = Uint8List(w * h);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        if (mask.pixels[y * w + x] == 0) continue;
        for (var xx = math.max(0, x - r); xx <= math.min(w - 1, x + r); xx++) {
          rows[y * w + xx] = 1;
        }
      }
    }
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        if (rows[y * w + x] == 0) continue;
        for (var yy = math.max(0, y - r); yy <= math.min(h - 1, y + r); yy++) {
          out[yy * w + x] = 1;
        }
      }
    }
    return out;
  }

  /// Paints white every pixel of [rgb] (an image at [scale] pixels per point whose top left pixel is at
  /// ([x0], [y0])) that falls on a mark or within [_grow] mask pixels of one.
  void paint(Uint8List rgb, int width, int height, int x0, int y0, double scale) {
    final xs = [for (var x = 0; x < width; x++) ((x0 + x + 0.5) / scale / sx).floor()];
    for (var y = 0; y < height; y++) {
      final my = ((y0 + y + 0.5) / scale / sy).floor();
      if (my < 0 || my >= _h) continue;
      for (var x = 0; x < width; x++) {
        final mx = xs[x];
        if (mx >= 0 && mx < _w && _grown[my * _w + mx] != 0) {
          rgb.fillRange((y * width + x) * 3, (y * width + x) * 3 + 3, 255);
        }
      }
    }
  }
}

class SavedTexts extends PageTextOcr {
  final Map<int, List<LabelBox>> pages;
  final Map<int, List<LabelBox>> crops;
  SavedTexts(this.pages, {this.crops = const {}});
  @override
  Future<List<LabelBox>> read(int page) async => pages[page] ?? const [];
  @override
  Future<List<LabelBox>> band(int page, (double, double, double, double) box) => crop(page, box);
  @override
  Future<List<LabelBox>> crop(int page, (double, double, double, double) box) async => [
    for (final b in crops[page] ?? const <LabelBox>[])
      if (b.box.any((p) => p.$1 >= box.$1 && p.$1 <= box.$3 && p.$2 >= box.$2 && p.$2 <= box.$4)) b,
  ];
}

List<LabelBox> _visionTextBoxes(Uint8List rgb, int width, int height) => [
  for (final b in OxDevice.recognizeText(rgb, width, height)) LabelBox(b.text, b.score, b.box, chars: b.chars),
];

List<LabelBox> _visionLyricBoxes(Uint8List rgb, int width, int height) => [
  for (final b in OxDevice.recognizeText(rgb, width, height, koreanLyrics: true))
    LabelBox(b.text, b.score, b.box, chars: b.chars, alts: b.alts),
];

/// The color the text in [box] (pixels of the [width] x [height] [rgb] image) is printed in: 'k' for
/// black or gray, else the hue of colored ink: 'r' red, 'y' yellow, 'g' green, 'c' cyan, 'b' blue,
/// 'm' magenta. A color with 40% of the ink wins over black (words typed in color over printed black
/// ones); null when the box has too little ink or no color holds it. Printed lyrics are black; words
/// a choir typed over a score in another color are another version of the lyrics.
String? inkColor(Uint8List rgb, int width, int height, List<(double, double)> box) {
  if (box.isEmpty) return null;
  final x0 = math.max(0, box.map((p) => p.$1).reduce(math.min).floor());
  final x1 = math.min(width, box.map((p) => p.$1).reduce(math.max).ceil());
  final y0 = math.max(0, box.map((p) => p.$2).reduce(math.min).floor());
  final y1 = math.min(height, box.map((p) => p.$2).reduce(math.max).ceil());
  final counts = <String, int>{};
  var ink = 0;
  for (var y = y0; y < y1; y++) {
    for (var x = x0; x < x1; x++) {
      final o = (y * width + x) * 3;
      final r = rgb[o], g = rgb[o + 1], b = rgb[o + 2];
      final hi = math.max(r, math.max(g, b)), lo = math.min(r, math.min(g, b));
      final chroma = hi - lo;
      String? c;
      if (chroma >= 80) {
        // Hue in sixths of the circle.
        final h = hi == r ? ((g - b) / chroma) % 6 : (hi == g ? (b - r) / chroma + 2 : (r - g) / chroma + 4);
        c = const ['r', 'y', 'g', 'c', 'b', 'm'][((h + 0.5) % 6).floor()];
      } else if (hi < 110) {
        c = 'k';
      }
      if (c == null) continue;
      ink++;
      counts.update(c, (n) => n + 1, ifAbsent: () => 1);
    }
  }
  if (ink < 12) return null;
  // Colored words typed over printed black ones share their boxes with them: the color decides.
  final colored = [
    for (final e in counts.entries)
      if (e.key != 'k') e,
  ];
  final top = colored.isEmpty ? null : colored.reduce((a, b) => a.value >= b.value ? a : b);
  if (top != null && top.value >= 0.4 * ink) return top.key;
  return (counts['k'] ?? 0) >= 0.6 * ink ? 'k' : null;
}

/// The place of each character of [text], read where the syllables [printed] stand: one syllable a letter, and what is
/// written against a letter with it. Null when the letters are not as many as the syllables.
List<(double, double)>? lettersInPlace(String text, List<(double, double)> printed) {
  if (printed.isEmpty || text.runes.where((r) => !_besideLetters.contains(r)).length != printed.length) return null;
  var next = 0;
  return [
    for (final r in text.runes)
      if (_besideLetters.contains(r)) printed[math.max(0, next - 1)] else printed[next++],
  ];
}

/// What is written against a letter, not on a place of its own.
final _besideLetters = " .,'’\"“”!?;:·-_".runes.toSet();

/// [row], an image of one row of words [size] pixels high with a quarter of that as margin above and below, with its
/// syllables set as close as in running text and its extender lines left out. Lyrics are spaced by their notes, and OCR
/// misreads a syllable standing alone (가 족 이 as 기 조 이) that it reads well inside a word. With it comes where in
/// [row] the syllables between two x of the new image are printed: OCR's own letter boxes drift by up to a syllable.
/// Null when no gap is wide.
(RgbPage, List<(double, double)> Function(double, double))? closeWordGaps(RgbPage row, double size) {
  final w = row.width, h = row.height;
  // Ink spans (left, right) whose ink is tall enough for a syllable, split at gaps wider than a third of one.
  final spans = <(int, int)>[];
  int? start;
  var end = 0, top = h, bottom = 0;
  void close() {
    if (start != null && bottom - top >= 0.3 * size) spans.add((start!, end + 1));
    start = null;
    top = h;
    bottom = 0;
  }

  for (var x = 0; x < w; x++) {
    var first = -1, last = -1;
    for (var y = 0; y < h; y++) {
      final o = (y * w + x) * 3;
      if (row.rgb[o] + row.rgb[o + 1] + row.rgb[o + 2] < 3 * 128) {
        if (first < 0) first = y;
        last = y;
      }
    }
    if (first < 0) continue;
    if (start != null && x - end > size / 3) close();
    start ??= x;
    end = x;
    top = math.min(top, first);
    bottom = math.max(bottom, last + 1);
  }
  close();
  if (spans.length < 2) return null;
  final gap = (0.25 * size).round(), pad = (0.5 * size).round();
  var wide = false;
  for (var i = 1; i < spans.length; i++) {
    if (spans[i].$1 - spans[i - 1].$2 > size) wide = true;
  }
  if (!wide) return null;
  final starts = <int>[];
  var x = pad;
  for (final s in spans) {
    starts.add(x);
    x += s.$2 - s.$1 + gap;
  }
  final width = x - gap + pad;
  final rgb = Uint8List(width * h * 3)..fillRange(0, width * h * 3, 255);
  for (var i = 0; i < spans.length; i++) {
    final n = (spans[i].$2 - spans[i].$1) * 3;
    for (var y = 0; y < h; y++) {
      final to = (y * width + starts[i]) * 3;
      rgb.setRange(to, to + n, row.rgb, (y * w + spans[i].$1) * 3);
    }
  }
  return (
    RgbPage(rgb, width, h),
    (left, right) => [
      for (final (i, (a, b)) in spans.indexed)
        if (starts[i] + (b - a) / 2 case final middle when middle >= left && middle <= right)
          // Syllables that touch share one span evenly.
          for (var k = 0, n = math.max(1, ((b - a) / size).round()); k < n; k++)
            (a + (b - a) * k / n, a + (b - a) * (k + 1) / n),
    ],
  );
}

const _eraseDump = String.fromEnvironment('LYRIC_CROP_DUMP');

/// Render once at 200 dpi, including annotations, and reuse it for 3x OCR crops.
class VisionTexts extends PageTextOcr {
  final PdfPages pdf;
  int? _page;
  RgbPage? _rgb;
  final List<LabelBox> Function(Uint8List, int, int) recognize;

  /// Reads lyric strips: Korean only, with Vision's language correction.
  final List<LabelBox> Function(Uint8List, int, int) recognizeLyrics;
  final String? contextDirectory;
  int _contextNumber = 0;
  VisionTexts(
    this.pdf, {
    this.recognize = _visionTextBoxes,
    this.recognizeLyrics = _visionLyricBoxes,
    this.contextDirectory,
  });
  RgbPage _image(int page) {
    if (_page != page) {
      _rgb = pdf.renderAt(page, 200 / 72, annotations: true);
      _page = page;
    }
    return _rgb!;
  }

  @override
  Future<List<LabelBox>> read(int page) async {
    final img = _image(page), size = pdf.pageSize(page);
    return [
      for (final b in recognize(img.rgb, img.width, img.height))
        LabelBox(
          b.text,
          b.score,
          [for (final p in b.box) (p.$1 * size.$1 / img.width, p.$2 * size.$2 / img.height)],
          chars: b.chars?.map((c) => (c.$1 * size.$1 / img.width, c.$2 * size.$1 / img.width)).toList(),
          ink: inkColor(img.rgb, img.width, img.height, b.box),
        ),
    ];
  }

  @override
  Future<List<LabelBox>> band(int page, (double, double, double, double) box) => _crop(page, box, 1);

  @override
  Future<List<LabelBox>> crop(int page, (double, double, double, double) box) => _crop(page, box, 3);

  @override
  Future<List<LabelBox>> lyricCrop(int page, (double, double, double, double) box, {int margin = 0, InkMask? erase}) =>
      _sharpCrop(page, box, recognizeLyrics, margin: margin, erase: erase);

  @override
  Future<List<LabelBox>> latinCrop(int page, (double, double, double, double) box, {InkMask? erase}) =>
      _sharpCrop(page, box, recognize, erase: erase);

  Future<List<LabelBox>> _sharpCrop(
    int page,
    (double, double, double, double) box,
    List<LabelBox> Function(Uint8List, int, int) recognize, {
    int margin = 0,
    InkMask? erase,
  }) async {
    // Rendered from the PDF at 400 dpi rather than enlarged from the 200 dpi page: OCR misreads
    // blocky syllables (네 as 녜, 돌 as 1).
    const scale = 400 / 72;
    var img = pdf.renderRegion(page, scale, box, annotations: true);
    if (img.width == 0 || img.height == 0) return const [];
    // Noteheads, stems, accents and dynamics that reach into the words read as letters (는 under > as 극).
    erase?.paint(img.rgb, img.width, img.height, (box.$1 * scale).floor(), (box.$2 * scale).floor(), scale);
    if (_eraseDump.isNotEmpty) {
      Directory(_eraseDump).createSync(recursive: true);
      final png = png_image.Image.fromBytes(
        width: img.width,
        height: img.height,
        bytes: img.rgb.buffer,
        numChannels: 3,
      );
      File(
        '$_eraseDump/p${page + 1}-${++_contextNumber}-${box.$1.round()}-${box.$2.round()}.png',
      ).writeAsBytesSync(png_image.encodePng(png));
    }
    if (margin > 0) {
      final w = img.width + 2 * margin, h = img.height + 2 * margin;
      final rgb = Uint8List(w * h * 3)..fillRange(0, w * h * 3, 255);
      for (var y = 0; y < img.height; y++) {
        final d = ((y + margin) * w + margin) * 3;
        rgb.setRange(d, d + img.width * 3, img.rgb, y * img.width * 3);
      }
      img = RgbPage(rgb, w, h);
    }
    final x0 = (box.$1 * scale).floor() - margin, y0 = (box.$2 * scale).floor() - margin;
    return [
      for (final b in recognize(img.rgb, img.width, img.height))
        LabelBox(
          b.text,
          b.score,
          [for (final p in b.box) ((x0 + p.$1) / scale, (y0 + p.$2) / scale)],
          chars: b.chars?.map((c) => ((x0 + c.$1) / scale, (x0 + c.$2) / scale)).toList(),
          alts: b.alts,
          ink: inkColor(img.rgb, img.width, img.height, b.box),
        ),
    ];
  }

  @override
  Future<List<LabelBox>> lyricWords(int page, LyricRow row, {InkMask? erase}) async {
    const scale = 400 / 72;
    final h = row.bottom - row.top;
    final box = (row.left, row.top - 0.25 * h, row.right, row.bottom + 0.25 * h);
    final img = pdf.renderRegion(page, scale, box, annotations: true);
    if (img.width == 0 || img.height == 0) return const [];
    erase?.paint(img.rgb, img.width, img.height, (box.$1 * scale).floor(), (box.$2 * scale).floor(), scale);
    final closed = closeWordGaps(img, h * scale);
    if (closed == null) return const [];
    final (near, from) = closed;
    final x0 = (box.$1 * scale).floor(), y0 = (box.$2 * scale).floor();
    final out = <LabelBox>[];
    for (final b in recognizeLyrics(near.rgb, near.width, near.height)) {
      final printed = from(b.box.map((p) => p.$1).reduce(math.min), b.box.map((p) => p.$1).reduce(math.max));
      final spans = lettersInPlace(b.text, printed);
      if (spans == null) continue;
      final left = (x0 + spans.map((c) => c.$1).reduce(math.min)) / scale;
      final right = (x0 + spans.map((c) => c.$2).reduce(math.max)) / scale;
      final top = (y0 + b.box.map((p) => p.$2).reduce(math.min)) / scale;
      final bottom = (y0 + b.box.map((p) => p.$2).reduce(math.max)) / scale;
      out.add(
        LabelBox(
          b.text,
          b.score,
          [(left, top), (right, top), (right, bottom), (left, bottom)],
          chars: [for (final c in spans) ((x0 + c.$1) / scale, (x0 + c.$2) / scale)],
          alts: b.alts,
          ink: inkColor(near.rgb, near.width, near.height, b.box),
        ),
      );
    }
    return out;
  }

  @override
  Future<List<LabelBox>> context(int page, (double, double, double, double) box, {bool enlarged = false}) =>
      _crop(page, box, enlarged ? 3 : 1, saveContext: true);

  Future<List<LabelBox>> _crop(
    int page,
    (double, double, double, double) box,
    int scale, {
    bool saveContext = false,
  }) async {
    final img = _image(page), size = pdf.pageSize(page);
    final sx = img.width / size.$1, sy = img.height / size.$2;
    final x0 = (box.$1 * sx).floor().clamp(0, img.width), y0 = (box.$2 * sy).floor().clamp(0, img.height);
    final x1 = (box.$3 * sx).ceil().clamp(0, img.width), y1 = (box.$4 * sy).ceil().clamp(0, img.height);
    final w = (x1 - x0) * scale, h = (y1 - y0) * scale;
    if (w <= 0 || h <= 0) return const [];
    final rgb = Uint8List(w * h * 3);
    for (var y = 0; y < h; y++) {
      for (var x = 0; x < w; x++) {
        final s = ((y0 + y ~/ scale) * img.width + x0 + x ~/ scale) * 3, d = (y * w + x) * 3;
        rgb[d] = img.rgb[s];
        rgb[d + 1] = img.rgb[s + 1];
        rgb[d + 2] = img.rgb[s + 2];
      }
    }
    if (saveContext && contextDirectory != null) {
      Directory(contextDirectory!).createSync(recursive: true);
      final png = png_image.Image.fromBytes(width: w, height: h, bytes: rgb.buffer, numChannels: 3);
      File(
        '$contextDirectory/p${page + 1}-${++_contextNumber}-${scale}x.png',
      ).writeAsBytesSync(png_image.encodePng(png));
    }
    return [
      for (final b in recognize(rgb, w, h))
        LabelBox(b.text, b.score, [
          for (final p in b.box) ((x0 + p.$1 / scale) / sx, (y0 + p.$2 / scale) / sy),
        ], chars: b.chars?.map((c) => ((x0 + c.$1 / scale) / sx, (x0 + c.$2 / scale) / sx)).toList()),
    ];
  }
}

class PageNavigation {
  final List<Map<String, dynamic>> texts, navGlyphs, voltaLines;
  final int ocrMs, fullPageOcrMs, bandOcrMs, retryOcrMs;
  final List<Map<String, dynamic>> ocrBands;
  final List<Map<String, dynamic>> rawTexts, ocrRetries;

  /// Extra readings of bands that hold Hangul, for lyrics only: OCR misses some syllables on any
  /// one reading, so lyrics take the union of several.
  final List<Map<String, dynamic>> lyricTexts;

  /// Pieces of word rows read again because ink there had no reading, with what OCR read.
  final List<Map<String, dynamic>> lyricRetries;
  const PageNavigation(
    this.texts,
    this.navGlyphs,
    this.voltaLines,
    this.ocrMs, {
    this.fullPageOcrMs = 0,
    this.bandOcrMs = 0,
    this.retryOcrMs = 0,
    this.ocrBands = const [],
    this.rawTexts = const [],
    this.ocrRetries = const [],
    this.lyricTexts = const [],
    this.lyricRetries = const [],
  });
  Map<String, dynamic> toJson() => {
    'texts': texts,
    'navGlyphs': navGlyphs,
    'voltaLines': voltaLines,
    'ocrMs': ocrMs,
    'fullPageOcrMs': fullPageOcrMs,
    'bandOcrMs': bandOcrMs,
    'retryOcrMs': retryOcrMs,
    'ocrBands': ocrBands,
    'rawTexts': rawTexts,
    'ocrRetries': ocrRetries,
    'lyricTexts': lyricTexts,
    'lyricRetries': lyricRetries,
  };
}

Map<String, dynamic> _textJson(LabelBox b) => {
  'text': b.text,
  'score': b.score,
  'box': [
    for (final p in b.box) [p.$1, p.$2],
  ],
  if (b.chars != null)
    'chars': [
      for (final c in b.chars!) [c.$1, c.$2],
    ],
  if (b.alts != null) 'alts': b.alts,
  if (b.ink != null) 'ink': b.ink,
};
(double, double, double, double) _bounds(LabelBox b) => (
  b.box.map((p) => p.$1).reduce(math.min),
  b.box.map((p) => p.$2).reduce(math.min),
  b.box.map((p) => p.$1).reduce(math.max),
  b.box.map((p) => p.$2).reduce(math.max),
);
bool _validTempo(String text) => parseNavigationText(text).bpm != null;

/// A retry crop is one line, even when Vision returns its words separately.
LabelBox? _joinedReading(List<LabelBox> texts) {
  final ordered = texts.where((t) => t.box.isNotEmpty).toList()..sort((a, b) => _bounds(a).$1.compareTo(_bounds(b).$1));
  if (ordered.isEmpty) return null;
  final bounds = ordered.map(_bounds).toList();
  final left = bounds.map((b) => b.$1).reduce(math.min), top = bounds.map((b) => b.$2).reduce(math.min);
  final right = bounds.map((b) => b.$3).reduce(math.max), bottom = bounds.map((b) => b.$4).reduce(math.max);
  return LabelBox(ordered.map((t) => t.text).join(' '), ordered.map((t) => t.score).reduce(math.min), [
    (left, top),
    (right, top),
    (right, bottom),
    (left, bottom),
  ]);
}

LabelBox _selectTempoReading(LabelBox box, List<(LabelBox, List<LabelBox>)> retries) {
  final readings = <(LabelBox, bool)>[(box, false)];
  for (final (source, retry) in retries) {
    if (!identical(source, box) &&
        !_textOverlap(source, box) &&
        !retry.any((t) => t.box.isNotEmpty && _textOverlap(t, box)))
      continue;
    readings.add((source, false));
    final joined = _joinedReading(retry);
    if (joined != null) readings.add((joined, true));
  }
  readings.sort((a, b) {
    final valid = (_validTempo(b.$1.text) ? 1 : 0).compareTo(_validTempo(a.$1.text) ? 1 : 0);
    if (valid != 0) return valid;
    final enlarged = (b.$2 ? 1 : 0).compareTo(a.$2 ? 1 : 0);
    return enlarged != 0 ? enlarged : b.$1.score.compareTo(a.$1.score);
  });
  return readings.first.$1;
}

// The crop already contains a detected coda; Vision may substitute a symbol for it.
bool _toCodaContext(String text) => RegExp(
  r'to\s*(?:coda\b|(?:[^\p{L}]|[\u2100-\u2bff])?\s*$)',
  caseSensitive: false,
  unicode: true,
).hasMatch(text.trim());

/// Reapply current retry selection to saved evidence without invoking OCR.
void refreshNavigationReadings(Map<String, dynamic> observation) {
  LabelBox box(Map t) => LabelBox(t['text'] as String, (t['score'] as num).toDouble(), [
    for (final p in t['box'] as List) ((p[0] as num).toDouble(), (p[1] as num).toDouble()),
  ]);
  for (final r in observation['ocrRetries'] as List? ?? []) {
    if (r['kind'] != 'codaContext') continue;
    final accepted = (r['texts'] as List).any((t) => _toCodaContext(t['text'] as String));
    r['accepted'] = accepted;
    for (final g in observation['navGlyphs'] as List? ?? []) {
      if (g['kind'] == 'coda' && g['x'] == r['glyph']['x'] && g['y'] == r['glyph']['y']) {
        g['toCoda'] = accepted;
      }
    }
  }
  final retries = <(LabelBox, List<LabelBox>)>[
    for (final r in observation['ocrRetries'] as List? ?? [])
      if (r['kind'] == 'tempo') (box(r['source'] as Map), [for (final t in r['texts'] as List) box(t as Map)]),
  ];
  if (retries.isEmpty) return;
  for (final t in observation['texts'] as List) {
    t.addAll(_textJson(_selectTempoReading(box(t as Map), retries)));
  }
}

(double, double, double, double) codaContextCrop(double x, double y, double xp, double sp) =>
    (x - 10 * xp, y - 3 * sp, x + 2 * xp, y + 3 * sp);

/// One page-point rectangle per staff group's top staff, in reading order.
List<(double, double, double, double)> navigationOcrBands(
  List<PageSystem> systems,
  (double, double) pageSize, {
  double sx = 1,
  double sy = 1,
}) => [
  for (final st in _navigationStaffGroups(systems))
    (
      (st.minX * sx).clamp(0.0, pageSize.$1),
      ((st.minY - 7 * st.unit) * sy).clamp(0.0, pageSize.$2),
      (st.maxX * sx).clamp(0.0, pageSize.$1),
      (st.minY * sy).clamp(0.0, pageSize.$2),
    ),
];

/// One page-point rectangle under each staff where its lyrics go: 7 spaces down, or to the next
/// staff when that is nearer (never into the next system). Unlike navigation bands,
/// this does not depend on how far apart the staves are: a choir's staves can sit close.
List<(double, double, double, double)> lyricOcrBands(
  List<PageSystem> systems,
  (double, double) pageSize, {
  double sx = 1,
  double sy = 1,
}) {
  final out = <(double, double, double, double)>[];
  for (var k = 0; k < systems.length; k++) {
    final staves = systems[k].staves;
    for (var i = 0; i < staves.length; i++) {
      final st = staves[i];
      // Words sit just under their staff: where a wide gap follows (a choir's lowest staff above
      // the piano), its far side holds the next staff's markings, not these words.
      final bottom = math.min(
        st.maxY + 7 * st.unit,
        i + 1 < staves.length
            ? staves[i + 1].minY
            : (k + 1 < systems.length ? systems[k + 1].staves.first.minY : double.infinity),
      );
      final top = st.maxY;
      out.add((
        (st.minX * sx).clamp(0.0, pageSize.$1),
        (top * sy).clamp(0.0, pageSize.$2),
        (st.maxX * sx).clamp(0.0, pageSize.$1),
        (bottom * sy).clamp(0.0, pageSize.$2),
      ));
    }
  }
  return out;
}

List<BackStaff> _navigationStaffGroups(List<PageSystem> systems) => [
  for (final system in systems)
    for (var i = 0; i < system.staves.length; i++)
      if (i == 0 || system.staves[i].minY - system.staves[i - 1].maxY > 6 * system.staves[i].unit) system.staves[i],
];

bool _textOverlap(LabelBox a, LabelBox b) {
  final r = _bounds(a), c = _bounds(b);
  final intersection =
      math.max(0.0, math.min(r.$3, c.$3) - math.max(r.$1, c.$1)) *
      math.max(0.0, math.min(r.$4, c.$4) - math.max(r.$2, c.$2));
  final union = (r.$3 - r.$1) * (r.$4 - r.$2) + (c.$3 - c.$1) * (c.$4 - c.$2) - intersection;
  return union > 0 && intersection / union > .3;
}

/// Band OCR wins strictly above 0.3 IoU, regardless of text or confidence.
List<LabelBox> mergeNavigationTexts(List<LabelBox> page, List<LabelBox> bands) {
  final merged = [...page.where((b) => b.box.isNotEmpty)];
  for (final b in bands.where((b) => b.box.isNotEmpty)) {
    merged.removeWhere((a) => _textOverlap(a, b));
    merged.add(b);
  }
  return merged;
}

LabelBox _labelBox(Map<String, dynamic> t) => LabelBox(
  t['text'] as String,
  (t['score'] as num).toDouble(),
  [for (final p in (t['box'] as List).cast<List>()) ((p[0] as num).toDouble(), (p[1] as num).toDouble())],
  chars: [
    for (final c in ((t['chars'] as List?) ?? const []).cast<List>())
      ((c[0] as num).toDouble(), (c[1] as num).toDouble()),
  ],
  ink: t['ink'] as String?,
);

/// A row of sung words: its y range, the readings' x ranges in it, and its band, all in page points.
typedef LyricRow = ({double top, double bottom, double left, double right, List<(double, double)> covered});

/// The rows of words in [bands]: Hangul readings whose centres fall in a band, grouped by their
/// bottoms (one row per verse). OCR boxes reach up over notes above the words but end where the
/// words end, and a Hangul syllable is about as tall as it is wide: a row is one syllable width
/// high over the readings' bottom, and spans the band's width.
List<LyricRow> lyricRows(List<LabelBox> readings, List<(double, double, double, double)> bands) {
  bool hangul(int r) => r >= 0xAC00 && r <= 0xD7A3;
  final rows = <LyricRow>[];
  for (final band in bands) {
    // (left, bottom, right, syllable width)
    final inBand = <(double, double, double, double)>[];
    for (final b in readings) {
      final runes = b.text.runes.toList();
      if (b.box.isEmpty || !runes.any(hangul)) continue;
      final (l, t, r, bt) = _bounds(b);
      if ((t + bt) / 2 <= band.$2 || (t + bt) / 2 >= band.$4 || r <= band.$1 || l >= band.$3) continue;
      final chars = b.chars ?? const [];
      // Character spans as wide as the whole reading say nothing of one syllable.
      final widths = [
        if (chars.length == runes.length)
          for (var i = 0; i < runes.length; i++)
            if (hangul(runes[i]) &&
                chars[i].$2 > chars[i].$1 &&
                (runes.length == 1 || chars[i].$2 - chars[i].$1 < 0.9 * (r - l)))
              chars[i].$2 - chars[i].$1,
      ];
      final width = widths.isNotEmpty
          ? widths.reduce((a, b) => a + b) / widths.length
          : (runes.every(hangul) ? (r - l) / runes.length : null);
      if (width == null || width <= 0) continue;
      inBand.add((l, bt, r, math.min(width, bt - t)));
    }
    inBand.sort((a, b) => a.$2.compareTo(b.$2));
    final groups = <List<(double, double, double, double)>>[];
    for (final b in inBand) {
      final last = groups.lastOrNull?.last;
      if (last != null && (b.$2 - last.$2).abs() < 0.6 * math.min(b.$4, last.$4)) {
        groups.last.add(b);
      } else {
        groups.add([b]);
      }
    }
    for (final g in groups) {
      final widths = [for (final b in g) b.$4]..sort();
      final bottoms = [for (final b in g) b.$2]..sort();
      final w = widths[widths.length ~/ 2], bottom = bottoms[bottoms.length ~/ 2];
      rows.add((
        top: bottom - 1.05 * w,
        bottom: bottom + 0.05 * w,
        left: band.$1,
        right: band.$3,
        covered: [for (final b in g) (b.$1, b.$3)],
      ));
    }
  }
  return rows;
}

/// Pieces of [row] (page points) holding syllable-sized ink that none of its readings covers,
/// widened a little each side for OCR. [binary] is the page image; [sx], [sy] map its pixels to
/// page points. Thin ink (an extender, a ledger line, a slur) is no syllable.
List<(double, double, double, double)> uncoveredInk(Binary binary, LyricRow row, double sx, double sy) {
  final h = row.bottom - row.top;
  final y0 = (row.top / sy).floor().clamp(0, binary.h), y1 = (row.bottom / sy).ceil().clamp(0, binary.h);
  final x0 = (row.left / sx).floor().clamp(0, binary.w), x1 = (row.right / sx).ceil().clamp(0, binary.w);
  final hp = h / sy;
  if (y1 - y0 < 4 || x1 <= x0) return const [];
  bool covered(int x) => row.covered.any((c) => x * sx >= c.$1 - 0.1 * h && x * sx <= c.$2 + 0.1 * h);
  final out = <(double, double, double, double)>[];
  int? start, top, bottom;
  var end = 0;
  void close() {
    if (start != null && end - start! >= 0.35 * hp && bottom! - top! >= 0.45 * hp) {
      final pad = 0.5 * h;
      out.add((
        math.max(row.left, start! * sx - pad),
        row.top - 0.15 * h,
        math.min(row.right, (end + 1) * sx + pad),
        row.bottom + 0.15 * h,
      ));
    }
    start = top = bottom = null;
  }

  for (var x = x0; x < x1; x++) {
    var count = 0;
    int? first, last;
    if (!covered(x)) {
      for (var y = y0; y < y1; y++) {
        if (binary.px[y * binary.w + x] != 0) {
          count++;
          first ??= y;
          last = y;
        }
      }
    }
    if (count >= 2) {
      if (start != null && x - end > 0.25 * hp) close();
      start ??= x;
      top = top == null ? first : math.min(top!, first!);
      bottom = bottom == null ? last : math.max(bottom!, last!);
      end = x;
    }
  }
  close();
  return out;
}

Future<PageNavigation> detectPageNavigation({
  required GrayImage image,
  required List<ScanStaff> staffs,
  required (double, double) pageSize,
  required int page,
  required PageTextOcr ocr,
  GrayImage? symbols,
}) async {
  final clock = Stopwatch()..start();
  var boxes = await ocr.read(page);
  final ocrMs = clock.elapsedMilliseconds;
  final rawTexts = [for (final b in boxes) _textJson(b)];
  final retries = <Map<String, dynamic>>[];
  if (staffs.isEmpty || image.width == 0 || image.height == 0)
    return PageNavigation(rawTexts, [], [], ocrMs, fullPageOcrMs: ocrMs, rawTexts: rawTexts);
  final sx = pageSize.$1 / image.width, sy = pageSize.$2 / image.height;
  final systems = layout([for (var i = 0; i < staffs.length; i++) BackStaff(staffs[i], i)], Binary.of(image));
  final erase = InkMask(accentMarks(Binary.of(image), systems, symbols?.pixels), sx, sy);
  final groups = _navigationStaffGroups(systems);
  final bands = <Map<String, dynamic>>[];
  final bandTexts = <LabelBox>[];
  var bandOcrMs = 0;
  for (final crop in navigationOcrBands(systems, pageSize, sx: sx, sy: sy)) {
    if (crop.$3 <= crop.$1 || crop.$4 <= crop.$2) continue;
    clock.reset();
    final found = await ocr.band(page, crop);
    final ms = clock.elapsedMilliseconds;
    bandOcrMs += ms;
    bandTexts.addAll(found);
    bands.add({
      'crop': [crop.$1, crop.$2, crop.$3, crop.$4],
      'texts': [for (final b in found) _textJson(b)],
      'ocrMs': ms,
    });
  }
  final lyricTexts = <Map<String, dynamic>>[];
  final lyricBands = lyricOcrBands(systems, pageSize, sx: sx, sy: sy);
  final bandStaves = [
    for (var k = 0; k < systems.length; k++)
      for (var i = 0; i < systems[k].staves.length; i++) (k, i),
  ];
  bool hangul(String text) => text.runes.any((r) => r >= 0xAC00 && r <= 0xD7A3);
  final seen = [
    for (final band in lyricBands)
      [...boxes, ...bandTexts].any(
        (b) =>
            hangul(b.text) &&
            b.box.any((p) => p.$1 >= band.$1 && p.$1 <= band.$3 && p.$2 >= band.$2 && p.$2 <= band.$4),
      ),
  ];
  // The page reading can miss a whole line of words, often under a choir's lower staff. In a
  // system that has words, read every staff's line that is not a piano hand's.
  final worded = {
    for (var j = 0; j < lyricBands.length; j++)
      if (seen[j]) bandStaves[j].$1,
  };
  final pageWorded = seen.contains(true);
  final binary = Binary.of(image);
  final piano = [for (final system in systems) pianoStaves(system.staves, binary, smooth: true)];
  for (var j = 0; j < lyricBands.length; j++) {
    final lyricBand = lyricBands[j];
    final (k, i) = bandStaves[j];
    final c = [lyricBand.$1, lyricBand.$2, lyricBand.$3, lyricBand.$4];
    if (c[2] <= c[0] || c[3] <= c[1]) continue;
    final guessed = !seen[j];
    // A system whose words the page reading missed entirely (온 땅의 주인 p8) is read too when the
    // page has words elsewhere.
    if (guessed && ((!worded.contains(k) && !pageWorded) || piano[k][i])) continue;
    // The band starts just under the staff, which can clip the tops of the syllables (오 read as
    // 노): read from a little higher. The whole line first, then overlapping thirds, which catch
    // syllables the whole line misses; where both read one, the first reading wins.
    final w = c[2] - c[0], pad = w / 24, top = math.max(0.0, c[1] - 0.15 * (c[3] - c[1]));
    for (final (a, b) in [
      (c[0], c[2]),
      for (var i = 0; i < 3; i++)
        (math.max(c[0], c[0] + w * i / 3 - pad), math.min(c[2], c[0] + w * (i + 1) / 3 + pad)),
    ]) {
      clock.reset();
      // As printed: with its notes gone, a sparse line loses lone syllables (오 of s15 m53).
      final found = await ocr.lyricCrop(page, (a, top, b, c[3]));
      bandOcrMs += clock.elapsedMilliseconds;
      lyricTexts.addAll([for (final b in found) _textJson(b)]);
      // A line read only on the chance that it has words: no words in the whole line, no thirds.
      if (guessed && a == c[0] && b == c[2] && !found.any((t) => hangul(t.text))) break;
      // The whole line once more without the music marks: notes and accents inside the words read as
      // letters (는 under > as 극).
      if (a == c[0] && b == c[2]) {
        lyricTexts.addAll([for (final b in await ocr.lyricCrop(page, (a, top, b, c[3]), erase: erase)) _textJson(b)]);
      }
    }
  }
  // English words come only from the page's own 200 dpi reading, which takes small print for other letters (curse as
  // CLITSe in the two verses under 기쁘다 구주 오셨네): a band that holds some is read sharp as well.
  // Kept apart until the Korean is read, so that its rows are cut as without them.
  final latinTexts = <Map<String, dynamic>>[];
  for (final (j, band) in lyricBands.indexed) {
    final (k, i) = bandStaves[j];
    if (piano[k][i] || band.$3 <= band.$1 || band.$4 <= band.$2) continue;
    var words = 0;
    for (final b in boxes) {
      final (l, t, r, bt) = _bounds(b);
      if ((t + bt) / 2 <= band.$2 || (t + bt) / 2 >= band.$4 || r <= band.$1 || l >= band.$3) continue;
      final runes = b.text.runes.toList();
      words += lyricUnits(runes).where((u) => u.$2 > u.$1).length;
    }
    if (words < 3) continue;
    final top = math.max(0.0, band.$2 - 0.15 * (band.$4 - band.$2));
    for (final marks in [null, erase]) {
      clock.reset();
      final found = await ocr.latinCrop(page, (band.$1, top, band.$3, band.$4), erase: marks);
      bandOcrMs += clock.elapsedMilliseconds;
      latinTexts.addAll([
        for (final b in found)
          if (!hangul(b.text)) _textJson(b),
      ]);
    }
  }
  // A band read whole takes in the marks above and below the words (accents > over and under 는
  // read as 1극 V): each word row is read again cut close to its own height and without the music
  // marks, as one more reading.
  final rowTexts = <Map<String, dynamic>>[];
  for (final row in lyricRows([...lyricTexts.map(_labelBox), ...boxes, ...bandTexts], lyricBands)) {
    final h = row.bottom - row.top;
    clock.reset();
    final found = await ocr.lyricCrop(page, (
      row.left,
      row.top - 0.25 * h,
      row.right,
      row.bottom + 0.25 * h,
    ), erase: erase);
    bandOcrMs += clock.elapsedMilliseconds;
    clock.reset();
    final words = await ocr.lyricWords(page, row, erase: erase);
    bandOcrMs += clock.elapsedMilliseconds;
    rowTexts.addAll([
      for (final b in [...found, ...words])
        if (hangul(b.text)) _textJson(b),
    ]);
  }
  lyricTexts.addAll(rowTexts);
  // OCR drops a lone syllable now and then on every reading (람 under a ledger line, 나 아 가
  // between accents): read again, alone, each piece of a word row's ink no reading covered.
  final retryTexts = <Map<String, dynamic>>[];
  final lyricRetries = <Map<String, dynamic>>[];
  for (final row in lyricRows([...lyricTexts.map(_labelBox), ...boxes, ...bandTexts], lyricBands)) {
    for (final gap in uncoveredInk(binary, row, sx, sy)) {
      clock.reset();
      final h = gap.$4 - gap.$2;
      var found = await ocr.lyricCrop(page, gap, erase: erase);
      if (!found.any((b) => hangul(b.text))) {
        // A lone syllable can go unread where it reads beside its neighbours (나 of 나 아 가 리).
        found = await ocr.lyricCrop(page, (
          math.max(row.left, gap.$1 - h),
          gap.$2,
          math.min(row.right, gap.$3 + h),
          gap.$4,
        ), erase: erase);
      }
      // A lone syllable alone in its crop is read now and then only with white around it (양 of 1양,
      // 살 of 살아가리); one read that way must look like the gap's syllables and nothing else.
      for (final margin in const [10, 20]) {
        if (found.any((b) => hangul(b.text))) break;
        found = [
          for (final b in await ocr.lyricCrop(page, gap, margin: margin, erase: erase))
            if (RegExp(r'^[가-힣 ]+$').hasMatch(b.text) &&
                b.text.replaceAll(' ', '').length <= ((gap.$3 - gap.$1) / h).round() + 1)
              b,
        ];
      }
      bandOcrMs += clock.elapsedMilliseconds;
      lyricRetries.add({
        'crop': [gap.$1, gap.$2, gap.$3, gap.$4],
        'texts': [for (final b in found) _textJson(b)],
      });
      for (final b in found) {
        final (l, _, r, _) = _bounds(b);
        if (hangul(b.text) && r > gap.$1 && l < gap.$3) retryTexts.add({..._textJson(b), 'retry': true});
      }
    }
  }
  lyricTexts.addAll(retryTexts);
  lyricTexts.addAll(latinTexts);
  final allReadings = [...boxes, ...bandTexts];
  boxes = mergeNavigationTexts(boxes, bandTexts);
  final glyphs = <Map<String, dynamic>>[];
  for (final st in groups) {
    glyphs.addAll(detectNavigationGlyphs(image, st.staff, sx: sx, sy: sy));
  }
  glyphs.sort((a, b) => (b['score'] as double).compareTo(a['score'] as double));
  final kept = <Map<String, dynamic>>[];
  for (final g in glyphs) {
    final sp = staffs.map((s) => s.averageUnitSize).reduce(math.min) * sy;
    if (kept.every((k) => (k['x'] - g['x']).abs() > 2 * sp || (k['y'] - g['y']).abs() > 2 * sp)) kept.add(g);
  }
  final brackets = <Map<String, dynamic>>[];
  var extraOcrMs = 0;
  for (final system in systems) {
    final st = system.staves.first;
    for (final b in detectVoltaLines(image, st.staff, sx: sx, sy: sy)) {
      final sp = st.unit * sy;
      clock.reset();
      final labels = await ocr.crop(page, (b['x0'] + .15 * sp, b['y'] + .15 * sp, b['x0'] + 3 * sp, b['y'] + 2.5 * sp));
      extraOcrMs += clock.elapsedMilliseconds;
      retries.add({
        'kind': 'voltaLabel',
        'crop': [b['x0'] + .15 * sp, b['y'] + .15 * sp, b['x0'] + 3 * sp, b['y'] + 2.5 * sp],
        'texts': [for (final l in labels) _textJson(l)],
      });
      b['label'] = labels.map((l) => l.text).join(' ');
      brackets.add(b);
    }
  }
  for (final g in kept) {
    if (g['kind'] != 'coda' || (g['score'] as num) < .75) continue;
    final x = (g['x'] as num).toDouble(), y = (g['y'] as num).toDouble();
    final st = groups.reduce((a, b) => (a.minY * sy - y).abs() < (b.minY * sy - y).abs() ? a : b);
    final sp = st.unit * sy, xp = st.unit * sx;
    final crop = codaContextCrop(x, y, xp, sp);
    clock.reset();
    var context = await ocr.context(page, crop);
    final enlarged = context.isEmpty;
    if (enlarged) context = await ocr.context(page, crop, enlarged: true);
    extraOcrMs += clock.elapsedMilliseconds;
    g['toCoda'] = context.any((t) => _toCodaContext(t.text));
    retries.add({
      'kind': 'codaContext',
      'glyph': {'x': x, 'y': y},
      'enlarged': enlarged,
      'crop': [crop.$1, crop.$2, crop.$3, crop.$4],
      'texts': [for (final t in context) _textJson(t)],
      'accepted': g['toCoda'],
    });
  }
  final tempoRetries = <(LabelBox, List<LabelBox>)>[];
  for (final source in allReadings) {
    if (source.box.isEmpty || !RegExp(r'=\s*[0-9OoIl|]{1,3}').hasMatch(source.text)) continue;
    final bounds = _bounds(source);
    final st = groups.reduce((a, b) => (a.minY * sy - bounds.$2).abs() < (b.minY * sy - bounds.$2).abs() ? a : b);
    final sp = st.unit * sy;
    final crop = (bounds.$1 - .25 * sp, bounds.$2 - .25 * sp, bounds.$3 + .25 * sp, bounds.$4 + .25 * sp);
    clock.reset();
    final retry = await ocr.crop(page, crop);
    extraOcrMs += clock.elapsedMilliseconds;
    tempoRetries.add((source, retry));
    retries.add({
      'kind': 'tempo',
      'source': _textJson(source),
      'crop': [crop.$1, crop.$2, crop.$3, crop.$4],
      'texts': [for (final t in retry) _textJson(t)],
      'accepted': _validTempo(_joinedReading(retry)?.text ?? ''),
    });
  }
  final texts = <Map<String, dynamic>>[];
  for (var b in boxes) {
    if (b.box.isEmpty) continue;
    final bounds = _bounds(b);
    final st = groups.reduce((a, c) => (a.minY * sy - bounds.$2).abs() < (c.minY * sy - bounds.$2).abs() ? a : c);
    final sp = st.unit * sy;
    b = _selectTempoReading(b, tempoRetries);
    final t = _textJson(b);
    if (_validTempo(b.text)) {
      t['tempoStaffSpacePx'] = sp / sy;
      t.addAll(tempoNoteInk(image, b, sp / sy, sx: sx, sy: sy));
    }
    texts.add(t);
  }
  return PageNavigation(
    texts,
    kept,
    brackets,
    ocrMs + bandOcrMs + extraOcrMs,
    fullPageOcrMs: ocrMs,
    bandOcrMs: bandOcrMs,
    retryOcrMs: extraOcrMs,
    ocrBands: bands,
    rawTexts: rawTexts,
    ocrRetries: retries,
    lyricTexts: lyricTexts,
    lyricRetries: lyricRetries,
  );
}

/// TM_CCOEFF_NORMED for a binary mask: integral moments give the denominator,
/// and only ink positions contribute to the covariance numerator.
List<Map<String, dynamic>> detectNavigationGlyphs(GrayImage image, ScanStaff staff, {double sx = 1, double sy = 1}) {
  final sp = staff.averageUnitSize;
  // Preserve small symbols; bound work on high-resolution page renders.
  final shrink = math.max(1.0, sp / 8);
  final x0 = staff.minX.floor().clamp(0, image.width), x1 = staff.maxX.ceil().clamp(0, image.width);
  final y0 = (staff.minY - 9 * sp).floor().clamp(0, image.height),
      y1 = (staff.minY + 3 * sp).ceil().clamp(0, image.height);
  final w = ((x1 - x0) / shrink).floor(), h = ((y1 - y0) / shrink).floor();
  if (w < 3 || h < 3) return [];
  final pix = Uint8List(w * h);
  for (var y = 0; y < h; y++)
    for (var x = 0; x < w; x++) {
      pix[y * w + x] = 255 - image.at(x0 + (x * shrink).floor(), y0 + (y * shrink).floor());
    }
  final stride = w + 1, sum = Float64List((w + 1) * (h + 1)), sq = Float64List((w + 1) * (h + 1));
  for (var y = 0; y < h; y++) {
    var a = 0.0, b = 0.0;
    for (var x = 0; x < w; x++) {
      final v = pix[y * w + x];
      a += v;
      b += v * v;
      sum[(y + 1) * stride + x + 1] = sum[y * stride + x + 1] + a;
      sq[(y + 1) * stride + x + 1] = sq[y * stride + x + 1] + b;
    }
  }
  double area(Float64List t, int x, int y, int tw, int th) =>
      t[(y + th) * stride + x + tw] - t[y * stride + x + tw] - t[(y + th) * stride + x] + t[y * stride + x];
  final hits = <Map<String, dynamic>>[];
  for (final mask in navigationMasks)
    for (final scale in [.8, .9, 1.0, 1.1, 1.25]) {
      final factor = sp / shrink / 8 * scale, rows = mask.rows;
      final tw = (rows.first.length * factor).round(), th = (rows.length * factor).round();
      if (tw < 2 || th < 2 || tw > w || th > h) continue;
      final ink = <int>[];
      for (var y = 0; y < th; y++)
        for (var x = 0; x < tw; x++)
          if (rows[(y / factor).floor().clamp(0, rows.length - 1)][(x / factor).floor().clamp(
                0,
                rows.first.length - 1,
              )] ==
              '1')
            ink.add(y * w + x);
      final n = tw * th, count = ink.length;
      if (count == 0 || count == n) continue;
      final tv = count - count * count / n;
      double score(int x, int y) {
        final s = area(sum, x, y, tw, th), variance = area(sq, x, y, tw, th) - s * s / n;
        if (variance < 1) return 0;
        var dot = 0.0;
        final off = y * w + x;
        for (final k in ink) {
          dot += pix[off + k];
        }
        return (dot - count * s / n) / math.sqrt(variance * tv);
      }

      // Every offset is examined: a narrow segno must not fall between coarse samples.
      for (var y = 0; y <= h - th; y++)
        for (var x = 0; x <= w - tw; x++) {
          final centerY = y0 + (y + th / 2) * shrink;
          if (centerY < staff.minY - 6 * sp || centerY > staff.minY - .3 * sp) continue;
          final s = score(x, y);
          if (s < .40) continue;
          hits.add({
            'kind': mask.kind,
            'score': s,
            'x': (x0 + (x + tw / 2) * shrink) * sx,
            'y': (y0 + (y + th / 2) * shrink) * sy,
          });
        }
    }
  hits.sort((a, b) => (b['score'] as double).compareTo(a['score'] as double));
  final kept = <Map<String, dynamic>>[];
  for (final g in hits)
    if (kept.every((k) => (k['x'] - g['x']).abs() > 2 * sp * sx || (k['y'] - g['y']).abs() > 2 * sp * sy)) kept.add(g);
  return kept;
}

List<Map<String, dynamic>> detectVoltaLines(GrayImage image, ScanStaff staff, {double sx = 1, double sy = 1}) {
  final sp = staff.averageUnitSize;
  final left = staff.minX.floor().clamp(0, image.width), right = staff.maxX.ceil().clamp(0, image.width);
  final top = (staff.minY - 6 * sp).floor().clamp(0, image.height),
      bottom = (staff.minY - 1.5 * sp).ceil().clamp(0, image.height);
  bool ink(int x, int y) => x >= 0 && x < image.width && y >= 0 && y < image.height && image.at(x, y) < 128;
  bool hook(int x, int y) {
    var longest = 0;
    for (var dx = -1; dx <= 1; dx++) {
      var n = 0;
      while (n < 2 * sp && ink(x + dx, y + n)) {
        n++;
      }
      longest = math.max(longest, n);
    }
    return longest >= .8 * sp;
  }

  final out = <Map<String, dynamic>>[];
  for (var y = top; y < bottom; y++) {
    for (var start = left; start < right; start++) {
      if (!ink(start, y) || ink(start, y - 1) || !hook(start, y)) continue;
      if (out.any((b) => (b['x0'] / sx - start).abs() < .5 * sp && (b['y'] / sy - y).abs() < .5 * sp)) continue;
      var lineY = y, end = start;
      final trace = <int>[];
      for (var x = start; x < right; x++) {
        var next = -1;
        for (final dy in [0, -1, 1]) {
          if (ink(x, lineY + dy)) {
            next = lineY + dy;
            break;
          }
        }
        if (next < 0) break;
        lineY = next;
        trace.add(lineY);
        end = x;
        // A second ending often shares the first ending's continuous line.
        if (x - start >= 2.5 * sp && hook(x, lineY) && !hook(x - 2, lineY)) break;
      }
      if (end - start < 2.5 * sp) continue;
      final mid = (end - start) ~/ 2, midY = trace[mid];
      var thickness = 1;
      while (ink(start + mid, midY + thickness) && thickness <= sp) {
        thickness++;
      }
      var up = 1;
      while (ink(start + mid, midY - up) && up <= sp) {
        thickness++;
        up++;
      }
      if (thickness > .35 * sp) continue;
      out.add({'x0': start * sx, 'x1': end * sx, 'y': y * sy, 'hookRight': hook(end, lineY), 'label': ''});
    }
  }
  return out;
}

/// Half-open image-pixel bounds for the ink examined by [tempoNoteInk].
/// [sp] is in image pixels; [sx]/[sy] convert image pixels to page points.
/// Keep the whole OCR box: character widths do not locate '=' in proportional text.
({int x0, int y0, int x1, int y1})? tempoNoteCrop(
  GrayImage image,
  LabelBox box,
  double sp, {
  double sx = 1,
  double sy = 1,
}) {
  if (!box.text.contains('=') || box.box.isEmpty || sp <= 0 || sx <= 0 || sy <= 0) return null;
  final b = _bounds(box);
  final x0 = (b.$1 / sx - 2.3 * sp).floor().clamp(0, image.width);
  final x1 = (b.$3 / sx + .5 * sp).ceil().clamp(0, image.width);
  final y0 = (b.$2 / sy - .5 * sp).floor().clamp(0, image.height);
  final y1 = (b.$4 / sy + .5 * sp).ceil().clamp(0, image.height);
  return x1 - x0 < 3 || y1 - y0 < 3 ? null : (x0: x0, y0: y0, x1: x1, y1: y1);
}

class _TempoBlob {
  final List<int> pixels;
  final int left, top, right, bottom;
  const _TempoBlob(this.pixels, this.left, this.top, this.right, this.bottom);
  int get width => right - left + 1;
  int get height => bottom - top + 1;
  double get cx => (left + right) / 2;
  double get cy => (top + bottom) / 2;
}

/// Missing or ambiguous ink omits the note value so the meter fallback survives.
/// A dot read next to the OCR note symbol supplements the ink dot detector.
/// Debug rectangles use absolute image pixels, with half-open right/bottom bounds.
Map<String, dynamic> tempoNoteInk(GrayImage image, LabelBox box, double sp, {double sx = 1, double sy = 1}) {
  final ocrDot = parseNavigationText(box.text).bpm != null && RegExp(r'[Jj♩♪]\s*[.·]\s*=').hasMatch(box.text);
  final crop = tempoNoteCrop(image, box, sp, sx: sx, sy: sy);
  if (crop == null) return {if (ocrDot) 'tempoDotted': true};
  final w = crop.x1 - crop.x0, h = crop.y1 - crop.y0;
  final debug = <String, dynamic>{
    'crop': [crop.x0, crop.y0, crop.x1, crop.y1],
    'status': 'unknown',
    'ocrDot': ocrDot,
  };
  Map<String, dynamic> unknown(String reason) => {
    if (ocrDot) 'tempoDotted': true,
    'tempoInkDebug': debug..['status'] = reason,
  };
  final labels = Int32List(w * h);
  final blobs = <_TempoBlob>[];
  // Antialiased hairline stems may be gray; the head must still contain dark ink.
  bool ink(int x, int y) => x >= 0 && x < w && y >= 0 && y < h && image.at(crop.x0 + x, crop.y0 + y) < 192;
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      final first = y * w + x;
      if (labels[first] != 0 || !ink(x, y)) continue;
      final id = blobs.length + 1, pixels = <int>[first];
      labels[first] = id;
      var left = x, right = x, top = y, bottom = y;
      for (var i = 0; i < pixels.length; i++) {
        final px = pixels[i] % w, py = pixels[i] ~/ w;
        left = math.min(left, px);
        right = math.max(right, px);
        top = math.min(top, py);
        bottom = math.max(bottom, py);
        for (var dy = -1; dy <= 1; dy++) {
          for (var dx = -1; dx <= 1; dx++) {
            final nx = px + dx, ny = py + dy;
            if (nx < 0 || nx >= w || ny < 0 || ny >= h) continue;
            final k = ny * w + nx;
            if (labels[k] == 0 && ink(nx, ny)) {
              labels[k] = id;
              pixels.add(k);
            }
          }
        }
      }
      blobs.add(_TempoBlob(pixels, left, top, right, bottom));
    }
  }
  final b = _bounds(box);
  final estimatedEqual = (b.$1 + (b.$3 - b.$1) * box.text.indexOf('=') / box.text.length) / sx - crop.x0;
  final equals = <double>[];
  for (final a in blobs) {
    if (a.width < .3 * sp || a.width > 1.3 * sp || a.height > .28 * sp || a.width < 1.7 * a.height) continue;
    for (final c in blobs) {
      final gap = c.cy - a.cy;
      if (gap < .15 * sp || gap > .8 * sp || (a.cx - c.cx).abs() > .2 * sp) continue;
      if ((a.width - c.width).abs() > .25 * sp || c.height > .28 * sp || c.width < 1.7 * c.height) continue;
      equals.add((a.cx + c.cx) / 2);
    }
  }
  equals.sort((a, c) => (a - estimatedEqual).abs().compareTo((c - estimatedEqual).abs()));
  final equalX = equals.firstOrNull;
  debug['equalX'] = equalX == null ? null : equalX + crop.x0;
  final candidates = <({int id, int stem, int left, int top, int right, int bottom, double distance})>[];
  for (var id = 0; id < blobs.length; id++) {
    final blob = blobs[id];
    if (blob.width < .55 * sp || blob.width > 2.7 * sp || blob.height < 1.6 * sp || blob.height > 5 * sp) continue;
    var stem = -1, longest = 0;
    for (var x = blob.left; x <= blob.right; x++) {
      var run = 0;
      for (var y = blob.top; y <= blob.bottom; y++) {
        run = labels[y * w + x] == id + 1 ? run + 1 : 0;
        if (run > longest) {
          longest = run;
          stem = x;
        }
      }
    }
    if (longest < 1.6 * sp) continue;
    final rows = <(int, int, int)>[];
    for (var y = math.max(blob.top, blob.bottom - sp.round()); y <= blob.bottom; y++) {
      var left = w, right = -1;
      for (var x = blob.left; x <= blob.right; x++) {
        if (labels[y * w + x] == id + 1) {
          left = math.min(left, x);
          right = x;
        }
      }
      final width = right - left + 1;
      if (width >= .55 * sp && width <= 1.8 * sp) rows.add((y, left, right));
    }
    if (rows.isEmpty) continue;
    final top = rows.first.$1, bottom = rows.last.$1;
    final left = rows.map((r) => r.$2).reduce(math.min), right = rows.map((r) => r.$3).reduce(math.max);
    if (bottom - top + 1 < .28 * sp || rows.length < .28 * sp || stem < left + .5 * (right - left)) continue;
    if (equalX != null && (right >= equalX - .1 * sp || equalX - right > 2 * sp)) continue;
    candidates.add((
      id: id,
      stem: stem,
      left: left,
      top: top,
      right: right,
      bottom: bottom,
      distance: ((equalX ?? estimatedEqual) - right).abs(),
    ));
  }
  debug['headCandidates'] = candidates.length;
  if (candidates.isEmpty) return unknown('noReliableHead');
  candidates.sort((a, c) => a.distance.compareTo(c.distance));
  if (candidates.length > 1 && (candidates[0].distance - candidates[1].distance).abs() < .25 * sp)
    return unknown('ambiguousHead');
  final head = candidates.first;
  debug['head'] = [crop.x0 + head.left, crop.y0 + head.top, crop.x0 + head.right + 1, crop.y0 + head.bottom + 1];
  final hw = head.right - head.left + 1, hh = head.bottom - head.top + 1;
  final exterior = Uint8List(hw * hh), queue = <int>[];
  void white(int x, int y) {
    if (x < 0 || y < 0 || x >= hw || y >= hh) return;
    final k = y * hw + x;
    if (exterior[k] != 0 || ink(head.left + x, head.top + y)) return;
    exterior[k] = 1;
    queue.add(k);
  }

  for (var x = 0; x < hw; x++) {
    white(x, 0);
    white(x, hh - 1);
  }
  for (var y = 0; y < hh; y++) {
    white(0, y);
    white(hw - 1, y);
  }
  for (var i = 0; i < queue.length; i++) {
    final x = queue[i] % hw, y = queue[i] ~/ hw;
    white(x - 1, y);
    white(x + 1, y);
    white(x, y - 1);
    white(x, y + 1);
  }
  var enclosed = 0, headInk = 0, darkInk = 0;
  for (var y = 0; y < hh; y++) {
    for (var x = 0; x < hw; x++) {
      if (ink(head.left + x, head.top + y)) {
        headInk++;
        if (image.at(crop.x0 + head.left + x, crop.y0 + head.top + y) < 128) darkInk++;
      } else if (exterior[y * hw + x] == 0) {
        enclosed++;
      }
    }
  }
  final density = headInk / (hw * hh);
  final hollow = enclosed >= math.max(2, .02 * sp * sp) && enclosed / (hw * hh) >= .08;
  debug.addAll({'headDensity': density, 'darkHeadDensity': darkInk / (hw * hh), 'enclosedWhite': enclosed});
  if (darkInk / (hw * hh) < .2 || (!hollow && density < .6)) return unknown('weakHeadInterior');
  var flag = false;
  final blob = blobs[head.id];
  for (var y = blob.top; y < head.top - sp; y++) {
    var count = 0;
    for (var x = head.stem + (.3 * sp).round(); x <= math.min(blob.right, head.stem + (1.1 * sp).round()); x++) {
      if (labels[y * w + x] == head.id + 1) count++;
    }
    if (count > .4 * sp) flag = true;
  }
  final dots = <_TempoBlob>[];
  for (var i = 0; i < blobs.length; i++) {
    if (i == head.id) continue;
    final dot = blobs[i];
    if (dot.left <= head.right + .1 * sp ||
        dot.cx - head.right > sp ||
        (dot.cy - (head.top + head.bottom) / 2).abs() > .3 * sp)
      continue;
    if (dot.width < .15 * sp || dot.height < .15 * sp || dot.width > .55 * sp || dot.height > .55 * sp) continue;
    if (dot.width / dot.height < .55 || dot.width / dot.height > 1.8 || dot.pixels.length < math.max(3, .025 * sp * sp))
      continue;
    if (dot.pixels.length / (dot.width * dot.height) < .5 ||
        dot.left == 0 ||
        dot.right == w - 1 ||
        dot.top == 0 ||
        dot.bottom == h - 1)
      continue;
    dots.add(dot);
  }
  if (dots.length > 1) return unknown('ambiguousDot');
  debug['status'] = 'recognized';
  debug['dot'] = dots.isEmpty
      ? null
      : [
          crop.x0 + dots.single.left,
          crop.y0 + dots.single.top,
          crop.x0 + dots.single.right + 1,
          crop.y0 + dots.single.bottom + 1,
        ];
  return {
    'tempoNoteQuarters': hollow ? 2.0 : (flag ? .5 : 1.0),
    'tempoDotted': dots.isNotEmpty || ocrDot,
    'tempoInkDebug': debug,
  };
}

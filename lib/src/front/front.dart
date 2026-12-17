/// The front half of the scan pipeline: page image in, staffs and symbol tokens out. A port of raster.py's
/// page reading and homr 0.7.0. No Flutter, so it runs in a background isolate.
library;

import 'dart:typed_data';

import 'package:omr_native/omr_native.dart';

import '../types.dart';
import 'cv.dart';
import 'detect.dart';
import 'page.dart';
import 'staff_image.dart';
import 'vocab.dart';

/// A preprocessed page with its detected staves.
class PageStaves {
  final GrayImage image; // homr's preprocessed page, the coordinates of [staffs]
  final List<ScanStaff> staffs; // top to bottom
  final GrayImage? symbols; // Masks.symbols, in the coordinates of [image]
  final GrayImage? heads; // Masks.notehead, in the coordinates of [image]
  const PageStaves(this.image, this.staffs, [this.symbols, this.heads]);
  static final empty = PageStaves(GrayImage.blank(0, 0), const []);
}

/// A page as RGB bytes (3 per pixel), rendered at 300 dpi, segmented by [segment] (a model call on a batch of
/// patches). A page homr gives up on has no staffs. [classes] replaces the whole segmentation, for a tool that
/// caches it. [rgb] is used up: the cleaned page is written over it.
PageStaves pageStaves(
  Uint8List rgb,
  int width,
  int height,
  Uint8List Function(Float32List patches) segment, {
  GrayImage Function(GrayImage clahe)? classes,
}) {
  try {
    final p = preparePage(cleanPageInPlace(rgb, width, height), width, height);
    final m = masksOf(classes != null ? classes(p.clahe) : segmentPage(p.clahe, segment), p.clahe);
    final staffs = detectStaffs(
      predictSymbols(m.notehead, m.staff, m.clefs, m.stems),
      m.staff,
      m.notehead,
      page: m.image,
    );
    return PageStaves(m.image, staffs, m.symbols, m.notehead);
  } on PageFailed {
    return PageStaves.empty;
  } on CvError {
    return PageStaves.empty;
  }
}

/// Ink is dark, so grow it with the minimum and shrink it with the maximum.
GrayImage _closed(GrayImage image) => dilateRect(erodeRect(image, 3, 3), 3, 3);

final _speckled = Expando<bool>();

/// Whether the page's ink is broken up by a copier's dots. A filled notehead then shows paper inside and is read as a
/// hollow one (만백성: quarters read as halves on every page), so such a page is read with its ink closed.
/// Closing adds 2.6 to 5.7 % of the ink there and at most 1.0 % on the pages of nine ordinary scans.
bool speckled(GrayImage page) => _speckled[page] ??= () {
  final closed = _closed(page);
  var ink = 0, filled = 0;
  for (var i = 0; i < page.pixels.length; i++) {
    if (page.pixels[i] < 128) {
      ink++;
    } else if (page.pixels[i] >= 160 && closed.pixels[i] < 128) {
      filled++;
    }
  }
  return filled > 0.025 * ink;
}();

/// The crop the encoder reads, or null on a degenerate crop, where raster.py catches cv2.error.
Uint8List? staffCrop(int staffIndex, List<ScanStaff> staffs, GrayImage page, {bool? closeInk}) {
  try {
    final crop = prepareStaffImage(staffIndex, staffs, page);
    if (!(closeInk ?? speckled(page))) return crop;
    return _closed(GrayImage(canvasW, canvasH, crop)).pixels;
  } on CvError {
    return null;
  }
}

/// The encoder's and decoder's thread count changes their float sums: on the Mac, 3 threads flipped tokens on about
/// ten staffs of the 11 test songs, while 0 (the default, as in Python), 1, 2, 4, 5, 6, 7 and 8 matched Python exactly.
/// So the converter fixes it; nothing adaptive may change it.
class StaffModels implements StaffReader {
  final OxSession encoder, decoder;
  final TokenVocab vocab;
  StaffModels(this.encoder, this.decoder, [this.vocab = vocab396]);

  /// The same normalization as ox_read_staff, with a reusable encoding for measure beams.
  Float32List encodeCrop(Uint8List crop) {
    final image = Float32List(crop.length);
    for (var i = 0; i < crop.length; i++) {
      image[i] = (crop[i] / 255 - 0.7931) / 0.1738;
    }
    return encoder.encode(image);
  }

  /// Tokens and lift evidence from a 1280×256 crop.
  List<StaffSymbol> readCrop(Uint8List crop) {
    final logits = <Float32List>[];
    return symbolsOf(
      decoder.decode(encodeCrop(crop), liftLogits: logits),
      vocab: vocab,
      liftLogits: logits,
    );
  }

  @override
  List<StaffSymbol> read(int staffIndex, List<ScanStaff> staffs, GrayImage page) {
    final crop = staffCrop(staffIndex, staffs, page);
    return crop == null ? const [] : readCrop(crop);
  }
}

/// The decoder's six ints per symbol in homr's spelling, without the symbols homr drops.
List<StaffSymbol> symbolsOf(List<Int32List> decoded, {TokenVocab vocab = vocab396, List<Float32List>? liftLogits}) {
  final hidden = [
    for (final s in decoded)
      vocab.position[s[3]].startsWith('lower') ||
          vocab.rhythm[s[0]].startsWith('dynamic') ||
          vocab.rhythm[s[0]] == 'clef_TAB5',
  ];
  for (var i = 0; i < decoded.length; i++) {
    if (!vocab.rhythm[decoded[i][0]].startsWith('dynamic')) continue;
    var previous = i - 1;
    while (previous >= 0 && hidden[previous]) previous--;
    if (previous >= 0 && vocab.rhythm[decoded[previous][0]] == 'chord') {
      hidden[previous] = true;
    } else if (i + 1 < decoded.length && vocab.rhythm[decoded[i + 1][0]] == 'chord') {
      hidden[i + 1] = true;
    }
  }
  final result = <StaffSymbol>[];
  var pending = <List<int>>[];
  for (var i = 0; i < decoded.length; i++) {
    final s = decoded[i];
    pending.add(s.toList());
    if (hidden[i]) continue;
    result.add(
      StaffSymbol(
        vocab.rhythm[s[0]],
        vocab.pitch[s[1]],
        vocab.lift[s[2]],
        vocab.position[s[3]],
        vocab.slur[s[5]],
        decoderSymbols: pending,
        liftLogits: liftLogits?[i],
        articulation: vocab.articulation[s[4]],
      ),
    );
    pending = [];
  }
  return result;
}

/// Reads pages with opened models. Open [segnet] with `compute: 1` to match raster.py, which runs it on CoreML.
class OmrFront extends StaffModels {
  final OxSession segnet;
  OmrFront(this.segnet, OxSession encoder, OxSession decoder, [TokenVocab vocab = vocab396])
    : super(encoder, decoder, vocab);

  /// A page as RGB bytes (3 per pixel), rendered at 300 dpi. A page homr gives up on has no staffs.
  /// [segment] replaces the model call, for a test or tool that caches its masks.
  PageReading readPage(Uint8List rgb, int width, int height, {GrayImage Function(GrayImage clahe)? segment}) {
    final p = pageStaves(Uint8List.fromList(rgb), width, height, segnet.segment, classes: segment);
    return PageReading(p.image, p.staffs, [for (var k = 0; k < p.staffs.length; k++) read(k, p.staffs, p.image)]);
  }
}

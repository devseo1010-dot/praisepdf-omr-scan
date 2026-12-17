/// Notes on one stem have one length, and their printed heads tell which when the reader gave them two.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../front/cv.dart' show dilateRect, erodeRect;
import '../types.dart';
import 'notation.dart';
import 'page_layout.dart';

/// Whether one chord holds notes of different lengths: two voices, or one filled head read as a hollow one.
bool mixedChord(List<Ev> events) {
  for (var i = 1; i + 1 < events.length; i++) {
    final a = events[i - 1], b = events[i + 1];
    if (events[i].isChord && a.pitch != null && b.pitch != null && a.dur != b.dur) return true;
  }
  return false;
}

/// [events] with each chord read as a short note over one twice as long (a filled head and a hollow one) given one
/// length, when the page shows both heads on one stem (만백성 m027: a dotted quarter chord read as a dotted quarter
/// over a dotted half). Two voices keep their lengths: their stems point away from each other. [columns] holds the
/// notehead columns of the measure in image x; they must pair up with the chords. Returns null when nothing changes.
List<Ev>? oneLengthPerStem(
  List<Ev> events,
  List<double> columns,
  ScanStaff staff,
  String clef,
  int line,
  GrayImage page,
  Binary binary,
) {
  final chords = <List<int>>[];
  for (var i = 0; i < events.length; i++) {
    if (events[i].pitch == null || events[i].dur <= 0) continue;
    if (i > 0 && events[i - 1].isChord && chords.isNotEmpty) {
      chords.last.add(i);
    } else {
      chords.add([i]);
    }
  }
  if (chords.length != columns.length) return null;
  final reference = clefStep[clef];
  if (reference == null) return null;
  List<Ev>? out;
  for (var c = 0; c < chords.length; c++) {
    final notes = chords[c];
    final lengths = {for (final i in notes) events[i].dur};
    if (lengths.length != 2 || notes.any((i) => events[i].writtenStep == null)) continue;
    final short = lengths.reduce(math.min), long = lengths.reduce(math.max);
    if (long != 2 * short || long < 960 || short < 480) continue;
    final x = columns[c], lines = staff.getAt(x)?.y;
    if (lines == null) continue;
    final u = (lines.last - lines.first) / 4;
    final ys = {for (final i in notes) i: lines[5 - line] - (events[i].writtenStep! - reference) * u / 2};
    final top = ys.values.reduce(math.min), bottom = ys.values.reduce(math.max);
    if (!_joined(binary, x, top, bottom, u)) continue;
    final inks = {for (final MapEntry(:key, :value) in ys.entries) key: _filled(page, x, value, u)};
    final ink = inks.values.toList();
    // Heads that differ or are half filled belong to two voices, however close their stems (한사람 m048: a quarter under
    // a half chord).
    final filled =
        ink.every((v) => v >= 0.85) ||
        // A copier's dots leave the head read right half filled; the one read as hollow is solid all the same.
        ink.every((v) => v >= 0.6) && notes.every((i) => events[i].dur == short || inks[i]! >= 0.98);
    if (!filled && !ink.every((v) => v <= 0.45)) continue;
    out ??= [...events];
    for (final i in notes) {
      out[i] = events[i].withDur(filled ? short : long);
    }
  }
  return out;
}

/// The written step on the line a clef names.
const clefStep = {'G': 32, 'F': 24, 'C': 28};

/// The share of ink inside the head of the note written at [step], whose column stands at image [x]; null when the
/// staff or the clef does not say where that is.
double? headInk(GrayImage page, ScanStaff staff, String clef, int line, double x, int? step, {bool closed = true}) {
  final reference = clefStep[clef], lines = staff.getAt(x)?.y;
  if (reference == null || lines == null || step == null) return null;
  final u = (lines.last - lines.first) / 4, y = lines[5 - line] - (step - reference) * u / 2;
  return closed ? _filled(page, x, y, u) : _solid(page, x, y, u);
}

/// The share of ink in the tilted middle of the head at ([x], [y]), as printed: a fat scan leaves a half note two thin
/// slits beside the ledger line (놀라운 사랑 m018), which closing the dots would fill.
double _solid(GrayImage page, double x, double y, double u) {
  var on = 0, all = 0;
  final r = (0.6 * u).ceil(), cos = math.cos(0.45), sin = math.sin(0.45);
  for (var j = -r; j <= r; j++) {
    for (var i = -r; i <= r; i++) {
      final along = (i * cos - j * sin) / (0.45 * u), across = (i * sin + j * cos) / (0.32 * u);
      final px = x.round() + i, py = y.round() + j;
      if (along * along + across * across > 1 || px < 0 || py < 0 || px >= page.width || py >= page.height) continue;
      all++;
      if (page.pixels[py * page.width + px] < 128) on++;
    }
  }
  return all == 0 ? 0 : on / all;
}

/// Whether one vertical stroke runs from the head at [top] to the one at [bottom] beside the heads' centre [x].
bool _joined(Binary binary, double x, double top, double bottom, double u) {
  final y0 = (top + 0.4 * u).round(), y1 = (bottom - 0.4 * u).round();
  if (y1 - y0 < 0.5 * u) return false;
  for (final side in const [-1, 1]) {
    for (var c = (x + side * 0.35 * u).round(); (c - x).abs() <= 1.1 * u; c += side) {
      if (c < 1 || c + 1 >= binary.w) break;
      var on = 0;
      for (var y = y0; y <= y1; y++) {
        if (y < 0 || y >= binary.h) continue;
        final o = y * binary.w + c;
        if (binary.px[o] + binary.px[o - 1] + binary.px[o + 1] > 0) on++;
      }
      if (on >= 0.95 * (y1 - y0 + 1)) return true;
    }
  }
  return false;
}

/// The share of ink in the middle of the head at ([x], [y]), with a copier's dots closed.
double _filled(GrayImage page, double x, double y, double u) {
  final r = (1.2 * u).ceil(), x0 = x.round() - r, y0 = y.round() - r, n = 2 * r + 1;
  final crop = Uint8List(n * n)..fillRange(0, n * n, 255);
  for (var j = 0; j < n; j++) {
    for (var i = 0; i < n; i++) {
      final px = x0 + i, py = y0 + j;
      if (px >= 0 && py >= 0 && px < page.width && py < page.height)
        crop[j * n + i] = page.pixels[py * page.width + px];
    }
  }
  final closed = dilateRect(erodeRect(GrayImage(n, n, crop), 3, 3), 3, 3).pixels;
  var on = 0, all = 0;
  for (var j = 0; j < n; j++) {
    for (var i = 0; i < n; i++) {
      final dx = (i - r) / (0.4 * u), dy = (j - r) / (0.3 * u);
      if (dx * dx + dy * dy > 1) continue;
      all++;
      if (closed[j * n + i] < 128) on++;
    }
  }
  return all == 0 ? 0 : on / all;
}

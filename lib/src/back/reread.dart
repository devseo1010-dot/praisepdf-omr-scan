/// Reading one garbled measure again.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../types.dart';
import '../front/detect.dart' show extendEarlyStaffs;
import 'page_layout.dart';
import 'notation.dart';
import '../front/vocab.dart';
import 'py_num.dart';

/// The symbols of a staff read again with only measure x0..x1 and the clef/key left on it. [key] is the staff's key
/// in sharps (above 0) or flats, which says how wide the clef and key are.
abstract class MeasureRereader {
  List<StaffSymbol> read(
    int page,
    int staffIndex,
    List<ScanStaff> staffs,
    GrayImage image,
    double x0,
    double x1, {
    int? key,
  });
}

/// Python index semantics for the blanking below: negative counts from the end, too far raises.
void _set(GrayImage img, int y, int x, int v) {
  final ny = y < 0 ? y + img.height : y, nx = x < 0 ? x + img.width : x;
  if (ny < 0 || ny >= img.height || nx < 0 || nx >= img.width) throw RangeError('pixel $x,$y outside the page');
  img.pixels[ny * img.width + nx] = v;
}

/// raster.py's blanking: the staff white except the clef/key and the measure, with bare staff
/// lines drawn across what was blanked. The clef and key keep [head] pixels, seven staff units by default.
GrayImage blankForReread(ScanStaff staff, GrayImage image, double x0, double x1, {double? head}) {
  final st = BackStaff(staff, 0);
  final u = st.unit;
  final img = GrayImage(image.width, image.height, Uint8List.fromList(image.pixels));
  final top = (st.minY - 4 * u).toInt();
  final (y0, y1) = pySlice(top < 0 ? 0 : top, (st.maxY + 4 * u).toInt(), image.height);
  for (final (xa, xb) in [
    ((st.minX + (head ?? 7 * u)).toInt(), x0.toInt() - 2),
    (x1.toInt() + 3, st.maxX.toInt() + 1),
  ]) {
    if (xb <= xa) continue;
    final (c, d) = pySlice(xa, xb, image.width);
    if (d > c) {
      for (var y = y0; y < y1; y++) {
        img.pixels.fillRange(y * image.width + c, y * image.width + d, 255);
      }
    }
    for (var x = xa; x < xb; x++) {
      final p = staff.getAt(x.toDouble());
      if (p != null) {
        for (final yy in p.y) {
          _set(img, pyRound(yy), x, 0);
        }
      }
    }
  }
  return img;
}

/// The device's rereader: blanks the page and calls the models, remembering each measure's
/// reading as raster.py's cache does. A [reader] that cannot read a degenerate crop returns [].
class BlankingRereader implements MeasureRereader {
  final StaffReader reader;
  final _memo = <String, List<StaffSymbol>>{};
  BlankingRereader(this.reader);

  @override
  List<StaffSymbol> read(
    int page,
    int staffIndex,
    List<ScanStaff> staffs,
    GrayImage image,
    double x0,
    double x1, {
    int? key,
  }) => _memo['$page:$staffIndex:${x0.toInt()}:${x1.toInt()}'] ??= reader.read(
    staffIndex,
    staffs,
    measureAlone(staffs[staffIndex], image, x0, x1, key),
  );
}

/// [image] with nothing of [staff] left but its clef, its key signature of [key] accidentals and [x0]–[x1].
GrayImage measureAlone(ScanStaff staff, GrayImage image, double x0, double x1, int? key) =>
    blankForReread(staff, image, x0, x1, head: key == null ? null : _headWidth(staff, key));

/// How much of a staff its clef and a signature of [key] accidentals take. Seven staff units hold three accidentals: a
/// wider key cut short is read as a smaller one, and a first note left standing beside the clef is read into the
/// measure (내 주는 강한 성이요 m009 took the chord of m008).
double _headWidth(ScanStaff staff, int key) {
  final st = BackStaff(staff, 0), u = st.unit, marks = key.abs();
  final least = (3.3 + marks) * u;
  var width = math.max(7, 4 + marks) * u;
  for (final (x, _) in staff.noteHeads) {
    final note = x - st.minX - 0.9 * u;
    if (note < least || note >= width) continue;
    // An accidental may stand before the note.
    width = math.max(least, math.min(width, note - 1.3 * u));
  }
  return width;
}

/// [reading] with each staff that stopped short of its system ([extendEarlyStaffs]) run on to the end, and
/// only the new part read: [reader] reads the staff again blanked from the barline before its old end on, and
/// that reading replaces the measures from there. Measures before that barline keep their first reading. The
/// clef and key keep seven of the system's staff units, so a small-print staff keeps its whole key. A staff
/// whose readings do not line up with the system's barlines stays as it was.
PageReading extendStaffEnds(PageReading reading, StaffReader reader) {
  final extended = extendEarlyStaffs(reading.staffs, reading.image);
  final changed = [
    for (var i = 0; i < extended.length; i++)
      if (!identical(extended[i], reading.staffs[i])) i,
  ];
  if (changed.isEmpty) return reading;
  final systems = layout([
    for (var i = 0; i < extended.length; i++) BackStaff(extended[i], i),
  ], Binary.of(reading.image));
  final staffs = [...reading.staffs];
  final symbols = [...reading.symbols];
  for (final i in changed) {
    final system = systems.where((s) => s.staves.any((st) => st.index == i)).firstOrNull;
    if (system == null) continue;
    final bars = system.bars;
    final first = reading.staffs[i];
    final before = bars.where((x) => x < first.maxX).length;
    if (before >= bars.length) continue;
    final x0 = before == 0 ? system.left : bars[before - 1];
    final head = 7 * npMedian([for (final s in system.staves) s.unit]);
    final end = first.maxX + 2 * first.averageUnitSize;
    final spliced = _spliceEnd(
      reading.symbols[i],
      before,
      bars.length - before,
      reader.read(i, extended, blankForReread(extended[i], reading.image, x0, extended[i].maxX, head: head)),
      readPastBar: first.noteHeads.any((h) => h.$1 > x0 && h.$1 < end),
    );
    if (spliced == null) continue;
    staffs[i] = extended[i];
    symbols[i] = spliced;
  }
  return PageReading(reading.image, staffs, symbols);
}

bool _opening(String rhythm) =>
    rhythm.startsWith('clef') ||
    rhythm.startsWith('keySignature') ||
    rhythm.startsWith('timeSignature') ||
    isMeasureBarline(rhythm);

bool _sounding(List<StaffSymbol> measure) =>
    measure.any((s) => s.rhythm.startsWith('note') || s.rhythm.startsWith('rest'));

/// [first] (read up to a staff end inside measure [before]) up to the barline at that measure's start, then the
/// [added] measures [reread] has from there. [first] lines up when it has the [before] measures and the cut-off
/// one, or, when no notehead lies between that barline and where the first crop ended ([readPastBar] false), at
/// most [before] measures: measures merged by a lost barline stay merged, and the ones they leave missing
/// before the barline stay empty, as before. [reread] opens with the clef and key and may read the blanked
/// stretch before the barline as one measure, which is dropped. The spliced symbols carry no decoder symbols,
/// so a measure beam never teacher-forces a prefix read from two crops.
List<StaffSymbol>? _spliceEnd(
  List<StaffSymbol> first,
  int before,
  int added,
  List<StaffSymbol> reread, {
  required bool readPastBar,
}) {
  final ranges = measureRanges(first);
  final int keep;
  if (ranges.length == before + 1) {
    keep = before;
  } else if (ranges.length <= before && !readPastBar) {
    keep = ranges.length;
  } else {
    return null;
  }
  final int cut;
  if (keep == 0) {
    cut = first.indexWhere((s) => !_opening(s.rhythm));
    if (cut < 0) return null;
  } else {
    cut = ranges[keep - 1].$2;
    if (cut >= first.length || !isMeasureBarline(first[cut].rhythm)) return null;
  }
  final opened = reread.indexWhere((s) => !_opening(s.rhythm));
  if (opened < 0) return null;
  var tail = reread.sublist(opened);
  var tailRanges = measureRanges(tail);
  final blanked = tailRanges.length - added;
  if (blanked != 0 && blanked != 1) return null;
  if (blanked == 1) {
    tail = tail.sublist(tailRanges.first.$2 + 1);
    tailRanges = measureRanges(tail);
  }
  if (tailRanges.length != added || !tailRanges.every((r) => _sounding(tail.sublist(r.$1, r.$2)))) return null;
  StaffSymbol bare(StaffSymbol s) => StaffSymbol(
    s.rhythm,
    s.pitch,
    s.lift,
    s.position,
    s.slur,
    liftLogits: s.liftLogits,
    articulation: s.articulation,
  );
  final barline = keep > 0 ? bare(first[cut]) : const StaffSymbol('barline', '.', '.', '.', '.');
  return [
    ...first.sublist(0, cut),
    if (keep > 0) barline,
    for (var k = keep; k < before; k++) barline,
    ...tail.map(bare),
  ];
}

/// Reads a whole staff again from a slightly moved or scaled copy of its crop, so a misread that depends on
/// exact pixel positions can come out differently. [variant] is 0 until [count] - 1; each is a fixed transform.
abstract class VariantReader {
  static const count = 4;
  List<StaffSymbol> readVariant(int pageIndex, int staffIndex, List<ScanStaff> staffs, GrayImage page, int variant);
}

/// Variant [variant] of a 1280×256 staff crop: 0/1 down or up 2 pixels, 2/3 scaled to 95% or 105% about its
/// left middle (white where nothing maps).
Uint8List cropVariant(Uint8List crop, int variant) {
  const w = 1280, h = 256;
  final out = Uint8List(w * h)..fillRange(0, w * h, 255);
  if (variant < 2) {
    final dy = variant == 0 ? 2 : -2;
    for (var y = 0; y < h; y++) {
      final sy = y - dy;
      if (sy < 0 || sy >= h) continue;
      out.setRange(y * w, (y + 1) * w, crop, sy * w);
    }
    return out;
  }
  final s = variant == 2 ? 0.95 : 1.05;
  for (var y = 0; y < h; y++) {
    final fy = (y - h / 2) / s + h / 2;
    final y0 = fy.floor();
    final ay = fy - y0;
    if (y0 < 0 || y0 + 1 >= h) continue;
    for (var x = 0; x < w; x++) {
      final fx = x / s;
      final x0 = fx.floor();
      final ax = fx - x0;
      if (x0 + 1 >= w) continue;
      final a = crop[y0 * w + x0],
          b = crop[y0 * w + x0 + 1],
          c = crop[(y0 + 1) * w + x0],
          d = crop[(y0 + 1) * w + x0 + 1];
      out[y * w + x] = ((a * (1 - ax) + b * ax) * (1 - ay) + (c * (1 - ax) + d * ax) * ay).round();
    }
  }
  return out;
}

/// A staff read with more or fewer measures than its system has, read again so that each stands under its own barlines:
/// a lost barline otherwise moves every later measure of the staff (한사람 m085). [lengths] are the ticks of the
/// system's measures. One of the [variants] of the whole staff with the right count is taken, the one with most
/// measures adding up; without one, every measure is read by itself ([alone]). [keys] are the system's key signatures,
/// which a reading of one staff can lose.
ParsedStaff realignStaff(
  ParsedStaff staff,
  List<int> lengths,
  List<int?> keys,
  Iterable<ParsedStaff> variants,
  ParsedStaff Function(int measure) alone,
) {
  int? keyOf(int measure, ParsedStaff read, int at) =>
      (measure < keys.length ? keys[measure] : null) ?? read.keyAt(at) ?? staff.key;
  int fit(ParsedStaff s) => [
    for (final (i, m) in s.measures.indexed)
      if (measureTotal(m) == lengths[i]) i,
  ].length;
  ParsedStaff? best;
  for (final v in variants) {
    if (v.measures.length != lengths.length) continue;
    if (best == null || fit(v) > fit(best)) best = v;
    if (fit(best) == lengths.length) break;
  }
  if (best != null && 2 * fit(best) >= lengths.length) {
    return ParsedStaff(
      best.measures,
      best.clef,
      best.key,
      [for (var i = 0; i < lengths.length; i++) keyOf(i, best, i)],
      const {},
      best.closingBarlines,
      best.openingRepeats,
      best.measureClefs,
    );
  }
  int notes(List<Ev> m) => m.where((e) => e.pitch != null).length;
  final reads = [for (var i = 0; i < lengths.length; i++) alone(i)];
  return ParsedStaff(
    [
      for (final (i, length) in lengths.indexed)
        reads[i].measures.fold<List<Ev>>(const [], (a, b) {
          if (notes(a) == 0 || notes(b) == 0) return notes(b) > 0 || a.isEmpty ? b : a;
          return (measureTotal(b) == length) && measureTotal(a) != length ? b : a;
        }),
    ],
    staff.clef,
    staff.key,
    [for (final (i, read) in reads.indexed) keyOf(i, read, 0)],
    const {},
    const [],
    const {},
    [for (final read in reads) read.staffClef],
  );
}

/// Constrained reading from the original crop, after teacher forcing the exact opening prefix.
abstract class MeasureBeam {
  List<StaffSymbol>? decodeMeasure(int pageIndex, int staffIndex, List<StaffSymbol> prefix, int targetTicks);
}

/// Retry an overfull bar with a half note. Transfer quarter durations only when the reread
/// preserves every group and written pitch and the result fits without adjusting any onsets.
List<Ev>? retryStippledMeasure(List<Ev> first, int total, int length, List<Ev>? Function() readClosed) {
  const half = 960, quarter = 480;
  if (total <= length || !first.any((e) => e.pitch != null && e.dur == half)) return null;
  final alternate = readClosed();
  if (alternate == null || alternate.length != first.length) return null;
  final repaired = <Ev>[];
  for (var i = 0; i < first.length; i++) {
    final a = first[i], b = alternate[i];
    if (a.isChord != b.isChord || (a.pitch == null) != (b.pitch == null) || a.writtenStep != b.writtenStep) return null;
    if (a.dur == b.dur) {
      repaired.add(a);
    } else if (a.pitch != null && a.dur == half && b.dur == quarter) {
      repaired.add(a.withDur(quarter));
    } else {
      return null;
    }
  }
  final (notes, ticks, _) = eventsToNotes(repaired);
  return ticks == length && notes.every((n) => n.start + n.duration <= length) ? repaired : null;
}

/// The default model's duration table, also used by the 396 regression tests.
final measureTicks = vocab396.measureTicks;

/// Original symbol ranges, excluding closing barlines and the empty tail after the last one.
List<(int, int)> measureRanges(List<StaffSymbol> symbols) {
  final result = <(int, int)>[];
  var start = 0;
  for (var i = 0; i < symbols.length; i++) {
    if (isMeasureBarline(symbols[i].rhythm)) {
      result.add((start, i));
      start = i + 1;
    }
  }
  if (symbols.skip(start).any((s) => s.rhythm.startsWith('note') || s.rhythm.startsWith('rest'))) {
    result.add((start, symbols.length));
  }
  return result;
}

/// Raw prefix through the opening barline; the first bar keeps only its introductory tokens.
List<StaffSymbol> measurePrefix(List<StaffSymbol> symbols, List<(int, int)> ranges, int measure) {
  var end = ranges[measure].$1;
  if (measure == 0) {
    end = ranges[0].$2;
    for (var i = 0; i < end; i++) {
      final r = symbols[i].rhythm;
      if (r.startsWith('note') || r.startsWith('rest') || r == 'chord') {
        end = i;
        break;
      }
    }
  }
  return symbols.sublist(0, end);
}

/// Guards for measured beam regressions. The overlap/triplet repair gets first refusal.
bool canBeamMeasure(List<Ev> events, int target, List<int> staffTotals, int groupCount, int barCount) {
  final total = measureTotal(events);
  if (groupCount != barCount || target <= 0 || total == target || events.isEmpty) return false;
  if (events.length == 1 && events.single.pitch == null && events.single.dur == 1920) return false;
  if (staffTotals.isNotEmpty && staffTotals.every((t) => t == staffTotals.first) && staffTotals.first < target)
    return false;
  if (total > target && eventsToNotes(events, target).$2 == target) return false;
  return true;
}

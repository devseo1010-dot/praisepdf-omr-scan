/// raster.py's page geometry: barlines, systems, braces and the 8 under a tenor clef.
library;

import 'dart:typed_data';

import '../types.dart';
import 'cv_lite.dart';
import 'py_num.dart';

/// `(gray < 215)` as a 0/1 mask.
class Binary {
  final int w, h;
  final Uint8List px;
  Binary(this.w, this.h, this.px);
  factory Binary.of(GrayImage image) {
    final src = image.pixels;
    final out = Uint8List(src.length);
    for (var i = 0; i < src.length; i++) {
      out[i] = src[i] < 215 ? 1 : 0;
    }
    return Binary(image.width, image.height, out);
  }

  /// `binary[y0:y1, x0:x1]`. Empty when the slice is empty.
  ({int w, int h, Uint8List px}) crop(int y0, int y1, int x0, int x1) {
    final (a, b) = pySlice(y0, y1, h);
    final (c, d) = pySlice(x0, x1, w);
    final ch = b > a ? b - a : 0, cw = d > c ? d - c : 0;
    final out = Uint8List(cw * ch);
    for (var y = 0; y < ch; y++) {
      out.setRange(y * cw, (y + 1) * cw, px, (a + y) * w + c);
    }
    return (w: cw, h: ch, px: out);
  }
}

/// One staff with its measurements exact to homr's (see [unit]) and its index in the page's list.
class BackStaff {
  final ScanStaff staff;
  final int index;
  final double unit, minY, maxY, minX, maxX;
  BackStaff(this.staff, this.index)
    : unit = staffUnit(staff),
      minY = staff.minY,
      maxY = staff.maxY,
      minX = staff.minX,
      maxX = staff.maxX;
}

/// homr's `average_unit_size`: the median over the grid of `np.mean(np.diff(y))`. Not
/// [ScanStaff.averageUnitSize], whose (last - first) / 4 can differ in the last bit.
double staffUnit(ScanStaff staff) => npMedian([
  for (final p in staff.grid) npMean([for (var i = 0; i + 1 < p.y.length; i++) p.y[i + 1] - p.y[i]]),
]);

class StaffBar {
  final double x, up, down;
  const StaffBar(this.x, this.up, this.down);
}

/// Thin vertical strokes covering the staff from top line to bottom line, with how far they reach
/// above and below, in staff units.
List<StaffBar> staffBars(BackStaff st, Binary binary) {
  final unit = st.unit;
  final runs = <List<(int, int, int)>>[];
  for (var x = st.minX.toInt(); x <= st.maxX.toInt(); x++) {
    final p = st.staff.getAt(x.toDouble());
    if (p == null) continue;
    if (x >= binary.w || x < -binary.w) throw RangeError('staff column $x outside the page');
    final col = x < 0 ? x + binary.w : x;
    final top = pyRound(p.y.first), bot = pyRound(p.y.last);
    final (a, b) = pySlice(top, bot + 1, binary.h);
    if (b <= a) continue;
    var on = 0;
    for (var y = a; y < b; y++) {
      on += binary.px[y * binary.w + col];
    }
    if (on / (b - a) > 0.92) {
      if (runs.isNotEmpty && x - runs.last.last.$1 <= 1) {
        runs.last.add((x, top, bot));
      } else {
        runs.add([(x, top, bot)]);
      }
    }
  }
  final out = <StaffBar>[];
  for (final run in runs) {
    final first = run.first.$1, last = run.last.$1;
    if (last - first + 1 > 0.8 * unit) continue; // note heads, beams, clefs
    final (x, top, bot) = run[run.length ~/ 2];
    final x0 = first < 0 ? 0 : first;
    double reach(int y, int step) {
      var n = 0;
      while (0 <= y && y < binary.h) {
        var any = false;
        for (var c = x0; c <= last && !any; c++) {
          any = binary.px[y * binary.w + c] > 0;
        }
        if (!any) break;
        y += step;
        n++;
      }
      return n / unit;
    }

    out.add(StaffBar(x.toDouble(), reach(top - 1, -1), reach(bot + 1, 1)));
  }
  return out;
}

/// A barline stops at the staff (or runs on to the neighbouring staff); a stem pokes out at most
/// about 4 spaces, and a scanned barline can break before the next staff.
bool isBarline(double up, double down, double gapUp, double gapDown) {
  double lim(double gap) => gap - 0.5 < 5.5 ? gap - 0.5 : 5.5;
  return (up < 0.7 || up >= lim(gapUp)) && (down < 0.7 || down >= lim(gapDown));
}

double _min(double a, double b) => b < a ? b : a;
double _max(double a, double b) => b > a ? b : a;

/// True when a vertical line at the system's left edge runs through the gap from staff a down to
/// staff b: the line every system starts with. A copier's dark edge can start the staves up to three units left of it
/// (주님 기뻐하시리 m032).
bool connected(BackStaff a, BackStaff b, Binary binary) {
  final u = (a.unit + b.unit) / 2;
  final y0 = a.maxY.toInt() + 1, y1 = b.minY.toInt();
  if (y1 <= y0) return true;
  final x0v = (_min(a.minX, b.minX) - 1.0 * u).toInt();
  final cols = binary.crop(y0, y1, x0v < 0 ? 0 : x0v, (_max(a.minX, b.minX) + 3.0 * u).toInt());
  if (cols.px.isEmpty) return false;
  var best = 0;
  for (var x = 0; x < cols.w; x++) {
    var on = 0;
    for (var y = 0; y < cols.h; y++) {
      on += cols.px[y * cols.w + x];
    }
    if (on > best) best = on;
  }
  return best / cols.h > 0.85;
}

double _coverage(Binary binary, int x, int top, int bottom) {
  if (x < 0 || x >= binary.w || bottom <= top) return 0;
  var on = 0;
  for (var y = top < 0 ? 0 : top; y < bottom && y < binary.h; y++) {
    on += binary.px[y * binary.w + x];
  }
  return on / (bottom - top);
}

/// The left x of the barline that opens the system at staves a and b: a column run inked from a's
/// top line to b's bottom line with both staves' lines running on to its right. A brace is just as
/// tall, but blank paper follows it. Null when no such run lies within a few units of [edgeX].
int? systemBarline(BackStaff a, BackStaff b, Binary binary, double edgeX, double u) {
  final top = a.minY.toInt(), bottom = b.maxY.toInt();
  final lines = [...a.staff.grid.first.y, ...b.staff.grid.first.y];
  bool staffLinesAt(int x) {
    if (x < 0 || x >= binary.w) return false;
    var on = 0;
    for (final line in lines) {
      final y = line.round();
      if ([y - 1, y, y + 1].any((r) => r >= 0 && r < binary.h && binary.px[r * binary.w + x] != 0)) on++;
    }
    return on >= lines.length - 1;
  }

  final end = (edgeX + 3 * u).toInt();
  for (var x = (edgeX - 2 * u).toInt(); x < end; x++) {
    if (_coverage(binary, x, top, bottom) <= 0.85) continue;
    final start = x;
    while (x < end && _coverage(binary, x, top, bottom) > 0.85) {
      x++;
    }
    final after = x + (0.75 * u).round();
    if (staffLinesAt(after) && staffLinesAt(after + (0.5 * u).round())) return start;
  }
  return null;
}

/// True when a brace joins staves a and b: a tall thin stroke left of them that bends, so its left
/// edge wanders along its height. A choir bracket is a straight bar. With [smooth] the bend must
/// also be gradual (raster.py does not check this).
bool braced(BackStaff a, BackStaff b, Binary binary, {bool smooth = false}) =>
    _brace(a, b, binary, smooth: smooth) != _Brace.none;

enum _Brace {
  none,

  /// The bending stroke runs on past the two staves, so it may be another system's bracket
  /// closed onto a brace: [pianoStaves] trusts it only when no neighboring pair has a brace.
  runsOn,
  clean,
}

_Brace _brace(BackStaff a, BackStaff b, Binary binary, {bool smooth = false}) {
  final u = (a.unit + b.unit) / 2;
  final y0 = (a.minY - u).toInt(), y1 = (b.maxY + u).toInt();
  final edgeX = _min(a.minX, b.minX); // piano staves can start right of the choir's
  final x0 = (edgeX - 4 * u).toInt();
  var x1 = (edgeX - 0.15 * u).toInt();
  final bar = smooth ? systemBarline(a, b, binary, edgeX, u) : null;
  if (smooth) {
    // A staff's left end is found on a coarse grid and can land a unit or more off, cutting the
    // brace's bend off or missing it: end the band at the system's own barline when it can be seen.
    final top = (a.minY < 0 ? 0 : a.minY).toInt(), bottom = b.maxY.toInt();
    if (bar != null) {
      // Short of the barline's soft edge.
      x1 = bar - (0.15 * u < 2 ? 2 : (0.15 * u).round());
    } else {
      // No barline: carry the band right while the column is still part of a tall stroke.
      final limit = (edgeX + u).toInt();
      while (x1 < limit && _coverage(binary, x1, top, bottom) > 0.1) {
        x1++;
      }
    }
  }
  final crop = binary.crop(y0 < 0 ? 0 : y0, y1, x0 < 0 ? 0 : x0, x1 < 1 ? 1 : x1);
  if (crop.px.isEmpty) throw StateError('braced: empty band (cv2 raises here)');
  // A scanned brace thins out at its tips and middle: close vertical gaps first.
  final k = (2 * u).toInt();
  final band = closeVertical(crop.px, crop.w, crop.h, k < 3 ? 3 : k);
  final (:labels, :components) = connectedComponents(band, crop.w, crop.h);
  // The bend must be smooth: a straight bracket joined by the foot of a thin sub-bracket also has
  // a left edge that moves, but in one step.
  final step = !smooth ? double.infinity : (0.15 * u < 2 ? 2.0 : 0.15 * u);
  var found = _Brace.none;
  for (final c in components) {
    if (c.h < 0.8 * (b.maxY - a.minY) || c.w > 2 * u) continue;
    // A brace for these two staves ends within them; a stroke running on out of the band may be a
    // choir bracket closed onto the brace of the staves below.
    var kind = _Brace.clean;
    if (smooth && bar != null) {
      final left = (x0 < 0 ? 0 : x0) + c.x, right = left + c.w;
      final top = y0 < 0 ? 0 : y0;
      bool runsOn(int from, int step) {
        // Inked at every row of the unit beyond the band, within the stroke's columns.
        for (var k = 1; k <= u; k++) {
          final y = from + step * k;
          if (y < 0 || y >= binary.h) return false;
          var any = false;
          for (var x = left; x < right && !any; x++) {
            any = binary.px[y * binary.w + x] != 0;
          }
          if (!any) return false;
        }
        return true;
      }

      if ((c.y == 0 && runsOn(top, -1)) || (c.y + c.h == crop.h && runsOn(top + crop.h - 1, 1))) kind = _Brace.runsOn;
    }
    bool bends() {
      final rows = (0.85 * c.h).toInt() - (0.15 * c.h).toInt();
      int? lo, hi, last;
      var length = 0;
      for (var r = (0.15 * c.h).toInt(); r < (0.85 * c.h).toInt(); r++) {
        for (var x = 0; x < c.w; x++) {
          if (labels[(c.y + r) * crop.w + c.x + x] == c.label) {
            if (last != null && (x - last).abs() > step) {
              if (length >= 0.3 * rows && (hi! - lo!) / u > 0.3) return true;
              lo = hi = null;
              length = 0;
            }
            if (lo == null || x < lo) lo = x;
            if (hi == null || x > hi) hi = x;
            last = x;
            length++;
            break;
          }
        }
      }
      return lo != null && length >= 0.3 * rows && (hi! - lo) / u > 0.3;
    }

    if (!bends()) continue;
    if (kind == _Brace.clean) return kind;
    found = kind;
  }
  return found;
}

/// Whether each staff of a system stands under the choir's bracket: the bar beside the sung staves it joins is thicker
/// than the line every system starts with. Null throughout when no two sung staves show one, as in a score that
/// prints none.
List<bool?> underBracket(List<BackStaff> system, Binary binary, List<bool> piano) {
  final widths = [for (var k = 0; k + 1 < system.length; k++) _lineWidth(system[k], system[k + 1], binary)];
  final none = List<bool?>.filled(system.length, null);
  if (widths.length < 2) return none;
  final thin = widths.reduce(_min);
  final joined = {
    for (var k = 0; k < widths.length; k++)
      if (!piano[k] && !piano[k + 1] && widths[k] >= 0.35 && widths[k] >= 1.6 * thin) k,
  };
  if (joined.isEmpty || thin == 0) return none;
  return [for (var k = 0; k < system.length; k++) piano[k] ? null : joined.contains(k) || joined.contains(k - 1)];
}

/// The width, in staff spaces, of the ink running down the gap from staff a to staff b at the system's left edge.
double _lineWidth(BackStaff a, BackStaff b, Binary binary) {
  final u = (a.unit + b.unit) / 2, y0 = a.maxY.toInt() + 1, y1 = b.minY.toInt();
  if (y1 <= y0) return 0;
  var run = 0, best = 0;
  for (var x = (_min(a.minX, b.minX) - 2 * u).toInt(); x <= _max(a.minX, b.minX) + 3 * u; x++) {
    run = _coverage(binary, x, y0, y1) > 0.8 ? run + 1 : 0;
    if (run > best) best = run;
  }
  return best / u;
}

/// Local staff indices joined by a brace (piano).
List<bool> pianoStaves(List<BackStaff> system, Binary binary, {bool smooth = false}) {
  final piano = List.filled(system.length, false);
  final kinds = [for (var i = 0; i + 1 < system.length; i++) _brace(system[i], system[i + 1], binary, smooth: smooth)];
  for (var i = 0; i < kinds.length; i++) {
    final shared = (i > 0 && kinds[i - 1] != _Brace.none) || (i + 1 < kinds.length && kinds[i + 1] != _Brace.none);
    if (kinds[i] == _Brace.clean || (kinds[i] == _Brace.runsOn && !shared)) piano[i] = piano[i + 1] = true;
  }
  return piano;
}

class PageSystem {
  final List<BackStaff> staves;
  final double left;
  final List<double> bars;
  const PageSystem(this.staves, this.left, this.bars);
}

/// Where the system ends: where its longest staff does, but not more than two staff spaces past where half its staves
/// reach, for one staff can run on into the dark edge of a scan.
double systemEnd(List<BackStaff> staves) {
  final ends = [for (final s in staves) s.maxX]..sort((a, b) => b.compareTo(a));
  final half = ends[(staves.length + 1) ~/ 2 - 1];
  final near = half + 2 * npMedian([for (final s in staves) s.unit]);
  return ends.firstWhere((x) => x <= near);
}

/// Display geometry only: never feeds system grouping or note parsing.
List<double> displayBarlines(PageSystem system, Binary binary) {
  final staves = system.staves;
  final unit = npMedian([for (final s in staves) s.unit]);
  final candidates = <(int, StaffBar)>[];
  for (var i = 0; i < staves.length; i++) {
    final st = staves[i];
    final gapUp = i > 0 ? (st.minY - staves[i - 1].maxY) / st.unit : 99.0;
    final gapDown = i + 1 < staves.length ? (staves[i + 1].minY - st.maxY) / st.unit : 99.0;
    for (final bar in staffBars(st, binary)) {
      // Reserve the clef area, but retain the system edge as the first box's start
      // so signatures and pickup notes are not cropped away.
      if (bar.x <= st.minX + 4 * st.unit || !isBarline(bar.up, bar.down, gapUp, gapDown)) continue;
      final point = st.staff.getAt(bar.x)!;
      final widths = <double>[];
      for (var y = pyRound(point.y.first); y <= pyRound(point.y.last); y++) {
        if (y < 0 || y >= binary.h || point.y.any((line) => (line - y).abs() <= 1)) continue;
        final x = bar.x.toInt();
        var a = x, b = x;
        while (a > 0 && binary.px[y * binary.w + a - 1] != 0) {
          a--;
        }
        while (b + 1 < binary.w && binary.px[y * binary.w + b + 1] != 0) {
          b++;
        }
        widths.add((b - a + 1).toDouble());
      }
      if (widths.isNotEmpty && npMedian(widths) <= 0.8 * st.unit) candidates.add((i, bar));
    }
  }
  candidates.sort((a, b) => a.$2.x.compareTo(b.$2.x));
  final clusters = <List<(int, StaffBar)>>[];
  for (final candidate in candidates) {
    if (clusters.isNotEmpty && candidate.$2.x - clusters.last.first.$2.x < 0.4 * unit) {
      clusters.last.add(candidate);
    } else {
      clusters.add([candidate]);
    }
  }
  bool crossesGap(int i, double x) {
    final a = staves[i], b = staves[i + 1];
    final pa = a.staff.getAt(x), pb = b.staff.getAt(x);
    if (pa == null || pb == null) return false;
    final top = pyRound(pa.y.last) + 1;
    final bottom = pyRound(pb.y.first);
    if (bottom <= top) return false;
    var best = 0;
    for (var c = pyRound(x - 0.2 * unit); c <= pyRound(x + 0.2 * unit); c++) {
      if (c < 0 || c >= binary.w) continue;
      var on = 0;
      for (var y = top; y < bottom; y++) {
        if (y >= 0 && y < binary.h) on += binary.px[y * binary.w + c];
      }
      if (on > best) best = on;
    }
    return best / (bottom - top) > 0.85;
  }

  final right = systemEnd(staves);
  final bars = <double>[];
  for (final cluster in clusters) {
    final voters = {for (final c in cluster) c.$1};
    final x = npMean([for (final c in cluster) c.$2.x]);
    final connected = cluster.any(
      (c) => (c.$1 > 0 && crossesGap(c.$1 - 1, c.$2.x)) || (c.$1 + 1 < staves.length && crossesGap(c.$1, c.$2.x)),
    );
    // Half the staves are enough where the parser's stricter strokes (no head beside them) show the same barline:
    // words printed across a piano's barline hide it there (주의 동산으로 m073).
    final parsed =
        voters.length >= 2 && voters.length * 2 == staves.length && system.bars.any((b) => (b - x).abs() < 0.5 * unit);
    if ((voters.length > staves.length / 2 || connected || parsed) && x < right - unit) bars.add(x);
  }
  bars.add(right);
  return bars;
}

/// Systems and each system's barline x positions.
List<PageSystem> layout(List<BackStaff> input, Binary binary) {
  final staffs = [...input];
  // Dart's sort is not stable; homr's order comes from a stable sort by min_y.
  final order = [for (var i = 0; i < staffs.length; i++) i]
    ..sort((a, b) => staffs[a].minY != staffs[b].minY ? staffs[a].minY.compareTo(staffs[b].minY) : a - b);
  final sorted = [for (final i in order) staffs[i]];
  final bars = <List<double>>[];
  for (var i = 0; i < sorted.length; i++) {
    final st = sorted[i];
    final unit = st.unit;
    final gapUp = i > 0 ? (st.minY - sorted[i - 1].maxY) / unit : 99.0;
    final gapDown = i + 1 < sorted.length ? (sorted[i + 1].minY - st.maxY) / unit : 99.0;
    bool touchesHead(double x) => st.staff.noteHeads.any((h) => (h.$1 - x).abs() - h.$2 / 2 < 0.35 * unit);
    bars.add([
      for (final b in staffBars(st, binary))
        if (isBarline(b.up, b.down, gapUp, gapDown) && !touchesHead(b.x)) b.x,
    ]);
  }
  final systems = <List<int>>[];
  // Staves joined to the one above only because their barlines line up (no left line, no brace).
  final guessed = <int>{};
  for (var i = 0; i < sorted.length; i++) {
    final st = sorted[i];
    final unit = st.unit;
    if (systems.isNotEmpty) {
      final j = systems.last.last;
      final prev = sorted[j];
      // The right edge barline is shared by every justified system, so leave it out.
      // So is the left edge line, which a piano staff often draws on its own.
      final edge = _max(prev.maxX, st.maxX) - 2 * unit;
      final start = _max(prev.minX, st.minX) + 1.5 * unit;
      final a = [
        for (final x in bars[j])
          if (start < x && x < edge) x,
      ];
      final b = [
        for (final x in bars[i])
          if (start < x && x < edge) x,
      ];
      final matched = a.where((x) => b.any((y) => (x - y).abs() < 0.4 * unit)).length;
      final aligned =
          a.isNotEmpty &&
          b.isNotEmpty &&
          matched >= 0.9 * (a.length < b.length ? a.length : b.length) &&
          matched >= 0.6 * (a.length > b.length ? a.length : b.length);
      final sure = connected(prev, st, binary) || braced(prev, st, binary);
      if (sure || (aligned && (prev.minX - st.minX).abs() < 3 * unit && st.minY - prev.maxY < 6 * unit)) {
        if (!sure) guessed.add(i);
        systems.last.add(i);
        continue;
      }
    }
    systems.add([i]);
  }
  splitGuessedSystems(systems, guessed);
  final out = <PageSystem>[];
  for (final sys in systems) {
    final unit = npMedian([for (final i in sys) sorted[i].unit]);
    final allx = [for (final i in sys) ...bars[i]]..sort();
    final clusters = <List<double>>[];
    for (final x in allx) {
      if (clusters.isNotEmpty && x - clusters.last.last < 1.0 * unit) {
        clusters.last.add(x);
      } else {
        clusters.add([x]);
      }
    }
    final need = (sys.length + 1) ~/ 2 < 1 ? 1 : (sys.length + 1) ~/ 2;
    final left = sys.map((i) => sorted[i].minX).reduce(_min);
    final right = systemEnd([for (final i in sys) sorted[i]]);
    final merged = [
      for (final c in clusters)
        if (c.length >= need && npMean(c) - left > 3 * unit) npMean(c),
    ];
    if (merged.isEmpty || right - merged.last > 3 * unit) merged.add(right);
    out.add(PageSystem([for (final i in sys) sorted[i]], left, merged));
  }
  return out;
}

/// Two systems close together whose measures happen to line up read as one by their barlines
/// alone: a 12-staff system on a page of 6-staff ones (Hallelujah in D, page 3). Such a system is
/// cut back into the page's system size when every staff the guess joined starts a piece of that
/// size, and every other staff in it is joined surely (left line or brace). The size is the one
/// all the page's surely joined systems of two staves or more share.
void splitGuessedSystems(List<List<int>> systems, Set<int> guessed) {
  final sizes = {
    for (final s in systems)
      if (s.length >= 2 && !s.skip(1).any(guessed.contains)) s.length,
  };
  if (sizes.length != 1) return;
  final n = sizes.single;
  for (var k = systems.length - 1; k >= 0; k--) {
    final s = systems[k];
    if (s.length <= n || s.length % n != 0) continue;
    final cuts = {for (var c = n; c < s.length; c += n) s[c]};
    if (!s.skip(1).every((i) => guessed.contains(i) == cuts.contains(i))) continue;
    systems.replaceRange(k, k + 1, [for (var c = 0; c < s.length; c += n) s.sublist(c, c + n)]);
  }
}

/// A small 8 printed under the treble clef (tenor clef as written in choir scores). homr reports a
/// plain treble clef, so look for the 8: a blob with two holes stacked under the clef's tail.
bool treble8vb(BackStaff st, Binary binary) {
  final u = st.unit;
  final x0 = (st.minX - 0.5 * u).toInt(), x1 = (st.minX + 5 * u).toInt();
  final y0 = (st.maxY + 1.0 * u).toInt(), y1 = (st.maxY + 3.8 * u).toInt();
  final crop = binary.crop(y0, y1, x0 < 0 ? 0 : x0, x1);
  if (crop.px.isEmpty) throw StateError('treble8vb: empty crop (cv2 raises here)');
  final (:labels, :components) = connectedComponents(crop.px, crop.w, crop.h);
  for (final c in components) {
    if (!(0.4 * u < c.w && c.w < 2.0 * u && 0.8 * u < c.h && c.h < 3.0 * u) || c.x < 1.0 * u) continue;
    final comp = Uint8List(c.w * c.h);
    for (var r = 0; r < c.h; r++) {
      for (var x = 0; x < c.w; x++) {
        comp[r * c.w + x] = labels[(c.y + r) * crop.w + c.x + x] == c.label ? 1 : 0;
      }
    }
    final holes = holesOf(comp, c.w, c.h).where((h) => h.area > 0.03 * u * u).toList();
    if (holes.length == 2) {
      final a = holes[0], b = holes[1];
      if ((a.x - b.x).abs() < 0.5 * u && (a.y - b.y).abs() > 0.4 * u && (a.y < b.y ? a.y : b.y) + c.y > 0.5 * u) {
        return true;
      }
    }
  }
  return false;
}

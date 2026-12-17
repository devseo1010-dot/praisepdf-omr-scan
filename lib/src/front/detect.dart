/// homr's staff finding: symbols from the masks, anchors, raw staffs, resampling, notes on staffs.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../types.dart';
import 'boxes.dart';
import 'cv.dart';

/// A page homr gives up on: raster.py's `except Exception` turns it into a page without staffs.
class PageFailed implements Exception {
  final String reason;
  const PageFailed(this.reason);
  @override
  String toString() => 'PageFailed: $reason';
}

/// Python's round for a double, as an int.
int pyRound(double x) => roundEven(x);

double pointUnit(StaffPoint p) => npMean([for (var i = 1; i < p.y.length; i++) p.y[i] - p.y[i - 1]]);
double staffUnit(ScanStaff s) => npMedian([for (final p in s.grid) pointUnit(p)]);

class Symbols {
  final List<Box> noteheads, fragments, clefs, stems, barCandidates;
  Symbols(this.noteheads, this.fragments, this.clefs, this.stems, this.barCandidates);
}

/// `predict_symbols`, on 0/1 masks.
Symbols predictSymbols(GrayImage notehead, GrayImage staff, GrayImage clefs, GrayImage stems) => Symbols(
  boundingEllipses(notehead, minSize: (4, 4)),
  rotatedBoxes(staff, skipMerging: true, minSize: (5, 1), maxSize: (10000, 100)),
  rotatedBoxes(clefs, minSize: (20, 40), maxSize: (1000, 1000)),
  rotatedBoxes(stems),
  rotatedBoxes(dilateRect(stems, 3, 5), skipMerging: true, minSize: (1, 5)),
);

/// `break_wide_fragments`.
List<Box> breakWide(List<Box> fragments, {int limit = 100}) {
  final out = <Box>[];
  for (final f in fragments) {
    var rest = f;
    while (rest.w > limit) {
      final c = rest.contour;
      final n = c.length ~/ 2;
      var minX = c[0];
      for (var i = 1; i < n; i++) {
        if (c[2 * i] < minX) minX = c[2 * i];
      }
      final idx = List<int>.generate(n, (i) => i);
      final left = pySorted(idx.where((i) => c[2 * i] < minX + limit), (i) => c[2 * i].toDouble());
      final right = pySorted(idx.where((i) => c[2 * i] >= minX + limit), (i) => c[2 * i].toDouble());
      if (left.isEmpty || right.isEmpty) break;
      // Python appends right[0] to the left side, then the left side's last, the same point, to the right.
      left.add(right[0]);
      right.add(left.last);
      Int32List pts(List<int> ids) {
        final o = Int32List(ids.length * 2);
        for (var i = 0; i < ids.length; i++) {
          o[2 * i] = c[2 * ids[i]];
          o[2 * i + 1] = c[2 * ids[i] + 1];
        }
        return o;
      }

      final lp = pts(left);
      out.add(Box.rect(minAreaRect(lp), lp));
      final rp = pts(right);
      rest = Box.rect(minAreaRect(rp), rp);
    }
    out.add(rest);
  }
  return out;
}

class HeadWithStem {
  final Box head;
  final Box? stem;
  HeadWithStem(this.head, this.stem);
}

/// `combine_noteheads_with_stems`.
List<HeadWithStem> combineHeadsWithStems(List<Box> noteheads, List<Box> stems) {
  final out = <HeadWithStem>[];
  for (final head in pySorted(noteheads, (Box b) => b.cy)) {
    final thick = head.thicker(15);
    Box? found;
    for (final stem in stems) {
      if (stem.isOverlapping(thick)) {
        found = stem;
        break;
      }
    }
    out.add(HeadWithStem(head, found));
  }
  return out;
}

/// `detect_bar_lines` after dropping what touches a head or stem.
List<Box> barBoxes(List<Box> candidates, List<HeadWithStem> heads, double headH) {
  final all = [for (final h in heads) h.head];
  final stems = [
    for (final h in heads)
      if (h.stem != null) h.stem!,
  ];
  return [
    for (final b in candidates)
      if (!b.isOverlappingWithAny(all) && !b.isOverlappingWithAny(stems) && !(b.h < 3 * headH) && !(b.w > 2 * headH)) b,
  ];
}

class LineSegment {
  final List<Box> fragments;
  final double minX, maxX, minY, maxY;
  LineSegment._(this.fragments, this.minX, this.maxX, this.minY, this.maxY);
  factory LineSegment(List<Box> frs) {
    var a = double.infinity, b = double.negativeInfinity, c = double.infinity, d = double.negativeInfinity;
    for (final f in frs) {
      a = math.min(a, f.cx - f.w / 2);
      b = math.max(b, f.cx + f.w / 2);
      c = math.min(c, f.cy - f.h / 2);
      d = math.max(d, f.cy + f.h / 2);
    }
    return LineSegment._(pySorted(frs, (Box x) => x.cx), a, b, c, d);
  }

  LineSegment merge(LineSegment other) {
    final lines = List<Box>.of(fragments);
    for (final f in other.fragments) {
      if (!lines.any((x) => x.same(f))) lines.add(f);
    }
    return LineSegment(lines);
  }

  Box? at(double x) {
    const tolerance = 10;
    for (final f in fragments) {
      if (x >= f.cx - f.w / 2 - tolerance && x <= f.cx + f.w / 2 + tolerance) return f;
    }
    return null;
  }

  bool isOverlapping(LineSegment o) {
    for (final a in fragments) {
      for (final b in o.fragments) {
        if (a.isOverlapping(b)) return true;
      }
    }
    return false;
  }

  bool contains(Iterable<Box> needed) {
    final have = {for (final f in fragments) f.key};
    return needed.every((b) => have.contains(b.key));
  }
}

class Anchor {
  final List<LineSegment> lines;
  final Box symbol;
  final double unit;
  final int zoneStart, zoneStop;
  Anchor._(this.lines, this.symbol, this.unit, this.zoneStart, this.zoneStop);
  factory Anchor(List<LineSegment> lines, Box symbol) {
    final ys = [for (final l in lines) l.fragments[0].centerExtrapolated(symbol.cx)]..sort();
    final deltas = [for (var i = 1; i < ys.length; i++) (ys[i] - ys[i - 1]).abs()];
    final unit = deltas.isEmpty ? 0.0 : npMean(deltas);
    var maxY = double.negativeInfinity, minY = double.infinity;
    for (final l in lines) {
      maxY = math.max(maxY, l.maxY);
      minY = math.min(minY, l.minY);
    }
    return Anchor._(lines, symbol, unit, (minY - 5 * unit).toInt(), (maxY + 5 * unit).toInt());
  }
}

/// `connect_staff_lines`.
List<LineSegment> connectLines(List<Box> lines, double unit) {
  final pending = pySorted(lines, (Box b) => b.bottomLeftX, reverse: true);
  final result = <List<Box>>[];
  var active = <List<Box>>[];
  var lastCleanup = 0.0;
  final maxGap = 5 * unit, shortLine = unit / 5;
  for (var i = pending.length - 1; i >= 0; i--) {
    final cur = pending[i];
    final x = cur.bottomLeftX;
    if (x - lastCleanup > maxGap) {
      active = [
        for (final a in active)
          if (x - a.last.bottomRightX < maxGap) a,
      ];
      lastCleanup = x;
    }
    if (cur.w < shortLine) continue;
    var connected = false;
    for (final a in active) {
      if (a.last.isOverlappingExtrapolated(cur, unit)) {
        a.add(cur);
        connected = true;
      }
    }
    if (!connected) {
      final fresh = [cur];
      result.add(fresh);
      active.add(fresh);
    }
  }
  return [for (final r in pySorted(result, (List<Box> l) => l[0].cy)) LineSegment(r)];
}

bool _crossing(List<LineSegment> lines) {
  for (var i = 0; i < lines.length; i++) {
    for (var j = i + 1; j < lines.length; j++) {
      if (lines[i].isOverlapping(lines[j])) return true;
    }
  }
  return false;
}

bool _parallel(List<LineSegment> lines, double unit) {
  final angles = <double>[];
  final all = <Box>[];
  for (final l in lines) {
    for (final f in l.fragments) {
      angles.add(f.angle);
      all.add(f);
    }
  }
  if (angles.isEmpty) return false;
  final avg = npMean(angles);
  for (final f in all) {
    if ((f.angle - avg).abs() > 10 && f.w > 2 * unit) return false;
  }
  return true;
}

bool _beginsOrEndsOnLine(Box line, List<LineSegment> lines, double unit) {
  for (final l in lines) {
    final f = l.at(line.cx);
    if (f == null) continue;
    if ((f.centerExtrapolated(line.cx) - line.cy).abs() < unit) return true;
  }
  return false;
}

/// `find_staff_anchors`.
List<Anchor> findAnchors(List<Box> staffLines, List<Box> symbols, {required bool clefs}) {
  final out = <Anchor>[];
  for (final center in symbols) {
    final adjacent = clefs
        ? [center.movedX(-10), center, center.movedX(10), center.movedX(30), center.movedX(60), center.movedX(80)]
        : [center.movedX(-10), center.movedX(-5), center, center.movedX(5), center.movedX(10)];
    for (final symbol in adjacent) {
      final unitI = pyRound(symbol.h / 4);
      final unit = unitI.toDouble();
      final tall = symbol.taller(unitI);
      final over = [
        for (final l in staffLines)
          if (l.isIntersecting(tall)) l,
      ];
      var connected = connectLines(over, unit);
      if (connected.length > 5) {
        connected = [
          for (final l in connected)
            if (l.maxX - l.minX > 2 * unit) l,
        ];
      }
      if (connected.length != 5) continue;
      if (!_parallel(connected, unit)) continue;
      if (_crossing(connected)) continue;
      if (!clefs && !_beginsOrEndsOnLine(symbol, connected, unit)) continue;
      out.add(Anchor(connected, symbol));
    }
  }
  return out;
}

/// `find_peaks` of homr's own, with height 0, a distance, and prominence 1.
List<int> findPeaks(Float64List x, double distance) {
  final n = x.length;
  if (n < 3) return const [];
  var peaks = <int>[];
  var i = 1;
  while (i < n - 1) {
    if (x[i] > x[i - 1]) {
      var j = i;
      while (j < n - 1 && x[j] == x[j + 1]) {
        j++;
      }
      if (j < n - 1 && x[j] > x[j + 1]) peaks.add((i + j) ~/ 2);
      i = j + 1;
    } else if (x[i] == x[i - 1]) {
      var j = i;
      while (j < n - 1 && x[j] == x[j + 1]) {
        j++;
      }
      if (j < n - 1 && x[j] > x[j + 1]) peaks.add((i + j) ~/ 2);
      i = j + 1;
    } else {
      i++;
    }
  }
  peaks = [
    for (final p in peaks)
      if (x[p] >= 0.0) p,
  ];
  final valid = <int>[];
  for (final peak in peaks) {
    final v = x[peak];
    var leftMin = v;
    for (var k = peak - 1; k >= 0; k--) {
      if (x[k] > v) break;
      if (x[k] < leftMin) leftMin = x[k];
    }
    var rightMin = v;
    for (var k = peak + 1; k < n; k++) {
      if (x[k] > v) break;
      if (x[k] < rightMin) rightMin = x[k];
    }
    if (v - math.max(leftMin, rightMin) >= 1) valid.add(peak);
  }
  if (valid.length <= 1) return valid;
  final order = npArgsort([for (final p in valid) x[p]]);
  final keep = <int>[];
  for (var q = order.length - 1; q >= 0; q--) {
    final peak = valid[order[q]];
    if (keep.every((k) => (k - peak).abs() >= distance)) keep.add(peak);
  }
  return keep..sort();
}

/// `find_horizontal_lines` on columns [zStart]..[zStop] of [mask].
List<List<int>> findHorizontalLines(GrayImage mask, int zStart, int zStop, double unit) {
  final h = mask.height;
  final counts = List<double>.filled(h + 2, 0);
  for (var y = 0; y < h; y++) {
    var c = 0;
    final o = y * mask.width;
    for (var x = zStart; x < zStop; x++) {
      if (mask.pixels[o + x] > 0) c++;
    }
    counts[y + 1] = c.toDouble();
  }
  final mean = npMean(counts), std = npStd(counts);
  final norm = Float64List(h + 2);
  for (var y = 0; y < h + 2; y++) {
    norm[y] = (counts[y] - mean) / std;
  }
  final centers = [for (final p in findPeaks(norm, unit)) p - 1];
  if (centers.isEmpty) throw const PageFailed('no staff line peaks');
  final gaps = [for (var i = 1; i < centers.length; i++) (centers[i] - centers[i - 1]).toDouble()]..sort();
  final count = math.max(5, pyRound(centers.length * 0.2));
  final approx = npMean(gaps.take(count).toList());
  final maxGap = approx * 1.5;
  var prev = centers[0] - maxGap - 1;
  var group = -1;
  final grouped = <int, List<int>>{};
  for (final c in centers) {
    if (c - prev > maxGap) group++;
    (grouped[group] ??= []).add(c);
    prev = c.toDouble();
  }
  return [
    for (final g in grouped.values)
      if (g.length == 5) g,
  ];
}

/// `predict_other_anchors_from_clefs`.
List<Box> otherAnchors(List<Anchor> clefAnchors, GrayImage mask) {
  if (clefAnchors.isEmpty) return const [];
  final unit = npMean([for (final a in clefAnchors) a.unit]);
  final symbols = [for (final a in clefAnchors) a.symbol];
  final ranges = pySorted([
    for (final c in clefAnchors)
      (math.max(c.symbol.bottomLeftX.toInt(), 0), math.min((c.symbol.topRightX + 10).toInt(), mask.width)),
  ], ((int, int) r) => r.$1.toDouble());
  final zones = <(int, int)>[];
  for (final r in ranges) {
    if (zones.isNotEmpty && r.$1 < zones.last.$2) {
      zones[zones.length - 1] = (zones.last.$1, r.$2);
    } else {
      zones.add(r);
    }
  }
  final out = <Box>[];
  for (final (start, stop) in zones) {
    for (final g in findHorizontalLines(mask, start, math.max(start, stop), unit)) {
      final minY = g.first, maxY = g.last;
      final cy = (minY + maxY) / 2;
      final len = math.max(stop - start, 0);
      final cx = start + (stop - start) / 2;
      out.add(
        Box.rotated(
          cx.toInt().toDouble(),
          cy.toInt().toDouble(),
          len.toDouble(),
          (maxY - minY).toDouble(),
          0,
          Int32List(0),
        ),
      );
    }
  }
  return [
    for (final r in out)
      if (!r.isOverlappingWithAny(symbols)) r,
  ];
}

/// `filter_unusual_anchors`.
List<Anchor> filterUnusual(List<Anchor> anchors) {
  if (anchors.isEmpty) return anchors;
  final units = [for (final a in anchors) a.unit];
  final avg = npMean(units), dev = npStd(units);
  return [
    for (final a in anchors)
      if (!((a.unit - avg).abs() > 3 * dev)) a,
  ];
}

/// Clef anchors of cue-size staves that [filterUnusual] dropped from [kept]: a duet's Primo or an
/// ossia printed at about two thirds of the page's staff size. homr drops every anchor 3σ off the
/// page's mean unit, so a page with one small staff per system loses those staves whole (Joy to
/// the World p3: the Primo's 16th-note line over every system). A clef read at 0.55–0.85 of the
/// usual unit, anchored at least twice at its height, its unit within 10% of the other small clefs', is a staff.
List<Anchor> cueClefAnchors(List<Anchor> clefAnchors, List<Anchor> kept) {
  if (kept.isEmpty) return const [];
  final usual = npMedian([for (final a in kept) a.unit]);
  final small = [
    for (final a in clefAnchors)
      if (!kept.contains(a) && a.unit >= 0.55 * usual && a.unit <= 0.85 * usual) a,
  ];
  if (small.isEmpty) return const [];
  final unit = npMedian([for (final a in small) a.unit]);
  return [
    for (final a in small)
      if ((a.unit - unit).abs() <= 0.1 * unit &&
          small.where((o) => (o.symbol.cy - a.symbol.cy).abs() < unit).length >= 2)
        a,
  ];
}

class RawStaff {
  final Box box;
  final List<LineSegment> lines;
  final List<Anchor> anchors;
  final double minX, maxX;
  RawStaff._(this.box, this.lines, this.anchors, this.minX, this.maxX);
  factory RawStaff(List<LineSegment> lines, List<Anchor> anchors) {
    final c = concatContours([
      for (final l in lines)
        for (final f in l.fragments) f.contour,
    ]);
    final b = Box.rect(minAreaRect(c), c);
    return RawStaff._(b, lines, anchors, b.cx - b.w / 2, b.cx + b.w / 2);
  }
  RawStaff merge(RawStaff other) =>
      RawStaff([for (var i = 0; i < lines.length; i++) other.lines[i].merge(lines[i])], [...anchors, ...other.anchors]);
}

/// `find_raw_staffs_by_connecting_line_fragments`.
List<RawStaff> findRawStaffs(List<Anchor> anchors, List<Box> fragments) {
  final staffs = <RawStaff>[];
  for (final anchor in anchors) {
    RawStaff? existing;
    search:
    for (final s in staffs) {
      for (var i = 0; i < anchor.lines.length; i++) {
        if (s.lines[i].contains(anchor.lines[i].fragments)) {
          existing = s;
          break search;
        }
      }
    }
    final inZone = [
      for (final f in fragments)
        if (f.cy >= anchor.zoneStart && f.cy <= anchor.zoneStop) f,
    ];
    final connected = connectLines(inZone, anchor.unit);
    final lines = <LineSegment>[];
    for (final al in anchor.lines) {
      final matching = [
        for (final l in connected)
          if (l.contains(al.fragments)) l,
      ];
      lines.add(matching.length == 1 ? matching[0] : al);
    }
    final fresh = RawStaff(lines, [anchor]);
    if (existing != null) {
      staffs.removeAt(staffs.indexWhere((s) => s.box.same(existing!.box)));
      staffs.add(existing.merge(fresh));
    } else {
      staffs.add(fresh);
    }
  }
  return staffs;
}

/// `remove_duplicate_staffs`. homr keeps the staff with more anchors. Bars on one side can give a
/// part of a staff more anchors than the whole, whose lines then stop where the part's begin
/// (주님의 아파하심으로 p6: the piano LH from its third measure on, so the model read the crop
/// without its clef and key). With [mergeParts], two overlapping staffs at one height, one spanning at
/// least half again the other's width, are joined instead.
List<RawStaff> removeDuplicates(List<RawStaff> staffs, {bool mergeParts = false}) {
  var result = <RawStaff>[];
  for (final s in staffs) {
    final over = [
      for (final o in result)
        if (s.box.isOverlapping(o.box)) o,
    ];
    if (over.isEmpty) {
      result.add(s);
      continue;
    }
    if (over.length >= 2) continue;
    final o = over[0];
    if (mergeParts &&
        (s.box.cy - o.box.cy).abs() < s.box.h / 4 &&
        (s.box.w >= 1.5 * o.box.w || o.box.w >= 1.5 * s.box.w)) {
      result = [
        for (final r in result)
          if (!r.box.same(o.box)) r,
      ];
      result.add(o.merge(s));
      continue;
    }
    if (o.anchors.length < s.anchors.length) {
      result = [
        for (final o in result)
          if (!o.box.same(over[0].box)) o,
      ];
      result.add(s);
    }
  }
  return result;
}

List<StaffPoint> _resampleSegment(Anchor anchor, RawStaff staff, Iterable<int> xs) {
  final out = <StaffPoint>[];
  final frs = [for (final l in anchor.lines) l.fragments[0]];
  var prevY = [for (final f in frs) f.centerExtrapolated(anchor.symbol.cx)];
  final half = 0.5 * anchor.unit;
  for (final xi in xs) {
    final x = xi.toDouble();
    final lines = [for (final l in staff.lines) l.at(x)];
    final axis = <double?>[for (final f in lines) f?.centerExtrapolated(x)];
    final values = [
      for (final c in axis)
        if (c != null) c,
    ];
    if (values.isEmpty) continue;
    for (var i = 0; i + 1 < values.length; i++) {
      // Python applies the index among the non-empty values to the full list.
      if (values[i + 1] - values[i] < half) {
        axis[i] = null;
        axis[i + 1] = null;
      }
    }
    for (var i = 0; i < prevY.length; i++) {
      final c = axis[i];
      if (c != null && (c - prevY[i]).abs() > half) axis[i] = null;
    }
    var prevCenter = -1;
    final n = axis.length;
    for (var q = 0; q < 2 * n; q++) {
      final i = q < n ? q : 2 * n - 1 - q;
      if (axis[i] != null) {
        prevCenter = i;
      } else if (prevCenter >= 0) {
        final v = axis[prevCenter];
        if (v != null) axis[i] = v + anchor.unit * (i - prevCenter);
      }
    }
    if (axis.any((c) => c == null)) continue;
    final angle = npMean([
      for (final f in lines)
        if (f != null) f.angle,
    ]);
    final ys = [for (final c in axis) c!];
    out.add(StaffPoint(x, ys, angle));
    prevY = ys;
  }
  return out;
}

Iterable<int> _range(int start, int stop, int step) sync* {
  for (var x = start; x < stop; x += step) {
    yield x;
  }
}

/// `resample_staff`; a staff without any point makes Python raise, so the page fails.
ScanStaff resampleStaff(RawStaff staff) {
  final anchors = pySorted(staff.anchors, (Anchor a) => a.symbol.cx);
  int toDensity(double x) => pyRound(x / 10) * 10;
  final start = (staff.minX / 10).floorToDouble() * 10;
  final stop = ((staff.maxX / 10).floorToDouble() + 1) * 10;
  final grid = <StaffPoint>[];
  var x = start;
  for (var i = 0; i < anchors.length; i++) {
    final a = anchors[i];
    final left = _range(toDensity(x), toDensity(a.symbol.cx), 10).toList();
    final List<int> right;
    final int rightStop;
    if (i < anchors.length - 1) {
      rightStop = ((a.symbol.cx + anchors[i + 1].symbol.cx) / 2).toInt();
      right = _range(a.symbol.cx.toInt(), rightStop, 10).toList();
    } else {
      rightStop = toDensity(stop);
      right = _range(toDensity(a.symbol.cx), rightStop, 10).toList();
    }
    x = rightStop.toDouble();
    grid.addAll(_resampleSegment(a, staff, left.reversed).reversed);
    grid.addAll(_resampleSegment(a, staff, right));
  }
  if (grid.isEmpty) throw const PageFailed('staff without grid');
  return ScanStaff(grid);
}

/// `filter_edge_of_vision`, then top to bottom.
List<ScanStaff> filterAndSort(List<ScanStaff> staffs, int imageH, int imageW) {
  if (staffs.isEmpty) return staffs;
  final usual = npMean([for (final s in staffs) s.maxX - s.minX]);
  final keep = <ScanStaff>[];
  for (final s in staffs) {
    if (s.maxY >= imageH || s.minY < 0) continue;
    final shorter = s.maxX - s.minX < usual / 2;
    final beyond = s.minX < 0.01 * imageW || s.maxX > 0.99 * imageW;
    if (beyond && shorter) continue;
    keep.add(s);
  }
  return pySorted(keep, (ScanStaff s) => s.minY);
}

// Python slice bounds for one axis.
(int, int) _slice(int a, int b, int len) {
  var s = a < 0 ? a + len : a, e = b < 0 ? b + len : b;
  s = s < 0 ? 0 : (s > len ? len : s);
  e = e < 0 ? 0 : (e > len ? len : e);
  return (s, e);
}

List<int> _adjustBbox(List<int> b, GrayImage heads) {
  final (y0, y1) = _slice(b[1], b[3], heads.height);
  final (x0, x1) = _slice(b[0], b[2], heads.width);
  var top = -1, bottom = -1;
  for (var y = y0; y < y1; y++) {
    final o = y * heads.width;
    for (var x = x0; x < x1; x++) {
      if (heads.pixels[o + x] > 0) {
        if (top < 0) top = y - y0;
        bottom = y - y0;
        break;
      }
    }
  }
  if (top < 0) return b;
  return [b[0], top + b[1] - 1, b[2], bottom + b[1] + 1];
}

(int, int) _bboxCenter(List<int> b) => (pyRound((b[0] + b[2]) / 2), pyRound((b[1] + b[3]) / 2));

List<List<int>> _checkBboxSize(List<int> b, GrayImage heads, double unit) {
  final w = b[2] - b[0], h = b[3] - b[1];
  final cenX = _bboxCenter(b).$1;
  final noteW = 1.285714 * unit, noteH = unit;
  var out = <List<int>>[];
  if ((w - noteW).abs() > (w - noteW * 2).abs()) {
    out.addAll(_checkBboxSize(_adjustBbox([b[0], b[1], cenX, b[3]], heads), heads, unit));
    out.addAll(_checkBboxSize(_adjustBbox([cenX, b[1], b[2], b[3]], heads), heads, unit));
  }
  if (out.isNotEmpty) {
    out = [for (final x in out) ..._checkBboxSize(x, heads, unit)];
  } else {
    final num = pyRound(h / noteH);
    if (num > 0) {
      final sub = (h / num).floor();
      for (var i = 0; i < num; i++) {
        out.add([b[0], b[1] + i * sub, b[2], b[1] + (i + 1) * sub]);
      }
    }
  }
  return out;
}

/// `add_notes_to_staffs`: each staff with noteHeads filled in, as (centre x, width).
List<ScanStaff> addNotes(List<ScanStaff> staffs, List<HeadWithStem> heads, GrayImage noteheadMask) {
  return [
    for (final s in staffs)
      () {
        final unit = staffUnit(s);
        final tol = 4 * unit;
        final notes = <(double, double)>[];
        for (final hs in heads) {
          final h = hs.head;
          final p = s.getAt(h.cx);
          if (p == null) continue;
          if (h.cy > p.y.last + tol || h.cy < p.y.first - tol) continue;
          final pu = pointUnit(p);
          if (h.w < 0.5 * pu || h.h < 0.5 * pu) continue;
          final bbox = [h.topLeftX.toInt(), h.topLeftY.toInt(), h.bottomRightX.toInt(), h.bottomRightY.toInt()];
          final split = _checkBboxSize(bbox, noteheadMask, unit);
          final parts = <(double, double, double)>[];
          if (split.length <= 1) {
            parts.add((h.cx, h.w, h.h));
          } else {
            for (final b in split) {
              parts.add((_bboxCenter(b).$1.toDouble(), (b[2] - b[0]).toDouble(), (b[3] - b[1]).toDouble()));
            }
          }
          for (final (cx, w, hh) in parts) {
            if (w < 0.5 * pu || w > 3 * pu || hh < 0.5 * pu || hh > 2 * pu) continue;
            notes.add((cx, w));
          }
        }
        return ScanStaff(s.grid, noteHeads: notes);
      }(),
  ];
}

/// `detect_single_staffs` from the masks on. Throws [PageFailed] where Python raises. With [page], the
/// preprocessed page image, the converter's repairs to homr apply: parts of one staff are joined
/// ([removeDuplicates]) and staffs the line mask lost are recovered from the page ([recoverStaffs]).
List<ScanStaff> detectStaffs(Symbols sym, GrayImage staffMask, GrayImage noteheadMask, {GrayImage? page}) {
  final fragments = breakWide(sym.fragments);
  final heads = combineHeadsWithStems(sym.noteheads, sym.stems);
  if (heads.isEmpty) throw const PageFailed('no noteheads');
  final headH = npMedian([for (final h in heads) h.head.h]);
  final bars = barBoxes(sym.barCandidates, heads, headH);
  final clefAnchors = findAnchors(fragments, sym.clefs, clefs: true);
  final other = otherAnchors(clefAnchors, staffMask);
  var anchors = filterUnusual([
    ...clefAnchors,
    ...findAnchors(fragments, other, clefs: true),
    ...findAnchors(fragments, bars, clefs: false),
  ]);
  if (page != null) anchors = [...anchors, ...cueClefAnchors(clefAnchors, anchors)];
  final raw = removeDuplicates(findRawStaffs(anchors, fragments), mergeParts: page != null);
  var staffs = filterAndSort([for (final r in raw) resampleStaff(r)], staffMask.height, staffMask.width);
  if (staffs.isEmpty) throw const PageFailed('no staffs');
  if (page != null) staffs = recoverStaffs(withoutNeighbourPage(staffs, page), bars, page);
  return addNotes(staffs, heads, noteheadMask);
}

/// [staffs] without the ends of a neighbouring page's staffs that a copy of a book caught at its edge (주님 기뻐하시리
/// p1, p5): pieces narrower than a clef, a key and a note. One by itself would join the systems beside it into one; one
/// joined to the end of a staff over blank paper is cut off it.
List<ScanStaff> withoutNeighbourPage(List<ScanStaff> staffs, GrayImage page) {
  // Paper without a staff line or anything else on it between two points of a staff.
  bool blank(StaffPoint a, StaffPoint b, double unit) {
    final top = math.max(0, math.max(a.y.first, b.y.first).round());
    final bottom = math.min(page.height - 1, math.min(a.y.last, b.y.last).round());
    var run = 0;
    for (var x = a.x.round(); x <= b.x && x < page.width; x++) {
      run++;
      for (var y = top; y <= bottom; y++) {
        if (page.pixels[y * page.width + x] < 200) {
          run = 0;
          break;
        }
      }
      if (run >= 1.5 * unit) return true;
    }
    return false;
  }

  ScanStaff ended(ScanStaff s) {
    final unit = staffUnit(s), grid = s.grid;
    var from = 0, to = grid.length;
    for (var i = 1; i < grid.length; i++) {
      if (grid[i].x - grid[i - 1].x < 2 * unit) continue;
      final first = grid[i - 1].x - grid.first.x <= 8 * unit, last = grid.last.x - grid[i].x <= 8 * unit;
      if (first == last || !blank(grid[i - 1], grid[i], unit)) continue;
      if (first) from = i;
      if (last) to = math.min(to, i);
    }
    return from == 0 && to == grid.length ? s : ScanStaff(grid.sublist(from, to), noteHeads: s.noteHeads);
  }

  double width(ScanStaff s) => s.maxX - s.minX;
  final widest = staffs.map(width).reduce(math.max);
  return [
    for (final s in staffs)
      if (width(s) >= 8 * staffUnit(s) || width(s) > 0.2 * widest) ended(s),
  ];
}

/// Staffs the line mask lost. Segmentation can merge two staff lines into one thick band; then no
/// anchor sees five lines and homr drops the whole staff (쉼 p6, the men's staff of the last system).
/// Two or more staff-height barlines at one level outside every staff, with five dark rows spaced
/// one staff unit apart in [page] there, are that staff. Its lines are found in the left and right
/// thirds of the usual staff span and joined straight, which follows a scan's tilt.
List<ScanStaff> recoverStaffs(List<ScanStaff> staffs, List<Box> bars, GrayImage page) {
  final unit = npMedian([for (final s in staffs) staffUnit(s)]);
  bool inStaff(double y) => staffs.any((s) => y > s.minY - unit && y < s.maxY + unit);
  final loose = pySorted([
    for (final b in bars)
      if (b.h > 3.5 * unit && b.h < 5 * unit && !inStaff(b.cy)) b,
  ], (Box b) => b.cy);
  final groups = <List<Box>>[];
  for (final b in loose) {
    if (groups.isNotEmpty && b.cy - groups.last.last.cy < unit) {
      groups.last.add(b);
    } else {
      groups.add([b]);
    }
  }
  final x0 = npMedian([for (final s in staffs) s.minX]), x1 = npMedian([for (final s in staffs) s.maxX]);
  final third = (x1 - x0) / 3;
  final found = <ScanStaff>[];
  bool take(double cy) {
    final left = _fiveLines(page, x0, x0 + third, cy, unit);
    final right = _fiveLines(page, x1 - third, x1, cy, unit);
    if (left == null || right == null) return false;
    final lx = x0 + third / 2, rx = x1 - third / 2;
    final angle = math.atan2(npMean(right) - npMean(left), rx - lx) * 180 / math.pi;
    final grid = <StaffPoint>[];
    for (var x = (x0 / 10).ceilToDouble() * 10; x <= x1; x += 10) {
      final t = (x - lx) / (rx - lx);
      grid.add(StaffPoint(x, [for (var i = 0; i < 5; i++) left[i] + (right[i] - left[i]) * t], angle));
    }
    final staff = ScanStaff(grid);
    if (staff.minY < 0 || staff.maxY >= page.height || inStaff(staff.minY) || inStaff(staff.maxY)) return false;
    if (found.any((f) => staff.minY < f.maxY + unit && staff.maxY > f.minY - unit)) return false;
    found.add(staff);
    return true;
  }

  for (final g in groups) {
    if (g.length >= 2) take(npMedian([for (final b in g) b.cy]));
  }
  // Five long lines are a staff even where no barline was seen (쉼 p2, the piano's left hand of the last system).
  for (var cy = 3 * unit; cy < page.height - 3 * unit; cy += unit) {
    if (!inStaff(cy - 2 * unit) && !inStaff(cy + 2 * unit)) take(cy);
  }
  found.addAll(_fadedStaffs(pySorted([...staffs, ...found], (ScanStaff s) => s.minY), unit, page));
  if (found.isEmpty) return staffs;
  return pySorted([...staffs, ...found], (ScanStaff s) => s.minY);
}

/// Staffs between [staffs] whose thin grey lines the line mask lost: of the usual size (한사람 p7, the men's staff), or
/// in small print where the page shows another one of that size (기쁘다 p11, p13, a duet's Primo). The lines follow the
/// tilt and bend of the staff below (above, for the last), so five even rows along it, dark across most of the left and
/// of the right half, are one.
List<ScanStaff> _fadedStaffs(List<ScanStaff> staffs, double unit, GrayImage page) {
  final sizes = [
    for (final s in staffs)
      if (staffUnit(s) < 0.85 * unit) staffUnit(s),
  ];
  final found = <ScanStaff>[];
  for (var i = 0; i <= staffs.length; i++) {
    final guide = staffs[i < staffs.length ? i : i - 1].grid;
    final middle = npMean([for (final p in guide) p.y[2]]);
    final top = i == 0 ? 2 * unit : staffs[i - 1].maxY + unit;
    final bottom = i == staffs.length ? page.height - 2 * unit : staffs[i].minY - unit;
    if (bottom - top < 5 * unit) continue;
    final half = guide.length ~/ 2;
    bool dark(int y, List<StaffPoint> part) {
      var n = 0, on = 0;
      for (final p in part) {
        final row = (y + p.y[2] - middle).round();
        for (var x = p.x.toInt(); x < p.x + 10; x++) {
          if (row < 0 || row >= page.height || x < 0 || x >= page.width) continue;
          n++;
          if (page.pixels[row * page.width + x] < 190) on++;
        }
      }
      return n > 0 && on >= 0.6 * n;
    }

    final centers = <double>[];
    int? start;
    for (var y = top.ceil(); y <= bottom; y++) {
      final line = y < bottom && dark(y, guide.sublist(0, half)) && dark(y, guide.sublist(half));
      if (line) {
        start ??= y;
      } else if (start != null) {
        centers.add((start + y - 1) / 2);
        start = null;
      }
    }
    if (centers.length != 5) continue;
    bool even(double u) =>
        [for (var k = 1; k < 5; k++) centers[k] - centers[k - 1]].every((d) => (d - u).abs() <= 0.2 * u);
    if (!even(unit) && (sizes.isEmpty || !even(npMedian(sizes)))) continue;
    found.add(
      ScanStaff([
        for (final p in guide) StaffPoint(p.x, [for (final c in centers) c + p.y[2] - middle], p.angle),
      ]),
    );
  }
  return found;
}

/// Staffs whose line chain broke before the end of the system. A fragment that a beam touches can tilt,
/// so the chain ends there and the staff stops short (s55's small-print duet Primo stopped at x≈1110
/// while its system reached x≈1600, and its last measure was never read). A staff that ends at least
/// four staff units before a staff next to it gets five straight lines fitted from its last grid point
/// toward that neighbour's end: slope and offset (±u/2) are searched, a window of one unit counts when
/// at least four lines are darker than the gaps beside them, and the staff runs to the last counting
/// window, never past the neighbour. Other staffs are returned as they are (the same objects).
List<ScanStaff> extendEarlyStaffs(List<ScanStaff> staffs, GrayImage page) => [
  for (var i = 0; i < staffs.length; i++)
    () {
      final s = staffs[i];
      final ref = [
        for (final k in [i - 1, i + 1])
          if (k >= 0 && k < staffs.length) staffs[k].maxX,
      ].fold(s.maxX, math.max);
      if (ref - s.maxX < 4 * s.averageUnitSize) return s;
      return _extendStaff(s, page, ref) ?? s;
    }(),
];

const _lineContrast = 25;

ScanStaff? _extendStaff(ScanStaff staff, GrayImage page, double ref) {
  final u = staff.averageUnitSize;
  final last = staff.grid.last;
  final x0 = last.x;
  final w = math.max(6, pyRound(u));
  final starts = [for (var x = x0.toInt(); x <= (ref + u).toInt() - w; x += w) x];
  if (starts.isEmpty) return null;
  // Darkness (255 - mean) per row of each window, over the rows any fitted line or gap can reach.
  final top = math.max(0, (last.y.first - 2 * u - 0.008 * (ref - x0 + 2 * u)).floor());
  final bottom = math.min(page.height, (last.y.last + 2 * u + 0.008 * (ref - x0 + 2 * u)).ceil() + 1);
  final profiles = [
    for (final x in starts)
      Float64List(bottom - top)..setAll(0, [
        for (var y = top; y < bottom; y++)
          () {
            var sum = 0;
            final o = y * page.width;
            for (var c = x; c < math.min(x + w, page.width); c++) {
              sum += page.pixels[o + c];
            }
            return 255 - sum / (math.min(x + w, page.width) - x);
          }(),
      ]),
  ];
  double row(Float64List p, int y) => y - top >= 0 && y - top < p.length ? p[y - top] : 0;
  double at(Float64List p, double y) => row(p, pyRound(y));

  int lines(Float64List p, List<double> ys) {
    final gaps = [
      at(p, ys.first - u / 2),
      for (var i = 0; i < 4; i++) at(p, (ys[i] + ys[i + 1]) / 2),
      at(p, ys.last + u / 2),
    ];
    var found = 0;
    for (var i = 0; i < 5; i++) {
      final r = pyRound(ys[i]);
      final dark = math.max(row(p, r - 1), math.max(row(p, r), row(p, r + 1)));
      if (dark - math.max(gaps[i], gaps[i + 1]) >= _lineContrast) found++;
    }
    return found;
  }

  // Most counting windows; among equal fits the one matching most lines, so a fit one line off (four of
  // five lines still match) loses to the true one.
  var best = (0, 0), bestEnd = x0, bestSlope = 0.0, bestOffset = 0.0;
  for (var si = 0; si <= 16; si++) {
    final slope = -0.008 + si * 0.001;
    for (var oi = 0; -u / 2 + oi * 0.5 < u / 2 + 0.01; oi++) {
      final offset = -u / 2 + oi * 0.5;
      var windows = 0, matched = 0;
      var end = x0;
      for (var k = 0; k < starts.length; k++) {
        final shift = offset + slope * (starts[k] + w / 2 - x0);
        final found = lines(profiles[k], [for (final y in last.y) y + shift]);
        if (found >= 4) {
          windows++;
          matched += found;
          end = (starts[k] + w).toDouble();
        }
      }
      if (windows > best.$1 || windows == best.$1 && matched > best.$2) {
        (best, bestEnd, bestSlope, bestOffset) = ((windows, matched), end, slope, offset);
      }
    }
  }
  final end = math.min(bestEnd, ref);
  if (end < x0 + 10) return null;
  final angle = math.atan(bestSlope) * 180 / math.pi;
  return ScanStaff(
    [
      ...staff.grid,
      for (var x = x0 + 10; x <= end; x += 10)
        StaffPoint(x, [for (final y in last.y) y + bestOffset + bestSlope * (x - x0)], angle),
    ],
    noteHeads: staff.noteHeads,
    recognitionStart: staff.recognitionStart,
  );
}

/// The centers of five dark rows spaced about [unit] apart around [cy], each dark over at least
/// half of columns [xa]..[xb] of [page]; null unless exactly one such run of five exists.
List<double>? _fiveLines(GrayImage page, double xa, double xb, double cy, double unit) {
  final a = math.max(xa.round(), 0), b = math.min(xb.round(), page.width);
  final y0 = math.max((cy - 3.5 * unit).round(), 0), y1 = math.min((cy + 3.5 * unit).round(), page.height);
  if (b - a < 10) return null;
  final centers = <double>[];
  var start = -1;
  for (var y = y0; y <= y1; y++) {
    var dark = 0;
    if (y < y1) {
      final o = y * page.width;
      for (var x = a; x < b; x++) {
        if (page.pixels[o + x] < 128) dark++;
      }
    }
    final line = y < y1 && dark * 2 >= b - a;
    if (line && start < 0) start = y;
    if (!line && start >= 0) {
      centers.add((start + y - 1) / 2);
      start = -1;
    }
  }
  List<double>? only;
  for (var i = 0; i + 5 <= centers.length; i++) {
    final run = centers.sublist(i, i + 5);
    var even = true;
    for (var k = 1; k < 5; k++) {
      if (((run[k] - run[k - 1]) - unit).abs() > 0.2 * unit) even = false;
    }
    if (!even) continue;
    if (only != null) return null;
    only = run;
  }
  return only;
}

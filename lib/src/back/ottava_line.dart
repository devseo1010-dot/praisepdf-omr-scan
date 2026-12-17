/// The 8va/8vb lines the page draws that OCR misses: an 8 with its small letters, and dashes running on from it.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../types.dart';
import 'cv_lite.dart';
import 'page_layout.dart';

typedef _Blob = ({int label, double x0, double x1, double y0, double y1});

/// The lines over ([above]) or under staff [st] in image pixels: the left and right of each one's 8, and the right end
/// of its dashes. Between two staves the hook at its end tells whose it is, else the nearer of the page's [staves].
List<(double, double, double)> drawnOttavas(
  GrayImage page,
  BackStaff st,
  List<ScanStaff> staves, {
  required bool above,
}) {
  final out = <(double, double, double)>[];
  // Small print fades to a light grey (기쁘다 p11); at that level the paper's own specks would break up a black line.
  for (final level in const [200, 225]) {
    for (final line in _drawn(page, st, staves, above, level)) {
      final i = out.indexWhere((o) => o.$1 < line.$3 && line.$1 < o.$3);
      if (i < 0) {
        out.add(line);
      } else if (line.$3 > out[i].$3) {
        out[i] = (out[i].$1, out[i].$2, line.$3);
      }
    }
  }
  return out;
}

/// [drawnOttavas] with ink darker than [level].
List<(double, double, double)> _drawn(GrayImage page, BackStaff st, List<ScanStaff> staves, bool above, int level) {
  final u = st.unit;
  final y0 = (above ? st.minY - 8 * u : st.maxY + 0.5 * u).round().clamp(0, page.height).toInt();
  final y1 = (above ? st.minY - 0.5 * u : st.maxY + 8 * u).round().clamp(0, page.height).toInt();
  final x0 = st.minX.floor().clamp(0, page.width).toInt(), x1 = st.maxX.ceil().clamp(0, page.width).toInt();
  final w = x1 - x0, h = y1 - y0;
  if (w <= 0 || h < 2 * u) return const [];
  final ink = Uint8List(w * h);
  for (var y = 0; y < h; y++) {
    for (var x = 0; x < w; x++) {
      if (page.pixels[(y0 + y) * page.width + x0 + x] < level) ink[y * w + x] = 1;
    }
  }
  final (:labels, :components) = connectedComponents(ink, w, h);
  final blobs = <_Blob>[
    for (final c in components)
      (label: c.label, x0: c.x.toDouble(), x1: c.right + 1.0, y0: c.y.toDouble(), y1: c.bottom + 1.0),
  ];
  final dashes = [
    for (final b in blobs)
      if (b.x1 - b.x0 >= 0.3 * u && b.x1 - b.x0 <= 1.8 * u && b.y1 - b.y0 <= math.max(3, 0.5 * u)) b,
  ]..sort((a, b) => a.x0.compareTo(b.x0));
  final used = <int>{};
  final out = <(double, double, double)>[];
  for (final first in dashes) {
    if (used.contains(first.label)) continue;
    final run = [first];
    var steps = 0.0;
    double middle(_Blob b) => (b.x0 + b.x1) / 2;
    for (final next in dashes) {
      final last = run.last;
      if (next.x0 <= last.x1 || ((next.y0 + next.y1) - (last.y0 + last.y1)).abs() > 0.5 * u) continue;
      final step = middle(next) - middle(last);
      if (run.length > 1) {
        // A dash or two can have faded away.
        final period = steps / (run.length - 1);
        final missed = (step / period).round().clamp(1, 3);
        if (step > 3.3 * period) break;
        if ((step - missed * period).abs() > 0.3 * period) continue;
        steps += step / missed;
      } else {
        if (step > 3 * u) break;
        steps = step;
      }
      run.add(next);
    }
    if (run.length < 4) continue;
    used.addAll(run.map((b) => b.label));
    final row = (first.y0 + first.y1) / 2;
    // The hook at the end points at the notes; without one the line is the nearest staff's.
    final last = run.last, end = (last.y0 + last.y1) / 2;
    final reach = run.length > 1 ? 1.5 * steps / (run.length - 1) : u;
    bool? down;
    for (final b in blobs) {
      if (b.label == last.label || b.x0 < last.x0 || b.x0 > last.x1 + reach || b.x1 - b.x0 > 2.5 * u) continue;
      final up = end - b.y0, under = b.y1 - end;
      if (math.max(up, under) < 0.4 * u || math.max(up, under) > 2 * u || math.min(up, under) > 0.35 * u) continue;
      down = under > up;
    }
    if (down != null && down != above) continue;
    final away = above ? st.minY - (y0 + row) : y0 + row - st.maxY;
    if (staves.any((o) {
      if (o.maxX <= x0 + first.x0 || o.minX >= x0 + last.x1) return false;
      final over = o.minY - (y0 + row), below = y0 + row - o.maxY;
      final gap = down == null
          ? math.max(over, below)
          : down
          ? over
          : below;
      return gap > -u && gap < away - 0.1 * u;
    })) {
      continue;
    }
    for (final b in blobs) {
      // The 8 stands on both sides of the dashes' row, alone or grown together with its letters, and now and then with
      // an accent over it.
      final wide = b.x1 - b.x0;
      if (wide < 0.6 * u || wide > 4 * u || b.x1 > first.x0 + 0.3 * u || first.x0 - b.x0 > 5 * u) continue;
      if (row - b.y0 < 0.1 * u || row - b.y0 > 4 * u || b.y1 - row < 0.3 * u || b.y1 - row > 1.8 * u) continue;
      if (!_loopUnder(labels, w, b, row - 0.3 * u, u)) continue;
      out.add((x0 + b.x0, x0 + b.x1, x0 + run.last.x1));
      break;
    }
  }
  return out;
}

/// Whether the left part of [b] closes a loop around paper whose middle lies under [y]: the lower half of an 8.
bool _loopUnder(Int32List labels, int w, _Blob b, double y, double u) {
  final bx = b.x0.toInt(), by = b.y0.toInt();
  final bw = math.min(b.x1 - b.x0, 1.8 * u).round() + 2, bh = (b.y1 - b.y0).round() + 2;
  bool ink(int i, int j) {
    final x = bx + i - 1, yy = by + j - 1;
    return i > 0 && j > 0 && i < bw - 1 && j < bh - 1 && labels[yy * w + x] == b.label;
  }

  final seen = Uint8List(bw * bh);
  for (var start = 0; start < bw * bh; start++) {
    if (seen[start] != 0 || ink(start % bw, start ~/ bw)) continue;
    var outside = false, n = 0, sum = 0;
    final stack = [start];
    seen[start] = 1;
    while (stack.isNotEmpty) {
      final o = stack.removeLast(), i = o % bw, j = o ~/ bw;
      if (i == 0 || j == 0 || i == bw - 1 || j == bh - 1) outside = true;
      n++;
      sum += j;
      for (final (di, dj) in const [(1, 0), (-1, 0), (0, 1), (0, -1)]) {
        final a = i + di, c = j + dj;
        if (a < 0 || c < 0 || a >= bw || c >= bh || seen[c * bw + a] != 0 || ink(a, c)) continue;
        seen[c * bw + a] = 1;
        stack.add(c * bw + a);
      }
    }
    if (!outside && n >= 2 && by - 1 + sum / n > y) return true;
  }
  return false;
}

// OpenCV, numpy and Pillow operations homr relies on, over flat buffers, written to give the same
// numbers as cv2 4.14 / numpy 2.5 / Pillow 12.3 on arm64. test/front/cv_test.dart diffs every function here
// against values dumped from the real libraries (bench/dump_front.py cv).
import 'dart:math' as math;
import 'dart:typed_data';

import '../types.dart';

/// cv2.error: homr's callers treat it differently from other failures.
class CvError implements Exception {
  final String message;
  CvError(this.message);
  @override
  String toString() => 'CvError: $message';
}

final Float32List _fl = Float32List(1);

/// Rounds to float32. C float arithmetic is reproduced by applying this after every operation.
@pragma('vm:prefer-inline')
double f32(double x) {
  _fl[0] = x;
  return _fl[0];
}

/// cvRound / numpy rint: round half to even.
@pragma('vm:prefer-inline')
int roundEven(double x) {
  final r = x.floorToDouble();
  final d = x - r;
  if (d < 0.5) return r.toInt();
  if (d > 0.5) return r.toInt() + 1;
  final i = r.toInt();
  return i.isEven ? i : i + 1;
}

double rint(double x) {
  final r = x.floorToDouble();
  final d = x - r;
  if (d < 0.5) return r;
  if (d > 0.5) return r + 1;
  return (r % 2 == 0) ? r : r + 1;
}

// ---- numpy ----

double _pairwise(List<double> a, int start, int n) {
  if (n < 8) {
    var res = 0.0;
    for (var i = 0; i < n; i++) {
      res += a[start + i];
    }
    return res;
  }
  if (n <= 128) {
    final r = List<double>.generate(8, (i) => a[start + i]);
    var i = 8;
    for (; i < n - (n % 8); i += 8) {
      for (var k = 0; k < 8; k++) {
        r[k] += a[start + i + k];
      }
    }
    var res = ((r[0] + r[1]) + (r[2] + r[3])) + ((r[4] + r[5]) + (r[6] + r[7]));
    for (; i < n; i++) {
      res += a[start + i];
    }
    return res;
  }
  var n2 = n ~/ 2;
  n2 -= n2 % 8;
  return _pairwise(a, start, n2) + _pairwise(a, start + n2, n - n2);
}

/// np.sum over doubles: the first element plus the pairwise sum of the others.
double npSum(List<double> a) => a.isEmpty ? 0.0 : a[0] + _pairwise(a, 1, a.length - 1);

double npMean(List<double> a) => a.isEmpty ? double.nan : npSum(a) / a.length;

double npStd(List<double> a) {
  final m = npMean(a);
  return math.sqrt(npSum([for (final v in a) (v - m) * (v - m)]) / a.length);
}

double npMedian(List<double> a) {
  final s = [...a]..sort();
  final n = s.length;
  return n.isOdd ? s[n ~/ 2] : (s[n ~/ 2 - 1] + s[n ~/ 2]) / 2;
}

/// np.argsort with its default (not stable) quicksort, so equal values land where numpy puts them.
Int32List npArgsort(List<double> v) {
  const small = 15; // measured against numpy 2.5.4
  final t = Int32List(v.length);
  for (var i = 0; i < v.length; i++) {
    t[i] = i;
  }
  if (v.length < 2) return t;
  void swap(int a, int b) {
    final x = t[a];
    t[a] = t[b];
    t[b] = x;
  }

  final stack = <int>[];
  var pl = 0, pr = v.length - 1;
  while (true) {
    while (pr - pl > small) {
      final pm = pl + ((pr - pl) >> 1);
      if (v[t[pm]] < v[t[pl]]) swap(pm, pl);
      if (v[t[pr]] < v[t[pm]]) swap(pr, pm);
      if (v[t[pm]] < v[t[pl]]) swap(pm, pl);
      final vp = v[t[pm]];
      var pi = pl, pj = pr - 1;
      swap(pm, pj);
      for (;;) {
        do {
          pi++;
        } while (v[t[pi]] < vp);
        do {
          pj--;
        } while (vp < v[t[pj]]);
        if (pi >= pj) break;
        swap(pi, pj);
      }
      swap(pi, pr - 1);
      if (pi - pl < pr - pi) {
        stack
          ..add(pi + 1)
          ..add(pr);
        pr = pi - 1;
      } else {
        stack
          ..add(pl)
          ..add(pi - 1);
        pl = pi + 1;
      }
    }
    for (var pi = pl + 1; pi <= pr; pi++) {
      final vi = t[pi];
      final vp = v[vi];
      var pj = pi;
      while (pj > pl && vp < v[t[pj - 1]]) {
        t[pj] = t[pj - 1];
        pj--;
      }
      t[pj] = vi;
    }
    if (stack.isEmpty) break;
    pr = stack.removeLast();
    pl = stack.removeLast();
  }
  return t;
}

/// Python's sorted(): stable. [reverse] keeps equal items in their original order, as Python does.
List<T> pySorted<T>(Iterable<T> items, double Function(T) key, {bool reverse = false}) {
  final list = items.toList();
  final keys = [for (final e in list) key(e)];
  final idx = List<int>.generate(list.length, (i) => i);
  idx.sort((a, b) {
    final c = reverse ? keys[b].compareTo(keys[a]) : keys[a].compareTo(keys[b]);
    return c != 0 ? c : a - b;
  });
  return [for (final i in idx) list[i]];
}

// ---- color ----

/// cv2.cvtColor BGR → gray, interleaved source.
GrayImage bgrToGray(Uint8List bgr, int width, int height) {
  final out = Uint8List(width * height);
  for (var i = 0, j = 0; i < out.length; i++, j += 3) {
    out[i] = (bgr[j] * 3735 + bgr[j + 1] * 19235 + bgr[j + 2] * 9798 + 16384) >> 15;
  }
  return GrayImage(width, height, out);
}

final Int32List _sdivTable = () {
  final t = Int32List(256);
  for (var i = 1; i < 256; i++) {
    t[i] = roundEven((255 << 12) / i);
  }
  return t;
}();

/// Saturation of cv2.COLOR_RGB2HSV for one 8-bit pixel; value is max(r, g, b).
@pragma('vm:prefer-inline')
int hsvSaturation(int r, int g, int b) {
  final v = math.max(math.max(r, g), b), m = math.min(math.min(r, g), b);
  return ((v - m) * _sdivTable[v] + 2048) >> 12;
}

// ---- threshold, histogram ----

Int32List histogram(Uint8List data, {int stride = 1, int offset = 0}) {
  final h = Int32List(256);
  for (var i = offset; i < data.length; i += stride) {
    h[data[i]]++;
  }
  return h;
}

GrayImage thresholdBinary(GrayImage src, int thresh, int maxval) {
  final out = Uint8List(src.pixels.length);
  final s = src.pixels;
  for (var i = 0; i < s.length; i++) {
    if (s[i] > thresh) out[i] = maxval;
  }
  return GrayImage(src.width, src.height, out);
}

// ---- morphology ----

/// cv2.getStructuringElement(MORPH_ELLIPSE, (width, height)), row by row.
List<List<int>> ellipseKernel(int width, int height) {
  final r = height ~/ 2, c = width ~/ 2;
  final inv = r != 0 ? 1.0 / (r * r) : 0.0;
  return [
    for (var i = 0; i < height; i++)
      () {
        final row = List<int>.filled(width, 0);
        final dy = i - r;
        if (dy.abs() <= r) {
          final dx = roundEven(c * math.sqrt((r * r - dy * dy) * inv));
          final j1 = math.max(c - dx, 0), j2 = math.min(c + dx + 1, width);
          for (var j = j1; j < j2; j++) {
            row[j] = 1;
          }
        }
        return row;
      }(),
  ];
}

/// One 1-D min/max pass over a whole image; outside pixels do not count.
void _slidePass(
  Uint8List src,
  Uint8List dst,
  int len,
  int lines,
  int step,
  int lineStep,
  int size,
  int anchor,
  bool isMax,
) {
  final deque = Int32List(len + 1);
  final after = size - 1 - anchor;
  for (var l = 0; l < lines; l++) {
    final base = l * lineStep;
    var head = 0, tail = 0, next = 0;
    for (var i = 0; i < len; i++) {
      final hi = math.min(i + after, len - 1);
      for (; next <= hi; next++) {
        final v = src[base + next * step];
        while (tail > head) {
          final w = src[base + deque[tail - 1] * step];
          if (isMax ? w <= v : w >= v) {
            tail--;
          } else {
            break;
          }
        }
        deque[tail++] = next;
      }
      while (deque[head] < i - anchor) {
        head++;
      }
      dst[base + i * step] = src[base + deque[head] * step];
    }
  }
}

GrayImage _morphRect(GrayImage src, int kw, int kh, bool isMax) {
  final w = src.width, h = src.height;
  final tmp = Uint8List(w * h), out = Uint8List(w * h);
  _slidePass(src.pixels, tmp, w, h, 1, w, kw, kw ~/ 2, isMax);
  _slidePass(tmp, out, h, w, w, 1, kh, kh ~/ 2, isMax);
  return GrayImage(w, h, out);
}

/// cv2.erode with a full rectangle, default anchor and border. [binary]: every pixel is 0 or 255, which
/// allows a faster pass with the same result.
GrayImage erodeRect(GrayImage src, int kw, int kh, {bool binary = false}) =>
    binary ? _morphBinary(src, kw, kh, false) : _morphRect(src, kw, kh, false);

/// cv2.dilate with a full rectangle, default anchor and border. [binary] as in [erodeRect].
GrayImage dilateRect(GrayImage src, int kw, int kh, {bool binary = false}) =>
    binary ? _morphBinary(src, kw, kh, true) : _morphRect(src, kw, kh, true);

/// [_morphRect] on a 0/255 image, row by row: a pixel takes the other value if that value occurs in its
/// window (dilate: 255 wins, erode: 0 wins). Tracks, per position, the last row or column holding it.
GrayImage _morphBinary(GrayImage src, int kw, int kh, bool isMax) {
  final out = GrayImage(src.width, src.height, Uint8List.fromList(src.pixels));
  morphBinaryInPlace(out, Uint8List(src.width * src.height), kw, kh, isMax);
  return out;
}

/// [dilateRect] ([isMax]) or [erodeRect] of a 0/255 [image] written back into it; [tmp] is a buffer of its size.
void morphBinaryInPlace(GrayImage image, Uint8List tmp, int kw, int kh, bool isMax) {
  final w = image.width, h = image.height;
  final win = isMax ? 255 : 0, lose = 255 - win;
  final s = image.pixels, out = image.pixels;
  final ax = kw ~/ 2, bx = kw - 1 - ax, ay = kh ~/ 2, by = kh - 1 - ay;
  for (var y = 0; y < h; y++) {
    final base = y * w;
    var last = -1 << 30, next = 0;
    for (var x = 0; x < w; x++) {
      final hi = x + bx < w ? x + bx : w - 1;
      for (; next <= hi; next++) {
        if (s[base + next] == win) last = next;
      }
      tmp[base + x] = last >= x - ax ? win : lose;
    }
  }
  final last = Int32List(w)..fillRange(0, w, -1 << 30);
  var next = 0;
  for (var y = 0; y < h; y++) {
    final hi = y + by < h ? y + by : h - 1;
    for (; next <= hi; next++) {
      final row = next * w;
      for (var x = 0; x < w; x++) {
        if (tmp[row + x] == win) last[x] = next;
      }
    }
    final base = y * w, lo = y - ay;
    for (var x = 0; x < w; x++) {
      out[base + x] = last[x] >= lo ? win : lose;
    }
  }
}

/// cv2.dilate with any small kernel; the anchor is the kernel's center.
GrayImage dilate(GrayImage src, List<List<int>> kernel) {
  final w = src.width, h = src.height, s = src.pixels;
  final kh = kernel.length, kw = kernel[0].length, ax = kw ~/ 2, ay = kh ~/ 2;
  final dx = <int>[], dy = <int>[];
  for (var y = 0; y < kh; y++) {
    for (var x = 0; x < kw; x++) {
      if (kernel[y][x] != 0) {
        dx.add(ax - x);
        dy.add(ay - y);
      }
    }
  }
  final out = Uint8List(w * h);
  for (var y = 0, i = 0; y < h; y++) {
    for (var x = 0; x < w; x++, i++) {
      final v = s[i];
      if (v == 0) continue;
      for (var k = 0; k < dx.length; k++) {
        final xx = x + dx[k], yy = y + dy[k];
        if (xx < 0 || yy < 0 || xx >= w || yy >= h) continue;
        final o = yy * w + xx;
        if (out[o] < v) out[o] = v;
      }
    }
  }
  return GrayImage(w, h, out);
}

// ---- contours ----

/// One border from [findContours]: x,y pairs, and the point count.
class Contour {
  final Int32List xy;
  Contour(this.xy);
  int get length => xy.length ~/ 2;
}

const _dx8 = [1, 1, 0, -1, -1, -1, 0, 1];
const _dy8 = [0, -1, -1, -1, 0, 1, 1, 1];

class _Node {
  final Int32List xy;
  final bool isHole;
  final _Node? parent;
  _Node? firstChild; // newest first, as OpenCV inserts them
  _Node? nextSibling;
  _Node(this.xy, this.isHole, this.parent);
}

/// cv2.findContours with CHAIN_APPROX_SIMPLE: RETR_TREE, or RETR_EXTERNAL when [external].
/// Contours, points and their order match OpenCV; the hierarchy is not returned.
List<Contour> findContours(GrayImage image, {bool external = false}) {
  final w = image.width + 2, h = image.height + 2;
  final img = Int32List(w * h);
  final src = image.pixels;
  for (var y = 0, i = 0; y < image.height; y++) {
    final row = (y + 1) * w + 1;
    for (var x = 0; x < image.width; x++, i++) {
      if (src[i] != 0) img[row + x] = 1;
    }
  }
  final deltas = Int32List(16);
  for (var i = 0; i < 16; i++) {
    deltas[i] = _dy8[i & 7] * w + _dx8[i & 7];
  }
  var buf = Int32List(4096);
  var nodes = <_Node?>[null, null]; // index by nbd; label 1 is the frame's
  final frame = _Node(Int32List(0), true, null);
  var nbd = 2;
  for (var y = 1; y < h - 1; y++) {
    final rowStart = y * w;
    var lnbdX = 0, lnbdY = y;
    var prev = 0;
    for (var x = 1; x < w - 1; x++) {
      final p = img[rowStart + x];
      if (p == prev) continue;
      var isHole = false;
      var start = false;
      if (prev == 0 && p == 1) {
        start = true;
      } else if (p == 0 && prev >= 1) {
        start = true;
        isHole = true;
      }
      if (start && external && (isHole || img[lnbdY * w + lnbdX] > 0)) start = false;
      if (start) {
        final _Node parent;
        if (external || lnbdX <= 0) {
          parent = frame;
        } else {
          final lval = img[lnbdY * w + lnbdX].abs();
          var par = nodes[lval] ?? frame;
          if (par.isHole == isHole) par = par.parent ?? frame;
          parent = par;
        }
        final ox = x - (isHole ? 1 : 0);
        lnbdX = ox;
        lnbdY = y;
        // Border following, OpenCV's icvFetchContour.
        final i0 = rowStart + ox;
        var n = 0;
        var px = ox - 1, py = y - 1;
        var s = isHole ? 0 : 4;
        var sEnd = s;
        var i1 = 0;
        do {
          s = (s - 1) & 7;
          i1 = i0 + deltas[s];
        } while (img[i1] == 0 && s != sEnd);
        if (s == sEnd) {
          img[i0] = -nbd;
          buf[n++] = px;
          buf[n++] = py;
        } else {
          var i3 = i0;
          var prevS = s ^ 4;
          for (;;) {
            sEnd = s;
            var i4 = 0;
            while (s < 15) {
              s++;
              i4 = i3 + deltas[s];
              if (img[i4] != 0) break;
            }
            s &= 7;
            if (s >= 1 && s - 1 < sEnd) {
              img[i3] = -nbd;
            } else if (img[i3] == 1) {
              img[i3] = nbd;
            }
            if (s != prevS) {
              if (n + 2 > buf.length) buf = Int32List(buf.length * 2)..setAll(0, buf);
              buf[n++] = px;
              buf[n++] = py;
              prevS = s;
            }
            px += _dx8[s];
            py += _dy8[s];
            if (i4 == i0 && i3 == i1) break;
            i3 = i4;
            s = (s + 4) & 7;
          }
        }
        final node = _Node(
          Int32List.fromList(Int32List.sublistView(buf, 0, n)),
          isHole,
          identical(parent, frame) ? frame : parent,
        );
        node.nextSibling = parent.firstChild;
        parent.firstChild = node;
        nodes.add(node);
        nbd++;
        prev = img[rowStart + x];
        continue;
      }
      prev = p;
      if (prev != 0 && prev != 1) lnbdX = x;
    }
  }
  // Pre-order walk.
  final out = <Contour>[];
  final stack = <_Node>[];
  for (_Node? c = frame.firstChild; c != null;) {
    out.add(Contour(c.xy));
    if (c.firstChild != null) {
      stack.add(c);
      c = c.firstChild;
    } else {
      while (c != null && c.nextSibling == null) {
        c = stack.isEmpty ? null : stack.removeLast();
      }
      c = c?.nextSibling;
    }
  }
  return out;
}

/// cv2.contourArea.
double contourArea(Contour c) {
  final n = c.length, p = c.xy;
  if (n < 3) return 0;
  var a = 0.0;
  var px = p[2 * n - 2].toDouble(), py = p[2 * n - 1].toDouble();
  for (var i = 0; i < n; i++) {
    final x = p[2 * i].toDouble(), y = p[2 * i + 1].toDouble();
    a += px * y - py * x;
    px = x;
    py = y;
  }
  return (a * 0.5).abs();
}

/// cv2.boundingRect on integer points: x, y, w, h.
List<int> boundingRect(Int32List xy) {
  if (xy.isEmpty) return [0, 0, 0, 0];
  var x0 = xy[0], x1 = xy[0], y0 = xy[1], y1 = xy[1];
  for (var i = 2; i < xy.length; i += 2) {
    final x = xy[i], y = xy[i + 1];
    if (x < x0) x0 = x;
    if (x > x1) x1 = x;
    if (y < y0) y0 = y;
    if (y > y1) y1 = y;
  }
  return [x0, y0, x1 - x0 + 1, y1 - y0 + 1];
}

// ---- rotated rectangles ----

/// cv::RotatedRect values as float32 numbers held in doubles: cx, cy, w, h, angle.
class RRect {
  final double cx, cy, w, h, angle;
  const RRect(this.cx, this.cy, this.w, this.h, this.angle);
}

int _sklansky(
  Int32List px,
  Int32List py,
  Int32List order,
  int start,
  int end,
  Int32List stack,
  int stackBase,
  int nsign,
  int sign2,
) {
  final incr = end > start ? 1 : -1;
  var pprev = start, pcur = pprev + incr, pnext = pcur + incr;
  var size = 3;
  if (start == end || (px[order[start]] == px[order[end]] && py[order[start]] == py[order[end]])) {
    stack[stackBase] = start;
    return 1;
  }
  stack[stackBase] = pprev;
  stack[stackBase + 1] = pcur;
  stack[stackBase + 2] = pnext;
  end += incr;
  while (pnext != end) {
    final cury = py[order[pcur]], nexty = py[order[pnext]];
    final by = nexty - cury;
    if (by.sign != nsign) {
      final ax = px[order[pcur]] - px[order[pprev]];
      final bx = px[order[pnext]] - px[order[pcur]];
      final ay = cury - py[order[pprev]];
      final convexity = ay * bx - ax * by;
      if (convexity.sign == sign2 && (ax != 0 || ay != 0)) {
        pprev = pcur;
        pcur = pnext;
        pnext += incr;
        stack[stackBase + size] = pnext;
        size++;
      } else if (pprev == start) {
        pcur = pnext;
        stack[stackBase + 1] = pcur;
        pnext += incr;
        stack[stackBase + 2] = pnext;
      } else {
        stack[stackBase + size - 2] = pnext;
        pcur = pprev;
        pprev = stack[stackBase + size - 4];
        size--;
      }
    } else {
      pnext += incr;
      stack[stackBase + size - 1] = pnext;
    }
  }
  return size - 1;
}

/// cv2.convexHull(points, clockwise=false): indices into the point list, in OpenCV's order.
Int32List convexHullIndices(Int32List xy) {
  final total = xy.length ~/ 2;
  final px = Int32List(total), py = Int32List(total);
  for (var i = 0; i < total; i++) {
    px[i] = xy[2 * i];
    py[i] = xy[2 * i + 1];
  }
  final idx = List<int>.generate(total, (i) => i);
  idx.sort((a, b) {
    final c = px[a] - px[b];
    if (c != 0) return c;
    final d = py[a] - py[b];
    return d != 0 ? d : a - b;
  });
  final order = Int32List.fromList(idx);
  var miny = 0, maxy = 0;
  for (var i = 1; i < total; i++) {
    final y = py[order[i]];
    if (py[order[miny]] > y) miny = i;
    if (py[order[maxy]] < y) maxy = i;
  }
  final stack = Int32List(total + 2);
  final hull = Int32List(total);
  var nout = 0;
  if (px[order[0]] == px[order[total - 1]] && py[order[0]] == py[order[total - 1]]) {
    hull[nout++] = order[0];
    return hull.sublist(0, nout);
  }
  // upper half; not clockwise, so left and right swap
  final tl0 = _sklansky(px, py, order, 0, maxy, stack, 0, -1, 1);
  final tr0 = _sklansky(px, py, order, total - 1, maxy, stack, tl0, -1, -1);
  final tlBase = tl0, tlCount = tr0, trBase = 0, trCount = tl0;
  for (var i = 0; i < tlCount - 1; i++) {
    hull[nout++] = order[stack[tlBase + i]];
  }
  for (var i = trCount - 1; i > 0; i--) {
    hull[nout++] = order[stack[trBase + i]];
  }
  final stopIdx = trCount > 2 ? stack[trBase + 1] : (tlCount > 2 ? stack[tlBase + tlCount - 2] : -1);
  // lower half
  var blCount = _sklansky(px, py, order, 0, miny, stack, 0, 1, -1);
  var brCount = _sklansky(px, py, order, total - 1, miny, stack, blCount, 1, 1);
  final blBase = 0, brBase = blCount;
  if (stopIdx >= 0) {
    final check = blCount > 2 ? stack[blBase + 1] : (blCount + brCount > 2 ? stack[brBase + 2 - blCount] : -1);
    if (check == stopIdx ||
        (check >= 0 && px[order[check]] == px[order[stopIdx]] && py[order[check]] == py[order[stopIdx]])) {
      blCount = math.min(blCount, 2);
      brCount = math.min(brCount, 2);
    }
  }
  for (var i = 0; i < blCount - 1; i++) {
    hull[nout++] = order[stack[blBase + i]];
  }
  for (var i = brCount - 1; i > 0; i--) {
    hull[nout++] = order[stack[brBase + i]];
  }
  if (nout >= 3) {
    var minIdx = 0, maxIdx = 0, lt = 0;
    for (var i = 1; i < nout; i++) {
      final v = hull[i];
      if (hull[i - 1] < v) lt++;
      if (lt > 1 && lt <= i - 2) break;
      if (v < hull[minIdx]) minIdx = i;
      if (v > hull[maxIdx]) maxIdx = i;
    }
    final mmdist = (maxIdx - minIdx).abs();
    if ((mmdist == 1 || mmdist == nout - 1) && (lt <= 1 || lt >= nout - 2)) {
      final ascending = (maxIdx + 1) % nout == minIdx;
      final i0 = ascending ? minIdx : maxIdx;
      var j = i0;
      if (i0 > 0) {
        var i = 0;
        for (; i < nout; i++) {
          final cur = stack[i] = hull[j];
          final nj = j + 1 < nout ? j + 1 : 0;
          final next = hull[nj];
          if (i < nout - 1 && (ascending != (cur < next))) break;
          j = nj;
        }
        if (i == nout) {
          for (var k = 0; k < nout; k++) {
            hull[k] = stack[k];
          }
        }
      }
    }
  }
  return hull.sublist(0, nout);
}

/// cv2.minAreaRect on integer points.
RRect minAreaRect(Int32List xy) {
  if (xy.isEmpty) return const RRect(0, 0, 0, 0, 0);
  final hull = convexHullIndices(xy);
  final n = hull.length;
  final ptx = Float64List(n), pty = Float64List(n);
  for (var i = 0; i < n; i++) {
    ptx[i] = f32(xy[2 * hull[i]].toDouble());
    pty[i] = f32(xy[2 * hull[i] + 1].toDouble());
  }
  if (n > 2) return _calipers(ptx, pty, n);
  if (n == 2) {
    final cx = f32(f32(ptx[0] + ptx[1]) * 0.5), cy = f32(f32(pty[0] + pty[1]) * 0.5);
    final dx = f32(ptx[1] - ptx[0]), dy = f32(pty[1] - pty[0]);
    var w = f32(math.sqrt(dx * dx + dy * dy)), h = 0.0;
    var angle = math.atan2(dy, dx) * 180 / math.pi;
    while (angle >= 0) {
      angle -= 90;
      final t = w;
      w = h;
      h = t;
    }
    while (angle < -90) {
      angle += 90;
      final t = w;
      w = h;
      h = t;
    }
    return RRect(cx, cy, w, h, f32(angle));
  }
  return RRect(ptx[0], pty[0], 0, 0, -90);
}

RRect _calipers(Float64List px, Float64List py, int n) {
  final vx = Float64List(n), vy = Float64List(n), inv = Float64List(n);
  var left = 0, bottom = 0, right = 0, top = 0;
  var leftX = px[0], rightX = px[0], topY = py[0], bottomY = py[0];
  var p0x = px[0], p0y = py[0];
  for (var i = 0; i < n; i++) {
    if (p0x < leftX) {
      leftX = p0x;
      left = i;
    }
    if (p0x > rightX) {
      rightX = p0x;
      right = i;
    }
    if (p0y > topY) {
      topY = p0y;
      top = i;
    }
    if (p0y < bottomY) {
      bottomY = p0y;
      bottom = i;
    }
    final j = i + 1 < n ? i + 1 : 0;
    final dx = px[j] - p0x, dy = py[j] - p0y;
    vx[i] = f32(dx);
    vy[i] = f32(dy);
    inv[i] = f32(1.0 / math.sqrt(dx * dx + dy * dy));
    p0x = px[j];
    p0y = py[j];
  }
  var a = 1.0, b = 0.0; // minAreaRect passes orientation 1 for its counterclockwise hull
  final seq = [bottom, right, top, left];
  var minArea = 3.4028234663852886e38;
  var bestLeft = 0, bestBottom = 0;
  var bestA = 0.0, bestB = 0.0, bestW = 0.0, bestH = 0.0;
  final rx = Float64List(4), ry = Float64List(4);
  for (var k = 0; k < n; k++) {
    rx[0] = vx[seq[0]];
    ry[0] = vy[seq[0]];
    rx[1] = vy[seq[1]];
    ry[1] = -vx[seq[1]];
    rx[2] = -vx[seq[2]];
    ry[2] = -vy[seq[2]];
    rx[3] = -vy[seq[3]];
    ry[3] = vx[seq[3]];
    var main = 0;
    for (var i = 1; i < 4; i++) {
      // firstVecIsRight(r[i], r[main])
      if (ry[i] * rx[main] - f32(rx[i] * ry[main]) < 0) main = i;
    }
    final pi = seq[main];
    final lx = f32(vx[pi] * inv[pi]), ly = f32(vy[pi] * inv[pi]);
    switch (main) {
      case 0:
        a = lx;
        b = ly;
      case 1:
        a = ly;
        b = -lx;
      case 2:
        a = -lx;
        b = -ly;
      case 3:
        a = -ly;
        b = lx;
    }
    seq[main] = seq[main] + 1 == n ? 0 : seq[main] + 1;
    var dx = f32(px[seq[1]] - px[seq[3]]), dy = f32(py[seq[1]] - py[seq[3]]);
    final width = f32(dx * a + f32(dy * b));
    dx = f32(px[seq[2]] - px[seq[0]]);
    dy = f32(py[seq[2]] - py[seq[0]]);
    final height = f32(-dx * b + f32(dy * a));
    final area = f32(width * height);
    if (area <= minArea) {
      minArea = area;
      bestLeft = seq[3];
      bestA = a;
      bestW = width;
      bestB = b;
      bestH = height;
      bestBottom = seq[0];
    }
  }
  final a1 = bestA, b1 = bestB, a2 = -bestB, b2 = bestA;
  final c1 = f32(a1 * px[bestLeft] + f32(py[bestLeft] * b1));
  final c2 = f32(a2 * px[bestBottom] + f32(py[bestBottom] * b2));
  final idet = f32(1.0 / f32(a1 * b2 - f32(a2 * b1)));
  final ox = f32(f32(c1 * b2 - f32(c2 * b1)) * idet);
  final oy = f32(f32(a1 * c2 - f32(a2 * c1)) * idet);
  final o1x = f32(a1 * bestW), o1y = f32(b1 * bestW);
  final o2x = f32(a2 * bestH), o2y = f32(b2 * bestH);
  final cx = f32(ox + f32(o1x + o2x) * 0.5);
  final cy = f32(oy + f32(o1y + o2y) * 0.5);
  var w = f32(math.sqrt(o2x * o2x + o2y * o2y));
  var h = f32(math.sqrt(o1x * o1x + o1y * o1y));
  double angle;
  if (o1x == 0 && o1y > 0) {
    final t = w;
    w = h;
    h = t;
    angle = -math.pi / 2;
  } else {
    angle = -math.atan2(o1x, o1y);
  }
  return RRect(cx, cy, w, h, f32(angle * 180 / math.pi));
}

/// cv2.boxPoints: four corners as float32 values, x then y.
Float64List boxPoints(double cxIn, double cyIn, double wIn, double hIn, double angleIn) {
  final cx = f32(cxIn), cy = f32(cyIn), w = f32(wIn), h = f32(hIn), angle = f32(angleIn);
  final rad = angle * math.pi / 180.0;
  final b = f32(f32(math.cos(rad)) * 0.5), a = f32(f32(math.sin(rad)) * 0.5);
  final ah = f32(a * h), bw = f32(b * w), bh = f32(b * h), aw = f32(a * w);
  return Float64List.fromList([
    f32(f32(cx - ah) - bw),
    f32(f32(cy + bh) - aw),
    f32(f32(cx + ah) - bw),
    f32(f32(cy - bh) - aw),
    f32(f32(cx + ah) + bw),
    f32(f32(cy - bh) + aw),
    f32(f32(cx - ah) + bw),
    f32(f32(cy + bh) + aw),
  ]);
}

/// The corners truncated to integers: `cv2.boxPoints(box).astype(np.int64)`.
Int32List boxPolygon(double cx, double cy, double w, double h, double angle) {
  final p = boxPoints(cx, cy, w, h, angle);
  return Int32List.fromList([for (final v in p) v.toInt()]);
}

/// cv2.pointPolygonTest(contour, integer point, False) >= 0. All callers pass integer points.
bool pointInPolygon(Int32List poly, int px, int py) {
  final total = poly.length ~/ 2;
  if (total == 0) return false;
  var counter = 0;
  var vx = poly[2 * total - 2], vy = poly[2 * total - 1];
  for (var i = 0; i < total; i++) {
    final v0x = vx, v0y = vy;
    vx = poly[2 * i];
    vy = poly[2 * i + 1];
    if ((v0y <= py && vy <= py) || (v0y > py && vy > py) || (v0x < px && vx < px)) {
      if (py == vy && (px == vx || (py == v0y && ((v0x <= px && px <= vx) || (vx <= px && px <= v0x))))) {
        return true;
      }
      continue;
    }
    var dist = (py - v0y) * (vx - v0x) - (px - v0x) * (vy - v0y);
    if (dist == 0) return true;
    if (vy < v0y) dist = -dist;
    if (dist > 0) counter++;
  }
  return counter.isOdd;
}

/// `any point of one inside the other`, homr's do_polygons_overlap.
bool polygonsOverlap(Int32List a, Int32List b) {
  for (var i = 0; i < a.length; i += 2) {
    if (pointInPolygon(b, a[i], a[i + 1])) return true;
  }
  for (var i = 0; i < b.length; i += 2) {
    if (pointInPolygon(a, b[i], b[i + 1])) return true;
  }
  return false;
}

final Float64List _sinTable = () {
  final t = Float64List(451);
  for (var i = 0; i <= 450; i++) {
    t[i] = f32((math.sin(i * math.pi / 180) * 1e7).roundToDouble() / 1e7); // the table in drawing.cpp has 7 decimals
  }
  // The table in drawing.cpp holds exact values at the axes.
  for (final i in [0, 180, 360]) {
    t[i] = 0;
  }
  for (final i in [90, 450]) {
    t[i] = 1;
  }
  t[270] = -1;
  return t;
}();

/// cv2.ellipse2Poly(center, axes, angle, 0, 360, 1): x,y pairs.
Int32List ellipse2Poly(int cx, int cy, int axA, int axB, int angleIn) {
  var angle = angleIn;
  while (angle < 0) {
    angle += 360;
  }
  while (angle > 360) {
    angle -= 360;
  }
  final alpha = _sinTable[angle], beta = _sinTable[angle <= 360 ? 450 - angle : 90];
  final out = <int>[];
  var prevX = -1 << 40, prevY = -1 << 40;
  final a = axA.toDouble(), b = axB.toDouble();
  for (var i = 0; i < 361; i++) {
    final x = a * _sinTable[450 - i], y = b * _sinTable[i];
    final ptx = roundEven(cx + x * beta - y * alpha);
    final pty = roundEven(cy + x * alpha + y * beta);
    if (ptx != prevX || pty != prevY) {
      out
        ..add(ptx)
        ..add(pty);
      prevX = ptx;
      prevY = pty;
    }
  }
  if (out.length == 2) {
    return Int32List.fromList([cx, cy, cx, cy]);
  }
  return Int32List.fromList(out);
}

/// `cv2.rotatedRectangleIntersection(a, b)[0] != INTERSECT_NONE`.
bool rectsIntersect(
  double acx,
  double acy,
  double aw,
  double ah,
  double aangle,
  double bcx,
  double bcy,
  double bw,
  double bh,
  double bangle,
) {
  // Measured: a rectangle with a zero side intersects nothing.
  if (aw == 0 || ah == 0 || bw == 0 || bh == 0) return false;
  final ax = f32(acx), ay = f32(acy), bx = f32(bcx), by = f32(bcy);
  final mx = f32(f32(ax + bx) / 2), my = f32(f32(ay + by) / 2);
  final p1 = boxPoints(f32(ax - mx), f32(ay - my), aw, ah, aangle),
      p2 = boxPoints(f32(bx - mx), f32(by - my), bw, bh, bangle);
  final area = math.max(f32(f32(aw) * f32(ah)), f32(f32(bw) * f32(bh)));
  final eps = f32(f32(1e-6) * area);
  var same = true;
  for (var i = 0; i < 8; i++) {
    if (f32(p1[i] - p2[i]).abs() > eps) {
      same = false;
      break;
    }
  }
  if (same) return true;
  final v1x = Float64List(4), v1y = Float64List(4), v2x = Float64List(4), v2y = Float64List(4);
  for (var i = 0; i < 4; i++) {
    final n = (i + 1) & 3;
    v1x[i] = f32(p1[2 * n] - p1[2 * i]);
    v1y[i] = f32(p1[2 * n + 1] - p1[2 * i + 1]);
    v2x[i] = f32(p2[2 * n] - p2[2 * i]);
    v2y[i] = f32(p2[2 * n + 1] - p2[2 * i + 1]);
  }
  for (var i = 0; i < 4; i++) {
    for (var j = 0; j < 4; j++) {
      final x21 = f32(p2[2 * j] - p1[2 * i]), y21 = f32(p2[2 * j + 1] - p1[2 * i + 1]);
      final vx1 = v1x[i], vy1 = v1y[i], vx2 = v2x[j], vy2 = v2y[j];
      final det = f32(f32(vx2 * vy1) - vx1 * vy2);
      if (det.abs() < 1e-12) continue;
      // Measured: the wheel divides by a rounded reciprocal; a true division gets 4 of 16305 real rectangle pairs wrong.
      final inv = f32(1 / det);
      final t1 = f32(f32(f32(vx2 * y21) - vy2 * x21) * inv);
      final t2 = f32(f32(f32(vx1 * y21) - vy1 * x21) * inv);
      if (t1.isInfinite || t2.isInfinite || t1.isNaN || t2.isNaN) continue;
      if (t1 >= 0 && t1 <= 1 && t2 >= 0 && t2 <= 1) return true;
    }
  }
  bool inside(Float64List pts, int i, Float64List q, Float64List vx, Float64List vy) {
    final x = pts[2 * i], y = pts[2 * i + 1];
    var pos = 0, neg = 0;
    for (var j = 0; j < 4; j++) {
      if (f32(vy[j] * f32(q[2 * j] - x)) >= f32(vx[j] * f32(q[2 * j + 1] - y))) {
        pos++;
      } else {
        neg++;
      }
    }
    return pos == 4 || neg == 4;
  }

  for (var i = 0; i < 4; i++) {
    if (inside(p1, i, p2, v2x, v2y)) return true;
  }
  for (var i = 0; i < 4; i++) {
    if (inside(p2, i, p1, v1x, v1y)) return true;
  }
  return false;
}

// ---- fitEllipse ----

/// One-sided Jacobi SVD least squares, min-norm: solves A x = b for an m×n matrix (row by row).
List<double> _svdSolve(Float64List a, int m, int n, Float64List b, {void Function(List<double> w)? onW}) {
  // Work on columns.
  final u = Float64List.fromList(a);
  final v = Float64List(n * n);
  for (var i = 0; i < n; i++) {
    v[i * n + i] = 1;
  }
  for (var sweep = 0; sweep < 60; sweep++) {
    var changed = false;
    for (var p = 0; p < n - 1; p++) {
      for (var q = p + 1; q < n; q++) {
        var alpha = 0.0, beta = 0.0, gamma = 0.0;
        for (var i = 0; i < m; i++) {
          final up = u[i * n + p], uq = u[i * n + q];
          alpha += up * up;
          beta += uq * uq;
          gamma += up * uq;
        }
        if (gamma.abs() <= 1e-15 * math.sqrt(alpha * beta) || gamma == 0) continue;
        changed = true;
        final zeta = (beta - alpha) / (2 * gamma);
        final t = zeta.sign / (zeta.abs() + math.sqrt(1 + zeta * zeta));
        final tt = zeta == 0 ? 1.0 : t;
        final c = 1 / math.sqrt(1 + tt * tt), s = c * tt;
        for (var i = 0; i < m; i++) {
          final up = u[i * n + p], uq = u[i * n + q];
          u[i * n + p] = c * up - s * uq;
          u[i * n + q] = s * up + c * uq;
        }
        for (var i = 0; i < n; i++) {
          final vp = v[i * n + p], vq = v[i * n + q];
          v[i * n + p] = c * vp - s * vq;
          v[i * n + q] = s * vp + c * vq;
        }
      }
    }
    if (!changed) break;
  }
  final w = Float64List(n);
  for (var j = 0; j < n; j++) {
    var s = 0.0;
    for (var i = 0; i < m; i++) {
      s += u[i * n + j] * u[i * n + j];
    }
    w[j] = math.sqrt(s);
  }
  onW?.call(w);
  var wsum = 0.0, wmax = 0.0;
  for (final x in w) {
    wsum += x;
    wmax = math.max(wmax, x);
  }
  final threshold = 2.220446049250313e-16 * wsum;
  final x = Float64List(n);
  for (var j = 0; j < n; j++) {
    if (w[j] <= threshold) continue;
    var d = 0.0;
    for (var i = 0; i < m; i++) {
      d += u[i * n + j] * b[i];
    }
    d /= w[j] * w[j];
    for (var i = 0; i < n; i++) {
      x[i] += d * v[i * n + j];
    }
  }
  return x;
}

/// cv2.fitEllipse on integer points. Least squares goes through a different (accurate) SVD, so
/// values match OpenCV to float32 rounding, not always bit for bit.
RRect fitEllipse(Int32List xy) {
  final n = xy.length ~/ 2;
  if (n < 5) throw CvError('fitEllipse: there should be at least 5 points');
  if (n == 5) {
    final d = _fitEllipseDirect(xy);
    if (d != null) return d;
  }
  return _fitEllipseNoDirect(xy);
}

/// OpenCV's fitEllipseDirect, which cv::fitEllipse uses for exactly 5 points. Null where OpenCV would retry with
/// random jitter and then fall back; this skips the jitter (it is random in OpenCV too) and falls back at once.
/// The 3x3 eigenvectors come from the characteristic cubic rather than OpenCV's Hessenberg QR, so the result can
/// differ from OpenCV in the last double bits before the float cast.
RRect? _fitEllipseDirect(Int32List xy) {
  final n = xy.length ~/ 2;
  var cx = 0.0, cy = 0.0;
  for (var i = 0; i < n; i++) {
    cx += xy[2 * i];
    cy += xy[2 * i + 1];
  }
  cx /= n;
  cy /= n;
  var s = 0.0;
  for (var i = 0; i < n; i++) {
    s += (xy[2 * i] - cx).abs() + (xy[2 * i + 1] - cy).abs();
  }
  const fltEps = 1.1920928955078125e-7, dblEps = 2.220446049250313e-16;
  final scale = 100.0 / (s > fltEps ? s : fltEps);
  final dm = List.generate(6, (_) => Float64List(6));
  for (var i = 0; i < n; i++) {
    final px = (xy[2 * i] - cx) * scale, py = (xy[2 * i + 1] - cy) * scale;
    final row = [px * px, px * py, py * py, px, py, 1.0];
    for (var a = 0; a < 6; a++) {
      for (var b = 0; b < 6; b++) {
        dm[a][b] += row[a] * row[b];
      }
    }
  }
  for (var a = 0; a < 6; a++) {
    for (var b = 0; b < 6; b++) {
      dm[a][b] *= 1.0 / n;
    }
  }
  double d(int a, int b) => dm[a][b];
  final ts =
      d(3, 3) * d(4, 4) * d(5, 5) -
      d(3, 3) * d(4, 5) * d(5, 4) -
      d(3, 4) * d(4, 3) * d(5, 5) +
      d(3, 4) * d(4, 5) * d(5, 3) +
      d(3, 5) * d(4, 3) * d(5, 4) -
      d(3, 5) * d(4, 4) * d(5, 3);
  if (ts.abs() < dblEps) return null;
  final tm = List.generate(3, (_) => Float64List(3));
  for (var k = 0; k < 3; k++) {
    tm[0][k] =
        d(k, 5) * d(3, 5) * d(4, 4) -
        d(k, 5) * d(3, 4) * d(4, 5) -
        d(k, 4) * d(3, 5) * d(5, 4) +
        d(k, 3) * d(4, 5) * d(5, 4) +
        d(k, 4) * d(3, 4) * d(5, 5) -
        d(k, 3) * d(4, 4) * d(5, 5);
    tm[1][k] =
        d(k, 5) * d(3, 3) * d(4, 5) -
        d(k, 5) * d(3, 5) * d(4, 3) +
        d(k, 4) * d(3, 5) * d(5, 3) -
        d(k, 3) * d(4, 5) * d(5, 3) -
        d(k, 4) * d(3, 3) * d(5, 5) +
        d(k, 3) * d(4, 3) * d(5, 5);
    tm[2][k] =
        d(k, 5) * d(3, 4) * d(4, 3) -
        d(k, 5) * d(3, 3) * d(4, 4) -
        d(k, 4) * d(3, 4) * d(5, 3) +
        d(k, 3) * d(4, 4) * d(5, 3) +
        d(k, 4) * d(3, 3) * d(5, 4) -
        d(k, 3) * d(4, 3) * d(5, 4);
  }
  double sum(int r, int k) => d(r, 3) * tm[0][k] + d(r, 4) * tm[1][k] + d(r, 5) * tm[2][k];
  final m = [
    for (var k = 0; k < 3; k++) (d(2, k) + sum(2, k) / ts) / 2,
    for (var k = 0; k < 3; k++) -d(1, k) - sum(1, k) / ts,
    for (var k = 0; k < 3; k++) (d(0, k) + sum(0, k) / ts) / 2,
  ];
  final vecs = _eigenvectors3(m);
  if (vecs.isEmpty) return null;
  var best = vecs[0];
  double cond(List<double> v) => 4 * v[0] * v[2] - v[1] * v[1];
  for (final v in vecs) {
    if (cond(v) > cond(best)) best = v;
  }
  final nrm2 = best[0] * best[0] + best[1] * best[1] + best[2] * best[2];
  if (!(cond(best) > 1e-6 * nrm2)) return null;
  var norm = math.sqrt(nrm2);
  final sg = (best[0] < 0 ? -1 : 1) * (best[1] < 0 ? -1 : 1) * (best[2] < 0 ? -1 : 1);
  if (sg <= 0) norm = -norm;
  final p0 = best[0] / norm, p1 = best[1] / norm, p2 = best[2] / norm;
  final q = [for (var k = 0; k < 3; k++) (tm[k][0] * p0 + tm[k][1] * p1 + tm[k][2] * p2) / ts];
  final u1 = p2 * q[0] * q[0] - p1 * q[0] * q[1] + p0 * q[1] * q[1] + p1 * p1 * q[2];
  final u2 = p0 * p2 * q[2];
  final l1 = math.sqrt(p1 * p1 + (p0 - p2) * (p0 - p2));
  final l2 = p0 + p2;
  final l3 = p1 * p1 - 4 * p0 * p2;
  final pp1 = 2 * p2 * q[0] - p1 * q[1], pp2 = 2 * p0 * q[1] - p1 * q[0];
  final ecx = f32(pp1 / l3 / scale + cx), ecy = f32(pp2 / l3 / scale + cy);
  final a = math.sqrt(2) * math.sqrt((u1 - 4 * u2) / ((l1 - l2) * l3)) / scale;
  final b = math.sqrt(2) * math.sqrt(-(u1 - 4 * u2) / ((l1 + l2) * l3)) / scale;
  final theta = p1 == 0 ? (p0 < p2 ? 0.0 : math.pi / 2) : math.pi / 2 + 0.5 * math.atan2(p1, p0 - p2);
  var w = f32(2 * a), h = f32(2 * b);
  double angle;
  if (w > h) {
    final t = w;
    w = h;
    h = t;
    angle = f32((90 + theta * 180 / math.pi) % 180);
  } else {
    angle = f32((theta * 180 / math.pi) % 180);
  }
  if (w.isNaN || h.isNaN) return null;
  return RRect(ecx, ecy, w, h, angle);
}

/// Real eigenvectors of a 3x3 matrix (row-major), one per distinct real eigenvalue.
List<List<double>> _eigenvectors3(List<double> m) {
  final a = m[0], b = m[1], c = m[2], dd = m[3], e = m[4], f = m[5], g = m[6], h = m[7], i = m[8];
  // det(M - xI) = -x^3 + tr x^2 - c2 x + det
  final tr = a + e + i;
  final c2 = a * e - b * dd + a * i - c * g + e * i - f * h;
  final det = a * (e * i - f * h) - b * (dd * i - f * g) + c * (dd * h - e * g);
  // x^3 - tr x^2 + c2 x - det = 0, depressed with x = t + tr/3.
  final p = c2 - tr * tr / 3, q = -2 * tr * tr * tr / 27 + tr * c2 / 3 - det;
  final roots = <double>[];
  final disc = q * q / 4 + p * p * p / 27;
  if (disc > 0) {
    final sq = math.sqrt(disc);
    double cbrt(double x) => x < 0 ? -math.pow(-x, 1 / 3).toDouble() : math.pow(x, 1 / 3).toDouble();
    roots.add(cbrt(-q / 2 + sq) + cbrt(-q / 2 - sq) + tr / 3);
  } else {
    final r = math.sqrt(-p / 3);
    final phi = math.acos((3 * q / (2 * p) * math.sqrt(-3 / p)).clamp(-1.0, 1.0)) / 3;
    for (var k = 0; k < 3; k++) {
      roots.add(2 * r * math.cos(phi - 2 * math.pi * k / 3) + tr / 3);
    }
  }
  final out = <List<double>>[];
  for (final x in roots) {
    final r0 = [a - x, b, c], r1 = [dd, e - x, f], r2 = [g, h, i - x];
    List<double> cross(List<double> u, List<double> v) => [
      u[1] * v[2] - u[2] * v[1],
      u[2] * v[0] - u[0] * v[2],
      u[0] * v[1] - u[1] * v[0],
    ];
    var best = <double>[0, 0, 0];
    var bn = 0.0;
    for (final v in [cross(r0, r1), cross(r0, r2), cross(r1, r2)]) {
      final nv = v[0] * v[0] + v[1] * v[1] + v[2] * v[2];
      if (nv > bn) {
        bn = nv;
        best = v;
      }
    }
    if (bn == 0) continue;
    final l = math.sqrt(bn);
    out.add([best[0] / l, best[1] / l, best[2] / l]);
  }
  return out;
}

RRect _fitEllipseNoDirect(Int32List xy) {
  final n = xy.length ~/ 2;
  final ptx = Float64List(n), pty = Float64List(n);
  var cx = 0.0, cy = 0.0;
  for (var i = 0; i < n; i++) {
    ptx[i] = xy[2 * i].toDouble();
    pty[i] = xy[2 * i + 1].toDouble();
    cx = f32(cx + ptx[i]);
    cy = f32(cy + pty[i]);
  }
  cx = f32(cx / n);
  cy = f32(cy / n);
  var s = 0.0;
  for (var i = 0; i < n; i++) {
    s += f32(ptx[i] - cx).abs() + f32(pty[i] - cy).abs();
  }
  const fltEps = 1.1920928955078125e-7;
  final scale = 100.0 / (s > fltEps ? s : fltEps);
  final ad = Float64List(n * 5), bd = Float64List(n);
  void fill() {
    for (var i = 0; i < n; i++) {
      final px = f32(ptx[i] - cx) * scale, py = f32(pty[i] - cy) * scale;
      bd[i] = 10000.0;
      ad[i * 5] = -px * px;
      ad[i * 5 + 1] = -py * py;
      ad[i * 5 + 2] = -px * py;
      ad[i * 5 + 3] = px;
      ad[i * 5 + 4] = py;
    }
  }

  fill();
  var degenerate = false;
  var gfp = _svdSolve(
    ad,
    n,
    5,
    bd,
    onW: (w) {
      var hi = 0.0, lo = double.infinity;
      for (final v in w) {
        hi = math.max(hi, v);
        lo = math.min(lo, v);
      }
      degenerate = hi * fltEps > lo;
    },
  );
  if (degenerate) {
    final eps = f32(s / (n * 2) * 1e-3);
    for (var i = 0; i < n; i++) {
      ptx[i] = f32(ptx[i] + ((i & 1) * 2 - 1) * eps);
      pty[i] = f32(pty[i] + ((i & 2) - 1) * eps);
    }
    fill();
    gfp = _svdSolve(ad, n, 5, bd);
  }
  final a2 = Float64List.fromList([2 * gfp[0], gfp[2], gfp[2], 2 * gfp[1]]);
  final b2 = Float64List.fromList([gfp[3], gfp[4]]);
  final rp = _svdSolve(a2, 2, 2, b2);
  final ad3 = Float64List(n * 3), bd3 = Float64List(n);
  for (var i = 0; i < n; i++) {
    final px = f32(ptx[i] - cx) * scale, py = f32(pty[i] - cy) * scale;
    bd3[i] = 1.0;
    ad3[i * 3] = (px - rp[0]) * (px - rp[0]);
    ad3[i * 3 + 1] = (py - rp[1]) * (py - rp[1]);
    ad3[i * 3 + 2] = (px - rp[0]) * (py - rp[1]);
  }
  final g = _svdSolve(ad3, n, 3, bd3);
  const minEps = 1e-8;
  final rp4 = -0.5 * math.atan2(g[2], g[1] - g[0]);
  final t = g[2].abs() > minEps ? g[2] / math.sin(-2.0 * rp4) : g[1] - g[0];
  var rp2 = (g[0] + g[1] - t).abs();
  if (rp2 > minEps) rp2 = math.sqrt(2.0 / rp2);
  var rp3 = (g[0] + g[1] + t).abs();
  if (rp3 > minEps) rp3 = math.sqrt(2.0 / rp3);
  final bcx = f32(f32(rp[0] / scale) + cx), bcy = f32(f32(rp[1] / scale) + cy);
  var w = f32(rp2 * 2 / scale), h = f32(rp3 * 2 / scale);
  double angle;
  if (w > h) {
    final tmp = w;
    w = h;
    h = tmp;
    angle = f32(90 + rp4 * 180 / math.pi);
  } else {
    // OpenCV leaves the angle at RotatedRect's default here, whatever rp4 is.
    angle = 0;
  }
  if (angle < -180) angle = f32(angle + 360);
  if (angle > 360) angle = f32(angle - 360);
  return RRect(bcx, bcy, w, h, angle);
}

// ---- resize ----

/// cv2.resize(src, (dw, dh)) with INTER_LINEAR on one 8-bit channel, by the routes of the arm64 wheel: growth through
/// carotene's 7-bit path, one side shrinking through its 11-bit path, both shrinking measured as an 8-bit two-pass, and
/// sizes carotene declines through OpenCV's fixed point.
GrayImage resizeLinear(GrayImage src, int dw, int dh) => resizeLinearRegion(src, dw, dh, (0, 0, dw, dh));

/// The [region] (x, y, width, height) of [resizeLinear]'s result, computing only those pixels.
GrayImage resizeLinearRegion(GrayImage src, int dw, int dh, (int, int, int, int) region) {
  if (dw <= 0 || dh <= 0 || src.width <= 0 || src.height <= 0) throw CvError('resize: empty size');
  final (rx, ry, rw, rh) = region;
  if (rx < 0 || ry < 0 || rw < 0 || rh < 0 || rx + rw > dw || ry + rh > dh)
    throw RangeError('region outside the result');
  final sw = src.width, sh = src.height;
  final s = src.pixels;
  if (dw == sw && dh == sh) {
    final out = Uint8List(rw * rh);
    for (var y = 0; y < rh; y++) {
      out.setRange(y * rw, (y + 1) * rw, s, (y + ry) * sw + rx);
    }
    return GrayImage(rw, rh, out);
  }
  if (dw < sw && dh < sh && dw >= 8 && sw <= 3 * dw) return _resizeDown(src, dw, dh, rx, ry, rw, rh);
  final supported = sw >= 8 && dw >= 8 && dh >= 8;
  if (supported && dw >= sw && dh >= sh) return _resizeUp(src, dw, dh, rx, ry, rw, rh);
  if (supported && sw >= 16 && dw * 2 >= sw && dh * 2 >= sh) return _resizeMixed(src, dw, dh, rx, ry, rw, rh);
  final scaleX = 1.0 / (dw / sw), scaleY = 1.0 / (dh / sh);
  final xofs = Int32List(dw), ax0 = Int32List(dw), ax1 = Int32List(dw);
  var xmin = 0, xmax = dw;
  for (var dx = 0; dx < dw; dx++) {
    var fx = f32((dx + 0.5) * scaleX - 0.5);
    var sx = fx.floor();
    fx = f32(fx - sx);
    if (sx < 0) {
      xmin = dx + 1;
      fx = 0;
      sx = 0;
    }
    if (sx >= sw - 1) {
      xmax = math.min(xmax, dx);
      sx = sw - 1;
      fx = 0;
    }
    xofs[dx] = sx;
    ax0[dx] = _sat16(f32((1.0 - fx) * 2048));
    ax1[dx] = _sat16(f32(f32(fx) * 2048));
  }
  final out = Uint8List(rw * rh);
  var row0 = Int32List(dw), row1 = Int32List(dw);
  var have0 = -3, have1 = -3;
  void hresize(int sy, Int32List d) {
    final base = sy * sw;
    for (var dx = rx; dx < rx + rw; dx++) {
      final sx = xofs[dx];
      if (dx >= xmin && dx < xmax) {
        d[dx] = s[base + sx] * ax0[dx] + s[base + sx + 1] * ax1[dx];
      } else {
        d[dx] = s[base + sx] * 2048;
      }
    }
  }

  for (var dy = ry; dy < ry + rh; dy++) {
    var fy = f32((dy + 0.5) * scaleY - 0.5);
    final sy = fy.floor();
    fy = f32(fy - sy);
    final sy0 = sy < 0 ? 0 : (sy >= sh ? sh - 1 : sy);
    final sy1 = sy + 1 < 0 ? 0 : (sy + 1 >= sh ? sh - 1 : sy + 1);
    final b0 = _sat16(f32((1.0 - fy) * 2048)), b1 = _sat16(f32(f32(fy) * 2048));
    if (have0 != sy0) {
      if (have1 == sy0) {
        final t = row0;
        row0 = row1;
        row1 = t;
        have0 = sy0;
        have1 = -3;
      } else {
        hresize(sy0, row0);
        have0 = sy0;
      }
    }
    if (have1 != sy1) {
      if (sy1 == sy0) {
        row1.setRange(rx, rx + rw, row0, rx);
      } else {
        hresize(sy1, row1);
      }
      have1 = sy1;
    }
    final base = (dy - ry) * rw - rx;
    // The NEON formula (mulhi of >>4 values), which drops low bits; measured for every column.
    for (var x = rx; x < rx + rw; x++) {
      final v = (((row0[x] >> 4) * b0) >> 16) + (((row1[x] >> 4) * b1) >> 16);
      final r = (v + 2) >> 2;
      out[base + x] = r < 0 ? 0 : (r > 255 ? 255 : r);
    }
  }
  return GrayImage(rw, rh, out);
}

/// carotene's resizeLinearOpenCVchan: 7-bit weights, rows first, positions in fused float32.
GrayImage _resizeUp(GrayImage src, int dw, int dh, int rx, int ry, int rw, int rh) {
  final sw = src.width, sh = src.height, s = src.pixels;
  (Int32List, Int32List, Int32List) table(int n, int m) {
    final r = f32(n / m);
    final o = f32(f32(0.5 * r) - 0.5);
    final i0 = Int32List(m), i1 = Int32List(m), w = Int32List(m);
    for (var d = 0; d < m; d++) {
      final p = f32(d * r + o);
      final l = p.floor();
      w[d] = (f32((l + 1) - p) * 128).toInt();
      i0[d] = l < 0 ? 0 : (l >= n ? n - 1 : l);
      i1[d] = l + 1 >= n ? n - 1 : (l + 1 < 0 ? 0 : l + 1);
    }
    return (i0, i1, w);
  }

  final (x0, x1, wx) = table(sw, dw);
  final (y0, y1, wy) = table(sh, dh);
  final out = Uint8List(rw * rh);
  final col = Int32List(sw);
  for (var dy = ry; dy < ry + rh; dy++) {
    final r0 = y0[dy] * sw, r1 = y1[dy] * sw, wa = wy[dy], wb = 128 - wa;
    for (var x = 0; x < sw; x++) {
      col[x] = (s[r0 + x] * wa + s[r1 + x] * wb + 64) >> 7;
    }
    final o = (dy - ry) * rw - rx;
    for (var dx = rx; dx < rx + rw; dx++) {
      final a = wx[dx];
      out[o + dx] = (col[x0[dx]] * a + col[x1[dx]] * (128 - a) + 64) >> 7;
    }
  }
  return GrayImage(rw, rh, out);
}

/// carotene's downsample_bilinear_8uc1 in the form the wheel uses when one side grows: 11-bit weights, columns first.
GrayImage _resizeMixed(GrayImage src, int dw, int dh, int rx, int ry, int rw, int rh) {
  final sw = src.width, sh = src.height, s = src.pixels;
  (Int32List, Int32List, Int32List) table(int n, int m) {
    final r = f32(n / m);
    final o = f32(f32(0.5 * r) - 0.5);
    final i0 = Int32List(m), i1 = Int32List(m), w = Int32List(m);
    for (var d = 0; d < m; d++) {
      final p = f32(d * r + o);
      final l = p.floor();
      w[d] = p < 0 ? 2048 : ((l + 1 - p) * 2048 + 0.5).floor();
      i0[d] = l < 0 ? 0 : (l >= n ? n - 1 : l);
      i1[d] = l + 1 >= n ? n - 1 : (l + 1 < 0 ? 0 : l + 1);
    }
    return (i0, i1, w);
  }

  final (x0, x1, wx) = table(sw, dw);
  final (y0, y1, wy) = table(sh, dh);
  final out = Uint8List(rw * rh);
  for (var dy = ry; dy < ry + rh; dy++) {
    final r0 = y0[dy] * sw, r1 = y1[dy] * sw, b0 = wy[dy], b1 = 2048 - b0;
    final o = (dy - ry) * rw - rx;
    for (var dx = rx; dx < rx + rw; dx++) {
      final a = wx[dx], c = 2048 - a, i = x0[dx], j = x1[dx];
      final t = s[r0 + i] * a + s[r0 + j] * c, u = s[r1 + i] * a + s[r1 + j] * c;
      out[o + dx] = (((t >> 4) * b0 >> 16) + ((u >> 4) * b1 >> 16) + 2) >> 2;
    }
  }
  return GrayImage(rw, rh, out);
}

/// Both sides shrink: KleidiCV 26.03's generic u8 linear resize (the wheel's HAL), one channel. 16.16 positions
/// with a 1/512 bias, 8-bit weights, vertical lerp then horizontal, each rounded to 8 bits. Columns run in
/// 32-pixel blocks whose start accumulates a rounded step (recalibrated every 256 blocks), then 8-pixel blocks.
GrayImage _resizeDown(GrayImage src, int dw, int dh, int rx, int ry, int rw, int rh) {
  final sw = src.width, sh = src.height, s = src.pixels;
  int roundDiv(int n, int d) => (n + d ~/ 2) ~/ d;
  int aligned(int x, int nom, int den) => roundDiv(((x << 16) + 32768) * nom, den) - 32768 + 128;
  final ratio = sw <= 2 * dw ? 2 : 3;
  final scaleX = [for (var k = 0; k < 16; k++) roundDiv((k * sw) << 16, dw)];
  final x0 = Int32List(dw), wx = Int32List(dw);
  void lanes(int dx, int sx, int maxBase, int count) {
    final base = math.min(maxBase, sx >> 16);
    final frac = sx - (base << 16);
    for (var k = 0; k < count; k++) {
      final pos = frac + scaleX[k];
      x0[dx + k] = base + ((pos >> 16) & 0xFF);
      wx[dx + k] = (pos >> 8) & 0xFF;
    }
  }

  final twoX = sw >= 16 * ratio ? dw ~/ 32 : 0;
  final vstep = roundDiv((16 * sw) << 16, dw), h1 = roundDiv(sw << 16, dw), hstep = roundDiv((8 * sw) << 16, dw);
  var dx = 0, sx = 0;
  for (var i = 0; i < twoX; i++) {
    if ((i & 255) == 0) sx = aligned(dx, sw, dw);
    for (var slot = 0; slot < 2; slot++) {
      lanes(dx, sx, sw - 16 * ratio, 16);
      dx += 16;
      sx += vstep;
    }
  }
  sx = aligned(dx, sw, dw);
  final half = (dw - 32 * twoX + 7) ~/ 8;
  for (var j = 0; j < half; j++) {
    if (dx > dw - 8) {
      sx -= (dx - (dw - 8)) * h1;
      dx = dw - 8;
    }
    lanes(dx, sx, sw - 16 * (ratio - 1), 8);
    dx += 8;
    sx += hstep;
  }
  int lerp(int a, int b, int w) => (256 * a + (b - a) * w + 128) >> 8;
  final out = Uint8List(rw * rh);
  for (var dy = ry; dy < ry + rh; dy++) {
    final sy = aligned(dy, sh, dh);
    final y = sy >> 16, wy = (sy - (y << 16)) >> 8;
    final r0 = y * sw, r1 = math.min(y + 1, sh - 1) * sw;
    final o = (dy - ry) * rw - rx;
    for (var d = rx; d < rx + rw; d++) {
      final i = x0[d], j = math.min(i + 1, sw - 1);
      final v0 = lerp(s[r0 + i], s[r1 + i], wy), v1 = lerp(s[r0 + j], s[r1 + j], wy);
      out[o + d] = lerp(v0, v1, wx[d]);
    }
  }
  return GrayImage(rw, rh, out);
}

int _sat16(double v) {
  final r = roundEven(v);
  return r < -32768 ? -32768 : (r > 32767 ? 32767 : r);
}

/// PIL Image.resize((dw, dh)) with BICUBIC, 8-bit interleaved [bands].
Uint8List pilResizeBicubic(Uint8List src, int sw, int sh, int bands, int dw, int dh) {
  const support = 2.0;
  double filter(double xIn) {
    const a = -0.5;
    final x = xIn < 0 ? -xIn : xIn;
    if (x < 1.0) return ((a + 2.0) * x - (a + 3.0)) * x * x + 1;
    if (x < 2.0) return (((x - 5) * x + 8) * x - 4) * a;
    return 0;
  }

  ({Int32List bounds, Int32List kk, int ksize}) coeffs(int inSize, int outSize) {
    final scale = inSize / outSize;
    final filterscale = scale < 1.0 ? 1.0 : scale;
    final sup = support * filterscale;
    final ksize = sup.ceil() * 2 + 1;
    final kk = Int32List(outSize * ksize);
    final bounds = Int32List(outSize * 2);
    final ss = 1.0 / filterscale;
    final tmp = Float64List(ksize);
    for (var xx = 0; xx < outSize; xx++) {
      final center = (xx + 0.5) * scale;
      var ww = 0.0;
      var xmin = (center - sup + 0.5).toInt();
      if (xmin < 0) xmin = 0;
      var xmax = (center + sup + 0.5).toInt();
      if (xmax > inSize) xmax = inSize;
      xmax -= xmin;
      for (var x = 0; x < xmax; x++) {
        final w = filter((x + xmin - center + 0.5) * ss);
        tmp[x] = w;
        ww += w;
      }
      for (var x = 0; x < xmax; x++) {
        if (ww != 0.0) tmp[x] /= ww;
        final k = tmp[x];
        kk[xx * ksize + x] = k < 0 ? (-0.5 + k * (1 << 22)).toInt() : (0.5 + k * (1 << 22)).toInt();
      }
      bounds[xx * 2] = xmin;
      bounds[xx * 2 + 1] = xmax;
    }
    return (bounds: bounds, kk: kk, ksize: ksize);
  }

  final cx = coeffs(sw, dw), cy = coeffs(sh, dh);
  // Only the source rows the vertical pass reads go through the horizontal pass.
  final firstRow = cy.bounds[0];
  final lastRow = cy.bounds[(dh - 1) * 2] + cy.bounds[(dh - 1) * 2 + 1];
  final tmpH = lastRow - firstRow;
  final tmp = Uint8List(tmpH * dw * bands);
  {
    final kk = cx.kk, ks = cx.ksize, bounds = cx.bounds;
    for (var y = 0; y < tmpH; y++) {
      final sBase = (y + firstRow) * sw * bands;
      var o = y * dw * bands;
      for (var xx = 0; xx < dw; xx++) {
        final xmin = bounds[xx * 2], n = bounds[xx * 2 + 1];
        final k = xx * ks;
        if (bands == 3) {
          // The same sums as the loop below, three bands per tap.
          var s0 = 1 << 21, s1 = 1 << 21, s2 = 1 << 21;
          for (var x = 0, p = sBase + xmin * 3; x < n; x++, p += 3) {
            final c = kk[k + x];
            s0 += src[p] * c;
            s1 += src[p + 1] * c;
            s2 += src[p + 2] * c;
          }
          final r0 = s0 >> 22, r1 = s1 >> 22, r2 = s2 >> 22;
          tmp[o] = r0 < 0 ? 0 : (r0 > 255 ? 255 : r0);
          tmp[o + 1] = r1 < 0 ? 0 : (r1 > 255 ? 255 : r1);
          tmp[o + 2] = r2 < 0 ? 0 : (r2 > 255 ? 255 : r2);
          o += 3;
          continue;
        }
        for (var b = 0; b < bands; b++) {
          var ss = 1 << 21;
          for (var x = 0, p = sBase + xmin * bands + b; x < n; x++, p += bands) {
            ss += src[p] * kk[k + x];
          }
          final r = ss >> 22;
          tmp[o++] = r < 0 ? 0 : (r > 255 ? 255 : r);
        }
      }
    }
  }
  final out = Uint8List(dh * dw * bands);
  {
    final kk = cy.kk, ks = cy.ksize, bounds = cy.bounds;
    final stride = dw * bands;
    for (var yy = 0; yy < dh; yy++) {
      final ymin = bounds[yy * 2] - firstRow, n = bounds[yy * 2 + 1];
      final k = yy * ks;
      final o = yy * stride;
      for (var i = 0; i < stride; i++) {
        var ss = 1 << 21;
        for (var y = 0, p = ymin * stride + i; y < n; y++, p += stride) {
          ss += tmp[p] * kk[k + y];
        }
        final r = ss >> 22;
        out[o + i] = r < 0 ? 0 : (r > 255 ? 255 : r);
      }
    }
  }
  return out;
}

// ---- CLAHE ----

/// cv2.createCLAHE(clipLimit, (tiles, tiles)).apply(image).
GrayImage clahe(GrayImage src, {double clipLimit = 1.0, int tiles = 8}) {
  final w = src.width, h = src.height;
  // A size that does not divide evenly is extended by reflection for the histograms only.
  // Measured on the wheel: once one side needs padding, both get `tiles - size % tiles`, a full extra
  // tile's worth on a side that already divides.
  final pad = w % tiles != 0 || h % tiles != 0;
  final ew = pad ? w + tiles - (w % tiles) : w;
  final eh = pad ? h + tiles - (h % tiles) : h;
  int reflect(int p, int len) {
    if (len == 1) return 0;
    var q = p;
    while (q < 0 || q >= len) {
      if (q < 0) {
        q = -q;
      } else {
        q = len - 1 - (q - len + 1);
      }
    }
    return q;
  }

  final tw = ew ~/ tiles, th = eh ~/ tiles;
  final area = tw * th;
  final lutScale = f32(255.0 / area);
  var clip = 0;
  if (clipLimit > 0.0) {
    clip = (clipLimit * area / 256).toInt();
    clip = math.max(clip, 1);
  }
  final lut = Uint8List(tiles * tiles * 256);
  final hist = Int32List(256);
  final s = src.pixels;
  for (var ty = 0; ty < tiles; ty++) {
    for (var tx = 0; tx < tiles; tx++) {
      hist.fillRange(0, 256, 0);
      for (var y = ty * th; y < (ty + 1) * th; y++) {
        final ry = y < h ? y : reflect(y, h);
        final base = ry * w;
        for (var x = tx * tw; x < (tx + 1) * tw; x++) {
          final rx = x < w ? x : reflect(x, w);
          hist[s[base + rx]]++;
        }
      }
      if (clip > 0) {
        var clipped = 0;
        for (var i = 0; i < 256; i++) {
          if (hist[i] > clip) {
            clipped += hist[i] - clip;
            hist[i] = clip;
          }
        }
        final batch = clipped ~/ 256;
        var residual = clipped - batch * 256;
        for (var i = 0; i < 256; i++) {
          hist[i] += batch;
        }
        if (residual != 0) {
          final step = math.max(256 ~/ residual, 1);
          for (var i = 0; i < 256 && residual > 0; i += step, residual--) {
            hist[i]++;
          }
        }
      }
      var sum = 0;
      final o = (ty * tiles + tx) * 256;
      for (var i = 0; i < 256; i++) {
        sum += hist[i];
        final r = roundEven(f32(sum * lutScale));
        lut[o + i] = r > 255 ? 255 : r;
      }
    }
  }
  final invW = f32(1.0 / tw), invH = f32(1.0 / th);
  final ind1 = Int32List(w), ind2 = Int32List(w);
  final xa = Float32List(w), xa1 = Float32List(w);
  for (var x = 0; x < w; x++) {
    final txf = f32(x * invW - 0.5);
    var t1 = txf.floor();
    var t2 = t1 + 1;
    xa[x] = f32(txf - t1);
    xa1[x] = f32(1.0 - xa[x]);
    t1 = math.max(t1, 0);
    t2 = math.min(t2, tiles - 1);
    ind1[x] = t1 * 256;
    ind2[x] = t2 * 256;
  }
  final out = Uint8List(w * h);
  for (var y = 0; y < h; y++) {
    final tyf = f32(y * invH - 0.5);
    var t1 = tyf.floor();
    var t2 = t1 + 1;
    final ya = f32(tyf - t1), ya1 = f32(1.0 - ya);
    t1 = math.max(t1, 0);
    t2 = math.min(t2, tiles - 1);
    final p1 = t1 * tiles * 256, p2 = t2 * tiles * 256;
    final base = y * w;
    for (var x = 0; x < w; x++) {
      final v = s[base + x];
      final i1 = ind1[x] + v, i2 = ind2[x] + v;
      final a = xa[x], a1 = xa1[x];
      // float32 with the compiler's fused multiply-add, left product exact.
      final top = f32(lut[p1 + i1] * a1 + f32(lut[p1 + i2] * a));
      final bot = f32(lut[p2 + i1] * a1 + f32(lut[p2 + i2] * a));
      final q = roundEven(f32(top * ya1 + f32(bot * ya)));
      out[base + x] = q > 255 ? 255 : (q < 0 ? 0 : q);
    }
  }
  return GrayImage(w, h, out);
}

// ---- Subdiv2D ----

/// cv::Subdiv2D, Delaunay by incremental insertion; triangle order depends on its edge bookkeeping.
class Subdiv2D {
  final List<double> _vx = [0], _vy = [0];
  final List<int> _vFirst = [0];
  final List<int> _next = [0, 0, 0, 0], _pt = [0, 0, 0, 0];
  int _freeQ = 0, _freeP = 0, _recent = 0;
  late final double _x0, _y0, _x1, _y1;

  static const _nextAroundLeft = 0x13, _prevAroundOrg = 0x11, _prevAroundDst = 0x33, _prevAroundLeft = 0x20;

  Subdiv2D(int rx, int ry, int rw, int rh) {
    final big = f32(6.0 * math.max(rw, rh));
    final x = f32(rx.toDouble()), y = f32(ry.toDouble());
    _x0 = x;
    _y0 = y;
    _x1 = f32(x + rw);
    _y1 = f32(y + rh);
    final a = _newPoint(f32(x + big), y), b = _newPoint(x, f32(y + big));
    final c = _newPoint(f32(x - big), f32(y - big));
    final ab = _newEdge(), bc = _newEdge(), ca = _newEdge();
    _setPoints(ab, a, b);
    _setPoints(bc, b, c);
    _setPoints(ca, c, a);
    _splice(ab, ca ^ 2);
    _splice(bc, ab ^ 2);
    _splice(ca, bc ^ 2);
    _recent = ab;
  }

  int _newPoint(double x, double y) {
    if (_freeP == 0) {
      _vx.add(0);
      _vy.add(0);
      _vFirst.add(0);
      _freeP = _vx.length - 1;
    }
    final i = _freeP;
    _freeP = _vFirst[i];
    _vx[i] = x;
    _vy[i] = y;
    _vFirst[i] = 0;
    return i;
  }

  int _newEdge() {
    if (_freeQ <= 0) {
      _next.addAll([0, 0, 0, 0]);
      _pt.addAll([0, 0, 0, 0]);
      _freeQ = _next.length ~/ 4 - 1;
    }
    final edge = _freeQ * 4;
    _freeQ = _next[edge + 1];
    _next[edge] = edge;
    _next[edge + 1] = edge + 3;
    _next[edge + 2] = edge + 2;
    _next[edge + 3] = edge + 1;
    _pt[edge] = _pt[edge + 1] = _pt[edge + 2] = _pt[edge + 3] = 0;
    return edge;
  }

  void _deleteEdge(int edge) {
    _splice(edge, _getEdge(edge, _prevAroundOrg));
    final s = edge ^ 2;
    _splice(s, _getEdge(s, _prevAroundOrg));
    final q = edge & ~3;
    _next[q] = 0;
    _next[q + 1] = _freeQ * 1;
    _freeQ = q >> 2;
  }

  int _rot(int e, int r) => (e & ~3) + ((e + r) & 3);
  int _getEdge(int e, int type) {
    final n = _next[(e & ~3) + ((e + type) & 3)];
    return (n & ~3) + ((n + (type >> 4)) & 3);
  }

  int _org(int e) => _pt[e];
  int _dst(int e) => _pt[(e & ~3) + ((e + 2) & 3)];

  void _setPoints(int e, int o, int d) {
    _pt[e] = o;
    _pt[(e & ~3) + ((e + 2) & 3)] = d;
    _vFirst[o] = e;
    _vFirst[d] = e ^ 2;
  }

  void _splice(int a, int b) {
    final an = _next[a], bn = _next[b];
    final ar = _rot(an, 1), br = _rot(bn, 1);
    _next[a] = bn;
    _next[b] = an;
    final arn = _next[ar];
    _next[ar] = _next[br];
    _next[br] = arn;
  }

  int _connect(int a, int b) {
    final e = _newEdge();
    _splice(e, _getEdge(a, _nextAroundLeft));
    _splice(e ^ 2, b);
    _setPoints(e, _dst(a), _org(b));
    return e;
  }

  void _swap(int edge) {
    final s = edge ^ 2;
    final a = _getEdge(edge, _prevAroundOrg), b = _getEdge(s, _prevAroundOrg);
    _splice(edge, a);
    _splice(s, b);
    _setPoints(edge, _dst(a), _dst(b));
    _splice(edge, _getEdge(a, _nextAroundLeft));
    _splice(s, _getEdge(b, _nextAroundLeft));
  }

  static double _area(double ax, double ay, double bx, double by, double cx, double cy) =>
      (bx - ax) * (cy - ay) - (by - ay) * (cx - ax);

  int _rightOf(double x, double y, int e) {
    final o = _org(e), d = _dst(e);
    final a = _area(x, y, _vx[d], _vy[d], _vx[o], _vy[o]);
    return a > 0 ? 1 : (a < 0 ? -1 : 0);
  }

  int _inCircle(int ai, int bi, int ci, double px, double py) {
    const eps = 1.1920928955078125e-7 * 0.125;
    final ax = _vx[ai], ay = _vy[ai], bx = _vx[bi], by = _vy[bi], cx = _vx[ci], cy = _vy[ci];
    var val = (ax * ax + ay * ay) * _area(bx, by, cx, cy, px, py);
    val -= (bx * bx + by * by) * _area(ax, ay, cx, cy, px, py);
    val += (cx * cx + cy * cy) * _area(ax, ay, bx, by, px, py);
    val -= (px * px + py * py) * _area(ax, ay, bx, by, cx, cy);
    return val > eps ? 1 : (val < -eps ? -1 : 0);
  }

  void insert(double xIn, double yIn) {
    final x = f32(xIn), y = f32(yIn);
    const inside = 0, onEdge = 1, vertex = 2, error = -2;
    if (x < _x0 || y < _y0 || x >= _x1 || y >= _y1) throw CvError('Subdiv2D: point outside rect');
    // locate
    var edge = _recent;
    var location = error;
    var curRight = _rightOf(x, y, edge);
    if (curRight > 0) {
      edge ^= 2;
      curRight = -curRight;
    }
    final maxEdges = _next.length;
    for (var i = 0; i < maxEdges; i++) {
      final onext = _next[edge];
      final dprev = _getEdge(edge, _prevAroundDst);
      final rOnext = _rightOf(x, y, onext), rDprev = _rightOf(x, y, dprev);
      if (rDprev > 0) {
        if (rOnext > 0 || (rOnext == 0 && curRight == 0)) {
          location = inside;
          break;
        }
        curRight = rOnext;
        edge = onext;
      } else if (rOnext > 0) {
        if (rDprev == 0 && curRight == 0) {
          location = inside;
          break;
        }
        curRight = rDprev;
        edge = dprev;
      } else if (curRight == 0 && _rightOf(_vx[_dst(onext)], _vy[_dst(onext)], edge) >= 0) {
        edge ^= 2;
      } else {
        curRight = rOnext;
        edge = onext;
      }
    }
    _recent = edge;
    if (location == inside) {
      final o = _org(edge), d = _dst(edge);
      final ox = _vx[o], oy = _vy[o], dx = _vx[d], dy = _vy[d];
      const fltEps = 1.1920928955078125e-7;
      final t1 = (x - ox).abs() + (y - oy).abs();
      final t2 = (x - dx).abs() + (y - dy).abs();
      final t3 = (ox - dx).abs() + (oy - dy).abs();
      if (t1 < fltEps || t2 < fltEps) {
        location = vertex;
      } else if ((t1 < t3 || t2 < t3) && _area(x, y, ox, oy, dx, dy).abs() < fltEps) {
        location = onEdge;
      }
    }
    if (location == error) throw CvError('Subdiv2D: locate failed');
    if (location == vertex) return;
    var curr = edge;
    if (location == onEdge) {
      final deleted = curr;
      _recent = curr = _getEdge(curr, _prevAroundOrg);
      _deleteEdge(deleted);
    }
    final point = _newPoint(x, y);
    var base = _newEdge();
    final first = _org(curr);
    _setPoints(base, first, point);
    _splice(base, curr);
    do {
      base = _connect(curr, base ^ 2);
      curr = _getEdge(base, _prevAroundOrg);
    } while (_dst(curr) != first);
    curr = _getEdge(base, _prevAroundOrg);
    final limit = _next.length;
    for (var i = 0; i < limit; i++) {
      final temp = _getEdge(curr, _prevAroundOrg);
      final tempDst = _dst(temp), co = _org(curr), cd = _dst(curr);
      if (_rightOf(_vx[tempDst], _vy[tempDst], curr) > 0 && _inCircle(tempDst, cd, point, _vx[co], _vy[co]) < 0) {
        _swap(curr);
        curr = _getEdge(curr, _prevAroundOrg);
      } else if (co == first) {
        break;
      } else {
        curr = _getEdge(_next[curr], _prevAroundLeft);
      }
    }
  }

  /// Triangles as ax,ay,bx,by,cx,cy; all corners inside the rectangle given at construction.
  List<Float64List> triangleList() {
    final out = <Float64List>[];
    final total = _next.length;
    final mask = List<bool>.filled(total, false);
    final w = f32(_x1 - _x0), h = f32(_y1 - _y0);
    bool contains(double px, double py) => _x0 <= px && _y0 <= py && px < _x0 + w && py < _y0 + h;
    for (var i = 4; i < total; i += 2) {
      if (mask[i]) continue;
      final ea = i;
      final a = _org(ea);
      if (!contains(_vx[a], _vy[a])) continue;
      final eb = _getEdge(ea, _nextAroundLeft);
      final b = _org(eb);
      if (!contains(_vx[b], _vy[b])) continue;
      final ec = _getEdge(eb, _nextAroundLeft);
      final c = _org(ec);
      if (!contains(_vx[c], _vy[c])) continue;
      mask[ea] = mask[eb] = mask[ec] = true;
      out.add(Float64List.fromList([_vx[a], _vy[a], _vx[b], _vy[b], _vx[c], _vy[c]]));
    }
    return out;
  }
}

// ---- affine ----

/// cv2.getAffineTransform: a 2×3 matrix, row by row. Throws [CvError] when singular.
Float64List getAffineTransform(List<double> src, List<double> dst) {
  // cv::getAffineTransform fills a 6×6 system and calls solve(A, b, DECOMP_LU).
  final a = Float64List(36), b = Float64List(6);
  for (var i = 0; i < 3; i++) {
    final j = i * 12, k = i * 12 + 6;
    a[j] = a[k + 3] = src[2 * i];
    a[j + 1] = a[k + 4] = src[2 * i + 1];
    a[j + 2] = a[k + 5] = 1;
    a[j + 3] = a[j + 4] = a[j + 5] = 0;
    a[k] = a[k + 1] = a[k + 2] = 0;
    b[i * 2] = dst[2 * i];
    b[i * 2 + 1] = dst[2 * i + 1];
  }
  const m = 6;
  for (var i = 0; i < m; i++) {
    var k = i;
    for (var j = i + 1; j < m; j++) {
      if (a[j * m + i].abs() > a[k * m + i].abs()) k = j;
    }
    if (a[k * m + i].abs() < 2.220446049250313e-16 * 100) throw CvError('getAffineTransform: singular');
    if (k != i) {
      for (var j = i; j < m; j++) {
        final t = a[i * m + j];
        a[i * m + j] = a[k * m + j];
        a[k * m + j] = t;
      }
      final t = b[i];
      b[i] = b[k];
      b[k] = t;
    }
    final d = -1 / a[i * m + i];
    for (var j = i + 1; j < m; j++) {
      final alpha = a[j * m + i] * d;
      for (var q = i + 1; q < m; q++) {
        a[j * m + q] += alpha * a[i * m + q];
      }
      b[j] += alpha * b[i];
    }
  }
  for (var i = m - 1; i >= 0; i--) {
    var s = b[i];
    for (var q = i + 1; q < m; q++) {
      s -= a[i * m + q] * b[q];
    }
    b[i] = s / a[i * m + i];
  }
  return b;
}

final Int32List _wtab = () {
  final t = Int32List(32 * 32 * 4);
  const scale = 1.0 / 32;
  for (var i = 0; i < 32; i++) {
    final ay = i * scale;
    for (var j = 0; j < 32; j++) {
      final ax = j * scale;
      final k = (i * 32 + j) * 4;
      final w = [(1 - ay) * (1 - ax), (1 - ay) * ax, ay * (1 - ax), ay * ax];
      var isum = 0;
      for (var q = 0; q < 4; q++) {
        final v = _sat16(f32(f32(w[q]) * 32768));
        t[k + q] = v;
        isum += v;
      }
      if (isum != 32768) {
        // OpenCV puts the rounding error on the largest center weight.
        var mk1 = 0, mk2 = 0;
        const ksize = 2;
        for (var a = ksize ~/ 2; a < 2; a++) {
          for (var b = ksize ~/ 2; b < 2; b++) {
            final v = t[k + a * 2 + b];
            if (v < t[k + mk1]) mk1 = a * 2 + b;
            if (v > t[k + mk2]) mk2 = a * 2 + b;
          }
        }
        // Search covers all four weights in the 2×2 case.
        mk1 = 0;
        mk2 = 0;
        for (var q = 0; q < 4; q++) {
          if (t[k + q] < t[k + mk1]) mk1 = q;
          if (t[k + q] > t[k + mk2]) mk2 = q;
        }
        final diff = isum - 32768;
        if (diff < 0) {
          t[k + mk2] = t[k + mk2] - diff;
        } else {
          t[k + mk1] = t[k + mk1] - diff;
        }
      }
    }
  }
  return t;
}();

/// cv2.warpAffine(src, m, (dw, dh), INTER_LINEAR, BORDER_CONSTANT, borderValue).
GrayImage warpAffineLinear(GrayImage src, Float64List mIn, int dw, int dh, int borderValue) {
  if (dw <= 0 || dh <= 0) throw CvError('warpAffine: empty size');
  final m = Float64List.fromList(mIn);
  var d = m[0] * m[4] - m[1] * m[3];
  d = d != 0 ? 1.0 / d : 0.0;
  final a11 = m[4] * d, a22 = m[0] * d;
  m[0] = a11;
  m[1] *= -d;
  m[3] *= -d;
  m[4] = a22;
  final b1 = -m[0] * m[2] - m[1] * m[5];
  final b2 = -m[3] * m[2] - m[4] * m[5];
  m[2] = b1;
  m[5] = b2;
  const abScale = 1024.0;
  const round = 16;
  final adelta = Int32List(dw), bdelta = Int32List(dw);
  for (var x = 0; x < dw; x++) {
    adelta[x] = roundEven(m[0] * x * abScale);
    bdelta[x] = roundEven(m[3] * x * abScale);
  }
  final out = Uint8List(dw * dh);
  final sw = src.width, sh = src.height, s = src.pixels;
  final wtab = _wtab;
  for (var y = 0; y < dh; y++) {
    final x0 = roundEven((m[1] * y + m[2]) * abScale) + round;
    final y0 = roundEven((m[4] * y + m[5]) * abScale) + round;
    final o = y * dw;
    for (var x = 0; x < dw; x++) {
      final xx = (x0 + adelta[x]) >> 5, yy = (y0 + bdelta[x]) >> 5;
      final sx = xx >> 5, sy = yy >> 5;
      final k = ((yy & 31) * 32 + (xx & 31)) * 4;
      int v;
      if (sx >= 0 && sy >= 0 && sx + 1 < sw && sy + 1 < sh) {
        final p = sy * sw + sx;
        v = s[p] * wtab[k] + s[p + 1] * wtab[k + 1] + s[p + sw] * wtab[k + 2] + s[p + sw + 1] * wtab[k + 3];
      } else if (sx >= sw || sx + 1 < 0 || sy >= sh || sy + 1 < 0) {
        out[o + x] = borderValue;
        continue;
      } else {
        int at(int px, int py) => (px >= 0 && py >= 0 && px < sw && py < sh) ? s[py * sw + px] : borderValue;
        v =
            at(sx, sy) * wtab[k] +
            at(sx + 1, sy) * wtab[k + 1] +
            at(sx, sy + 1) * wtab[k + 2] +
            at(sx + 1, sy + 1) * wtab[k + 3];
      }
      final r = (v + 16384) >> 15;
      out[o + x] = r < 0 ? 0 : (r > 255 ? 255 : r);
    }
  }
  return GrayImage(dw, dh, out);
}

/// cv2.fillConvexPoly(img, integer points, value) with the default LINE_8.
void fillConvexPoly(GrayImage img, List<int> xy, int color) {
  const shift = 16, one = 1 << shift;
  final npts = xy.length ~/ 2;
  final w = img.width, h = img.height, data = img.pixels;
  void line(int ax, int ay, int bx, int by) {
    var dx = bx - ax, dy = by - ay;
    var x = ax, y = ay;
    if (dx < 0) {
      dx = -dx;
      dy = -dy;
      x = bx;
      y = by;
    }
    var stepY = 1;
    if (dy < 0) {
      dy = -dy;
      stepY = -1;
    }
    final steep = dy > dx;
    final major = steep ? dy : dx, minor = steep ? dx : dy;
    var err = major - (minor + minor);
    final plus = major + major, minus = -(minor + minor);
    for (var i = 0; i <= major; i++) {
      if (x >= 0 && x < w && y >= 0 && y < h) data[y * w + x] = color;
      final neg = err < 0;
      err += minus + (neg ? plus : 0);
      if (steep) {
        y += stepY;
        if (neg) x += 1;
      } else {
        x += 1;
        if (neg) y += stepY;
      }
    }
  }

  var xmin = xy[0], xmax = xy[0], ymin = xy[1], ymax = xy[1], imin = 0;
  var p0x = xy[2 * npts - 2], p0y = xy[2 * npts - 1];
  for (var i = 0; i < npts; i++) {
    final px = xy[2 * i], py = xy[2 * i + 1];
    if (py < ymin) {
      ymin = py;
      imin = i;
    }
    ymax = math.max(ymax, py);
    xmax = math.max(xmax, px);
    xmin = math.min(xmin, px);
    line(p0x, p0y, px, py);
    p0x = px;
    p0y = py;
  }
  if (npts < 3 || xmax < 0 || ymax < 0 || xmin >= w || ymin >= h) return;
  ymax = math.min(ymax, h - 1);
  final idx = [imin, imin], di = [1, npts - 1], ex = [-one, -one], edx = [0, 0], ye = [ymin, ymin];
  var y = ymin;
  var edges = npts;
  do {
    for (var i = 0; i < 2; i++) {
      if (y >= ye[i]) {
        var i0 = idx[i];
        final dd = di[i];
        var ii = i0 + dd;
        if (ii >= npts) ii -= npts;
        for (; edges-- > 0;) {
          final ty = xy[2 * ii + 1];
          if (ty > y) {
            final xs = xy[2 * i0] << shift, xe = xy[2 * ii] << shift;
            ye[i] = ty;
            edx[i] = _truncDiv((xe - xs) * 2 + (ty - y), 2 * (ty - y));
            ex[i] = xs;
            idx[i] = ii;
            break;
          }
          i0 = ii;
          ii += dd;
          if (ii >= npts) ii -= npts;
        }
      }
    }
    if (edges < 0) break;
    if (y >= 0) {
      final left = ex[0] > ex[1] ? 1 : 0, right = 1 - left;
      var x1 = (ex[left] + (one >> 1)) >> shift;
      var x2 = (ex[right] + (one >> 1)) >> shift;
      if (x2 >= 0 && x1 < w) {
        if (x1 < 0) x1 = 0;
        if (x2 >= w) x2 = w - 1;
        data.fillRange(y * w + x1, y * w + x2 + 1, color);
      }
    }
    ex[0] += edx[0];
    ex[1] += edx[1];
  } while (++y <= ymax);
}

int _truncDiv(int a, int b) => a ~/ b; // Dart's ~/ truncates, like C

/// homr estimate_noise: sum of |filter2D(tile, CV_64F, M)| / area, with BORDER_REFLECT_101 on the tile.
double tileNoise(Uint8List gray, int stride, int x0, int y0, int tw, int th) {
  int refl(int p, int len) {
    if (len == 1) return 0;
    var q = p;
    while (q < 0 || q >= len) {
      q = q < 0 ? -q : 2 * len - 2 - q;
    }
    return q;
  }

  var total = 0;
  for (var y = 0; y < th; y++) {
    final um = y0 + refl(y - 1, th), ud = y0 + refl(y + 1, th);
    final r0 = um * stride + x0, r1 = (y0 + y) * stride + x0, r2 = ud * stride + x0;
    for (var x = 0; x < tw; x++) {
      final l = refl(x - 1, tw), rr = refl(x + 1, tw);
      final v =
          gray[r0 + l] -
          2 * gray[r0 + x] +
          gray[r0 + rr] -
          2 * gray[r1 + l] +
          4 * gray[r1 + x] -
          2 * gray[r1 + rr] +
          gray[r2 + l] -
          2 * gray[r2 + x] +
          gray[r2 + rr];
      total += v < 0 ? -v : v;
    }
  }
  return total / (th * tw);
}

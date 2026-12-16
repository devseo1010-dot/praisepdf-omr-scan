/// The staff crop the transformer reads: homr's prepare_staff_image with dewarping.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../types.dart';
import 'cv.dart';
import 'detect.dart';

GrayImage _crop(GrayImage img, double xa, double ya, double xb, double yb, List<int>? topLeft) {
  int limX(double v) => math.max(0, math.min(img.width - 1, roundEven(v)));
  int limY(double v) => math.max(0, math.min(img.height - 1, roundEven(v)));
  final x1 = limX(math.min(xa, xb)), y1 = limY(math.min(ya, yb));
  final x2 = limX(math.max(xa, xb)), y2 = limY(math.max(ya, yb));
  if (topLeft != null) {
    topLeft[0] = x1;
    topLeft[1] = y1;
  }
  final w = x2 - x1 > 0 ? x2 - x1 : 0, h = y2 - y1 > 0 ? y2 - y1 : 0;
  return _sub(img, x1, y1, w, h);
}

/// `_crop(resizeLinear(img, dw, dh), ...)` without resizing what the crop leaves out.
GrayImage _cropScaled(GrayImage img, int dw, int dh, double xa, double ya, double xb, double yb, List<int> topLeft) {
  if (dw <= 0 || dh <= 0) throw CvError('resize: empty size');
  int limX(double v) => math.max(0, math.min(dw - 1, roundEven(v)));
  int limY(double v) => math.max(0, math.min(dh - 1, roundEven(v)));
  final x1 = limX(math.min(xa, xb)), y1 = limY(math.min(ya, yb));
  final x2 = limX(math.max(xa, xb)), y2 = limY(math.max(ya, yb));
  topLeft[0] = x1;
  topLeft[1] = y1;
  final w = x2 - x1 > 0 ? x2 - x1 : 0, h = y2 - y1 > 0 ? y2 - y1 : 0;
  return resizeLinearRegion(img, dw, dh, (x1, y1, w, h));
}

GrayImage _sub(GrayImage img, int x, int y, int w, int h) {
  final out = Uint8List(w * h);
  for (var r = 0; r < h; r++) {
    final s = (y + r) * img.width + x;
    out.setRange(r * w, (r + 1) * w, img.pixels, s);
  }
  return GrayImage(w, h, out);
}

/// `calculate_span_and_optimal_points` and the edge points of `calculate_dewarp_transformation`,
/// flattened in order as x,y pairs.
(List<int>, List<int>) _dewarpPoints(GrayImage image, ScanStaff staff) {
  final h = image.height, w = image.width;
  final src = <List<(int, int)>>[], dst = <List<(int, int)>>[];
  final step = h ~/ 6;
  if (step != 0) {
    double? first;
    for (var y = 2; y < h - 2; y += step) {
      final line = <(int, int)>[];
      for (var x = 2; x < w; x += 80) {
        final p = staff.getAt(x.toDouble());
        if (p == null) continue;
        final off = p.y[2];
        final int delta;
        if (first == null || first == 0.0) {
          first = off;
          delta = 0;
        } else {
          delta = (off - first).toInt();
        }
        final py = y + delta;
        if (!(x < 10 || x > w - 10 || py < 10 || py > h - 10)) line.add((x, py));
      }
      if (line.length > 2) {
        var s = 0;
        for (final p in line) {
          s += p.$2;
        }
        final avg = (s / line.length).toInt();
        src.add(line);
        dst.add([for (final p in line) (p.$1, avg)]);
      }
    }
  }
  List<int> flat(List<List<(int, int)>> lines) {
    final o = <int>[0, 0, w, 0];
    for (final l in lines) {
      o
        ..add(0)
        ..add(l.first.$2);
      for (final p in l) {
        o
          ..add(p.$1)
          ..add(p.$2);
      }
      o
        ..add(w)
        ..add(l.last.$2);
    }
    o.addAll([0, h, w, h]);
    return o;
  }

  return (flat(src), flat(dst));
}

bool _degenerate(List<int> p, int a, int b, int c) {
  final v1x = p[2 * b] - p[2 * a], v1y = p[2 * b + 1] - p[2 * a + 1];
  final v2x = p[2 * c] - p[2 * a], v2y = p[2 * c + 1] - p[2 * a + 1];
  return v1x * v2y - v1y * v2x == 0;
}

/// `PiecewiseAffineTransform.estimate` + `warp_image`; [image] back unchanged when Python's try fails.
GrayImage _dewarp(GrayImage image, ScanStaff staff) {
  final (src, dst) = _dewarpPoints(image, staff);
  final n = src.length ~/ 2;
  final firstIndex = <(int, int), int>{};
  var minX = src[0], maxX = src[0], minY = src[1], maxY = src[1];
  for (var i = 0; i < n; i++) {
    firstIndex.putIfAbsent((src[2 * i], src[2 * i + 1]), () => i);
    minX = math.min(minX, src[2 * i]);
    maxX = math.max(maxX, src[2 * i]);
    minY = math.min(minY, src[2 * i + 1]);
    maxY = math.max(maxY, src[2 * i + 1]);
  }
  final List<List<int>> simplices;
  try {
    final sd = Subdiv2D(minX - 10, minY - 10, maxX - minX + 1 + 20, maxY - minY + 1 + 20);
    for (var i = 0; i < n; i++) {
      sd.insert(src[2 * i].toDouble(), src[2 * i + 1].toDouble());
    }
    simplices = [
      for (final t in sd.triangleList())
        if (firstIndex[(t[0].toInt(), t[1].toInt())] case final a?)
          if (firstIndex[(t[2].toInt(), t[3].toInt())] case final b?)
            if (firstIndex[(t[4].toInt(), t[5].toInt())] case final c?) [a, b, c],
    ];
  } on CvError {
    return image;
  }
  final w = image.width, h = image.height;
  final out = Uint8List(w * h)..fillRange(0, w * h, 1);
  for (final t in simplices) {
    final a = t[0], b = t[1], c = t[2];
    if (_degenerate(src, a, b, c) || _degenerate(dst, a, b, c)) continue;
    final sx = [src[2 * a], src[2 * b], src[2 * c]], sy = [src[2 * a + 1], src[2 * b + 1], src[2 * c + 1]];
    final dx = [dst[2 * a], dst[2 * b], dst[2 * c]], dy = [dst[2 * a + 1], dst[2 * b + 1], dst[2 * c + 1]];
    final sx0 = sx.reduce(math.min), sy0 = sy.reduce(math.min), dx0 = dx.reduce(math.min), dy0 = dy.reduce(math.min);
    final sw = sx.reduce(math.max) - sx0 + 1, sh = sy.reduce(math.max) - sy0 + 1;
    final dw = dx.reduce(math.max) - dx0 + 1, dh = dy.reduce(math.max) - dy0 + 1;
    final Float64List m;
    try {
      m = getAffineTransform(
        [
          for (var i = 0; i < 3; i++) ...[(sx[i] - sx0).toDouble(), (sy[i] - sy0).toDouble()],
        ],
        [
          for (var i = 0; i < 3; i++) ...[(dx[i] - dx0).toDouble(), (dy[i] - dy0).toDouble()],
        ],
      );
    } on CvError {
      continue;
    }
    final cropW = math.min(sx0 + sw, w) - sx0, cropH = math.min(sy0 + sh, h) - sy0;
    if (cropW <= 0 || cropH <= 0) continue;
    final warped = warpAffineLinear(_sub(image, sx0, sy0, cropW, cropH), m, dw, dh, 1);
    final mask = GrayImage(dw, dh, Uint8List(dw * dh));
    fillConvexPoly(mask, [
      for (var i = 0; i < 3; i++) ...[dx[i] - dx0, dy[i] - dy0],
    ], 255);
    final y1 = math.max(0, dy0), y2 = math.min(h, dy0 + dh), x1 = math.max(0, dx0), x2 = math.min(w, dx0 + dw);
    for (var y = y1; y < y2; y++) {
      final o = y * w, q = (y - dy0) * dw - dx0;
      for (var x = x1; x < x2; x++) {
        if (mask.pixels[q + x] > 0) out[o + x] = warped.pixels[q + x];
      }
    }
  }
  return GrayImage(w, h, out);
}

/// `remove_black_contours_at_edges_of_image`, in place.
void _removeEdgeBlack(GrayImage gray, double unit) {
  if (gray.width == 0 || gray.height == 0) throw CvError('threshold: empty image');
  final inv = Uint8List(gray.pixels.length);
  for (var i = 0; i < inv.length; i++) {
    inv[i] = gray.pixels[i] > 97 ? 0 : 255;
  }
  final thresh = GrayImage(gray.width, gray.height, inv);
  final limit = 2 * unit;
  for (final c in findContours(thresh)) {
    final r = boundingRect(c.xy);
    final x = r[0], y = r[1], w = r[2], h = r[3];
    if (w < limit || h < limit) continue;
    if (!(x == 0 || y == 0 || x + w == gray.width || y + h == gray.height)) continue;
    var total = 0;
    for (var yy = y; yy < y + h; yy++) {
      final o = yy * gray.width;
      for (var xx = x; xx < x + w; xx++) {
        total += inv[o + xx];
      }
    }
    if (total / (w * h) < 127) continue;
    for (var yy = y; yy < y + h; yy++) {
      gray.pixels.fillRange(yy * gray.width + x, yy * gray.width + x + w, 255);
    }
  }
}

const canvasH = 256, canvasW = 1280;

double _lineSlope(StaffPoint point) => math.tan(point.angle * math.pi / 180);

/// Recover a clipped grid start only when all five lines reach the shared system start.
double? recognitionStaffStart(ScanStaff staff, GrayImage page, double systemStart) {
  final unit = staffUnit(staff);
  if (staff.minX - systemStart <= 3 * unit || systemStart < 0) return null;
  final start = staff.grid.first;
  final slope = _lineSlope(start);
  final radius = math.max(1, (0.3 * unit).round());
  final step = math.max(1, (2 * unit).ceil());
  final end = math.min(staff.minX.floor(), page.width);
  final firstX = systemStart.ceil();
  if (firstX >= end) return null;
  for (var x0 = firstX; x0 < end; x0 += step) {
    final x1 = math.min(x0 + step, end);
    for (final line in start.y) {
      var ink = 0;
      for (var x = x0; x < x1; x++) {
        final y = (line + (x - start.x) * slope).round();
        for (var row = math.max(0, y - radius); row <= math.min(page.height - 1, y + radius); row++) {
          if (page.at(x, row) < 215) {
            ink++;
            break;
          }
        }
      }
      if (ink < 0.7 * (x1 - x0)) return null;
    }
  }
  return systemStart;
}

/// `prepare_staff_image`: 1280×256 gray, row by row. [staffs] are all staffs of the page, top to bottom.
/// Throws [CvError] on a degenerate crop.
Uint8List prepareStaffImage(int index, List<ScanStaff> staffs, GrayImage page) {
  final staff = staffs[index];
  final unit = staffUnit(staff);
  final above = [
    for (final s in staffs)
      if (s.minY < staff.minY) s.maxY,
  ];
  final below = [
    for (final s in staffs)
      if (s.maxY > staff.maxY) s.minY,
  ];
  final yMin = math.max(staff.minY - 4 * unit, above.isEmpty ? 0.0 : above.reduce(math.max));
  final yMax = math.min(staff.maxY + 4 * unit, below.isEmpty ? 1e12 : below.reduce(math.min));
  final left = staff.recognitionStart;
  final rx0 = ((left ?? staff.minX) - 2 * unit).toInt(), ry0 = yMin.toInt();
  final rx1 = (staff.maxX + 2 * unit).toInt(), ry1 = yMax.toInt();
  final rh = ry1 - ry0, rw = rx1 - rx0;
  if (rh == 0 || rw == 0) throw CvError('empty staff region');
  final int dimW, dimH;
  if (rh / rw > canvasH / canvasW) {
    dimW = (rw / rh * canvasH).toInt();
    dimH = canvasH;
  } else {
    dimW = canvasW;
    dimH = (rh / rw * canvasW).toInt();
  }
  final sf = dimH / rh;
  final r0 = rint(rx0 * sf), r1 = rint(ry0 * sf), r2 = rint(rx1 * sf), r3 = rint(ry1 * sf);
  final tl = [0, 0];
  // The whole page scaled by sf, then cropped: only the cropped part is computed.
  final crop1 = _cropScaled(
    page,
    (page.width * sf).toInt(),
    (page.height * sf).toInt(),
    r0 - 10,
    r1 - 50,
    r2 + 10,
    r3 + 50,
    tl,
  );
  final tx = tl[0] / sf, ty = tl[1] / sf;
  final first = staff.grid.first;
  final slope = _lineSlope(first);
  final moved = ScanStaff([
    if (left != null)
      for (var x = left; x < first.x; x += unit)
        StaffPoint((x - tx) * sf, [for (final y in first.y) (y + (x - first.x) * slope - ty) * sf], first.angle),
    for (final p in staff.grid)
      StaffPoint(npMean([for (final _ in p.y) (p.x - tx) * sf]), [for (final y in p.y) (y - ty) * sf], p.angle),
  ]);
  final dewarped = _dewarp(crop1, moved);
  final crop2 = _crop(dewarped, r0 - tl[0], r1 - tl[1], r2 - tl[0], r3 - tl[1], null);
  _removeEdgeBlack(crop2, staffUnit(moved));
  final resized = resizeLinear(crop2, dimW, dimH);
  final out = Uint8List(canvasH * canvasW)..fillRange(0, canvasH * canvasW, 255);
  final yOff = (canvasH - dimH) ~/ 2;
  for (var y = 0; y < dimH; y++) {
    out.setRange((y + yOff) * canvasW, (y + yOff) * canvasW + dimW, resized.pixels, y * dimW);
  }
  return out;
}

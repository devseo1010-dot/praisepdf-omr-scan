/// homr's bounding boxes (bounding_boxes.py): value-equal rotated rectangles with an integer polygon.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import '../types.dart';
import 'cv.dart';

/// `AngledBoundingBox`: [cx] .. [angle] are the normalised box, compared by value as in Python.
class Box {
  final double cx, cy, w, h, angle;
  final Int32List contour; // x,y pairs
  final Int32List polygon;
  final bool isEllipse;

  Box._(this.cx, this.cy, this.w, this.h, this.angle, this.contour, this.polygon, this.isEllipse);

  static Box _normalised(
    double cx,
    double cy,
    double w,
    double h,
    double a,
    Int32List contour,
    Int32List polygon,
    bool ellipse,
  ) {
    if (a > 135) return Box._(cx, cy, w, h, a - 180, contour, polygon, ellipse);
    if (a < -135) return Box._(cx, cy, w, h, a + 180, contour, polygon, ellipse);
    if (a > 45) return Box._(cx, cy, h, w, a - 90, contour, polygon, ellipse);
    if (a < -45) return Box._(cx, cy, h, w, a + 90, contour, polygon, ellipse);
    return Box._(cx, cy, w, h, a, contour, polygon, ellipse);
  }

  /// `RotatedBoundingBox`.
  factory Box.rotated(double cx, double cy, double w, double h, double a, Int32List contour) =>
      _normalised(cx, cy, w, h, a, contour, boxPolygon(cx, cy, w, h, a), false);

  factory Box.rect(RRect r, Int32List contour) => Box.rotated(r.cx, r.cy, r.w, r.h, r.angle, contour);

  /// `BoundingEllipse`.
  factory Box.ellipse(double cx, double cy, double w, double h, double a, Int32List contour) => _normalised(
    cx,
    cy,
    w,
    h,
    a,
    contour,
    ellipse2Poly(cx.toInt(), cy.toInt(), (w / 2).toInt(), (h / 2).toInt(), a.toInt()),
    true,
  );

  (double, double, double, double, double) get key => (cx, cy, w, h, angle);
  bool same(Box o) => cx == o.cx && cy == o.cy && w == o.w && h == o.h && angle == o.angle;

  double get topLeftX => cx - w / 2;
  double get topLeftY => cy - h / 2;
  double get bottomLeftX => cx - w / 2;
  double get topRightX => cx + w / 2;
  double get bottomRightX => cx + w / 2;
  double get bottomRightY => cy + h / 2;

  bool _canTouch(Box o) {
    final dx = cx - o.cx, dy = cy - o.cy;
    final distance = math.sqrt(dx * dx + dy * dy);
    return !(distance > math.max(w, h) + math.max(o.w, o.h));
  }

  bool isOverlapping(Box o) => _canTouch(o) && polygonsOverlap(polygon, o.polygon);

  bool isOverlappingWithAny(List<Box> others) {
    for (final o in others) {
      if (isOverlapping(o)) return true;
    }
    return false;
  }

  bool isIntersecting(Box o) => _canTouch(o) && rectsIntersect(cx, cy, w, h, angle, o.cx, o.cy, o.w, o.h, o.angle);

  Box thicker(int t) {
    if (t <= 0 && !isEllipse) return this;
    return isEllipse
        ? Box.ellipse(cx, cy, w + t, h + t, angle, contour)
        : Box.rotated(cx, cy, w + t, h + t, angle, contour);
  }

  /// `make_box_taller`, which gives a rotated box for an ellipse too.
  Box taller(int t) => Box.rotated(cx, cy, w, h + t, angle, contour);

  Box movedX(int d) => Box.rotated(cx + d, cy, w, h, angle, contour);

  double centerExtrapolated(double x) => (x - cx) * math.tan(angle / 180 * math.pi) + cy;

  bool isOverlappingExtrapolated(Box other, double unit) {
    final Box left, right;
    if (cx > other.cx) {
      left = other;
      right = this;
    } else {
      left = this;
      right = other;
    }
    final centerX = (left.cx + right.cx) * 0.5;
    final tolerance = unit / 3;
    final maxGap = 5 * unit;
    if (centerX - left.cx - (left.w / 2).floorToDouble() > maxGap ||
        right.cx - centerX - (right.w / 2).floorToDouble() > maxGap) {
      return false;
    }
    final la = math.tan(left.angle * math.pi / 180.0), ra = math.tan(right.angle * math.pi / 180.0);
    final ly = (centerX - left.cx) * la + left.cy, ry = (centerX - right.cx) * ra + right.cy;
    return (ly - ry).abs() <= tolerance;
  }
}

bool _validSize(double w, double h) => !w.isNaN && !h.isNaN && w > 0 && h > 0;

Int32List concatContours(Iterable<Int32List> parts) {
  var n = 0;
  for (final p in parts) {
    n += p.length;
  }
  final out = Int32List(n);
  var o = 0;
  for (final p in parts) {
    out.setRange(o, o + p.length, p);
    o += p.length;
  }
  return out;
}

/// `merge_overlaying_bounding_boxes` then the box of each group's contours, groups in first-seen order.
List<Int32List> _mergedContours(List<Box> boxes) {
  final n = boxes.length;
  final parent = Int32List.fromList(List.generate(n, (i) => i));
  final rank = Int32List(n);
  int find(int x) {
    while (parent[x] != x) {
      parent[x] = parent[parent[x]];
      x = parent[x];
    }
    return x;
  }

  for (var i = 0; i < n; i++) {
    for (var j = i + 1; j < n; j++) {
      if (!boxes[i].isOverlapping(boxes[j])) continue;
      final a = find(i), b = find(j);
      if (a == b) continue;
      if (rank[a] > rank[b]) {
        parent[b] = a;
      } else if (rank[a] < rank[b]) {
        parent[a] = b;
      } else {
        parent[b] = a;
        rank[a]++;
      }
    }
  }
  final groups = <int, List<Int32List>>{};
  for (var i = 0; i < n; i++) {
    (groups[find(i)] ??= []).add(boxes[i].contour);
  }
  return [for (final g in groups.values) concatContours(g)];
}

/// `create_rotated_bounding_boxes`.
List<Box> rotatedBoxes(GrayImage img, {bool skipMerging = false, (int, int)? minSize, (int, int)? maxSize}) {
  final boxes = <Box>[];
  for (final c in findContours(img)) {
    final r = minAreaRect(c.xy);
    if (!_validSize(r.w, r.h)) continue;
    final b = Box.rect(r, c.xy);
    if (minSize != null && (b.w < minSize.$1 || b.h < minSize.$2)) continue;
    if (maxSize != null) {
      if (maxSize.$1 > 0 && b.w > maxSize.$1) continue;
      if (maxSize.$2 > 0 && b.h > maxSize.$2) continue;
    }
    boxes.add(b);
  }
  if (skipMerging) return boxes;
  return [for (final c in _mergedContours(boxes)) Box.rect(minAreaRect(c), c)];
}

/// `create_bounding_ellipses`, merged.
List<Box> boundingEllipses(GrayImage img, {required (int, int) minSize}) {
  final boxes = <Box>[];
  for (final c in findContours(img)) {
    if (c.length < 5) continue;
    final r = fitEllipse(c.xy);
    if (!_validSize(r.w, r.h)) continue;
    final b = Box.ellipse(r.cx, r.cy, r.w, r.h, r.angle, c.xy);
    if (b.w < minSize.$1 || b.h < minSize.$2) continue;
    boxes.add(b);
  }
  return [
    for (final c in _mergedContours(boxes))
      () {
        final r = minAreaRect(c);
        return Box.ellipse(r.cx, r.cy, r.w, r.h, r.angle, c);
      }(),
  ];
}
